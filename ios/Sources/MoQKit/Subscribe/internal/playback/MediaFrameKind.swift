import Foundation

enum MediaFrameKind: Sendable {
    case audio
    case video
}

extension MediaFrameKind {
    var eventName: String {
        switch self {
        case .audio:
            return "audio"
        case .video:
            return "video"
        }
    }
}
