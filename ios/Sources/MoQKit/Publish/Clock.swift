import CoreMedia
import Foundation

/// A thread-safe clock that converts presentation timestamps to microseconds
/// relative to the first successful write across all tracks.
///
/// All tracks in a ``Publisher`` share the same `PublisherClock` instance so that
/// audio and video timestamps are aligned to a common epoch.
final class PublisherClock: @unchecked Sendable {
    private var epoch: CMTime?
    private let lock = NSLock()

    /// Commits the epoch only when the first eligible write succeeds.
    func write(at pts: CMTime, _ operation: (UInt64) throws -> Void) rethrows {
        guard pts.isNumeric else { return }
        let existingEpoch: CMTime? = try lock.withLock {
            if let epoch { return epoch }
            try operation(0)
            epoch = pts
            return nil
        }
        guard let existingEpoch else { return }
        let delta = CMTimeSubtract(pts, existingEpoch)
        let us = CMTimeConvertScale(delta, timescale: 1_000_000, method: .default)
        guard us.isNumeric else { return }
        try operation(UInt64(max(0, us.value)))
    }

    /// Reset the clock for restarting a broadcast.
    func reset() {
        lock.withLock {
            epoch = nil
        }
    }
}
