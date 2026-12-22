@testable import MoQKit
import XCTest

final class PlaybackPacketBufferTests: XCTestCase {
    func testSlowConsumerReportsEvictionsWithFirstRetainedPacket() async throws {
        let slow = PlaybackPacketBuffer(packetLimit: 2)
        let fast = PlaybackPacketBuffer(packetLimit: 2)
        var fastReader = fast.frames.makeAsyncIterator()

        for index in 1...4 {
            let packet = makePacket(index)
            slow.enqueue(packet)
            fast.enqueue(packet)
            let delivered = try await fastReader.next()
            XCTAssertEqual(delivered?.frame.timestampUs, UInt64(index))
            XCTAssertEqual(delivered?.droppedCount, 0)
        }

        slow.finish(nil)
        var slowReader = slow.frames.makeAsyncIterator()
        let first = try await slowReader.next()
        XCTAssertEqual(first?.frame.timestampUs, 3)
        XCTAssertEqual(first?.arrivalNanos, 300)
        XCTAssertEqual(first?.droppedCount, 2)
        XCTAssertEqual(first?.droppedBytes, 3)
        let second = try await slowReader.next()
        XCTAssertEqual(second?.frame.timestampUs, 4)
        XCTAssertEqual(second?.droppedCount, 0)
        let end = try await slowReader.next()
        XCTAssertNil(end)
        fast.finish(nil)
    }

    func testByteLimitEvictsOldestAndMarksOversizedRejectionInSourceOrder() async throws {
        let buffer = PlaybackPacketBuffer(packetLimit: 10, byteLimit: 5)
        buffer.enqueue(makePacket(1))
        buffer.enqueue(makePacket(2))
        buffer.enqueue(makePacket(3))
        buffer.enqueue(makePacket(6))

        var reader = buffer.frames.makeAsyncIterator()
        let first = try await reader.next()
        XCTAssertEqual(first?.frame.timestampUs, 2)
        XCTAssertEqual(first?.droppedCount, 1)
        XCTAssertEqual(first?.droppedBytes, 1)
        let second = try await reader.next()
        XCTAssertEqual(second?.frame.timestampUs, 3)
        XCTAssertEqual(second?.droppedCount, 0)

        buffer.enqueue(makePacket(4))
        buffer.finish(nil)
        let afterRejection = try await reader.next()
        XCTAssertEqual(afterRejection?.frame.timestampUs, 4)
        XCTAssertEqual(afterRejection?.droppedCount, 1)
        XCTAssertEqual(afterRejection?.droppedBytes, 6)
    }

    func testUpstreamErrorFollowsRemainingPackets() async throws {
        let buffer = PlaybackPacketBuffer(packetLimit: 1)
        buffer.enqueue(makePacket(1))
        buffer.finish(TestError.upstream)
        buffer.enqueue(makePacket(2))

        var reader = buffer.frames.makeAsyncIterator()
        let last = try await reader.next()
        XCTAssertEqual(last?.frame.timestampUs, 1)
        do {
            _ = try await reader.next()
            XCTFail("Expected upstream error")
        } catch TestError.upstream {
        }
    }

    private func makePacket(_ index: Int) -> PlaybackPacket {
        PlaybackPacket(
            frame: MediaFrame(
                payload: Data(repeating: 0, count: index),
                timestampUs: UInt64(index),
                keyframe: index == 1
            ),
            arrivalNanos: UInt64(index * 100)
        )
    }

    private enum TestError: Error {
        case upstream
    }
}
