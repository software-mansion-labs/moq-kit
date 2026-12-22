import XCTest

@testable import MoQKit

final class AudioPlaybackRecoveryTests: XCTestCase {
    func testInterruptionTimeoutIgnoresDuplicateBeginAndLateResume() {
        var recovery = AudioInterruptionRecovery()
        XCTAssertEqual(recovery.receive(.began), .pause)
        XCTAssertEqual(recovery.receive(.began), .ignore)
        XCTAssertEqual(
            recovery.receive(.timedOut),
            .fail("Audio interruption did not end within the recovery window")
        )
        XCTAssertEqual(recovery.receive(.ended(shouldResume: true)), .ignore)
        XCTAssertEqual(recovery.receive(.timedOut), .ignore)
    }

    func testInterruptionEndRequiresResumeHint() {
        var recovery = AudioInterruptionRecovery()
        XCTAssertEqual(recovery.receive(.ended(shouldResume: true)), .ignore)
        XCTAssertEqual(recovery.receive(.began), .pause)
        XCTAssertEqual(recovery.receive(.ended(shouldResume: true)), .resume)
        XCTAssertEqual(recovery.receive(.timedOut), .ignore)
        XCTAssertEqual(recovery.receive(.began), .pause)
        XCTAssertEqual(
            recovery.receive(.ended(shouldResume: false)),
            .fail("Audio playback requires user action after the interruption")
        )
        XCTAssertEqual(recovery.receive(.ended(shouldResume: true)), .ignore)
        XCTAssertEqual(recovery.receive(.began), .ignore)
    }

    func testRenderPositionPublishesOneCompleteLatestSnapshot() {
        let mailbox = AudioRenderPositionMailbox()
        XCTAssertNil(mailbox.take())
        mailbox.publish(timestampUs: 12, hostTime: 34)
        mailbox.publish(timestampUs: 0, hostTime: 56)
        let position = mailbox.take()
        XCTAssertEqual(position?.timestampUs, 0)
        XCTAssertEqual(position?.hostTime, 56)
        XCTAssertNil(mailbox.take())
        mailbox.publish(timestampUs: 78, hostTime: 90)
        mailbox.clear()
        XCTAssertNil(mailbox.take())
    }
}
