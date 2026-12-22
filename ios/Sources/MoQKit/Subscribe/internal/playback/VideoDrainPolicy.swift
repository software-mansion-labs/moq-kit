/// Makes scheduling decisions from an observation of the front sample and clock.
enum VideoDrainPolicy {
    enum SourceOrder {
        case advancing
        case reordered
        case obsolete
    }

    enum Decision: Equatable {
        case submit(display: Bool)
        case displayImmediately
        case wait(delayUs: UInt64)
        case reanchor(positionUs: UInt64)
    }

    static func decide(
        presentationUs: UInt64,
        durationUs: UInt64,
        playheadUs: UInt64,
        leadUs: UInt64,
        latestSubmittedPTSUs: UInt64?,
        videoDriven: Bool,
        stalled: Bool,
        nextPresentationUs: UInt64? = nil,
        sourceOrder: SourceOrder = .advancing
    ) -> Decision {
        let delayUs = presentationUs > playheadUs ? presentationUs - playheadUs : 0
        let isCurrent = presentationUs >= playheadUs
            || playheadUs - presentationUs < durationUs

        // A later reference picture can already be queued while this picture
        // still has a scheduled display slot. Keep expired reordered pictures
        // available for decoding without displaying them out of order.
        if sourceOrder == .obsolete || (sourceOrder == .reordered && presentationUs < playheadUs) {
            return .submit(display: false)
        }
        if videoDriven, stalled {
            // A newer frame can restore coverage even when an arrival gap left it
            // ahead of our paused clock, or the clock had run past it before pausing.
            let advancesCoverage = latestSubmittedPTSUs.map { presentationUs > $0 } ?? true
            guard advancesCoverage else { return .submit(display: false) }
            if delayUs > 0 || !isCurrent {
                return .reanchor(positionUs: presentationUs)
            }
        }

        let latenessUs = presentationUs < playheadUs ? playheadUs - presentationUs : 0
        if !videoDriven, !isCurrent || latenessUs > leadUs {
            // Only the latest picture due now needs display. Decode older samples
            // for reference without advancing the audio clock or changing timestamps.
            let newerPictureIsDue = nextPresentationUs.map { $0 <= playheadUs } ?? false
            return newerPictureIsDue ? .submit(display: false) : .displayImmediately
        }
        if videoDriven, delayUs > leadUs {
            return .wait(delayUs: delayUs - leadUs)
        }
        return .submit(display: isCurrent)
    }

    static func bufferedTarget(
        projectedUs: UInt64?, frontUs: UInt64, bufferedEndUs: UInt64, starting: Bool = false
    ) -> UInt64 {
        let projectedUs = projectedUs ?? frontUs
        let targetUs = starting ? max(projectedUs, frontUs) : projectedUs
        return min(targetUs, bufferedEndUs)
    }

    static func startupDelayUs(targetUs: UInt64, bufferedForUs: UInt64) -> UInt64 {
        targetUs > bufferedForUs ? targetUs - bufferedForUs : 0
    }

    static func canStart(
        frameCount: Int, bufferedDurationUs: UInt64, targetUs: UInt64,
        nextFrameIntervalUs: UInt64?, durationLimitUs: UInt64
    ) -> Bool {
        guard frameCount >= 2 else { return false }
        if bufferedDurationUs >= targetUs { return true }

        // At some cadences the next frame would overflow the bounded queue
        // before the buffered duration can reach the requested target.
        guard let intervalUs = nextFrameIntervalUs, bufferedDurationUs <= durationLimitUs else {
            return false
        }
        return intervalUs > 0 && intervalUs >= durationLimitUs - bufferedDurationUs
    }

    static func renderLeadUs(intervalUs: UInt64?, policy: RenderPolicy = PipelinePolicies.render)
        -> UInt64
    {
        guard let intervalUs, intervalUs > 0 else { return policy.fallbackLeadUs }
        let scaled = intervalUs.multipliedReportingOverflow(by: policy.frameIntervalMultiplier)
        return scaled.overflow ? policy.maxLeadUs : min(scaled.partialValue, policy.maxLeadUs)
    }
}
