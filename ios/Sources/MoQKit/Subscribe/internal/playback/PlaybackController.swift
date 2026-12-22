import AVFoundation
import Moq

enum PlaybackSwitchOutcome {
    case handled
    case restartRequired
}

protocol PlaybackSource: Sendable {
    func subscribePlayback(_ request: MediaTrackRequest) throws -> PlaybackStream
}

extension BroadcastMediaSource: PlaybackSource {}

/// Decodes and renders subscribed media tracks, and exposes seamless rendition switching.
///
/// One controller covers all combinations of selected tracks:
/// - `audio + video` — `AudioDrivenClock` is the master clock; the audio renderer drives it.
/// - `audio only`    — same `AudioDrivenClock`, no video renderer.
/// - `video only`    — `VideoDrivenClock` drives the timeline directly.
///
@MainActor
final class PlaybackController {
    private let queue = DispatchQueue(label: "com.swmansion.MoQKit.playback", qos: .userInitiated)
    // MARK: - Core dependencies

    private let mediaSource: any PlaybackSource
    private let tracker: PlaybackStatsTracker
    private let pipelineBus: PipelineBus

    // MARK: - Timing and diagnostics

    private var targetBuffering: Duration
    private let audioTimeline: TrackTimeline?
    private let playbackClock: any MediaPlaybackClock

    // MARK: - Renderers

    private var audioRenderer: AudioRenderer?
    private let videoRenderer: VideoRenderer?

    // MARK: - Track state

    private var videoTrackName: String?
    private var audioTrackName: String?
    private var videoEpoch: TrackEpoch = .zero
    private var audioEpoch: TrackEpoch = .zero

    private let audioFormat: AudioTrackConfig?
    private let onEnd: @MainActor (PlaybackController) -> Void
    private let onAudioLoss: @MainActor (PlaybackController) -> Void
    private var videoReader: PlaybackReader?
    private var pendingVideo: PlaybackReader?
    private var audioReader: PlaybackReader?
    private var stopped = false
    private var finalDrain: Task<Void, Never>?

    init(
        mediaSource: any PlaybackSource,
        videoTrack: VideoTrackInfo?,
        audioTrack: AudioTrackInfo?,
        targetBuffering: Duration,
        volume: Float,
        videoLayer: AVSampleBufferDisplayLayer,
        tracker: PlaybackStatsTracker,
        pipelineBus: PipelineBus,
        audioEngine: AVAudioEngine? = nil,
        onEnd: @escaping @MainActor (PlaybackController) -> Void,
        onAudioLoss: @escaping @MainActor (PlaybackController) -> Void
    ) throws {
        precondition(
            videoTrack != nil || audioTrack != nil,
            "PlaybackController requires at least one track"
        )

        let stallAttributor = PipelineStallAttributor(bus: pipelineBus)
        let latencyUs = Int64(clamping: targetBuffering.microsecondsUInt64Clamped)
        let audioTimeline = audioTrack == nil
            ? nil
            : TrackTimeline(policy: TimelinePolicy(targetLatencyUs: latencyUs))
        let initialVideoEpoch: TrackEpoch = videoTrack == nil ? .zero : TrackEpoch.zero.next()
        let initialAudioEpoch: TrackEpoch = audioTrack == nil ? .zero : TrackEpoch.zero.next()
        let subscriptions = try Self.makePlaybackSubscriptions(
            videoTrack: videoTrack,
            videoEpoch: initialVideoEpoch,
            audioTrack: audioTrack,
            audioEpoch: initialAudioEpoch,
            mediaSource: mediaSource,
            maxLatency: targetBuffering,
            tracker: tracker
        )

        self.mediaSource = mediaSource
        self.targetBuffering = targetBuffering
        self.tracker = tracker
        self.pipelineBus = pipelineBus
        self.onEnd = onEnd
        self.onAudioLoss = onAudioLoss
        self.audioFormat = audioTrack?.config
        self.audioTimeline = audioTimeline
        self.videoTrackName = videoTrack?.name
        self.audioTrackName = audioTrack?.name
        self.videoEpoch = initialVideoEpoch
        self.audioEpoch = initialAudioEpoch

        let rendererTrack: VideoRendererTrack?
        if let videoTrack, subscriptions.video != nil {
            rendererTrack = try VideoRendererTrack(
                trackName: videoTrack.name,
                epoch: initialVideoEpoch,
                config: videoTrack.rawConfig,
                targetBuffering: targetBuffering
            )
        } else {
            rendererTrack = nil
        }

        var audio: AudioRenderer?
        if let audioTrack, subscriptions.audio != nil, let audioTimeline {
            do {
                let renderer = try AudioRenderer(
                    config: audioTrack.rawConfig,
                    clock: try AudioDrivenClock(),
                    timeline: audioTimeline,
                    targetLatency: targetBuffering,
                    initialVolume: volume,
                    delegate: tracker,
                    pipelineBus: pipelineBus,
                    stallAttributor: stallAttributor,
                    engine: audioEngine
                )
                do {
                    try renderer.start()
                    audio = renderer
                } catch {
                    renderer.stop()
                    throw error
                }
            } catch {
                subscriptions.audio?.close()
                tracker.emitSubscribeError(
                    kind: .audio, trackName: audioTrack.name, message: error.localizedDescription,
                    trackEpoch: initialAudioEpoch
                )
                guard rendererTrack != nil else { throw error }
            }
        }
        audioRenderer = audio
        let playbackClock: any MediaPlaybackClock = audio?.clock ?? VideoDrivenClock()
        self.playbackClock = playbackClock

        let timestampMapper = TimestampDomainMapper(
            audioTimeline: audioTimeline,
            videoTimeline: rendererTrack?.timeline
        )

        if let track = rendererTrack {
            let renderer = VideoRenderer(
                timing: playbackClock,
                timestampMapper: timestampMapper,
                track: track,
                layer: videoLayer,
                delegate: tracker,
                pipelineBus: pipelineBus,
                stallAttributor: stallAttributor,
                enqueueQueue: queue
            )
            renderer.start()
            self.videoRenderer = renderer
        } else {
            self.videoRenderer = nil
        }

        if let audioTrack, let stream = subscriptions.audio, let audioRenderer, let audioTimeline {
            audioRenderer.setFailureHandler { [weak self] renderer, message in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped, self.audioRenderer === renderer,
                          let name = self.audioTrackName, self.audioReader?.ended == false
                    else { return }
                    self.audioReader?.fail()
                    self.tracker.emitSubscribeError(
                        kind: .audio, trackName: name, message: message, trackEpoch: self.audioEpoch
                    )
                    self.reconcileReaders()
                }
            }
            audioReader = readAudio(audioTrack, stream, audioRenderer, audioTimeline)
        }
        if let stream = subscriptions.video, let rendererTrack, let videoRenderer {
            videoReader = readVideo(rendererTrack, videoRenderer, stream)
        }
        if let audioTrack, audioReader == nil {
            audioTrackName = nil
            tracker.videoTookOver(audioTrackName: audioTrack.name)
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.onAudioLoss(self)
            }
        }
    }

    // MARK: - Public API

    func getStats() -> PlaybackStats {
        let hasAudio = audioRenderer != nil
        let currentTimeUs = playbackClock.currentTimeUs
        let audioLiveTime: Int64? = hasAudio ? audioTimeline?.liveEdgeUs() : nil
        let videoLiveTime = videoRenderer?.liveTimeForStats
        let targetUs = Int64(clamping: targetBuffering.microsecondsUInt64Clamped)

        if let audioTrackName, let audioRenderer {
            pipelineBus.emit(.latencySample(
                context: PipelineContextFactory(
                    trackId: audioTrackName,
                    mediaKind: .audio
                ).make(),
                currentUs: Self.latencyUs(
                    liveTime: audioLiveTime,
                    currentTimeUs: currentTimeUs
                ),
                targetUs: targetUs,
                bufferDepth: audioRenderer.diagnosticDepth
            ))
        }
        if let videoTrackName, let videoRenderer {
            pipelineBus.emit(.latencySample(
                context: PipelineContextFactory(
                    trackId: videoTrackName,
                    mediaKind: .video
                ).make(),
                currentUs: Self.latencyUs(
                    liveTime: videoLiveTime,
                    currentTimeUs: currentTimeUs
                ),
                targetUs: targetUs,
                bufferDepth: videoRenderer.activeDiagnosticDepth
            ))
        }

        return tracker.getStats(
            audioLatency: Self.playbackLatency(
                liveTime: audioLiveTime, currentTimeUs: currentTimeUs),
            videoLatency: Self.playbackLatency(
                liveTime: videoLiveTime, currentTimeUs: currentTimeUs),
            audioRingBuffer: audioRenderer?.bufferFill,
            videoJitterBuffer: videoRenderer?.bufferFill
        )
    }

    func setVolume(_ volume: Float) {
        audioRenderer?.setVolume(volume)
    }

    func updateTargetLatency(_ latency: Duration) {
        targetBuffering = latency
        audioTimeline?.setTargetLatencyUs(
            Int64(clamping: latency.microsecondsUInt64Clamped)
        )
        audioRenderer?.updateTargetLatency(latency)
        videoRenderer?.updateTargetBuffering(latency)
    }

    private func readAudio(
        _ track: AudioTrackInfo, _ stream: PlaybackStream, _ renderer: AudioRenderer,
        _ timeline: TrackTimeline
    ) -> PlaybackReader {
        let audio = AudioInput(renderer: renderer, timeline: timeline, config: track.rawConfig)
        return read(.audio(audio), name: track.name, epoch: audioEpoch, stream: stream)
    }

    private func readVideo(
        _ track: VideoRendererTrack, _ renderer: VideoRenderer, _ stream: PlaybackStream
    ) -> PlaybackReader {
        read(.video(track, renderer), name: track.trackName, epoch: track.trackEpoch, stream: stream)
    }

    private func read(
        _ target: PlaybackInput.Target, name: String, epoch: TrackEpoch, stream: PlaybackStream
    ) -> PlaybackReader {
        let input = PlaybackInput(target, name: name, epoch: epoch, tracker: tracker, bus: pipelineBus)
        return PlaybackReader(queue: queue, stream: stream, input: input) { [weak self] in
            self?.reconcileReaders()
        }
    }

    private func reconcileReaders() {
        guard !stopped else { return }
        let state = PlaybackCore.completion(
            audioEnded: audioReader?.ended,
            videoEnded: videoReader?.ended,
            switchingVideo: pendingVideo != nil
        )
        switch state {
        case .continuePlayback: break
        case .end:
            finishAfterPresentation()
        case .takeOverForVideo:
            audioReader?.close()
            audioReader = nil
            audioRenderer?.stop()
            audioRenderer = nil
            tracker.videoTookOver(audioTrackName: audioTrackName ?? "audio")
            audioTrackName = nil
            videoRenderer?.takeOverForVideo()
            onAudioLoss(self)
        }
    }

    /// Transport EOF can precede the final presentation. Bound the wait even if
    /// AVFoundation stops requesting samples or the last timestamp is far ahead.
    private func finishAfterPresentation() {
        guard finalDrain == nil else { return }
        guard let videoRenderer, videoRenderer.hasPendingPresentation else {
            onEnd(self)
            return
        }
        if let audioRenderer {
            audioRenderer.stop()
            self.audioRenderer = nil
            videoRenderer.takeOverForVideo()
        }
        let deadline = ContinuousClock.now + targetBuffering + .milliseconds(500)
        finalDrain = Task { [weak self] in
            while !Task.isCancelled, ContinuousClock.now < deadline, videoRenderer.hasPendingPresentation {
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard let self, !Task.isCancelled, !self.stopped else { return }
            self.onEnd(self)
        }
    }

    func switchVideo(
        to track: VideoTrackInfo,
        onAborted: @escaping @MainActor @Sendable (String?) -> Void
    ) throws -> PlaybackSwitchOutcome {
        guard finalDrain == nil, let videoRenderer, pendingVideo == nil else { return .restartRequired }
        let epoch = videoEpoch.next()
        let next = try VideoRendererTrack(
            trackName: track.name, epoch: epoch, config: track.rawConfig,
            targetBuffering: targetBuffering
        )
        let stream = try subscribe(
            MediaTrackRequest(track: track, targetBuffering: targetBuffering),
            kind: .video, epoch: epoch
        )
        videoEpoch = epoch
        let previous = videoReader
        let nextReader = readVideo(next, videoRenderer, stream)
        pendingVideo = nextReader
        videoRenderer.setPendingTrack(
            next,
            onActivated: { [weak self, tracker] in
                previous?.close()
                tracker.emitTrackSwitch(kind: .video, trackName: track.name, trackEpoch: epoch)
                Task { @MainActor [weak self] in
                    guard let self, self.pendingVideo === nextReader else { return }
                    self.videoReader = nextReader
                    self.videoTrackName = track.name
                    self.pendingVideo = nil
                    self.reconcileReaders()
                }
            },
            onAborted: { [weak self] in
                nextReader.close()
                Task { @MainActor [weak self] in
                    guard let self, self.pendingVideo === nextReader else { return }
                    self.pendingVideo = nil
                    self.tracker.emitSubscribeError(
                        kind: .video, trackName: track.name,
                        message: "Timed out waiting for a usable video keyframe", trackEpoch: epoch
                    )
                    onAborted(self.videoTrackName)
                    self.reconcileReaders()
                }
            }
        )
        return .handled
    }

    func switchAudio(to track: AudioTrackInfo) throws -> PlaybackSwitchOutcome {
        guard finalDrain == nil, let audioRenderer, let audioTimeline, let audioFormat,
              PlaybackCore.canReuseRing(audioFormat, track.config)
        else { return .restartRequired }

        let epoch = audioEpoch.next()
        let stream = try subscribe(
            MediaTrackRequest(track: track, targetBuffering: targetBuffering),
            kind: .audio, epoch: epoch
        )
        audioReader?.close()
        // Keep playing buffered PCM until the new reader resets the timeline.
        audioTrackName = track.name
        audioEpoch = epoch
        audioReader = readAudio(track, stream, audioRenderer, audioTimeline)
        return .handled
    }

    private func subscribe(
        _ request: MediaTrackRequest, kind: MediaFrameKind, epoch: TrackEpoch
    ) throws -> PlaybackStream {
        tracker.emitSubscribeStart(kind: kind, trackName: request.name, trackEpoch: epoch)
        do {
            return try mediaSource.subscribePlayback(request)
        } catch {
            tracker.emitSubscribeError(
                kind: kind, trackName: request.name, message: error.localizedDescription,
                trackEpoch: epoch
            )
            throw error
        }
    }

    func stop(reason: String) {
        guard !stopped else { return }
        stopped = true
        finalDrain?.cancel()
        finalDrain = nil
        KitLogger.player.debug("Stopping playback: \(reason)")
        audioReader?.close()
        videoReader?.close()
        pendingVideo?.close()
        audioReader = nil
        videoReader = nil
        pendingVideo = nil
        audioRenderer?.stop()
        videoRenderer?.stop()
        videoRenderer?.flush()
    }
}
