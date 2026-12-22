@testable import MoQKit
import XCTest

final class SessionLifecycleTests: XCTestCase {
    private enum DialError: Error { case failed }

    func testCloseWhileConnectingRejectsLateFailure() async {
        let session = Session(url: "https://example.invalid/moq")
        let dialStarted = expectation(description: "Dial entered")
        let (resumeDial, continuation) = AsyncStream<Void>.makeStream()
        let connect = Task {
            try await session.connect { _, _, _ in
                Session.Dial(
                    connect: {
                        dialStarted.fulfill()
                        for await _ in resumeDial {}
                        throw DialError.failed
                    },
                    cancel: {}
                )
            }
        }

        await fulfillment(of: [dialStarted], timeout: 5)
        await session.close()
        continuation.finish()

        switch await connect.result {
        case .failure(let error):
            XCTAssertEqual(error as? SessionError, .alreadyClosed)
        case .success:
            XCTFail("Connect unexpectedly succeeded")
        }

        var states: [SessionState] = []
        for await state in session.state { states.append(state) }
        XCTAssertEqual(states, [.idle, .connecting, .closed])
    }

    func testCancelWhileConnectingClosesSession() async {
        let session = Session(url: "https://example.invalid/moq")
        let dialStarted = expectation(description: "Dial entered")
        let (resumeDial, continuation) = AsyncStream<Void>.makeStream()
        let connect = Task {
            try await session.connect { _, _, _ in
                Session.Dial(
                    connect: {
                        dialStarted.fulfill()
                        for await _ in resumeDial {}
                        throw DialError.failed
                    },
                    cancel: {}
                )
            }
        }

        await fulfillment(of: [dialStarted], timeout: 5)
        connect.cancel()
        continuation.finish()

        switch await connect.result {
        case .failure(let error):
            XCTAssertTrue(error is CancellationError)
        case .success:
            XCTFail("Connect unexpectedly succeeded")
        }

        do {
            try await session.connect { _, _, _ in
                XCTFail("Closed session attempted a second dial")
                throw DialError.failed
            }
            XCTFail("Closed session accepted a second connect")
        } catch {
            XCTAssertEqual(error as? SessionError, .alreadyClosed)
        }

        await session.close()
        await session.close()
        var states: [SessionState] = []
        for await state in session.state { states.append(state) }
        XCTAssertEqual(states, [.idle, .connecting, .closed])
    }

    func testDuplicatePathPreservesOriginalPublisherRegistration() async throws {
        let session = Session(url: "https://example.invalid/moq")
        try await session.connect { _, _, _ in
            Session.Dial(connect: { nil }, cancel: {})
        }

        let original = try Publisher()
        let replacement = try Publisher()
        let path = "live/test"
        try await session.publish(path: path, publisher: original)

        do {
            try await session.publish(path: path, publisher: replacement)
            XCTFail("Session accepted a duplicate publisher path")
        } catch {
            XCTAssertEqual(
                error as? SessionError,
                .invalidConfiguration("A publisher is already active at \(path)")
            )
        }

        XCTAssertTrue(PublishControl.sync { original.broadcast != nil })
        XCTAssertTrue(PublishControl.sync { replacement.broadcast == nil })
        await session.unpublish(path: path)
        try await session.publish(path: path, publisher: replacement)
        await session.close()
    }

}
