import Foundation
import Moq

/// One encoder generation. Closing it fences late output before removing its catalog entry.
final class MediaTrackOutput {
    private let lock = NSLock()
    private var closed = false
    private var producer: Moq.Media.TrackProducer?
    private let makeProducer: (Data) throws -> Moq.Media.TrackProducer
    private let onActive: () -> Void
    private let onError: (Error) -> Void

    init(makeProducer: @escaping (Data) throws -> Moq.Media.TrackProducer,
         onActive: @escaping () -> Void, onError: @escaping (Error) -> Void) {
        self.makeProducer = makeProducer
        self.onActive = onActive
        self.onError = onError
    }

    func write(_ data: Data, initData: Data?, timestampUs: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        do {
            if producer == nil {
                guard let initData else { return }
                producer = try makeProducer(initData)
                onActive()
            }
            try producer?.writeFrame(data, timestamp: Moq.Timestamp(value: timestampUs, scale: 1_000_000))
        } catch {
            closed = true
            producer = nil
            onError(error)
        }
    }

    func fail(_ error: Error) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        producer = nil
        onError(error)
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        // A finished importer leaves its rendition listed. Release it to remove the rendition.
        producer = nil
    }
}
