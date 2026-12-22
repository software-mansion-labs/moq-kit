import Foundation

/// Synchronous decisions shared by the player and its media adapters.
enum PlaybackCore {
    enum Completion: Equatable { case continuePlayback, takeOverForVideo, end }

    /// nil means the track is absent. A pending switch can still activate or abort.
    static func completion(
        audioEnded: Bool?, videoEnded: Bool?, switchingVideo: Bool
    ) -> Completion {
        let hasVideo = videoEnded == false || switchingVideo
        if hasVideo && audioEnded == true { return .takeOverForVideo }
        if !hasVideo && audioEnded != false { return .end }
        return .continuePlayback
    }

    static func canReuseRing(_ current: AudioTrackConfig, _ next: AudioTrackConfig) -> Bool {
        current.channelCount == next.channelCount && current.sampleRate == next.sampleRate
    }

    static func target(_ latency: Duration) -> Duration {
        min(max(latency, .milliseconds(1)), .microseconds(PipelinePolicies.admission.maxDurationUs))
    }
}

struct AudioInterruptionRecovery {
    enum Event: Sendable {
        case began
        case ended(shouldResume: Bool)
        case timedOut
    }

    enum Action: Equatable {
        case ignore
        case pause
        case resume
        case fail(String)
    }

    private enum State {
        case ready
        case waiting
        case failed
    }

    private var state: State = .ready

    mutating func receive(_ event: Event) -> Action {
        switch (state, event) {
        case (.ready, .began):
            state = .waiting
            return .pause
        case (.waiting, .ended(shouldResume: true)):
            state = .ready
            return .resume
        case (.waiting, .ended(shouldResume: false)):
            state = .failed
            return .fail("Audio playback requires user action after the interruption")
        case (.waiting, .timedOut):
            state = .failed
            return .fail("Audio interruption did not end within the recovery window")
        default:
            return .ignore
        }
    }
}
