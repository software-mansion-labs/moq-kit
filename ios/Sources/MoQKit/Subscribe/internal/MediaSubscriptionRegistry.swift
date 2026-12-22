import Foundation
import Moq

// MARK: - Media Frame Stream

final class MediaFrameStream: @unchecked Sendable {
    let frames: AsyncThrowingStream<MediaFrame, Error>

    private let lock = UnfairLock()
    private let closeHandler: @Sendable () -> Void
    private var closed = false

    init(
        frames: AsyncThrowingStream<MediaFrame, Error>,
        close: @escaping @Sendable () -> Void
    ) {
        self.frames = frames
        self.closeHandler = close
    }

    func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }

        guard shouldClose else { return }
        closeHandler()
    }

    deinit {
        close()
    }
}

// MARK: - Media Subscription Registry

struct MediaSubscriptionKey: Hashable, Sendable {
    let name: String
    let broadcast: String?
    let container: Moq.Media.Container

    init(_ request: MediaTrackRequest) {
        self.container = request.container.rawContainer
        switch request.rendition {
        case .audio(let id, let config):
            name = config.track ?? id
            broadcast = config.broadcast
        case .video(let id, let config):
            name = config.track ?? id
            broadcast = config.broadcast
        case nil:
            name = request.name
            broadcast = nil
        }
    }
}

final class MediaSubscriptionRegistry: @unchecked Sendable {
    private let lock = UnfairLock()
    private let broadcast: Moq.BroadcastConsumer
    private var hubs: [MediaSubscriptionKey: MediaFrameHub] = [:]

    var activeSubscriptionCount: Int {
        lock.withLock { hubs.count }
    }

    init(broadcast: Moq.BroadcastConsumer) {
        self.broadcast = broadcast
    }

    /// Returns a downstream compressed-frame stream for a media track.
    ///
    /// The first subscriber for a key creates the upstream MoQ media subscription and chooses
    /// its maximum delay; later subscribers share those compressed frames while keeping their
    /// own decoder/renderer/processor state.
    func subscribeMedia(
        _ request: MediaTrackRequest,
        bufferingPolicy: MediaTrackBufferingPolicy = .unbounded
    ) throws -> MediaFrameStream {
        try subscribe(request) { $0.subscribe(bufferingPolicy: bufferingPolicy) }
    }

    func subscribePlayback(_ request: MediaTrackRequest) throws -> PlaybackStream {
        try subscribe(request) { $0.subscribePlayback() }
    }

    private func subscribe<Stream>(
        _ request: MediaTrackRequest, register: (MediaFrameHub) -> Stream?
    ) throws -> Stream {
        guard request.container != .unknown else {
            throw SessionError.invalidConfiguration("Unsupported media container")
        }
        let key = MediaSubscriptionKey(request)

        return lock.withLock {
            if let existing = hubs[key] {
                if let stream = register(existing) {
                    return stream
                }
                hubs[key] = nil
            }

            let created = MediaFrameHub(
                subscribe: { [broadcast] in
                    // A direct compressed-track request supplies framing without a catalog rendition.
                    let rendition = request.rendition ?? .video(
                        id: request.name,
                        config: .init(
                            codec: "", description: nil, coded: nil, displayAspect: nil,
                            bitrate: nil, framerate: nil, container: request.container.rawContainer)
                    )
                    return try await Moq.Media.TrackConsumer.subscribe(
                        broadcast: broadcast,
                        config: Moq.Media.TrackConfig(
                            rendition: rendition,
                            subscription: Moq.Subscription(delay: Moq.Delay(
                                min: nil, max: max(0, request.targetBuffering.milliseconds / 1_000)))
                        )
                    )
                }
            ) { [weak self] hub in
                self?.removeHub(key, matching: hub)
            }
            hubs[key] = created

            guard let stream = register(created) else {
                hubs[key] = nil
                preconditionFailure("Newly created MediaFrameHub was unexpectedly finished")
            }
            return stream
        }
    }

    private func removeHub(_ key: MediaSubscriptionKey, matching hub: MediaFrameHub) {
        lock.withLock {
            guard hubs[key] === hub else { return }
            hubs[key] = nil
        }
    }
}

// MARK: - Media Frame Hub

fileprivate final class MediaFrameHub: @unchecked Sendable {
    private typealias Continuation = AsyncThrowingStream<MediaFrame, Error>.Continuation
    fileprivate typealias FinishHandler = @Sendable (MediaFrameHub) -> Void
    fileprivate typealias Subscribe = @Sendable () async throws -> Moq.Media.TrackConsumer

    // The (async) upstream subscribe runs on the shared read task; subscribers are
    // created from non-async contexts.
    private let subscribe: Subscribe
    private let onFinished: FinishHandler
    private let lock = UnfairLock()

    private var consumer: Moq.Media.TrackConsumer?
    private struct Subscriber: Sendable {
        let yield: @Sendable (PlaybackPacket) -> Void
        let finish: @Sendable (Error?) -> Void
    }

    private var subscribers: [UUID: Subscriber] = [:]
    private var readTask: Task<Void, Never>?
    private var finished = false

    fileprivate init(
        subscribe: @escaping Subscribe,
        onFinished: @escaping FinishHandler
    ) {
        self.subscribe = subscribe
        self.onFinished = onFinished
    }

    func subscribe(bufferingPolicy: MediaTrackBufferingPolicy) -> MediaFrameStream? {
        let id = UUID()
        var pendingContinuation: Continuation?
        let frames = AsyncThrowingStream<MediaFrame, Error>(
            bufferingPolicy: bufferingPolicy.streamPolicy
        ) { continuation in
            pendingContinuation = continuation
        }
        guard let continuation = pendingContinuation else {
            preconditionFailure("AsyncThrowingStream did not provide a continuation")
        }

        let stream = MediaFrameStream(frames: frames) { [weak self] in
            self?.removeSubscriber(id)
        }
        continuation.onTermination = { [weak self] _ in
            self?.removeSubscriber(id)
        }

        let subscriber = Subscriber(
            yield: { _ = continuation.yield($0.frame) },
            finish: { continuation.finish(throwing: $0) }
        )
        guard register(subscriber, id: id) else {
            continuation.finish()
            return nil
        }
        return stream
    }

    func subscribePlayback() -> PlaybackStream? {
        let id = UUID()
        let buffer = PlaybackPacketBuffer { [weak self] in self?.removeSubscriber(id) }
        let subscriber = Subscriber(
            yield: { buffer.enqueue($0) },
            finish: { buffer.finish($0) }
        )
        guard register(subscriber, id: id) else {
            buffer.finish(nil)
            return nil
        }
        return PlaybackStream(frames: buffer.frames) { [weak self] in
            self?.removeSubscriber(id)
        }
    }

    private func register(_ subscriber: Subscriber, id: UUID) -> Bool {
        lock.withLock {
            guard !finished else { return false }
            subscribers[id] = subscriber
            if readTask == nil {
                readTask = Task.detached { [weak self] in
                    guard let self else { return }
                    await self.readFrames()
                }
            }
            return true
        }
    }

    deinit {
        finishAll(throwing: nil, cancelUpstream: true)
    }

    private func readFrames() async {
        do {
            let consumer = try await subscribe()
            let alreadyFinished = lock.withLock { () -> Bool in
                guard !finished else { return true }
                self.consumer = consumer
                return false
            }
            if alreadyFinished {
                consumer.cancel()
                return
            }

            while !Task.isCancelled {
                guard let read = try await consumer.next() else {
                    finishAll(throwing: nil, cancelUpstream: false)
                    return
                }
                guard !Task.isCancelled else { break }
                if case .frame(let frame) = read {
                    let arrivalNanos = DispatchTime.now().uptimeNanoseconds
                    yield(PlaybackPacket(frame: try MediaFrame(frame), arrivalNanos: arrivalNanos))
                }
            }

            finishAll(throwing: nil, cancelUpstream: true)
        } catch MoqError.Cancelled {
            finishAll(throwing: nil, cancelUpstream: false)
        } catch {
            finishAll(throwing: error, cancelUpstream: true)
        }
    }

    private func currentConsumer() -> Moq.Media.TrackConsumer? {
        lock.withLock { consumer }
    }

    private func yield(_ packet: PlaybackPacket) {
        let sinks = lock.withLock { Array(subscribers.values) }
        sinks.forEach { $0.yield(packet) }
    }

    private func removeSubscriber(_ id: UUID) {
        let result = lock.withLock { () -> (
            subscriber: Subscriber?,
            shouldStop: Bool,
            task: Task<Void, Never>?
        ) in
            let subscriber = subscribers.removeValue(forKey: id)
            guard subscribers.isEmpty, !finished else {
                return (subscriber, false, nil)
            }

            finished = true
            let task = readTask
            readTask = nil
            return (subscriber, true, task)
        }

        result.subscriber?.finish(nil)
        guard result.shouldStop else { return }

        currentConsumer()?.cancel()
        result.task?.cancel()
        onFinished(self)
    }

    private func finishAll(throwing error: Error?, cancelUpstream: Bool) {
        let result = lock.withLock { () -> (
            didFinish: Bool,
            subscribers: [Subscriber],
            task: Task<Void, Never>?
        ) in
            guard !finished else {
                return (false, [], nil)
            }

            finished = true
            let subscribers = Array(self.subscribers.values)
            self.subscribers.removeAll()
            let task = readTask
            readTask = nil
            return (true, subscribers, task)
        }

        guard result.didFinish else { return }

        if cancelUpstream {
            currentConsumer()?.cancel()
        }
        result.task?.cancel()

        for subscriber in result.subscribers {
            subscriber.finish(error)
        }

        onFinished(self)
    }
}
