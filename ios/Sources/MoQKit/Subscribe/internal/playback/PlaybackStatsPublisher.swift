import Foundation

typealias PlaybackStatsListener = @MainActor @Sendable (PlaybackStats) -> Void

struct PlaybackStatsPublisher {
    private var statsListeners: [UUID: PlayerCallbackDelivery<PlaybackStats>] = [:]
    private var latestStats: PlaybackStats = .empty
    private var hasPublishedStats = false

    var currentStats: PlaybackStats {
        latestStats
    }

    mutating func reset() {
        latestStats = .empty
        hasPublishedStats = false
        notify(.empty)
    }

    mutating func publishStats(_ stats: PlaybackStats, snapshot: PlaybackStats) {
        latestStats = stats
        hasPublishedStats = true
        notify(snapshot)
    }

    mutating func addListener(
        id: UUID,
        listener: PlayerCallbackDelivery<PlaybackStats>
    ) -> PlaybackStats? {
        statsListeners[id] = listener
        return hasPublishedStats ? latestStats : nil
    }

    private func notify(_ snapshot: PlaybackStats) {
        for listener in statsListeners.values {
            listener.enqueue(snapshot)
        }
    }

    mutating func takeListeners() -> [UUID: PlayerCallbackDelivery<PlaybackStats>] {
        defer { statsListeners.removeAll() }
        return statsListeners
    }

    mutating func removeListener(id: UUID) {
        statsListeners[id] = nil
    }
}
