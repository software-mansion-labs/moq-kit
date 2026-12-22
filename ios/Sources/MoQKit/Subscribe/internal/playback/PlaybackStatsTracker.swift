import Foundation

struct PlaybackStartContext: Sendable {
    let kind: MediaFrameKind
    let trackName: String
    let sourceTimestampUs: UInt64
    let targetBuffering: Duration
    let trackEpoch: TrackEpoch
}

/// Owns playback statistics state and emits playback-lifecycle events at the same
/// call site that mutates state. The bulky counters and timing state live in focused
/// helpers; this type remains the facade used by Player, PlaybackController, and renderers.
///
/// Thread safety: mutable helper state is guarded by `lock`, except for the audio
/// first-sample handoff, which uses its own gate so the render callback can keep a
/// non-locking pending-start probe.
final class PlaybackStatsTracker: @unchecked Sendable {
    private let lock = UnfairLock()
    private let wallClock: any PlaybackWallClock
    private let events: PlayerEventHub
    private let audioStartHandoff = AudioPlaybackStartHandoff()
    private var pipelineObservation: PipelineObserverHandle?

    private var lifecycle = PlaybackLifecycleState()
    private var samples = PlaybackSampleStats()
    private var statsPublisher = PlaybackStatsPublisher()
    private var lastPlayingVideo: PlayerTrackPlayingEvent?

    init(
        events: PlayerEventHub,
        wallClock: any PlaybackWallClock = HostPlaybackWallClock(),
        pipelineBus: PipelineBus? = nil
    ) {
        self.events = events
        self.wallClock = wallClock
        self.pipelineObservation = pipelineBus?.observe { [weak self] event in
            self?.consumePipelineEvent(event)
        }
    }

    // MARK: - Session lifecycle

    /// Called from `Player.play()` together with `events.emit(.playbackRequest, ...)`.
    /// Records the request time used to derive TTFF, and resets per-session counters.
    func beginSession(rebufferKind: MediaFrameKind) {
        let instant = nowInstant()
        lock.withLock {
            samples.reset()
            lifecycle.beginSession(rebufferKind: rebufferKind, at: instant)
            lastPlayingVideo = nil
        }
        audioStartHandoff.clear()
    }

    /// Called on permanent teardown — fully resets state and notifies subscribers with
    /// an empty snapshot.
    func reset() {
        lock.withLock {
            lifecycle.reset()
            samples.reset()
            lastPlayingVideo = nil
            statsPublisher.reset()
        }
        audioStartHandoff.clear()
    }

    /// Closes out any in-flight stall — used by Player when emitting playbackEnd /
    /// playerDestroy so rebufferingRatio doesn't accrue indefinitely.
    func closeOutInFlightStalls() {
        let instant = nowInstant()
        lock.withLock {
            lifecycle.closeOutInFlightStalls(at: instant)
        }
    }

    // MARK: - Track lifecycle (called by PlaybackController)

    func emitSubscribeStart(kind: MediaFrameKind, trackName: String, trackEpoch: TrackEpoch) {
        events.emit(
            .trackSubscribeStart(
                trackEvent(kind: kind, trackName: trackName, trackEpoch: trackEpoch)
            )
        )
        let instant = nowInstant()
        lock.withLock {
            lifecycle.recordSubscribeStart(
                kind: kind,
                trackName: trackName,
                trackEpoch: trackEpoch,
                at: instant
            )
        }
    }

    func emitSubscribeError(
        kind: MediaFrameKind,
        trackName: String,
        message: String,
        trackEpoch: TrackEpoch
    ) {
        events.emit(
            .trackSubscribeError(
                PlayerTrackErrorEvent(
                    track: trackEvent(kind: kind, trackName: trackName, trackEpoch: trackEpoch),
                    message: message
                )
            )
        )
        lock.withLock {
            lifecycle.recordSubscribeError(
                kind: kind,
                message: message,
                trackEpoch: trackEpoch
            )
        }
    }

    func emitSubscribeEnd(kind: MediaFrameKind, trackName: String, trackEpoch: TrackEpoch) {
        events.emit(
            .trackSubscribeEnd(
                trackEvent(kind: kind, trackName: trackName, trackEpoch: trackEpoch)
            )
        )
    }

    /// Called by an ingest task on the first accepted/decoded frame. Emits `.trackReady`
    /// and updates TTFF / switch milestones.
    func emitTrackReady(
        kind: MediaFrameKind,
        trackName: String,
        trackEpoch: TrackEpoch,
        sourceTimestampUs: UInt64,
        targetBuffering: Duration,
        keyframe: Bool,
        payloadBytes: Int
    ) {
        events.emit(
            .trackReady(
                PlayerTrackReadyEvent(
                    track: trackEvent(kind: kind, trackName: trackName, trackEpoch: trackEpoch),
                    sourceTimestampUs: sourceTimestampUs,
                    targetBuffering: targetBuffering,
                    keyframe: keyframe,
                    payloadBytes: UInt64(max(0, payloadBytes))
                )
            )
        )
        let instant = nowInstant()
        lock.withLock {
            lifecycle.recordTrackReady(
                kind: kind,
                trackEpoch: trackEpoch,
                at: instant
            )
        }
    }

    /// Emits `.trackSwitch` — called by audio ingest on first frame after a switch
    /// and by the video renderer when it cuts over to the pending track.
    func emitTrackSwitch(kind: MediaFrameKind, trackName: String, trackEpoch: TrackEpoch) {
        events.emit(
            .trackSwitch(
                trackEvent(kind: kind, trackName: trackName, trackEpoch: trackEpoch)
            )
        )
        let instant = nowInstant()
        lock.withLock {
            lifecycle.recordTrackSwitch(kind: kind, at: instant)
        }
    }

    func emitDecodeError(kind: MediaFrameKind, trackName: String, message: String) {
        events.emit(
            .decodeError(
                PlayerTrackErrorEvent(
                    track: trackEvent(kind: kind, trackName: trackName),
                    message: message
                )
            )
        )
    }

    /// Emits `.playbackEnd`. Player calls this on permanent teardown; the pipeline
    /// coordinator task calls this when all upstream tracks end naturally.
    func emitPlaybackEnd(reason: String? = nil) {
        events.emit(.playbackEnd(PlayerPlaybackEndEvent(reason: reason)))
    }

    /// Subscribe to all events.
    func subscribeEvents(
        _ listener: @escaping @MainActor @Sendable (PlayerEvent) -> Void
    ) -> PlayerEventSubscription {
        events.subscribe(listener)
    }

    // MARK: - Stalls

    func noteStall(kind: MediaFrameKind, trackName: String? = nil, stalled: Bool) {
        let instant = nowInstant()
        let change = lock.withLock {
            lifecycle.recordStall(kind: kind, stalled: stalled, at: instant)
        }

        guard let change else { return }
        let track = trackEvent(kind: change.kind, trackName: trackName)
        events.emit(change.stalled ? .trackStallStart(track) : .trackStallEnd(track))
        if change.rebufferChanged {
            events.emit(change.stalled ? .rebufferStart(track) : .rebufferEnd(track))
        }
    }

    func videoTookOver(audioTrackName: String) {
        let instant = nowInstant()
        let update = lock.withLock {
            let video = lastPlayingVideo
            let change = lifecycle.videoTookOver(hasPlayingVideo: video != nil, at: instant)
            return (change, video)
        }
        guard let change = update.0 else { return }
        let audio = trackEvent(kind: .audio, trackName: audioTrackName)
        if change.endedAudioStall { events.emit(.trackStallEnd(audio)) }
        if change.endedAudioRebuffer { events.emit(.rebufferEnd(audio)) }
        if change.startPlayback, let video = update.1 { events.emit(.playbackStart(video)) }
        if change.startedVideoRebuffer {
            events.emit(.rebufferStart(update.1?.track ?? trackEvent(kind: .video)))
        }
    }

    // MARK: - First-frame playback handoff (audio)

    func armAudioPlaybackStart(_ context: PlaybackStartContext) {
        audioStartHandoff.prepare(context)
    }

    func armAudioPlaybackStart(
        trackName: String,
        sourceTimestampUs: UInt64,
        targetBuffering: Duration,
        trackEpoch: TrackEpoch
    ) {
        armAudioPlaybackStart(
            PlaybackStartContext(
                kind: .audio,
                trackName: trackName,
                sourceTimestampUs: sourceTimestampUs,
                targetBuffering: targetBuffering,
                trackEpoch: trackEpoch
            )
        )
    }

    func disarmAudioPlaybackStartAndReportPending() -> Bool {
        audioStartHandoff.clearAndReportPending()
    }

    var isAudioPlaybackStartArmed: Bool {
        audioStartHandoff.hasPendingPlaybackStart
    }

    /// Called from the audio render-event bridge queue after `AudioRenderEventBridge`
    /// has lifted us off the realtime audio thread. Locks, listener fan-out, and event
    /// emission are safe here.
    func audioPlaybackStarted(
        timestampUs: UInt64,
        hostTime: UInt64?
    ) {
        guard let context = audioStartHandoff.consumeIfRendered(timestampUs: timestampUs)
        else { return }

        emitTrackPlaying(
            context: context,
            output: .audio(
                PlayerAudioPlaybackOutput(
                    timestampUs: timestampUs,
                    hostTime: hostTime
                )
            )
        )
    }

    /// Called from the video display-link observer on first visible frame.
    func videoPlaybackStarted(
        context: PlaybackStartContext,
        presentationTimeUs: UInt64,
        clockTimeUs: UInt64,
        buffer: Duration
    ) {
        emitTrackPlaying(
            context: context,
            output: .video(
                PlayerVideoPlaybackOutput(
                    presentationTimeUs: presentationTimeUs,
                    clockTimeUs: clockTimeUs,
                    buffer: buffer
                )
            )
        )
    }

    private func emitTrackPlaying(
        context: PlaybackStartContext,
        output: PlayerTrackPlaybackOutput
    ) {
        let event = PlayerTrackPlayingEvent(
            track: trackEvent(
                kind: context.kind,
                trackName: context.trackName,
                trackEpoch: context.trackEpoch
            ),
            sourceTimestampUs: context.sourceTimestampUs,
            targetBuffering: context.targetBuffering,
            output: output
        )
        events.emit(.trackPlaying(event))

        let instant = nowInstant()
        let shouldEmitPlaybackStart = lock.withLock {
            if context.kind == .video { lastPlayingVideo = event }
            if context.trackEpoch == 1 {
                return lifecycle.recordFirstPlay(context: context, at: instant)
            }
            lifecycle.recordSwitchPlaying(context: context, at: instant)
            return lifecycle.markPlaybackStarted(kind: context.kind)
        }
        if shouldEmitPlaybackStart {
            events.emit(.playbackStart(event))
        }
    }

    // MARK: - FPS / dropped frames

    func recordVideoFrameDisplayed() {
        lock.withLock {
            let now = nowNs()
            samples.recordVideoFrameDisplayed(now: now)
        }
    }

    func recordVideoFrameDropped() {
        lock.withLock {
            samples.recordVideoFrameDropped()
        }
    }

    func recordAudioFramesDropped(_ count: Int) {
        lock.withLock {
            samples.recordAudioFramesDropped(count)
        }
    }

    private func consumePipelineEvent(_ event: PipelineEvent) {
        switch event {
        case .frameArrived(let context, let ptsUs, _, _, let bytes):
            lock.withLock {
                samples.onMediaFrame(
                    kind: context.mediaKind.mediaFrameKind,
                    ptsUs: UInt64(clamping: ptsUs),
                    bytes: bytes,
                    now: context.timestampNanos
                )
            }
        case .frameRendered(let context, _, _):
            if context.mediaKind == .video {
                recordVideoFrameDisplayed()
            }
        case .frameDropped(let context, _, _, _, _, let count, _):
            guard count > 0 else { return }
            switch context.mediaKind {
            case .audio:
                recordAudioFramesDropped(count)
            case .video:
                lock.withLock {
                    for _ in 0..<count {
                        samples.recordVideoFrameDropped()
                    }
                }
            }
        case .stallStarted(let context, _):
            noteStall(
                kind: context.mediaKind.mediaFrameKind,
                trackName: context.trackId,
                stalled: true
            )
        case .stallEnded(let context, _, _):
            noteStall(
                kind: context.mediaKind.mediaFrameKind,
                trackName: context.trackId,
                stalled: false
            )
        default:
            break
        }
    }

    // MARK: - Arrival samples

    func onMediaTrackStarted(kind: MediaFrameKind) {
        lock.withLock {
            samples.onMediaTrackStarted(kind: kind)
        }
    }

    func onMediaFrame(kind: MediaFrameKind, frame: MediaFrame) {
        lock.withLock {
            let now = nowNs()
            samples.onMediaFrame(kind: kind, ptsUs: frame.timestampUs, bytes: frame.payload.count, now: now)
        }
    }

    func onMediaDiscontinuity(kind: MediaFrameKind, gapUs: UInt64) {
        lock.withLock {
            samples.onMediaDiscontinuity(kind: kind, gapUs: gapUs)
        }
    }

    // MARK: - Stats

    /// Combines sampled latency/buffer values supplied by the pipeline with all
    /// tracker-owned counters into a single `PlaybackStats`.
    func getStats(
        audioLatency: Duration?,
        videoLatency: Duration?,
        audioRingBuffer: Duration?,
        videoJitterBuffer: Duration?
    ) -> PlaybackStats {
        lock.withLock {
            let instant = nowInstant()
            return makeStatsLocked(
                audioLatency: audioLatency,
                videoLatency: videoLatency,
                audioRingBuffer: audioRingBuffer,
                videoJitterBuffer: videoJitterBuffer,
                instant: instant
            )
        }
    }

    /// Called by `Player` on its 1 Hz sampling tick. Replaces the latest stats, recomputes
    /// the full snapshot, and pushes to all stats listeners.
    func publishStats(_ pipelineStats: PlaybackStats) {
        lock.withLock {
            let stats = makeStatsLocked(pipeline: pipelineStats, instant: nowInstant())
            statsPublisher.publishStats(pipelineStats, snapshot: stats)
        }
    }

    func currentStats() -> PlaybackStats {
        lock.withLock {
            let instant = nowInstant()
            return makeStatsLocked(pipeline: statsPublisher.currentStats, instant: instant)
        }
    }

    func removeStatsListeners() {
        let removed = lock.withLock { statsPublisher.takeListeners() }
        withExtendedLifetime(removed) {}
    }

    func subscribeStats(
        _ listener: @escaping PlaybackStatsListener
    ) -> PlayerEventSubscription {
        let id = UUID()
        let delivery = PlayerCallbackDelivery(listener)
        lock.withLock {
            if let pipelineStats = statsPublisher.addListener(id: id, listener: delivery) {
                delivery.enqueue(makeStatsLocked(pipeline: pipelineStats, instant: nowInstant()))
            }
        }
        return PlayerEventSubscription { [weak self, weak delivery] in
            delivery?.cancel()
            self?.lock.withLock {
                self?.statsPublisher.removeListener(id: id)
            }
        }
    }

    // MARK: - Stats assembly (called under lock)

    private func makeStatsLocked(
        pipeline: PlaybackStats,
        instant: PlaybackLifecycleInstant
    ) -> PlaybackStats {
        makeStatsLocked(
            audioLatency: pipeline.audioLatency,
            videoLatency: pipeline.videoLatency,
            audioRingBuffer: pipeline.audioRingBuffer,
            videoJitterBuffer: pipeline.videoJitterBuffer,
            instant: instant
        )
    }

    private func makeStatsLocked(
        audioLatency: Duration?,
        videoLatency: Duration?,
        audioRingBuffer: Duration?,
        videoJitterBuffer: Duration?,
        instant: PlaybackLifecycleInstant
    ) -> PlaybackStats {
        let now = nowNs()
        let lifecycleStats = lifecycle.snapshot(at: instant)
        let sampleStats = samples.snapshot(now: now)

        return PlaybackStats(
            audioLatency: audioLatency,
            videoLatency: videoLatency,
            audioStalls: lifecycleStats.audioStalls,
            videoStalls: lifecycleStats.videoStalls,
            audioBitrateKbps: sampleStats.audioBitrateKbps,
            videoBitrateKbps: sampleStats.videoBitrateKbps,
            timeToFirst: lifecycleStats.timeToFirst,
            videoFps: sampleStats.videoFps,
            audioFramesDropped: sampleStats.audioFramesDropped,
            videoFramesDropped: sampleStats.videoFramesDropped,
            audioRingBuffer: audioRingBuffer,
            videoJitterBuffer: videoJitterBuffer,
            audioArrival: sampleStats.audioArrival,
            videoArrival: sampleStats.videoArrival,
            audioSwitches: lifecycleStats.audioSwitches,
            videoSwitches: lifecycleStats.videoSwitches
        )
    }

    private func trackEvent(
        kind: MediaFrameKind,
        trackName: String? = nil,
        trackEpoch: TrackEpoch = .zero
    ) -> PlayerTrackEvent {
        PlayerTrackEvent(
            kind: kind.playerTrackKind,
            trackName: trackName,
            epoch: trackEpoch
        )
    }

    private func nowNs() -> UInt64 {
        UInt64(max(0, wallClock.now(in: .ns)))
    }

    private func nowInstant() -> PlaybackLifecycleInstant {
        wallClock.now(in: .ns)
    }

}
