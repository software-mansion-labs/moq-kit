import Foundation

struct PlaybackPacket: Sendable {
    let frame: MediaFrame
    let arrivalNanos: UInt64
    var droppedCount: Int = 0
    var droppedBytes: UInt64 = 0
}

final class PlaybackStream: @unchecked Sendable {
    let frames: AsyncThrowingStream<PlaybackPacket, Error>
    private let lock = UnfairLock()
    private var closeHandler: (@Sendable () -> Void)?

    init(
        frames: AsyncThrowingStream<PlaybackPacket, Error>,
        close: @escaping @Sendable () -> Void = {}
    ) {
        self.frames = frames
        self.closeHandler = close
    }

    func close() {
        let close = lock.withLock {
            defer { closeHandler = nil }
            return closeHandler
        }
        close?()
    }

    deinit {
        close()
    }
}

/// A single bounded backlog of compressed media for one player. The wakeup
/// stream carries only a signal, so it cannot retain another copy of a packet.
final class PlaybackPacketBuffer: @unchecked Sendable {
    private let lock = UnfairLock()
    private let packetLimit: Int
    private let byteLimit: Int
    private let signals: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private var packets: [PlaybackPacket] = []
    private var bufferedBytes = 0
    private var rejectedCount = 0
    private var rejectedBytes: UInt64 = 0
    private var droppedCount = 0
    private var droppedBytes: UInt64 = 0
    private var finished = false
    private var error: Error?

    init(
        packetLimit: Int = 128,
        byteLimit: Int = 64 * 1024 * 1024,
        onCancelled: @escaping @Sendable () -> Void = {}
    ) {
        precondition(packetLimit > 0 && byteLimit > 0)
        self.packetLimit = packetLimit
        self.byteLimit = byteLimit
        let wakeup = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.signals = wakeup.stream
        self.signal = wakeup.continuation
        signal.onTermination = { termination in
            if case .cancelled = termination { onCancelled() }
        }
    }

    var frames: AsyncThrowingStream<PlaybackPacket, Error> {
        AsyncThrowingStream(unfolding: { [self] in
            var iterator = signals.makeAsyncIterator()
            while !Task.isCancelled {
                let (packet, done, error) = lock.withLock {
                    (pop(), finished, self.error)
                }
                if let packet { return packet }
                if done {
                    if let error { throw error }
                    return nil
                }
                // Closure and task cancellation both wake an idle iterator.
                _ = await iterator.next()
            }
            return nil
        })
    }

    func enqueue(_ packet: PlaybackPacket) {
        let added = lock.withLock {
            guard !finished else { return false }
            let bytes = packet.frame.payload.count
            guard bytes <= byteLimit else {
                // Older packets precede this rejection. The next accepted packet
                // carries the discontinuity in its actual source order.
                rejectedCount += packet.droppedCount + 1
                rejectedBytes += packet.droppedBytes + UInt64(bytes)
                return false
            }
            while packets.count == packetLimit || bufferedBytes > byteLimit - bytes {
                let evicted = packets.removeFirst()
                let bytes = evicted.frame.payload.count
                bufferedBytes -= bytes
                droppedCount += evicted.droppedCount + 1
                droppedBytes += evicted.droppedBytes + UInt64(bytes)
            }
            var packet = packet
            packet.droppedCount += rejectedCount
            packet.droppedBytes += rejectedBytes
            rejectedCount = 0
            rejectedBytes = 0
            bufferedBytes += bytes
            packets.append(packet)
            return true
        }
        if added { signal.yield() }
    }

    func finish(_ error: Error?) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            self.error = error
        }
        signal.finish()
    }

    private func pop() -> PlaybackPacket? {
        guard !packets.isEmpty else { return nil }
        var packet = packets.removeFirst()
        bufferedBytes -= packet.frame.payload.count
        packet.droppedCount += droppedCount
        packet.droppedBytes += droppedBytes
        droppedCount = 0
        droppedBytes = 0
        return packet
    }
}
