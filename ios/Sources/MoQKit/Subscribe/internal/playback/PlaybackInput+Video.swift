import Foundation

extension PlaybackInput {
    func insertVideo(_ frame: MediaFrame, into track: VideoRendererTrack) -> Bool {
        let ptsUs = Int64(clamping: frame.timestampUs)
        let insertOutcome = track.insert(
            payload: frame.payload,
            timestampUs: frame.timestampUs,
            keyframe: frame.keyframe
        )

        switch insertOutcome {
        case .admitted(let depth, let evictions):
            for eviction in evictions {
                guard case .evictedGop(
                    let count,
                    let bytes,
                    let depthBefore,
                    let depthAfter
                ) = eviction else {
                    continue
                }
                pipelineBus.emit(.frameDropped(
                    context: context.make(dropDiagnostics: FrameDropDiagnostics(
                        decision: .backlogOverflow(
                            exceededLimits: depthBefore.exceededLimits(
                                of: track.bufferLimits
                            )
                        ),
                        playheadUs: track.timeline.currentPlaybackPositionUs,
                        bufferDepthBefore: depthBefore,
                        bufferDepthAfter: depthAfter,
                        bufferLimits: track.bufferLimits
                    )),
                    stage: .buffer,
                    reason: .backlogOverflow,
                    count: count,
                    bytes: bytes
                ))
            }
            pipelineBus.emit(.frameAdmitted(
                context: context.make(),
                ptsUs: ptsUs,
                bufferDepth: depth
            ))
            pipelineBus.emit(.bufferDepthChanged(
                context: context.make(),
                depth: depth
            ))
        case .rejected(let reason, let depth):
            let dropReason: DropReason
            switch reason {
            case .waitingForKeyframe:
                dropReason = .waitingForKeyframe
            case .duplicate:
                dropReason = .covered
            case .oldEpoch, .unexpectedEpoch:
                dropReason = .publisherRewind
            case .frameTooLarge:
                dropReason = .backlogOverflow
            }
            let diagnostics = reason == .frameTooLarge
                ? FrameDropDiagnostics(
                    decision: .backlogOverflow(exceededLimits: [.bytes]),
                    playheadUs: track.timeline.currentPlaybackPositionUs,
                    bufferDepthBefore: depth,
                    bufferDepthAfter: depth,
                    bufferLimits: track.bufferLimits
                )
                : nil
            pipelineBus.emit(.frameDropped(
                context: context.make(dropDiagnostics: diagnostics),
                stage: .buffer,
                reason: dropReason,
                ptsUs: ptsUs,
                count: 1,
                bytes: UInt64(frame.payload.count)
            ))
        case .invalidPayload:
            pipelineBus.emit(.frameDropped(
                context: context.make(),
                stage: .decoder,
                reason: .invalidPayload,
                ptsUs: ptsUs,
                count: 1,
                bytes: UInt64(frame.payload.count)
            ))
        }
        return insertOutcome.accepted
    }
}
