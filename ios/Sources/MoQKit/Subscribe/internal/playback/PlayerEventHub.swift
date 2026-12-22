import Foundation

final class PlayerEventHub: @unchecked Sendable {
    typealias Listener = @Sendable (PlayerEvent) -> Void

    private let lock = UnfairLock()
    private let clock: ContinuousClock
    private var listeners: [UUID: Listener] = [:]
    private var deliveries: [UUID: PlayerCallbackDelivery<PlayerEvent>] = [:]
    private var sequence: UInt64 = 0

    init(clock: ContinuousClock = ContinuousClock()) {
        self.clock = clock
    }

    func subscribe(
        _ listener: @escaping @MainActor @Sendable (PlayerEvent) -> Void
    ) -> PlayerEventSubscription {
        let id = UUID()
        let delivery = PlayerCallbackDelivery(listener)
        lock.withLock {
            deliveries[id] = delivery
        }
        return PlayerEventSubscription { [weak self, weak delivery] in
            delivery?.cancel()
            self?.lock.withLock {
                self?.deliveries[id] = nil
            }
        }
    }

    func removeListeners() {
        // A listener can own a subscription whose deinit re-enters this hub.
        let removed = lock.withLock {
            defer {
                deliveries.removeAll()
                listeners.removeAll()
            }
            return (deliveries, listeners)
        }
        withExtendedLifetime(removed) {}
    }

    func subscribeInternal(
        _ listener: @escaping Listener
    ) -> PlayerEventSubscription {
        let id = UUID()
        lock.withLock {
            listeners[id] = listener
        }
        return PlayerEventSubscription { [weak self] in
            self?.lock.withLock {
                self?.listeners[id] = nil
            }
        }
    }

    @discardableResult
    func emit(_ type: PlayerEventType) -> PlayerEvent {
        let timestamp = clock.now
        let result: (PlayerEvent, [Listener]) = lock.withLock {
            sequence = sequence &+ 1
            let event = PlayerEvent(
                type: type,
                timestamp: timestamp,
                sequence: sequence
            )
            for delivery in deliveries.values {
                delivery.enqueue(event)
            }
            return (event, Array(listeners.values))
        }

        for listener in result.1 {
            listener(result.0)
        }
        return result.0
    }
}

/// Enqueue under the originating owner's lock to preserve publication order.
/// Cancellation is checked on the main queue immediately before delivery.
final class PlayerCallbackDelivery<Value: Sendable>: @unchecked Sendable {
    private let listener: @MainActor @Sendable (Value) -> Void
    private let lock = UnfairLock()
    private var active = true

    init(_ listener: @escaping @MainActor @Sendable (Value) -> Void) {
        self.listener = listener
    }

    func enqueue(_ value: Value) {
        DispatchQueue.main.async { [self] in
            guard lock.withLock({ active }) else { return }
            listener(value)
        }
    }

    func cancel() {
        lock.withLock { active = false }
    }
}

extension MediaFrameKind {
    var playerTrackKind: PlayerTrackKind {
        switch self {
        case .audio:
            return .audio
        case .video:
            return .video
        }
    }
}
