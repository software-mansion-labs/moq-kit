import Moq
import AVFoundation
import Atomics
import CoreMedia
import Foundation

// MARK: - AudioRenderer

protocol AudioRendererDelegate: AnyObject, Sendable {
    func audioRendererHasPendingPlaybackStart(_ renderer: AudioRenderer) -> Bool
    func audioRenderer(_ renderer: AudioRenderer, didPreparePlaybackStart context: PlaybackStartContext)
    func audioRendererDidClearExpectedPlaybackStart(_ renderer: AudioRenderer) -> Bool
    func audioRenderer(
        _ renderer: AudioRenderer,
        didRenderAudioAt timestampUs: UInt64,
        hostTime: UInt64?
    )
}

/// Audio playback pipeline: ring buffer, AVAudioEngine, and external `AudioDrivenClock`.
///
/// The render callback anchors the shared clock to the first PCM sample's estimated
/// presentation time and pauses it after the last scheduled sample drains.
///
/// Thread safety: `enqueue(pcm:timestampUs:)` is called from the playback queue,
/// while the render callback reads from the audio thread. Both paths are serialized
/// via `os_unfair_lock`.
final class AudioRenderer: @unchecked Sendable {
    let clock: AudioDrivenClock

    private let engine: AVAudioEngine
    private let sourceNode: AVAudioSourceNode
    private let ringState: RingState
    private let eventBridge: AudioRenderEventBridge
    private weak var delegate: (any AudioRendererDelegate)?
    private let engineLock = NSLock()
    private let recoveryQueue = DispatchQueue(label: "com.swmansion.MoQKit.AudioEngineRecovery")
    private let renderClockState = AudioRenderClockState()
    private var observers: [any NSObjectProtocol] = []
    private var wantsPlayback = false
    private var interruptionRecovery = AudioInterruptionRecovery()
    private var interruptionDeadline: DispatchWorkItem?
    private var stopped = false
    private var failureMessage: String?
    private var onFailure: (@Sendable (AudioRenderer, String) -> Void)?

    init(
        config: Moq.Media.Audio,
        clock: AudioDrivenClock,
        timeline: TrackTimeline,
        targetLatency: Duration,
        initialVolume: Float = 1.0,
        delegate: any AudioRendererDelegate,
        pipelineBus: PipelineBus,
        stallAttributor: PipelineStallAttributor,
        engine: AVAudioEngine? = nil
    ) throws {
        // Create a temporary decoder only to discover the output format for AVAudioEngine setup.
        let formatDecoder = try AudioDecoder(config: config)
        self.clock = clock
        self.delegate = delegate

        let channelCount = Int(config.channelCount)
        let sampleRate = Int(config.sampleRate)

        let ringState = RingState(
            rate: sampleRate, channels: channelCount, latency: targetLatency)
        self.ringState = ringState

        let bytesPerSample = MemoryLayout<Float32>.size
        let renderClockState = self.renderClockState

        let eventBridge = AudioRenderEventBridge(
            delegate: delegate,
            timeline: timeline,
            pipelineBus: pipelineBus,
            stallAttributor: stallAttributor
        )
        self.eventBridge = eventBridge
        let sourceNode = AVAudioSourceNode(format: formatDecoder.outputFormat) {
            isSilence, timestamp, frameCount, audioBufferList -> OSStatus in
            let ablPointer = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let requestedFrames = Int(frameCount)

            let requiredBytes = requestedFrames * bytesPerSample
            guard requestedFrames > 0 else { return noErr }
            guard ablPointer.count == channelCount, ablPointer.allSatisfy({
                $0.mNumberChannels == 1 && $0.mData != nil && Int($0.mDataByteSize) >= requiredBytes
            }) else {
                isSilence.pointee = ObjCBool(true)
                for buffer in ablPointer {
                    buffer.mData?.initializeMemory(as: UInt8.self, repeating: 0, count: Int(buffer.mDataByteSize))
                }
                return noErr
            }

            let (framesRead, firstTimestampUs, endTimestampUs) = ringState.read(
                into: ablPointer, frameCount: requestedFrames)
            isSilence.pointee = ObjCBool(framesRead == 0)
            let copiedBytes = framesRead * bytesPerSample
            for buffer in ablPointer {
                (buffer.mData! + copiedBytes).initializeMemory(
                    as: UInt8.self, repeating: 0, count: requiredBytes - copiedBytes)
            }

            let callbackHostTime = CMClockGetTime(CMClockGetHostTimeClock())
            if framesRead > 0 {
                let timestamp = timestamp.pointee
                let renderHostTime = timestamp.mFlags.contains(.hostTimeValid) && timestamp.mHostTime > 0
                    ? CMClockMakeHostTimeFromSystemUnits(timestamp.mHostTime)
                    : callbackHostTime
                // The HAL timestamp may already be ahead of callback time. Use it as
                // a lower bound on presentation rather than adding the full delay to it.
                let presentationStart = max(renderHostTime, CMTimeAdd(
                    callbackHostTime, MediaClockTime.cmTime(timestampUs: renderClockState.latencyUs)))
                let presentationEnd = CMTimeAdd(
                    presentationStart, CMTime(value: Int64(framesRead), timescale: Int32(sampleRate)))
                clock.anchorAudio(timestampUs: firstTimestampUs, at: presentationStart)
                renderClockState.endHostTime = presentationEnd
                renderClockState.endTimestampUs = endTimestampUs
                let presentationTicks = CMClockConvertHostTimeToSystemUnits(presentationEnd)
                renderClockState.lastPresentation.store(presentationTicks, ordering: .releasing)
                eventBridge.recordRenderedAudio(timestampUs: endTimestampUs, hostTime: presentationTicks)

                if !renderClockState.playing {
                    renderClockState.playing = true
                    eventBridge.recordStall(stalled: false)
                }
            } else if renderClockState.playing, callbackHostTime >= renderClockState.endHostTime {
                renderClockState.playing = false
                clock.setRate(0, timeUs: renderClockState.endTimestampUs)
                eventBridge.recordStall(stalled: true)
            }

            return noErr
        }
        sourceNode.volume = Self.clampedVolume(initialVolume)
        self.sourceNode = sourceNode

        // AVAudioEngine setup
        let engine = engine ?? AVAudioEngine()
        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: formatDecoder.outputFormat)
        engine.prepare()
        self.engine = engine
        eventBridge.renderer = self
        observeEngineChanges()

        KitLogger.player.debug(
            "AudioRenderer created, format = \(formatDecoder.outputFormat)")
    }

    /// Enqueue decoded PCM into the ring buffer. Thread-safe — called from the playback queue.
    @discardableResult
    func enqueue(pcm: AVAudioPCMBuffer, timestampUs: UInt64) -> PcmWriteResult {
        let frameCount = Int(pcm.frameLength)
        guard frameCount > 0,
              pcm.format.channelCount == ringState.channels,
              pcm.format.sampleRate == Double(ringState.rate),
              !pcm.format.isInterleaved,
              let channelData = pcm.floatChannelData
        else {
            return PcmWriteResult(acceptedFrames: 0)
        }
        let result = ringState.write(
            timestampUs: timestampUs, channelData: channelData, frameCount: frameCount)
        return result
    }

    func expectPlaybackStart(
        trackName: String,
        sourceTimestampUs: UInt64,
        targetBuffering: Duration,
        trackEpoch: TrackEpoch
    ) {
        eventBridge.expectPlaybackStart(
            PlaybackStartContext(
                kind: .audio,
                trackName: trackName,
                sourceTimestampUs: sourceTimestampUs,
                targetBuffering: targetBuffering,
                trackEpoch: trackEpoch
            )
        )
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func setFailureHandler(_ handler: @escaping @Sendable (AudioRenderer, String) -> Void) {
        engineLock.lock()
        defer { engineLock.unlock() }
        guard !stopped else { return }
        if let failureMessage {
            handler(self, failureMessage)
        } else {
            onFailure = handler
        }
    }

    func start() throws {
        engineLock.lock()
        defer { engineLock.unlock() }
        guard !stopped, failureMessage == nil else { return }
        wantsPlayback = true
        guard interruptionDeadline == nil else { return }
        try startEngine()
        KitLogger.player.debug("AudioRenderer started")
    }

    func stop() {
        engineLock.lock()
        defer { engineLock.unlock() }
        guard !stopped else { return }
        stopped = true
        onFailure = nil
        wantsPlayback = false
        interruptionDeadline?.cancel()
        interruptionDeadline = nil
        engine.stop()
        pauseClock()
        eventBridge.close()
        KitLogger.player.debug("AudioRenderer stopped")
    }

    private func startEngine() throws {
        updatePresentationLatency()
        if !engine.isRunning {
            try engine.start()
        }
        updatePresentationLatency()
    }

    private func updatePresentationLatency() {
        // This is the entire downstream estimate. Do not separately add hardware,
        // IO buffer, or target PCM buffering delays.
        let seconds = sourceNode.outputPresentationLatency
        let microseconds = seconds * 1_000_000
        renderClockState.latency.store(
            microseconds.isFinite && microseconds > 0 && microseconds < Double(Int64.max)
                ? UInt64(microseconds) : 0,
            ordering: .relaxed
        )
    }

    private func pauseClock() {
        if renderClockState.playing {
            renderClockState.playing = false
            clock.setRate(0)
            eventBridge.recordStall(stalled: true)
        }
    }

    private func observeEngineChanges() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.scheduleRecovery()
        })
        #if os(iOS) || os(tvOS) || os(visionOS)
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.scheduleRecovery()
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { [weak self] notification in
            guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType)
            else { return }
            switch type {
            case .began:
                self?.handleInterruption(.began)
            case .ended:
                let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                self?.handleInterruption(.ended(shouldResume: options.contains(.shouldResume)))
            @unknown default:
                break
            }
        })
        #endif
    }

    private func handleInterruption(_ event: AudioInterruptionRecovery.Event) {
        recoveryQueue.async { [weak self] in
            guard let self else { return }
            self.engineLock.withLock {
                self.applyInterruption(event)
            }
        }
    }

    private func applyInterruption(_ event: AudioInterruptionRecovery.Event) {
        guard !stopped, failureMessage == nil else { return }
        switch interruptionRecovery.receive(event) {
        case .ignore:
            break
        case .pause:
            engine.pause()
            pauseClock()
            scheduleInterruptionTimeout()
        case .resume:
            interruptionDeadline?.cancel()
            interruptionDeadline = nil
            recoverEngine()
        case .fail(let message):
            interruptionDeadline?.cancel()
            interruptionDeadline = nil
            failEngine(message)
        }
    }

    private func scheduleInterruptionTimeout() {
        // The system can omit the end notification. Give video a bounded wait
        // before reporting terminal audio loss and handing off the clock.
        let deadline = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.engineLock.withLock {
                self.applyInterruption(.timedOut)
            }
        }
        interruptionDeadline = deadline
        recoveryQueue.asyncAfter(deadline: .now() + .seconds(5), execute: deadline)
    }

    private func scheduleRecovery() {
        recoveryQueue.async { [weak self] in
            guard let self else { return }
            self.engineLock.lock()
            defer { self.engineLock.unlock() }
            self.recoverEngine()
        }
    }

    private func recoverEngine() {
        guard wantsPlayback, interruptionDeadline == nil, !stopped else { return }
        if !engine.isRunning {
            pauseClock()
        }
        do {
            try startEngine()
        } catch {
            failEngine(error.localizedDescription)
        }
    }

    private func failEngine(_ message: String) {
        KitLogger.player.error("AudioRenderer recovery failed: \(message)")
        wantsPlayback = false
        failureMessage = message
        engine.stop()
        pauseClock()
        onFailure?(self, message)
        onFailure = nil
    }

    /// Only clean EOF drains. Cancellation and errors must release the device immediately.
    @MainActor
    func drain() async {
        let clock = ContinuousClock()
        let deadline = clock.now + bufferFill + .milliseconds(500)
        ringState.beginDrain()
        while clock.now < deadline, !Task.isCancelled {
            let last = renderClockState.lastPresentation.load(ordering: .acquiring)
            if diagnosticDepth.frames == 0 && last <= mach_absolute_time() { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func updateTargetLatency(_ latency: Duration) {
        ringState.resize(latency: latency)
    }

    func setVolume(_ volume: Float) {
        let clamped = Self.clampedVolume(volume)
        engineLock.lock()
        defer { engineLock.unlock() }
        sourceNode.volume = clamped
    }

    @discardableResult
    func flush() -> Bool {
        ringState.reset()
        return eventBridge.clearExpectedPlaybackStart()
    }

    var bufferFill: Duration { .millisecondsClamped(ringState.fillMs) }

    var diagnosticDepth: BufferDepth { ringState.depth }

    private static func clampedVolume(_ volume: Float) -> Float {
        guard !volume.isNaN else { return 0 }
        return min(max(volume, 0), 1)
    }
}

/// The callback owns playback fields while the engine runs. The control path
/// accesses them only after the engine has stopped rendering.
private final class AudioRenderClockState: @unchecked Sendable {
    let latency = ManagedAtomic<UInt64>(0)
    let lastPresentation = ManagedAtomic<UInt64>(0)
    var latencyUs: UInt64 { latency.load(ordering: .relaxed) }
    var playing = false
    var endHostTime = CMTime.invalid
    var endTimestampUs: UInt64 = 0
}

/// One lock-free snapshot of media position and its corresponding host time.
struct AudioRenderPositionMailbox: Sendable {
    private static let empty = DoubleWord(first: 0, second: 0)
    private let position = ManagedAtomic(empty)

    func publish(timestampUs: UInt64, hostTime: UInt64) {
        position.store(
            DoubleWord(first: UInt(timestampUs), second: UInt(hostTime)), ordering: .relaxed
        )
    }

    func take() -> (timestampUs: UInt64, hostTime: UInt64?)? {
        let value = position.exchange(Self.empty, ordering: .relaxed)
        guard value != Self.empty else { return nil }
        return (UInt64(value.first), value.second == 0 ? nil : UInt64(value.second))
    }

    func clear() {
        position.store(Self.empty, ordering: .relaxed)
    }
}

/// Moves render event emission out of the AVAudioSourceNode render callback.
///
/// The render callback only publishes the latest timestamp through atomics or reports a
/// stall transition. Timeline locking, delegate callbacks, and listener fan-out run on
/// `queue` at a bounded cadence.
private final class AudioRenderEventBridge: @unchecked Sendable {
    private static let renderEventInterval: DispatchTimeInterval = .milliseconds(50)

    private weak var delegate: (any AudioRendererDelegate)?
    private let timeline: TrackTimeline
    private let pipelineBus: PipelineBus
    private let stallAttributor: PipelineStallAttributor
    weak var renderer: AudioRenderer?

    private let queue = DispatchQueue(
        label: "com.swmansion.MoQKit.AudioRenderEventBridge",
        qos: .utility
    )

    private let isClosed = ManagedAtomic<Bool>(false)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let position = AudioRenderPositionMailbox()
    private let renderEventTimer: DispatchSourceTimer
    private var trackName = "audio"
    private var stallStartedNanos: UInt64?
    private var stallCause: StallCause?

    init(
        delegate: any AudioRendererDelegate,
        timeline: TrackTimeline,
        pipelineBus: PipelineBus,
        stallAttributor: PipelineStallAttributor
    ) {
        self.delegate = delegate
        self.timeline = timeline
        self.pipelineBus = pipelineBus
        self.stallAttributor = stallAttributor

        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.renderEventTimer = timer
        queue.setSpecific(key: queueKey, value: 1)
        timer.schedule(
            deadline: .now() + Self.renderEventInterval,
            repeating: Self.renderEventInterval,
            leeway: .milliseconds(10)
        )
        timer.setEventHandler { [weak self] in
            self?.emitLatestRenderedAudio()
        }
        timer.resume()
    }

    deinit {
        close()
    }

    /// Arms the delegate to emit an audio first-frame playback-started event when the audio
    /// render callback observes a timestamp at or beyond `sourceTimestampUs`.
    func expectPlaybackStart(_ context: PlaybackStartContext) {
        guard !isClosed.load(ordering: .relaxed), let renderer else { return }
        queue.async { [weak self] in
            self?.trackName = context.trackName
        }
        delegate?.audioRenderer(renderer, didPreparePlaybackStart: context)
    }

    @discardableResult
    func clearExpectedPlaybackStart() -> Bool {
        position.clear()
        guard let renderer else { return false }
        return delegate?.audioRendererDidClearExpectedPlaybackStart(renderer) ?? false
    }

    func recordRenderedAudio(
        timestampUs: UInt64,
        hostTime: UInt64
    ) {
        position.publish(timestampUs: timestampUs, hostTime: hostTime)
    }

    func recordStall(stalled: Bool) {
        guard !isClosed.load(ordering: .relaxed) else { return }
        queue.async { [weak self] in
            guard let self,
                  !self.isClosed.load(ordering: .relaxed)
            else { return }
            let context = self.pipelineContext()
            if stalled {
                let cause = self.stallAttributor.cause(
                    trackId: context.trackId,
                    mediaKind: .audio,
                    nowNanos: context.timestampNanos,
                    fallback: .renderStall
                )
                self.stallStartedNanos = context.timestampNanos
                self.stallCause = cause
                self.pipelineBus.emit(.stallStarted(
                    context: context,
                    cause: cause
                ))
            } else if let started = self.stallStartedNanos,
                      let cause = self.stallCause {
                self.pipelineBus.emit(.stallEnded(
                    context: context,
                    cause: cause,
                    durationMillis: context.timestampNanos >= started
                        ? (context.timestampNanos - started) / 1_000_000
                        : 0
                ))
                self.stallStartedNanos = nil
                self.stallCause = nil
            }
        }
    }

    func close() {
        guard !isClosed.exchange(true, ordering: .relaxed) else { return }
        renderEventTimer.cancel()
        if DispatchQueue.getSpecific(key: queueKey) == nil {
            queue.sync {}
        }
        clearExpectedPlaybackStart()
    }

    private func emitLatestRenderedAudio() {
        guard !isClosed.load(ordering: .relaxed),
              let renderer,
              let position = position.take()
        else { return }

        let timestampUs = position.timestampUs
        timeline.onPlaybackPosition(Int64(clamping: timestampUs))
        let context = pipelineContext()
        pipelineBus.emit(.frameRendered(
            context: context,
            ptsUs: Int64(clamping: timestampUs),
            renderNanos: context.timestampNanos
        ))
        if delegate?.audioRendererHasPendingPlaybackStart(renderer) == true {
            delegate?.audioRenderer(
                renderer,
                didRenderAudioAt: timestampUs,
                hostTime: position.hostTime
            )
        }
    }

    private func pipelineContext() -> PipelineContext {
        PipelineContext(
            trackId: trackName,
            mediaKind: .audio,
            timestampNanos: DispatchTime.now().uptimeNanoseconds
        )
    }
}

// MARK: - RingState

/// Thread-safe wrapper around `PcmRing` using `os_unfair_lock`.
/// Shared between the playback queue (writes) and the audio render callback (reads).
private final class RingState: @unchecked Sendable {
    private var ringBuffer: PcmRing
    private let lock: UnsafeMutablePointer<os_unfair_lock>

    let channels: Int
    let rate: Int

    init(rate: Int, channels: Int, latency: Duration) {
        self.channels = channels
        self.rate = rate
        self.ringBuffer = PcmRing(
            rate: rate,
            channels: channels,
            policy: PcmRingPolicy(maxDurationUs: latency.microsecondsUInt64Clamped)
        )
        self.lock = .allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func write(
        timestampUs: UInt64,
        channelData: UnsafePointer<UnsafeMutablePointer<Float32>>,
        frameCount: Int
    ) -> PcmWriteResult {
        os_unfair_lock_lock(lock)
        let result = ringBuffer.write(
            timestampUs: timestampUs, channelData: channelData, frameCount: frameCount)
        os_unfair_lock_unlock(lock)
        return result
    }

    func read(
        into output: UnsafeMutableAudioBufferListPointer, frameCount: Int
    ) -> (framesRead: Int, firstTimestampUs: UInt64, endTimestampUs: UInt64) {
        os_unfair_lock_lock(lock)
        let first = ringBuffer.timestampUs
        let framesRead = ringBuffer.read(frameCount: frameCount) { channel in
            output[channel].mData!.assumingMemoryBound(to: Float32.self)
        }
        let end = ringBuffer.timestampUs
        os_unfair_lock_unlock(lock)
        return (framesRead, first, end)
    }

    func resize(latency: Duration) {
        let policy = PcmRingPolicy(maxDurationUs: latency.microsecondsUInt64Clamped)
        var storage = PcmRing.makeStorage(rate: rate, channels: channels, policy: policy)
        os_unfair_lock_lock(lock)
        ringBuffer.resize(policy: policy, storage: &storage)
        os_unfair_lock_unlock(lock)
    }

    func beginDrain() {
        os_unfair_lock_lock(lock)
        ringBuffer.beginDrain()
        os_unfair_lock_unlock(lock)
    }

    func reset() {
        os_unfair_lock_lock(lock)
        ringBuffer.reset()
        os_unfair_lock_unlock(lock)
    }

    var fillMs: Double {
        os_unfair_lock_lock(lock)
        let v = ringBuffer.fillMs
        os_unfair_lock_unlock(lock)
        return v
    }

    var depth: BufferDepth {
        os_unfair_lock_lock(lock)
        let frames = ringBuffer.length
        let bytes = UInt64(frames * channels * MemoryLayout<Float32>.size)
        let durationUs = UInt64(
            max(0, Double(frames) / Double(ringBuffer.rate) * 1_000_000)
        )
        os_unfair_lock_unlock(lock)
        return BufferDepth(frames: frames, bytes: bytes, durationUs: durationUs)
    }
}
