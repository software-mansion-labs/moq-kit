import Moq
@testable import MoQKit
import XCTest

final class BroadcastSubscriptionTests: XCTestCase {
    func testResolvesAnnouncedBroadcastUsingFullPathAndEmitsRelativePath() async throws {
        let origin = Moq.OriginProducer()
        let consumer = origin.consume()
        let session = Session(url: "http://localhost:4443/anon")
        let subscription = BroadcastSubscription(
            prefix: "live", session: session, consumer: consumer,
            announced: try consumer.announced(prefix: "live")
        )
        defer { subscription.cancel() }
        let routeUpdates = try consumer.announced(prefix: "live")
        defer { routeUpdates.cancel() }

        let route = try origin.route(path: "live/game", hidden: true)
        defer { try? route.broadcast.close() }
        let publisher = try Publisher()
        try publisher.attachRoute(route)

        let resolved = expectation(description: "Announced broadcast resolved")
        let observer = Task {
            var broadcasts = subscription.broadcasts.makeAsyncIterator()
            let broadcast = await broadcasts.next()
            XCTAssertEqual(broadcast?.path, "game")
            resolved.fulfill()
        }
        defer { observer.cancel() }
        await fulfillment(of: [resolved], timeout: 5)

        let announced = expectation(description: "Publisher route announced")
        let retracted = expectation(description: "Publisher route retracted")
        let routeObserver = Task {
            for try await update in routeUpdates {
                switch update {
                case .present(let announcement) where announcement.prefix == "live/game":
                    announced.fulfill()
                case .absent(let announcement) where announcement.prefix == "live/game":
                    retracted.fulfill()
                    return
                default:
                    continue
                }
            }
        }
        defer { routeObserver.cancel() }
        await fulfillment(of: [announced], timeout: 5)
        await publisher.stop()
        await fulfillment(of: [retracted], timeout: 5)

        subscription.cancel()
        XCTAssertTrue(subscription.isFinished)
    }
}
