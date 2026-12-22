import Foundation

extension FrameDropDiagnostics {
    static func timelineStale(
        _ context: TimelineDropContext,
        bufferDepth: BufferDepth,
        bufferLimits: BufferLimits? = nil
    ) -> Self {
        Self(
            decision: .staleVsPlayback(
                reference: .playhead,
                referenceTimestampUs: context.playbackPositionUs,
                timestampDeltaUs: context.timestampDeltaUs,
                toleranceUs: context.freshnessBudgetUs
            ),
            playheadUs: context.playbackPositionUs,
            bufferDepthBefore: bufferDepth,
            bufferDepthAfter: bufferDepth,
            bufferLimits: bufferLimits
        )
    }
}

/// Owns one async read and at most one queued media operation. Closing the reader
/// fences queued work before a replacement can touch the renderer or timeline.
final class PlaybackReader: @unchecked Sendable {
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Void>()
    private let stream: PlaybackStream
    private var task: Task<Void, Never>?
    private var closed = false // playback queue only
    @MainActor private(set) var ended = false

    @MainActor
    init(
        queue: DispatchQueue, stream: PlaybackStream, input: PlaybackInput,
        onEnd: @escaping @MainActor @Sendable () -> Void
    ) {
        self.queue = queue
        self.stream = stream
        queue.setSpecific(key: queueKey, value: ())
        input.tracker.onMediaTrackStarted(kind: input.kind)
        task = Task.detached { [weak self] in
            var failure: Error?
            do {
                for try await packet in stream.frames {
                    guard !Task.isCancelled else { return }
                    let more = await withCheckedContinuation { continuation in
                        queue.async { [weak self] in
                            guard let self, !self.closed else {
                                continuation.resume(returning: false)
                                return
                            }
                            continuation.resume(returning: input.consume(packet))
                        }
                    }
                    if !more { break }
                }
            } catch {
                failure = error
            }
            guard !Task.isCancelled else { return }
            await self?.finish(input, error: failure, onEnd: onEnd)
        }
    }

    @MainActor
    private func finish(_ input: PlaybackInput, error: Error?, onEnd: @MainActor () -> Void) async {
        guard !Task.isCancelled else { return }
        if case .audio(let audio) = input.target, error == nil, !input.decoderFailed {
            await audio.renderer.drain()
            guard !Task.isCancelled else { return }
        }
        ended = true
        stream.close()
        input.finish(error)
        onEnd()
    }

    @MainActor
    func fail() {
        ended = true
        close()
    }

    func close() {
        let cancel = {
            guard !self.closed else { return }
            self.closed = true
            self.task?.cancel()
            self.task = nil
            self.stream.close()
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil { cancel() }
        else { queue.sync(execute: cancel) }
    }

    deinit { queue.setSpecific(key: queueKey, value: nil) }
}

/// Per-subscription adapter. Only the player queue touches the inputs.
final class PlaybackInput: @unchecked Sendable {
    enum Target {
        case video(VideoRendererTrack, VideoRenderer)
        case audio(AudioInput)
    }

    let target: Target
    let trackName: String
    let trackEpoch: TrackEpoch
    let tracker: PlaybackStatsTracker
    let pipelineBus: PipelineBus
    let context: PipelineContextFactory
    let kind: MediaFrameKind
    private var firstFrame = true
    private(set) var decoderFailed = false

    init(
        _ target: Target, name: String, epoch: TrackEpoch,
        tracker: PlaybackStatsTracker, bus: PipelineBus
    ) {
        self.target = target
        trackName = name
        trackEpoch = epoch
        self.tracker = tracker
        pipelineBus = bus
        switch target {
        case .audio: kind = .audio
        case .video: kind = .video
        }
        context = PipelineContextFactory(trackId: name, mediaKind: PipelineMediaKind(kind))
    }

    func consume(_ packet: PlaybackPacket) -> Bool {
        let frame = packet.frame
        let ptsUs = Int64(clamping: frame.timestampUs)
        if packet.droppedCount > 0 {
            pipelineBus.emit(.frameDropped(
                context: context.make(), stage: .buffer, reason: .backlogOverflow,
                count: packet.droppedCount, bytes: packet.droppedBytes
            ))
        }
        pipelineBus.emit(.frameArrived(
            context: PipelineContext(
                trackId: trackName, mediaKind: context.mediaKind, timestampNanos: packet.arrivalNanos
            ),
            ptsUs: ptsUs, groupSequence: nil, frameIndex: nil, bytes: frame.payload.count
        ))
        guard frame.timestampUs <= UInt64(Int64.max) else {
            pipelineBus.emit(.frameDropped(
                context: context.make(), stage: .timeline, reason: .invalidPayload,
                bytes: UInt64(frame.payload.count)
            ))
            return true
        }

        let timeline: TrackTimeline
        let limits: BufferLimits?
        switch target {
        case .video(let track, _):
            timeline = track.timeline
            limits = track.bufferLimits
        case .audio(let audio):
            timeline = audio.timeline
            limits = nil
        }
        let metadata = PipelineFrame(
            payload: (), timestampUs: ptsUs, keyframe: frame.keyframe,
            sizeBytes: frame.payload.count, epoch: trackEpoch
        )
        if packet.droppedCount > 0 {
            let _: TimelineDecision<Void> = timeline.requestReset()
            reset(reason: .downstreamRecovery, gapUs: nil)
        }
        switch timeline.onFrame(metadata, arrivalNanos: packet.arrivalNanos) {
        case .superseded:
            pipelineBus.emit(.frameDropped(
                context: context.make(), stage: .timeline, reason: .renditionSwitch,
                ptsUs: ptsUs, bytes: UInt64(frame.payload.count)
            ))
            return true
        case .drop(_, _, let details):
            let depth: BufferDepth
            switch target {
            case .video(let track, _): depth = track.diagnosticDepth
            case .audio(let audio): depth = audio.renderer.diagnosticDepth
            }
            pipelineBus.emit(.frameDropped(
                context: context.make(dropDiagnostics: .timelineStale(
                    details, bufferDepth: depth, bufferLimits: limits)),
                stage: .timeline, reason: .staleVsPlayback, ptsUs: ptsUs,
                bytes: UInt64(frame.payload.count)
            ))
            return true
        case .reset(let reason, _, _, let gapUs):
            reset(reason: reason, gapUs: gapUs)
        case .admit: break
        }

        let latency = Duration.microseconds(timeline.targetLatencyUs)
        switch target {
        case .video(let track, _):
            guard insertVideo(frame, into: track) else { return true }
        case .audio(let audio):
            switch audio.decode(frame, input: self, latency: latency) {
            case .failed:
                decoderFailed = true
                return false
            case .skipped: return true
            case .accepted: break
            }
        }
        if firstFrame {
            firstFrame = false
            tracker.emitTrackReady(
                kind: kind, trackName: trackName, trackEpoch: trackEpoch,
                sourceTimestampUs: frame.timestampUs, targetBuffering: latency,
                keyframe: frame.keyframe, payloadBytes: frame.payload.count
            )
            if kind == .audio && trackEpoch > 1 {
                tracker.emitTrackSwitch(kind: kind, trackName: trackName, trackEpoch: trackEpoch)
            }
        }
        return true
    }

    private func reset(reason: TimelineResetReason, gapUs: UInt64?) {
        switch target {
        case .video(let track, let renderer):
            let discarded = track.diagnosticDepth
            track.flush()
            renderer.resetTimeline(for: track)
            if discarded.frames > 0 {
                pipelineBus.emit(.frameDropped(
                    context: context.make(), stage: .buffer, reason: .resetFlush,
                    count: discarded.frames, bytes: discarded.bytes
                ))
            }
        case .audio(let audio): audio.flush()
        }
        pipelineBus.emit(.discontinuity(
            context: context.make(), epoch: trackEpoch,
            reason: reason == .publisherRewind ? .publisherRewind : .localReset
        ))
        if let gapUs { tracker.onMediaDiscontinuity(kind: kind, gapUs: gapUs) }
    }

    func finish(_ error: Error?) {
        if decoderFailed { return } // already reported by the decoder
        if let error {
            tracker.emitSubscribeError(
                kind: kind, trackName: trackName, message: error.localizedDescription,
                trackEpoch: trackEpoch
            )
        } else {
            tracker.emitSubscribeEnd(kind: kind, trackName: trackName, trackEpoch: trackEpoch)
        }
        pipelineBus.emit(.transportClosed(
            context: context.make(), error: error.map {
                PipelineError(code: String(describing: type(of: $0)), message: $0.localizedDescription)
            }
        ))
    }
}
