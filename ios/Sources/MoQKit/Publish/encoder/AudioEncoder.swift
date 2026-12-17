import CoreMedia
import Foundation
import Moq

/// Common interface for codec-specific audio encoders.
protocol AudioEncoding {
    func encode(_ sampleBuffer: CMSampleBuffer) throws -> [EncodedAudioFrame]
    func buildInitData() -> Data
    func stop()
}

/// Coordinates audio encoding by delegating to a codec-specific encoder (AAC or Opus).
final class AudioEncoder: @unchecked Sendable {
    private var encoder: AudioEncoding?
    private var handler: ((EncodedAudioFrame) -> Void)?
    private var sentInitData = false
    private var onError: (Error) -> Void = { _ in }

    let config: AudioEncoderConfig

    init(config: AudioEncoderConfig) {
        self.config = config
    }

    func start(onError: @escaping (Error) -> Void = { _ in }, handler: @escaping (EncodedAudioFrame) -> Void) throws {
        self.handler = handler
        self.onError = onError
        sentInitData = false

        switch config.codec {
        case .aac:
            encoder = AACEncoder(config: config)
        case .opus:
            encoder = OpusEncoder(config: config)
        }
    }

    func encode(_ sampleBuffer: CMSampleBuffer) {
        do {
            let frames = try encoder?.encode(sampleBuffer) ?? []
            for var frame in frames {
                if !sentInitData {
                    frame.initData = encoder?.buildInitData()
                    sentInitData = true
                }
                handler?(frame)
            }
        } catch { onError(error) }
    }

    func stop() {
        encoder?.stop()
        encoder = nil
        handler = nil
    }
}

// MARK: - Types

struct EncodedAudioFrame {
    let data: Data
    let presentationTime: CMTime
    var initData: Data?
}

/// Codec for audio encoding.
public enum AudioCodec: String, Sendable, Hashable, Codable, CaseIterable {
    /// AAC-LC.
    case aac
    /// Opus.
    case opus
}

/// Configuration for MoQKit's audio encoder.
public struct AudioEncoderConfig: Sendable, Codable {
    /// Audio codec to encode.
    public var codec: AudioCodec
    /// Sample rate in Hz.
    public var sampleRate: Double
    /// Number of output channels.
    public var channels: UInt32
    /// Target bitrate in bits per second.
    public var bitrate: UInt32

    /// Creates an audio encoder configuration.
    public init(
        codec: AudioCodec = .opus,
        sampleRate: Double = 48000,
        channels: UInt32 = 1,
        bitrate: UInt32 = 128_000
    ) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitrate = bitrate
    }

    var format: Moq.Media.AudioFormat {
        switch codec {
        case .aac: return .aac()
        case .opus: return .opus()
        }
    }
}
