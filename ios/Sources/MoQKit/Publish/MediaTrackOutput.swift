import CoreMedia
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

    func write(_ data: Data, initData: Data?, presentationTime: CMTime, clock: PublisherClock) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !data.isEmpty, presentationTime.isNumeric else { return }
        do {
            let isFirstFrame = producer == nil
            let target: Moq.Media.TrackProducer
            if let producer {
                target = producer
            } else {
                guard let initData, !initData.isEmpty else { return }
                target = try makeProducer(initData)
            }
            try clock.write(at: presentationTime) { timestampUs in
                try target.writeFrame(data, timestamp: Moq.Timestamp(value: timestampUs, scale: 1_000_000))
                producer = target
                if isFirstFrame { onActive() }
            }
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
