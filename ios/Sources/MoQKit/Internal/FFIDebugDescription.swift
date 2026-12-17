import Foundation
import Moq

extension Moq.Media.Video {
    var moqKitDebugDescription: String {
        "codec=\(codec), width=\(coded?.width ?? 0), height=\(coded?.height ?? 0)"
    }
}

extension Moq.Media.Audio {
    var moqKitDebugDescription: String {
        "codec=\(codec), sampleRate=\(sampleRate), channels=\(channelCount)"
    }
}

extension Moq.Media.Container {
    var moqKitDescription: String {
        switch self {
        case .legacy:
            return "legacy"
        case .cmaf(let initData):
            return "cmaf{initBytes=\(initData.count)}"
        case .loc:
            return "loc"
        case .raw:
            return "raw"
        case .cts:
            return "cts"
        case .unknown:
            return "unknown"
        }
    }
}
