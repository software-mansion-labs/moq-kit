import Moq
import AVFoundation

// MARK: - AudioDecoder

/// Decodes compressed audio (AAC/Opus) to non-interleaved Float32 PCM using `AVAudioConverter`.
final class AudioDecoder: @unchecked Sendable {
    let outputFormat: AVAudioFormat
    private let framesPerPacket: AVAudioFrameCount

    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private var isFirstPacket = true

    init(config: Moq.Media.Audio) throws {
        let codec = config.codec.lowercased()

        let formatID: AudioFormatID
        let fpp: AVAudioFrameCount
        if codec.hasPrefix("mp4a") || codec == "aac" {
            formatID = kAudioFormatMPEG4AAC
            fpp = 1024
        } else if codec == "opus" {
            formatID = kAudioFormatOpus
            fpp = 0
        } else {
            throw SessionError.unsupportedCodec(config.codec)
        }
        self.framesPerPacket = fpp

        // Build input AudioStreamBasicDescription
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(config.sampleRate),
            mFormatID: formatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(fpp),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(config.channelCount),
            mBitsPerChannel: 0,
            mReserved: 0
        )

        guard let inFmt = AVAudioFormat(streamDescription: &asbd) else {
            throw SessionError.audioDecoderFailed("Failed to create input AVAudioFormat")
        }

        // Apply magic cookie if present
        if let descData = config.description, !descData.isEmpty {
            inFmt.magicCookie = descData
        }

        self.inputFormat = inFmt

        // Output: PCM Float32 non-interleaved (required by AVAudioEngine's mainMixerNode)
        guard
            let outFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Float64(config.sampleRate),
                channels: AVAudioChannelCount(config.channelCount),
                interleaved: false
            )
        else {
            throw SessionError.audioDecoderFailed("Failed to create output AVAudioFormat")
        }
        self.outputFormat = outFmt

        guard let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw SessionError.audioDecoderFailed(
                "Failed to create AVAudioConverter from \(inFmt) to \(outFmt)")
        }
        self.converter = conv
    }

    /// Decode a single compressed audio packet to PCM.
    func decode(payload: Data) throws -> AVAudioPCMBuffer {
        guard !payload.isEmpty, payload.count <= Int(Int32.max) else {
            throw SessionError.audioDecoderFailed("Invalid compressed audio packet")
        }
        let packetFrames: AVAudioFrameCount
        if framesPerPacket == 0 {
            guard let frames = Self.opusPacketFrames(payload, sampleRate: outputFormat.sampleRate) else {
                throw SessionError.audioDecoderFailed("Invalid Opus packet duration")
            }
            packetFrames = frames
        } else {
            packetFrames = framesPerPacket
        }

        guard
            let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: packetFrames
            )
        else {
            throw SessionError.audioDecoderFailed("Failed to allocate output PCM buffer")
        }

        // Wrap payload in a compressed buffer
        let compressedBuffer = AVAudioCompressedBuffer(
            format: inputFormat,
            packetCapacity: 1,
            maximumPacketSize: payload.count
        )
        guard let packetDescription = compressedBuffer.packetDescriptions else {
            throw SessionError.audioDecoderFailed("Missing compressed audio packet description")
        }
        payload.withUnsafeBytes { rawBuf in
            let src = rawBuf.bindMemory(to: UInt8.self)
            compressedBuffer.data.copyMemory(from: src.baseAddress!, byteCount: src.count)
            compressedBuffer.byteLength = UInt32(src.count)
            compressedBuffer.packetCount = 1
            packetDescription.pointee = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: framesPerPacket == 0 ? packetFrames : 0,
                mDataByteSize: UInt32(src.count)
            )
        }

        var conversionError: NSError?
        var inputConsumed = false
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if inputConsumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            outStatus.pointee = .haveData
            return compressedBuffer
        }

        if status == .error {
            let msg = conversionError?.localizedDescription ?? "unknown"
            throw SessionError.audioDecoderFailed("AVAudioConverter failed: \(msg)")
        }

        if isFirstPacket, framesPerPacket == 0, inputConsumed, status == .inputRanDry {
            Self.restoreOpusLeadIn(outputBuffer)
        }
        isFirstPacket = false
        return outputBuffer
    }

    /// Some native Opus decoders withhold 2.5 ms on the first packet, even
    /// with priming disabled. Put that silence before the first decoded sample
    /// so the next timestamp doesn't insert a gap between contiguous samples.
    static func restoreOpusLeadIn(_ pcm: AVAudioPCMBuffer) {
        let missing = Int(pcm.frameCapacity - pcm.frameLength)
        guard missing > 0, Double(missing) == pcm.format.sampleRate / 400,
              let channels = pcm.floatChannelData else { return }
        let bytes = Int(pcm.frameLength) * MemoryLayout<Float>.stride
        for channel in 0..<Int(pcm.format.channelCount) {
            let samples = channels[channel]
            memmove(samples.advanced(by: missing), samples, bytes)
            samples.initialize(repeating: 0, count: missing)
        }
        pcm.frameLength = pcm.frameCapacity
    }

    /// The Opus TOC encodes the frame duration and the packet's frame count.
    static func opusPacketFrames(_ payload: Data, sampleRate: Double) -> AVAudioFrameCount? {
        guard let toc = payload.first else { return nil }
        let config = Int(toc >> 3)
        // Units of 2.5 ms, covering SILK, hybrid and CELT configurations.
        let durationUnits: Int
        switch config {
        case 0..<12:
            durationUnits = config % 4 == 3 ? 24 : 4 << (config % 4)
        case 12..<16:
            durationUnits = 4 << (config % 2)
        default:
            durationUnits = 1 << (config % 4)
        }

        let frameCount: Int
        switch toc & 3 {
        case 0:
            frameCount = 1
        case 1, 2:
            frameCount = 2
        default:
            guard payload.count >= 2 else { return nil }
            frameCount = Int(payload[payload.startIndex + 1] & 0x3f)
        }

        let packetUnits = durationUnits * frameCount
        guard (1...48).contains(packetUnits) else { return nil }
        let frames = sampleRate * Double(packetUnits) / 400
        guard frames >= 1, frames <= Double(AVAudioFrameCount.max) else { return nil }
        return AVAudioFrameCount(frames)
    }
}
