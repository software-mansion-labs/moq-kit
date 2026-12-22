@testable import MoQKit
import XCTest

final class FrameBufferTests: XCTestCase {
    func testResetRequiresKeyframeBeforeAdmission() {
        let buffer = FrameBuffer<String>(policy: AdmissionPolicy())
        _ = buffer.reset(epoch: 1)

        let delta = buffer.offer(timedBufferFrame(timestampUs: 1))
        let keyframe = buffer.offer(timedBufferFrame(timestampUs: 2, keyframe: true))

        XCTAssertEqual(delta, [.rejected(reason: .waitingForKeyframe)])
        XCTAssertEqual(keyframe, [.admitted])
        XCTAssertEqual(buffer.depth().frames, 1)
    }

    func testBufferDefaultsToPresentationOrder() {
        let buffer = FrameBuffer<String>(
            policy: AdmissionPolicy(requireKeyframeAfterReset: false)
        )

        _ = buffer.offer(timedBufferFrame(timestampUs: 30))
        _ = buffer.offer(timedBufferFrame(timestampUs: 10))
        _ = buffer.offer(timedBufferFrame(timestampUs: 20))

        XCTAssertEqual(buffer.removeFront()?.timestampUs, 10)
        XCTAssertEqual(buffer.removeFront()?.timestampUs, 20)
        XCTAssertEqual(buffer.removeFront()?.timestampUs, 30)
    }

    func testCompressedVideoPreservesReferenceOrderAndMeasuresPresentationSpan() {
        let buffer = FrameBuffer<String>(preserveInputOrder: true)
        for pts: Int64 in [0, 100, 33, 66] {
            XCTAssertEqual(
                buffer.offer(timedBufferFrame(timestampUs: pts, keyframe: pts == 0)), [.admitted]
            )
        }
        XCTAssertEqual(buffer.depth().durationUs, 100)
        XCTAssertEqual(buffer.lastTimestampUs, 100)
        XCTAssertEqual(buffer.removeFront()?.timestampUs, 0)
        XCTAssertNil(buffer.frontFrameIntervalUs)
        XCTAssertEqual(buffer.depth().durationUs, 67)
        XCTAssertEqual(buffer.removeFront()?.timestampUs, 100)
        XCTAssertEqual(buffer.frontFrameIntervalUs, 33)
        XCTAssertEqual(buffer.removeFront()?.timestampUs, 33)
        XCTAssertEqual(buffer.removeFront()?.timestampUs, 66)
    }

    func testOverflowEvictsWholeOldestGop() {
        let buffer = FrameBuffer<String>(
            policy: AdmissionPolicy(
                maxBytes: 100,
                maxFrames: 3,
                maxDurationUs: 1_000,
                requireKeyframeAfterReset: false
            )
        )

        _ = buffer.offer(timedBufferFrame(timestampUs: 0, keyframe: true))
        _ = buffer.offer(timedBufferFrame(timestampUs: 10))
        _ = buffer.offer(timedBufferFrame(timestampUs: 20))
        let effects = buffer.offer(timedBufferFrame(timestampUs: 30, keyframe: true))

        XCTAssertTrue(effects.contains(.evictedGop(
            count: 3,
            bytes: 3,
            depthBefore: BufferDepth(frames: 4, bytes: 4, durationUs: 30),
            depthAfter: BufferDepth(frames: 1, bytes: 1, durationUs: 0)
        )))
        XCTAssertEqual(buffer.peekFront()?.timestampUs, 30)
        XCTAssertEqual(buffer.depth().frames, 1)
    }
}

private func timedBufferFrame(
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
