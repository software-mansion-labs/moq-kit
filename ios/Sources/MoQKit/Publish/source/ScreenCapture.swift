import CoreMedia
import Foundation
import ReplayKit

/// Lightweight frame source for manually forwarding sample buffers into a publisher track.
///
/// MoQKit uses `FrameRelay` internally for ReplayKit and screen-capture helpers. You can
/// also use it when your app already receives `CMSampleBuffer` values from another source
/// and only needs a simple bridge into ``Publisher``.
public final class FrameRelay: FrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (CMSampleBuffer) -> Bool)?
    private var handlerID = UUID()

    /// Advanced frame callback used by ``Publisher``.
    public var onFrame: (@Sendable (CMSampleBuffer) -> Bool)? {
        get { lock.withLock { handler } }
        set {
            lock.withLock {
                handler = newValue
                handlerID = UUID()
            }
        }
    }

    /// Creates an empty relay with no consumer attached yet.
    public init() {}

    /// Forwards one sample buffer to the attached consumer.
    ///
    /// Returns `false` when the consumer asked the source to stop, or `true` when the
    /// frame was accepted or no consumer is attached yet.
    @discardableResult
    public func send(_ sampleBuffer: CMSampleBuffer) -> Bool {
        let (handler, id) = lock.withLock { (handler, handlerID) }
        guard handler?(sampleBuffer) == false else { return true }
        return lock.withLock { handlerID != id }
    }

    func sendAndDetachOnRejection(_ sampleBuffer: CMSampleBuffer) {
        let (handler, id) = lock.withLock { (handler, handlerID) }
        guard handler?(sampleBuffer) == false else { return }
        lock.withLock {
            if handlerID == id { self.handler = nil }
        }
    }
}

typealias ScreenCaptureHandler = @Sendable (CMSampleBuffer, RPSampleBufferType, Error?) -> Void

protocol ScreenCaptureRecorder: Sendable {
    @MainActor var isAvailable: Bool { get }
    @MainActor func startCapture(_ handler: @escaping ScreenCaptureHandler) async throws
    @MainActor func stopCapture() async
}

private struct ReplayKitRecorder: ScreenCaptureRecorder {
    @MainActor var isAvailable: Bool { RPScreenRecorder.shared().isAvailable }

    @MainActor func startCapture(_ handler: @escaping ScreenCaptureHandler) async throws {
        try await RPScreenRecorder.shared().startCapture(handler: handler)
    }

    @MainActor func stopCapture() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            RPScreenRecorder.shared().stopCapture { _ in continuation.resume() }
        }
    }
}

/// Wraps `RPScreenRecorder` to capture in-app screen frames and optionally app audio.
///
/// Important: this capture mode runs inside the host app process. When the app is
/// backgrounded (for example after switching to another app), delivery of frames can
/// stop. For full-device capture across app switches, use ReplayKit Broadcast Upload
/// Extension flow with ``ReplayKitBroadcastPipeline``.
public final class ScreenCapture: @unchecked Sendable {
    /// Video frames produced by screen capture.
    public let videoSource = FrameRelay()
    /// App-audio frames produced by screen capture.
    ///
    /// Microphone audio is not published here; use ``MicrophoneCapture`` for that.
    public let audioSource = FrameRelay()

    private let recorder: any ScreenCaptureRecorder
    private let captureLock = NSLock()
    private var activeID: UUID?
    @MainActor private var startup: Task<Void, Error>?
    @MainActor private var shutdown: Task<Void, Never>?

    /// Creates an in-app screen capture source.
    public convenience init() {
        self.init(recorder: ReplayKitRecorder())
    }

    init(recorder: any ScreenCaptureRecorder) {
        self.recorder = recorder
    }

    /// Starts in-app screen capture.
    ///
    /// This captures screen video plus app audio from `RPScreenRecorder`. It is best for
    /// “share this app” style flows. Use ReplayKit Broadcast Upload for full-device capture.
    public func start() async throws {
        try await startOnMainActor()
    }

    /// Stops screen capture. Attached publication tracks resume when capture restarts.
    public func stop() async {
        await stopOnMainActor()
    }

    @MainActor
    private func startOnMainActor() async throws {
        while true {
            if let shutdown {
                await shutdown.value
                continue
            }
            guard let startup else { break }
            guard let id = captureLock.withLock({ activeID }) else {
                // A handler error can end this run before its start call returns.
                _ = try? await startup.value
                continue
            }
            try await startup.value
            guard isActive(id: id) else { throw CancellationError() }
            return
        }
        guard captureLock.withLock({ activeID == nil }) else { return }

        guard recorder.isAvailable else {
            throw SessionError.invalidConfiguration("Screen recording is not available")
        }

        let id = UUID()
        captureLock.withLock { activeID = id }
        let task = Task { [self] in
            defer { startup = nil }
            do {
                try await recorder.startCapture { [weak self] sampleBuffer, sampleType, error in
                    guard let self else { return }
                    if error != nil {
                        self.clearCapture(id: id)
                        return
                    }
                    guard self.isActive(id: id) else { return }

                    let accepted: Bool
                    switch sampleType {
                    case .video: accepted = self.videoSource.send(sampleBuffer)
                    case .audioApp: accepted = self.audioSource.send(sampleBuffer)
                    default: return
                    }
                    if !accepted {
                        Task { await self.stopOnMainActor(id: id) }
                    }
                }
            } catch {
                clearCapture(id: id)
                throw error
            }
        }
        startup = task
        try await task.value
        guard isActive(id: id) else { throw CancellationError() }
    }

    @MainActor
    private func stopOnMainActor(id: UUID? = nil) async {
        if let shutdown {
            await shutdown.value
            return
        }
        guard clearCapture(id: id) else { return }

        let startup = self.startup
        let task = Task {
            defer { shutdown = nil }
            if let startup, (try? await startup.value) == nil { return }
            await recorder.stopCapture()
        }
        shutdown = task
        await task.value
    }

    private func isActive(id: UUID) -> Bool {
        captureLock.withLock { activeID == id }
    }

    @discardableResult
    private func clearCapture(id: UUID?) -> Bool {
        captureLock.withLock {
            guard let activeID, id == nil || id == activeID else { return false }
            self.activeID = nil
            return true
        }
    }
}
