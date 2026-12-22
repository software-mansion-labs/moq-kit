@testable import MoQKit
import XCTest

final class TrackTimelineTests: XCTestCase {
    func testDownstreamResetClearsLiveEdgeUntilAnotherFrameArrives() {
        let time = TestPipelineTimeSource(nowNanos: 1_000_000)
        let timeline = TrackTimeline(timeSource: time)
        _ = timeline.onFrame(timedFrame(timestampUs: 5_000, epoch: 1))

        let reset: TimelineDecision<String> = timeline.requestReset()

        XCTAssertNil(timeline.liveEdgeUs())
        guard case .reset(let reason, let epoch, nil, nil) = reset else {
            return XCTFail("Expected a downstream timeline reset")
        }
        XCTAssertEqual(reason, .downstreamRecovery)
        XCTAssertEqual(epoch, 1)
    }

    func testTimestampGapOnDeltaFrameResetsTimeline() {
        let time = TestPipelineTimeSource(nowNanos: 1_000_000)
        let timeline = TrackTimeline(policy: TimelinePolicy(), timeSource: time)

        XCTAssertAdmitted(timeline.onFrame(timedFrame(timestampUs: 100, keyframe: true)))
        let decision = timeline.onFrame(timedFrame(timestampUs: 600_101))

        guard case .reset(let reason, let epoch, let resumeFrom, let gapUs) = decision else {
            return XCTFail("Expected a timeline reset")
        }
        XCTAssertEqual(reason, .timestampGap)
        XCTAssertEqual(epoch, 1)
        XCTAssertEqual(resumeFrom?.timestampUs, 600_101)
        XCTAssertEqual(gapUs, 600_001)
    }

    func testFrameOlderThanFreshnessBudgetIsRejected() {
        let timeline = TrackTimeline(
            policy: TimelinePolicy(freshnessBudgetUs: 100),
            timeSource: TestPipelineTimeSource()
        )
        timeline.onPlaybackPosition(1_000)

        let decision = timeline.onFrame(timedFrame(timestampUs: 899, keyframe: true))

        guard case .drop(let reason, let frame, let context) = decision else {
            return XCTFail("Expected stale frame drop")
        }
        XCTAssertEqual(reason, .staleVsPlayback)
        XCTAssertEqual(frame.timestampUs, 899)
        XCTAssertEqual(context.playbackPositionUs, 1_000)
        XCTAssertEqual(context.timestampDeltaUs, -101)
        XCTAssertEqual(context.freshnessBudgetUs, 100)
    }

    func testEpochChangeResetsAndRetainsResumeFrame() {
        let timeline = TrackTimeline(
            policy: TimelinePolicy(),
            timeSource: TestPipelineTimeSource()
        )
        XCTAssertAdmitted(timeline.onFrame(timedFrame(timestampUs: 1_000, epoch: 1)))

        let decision = timeline.onFrame(timedFrame(timestampUs: 10, epoch: 2))

        guard case .reset(let reason, let epoch, let resumeFrom, _) = decision else {
            return XCTFail("Expected publisher rewind reset")
        }
        XCTAssertEqual(reason, .publisherRewind)
        XCTAssertEqual(epoch, 2)
        XCTAssertEqual(resumeFrom?.timestampUs, 10)
    }

    func testOlderGenerationCannotRewindPlayback() {
        let timeline = TrackTimeline(timeSource: TestPipelineTimeSource())
        _ = timeline.onFrame(timedFrame(timestampUs: 1_000, epoch: 1))
        _ = timeline.onFrame(timedFrame(timestampUs: 10, epoch: 2))
        timeline.onPlaybackPosition(10)
        let edge = timeline.liveEdgeUs()
        guard case .superseded = timeline.onFrame(timedFrame(timestampUs: 2_000, epoch: 1)) else {
            return XCTFail("A superseded reader changed the timeline")
        }
        XCTAssertEqual(timeline.currentEpoch, 2)
        XCTAssertEqual(timeline.currentPlaybackPositionUs, 10)
        XCTAssertEqual(timeline.liveEdgeUs(), edge)
    }

    func testLiveEdgeKeepsMaximumObservedTimestampOffset() {
        let time = TestPipelineTimeSource(nowNanos: 1_000_000)
        let timeline = TrackTimeline(policy: TimelinePolicy(), timeSource: time)
        XCTAssertAdmitted(timeline.onFrame(
            timedFrame(timestampUs: 10_000),
            arrivalNanos: time.nowNanos
        ))
        time.nowNanos = 2_000_000
        XCTAssertAdmitted(timeline.onFrame(
            timedFrame(timestampUs: 9_000),
            arrivalNanos: time.nowNanos
        ))

        time.nowNanos = 5_000_000

        XCTAssertEqual(timeline.liveEdgeUs(), 14_000)
    }

    func testVideoEstimateAdaptsToPersistentArrivalDelayAndPreservesDecodeInputs() {
        let time = TestPipelineTimeSource()
        let timeline = TrackTimeline(
            timeSource: time,
            preserveDecodeDependencies: true,
            allowsForwardGaps: true,
            liveEdgeWindowUs: 1_000_000
        )
        XCTAssertAdmitted(timeline.onFrame(timedFrame(timestampUs: 0, keyframe: true)))

        time.nowNanos = 500_000_000
        XCTAssertAdmitted(timeline.onFrame(timedFrame(timestampUs: 40_000)))
        XCTAssertEqual(timeline.liveEdgeOffset(), 0)

        timeline.onPlaybackPosition(2_000_000)
        time.nowNanos = 1_020_000_000
        XCTAssertAdmitted(timeline.onFrame(timedFrame(timestampUs: 560_000)))
        XCTAssertEqual(timeline.liveEdgeOffset(), -460_000)

        // An arbitrarily sparse video cadence preserves decode dependencies.
        time.nowNanos = 21_020_000_000
        XCTAssertAdmitted(timeline.onFrame(timedFrame(timestampUs: 20_560_000)))
        let rewind = timeline.onFrame(timedFrame(timestampUs: 1_000))
        guard case .reset(reason: .timestampGap, _, _, _) = rewind else {
            return XCTFail("Expected a reset for the backward timestamp jump")
        }
    }

    func testVideoDelayChangesLiveEdgeWithoutChangingTimestampDomain() {
        let audio = TrackTimeline()
        let video = TrackTimeline(allowsForwardGaps: true, liveEdgeWindowUs: 1_000_000)
        let mapper = TimestampDomainMapper(audioTimeline: audio, videoTimeline: video)
        XCTAssertAdmitted(audio.onFrame(timedFrame(timestampUs: 0), arrivalNanos: 0))
        XCTAssertAdmitted(video.onFrame(timedFrame(timestampUs: 0), arrivalNanos: 0))
        for i in 1...60 {
            let pts = Int64(i * 40_000)
            XCTAssertAdmitted(video.onFrame(
                timedFrame(timestampUs: pts), arrivalNanos: UInt64(pts + 2_500_000) * 1_000
            ))
            XCTAssertNil(mapper.videoOffsetUs(thresholdUs: 2_000_000))
        }
        XCTAssertEqual(video.liveEdgeOffset(), -2_500_000)
        let _: TimelineDecision<String> = video.requestReset()
        XCTAssertAdmitted(video.onFrame(timedFrame(timestampUs: 2_440_000), arrivalNanos: 4_940_000_000))
        XCTAssertNil(mapper.videoOffsetUs(thresholdUs: 2_000_000))
        XCTAssertAdmitted(video.onFrame(timedFrame(timestampUs: 5_000_000), arrivalNanos: 5_000_000_000))
        XCTAssertEqual(video.liveEdgeOffset(), 0)
        XCTAssertNil(mapper.videoOffsetUs(thresholdUs: 2_000_000))
    }

    func testSeparateDomainsStayStableAcrossJitterUntilPublisherRewind() {
        let audio = TrackTimeline()
        let video = TrackTimeline(allowsForwardGaps: true, liveEdgeWindowUs: 1_000_000)
        let mapper = TimestampDomainMapper(audioTimeline: audio, videoTimeline: video)
        XCTAssertAdmitted(audio.onFrame(timedFrame(timestampUs: 6_000_000), arrivalNanos: 0))
        XCTAssertAdmitted(video.onFrame(timedFrame(timestampUs: 3_000_000), arrivalNanos: 0))
        // A delayed frame followed by a burst across the estimator's window boundary.
        for (pts, arrival) in [(4_000_000, 1_060_000), (4_033_333, 1_061_000), (4_066_666, 1_066_666)] {
            XCTAssertAdmitted(video.onFrame(
                timedFrame(timestampUs: Int64(pts)), arrivalNanos: UInt64(arrival) * 1_000
            ))
            XCTAssertEqual(
                mapper.audioTimeUs(videoTimeUs: UInt64(pts), thresholdUs: 2_000_000),
                UInt64(pts + 3_000_000)
            )
        }
        _ = video.onFrame(timedFrame(timestampUs: 0), arrivalNanos: 2_000_000_000)
        XCTAssertEqual(mapper.videoOffsetUs(thresholdUs: 2_000_000), 8_000_000)
        _ = audio.onFrame(timedFrame(timestampUs: 0, epoch: 2), arrivalNanos: 2_000_000_000)
        XCTAssertNil(mapper.videoOffsetUs(thresholdUs: 2_000_000))
    }

    func testTimestampMapperConvertsBetweenTrackOrigins() {
        let time = TestPipelineTimeSource(nowNanos: 1_000_000_000)
        let audio = TrackTimeline(policy: TimelinePolicy(), timeSource: time)
        let video = TrackTimeline(policy: TimelinePolicy(), timeSource: time)
        XCTAssertAdmitted(audio.onFrame(timedFrame(timestampUs: 6_000_000)))
        XCTAssertAdmitted(video.onFrame(timedFrame(timestampUs: 3_000_000)))
        let mapper = TimestampDomainMapper(audioTimeline: audio, videoTimeline: video)

        XCTAssertEqual(mapper.videoOffsetUs(thresholdUs: 2_000_000), 3_000_000)
        XCTAssertEqual(
            mapper.audioTimeUs(videoTimeUs: 10_000_000, thresholdUs: 2_000_000),
            13_000_000
        )
        XCTAssertEqual(
            mapper.videoTimeUs(audioTimeUs: 13_000_000, thresholdUs: 2_000_000),
            10_000_000
        )
    }

    private func XCTAssertAdmitted(
        _ decision: TimelineDecision<String>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .admit = decision else {
            return XCTFail("Expected admitted frame", file: file, line: line)
        }
    }
}

private final class TestPipelineTimeSource: PipelineTimeSource, @unchecked Sendable {
    var nowNanos: UInt64

    init(nowNanos: UInt64 = 0) {
        self.nowNanos = nowNanos
    }
}

private func timedFrame(
    timestampUs: Int64,
    keyframe: Bool = false,
    epoch: UInt64 = 1
) -> PipelineFrame<String> {
    PipelineFrame(
        payload: "frame",
        timestampUs: timestampUs,
        keyframe: keyframe,
        sizeBytes: 1,
        epoch: epoch
    )
}
