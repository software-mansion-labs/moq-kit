@testable import MoQKit
import XCTest

final class VideoDrainPolicyTests: XCTestCase {
    func testFrozenVideoClockReanchorsAndResumesOnSubmittedCoverage() {
        var horizon = VideoPresentationHorizon()
        horizon.recordSubmission(presentationTimeUs: 1_000_000, durationUs: 40_000, playheadUs: 1_000_000)
        XCTAssertEqual(horizon.evaluateStallStart(at: 1_040_000), .beginStall)

        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 1_400_000, durationUs: 40_000, playheadUs: 1_040_000,
            leadUs: 100_000, latestSubmittedPTSUs: horizon.latestSubmittedPTSUs,
            videoDriven: true, stalled: horizon.isStalled
        ), .reanchor(positionUs: 1_400_000))

        XCTAssertEqual(horizon.recordSubmission(
            presentationTimeUs: 1_400_000, durationUs: 40_000, playheadUs: 1_400_000
        ), .stallEnded(endUs: 1_440_000))
    }

    func testAudioMasterNeverReanchorsDuringVideoStall() {
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 1_400_000, durationUs: 40_000, playheadUs: 1_040_000,
            leadUs: 100_000, latestSubmittedPTSUs: 1_000_000,
            videoDriven: false, stalled: true
        ), .submit(display: true))
    }

    func testPersistentArrivalDelayKeepsArrivingFramesDisplayable() {
        // The estimate still reflects the old path, but the drained sample must be
        // evaluated against the actual presentation clock.
        let target = VideoDrainPolicy.bufferedTarget(
            projectedUs: 2_500_000, frontUs: 1_960_000, bufferedEndUs: 2_000_000
        )
        XCTAssertEqual(target, 2_000_000)
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 1_960_000, durationUs: 40_000, playheadUs: target,
            leadUs: 100_000, latestSubmittedPTSUs: 1_920_000,
            videoDriven: true, stalled: false
        ), .submit(display: false))
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 2_000_000, durationUs: 40_000, playheadUs: target,
            leadUs: 100_000, latestSubmittedPTSUs: 1_920_000,
            videoDriven: true, stalled: false
        ), .submit(display: true))

        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 2_040_000, durationUs: 40_000, playheadUs: 2_100_000,
            leadUs: 100_000, latestSubmittedPTSUs: 2_000_000,
            videoDriven: true, stalled: true
        ), .reanchor(positionUs: 2_040_000))
    }

    func testAudioMasterDisplaysLatestLatePictureAfterSustainedDelay() {
        let playheadUs: UInt64 = 10_000_000
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 8_000_000, durationUs: 40_000, playheadUs: playheadUs,
            leadUs: 100_000, latestSubmittedPTSUs: nil, videoDriven: false, stalled: true,
            nextPresentationUs: 8_040_000
        ), .submit(display: false))
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 8_040_000, durationUs: 40_000, playheadUs: playheadUs,
            leadUs: 100_000, latestSubmittedPTSUs: nil, videoDriven: false, stalled: true
        ), .displayImmediately)
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 8_020_000, durationUs: 40_000, playheadUs: playheadUs + 40_000,
            leadUs: 100_000, latestSubmittedPTSUs: playheadUs, videoDriven: false, stalled: false,
            sourceOrder: .obsolete
        ), .submit(display: false))
    }

    func testReorderedPictureCanDisplayOnlyWhileItsScheduledTimeIsStillAvailable() {
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 33_333, durationUs: 33_333, playheadUs: 0,
            leadUs: 100_000, latestSubmittedPTSUs: 100_000, videoDriven: false, stalled: false,
            sourceOrder: .reordered
        ), .submit(display: true))
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 33_333, durationUs: 33_333, playheadUs: 50_000,
            leadUs: 100_000, latestSubmittedPTSUs: 100_000, videoDriven: false, stalled: false,
            sourceOrder: .reordered
        ), .submit(display: false))
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 33_333, durationUs: 33_333, playheadUs: 0,
            leadUs: 100_000, latestSubmittedPTSUs: 100_000, videoDriven: false, stalled: false,
            sourceOrder: .obsolete
        ), .submit(display: false))
    }

    func testSparseDeltaCanReanchorInPreviouslySubmittedAudioDomain() {
        let priorSourceUs: UInt64 = 10_000_000
        let nextDeltaUs: UInt64 = 30_000_000
        let retainedOffsetUs: Int64 = 3_000_000
        let priorPresentationUs = TimestampDomainMapper.audioTimeUs(
            videoTimeUs: priorSourceUs, offsetUs: retainedOffsetUs
        )
        let nextPresentationUs = TimestampDomainMapper.audioTimeUs(
            videoTimeUs: nextDeltaUs, offsetUs: retainedOffsetUs
        )
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: nextPresentationUs, durationUs: 33_333,
            playheadUs: priorPresentationUs + 33_333, leadUs: 50_000,
            latestSubmittedPTSUs: priorPresentationUs, videoDriven: true, stalled: true
        ), .reanchor(positionUs: 33_000_000))
    }

    func testSparseStartupWaitsForTargetThenShowsSingleKeyframe() {
        XCTAssertEqual(
            VideoDrainPolicy.startupDelayUs(targetUs: 100_000, bufferedForUs: 40_000), 60_000
        )
        XCTAssertEqual(
            VideoDrainPolicy.startupDelayUs(targetUs: 100_000, bufferedForUs: 100_000), 0
        )
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: 20_000_000, durationUs: 40_000, playheadUs: 33_333,
            leadUs: 50_000, latestSubmittedPTSUs: 0, videoDriven: true, stalled: true
        ), .reanchor(positionUs: 20_000_000))
    }

    func testStartupAtBoundUsesLastAttainableFrameAtCurrentCadence() {
        XCTAssertFalse(VideoDrainPolicy.canStart(
            frameCount: 149, bufferedDurationUs: 4_933_333, targetUs: 5_000_000,
            nextFrameIntervalUs: 33_333, durationLimitUs: 5_000_000
        ))
        XCTAssertTrue(VideoDrainPolicy.canStart(
            frameCount: 150, bufferedDurationUs: 4_966_667, targetUs: 5_000_000,
            nextFrameIntervalUs: 33_333, durationLimitUs: 5_000_000
        ))
    }

    func testOneFramePerSecondKeepsCoverageDuringLeadWait() {
        var horizon = VideoPresentationHorizon()
        let intervalUs: UInt64 = 1_000_000
        XCTAssertTrue(VideoDrainPolicy.canStart(
            frameCount: 2, bufferedDurationUs: intervalUs, targetUs: 100_000,
            nextFrameIntervalUs: intervalUs, durationLimitUs: 5_000_000
        ))
        let durationUs = horizon.durationUs(
            at: 0, sampleDurationUs: nil, frontFrameIntervalUs: intervalUs
        )
        XCTAssertEqual(horizon.recordSubmission(
            presentationTimeUs: 0, durationUs: durationUs, playheadUs: 900_000
        ), .horizonExtended(endUs: 1_000_000))
        XCTAssertEqual(VideoDrainPolicy.decide(
            presentationUs: intervalUs, durationUs: durationUs, playheadUs: 800_000,
            leadUs: VideoDrainPolicy.renderLeadUs(intervalUs: intervalUs),
            latestSubmittedPTSUs: 0, videoDriven: true, stalled: false
        ), .wait(delayUs: 100_000))
        XCTAssertEqual(horizon.evaluateStallStart(at: 900_000), .wait(delayUs: 100_000))
    }
}
