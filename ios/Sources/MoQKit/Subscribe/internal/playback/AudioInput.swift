import Foundation
import Moq

/// One decoder generation. All methods are called on the playback queue.
final class AudioInput {
    enum Result { case accepted, skipped, failed }
    let renderer: AudioRenderer
    let timeline: TrackTimeline
    private let config: Moq.Media.Audio
    private var decoder: AudioDecoder?
    private var needsPlaybackStartHandoff = true
    private let recovery = AudioRecoveryController()

    init(renderer: AudioRenderer, timeline: TrackTimeline, config: Moq.Media.Audio) {
        self.renderer = renderer
        self.timeline = timeline
        self.config = config
    }

    func flush() {
        needsPlaybackStartHandoff = renderer.flush() || needsPlaybackStartHandoff
    }

    func decode(_ frame: MediaFrame, input: PlaybackInput, latency: Duration) -> Result {
        let pipelineBus = input.pipelineBus
        let context = input.context
        let trackName = input.trackName
        let trackEpoch = input.trackEpoch
        let tracker = input.tracker
        let ptsUs = Int64(clamping: frame.timestampUs)
        do {
            let decoder = try decoder ?? AudioDecoder(config: config)
            self.decoder = decoder
            pipelineBus.emit(.decoderInputQueued(
                context: context.make(),
                ptsUs: ptsUs
            ))
            let pcm = try decoder.decode(payload: frame.payload)
            pipelineBus.emit(.decoderOutputReady(
                context: context.make(),
                ptsUs: ptsUs
            ))
            let write = renderer.enqueue(
                pcm: pcm,
                timestampUs: frame.timestampUs
            )
            let depth = renderer.diagnosticDepth
            let decodedFrameSize = max(Int(pcm.frameLength), 1)
            let droppedFrames =
                (write.rejectedOldFrames + write.evictedFrames)
                / decodedFrameSize
            if droppedFrames > 0 {
                let backlogOverflow = write.evictedFrames > 0
                let dropDiagnostics = write.diagnostics.map { diagnostics in
                    FrameDropDiagnostics(
                        decision: backlogOverflow
                            ? .backlogOverflow(
                                exceededLimits: diagnostics.peakDepth
                                    .exceededLimits(
                                        of: diagnostics.bufferLimits
                                    )
                            )
                            : .staleVsPlayback(
                                reference: .audioReadCursor,
                                referenceTimestampUs: Int64(
                                    clamping: diagnostics.playheadUs
                                ),
                                timestampDeltaUs: diagnostics.timestampDeltaUs,
                                toleranceUs: 0
                            ),
                        playheadUs: Int64(clamping: diagnostics.playheadUs),
                        bufferDepthBefore: backlogOverflow
                            ? diagnostics.peakDepth
                            : diagnostics.depthBefore,
                        bufferDepthAfter: diagnostics.depthAfter,
                        bufferLimits: diagnostics.bufferLimits
                    )
                }
                pipelineBus.emit(.frameDropped(
                    context: context.make(dropDiagnostics: dropDiagnostics),
                    stage: .buffer,
                    reason: backlogOverflow ? .backlogOverflow : .staleVsPlayback,
                    ptsUs: ptsUs,
                    count: droppedFrames
                ))
            }
            if write.acceptedFrames > 0 {
                pipelineBus.emit(.frameAdmitted(
                    context: context.make(),
                    ptsUs: ptsUs,
                    bufferDepth: depth
                ))
            }
            pipelineBus.emit(.bufferDepthChanged(
                context: context.make(),
                depth: depth
            ))

            if needsPlaybackStartHandoff, write.acceptedFrames > 0 {
                needsPlaybackStartHandoff = false
                renderer.expectPlaybackStart(
                    trackName: trackName,
                    sourceTimestampUs: frame.timestampUs,
                    targetBuffering: latency,
                    trackEpoch: trackEpoch
                )
            }
            return write.acceptedFrames > 0 ? .accepted : .skipped
        } catch {
            KitLogger.player.error("Audio decode error: \(error)")
            pipelineBus.emit(.frameDropped(
                context: context.make(),
                stage: .decoder,
                reason: .invalidPayload,
                ptsUs: Int64(clamping: frame.timestampUs),
                bytes: UInt64(frame.payload.count)
            ))
            tracker.emitDecodeError(
                kind: .audio,
                trackName: trackName,
                message: error.localizedDescription
            )
            let attempt = recovery.onFailure(
                trigger: error.localizedDescription
            )
            pipelineBus.emit(.decoderRecovery(
                context: context.make(),
                attempt: attempt.attempt,
                step: attempt.step,
                trigger: attempt.trigger
            ))
            guard attempt.step == .rebuild else {
                pipelineBus.emit(.transportClosed(
                    context: context.make(),
                    error: PipelineError(
                        code: "audio-decoder-failed",
                        message: error.localizedDescription
                    )
                ))
                return .failed
            }
            do {
                decoder = try AudioDecoder(config: config)
                let clearedPendingPlaybackStart = renderer.flush()
                needsPlaybackStartHandoff =
                    clearedPendingPlaybackStart || needsPlaybackStartHandoff
                pipelineBus.emit(.decoderFlushed(
                    context: context.make(),
                    reason: .decoderRecovery,
                    trigger: attempt.trigger,
                    droppedFrames: 0
                ))
            } catch {
                pipelineBus.emit(.transportClosed(
                    context: context.make(),
                    error: PipelineError(
                        code: "audio-decoder-rebuild-failed",
                        message: error.localizedDescription
                    )
                ))
                return .failed
            }
        }
        return .skipped
    }
}
