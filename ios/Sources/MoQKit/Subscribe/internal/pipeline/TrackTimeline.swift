import Foundation

enum TimelineDropReason: Equatable {
    case staleVsPlayback
}

enum TimelineResetReason: Equatable {
    case publisherRewind
    case timestampGap
    case downstreamRecovery
}

struct TimelineDropContext: Equatable {
    let playbackPositionUs: Int64
    let timestampDeltaUs: Int64
    let freshnessBudgetUs: UInt64
}

struct TrackPlaybackSnapshot: Equatable {
    let playheadUs: Int64?
    let targetPlaybackUs: Int64?
}

enum TimelineDecision<Payload> {
    case admit(PipelineFrame<Payload>)
    case superseded
    case drop(
        reason: TimelineDropReason,
        frame: PipelineFrame<Payload>,
        context: TimelineDropContext
    )
    case reset(
        reason: TimelineResetReason,
        epoch: UInt64,
        resumeFrom: PipelineFrame<Payload>?,
        gapUs: UInt64?
    )
}

/// Sole authority for one track's epoch, live edge, freshness, and timestamp-gap resets.
final class TrackTimeline: @unchecked Sendable {
    private let lock = UnfairLock()
    private let policy: TimelinePolicy
    private let preserveDecodeDependencies: Bool
    private let allowsForwardGaps: Bool
    private let liveEdgeWindowUs: Int64?
    private let timeSource: any PipelineTimeSource

    // The first accepted PTS anchors the track's timestamp domain to host time.
    // Network jitter can change the live edge without changing this relationship.
    private var domainOriginUs: Int64?
    private var liveEdgeOffsetUs: Int64?
    private var liveEdgeObservationUs: Int64?
    private var playbackPositionUs: Int64?
    private var lastTimestampUs: Int64?
    private var epoch: UInt64?
    private var latencyTargetUs: Int64

    init(
        policy: TimelinePolicy = PipelinePolicies.timeline,
        timeSource: any PipelineTimeSource = MonotonicPipelineTimeSource(),
        preserveDecodeDependencies: Bool = false,
        allowsForwardGaps: Bool = false,
        liveEdgeWindowUs: Int64? = nil
    ) {
        self.preserveDecodeDependencies = preserveDecodeDependencies
        self.allowsForwardGaps = allowsForwardGaps
        self.liveEdgeWindowUs = liveEdgeWindowUs
        self.policy = policy
        self.timeSource = timeSource
        self.latencyTargetUs = policy.targetLatencyUs
    }

    func onFrame<Payload>(
        _ frame: PipelineFrame<Payload>,
        arrivalNanos: UInt64? = nil
    ) -> TimelineDecision<Payload> {
        lock.withLock {
            let arrival = arrivalNanos ?? timeSource.nowNanos

            if let epoch, frame.epoch < epoch { return .superseded }
            if let epoch, frame.epoch != epoch {
                self.epoch = frame.epoch
                lastTimestampUs = frame.timestampUs
                playbackPositionUs = nil
                resetOrigin(timestampUs: frame.timestampUs, arrivalNanos: arrival)
                return .reset(
                    reason: .publisherRewind,
                    epoch: frame.epoch,
                    resumeFrom: frame,
                    gapUs: nil
                )
            }
            if epoch == nil {
                epoch = frame.epoch
            }

            if let previous = lastTimestampUs {
                let gap = Self.absoluteDifference(previous, frame.timestampUs)
                if gap > UInt64(policy.maxGapUs),
                    !allowsForwardGaps || frame.timestampUs < previous
                {
                    lastTimestampUs = frame.timestampUs
                    playbackPositionUs = nil
                    resetOrigin(timestampUs: frame.timestampUs, arrivalNanos: arrival)
                    return .reset(
                        reason: .timestampGap,
                        epoch: frame.epoch,
                        resumeFrom: frame,
                        gapUs: gap
                    )
                }
            }

            if !preserveDecodeDependencies, let playbackPositionUs,
               frame.timestampUs < playbackPositionUs,
               playbackPositionUs - frame.timestampUs > policy.freshnessBudgetUs
            {
                return .drop(
                    reason: .staleVsPlayback,
                    frame: frame,
                    context: TimelineDropContext(
                        playbackPositionUs: playbackPositionUs,
                        timestampDeltaUs: frame.timestampUs - playbackPositionUs,
                        freshnessBudgetUs: UInt64(clamping: policy.freshnessBudgetUs)
                    )
                )
            }

            lastTimestampUs = frame.timestampUs
            recordLiveEdge(timestampUs: frame.timestampUs, arrivalNanos: arrival)
            return .admit(frame)
        }
    }

    func onPlaybackPosition(_ positionUs: Int64) {
        precondition(positionUs >= 0, "positionUs must be non-negative")
        lock.withLock {
            playbackPositionUs = positionUs
        }
    }

    func requestReset<Payload>(
        reason: TimelineResetReason = .downstreamRecovery
    ) -> TimelineDecision<Payload> {
        lock.withLock {
            lastTimestampUs = nil
            // A local decoder or buffer flush doesn't change the publisher's clock.
            if reason != .downstreamRecovery { domainOriginUs = nil }
            liveEdgeOffsetUs = nil
            liveEdgeObservationUs = nil
            playbackPositionUs = nil
            return .reset(
                reason: reason,
                epoch: epoch ?? 0,
                resumeFrom: nil,
                gapUs: nil
            )
        }
    }

    var currentEpoch: UInt64? {
        lock.withLock { epoch }
    }

    var currentPlaybackPositionUs: Int64? {
        lock.withLock { self.playbackPositionUs }
    }

    var targetLatencyUs: Int64 {
        lock.withLock { latencyTargetUs }
    }

    func setTargetLatencyUs(_ targetLatencyUs: Int64) {
        precondition(targetLatencyUs >= 0, "target latency must be non-negative")
        lock.withLock {
            latencyTargetUs = targetLatencyUs
        }
    }

    func domainOrigin() -> Int64? {
        lock.withLock { domainOriginUs }
    }

    func liveEdgeOffset() -> Int64? {
        lock.withLock { liveEdgeOffsetUs }
    }

    func liveEdgeUs() -> Int64? {
        lock.withLock { liveEdgeUsLocked() }
    }

    func targetPlaybackUs() -> Int64? {
        playbackSnapshot().targetPlaybackUs
    }

    func playbackSnapshot() -> TrackPlaybackSnapshot {
        lock.withLock {
            TrackPlaybackSnapshot(
                playheadUs: playbackPositionUs,
                targetPlaybackUs: targetPlaybackUsLocked()
            )
        }
    }

    func currentLatencyUs() -> Int64? {
        lock.withLock {
            guard let liveEdgeOffsetUs, let playbackPositionUs else { return nil }
            let nowUs = Int64(clamping: timeSource.nowNanos / 1_000)
            let edgeResult = nowUs.addingReportingOverflow(liveEdgeOffsetUs)
            guard !edgeResult.overflow else { return nil }
            return max(0, edgeResult.partialValue - playbackPositionUs)
        }
    }

    private func recordLiveEdge(timestampUs: Int64, arrivalNanos: UInt64) {
        let arrivalUs = Int64(clamping: arrivalNanos / 1_000)
        let result = timestampUs.subtractingReportingOverflow(arrivalUs)
        guard !result.overflow else { return }
        if domainOriginUs == nil { domainOriginUs = result.partialValue }
        let expired = liveEdgeWindowUs.map { windowUs in
            liveEdgeObservationUs.map { arrivalUs - $0 >= windowUs } ?? true
        } ?? false
        if expired || result.partialValue >= (liveEdgeOffsetUs ?? Int64.min) {
            liveEdgeOffsetUs = result.partialValue
            liveEdgeObservationUs = arrivalUs
        }
    }

    private func resetOrigin(timestampUs: Int64, arrivalNanos: UInt64) {
        domainOriginUs = nil
        liveEdgeOffsetUs = nil
        liveEdgeObservationUs = nil
        recordLiveEdge(timestampUs: timestampUs, arrivalNanos: arrivalNanos)
    }

    private func liveEdgeUsLocked() -> Int64? {
        guard let liveEdgeOffsetUs else { return nil }
        let nowUs = Int64(clamping: timeSource.nowNanos / 1_000)
        let result = nowUs.addingReportingOverflow(liveEdgeOffsetUs)
        return result.overflow ? nil : result.partialValue
    }

    private func targetPlaybackUsLocked() -> Int64? {
        guard let liveEdge = liveEdgeUsLocked() else { return nil }
        let result = liveEdge.subtractingReportingOverflow(latencyTargetUs)
        guard !result.overflow else { return nil }
        return max(0, result.partialValue)
    }

    private static func absoluteDifference(_ left: Int64, _ right: Int64) -> UInt64 {
        if left >= right {
            return UInt64(left) - UInt64(right)
        }
        return UInt64(right) - UInt64(left)
    }
}
