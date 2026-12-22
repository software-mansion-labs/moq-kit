import CoreMedia
import Foundation
import Moq

/// Push-based source for publishing app-defined binary messages on an object track.
///
/// Create one emitter per published data track, hand it to ``Publisher/addDataTrack(name:source:)``,
/// then keep a reference and call ``send(_:)`` whenever your app has a new payload.
public final class DataTrackEmitter: @unchecked Sendable {
    private let lock = NSLock()
    private var producer: Moq.TrackProducer?
    private var clock: PublisherClock?
    private var lastTimestampUs: UInt64?

    /// Creates an emitter that can be attached to a published data track.
    public init() {}

    internal func attach(_ producer: Moq.TrackProducer, clock: PublisherClock) {
        lock.withLock {
            self.clock = clock
            self.producer = producer
            lastTimestampUs = nil
        }
    }

    internal func detach() {
        lock.withLock {
            producer = nil
            clock = nil
        }
    }

    /// Publishes one object on the track.
    ///
    /// If the track has not started yet, or has already stopped, this is a no-op.
    public func send(_ data: Data) throws {
        try lock.withLock {
            guard let producer, let clock else { return }
            // Each object starts a group, so even writes in the same microsecond need distinct keys.
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            try clock.write(at: now) { offset in
                let timestampUs = max(offset, lastTimestampUs.map { $0 + 1 } ?? 0)
                try producer.writeFrame(data, timestamp: Moq.Timestamp(value: timestampUs, scale: 1_000_000))
                lastTimestampUs = timestampUs
            }
        }
    }
}
