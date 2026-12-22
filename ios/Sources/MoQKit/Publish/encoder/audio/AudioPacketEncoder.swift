import AVFoundation
import CoreMedia
import Foundation

/// Packetizes PCM into AAC or Opus using a fixed encoder input format.
final class AudioPacketEncoder {
    private var converter: AVAudioConverter?
    private var resamplingConverter: AVAudioConverter?

    private var cursor = AudioPacketCursor()

    let config: AudioEncoderConfig

    init(config: AudioEncoderConfig) {
        self.config = config
    }

    func encode(_ sampleBuffer: CMSampleBuffer) throws -> [EncodedAudioFrame] {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
            asbd.pointee.mFormatID == kAudioFormatLinearPCM
        else { return [] }

        let sourceFormat = AVAudioFormat(cmAudioFormatDescription: description)
        guard sourceFormat.sampleRate.isFinite, sourceFormat.sampleRate >= 1 else { return [] }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard pts.isNumeric, frameCount > 0, frameCount <= Int32.max else { return [] }
        let duration = Double(frameCount) / sourceFormat.sampleRate
        if let converter, cursor.isDiscontinuous(
            at: pts,
            packetDuration: Double(converter.outputFormat.streamDescription.pointee.mFramesPerPacket)
                / converter.outputFormat.sampleRate
        ) {
            stop()
        }

        if converter == nil {
            try createConverter()
        }

        guard let converter, let pcmBuffer = asPCMBuffer(
            sampleBuffer, sourceFormat: sourceFormat, targetFormat: converter.inputFormat
        ) else {
            throw SessionError.invalidConfiguration("Could not convert microphone PCM to encoder format")
        }

        cursor.acceptInput(at: pts, duration: duration)
        guard pcmBuffer.frameLength > 0 else { return [] }

        var frames: [EncodedAudioFrame] = []
        var fed = false
        let outputSamplesPerPacket = Int64(
            converter.outputFormat.streamDescription.pointee.mFramesPerPacket
        )
        let maximumPacketSize = max(converter.maximumOutputPacketSize, 4096)

        while true {
            let outputBuffer = AVAudioCompressedBuffer(
                format: converter.outputFormat,
                packetCapacity: 1,
                maximumPacketSize: maximumPacketSize
            )

            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                if fed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                outStatus.pointee = .haveData
                return pcmBuffer
            }

            if status == .error {
                let message = error?.localizedDescription ?? "unknown"
                throw SessionError.invalidConfiguration("Audio conversion failed: \(message)")
            }

            guard outputBuffer.byteLength > 0, outputBuffer.packetCount > 0 else { break }

            let currentPTS = cursor.nextPacket(
                samples: outputSamplesPerPacket,
                sampleRate: CMTimeScale(converter.outputFormat.sampleRate)
            )

            frames.append(
                EncodedAudioFrame(
                    data: Data(bytes: outputBuffer.data, count: Int(outputBuffer.byteLength)),
                    presentationTime: currentPTS
                )
            )
        }

        return frames
    }

    func buildInitData() -> Data {
        switch config.codec {
        case .aac: buildAudioSpecificConfig()
        case .opus: buildOpusHead()
        }
    }

    func stop() {
        converter = nil
        resamplingConverter = nil
        cursor = AudioPacketCursor()
    }

    // MARK: - Private

    private func createConverter() throws {
        guard
            let inputAVFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: config.sampleRate,
                channels: AVAudioChannelCount(config.channels),
                interleaved: false
            )
        else {
            throw SessionError.invalidConfiguration("Failed to create input AVAudioFormat")
        }

        var outputASBD = AudioStreamBasicDescription(
            mSampleRate: config.sampleRate,
            mFormatID: config.codec == .aac ? kAudioFormatMPEG4AAC : kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: config.codec == .aac ? 1024 : UInt32(config.sampleRate * 0.020),
            mBytesPerFrame: 0,
            mChannelsPerFrame: config.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        guard let outputAVFormat = AVAudioFormat(streamDescription: &outputASBD) else {
            throw SessionError.invalidConfiguration("Failed to create compressed output AVAudioFormat")
        }

        guard let converter = AVAudioConverter(from: inputAVFormat, to: outputAVFormat) else {
            throw SessionError.invalidConfiguration("Failed to create AVAudioConverter for \(config.codec.rawValue)")
        }

        converter.bitRate = Int(config.bitrate)
        self.converter = converter
    }

    /// Build a 2-byte AudioSpecificConfig for AAC-LC.
    private func buildAudioSpecificConfig() -> Data {
        let objectType: UInt8 = 2  // AAC-LC
        let freqIndex = aacFrequencyIndex(for: config.sampleRate)
        let channelConfig = UInt8(config.channels)

        let byte0 = (objectType << 3) | (freqIndex >> 1)
        let byte1 = ((freqIndex & 0x01) << 7) | (channelConfig << 3)
        return Data([byte0, byte1])
    }

    private func aacFrequencyIndex(for sampleRate: Double) -> UInt8 {
        let table: [(Double, UInt8)] = [
            (96000, 0), (88200, 1), (64000, 2), (48000, 3),
            (44100, 4), (32000, 5), (24000, 6), (22050, 7),
            (16000, 8), (12000, 9), (11025, 10), (8000, 11),
            (7350, 12),
        ]
        let roundedRate = round(sampleRate)
        for (freq, index) in table {
            if abs(roundedRate - freq) < 1.0 { return index }
        }
        return 15
    }

    /// Build an OpusHead identification header (RFC 7845 §5.1).
    private func buildOpusHead() -> Data {
        var head = Data()
        head.append(contentsOf: [0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64])  // "OpusHead"
        head.append(1)  // version
        head.append(UInt8(config.channels))

        var preSkip: UInt16 = 3840  // standard encoder delay at 48kHz
        withUnsafeBytes(of: &preSkip) { head.append(contentsOf: $0) }

        var sampleRate = UInt32(config.sampleRate)
        withUnsafeBytes(of: &sampleRate) { head.append(contentsOf: $0) }

        var outputGain: Int16 = 0
        withUnsafeBytes(of: &outputGain) { head.append(contentsOf: $0) }

        head.append(0)  // channel mapping family 0
        return head
    }

    private func asPCMBuffer(
        _ sampleBuffer: CMSampleBuffer, sourceFormat: AVAudioFormat, targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard
            let sourceBuffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
            )
        else { return nil }

        sourceBuffer.frameLength = AVAudioFrameCount(frameCount)

        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: sourceBuffer.mutableAudioBufferList
        )
        guard status == noErr else { return nil }

        if sourceFormat == targetFormat {
            resamplingConverter = nil
            return sourceBuffer
        }

        if resamplingConverter?.inputFormat != sourceFormat {
            resamplingConverter = AVAudioConverter(from: sourceFormat, to: targetFormat)
        }
        guard let formatConverter = resamplingConverter else { return nil }

        let targetCapacity = ceil(Double(frameCount) * targetFormat.sampleRate / sourceFormat.sampleRate) * 2
        guard targetCapacity <= Double(UInt32.max) else { return nil }
        guard
            let targetBuffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: AVAudioFrameCount(targetCapacity)
            )
        else { return nil }

        var error: NSError?
        var consumed = false
        let result = formatConverter.convert(to: targetBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        return result != .error && error == nil ? targetBuffer : nil
    }
}
