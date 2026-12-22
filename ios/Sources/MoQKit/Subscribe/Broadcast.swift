import Foundation
import Moq

// MARK: - VideoSize

/// A pair of pixel dimensions used to describe video resolution or display ratio.
public struct VideoSize: Sendable, Equatable {
    /// Width in pixels.
    public let width: UInt32
    /// Height in pixels.
    public let height: UInt32
}

// MARK: - VideoTrackConfig

/// Codec and format parameters for a video rendition.
public struct VideoTrackConfig: Sendable {
    /// Codec identifier string (e.g. `"avc1"`, `"hev1"`, `"av01"`).
    public let codec: String
    /// Coded frame dimensions in pixels. `nil` when not specified by the publisher.
    public let coded: VideoSize?
    /// Display aspect ratio. `nil` when not specified by the publisher.
    public let displayRatio: VideoSize?
    /// Target bitrate in bits per second. `nil` when not specified.
    public let bitrate: UInt64?
    /// Frame rate in frames per second. `nil` when not specified.
    public let framerate: Double?

    init(_ raw: Moq.Media.Video) {
        self.codec = raw.codec
        self.coded = raw.coded.map { VideoSize(width: $0.width, height: $0.height) }
        self.displayRatio = raw.displayAspect.map { VideoSize(width: $0.width, height: $0.height) }
        self.bitrate = raw.bitrate
        self.framerate = raw.framerate
    }
}

extension VideoTrackConfig: CustomDebugStringConvertible {
    public var debugDescription: String {
        "codec=\(codec), width=\(coded?.width ?? 0), height=\(coded?.height ?? 0)"
    }
}

// MARK: - AudioTrackConfig

/// Codec and format parameters for an audio rendition.
public struct AudioTrackConfig: Sendable {
    /// Codec identifier string (e.g. `"mp4a.40.2"` for AAC, `"opus"` for Opus).
    public let codec: String
    /// Sample rate in Hz (e.g. `44100`, `48000`).
    public let sampleRate: UInt32
    /// Number of audio channels (e.g. `1` for mono, `2` for stereo).
    public let channelCount: UInt32
    /// Target bitrate in bits per second. `nil` when not specified.
    public let bitrate: UInt64?

    init(_ raw: Moq.Media.Audio) {
        self.codec = raw.codec
        self.sampleRate = raw.sampleRate
        self.channelCount = raw.channelCount
        self.bitrate = raw.bitrate
    }
}

extension AudioTrackConfig: CustomDebugStringConvertible {
    public var debugDescription: String {
        "codec=\(codec), sampleRate=\(sampleRate), channels=\(channelCount)"
    }
}

// MARK: - Track Info Types

/// Shared surface for media-track descriptions exposed by a catalog.
///
/// Concrete types are ``VideoTrackInfo`` and ``AudioTrackInfo``.
public protocol TrackInfo: Sendable {
    /// The track name used to subscribe on the relay.
    var name: String { get }
}

/// Describes a video track within a broadcast, including its codec and resolution.
public struct VideoTrackInfo: TrackInfo, Sendable {
    /// The track name used to subscribe on the relay.
    public let name: String
    /// Codec, resolution, and format parameters for this video rendition.
    public let config: VideoTrackConfig

    let rawConfig: Moq.Media.Video

    init(name: String, config: Moq.Media.Video) {
        self.name = name
        self.rawConfig = config
        self.config = VideoTrackConfig(config)
    }
}

/// Describes an audio track within a broadcast, including its codec and sample rate.
public struct AudioTrackInfo: TrackInfo, Sendable {
    /// The track name used to subscribe on the relay.
    public let name: String
    /// Codec, sample rate, and channel configuration for this audio rendition.
    public let config: AudioTrackConfig

    let rawConfig: Moq.Media.Audio

    init(name: String, config: Moq.Media.Audio) {
        self.name = name
        self.rawConfig = config
        self.config = AudioTrackConfig(config)
    }
}

/// Describes the tracks currently advertised for a live broadcast.
///
/// Each value emitted by ``Broadcast/catalogs()`` replaces the previous metadata for the
/// same broadcast path. Use ``Catalog/playableVideoTracks`` and
/// ``Catalog/playableAudioTracks`` when you want tracks MoQKit can attempt to play.
public struct Catalog: Sendable {
    /// The relay path relative to the subscription prefix.
    public let path: String
    /// Available video renditions. Typically one entry per resolution/bitrate tier.
    public let videoTracks: [VideoTrackInfo]
    /// Available audio renditions. Typically one or more language/codec variants.
    public let audioTracks: [AudioTrackInfo]

    let mediaSource: BroadcastMediaSource

    init(
        path: String,
        catalog: Moq.Media.Catalog,
        mediaSource: BroadcastMediaSource
    ) {
        self.path = path
        self.videoTracks = catalog.video.map { name, rendition in
            VideoTrackInfo(name: name, config: rendition)
        }
        self.audioTracks = catalog.audio.map { name, rendition in
            AudioTrackInfo(name: name, config: rendition)
        }
        self.mediaSource = mediaSource
    }
}

/// Live broadcast surfaced by a ``BroadcastSubscription``.
///
/// Use ``catalogs()`` for media-track metadata, or ``subscribeTrack(name:delivery:)`` for
/// raw MoQ object tracks such as chat, telemetry, or app-defined messages. Advanced callers
/// that already know a media track's container can also use ``subscribeMedia(_:)`` directly.
public struct Broadcast: Sendable {
    /// The relay path relative to the subscription prefix.
    public let path: String

    let mediaSource: BroadcastMediaSource
    var consumer: Moq.BroadcastConsumer { mediaSource.consumer }

    init(path: String, consumer: Moq.BroadcastConsumer) {
        self.path = path
        self.mediaSource = BroadcastMediaSource(consumer: consumer)
    }

    /// Subscribes to a raw MoQ track by name.
    ///
    /// This does not require the track to appear in the broadcast catalog. The returned
    /// subscription emits every object from each received group as a ``TrackObject``.
    ///
    /// - Parameters:
    ///   - name: Track name to subscribe to.
    ///   - delivery: Group delivery mode. Defaults to monotonically increasing group sequence.
    public func subscribeTrack(
        name: String,
        delivery: TrackDelivery = .monotonic
    ) throws -> TrackSubscription {
        try TrackSubscription(broadcast: consumer, name: name, delivery: delivery)
    }

    /// Subscribes to a compressed MoQ media track by name and container.
    ///
    /// This does not require the track to appear in the broadcast catalog. Use this when your
    /// app already knows the media track parameters. For catalog-advertised playback, prefer
    /// ``Player``.
    public func subscribeMedia(
        _ request: MediaTrackRequest,
        options: MediaTrackOptions = MediaTrackOptions()
    ) throws -> MediaTrack {
        try mediaSource.subscribeMedia(request, options: options)
    }

    /// Streams catalog updates for this broadcast.
    ///
    /// Each element contains the latest track metadata the publisher has advertised for
    /// this broadcast path. The stream finishes when the catalog track ends or the
    /// underlying subscription is cancelled.
    public func catalogs() -> AsyncStream<Catalog> {
        AsyncStream { continuation in
            let consumerBox = CatalogConsumerBox()
            let task = Task.detached {
                defer { continuation.finish() }

                let catalogConsumer: Moq.Media.CatalogConsumer
                do {
                    catalogConsumer = try await Moq.Media.CatalogConsumer.subscribe(broadcast: self.consumer)
                } catch {
                    KitLogger.session.error(
                        "Failed to subscribe to catalog for \(self.path): \(error)")
                    return
                }
                guard consumerBox.set(catalogConsumer) else { return }

                while !Task.isCancelled {
                    do {
                        guard let catalog = try await catalogConsumer.next() else {
                            return
                        }
                        guard !Task.isCancelled else { return }
                        continuation.yield(
                            Catalog(
                                path: self.path,
                                catalog: catalog,
                                mediaSource: self.mediaSource
                            )
                        )
                    } catch MoqError.Cancelled {
                        return
                    } catch {
                        KitLogger.session.error("Catalog stream failed for \(self.path): \(error)")
                        return
                    }
                }
            }

            continuation.onTermination = { _ in
                consumerBox.cancel()
                task.cancel()
            }
        }
    }
}

/// Hands the catalog consumer created inside the read task to `onTermination`,
/// so cancellation works whichever side wins the race.
private final class CatalogConsumerBox: @unchecked Sendable {
    private let lock = UnfairLock()
    private var consumer: Moq.Media.CatalogConsumer?
    private var cancelled = false

    /// Returns false when the stream was already cancelled; the consumer is cancelled in place.
    func set(_ consumer: Moq.Media.CatalogConsumer) -> Bool {
        let shouldCancel = lock.withLock {
            if cancelled {
                return true
            }
            self.consumer = consumer
            return false
        }
        if shouldCancel {
            consumer.cancel()
            return false
        }
        return true
    }

    func cancel() {
        let consumer = lock.withLock {
            cancelled = true
            return self.consumer
        }
        consumer?.cancel()
    }
}

// MARK: - Broadcast Media Source

final class BroadcastMediaSource: @unchecked Sendable {
    let consumer: Moq.BroadcastConsumer

    private let mediaSubscriptions: MediaSubscriptionRegistry

    init(consumer: Moq.BroadcastConsumer) {
        self.consumer = consumer
        self.mediaSubscriptions = MediaSubscriptionRegistry(broadcast: consumer)
    }

    func subscribePlayback(_ request: MediaTrackRequest) throws -> PlaybackStream {
        try mediaSubscriptions.subscribePlayback(request)
    }

    func subscribeMedia(
        _ request: MediaTrackRequest,
        options: MediaTrackOptions = MediaTrackOptions()
    ) throws -> MediaTrack {
        let media = try mediaSubscriptions.subscribeMedia(
            request,
            bufferingPolicy: options.bufferingPolicy
        )
        return MediaTrack(media: media, options: options)
    }
}

/// Prefix-based broadcast announcement subscription created by ``Session/subscribe(prefix:)``.
///
/// Keep the subscription alive while your screen or feature wants live announcements, then
/// call ``cancel()`` to stop observing and free the prefix for reuse.
public final class BroadcastSubscription: @unchecked Sendable {
    /// The prefix used when subscribing to relay announcements.
    public let prefix: String
    /// Emits broadcasts announced under ``prefix``.
    public let broadcasts: AsyncStream<Broadcast>

    private let lock = UnfairLock()
    private weak var session: Session?
    private let broadcastsContinuation: AsyncStream<Broadcast>.Continuation
    private var announced: Moq.AnnounceConsumer?
    private var observeTask: Task<Void, Never>?
    private var finished = false

    var isFinished: Bool {
        lock.withLock { finished }
    }

    init(prefix: String, session: Session, consumer: Moq.OriginConsumer, announced: Moq.AnnounceConsumer) {
        self.prefix = prefix
        self.session = session
        self.announced = announced

        var continuation: AsyncStream<Broadcast>.Continuation!
        self.broadcasts = AsyncStream { continuation = $0 }
        self.broadcastsContinuation = continuation

        continuation.onTermination = { [weak self] _ in
            self?.finish()
        }

        lock.withLock {
            observeTask = Task { [weak self] in
                await self?.observeAnnouncements(consumer: consumer)
            }
        }
    }

    /// Cancels the subscription and allows the same prefix to be subscribed again.
    public func cancel() {
        finish()
    }

    private func observeAnnouncements(consumer: Moq.OriginConsumer) async {
        guard let announced = lock.withLock({ self.announced }) else { return }
        let scope = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var watchers: [String: Task<Void, Never>] = [:]
        defer {
            for watcher in watchers.values { watcher.cancel() }
            finish()
        }

        do {
            while !Task.isCancelled, let event = try await announced.next() {
                switch event {
                case .present(let announcement):
                    let path = announcement.prefix
                    guard watchers[path] == nil else { continue }
                    let relativePath = scope.isEmpty ? path : String(path.dropFirst(scope.count + 1))
                    watchers[path] = Task { [weak self] in
                        await self?.follow(path: path, relativePath: relativePath, consumer: consumer)
                    }
                case .absent(let announcement):
                    watchers.removeValue(forKey: announcement.prefix)?.cancel()
                case .unknown:
                    continue
                }
            }
        } catch MoqError.Cancelled {
        } catch {
            KitLogger.session.error(
                "Announcement stream failed for prefix \(self.prefix): \(error)")
        }
    }

    private func follow(path: String, relativePath: String, consumer: Moq.OriginConsumer) async {
        do {
            let following = try consumer.follow(path: path)
            defer { following.cancel() }
            while !Task.isCancelled {
                let broadcast = try await following.available()
                guard !Task.isCancelled else { return }
                if let broadcast {
                    yield(Broadcast(path: relativePath, consumer: broadcast))
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            KitLogger.session.error("Failed to resolve broadcast at \(path): \(error)")
        }
    }

    private func yield(_ broadcast: Broadcast) {
        let continuation = lock.withLock { () -> AsyncStream<Broadcast>.Continuation? in
            guard !finished else { return nil }
            return broadcastsContinuation
        }
        continuation?.yield(broadcast)
    }

    private func unregisterFromSession() {
        Task { [weak session, prefix, weak self] in
            guard let self else { return }
            await session?.removeSubscription(prefix: prefix, matching: self)
        }
    }

    private func finish() {
        let state = lock.withLock { () -> (Moq.AnnounceConsumer?, Task<Void, Never>?)? in
            guard !finished else { return nil }
            finished = true

            let announced = self.announced
            self.announced = nil

            let observeTask = self.observeTask
            self.observeTask = nil

            return (announced, observeTask)
        }
        guard let state else { return }

        state.1?.cancel()
        state.0?.cancel()
        broadcastsContinuation.finish()
        unregisterFromSession()
    }
}
