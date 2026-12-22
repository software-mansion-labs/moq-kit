import AVFoundation
import CoreMedia
import QuartzCore

// MARK: - VideoRenderer

protocol VideoRendererDelegate: AnyObject, Sendable {
    func videoRenderer(
        _ renderer: VideoRenderer,
        didStartPlayback context: PlaybackStartContext,
        presentationTimeUs: UInt64,
        clockTimeUs: UInt64,
        buffer: Duration
    )
}

protocol VideoSampleRendering: Sendable {
    var isReadyForMoreMediaData: Bool { get }
    var status: AVQueuedSampleBufferRenderingStatus { get }
    var error: Error? { get }
    var requiresFlushToResumeDecoding: Bool { get }
    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void)
    func stopRequestingMediaData()
    func enqueue(_ sampleBuffer: CMSampleBuffer)
    func flush(removeDisplayedImage: Bool)
}

extension VideoRenderTarget: VideoSampleRendering {}

/// Video playback pipeline: drains compressed frames from a `VideoRendererTrack` into
/// `AVSampleBufferDisplayLayer` (which handles VideoToolbox decoding internally).
///
/// The app-owned frame buffer remains the latency policy source. AVFoundation's queued
/// renderer is fed only a small decode/render lead ahead of the current media clock.
///
/// Supports seamless rendition switching via an active + pending track model:
/// - The active track feeds the display layer continuously.
/// - A pending track accumulates incoming frames in the background.
/// - The drain loop runs a rendition-switch state machine: it discards stale pending frames,
///   waits for a viable keyframe, then either cuts in seamlessly (no flush) when the
///   active track reaches that PTS, or flushes the display layer and swaps immediately
///   when the pending track is too far behind. Emergency swap fires when the active
///   track drains empty.
///
/// The player's serial queue owns frame insertion, display readiness callbacks
/// and all mutations of `activeTrack` and `pendingTrack`.
final class VideoRenderer: @unchecked Sendable {
    private let enqueueQueueKey = DispatchSpecificKey<Void>()

    // MARK: - Rendering surface

    let layer: AVSampleBufferDisplayLayer
    private let renderTarget: any VideoSampleRendering

    // MARK: - Track-switch state

    private var activeTrack: VideoRendererTrack
    private var pendingTrack: VideoRendererTrack?
    private var onTrackActivated: (() -> Void)?
    private var onTrackAborted: (() -> Void)?

    // MARK: - Queue and timing dependencies

    private let enqueueQueue: DispatchQueue
    private let timing: any MediaPlaybackClock
    private let timestampMapper: TimestampDomainMapper?
    private let pipelineBus: PipelineBus
    private let stallAttributor: PipelineStallAttributor

    // MARK: - Pipeline policies and controllers

    private let clockController = ClockRetargetController()
    private let switchController = RenditionSwitchController()
    private let recoveryController = VideoRecoveryController()
    private let ptsCorrectionThresholdUs: Int64 = 2_000_000

    // MARK: - Playback state

    private var isRunning = false
    private var timelineStarted: Bool
    private weak var delegate: (any VideoRendererDelegate)?
    private var lastKnownClockTimeUs: UInt64 = 0
    private var videoClockOffsetUs: Int64?
    private var lastSubmittedOffsetUs: Int64?
    private var isPlaybackStartEventArmed = true

    // MARK: - Stall state

    private var stallHorizon = VideoPresentationHorizon()
    private var videoStallStartedNanos: UInt64?
    private var videoStallCause: StallCause?

    // MARK: - Scheduled work

    private var pendingStallCheck: DispatchWorkItem?
    private var stallCheckGeneration: UInt64 = 0
    private var pendingDrainWakeup: DispatchWorkItem?
    private var drainWakeupGeneration: UInt64 = 0
    private var pendingSwitchTimeout: DispatchWorkItem?
    private var switchTimeoutGeneration: UInt64 = 0

    // MARK: - Diagnostic state

    private var hasLoggedFirstEnqueue = false
    private var hasLoggedNoActiveFrame = false

    init(
        timing: any MediaPlaybackClock,
        timestampMapper: TimestampDomainMapper? = nil,
        track: VideoRendererTrack,
        layer: AVSampleBufferDisplayLayer,
        delegate: any VideoRendererDelegate,
        pipelineBus: PipelineBus,
        stallAttributor: PipelineStallAttributor,
        enqueueQueue: DispatchQueue,
        renderTarget: (any VideoSampleRendering)? = nil
    ) {
        self.layer = layer
        self.renderTarget = renderTarget ?? VideoRenderTarget(layer: layer)
        self.timing = timing
        self.timestampMapper = timestampMapper
        self.pipelineBus = pipelineBus
        self.stallAttributor = stallAttributor
        self.delegate = delegate
        self.activeTrack = track
        enqueueQueue.setSpecific(key: enqueueQueueKey, value: ())
        self.enqueueQueue = enqueueQueue

        timing.attachVideoLayer(layer)
        self.timelineStarted = !timing.isVideoDriven
    }

    // MARK: - Public API

    /// Arms `requestMediaDataWhenReady` and registers the active track's data-available callback.
    func start() {
        enqueueQueue.async {
            self.isRunning = true
            self.activeTrack.setOnDataAvailable(self.makeDataAvailableCallback())
            self.armVideoEnqueue()
        }
        KitLogger.player.debug(
            "VideoRenderer started clock=\(self.timing.isVideoDriven ? "video-driven" : "audio-driven")"
        )
    }

    /// Stops requesting media data, removes track callbacks, pauses the clock if owned.
    func stop() {
        syncOnEnqueueQueue {
            KitLogger.player.debug(
                "VideoRenderer stopping clock=\(self.timing.isVideoDriven ? "video-driven" : "audio-driven"), timelineStarted=\(self.timelineStarted), bufferFillMs=\(self.activeTrack.depthMs), hasPendingTrack=\(self.pendingTrack != nil)"
            )
            isRunning = false
            activeTrack.setOnDataAvailable(nil)
            pendingTrack?.setOnDataAvailable(nil)
            pendingTrack = nil
            onTrackAborted?()
            onTrackAborted = nil
            switchController.complete()
            onTrackActivated = nil

            renderTarget.stopRequestingMediaData()
            if timing.isVideoDriven {
                timing.setRate(0)
            }
            timelineStarted = !timing.isVideoDriven
            timing.detachVideoLayer(layer)

            cancelVideoStallCheck()
            stallHorizon.reset()
            videoStallStartedNanos = nil
            videoStallCause = nil
            cancelDrainWakeup()
            cancelSwitchTimeout()
            lastKnownClockTimeUs = 0
            videoClockOffsetUs = nil
            lastSubmittedOffsetUs = nil
            isPlaybackStartEventArmed = true
            hasLoggedFirstEnqueue = false
            hasLoggedNoActiveFrame = false
        }
    }

    /// Flushes the active track's frame buffer and removes the displayed image.
    func flush() {
        syncOnEnqueueQueue {
            KitLogger.player.debug(
                "VideoRenderer flushing active track, bufferFillMs=\(self.activeTrack.depthMs)")
            activeTrack.flush()
            renderTarget.flush(removeDisplayedImage: true)
            cancelVideoStallCheck()
            stallHorizon.reset()
            cancelDrainWakeup()
            isPlaybackStartEventArmed = true
            hasLoggedNoActiveFrame = false
        }
    }

    /// Installs a pending track. The drain loop's rendition-switch state machine will
    /// decide between a seamless cut-in and a flush-and-swap, then call `performSwap`.
    /// `onActivated` is called on `enqueueQueue` at the moment of the swap.
    func setPendingTrack(
        _ track: VideoRendererTrack,
        onActivated: @escaping () -> Void,
        onAborted: @escaping () -> Void
    ) {
        enqueueQueue.async {
            guard self.isRunning else {
                onAborted()
                return
            }
            KitLogger.player.debug("VideoRenderer installed pending track for seamless switch")
            // Retire any previous pending track before replacing its callbacks.
            self.pendingTrack?.setOnDataAvailable(nil)
            self.onTrackAborted?()
            track.setBufferState(.pending)
            self.pendingTrack = track
            self.onTrackActivated = onActivated
            self.onTrackAborted = onAborted
            self.switchController.begin(
                targetTrack: track.trackName,
                nowNanos: DispatchTime.now().uptimeNanoseconds
            )
            self.emitSwitchProgress(.preparing, track: track)
            track.setOnDataAvailable(self.makeDataAvailableCallback())
            self.scheduleSwitchTimeout()
            // The reader can already have delivered its only keyframe.
            self.armVideoEnqueue()
        }
    }

    /// Called by admission on the playback queue. Coverage from the previous
    /// timestamp domain cannot decide whether a rewound keyframe is visible.
    func resetTimeline(for track: VideoRendererTrack) {
        dispatchPrecondition(condition: .onQueue(enqueueQueue))
        guard isRunning, activeTrack === track else { return }
        renderTarget.stopRequestingMediaData()
        renderTarget.flush(removeDisplayedImage: false)
        cancelDrainWakeup()
        cancelVideoStallCheck()
        stallHorizon.resetCoverage()
        lastKnownClockTimeUs = 0
        if timing.isVideoDriven {
            timing.setRate(0)
            timelineStarted = false
            videoClockOffsetUs = nil
        }
        lastSubmittedOffsetUs = nil
        emitDisplayFlush(
            reason: .timelineReset, trigger: "Video timeline reset",
            droppedFrames: 0, track: track
        )
    }

    /// Update the target buffering depth for the active track.
    func updateTargetBuffering(_ targetBuffering: Duration) {
        enqueueQueue.async {
            self.activeTrack.updateTargetBuffering(targetBuffering)
            self.pendingTrack?.updateTargetBuffering(targetBuffering)
            if self.timing.isVideoDriven, self.timelineStarted {
                self.syncClockToTargetLatency()
            }
            self.armVideoEnqueue()
        }
    }

    /// Hands the existing video layer and subscription over after audio rendering stops.
    func takeOverForVideo() {
        syncOnEnqueueQueue {
            guard isRunning, let clock = timing as? AudioDrivenClock, !clock.isVideoDriven else {
                return
            }
            renderTarget.stopRequestingMediaData()
            cancelDrainWakeup()
            cancelVideoStallCheck()
            // Keep the native decoder and its reference frames. Continue scheduling
            // in the presentation domain used by the already submitted pictures.
            videoClockOffsetUs = lastSubmittedOffsetUs
            clock.takeOverForVideo()
            timestampMapper?.setAudioTimeline(nil)
            timelineStarted = stallHorizon.latestSubmittedPTSUs != nil
            // Advance the clock before requesting more data. A full render
            // target can't ask for samples until its queued pictures are due.
            lastKnownClockTimeUs = stallHorizon.takeoverPositionUs(
                playheadUs: clock.currentTimeUs,
                targetBufferingUs: activeTrack.targetBuffering.microsecondsUInt64Clamped
            )
            clock.setRate(
                timelineStarted && !stallHorizon.isStalled ? 1 : 0,
                timeUs: lastKnownClockTimeUs
            )
            if timelineStarted { evaluateVideoStallStart() }
            armVideoEnqueue()
        }
    }

    var hasPendingPresentation: Bool {
        syncOnEnqueueQueue {
            if activeTrack.diagnosticDepth.frames > 0 { return true }
            guard let end = stallHorizon.submittedHorizonEndUs else { return false }
            return end > timing.currentTimeUs
        }
    }

    var bufferFill: Duration { syncOnEnqueueQueue { activeTrack.depth } }

    var hasPendingTrack: Bool { syncOnEnqueueQueue { pendingTrack != nil } }

    /// Use the same timestamp mapping as submission, including the offset retained
    /// after audio ends. Sampling the raw video timeline can report false latency.
    var liveTimeForStats: Int64? {
        syncOnEnqueueQueue {
            guard let edge = activeTrack.timeline.liveEdgeUs(), edge >= 0 else { return nil }
            let mapped = TimestampDomainMapper.audioTimeUs(
                videoTimeUs: UInt64(edge), offsetUs: videoOffsetUs()
            )
            return Int64(exactly: mapped)
        }
    }

    var activeDiagnosticDepth: BufferDepth {
        syncOnEnqueueQueue { activeTrack.diagnosticDepth }
    }

    // MARK: - Private: drain loop

    private func armVideoEnqueue() {
        guard isRunning else { return }
        renderTarget.requestMediaDataWhenReady(on: enqueueQueue) { [weak self] in
            guard let self, self.isRunning else { return }

            self.cancelDrainWakeup()

            guard self.recoverDisplayIfNeeded() else {
                self.renderTarget.stopRequestingMediaData()
                return
            }

            // A cold or starved active reader may have no clock progress to
            // trigger the regular cut-in loop, even with a pending keyframe ready.
            if self.activeTrack.peekFront() == nil {
                self.advancePendingTrackSwapIfNeeded()
                if self.activeTrack.peekFront() == nil {
                    self.promotePendingTrackIfReady()
                }
            }

            guard self.prepareClockForDrain() else {
                self.renderTarget.stopRequestingMediaData()
                return
            }

            while self.renderTarget.isReadyForMoreMediaData {
                self.advancePendingTrackSwapIfNeeded()

                guard let front = self.activeTrack.frontForScheduling() else {
                    self.handleNoActiveFrame()
                    return
                }

                let offset = self.videoOffsetUs()
                let playheadUs = self.currentPlaybackTimeUs()
                let sourcePlayheadUs = self.recordPlayhead(playheadUs, offsetUs: offset)
                let sample = self.displaySampleBuffer(
                    for: front.entry.item.sampleBuffer,
                    sourceTimestampUs: front.entry.timestampUs,
                    offsetUs: offset
                )
                let displayUs = MediaClockTime.timestampUs(from: sample.presentationTime)
                let durationUs = self.stallHorizon.durationUs(
                    at: displayUs,
                    sampleDurationUs: VideoPresentationHorizon.sampleDurationUs(sample.sampleBuffer),
                    frontFrameIntervalUs: front.intervalUs
                )
                let nextDisplayUs = front.intervalUs.map { intervalUs in
                    TimestampDomainMapper.audioTimeUs(
                        videoTimeUs: front.entry.timestampUs + intervalUs, offsetUs: offset
                    )
                }
                let decision = VideoDrainPolicy.decide(
                    presentationUs: displayUs,
                    durationUs: durationUs,
                    playheadUs: playheadUs,
                    leadUs: VideoDrainPolicy.renderLeadUs(intervalUs: front.intervalUs),
                    latestSubmittedPTSUs: self.stallHorizon.latestSubmittedPTSUs,
                    videoDriven: self.timing.isVideoDriven,
                    stalled: self.stallHorizon.isStalled,
                    nextPresentationUs: nextDisplayUs,
                    sourceOrder: front.sourceOrder
                )
                if case .wait(let delayUs) = decision {
                    self.renderTarget.stopRequestingMediaData()
                    self.scheduleDrainWakeup(afterUs: delayUs)
                    self.evaluateVideoStallStart()
                    return
                }

                guard let dequeue = self.activeTrack.dequeue(expected: front.entry) else {
                    continue
                }
                let playable: Bool
                let submissionPlayheadUs: UInt64
                let immediate: Bool
                switch decision {
                case .submit(let display):
                    playable = display
                    immediate = false
                    submissionPlayheadUs = playheadUs
                case .displayImmediately:
                    playable = true
                    immediate = true
                    submissionPlayheadUs = playheadUs
                case .reanchor(let positionUs):
                    self.lastKnownClockTimeUs = positionUs
                    self.timing.setRate(0, timeUs: positionUs)
                    self.stallHorizon.resetCoverage()
                    playable = true
                    immediate = false
                    submissionPlayheadUs = positionUs
                    self.recordPlayhead(positionUs, offsetUs: offset)
                case .wait:
                    preconditionFailure("Wait is handled before dequeue")
                }
                self.enqueueActiveFrame(
                    dequeue, sample: sample, playable: playable, immediate: immediate,
                    playheadUs: submissionPlayheadUs, sourcePlayheadUs: sourcePlayheadUs,
                    durationUs: durationUs
                )
            }

            self.evaluateVideoStallStart()
        }
    }

    private func prepareClockForDrain() -> Bool {
        if let delayUs = activeTrack.prepareForDrain(nowUs: DispatchTime.now().uptimeNanoseconds / 1_000) {
            scheduleDrainWakeup(afterUs: delayUs)
            return false
        }
        guard timing.isVideoDriven else { return true }

        if !timelineStarted {
            return startClockIfReady()
        }

        guard !stallHorizon.isStalled else { return true }
        syncClockToTargetLatency()
        return true
    }

    private func syncOnEnqueueQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: enqueueQueueKey) != nil {
            return try body()
        }
        return try enqueueQueue.sync(execute: body)
    }

    private func advancePendingTrackSwapIfNeeded() {
        guard let pending = pendingTrack else { return }

        let sourcePlayheadUs = currentSourceVideoTimeUs()

        if case .abort = switchController.onTime(
            nowNanos: DispatchTime.now().uptimeNanoseconds
        ) {
            abortPendingSwitch()
            return
        }

        if case .preparing = switchController.state {
            discardStalePendingFrames(from: pending, sourcePlayheadUs: sourcePlayheadUs)
            if let keyframePts = pending.firstKeyframePts {
                let decision = switchController.onKeyframeAvailable(
                    activePtsUs: sourcePlayheadUs,
                    keyframePtsUs: keyframePts
                )
                if decision == .flushSwap {
                    emitSwitchProgress(.flushSwap, track: pending)
                } else {
                    emitSwitchProgress(.cutIn, track: pending)
                }
            }
        }

        switch switchController.onActiveProgress(sourcePlayheadUs) {
        case .cutIn:
            // Whole-GOP eviction may have replaced the keyframe we planned to use.
            guard let keyframePts = pending.firstKeyframePts, keyframePts <= sourcePlayheadUs else {
                return
            }
            pending.discardNonKeyframesBeforePts(keyframePts)
            pending.setBufferState(.playing)
            performSwap(to: pending)
        case .flushSwap:
            let dropped = activeTrack.diagnosticDepth.frames
            renderTarget.flush(removeDisplayedImage: true)
            cancelVideoStallCheck()
            stallHorizon.resetCoverage()
            emitDisplayFlush(
                reason: .renditionSwitch,
                trigger: "rendition timestamp domains require flush",
                droppedFrames: dropped,
                track: pending
            )
            if let keyframePts = pending.firstKeyframePts {
                pending.discardNonKeyframesBeforePts(keyframePts)
            }
            pending.setBufferState(.playing)
            performSwap(to: pending)
        case .wait, .abort:
            break
        }
    }

    private func discardStalePendingFrames(
        from pending: VideoRendererTrack,
        sourcePlayheadUs: UInt64
    ) {
        while let front = pending.peekFront(),
            !front.isKeyframe,
            switchController.shouldDiscardPendingDelta(
                activePtsUs: sourcePlayheadUs,
                framePtsUs: front.timestampUs
            )
        {
            pending.discardFront()
        }
    }

    private func enqueueActiveFrame(
        _ dequeue: VideoRendererTrack.DequeueResult,
        sample displaySample: (sampleBuffer: CMSampleBuffer, presentationTime: CMTime, offsetUs: Int64?),
        playable: Bool,
        immediate: Bool,
        playheadUs: UInt64,
        sourcePlayheadUs: UInt64,
        durationUs: UInt64
    ) {
        let entry = dequeue.entry

        if immediate {
            setSampleAttachment(kCMSampleAttachmentKey_DisplayImmediately, on: displaySample.sampleBuffer)
        }
        if !playable {
            setSampleAttachment(kCMSampleAttachmentKey_DoNotDisplay, on: displaySample.sampleBuffer)
            let referenceUs = Int64(clamping: sourcePlayheadUs)
            let dropDiagnostics = FrameDropDiagnostics(
                decision: .staleVsPlayback(
                    reference: .playhead,
                    referenceTimestampUs: referenceUs,
                    timestampDeltaUs: Int64(clamping: entry.timestampUs) - referenceUs,
                    toleranceUs: durationUs
                ),
                playheadUs: referenceUs,
                bufferDepthBefore: dequeue.depthBefore,
                bufferDepthAfter: dequeue.depthAfter,
                bufferLimits: activeTrack.bufferLimits
            )
            pipelineBus.emit(.frameDropped(
                context: pipelineContext(
                    for: activeTrack,
                    dropDiagnostics: dropDiagnostics
                ),
                stage: .renderer,
                reason: .staleVsPlayback,
                ptsUs: Int64(clamping: entry.timestampUs),
                count: 1
            ))
        }

        pipelineBus.emit(.decoderInputQueued(
            context: pipelineContext(for: activeTrack),
            ptsUs: Int64(clamping: entry.timestampUs)
        ))
        renderTarget.enqueue(displaySample.sampleBuffer)
        if playable {
            activeTrack.recordSubmittedSource(entry.timestampUs, immediate: immediate)
            lastSubmittedOffsetUs = displaySample.offsetUs
            pipelineBus.emit(.frameRendered(
                context: pipelineContext(for: activeTrack),
                ptsUs: Int64(clamping: entry.timestampUs),
                renderNanos: DispatchTime.now().uptimeNanoseconds
            ))
            let submissionDecision = stallHorizon.recordSubmission(
                presentationTimeUs: immediate
                    ? playheadUs : MediaClockTime.timestampUs(from: displaySample.presentationTime),
                durationUs: durationUs,
                playheadUs: playheadUs
            )
            switch submissionDecision {
            case .ignored, .horizonExtended:
                break
            case .stallEnded:
                endVideoStall()
            }
        }
        hasLoggedNoActiveFrame = false
        if playable {
            emitPlaybackStartIfArmed(
                sourceTimestampUs: entry.timestampUs,
                presentationTimeUs: MediaClockTime.timestampUs(from: displaySample.presentationTime),
                buffer: activeTrack.depth
            )
        }
        if !hasLoggedFirstEnqueue {
            hasLoggedFirstEnqueue = true
            KitLogger.player.debug(
                "VideoRenderer enqueued first frame sourceTimestampUs=\(entry.timestampUs), presentationTimeUs=\(MediaClockTime.timestampUs(from: displaySample.presentationTime)), playable=\(playable), bufferFillMs=\(self.activeTrack.depthMs)"
            )
        }
    }

    private func emitPlaybackStartIfArmed(
        sourceTimestampUs: UInt64,
        presentationTimeUs: UInt64,
        buffer: Duration
    ) {
        guard isPlaybackStartEventArmed else { return }
        isPlaybackStartEventArmed = false

        let context = PlaybackStartContext(
            kind: .video,
            trackName: activeTrack.trackName,
            sourceTimestampUs: sourceTimestampUs,
            targetBuffering: activeTrack.targetBuffering,
            trackEpoch: activeTrack.trackEpoch
        )

        delegate?.videoRenderer(
            self,
            didStartPlayback: context,
            presentationTimeUs: presentationTimeUs,
            clockTimeUs: max(timing.currentTimeUs, presentationTimeUs),
            buffer: buffer
        )
    }

    private func startClockIfReady() -> Bool {
        guard activeTrack.state == VideoRendererTrack.State.playing else {
            return false
        }
        guard let targetUs = activeTrack.bufferedTargetUs(starting: true) else { return false }
        let startUs = TimestampDomainMapper.audioTimeUs(
            videoTimeUs: targetUs, offsetUs: videoOffsetUs()
        )

        timelineStarted = true
        lastKnownClockTimeUs = startUs
        timing.setRate(stallHorizon.isStalled ? 0 : 1, timeUs: startUs)
        KitLogger.player.debug(
            "VideoRenderer started video-driven clock displayStartUs=\(startUs), bufferFillMs=\(self.activeTrack.depthMs)"
        )
        return true
    }

    private func syncClockToTargetLatency() {
        guard !stallHorizon.isStalled else { return }
        guard let targetUs = activeTrack.bufferedTargetUs(starting: false) else { return }
        let desiredPlayheadUs = TimestampDomainMapper.audioTimeUs(
            videoTimeUs: targetUs, offsetUs: videoOffsetUs()
        )
        let currentPlayheadUs = currentPlaybackTimeUs()

        let decision = clockController.decision(
            currentUs: currentPlayheadUs,
            targetUs: desiredPlayheadUs
        )
        pipelineBus.emit(.clockRetarget(
            context: pipelineContext(for: activeTrack),
            decision: decision
        ))
        switch decision {
        case .noOp:
            timing.setRate(1.0)
        case .jump(let positionUs):
            let target = UInt64(max(0, positionUs))
            lastKnownClockTimeUs = target
            timing.setRate(1.0, timeUs: target)
        case .nudge(let rate):
            timing.setRate(rate)
        }
    }

    private func handleNoActiveFrame() {
        renderTarget.stopRequestingMediaData()
        if !hasLoggedNoActiveFrame {
            hasLoggedNoActiveFrame = true
        }

        // Emergency swap: active drained completely but pending has a keyframe.
        if promotePendingTrackIfReady() {
            armVideoEnqueue()
            return
        }

        evaluateVideoStallStart()
    }

    private func evaluateVideoStallStart() {
        let playheadUs = currentPlaybackTimeUs()
        recordPlayhead(playheadUs, offsetUs: videoOffsetUs())
        switch stallHorizon.evaluateStallStart(at: playheadUs) {
        case .buffering:
            cancelVideoStallCheck()
        case .wait(let delayUs):
            scheduleVideoStallCheck(afterUs: delayUs)
        case .beginStall:
            cancelVideoStallCheck()
            beginVideoStall()
        case .alreadyStalled:
            cancelVideoStallCheck()
        }
    }

    private func scheduleVideoStallCheck(afterUs delayUs: UInt64) {
        cancelVideoStallCheck()
        let generation = stallCheckGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.stallCheckGeneration == generation else { return }
            self.pendingStallCheck = nil
            self.evaluateVideoStallStart()
        }
        pendingStallCheck = workItem
        let wallDelayUs = VideoPresentationHorizon.conservativeWallDelayUs(
            mediaDelayUs: delayUs,
            maxClockRate: timing.isVideoDriven ? PipelinePolicies.clock.maxRate : 1.0
        )
        enqueueQueue.asyncAfter(
            deadline: .now() + Double(wallDelayUs) / 1_000_000.0,
            execute: workItem
        )
    }

    private func cancelVideoStallCheck() {
        pendingStallCheck?.cancel()
        pendingStallCheck = nil
        stallCheckGeneration &+= 1
    }

    private func beginVideoStall() {
        if timing.isVideoDriven {
            timing.setRate(0)
            cancelDrainWakeup()
            if activeTrack.frontForScheduling() != nil {
                enqueueQueue.async { self.armVideoEnqueue() }
            }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let cause = stallAttributor.cause(
            trackId: activeTrack.trackName,
            mediaKind: .video,
            nowNanos: now,
            fallback: pendingTrack == nil ? .renderStall : .switchStall
        )
        videoStallStartedNanos = now
        videoStallCause = cause
        pipelineBus.emit(.stallStarted(
            context: pipelineContext(for: activeTrack),
            cause: cause
        ))
    }

    private func endVideoStall() {
        if timing.isVideoDriven {
            timing.setRate(1.0)
        }
        if let started = videoStallStartedNanos, let cause = videoStallCause {
            let now = DispatchTime.now().uptimeNanoseconds
            pipelineBus.emit(.stallEnded(
                context: pipelineContext(for: activeTrack),
                cause: cause,
                durationMillis: now >= started ? (now - started) / 1_000_000 : 0
            ))
        }
        videoStallStartedNanos = nil
        videoStallCause = nil
    }

    @discardableResult
    private func promotePendingTrackIfReady() -> Bool {
        guard let pending = pendingTrack,
            pending.peekFront()?.isKeyframe == true
        else {
            return false
        }

        pending.setBufferState(.playing)
        performSwap(to: pending)
        return true
    }

    private func cancelDrainWakeup() {
        pendingDrainWakeup?.cancel()
        pendingDrainWakeup = nil
        drainWakeupGeneration &+= 1
    }

    private func scheduleDrainWakeup(afterUs delayUs: UInt64) {
        cancelDrainWakeup()
        let generation = drainWakeupGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.drainWakeupGeneration == generation else { return }
            self.pendingDrainWakeup = nil
            self.armVideoEnqueue()
        }
        pendingDrainWakeup = workItem
        enqueueQueue.asyncAfter(
            deadline: .now() + Double(delayUs) / 1_000_000.0,
            execute: workItem
        )
    }

    private func currentPlaybackTimeUs() -> UInt64 {
        let clockTimeUs = timing.currentTimeUs
        guard timing.isVideoDriven else { return clockTimeUs }
        lastKnownClockTimeUs = max(lastKnownClockTimeUs, clockTimeUs)
        return lastKnownClockTimeUs
    }

    private func currentSourceVideoTimeUs() -> UInt64 {
        recordPlayhead(currentPlaybackTimeUs(), offsetUs: videoOffsetUs())
    }

    @discardableResult
    private func recordPlayhead(_ playbackUs: UInt64, offsetUs: Int64?) -> UInt64 {
        let sourceUs = TimestampDomainMapper.videoTimeUs(audioTimeUs: playbackUs, offsetUs: offsetUs)
        activeTrack.timeline.onPlaybackPosition(Int64(clamping: sourceUs))
        return sourceUs
    }

    private func videoOffsetUs() -> Int64? {
        if timing.isVideoDriven { return videoClockOffsetUs }
        return timestampMapper?.videoOffsetUs(thresholdUs: ptsCorrectionThresholdUs)
    }

    /// Atomically promotes `newTrack` to active, fires `onTrackActivated`, and re-registers
    /// the data-available callback. Must be called on `enqueueQueue`.
    private func performSwap(to newTrack: VideoRendererTrack) {
        activeTrack.setOnDataAvailable(nil)
        activeTrack = newTrack
        timestampMapper?.setVideoTimeline(newTrack.timeline)
        pendingTrack = nil
        switchController.complete()
        cancelSwitchTimeout()
        isPlaybackStartEventArmed = true
        newTrack.setOnDataAvailable(makeDataAvailableCallback())
        KitLogger.player.debug("VideoRenderer: swapped to pending track")
        emitSwitchProgress(.steady, track: newTrack)
        onTrackActivated?()
        onTrackActivated = nil
        onTrackAborted = nil
    }

    private func cancelSwitchTimeout() {
        pendingSwitchTimeout?.cancel()
        pendingSwitchTimeout = nil
        switchTimeoutGeneration &+= 1
    }

    private func scheduleSwitchTimeout() {
        cancelSwitchTimeout()
        let generation = switchTimeoutGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.switchTimeoutGeneration == generation else { return }
            self.pendingSwitchTimeout = nil
            self.advancePendingTrackSwapIfNeeded()
        }
        pendingSwitchTimeout = work
        enqueueQueue.asyncAfter(
            deadline: .now() + Double(PipelinePolicies.switch.keyframeTimeoutUs) / 1_000_000,
            execute: work
        )
    }

    private func abortPendingSwitch() {
        guard let pending = pendingTrack else { return }
        pending.setOnDataAvailable(nil)
        pending.flush()
        pendingTrack = nil
        cancelSwitchTimeout()
        emitSwitchProgress(.aborted, track: pending)
        onTrackAborted?()
        onTrackAborted = nil
        onTrackActivated = nil
    }

    private func recoverDisplayIfNeeded() -> Bool {
        guard renderTarget.status == .failed
                || renderTarget.requiresFlushToResumeDecoding
        else { return true }

        let trigger = renderTarget.error?.localizedDescription
            ?? "AVFoundation requires a display flush"
        let attempt = recoveryController.onFailure(trigger: trigger)
        let context = pipelineContext(for: activeTrack)
        pipelineBus.emit(.decoderRecovery(
            context: context,
            attempt: attempt.attempt,
            step: attempt.step,
            trigger: attempt.trigger
        ))

        guard attempt.step == .flush else {
            pipelineBus.emit(.transportClosed(
                context: context,
                error: PipelineError(code: "video-renderer-failed", message: trigger)
            ))
            return false
        }

        let dropped = activeTrack.diagnosticDepth.frames
        renderTarget.flush(removeDisplayedImage: false)
        let reset: TimelineDecision<VideoRendererSample> =
            activeTrack.timeline.requestReset()
        activeTrack.flush()
        cancelVideoStallCheck()
        stallHorizon.resetCoverage()
        if case .reset(_, let epoch, _, _) = reset {
            pipelineBus.emit(.discontinuity(
                context: context,
                epoch: epoch,
                reason: .localReset
            ))
        }
        emitDisplayFlush(
            reason: .decoderRecovery,
            trigger: trigger,
            droppedFrames: dropped,
            track: activeTrack
        )
        return true
    }

    private func emitDisplayFlush(
        reason: DecoderFlushReason,
        trigger: String,
        droppedFrames: Int,
        track: VideoRendererTrack
    ) {
        pipelineBus.emit(.decoderFlushed(
            context: pipelineContext(for: track),
            reason: reason,
            trigger: trigger,
            droppedFrames: droppedFrames
        ))
    }

    private func emitSwitchProgress(_ phase: SwitchPhase, track: VideoRendererTrack) {
        pipelineBus.emit(.switchProgress(
            context: pipelineContext(for: track),
            phase: phase
        ))
    }

    private func pipelineContext(
        for track: VideoRendererTrack,
        dropDiagnostics: FrameDropDiagnostics? = nil
    ) -> PipelineContext {
        PipelineContext(
            trackId: track.trackName,
            mediaKind: .video,
            timestampNanos: DispatchTime.now().uptimeNanoseconds,
            dropDiagnostics: dropDiagnostics
        )
    }

    /// Returns the closure registered with each track's `setOnDataAvailable`.
    private func makeDataAvailableCallback() -> () -> Void {
        let queue = enqueueQueue
        return { [weak self] in
            queue.async {
                guard let self else { return }
                self.armVideoEnqueue()
            }
        }
    }

    private func displaySampleBuffer(
        for sampleBuffer: CMSampleBuffer,
        sourceTimestampUs: UInt64,
        offsetUs: Int64?
    ) -> (sampleBuffer: CMSampleBuffer, presentationTime: CMTime, offsetUs: Int64?) {
        let sourceTime = CMTime(value: CMTimeValue(sourceTimestampUs), timescale: 1_000_000)
        guard let offset = offsetUs
        else {
            return (sampleBuffer, sourceTime, nil)
        }
        let correctedTimestampUs = TimestampDomainMapper.audioTimeUs(
            videoTimeUs: sourceTimestampUs,
            offsetUs: offset)
        guard correctedTimestampUs != sourceTimestampUs else { return (sampleBuffer, sourceTime, nil) }

        guard
            let retimed = Self.copySampleBuffer(
                sampleBuffer,
                shiftingTimingByUs: offset)
        else {
            return (sampleBuffer, sourceTime, nil)
        }

        return (
            retimed,
            CMTime(value: CMTimeValue(correctedTimestampUs), timescale: 1_000_000),
            offset
        )
    }

    private static func copySampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        shiftingTimingByUs correctionUs: Int64
    ) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo()
        let timingStatus = CMSampleBufferGetSampleTimingInfo(
            sampleBuffer,
            at: 0,
            timingInfoOut: &timing
        )
        guard timingStatus == noErr, timing.presentationTimeStamp.isValid else { return nil }

        let correction = CMTime(value: CMTimeValue(correctionUs), timescale: 1_000_000)
        timing.presentationTimeStamp = CMTimeAdd(timing.presentationTimeStamp, correction)
        if timing.decodeTimeStamp.isValid {
            timing.decodeTimeStamp = CMTimeAdd(timing.decodeTimeStamp, correction)
        }

        var retimed: CMSampleBuffer?
        let copyStatus = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &retimed
        )
        guard copyStatus == noErr else { return nil }
        return retimed
    }

    private func setSampleAttachment(_ attachment: CFString, on sampleBuffer: CMSampleBuffer) {
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: true)
        else { return }

        let dictPtr = CFArrayGetValueAtIndex(attachments, 0)
        let mutableDict = unsafeBitCast(dictPtr, to: CFMutableDictionary.self)

        let key = Unmanaged.passUnretained(attachment).toOpaque()
        let value = Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        CFDictionarySetValue(mutableDict, key, value)
    }
}
