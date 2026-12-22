@testable import MoQKit
import AVFoundation
import Moq
import XCTest

final class AudioDecoderTests: XCTestCase {
    func testOpusDecoderHandlesPacketDurationChanges() throws {
        let decoder = try AudioDecoder(config: Moq.Media.Audio(
            codec: "opus", description: nil, sampleRate: 48_000,
            channelCount: 1, bitrate: nil, container: .legacy
        ))
        // CELT silence, followed by two frames in one constant-size packet.
        for (toc, count) in [(0xf0, 480), (0xf8, 960), (0xf9, 1_920)] {
            var packet = Data([UInt8(toc), 0xff, 0xfe])
            if toc == 0xf9 { packet.append(contentsOf: [0xff, 0xfe]) }
            XCTAssertEqual(try decoder.decode(payload: packet).frameLength, UInt32(count))
        }
    }

    func testOpusVariableFrameDurations() {
        // SILK 60 ms, hybrid 20 ms, CELT 2.5 ms, and two CELT 20 ms frames.
        XCTAssertEqual(AudioDecoder.opusPacketFrames(Data([0x18]), sampleRate: 48_000), 2_880)
        XCTAssertEqual(AudioDecoder.opusPacketFrames(Data([0x68]), sampleRate: 48_000), 960)
        XCTAssertEqual(AudioDecoder.opusPacketFrames(Data([0x80]), sampleRate: 48_000), 120)
        XCTAssertEqual(AudioDecoder.opusPacketFrames(Data([0x99]), sampleRate: 48_000), 1_920)
        XCTAssertEqual(AudioDecoder.opusPacketFrames(Data([0x9b, 6]), sampleRate: 48_000), 5_760)
        XCTAssertEqual(AudioDecoder.opusPacketFrames(Data([0x9b, 6]), sampleRate: 16_000), 1_920)
    }

    func testFreshOpusDecoderKeepsTheWholeFirstPacket() throws {
        for (toc, count) in [(0xe0, 120), (0xe8, 240), (0xf0, 480), (0xf8, 960)] {
            let decoder = try AudioDecoder(config: Moq.Media.Audio(
                codec: "opus", description: nil, sampleRate: 48_000,
                channelCount: 1, bitrate: nil, container: .legacy
            ))
            let packet = Data([UInt8(toc), 0xff, 0xfe])
            XCTAssertEqual(try decoder.decode(payload: packet).frameLength, UInt32(count))
        }
    }

    func testOpusStartupSilencePrecedesDecodedAudioOnBothChannels() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        pcm.frameLength = 360
        let samples = try XCTUnwrap(pcm.floatChannelData)
        for channel in 0..<2 {
            for frame in 0..<360 { samples[channel][frame] = Float(1 + frame + channel * 360) }
        }
        AudioDecoder.restoreOpusLeadIn(pcm)
        XCTAssertEqual(pcm.frameLength, 480)
        for channel in 0..<2 {
            for frame in 0..<120 { XCTAssertEqual(samples[channel][frame], 0) }
            for frame in 0..<360 {
                XCTAssertEqual(samples[channel][frame + 120], Float(1 + frame + channel * 360))
            }
        }
    }

    func testOpusStartupLeavesOtherShortReadsAlone() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        pcm.frameLength = 300
        AudioDecoder.restoreOpusLeadIn(pcm)
        XCTAssertEqual(pcm.frameLength, 300)
    }

    func testOpusRejectsMalformedDurationFields() {
        XCTAssertNil(AudioDecoder.opusPacketFrames(Data(), sampleRate: 48_000))
        XCTAssertNil(AudioDecoder.opusPacketFrames(Data([0x9b]), sampleRate: 48_000))
        XCTAssertNil(AudioDecoder.opusPacketFrames(Data([0x9b, 0]), sampleRate: 48_000))
        XCTAssertNil(AudioDecoder.opusPacketFrames(Data([0x9b, 7]), sampleRate: 48_000))
    }
}
