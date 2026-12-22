import CoreMedia
import XCTest
@testable import MoQKit

final class PublisherTimingTests: XCTestCase {
    func testAudioPacketTimeCarriesAcrossInputBuffers() {
        var cursor = AudioPacketCursor()
        let inputStart = CMTime(value: 480_000, timescale: 48_000)
        let inputDuration = CMTime(value: 512, timescale: 48_000)
        let packetDuration = 1024.0 / 48_000

        cursor.acceptInput(at: inputStart, duration: inputDuration.seconds)
        // The converter holds this initial buffer without yielding an AAC packet.
        let secondStart = CMTimeAdd(inputStart, inputDuration)
        XCTAssertFalse(cursor.isDiscontinuous(at: secondStart, packetDuration: packetDuration))
        cursor.acceptInput(at: secondStart, duration: inputDuration.seconds)
        XCTAssertEqual(cursor.nextPacket(samples: 1024, sampleRate: 48_000), inputStart)

        let thirdStart = CMTimeAdd(secondStart, inputDuration)
        cursor.acceptInput(at: thirdStart, duration: 2048.0 / 48_000)
        XCTAssertEqual(cursor.nextPacket(samples: 1024, sampleRate: 48_000), thirdStart)
        XCTAssertEqual(
            cursor.nextPacket(samples: 1024, sampleRate: 48_000),
            CMTimeAdd(thirdStart, CMTime(value: 1024, timescale: 48_000))
        )
        XCTAssertTrue(cursor.isDiscontinuous(at: inputStart, packetDuration: packetDuration))
        XCTAssertTrue(cursor.isDiscontinuous(at: CMTime(value: 11, timescale: 1), packetDuration: packetDuration))
    }

    func testAudioPacketClockTracksAnHourOfSourceSkew() {
        let interval = 0.020
        let count = 180_000
        for skew in [-0.00005, 0.00005] {
            var cursor = AudioPacketCursor()
            var maximumError: Double = 0
            var maximumIntervalError: Double = 0
            var previous: CMTime?
            var discontinuities = 0
            for index in 0 ..< count {
                let sourceTime = 500 + Double(index) * interval * (1 + skew)
                let pts = CMTime(seconds: sourceTime, preferredTimescale: 1_000_000_000)
                if cursor.isDiscontinuous(at: pts, packetDuration: interval) {
                    discontinuities += 1
                }
                cursor.acceptInput(at: pts, duration: interval)
                let packetPTS = cursor.nextPacket(samples: 960, sampleRate: 48_000)
                maximumError = max(maximumError, abs(packetPTS.seconds - sourceTime))
                if let previous {
                    let elapsed = CMTimeSubtract(packetPTS, previous).seconds
                    maximumIntervalError = max(maximumIntervalError, abs(elapsed - interval))
                }
                previous = packetPTS
            }
            XCTAssertEqual(discontinuities, 0)
            XCTAssertLessThan(maximumError, 0.0002)
            XCTAssertLessThan(maximumIntervalError, 0.000002)
        }
    }

    func testFirstSuccessfulWriteEstablishesPublicationEpoch() throws {
        enum WriteError: Error { case rejected }
        let clock = PublisherClock()
        var timestamps: [UInt64] = []

        clock.write(at: .invalid) { timestamps.append($0) }
        XCTAssertThrowsError(try clock.write(at: CMTime(value: 1, timescale: 1)) { _ in
            throw WriteError.rejected
        })
        clock.write(at: CMTime(value: 2, timescale: 1)) { timestamps.append($0) }
        clock.write(at: CMTime(value: 204, timescale: 100)) { timestamps.append($0) }
        XCTAssertEqual(timestamps, [0, 40_000])
    }
}
