import AVFoundation
import Moq
import XCTest

@testable import MoQKit

final class PlayerLifecycleTests: XCTestCase {
    func testCompletionUsesOnlyTerminalTrackOutcomes() {
        for switching in [true, false] {
            XCTAssertEqual(PlaybackCore.completion(
                audioEnded: true, videoEnded: false, switchingVideo: switching
            ), .takeOverForVideo)
            XCTAssertEqual(PlaybackCore.completion(
                audioEnded: false, videoEnded: true, switchingVideo: switching
            ), .continuePlayback)
            XCTAssertEqual(PlaybackCore.completion(
                audioEnded: nil, videoEnded: true, switchingVideo: switching
            ), switching ? .continuePlayback : .end)
        }
        XCTAssertEqual(PlaybackCore.completion(
            audioEnded: true, videoEnded: nil, switchingVideo: false
        ), .end)
        XCTAssertEqual(PlaybackCore.completion(
            audioEnded: true, videoEnded: true, switchingVideo: false
        ), .end)
    }

    func testTargetAndPCMFormatBounds() {
        XCTAssertEqual(PlaybackCore.target(.seconds(-1)), .milliseconds(1))
        XCTAssertEqual(PlaybackCore.target(.zero), .milliseconds(1))
        XCTAssertEqual(PlaybackCore.target(.milliseconds(10)), .milliseconds(10))
        XCTAssertEqual(PlaybackCore.target(.seconds(20)), .seconds(5))
        let stereo = AudioTrackConfig(Self.audio)
        var mono = Self.audio
        mono.channelCount = 1
        var halfRate = Self.audio
        halfRate.sampleRate = 24_000
        XCTAssertTrue(PlaybackCore.canReuseRing(stereo, stereo))
        XCTAssertFalse(PlaybackCore.canReuseRing(stereo, AudioTrackConfig(mono)))
        XCTAssertFalse(PlaybackCore.canReuseRing(stereo, AudioTrackConfig(halfRate)))
    }

    @MainActor
    func testNaturalEndCanReplayAndReportsOverflowOncePerRun() async throws {
        let player = try makePlayer(end: true)
        for _ in 0..<2 {
            let ended = expectation(description: "playback ended")
            var trace: [PlayerEventName] = []
            let listener = player.subscribeEvents { event in
                trace.append(event.name)
                if event.name == .playbackEnd { ended.fulfill() }
            }
            try await player.play()
            await fulfillment(of: [ended], timeout: 2)
            listener.cancel()
            XCTAssertEqual(trace, [
                .playbackRequest, .trackSubscribeStart, .trackSubscribeEnd, .playbackEnd,
            ])
            // Two evictions upstream and one malformed packet at the video adapter.
            XCTAssertEqual(player.stats.videoFramesDropped, 3)
        }
        await player.close()
    }

    @MainActor
    func testStopIsReusableAndCloseIsFinal() async throws {
        let player = try makePlayer(end: false)
        let closed = expectation(description: "destroy")
        var trace: [PlayerEventName] = []
        let token = player.subscribeEvents { event in
            trace.append(event.name)
            if event.name == .playerDestroy { closed.fulfill() }
        }
        try await player.play()
        try await player.play()
        await player.pause()
        try await player.play()
        await player.stopAll()
        await player.stopAll()
        try await player.play()
        await player.close()
        await player.close()
        await fulfillment(of: [closed], timeout: 2)
        token.cancel()
        XCTAssertEqual(trace.filter { $0 == .playbackRequest }.count, 3)
        XCTAssertEqual(trace.filter { $0 == .playbackResume }.count, 1)
        XCTAssertEqual(trace.filter { $0 == .playbackEnd }.count, 2)
        XCTAssertEqual(trace.last, .playerDestroy)
        var diagnostics = player.diagnostics().makeAsyncIterator()
        let event = await diagnostics.next()
        XCTAssertNil(event)
        do {
            try await player.play()
            XCTFail("Closed player restarted")
        } catch {
            XCTAssertEqual(error as? SessionError, .alreadyClosed)
        }
    }

    @MainActor
    func testFailedAudioSubscriptionLeavesVideoRunning() async throws {
        let catalog = try makeCatalog()
        let events = PlayerEventHub()
        let bus = PipelineBus()
        let tracker = PlaybackStatsTracker(events: events, pipelineBus: bus)
        tracker.beginSession(rebufferKind: .audio)
        let lost = expectation(description: "audio deselected")
        var trace: [PlayerEventName] = []
        let listener = events.subscribe { trace.append($0.name) }
        let controller = try PlaybackController(
            mediaSource: Source(end: false), videoTrack: catalog.videoTracks.first,
            audioTrack: catalog.audioTracks.first, targetBuffering: .milliseconds(100), volume: 1,
            videoLayer: AVSampleBufferDisplayLayer(), tracker: tracker, pipelineBus: bus,
            onEnd: { _ in XCTFail("Healthy video stopped") },
            onAudioLoss: { _ in lost.fulfill() }
        )
        await fulfillment(of: [lost], timeout: 2)
        listener.cancel()
        XCTAssertEqual(trace.filter { $0 == .trackSubscribeError }.count, 1)
        XCTAssertNil(controller.getStats().audioRingBuffer)
        XCTAssertNotNil(controller.getStats().videoJitterBuffer)
        controller.stop(reason: "test")
    }

    @MainActor
    func testCompatibleAudioSwitchKeepsPCMUntilReplacementArrives() async throws {
        var mono = Self.audio
        mono.channelCount = 1
        _ = try AudioDecoder(config: mono)
        let initialTrack = AudioTrackInfo(name: "audio", config: mono)
        let replacementTrack = AudioTrackInfo(name: "replacement", config: mono)
        let source = AudioSwitchSource()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1_920)

        let previousFilled = expectation(description: "Initial PCM filled the ring")
        let replacementArrived = expectation(description: "Replacement PCM arrived")
        let bus = PipelineBus()
        let observer = bus.observe { event in
            guard case .frameAdmitted(let context, _, let depth) = event else { return }
            if context.trackId == "audio", depth.durationUs == 40_000 { previousFilled.fulfill() }
            if context.trackId == "replacement" { replacementArrived.fulfill() }
        }
        defer { observer.cancel() }
        let tracker = PlaybackStatsTracker(events: PlayerEventHub(), pipelineBus: bus)
        tracker.beginSession(rebufferKind: .audio)
        let controller = try PlaybackController(
            mediaSource: source, videoTrack: nil, audioTrack: initialTrack,
            targetBuffering: .milliseconds(40), volume: 1, videoLayer: AVSampleBufferDisplayLayer(),
            tracker: tracker, pipelineBus: bus, audioEngine: engine,
            onEnd: { _ in XCTFail("Playback ended while both sources were open") },
            onAudioLoss: { _ in XCTFail("Audio was lost during a compatible switch") }
        )
        defer { controller.stop(reason: "test") }

        source.initial.enqueue(Self.silencePacket(toc: 0xf8, at: 1_000_000))
        source.initial.enqueue(Self.silencePacket(toc: 0xf8, at: 1_020_000))
        await fulfillment(of: [previousFilled], timeout: 2)

        guard case .handled = try controller.switchAudio(to: replacementTrack) else {
            return XCTFail("The compatible switch restarted playback")
        }
        XCTAssertEqual(controller.getStats().audioRingBuffer, .milliseconds(40))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        XCTAssertEqual(try engine.renderOffline(480, to: buffer), .success)
        XCTAssertEqual(controller.getStats().audioRingBuffer, .milliseconds(30))

        source.replacement.enqueue(Self.silencePacket(toc: 0xf0, at: 2_000_000))
        await fulfillment(of: [replacementArrived], timeout: 2)
        XCTAssertEqual(controller.getStats().audioRingBuffer, .milliseconds(10))
    }

    private static func silencePacket(toc: UInt8, at timestampUs: UInt64) -> PlaybackPacket {
        PlaybackPacket(
            frame: MediaFrame(payload: Data([toc, 0xff, 0xfe]), timestampUs: timestampUs, keyframe: false),
            arrivalNanos: DispatchTime.now().uptimeNanoseconds
        )
    }

    private struct AudioSwitchSource: PlaybackSource {
        let initial = PlaybackPacketBuffer()
        let replacement = PlaybackPacketBuffer()

        func subscribePlayback(_ request: MediaTrackRequest) throws -> PlaybackStream {
            let buffer = request.name == "audio" ? initial : replacement
            return PlaybackStream(frames: buffer.frames, close: { buffer.finish(nil) })
        }
    }

    private static let audio = Moq.Media.Audio(
        codec: "opus", description: nil, sampleRate: 48_000, channelCount: 2,
        bitrate: nil, container: .legacy
    )

    @MainActor
    private func makePlayer(end: Bool) throws -> Player {
        try Player(catalog: makeCatalog(), videoTrackName: "video", mediaSource: Source(end: end))
    }

    private func makeCatalog() throws -> MoQKit.Catalog {
        let producer = try Moq.BroadcastProducer()
        return Catalog(
            path: "live/test",
            catalog: Moq.Media.Catalog(
                video: ["video": Moq.Media.Video(
                    codec: "avc3.42E01E", description: nil, coded: nil,
                    displayAspect: nil, bitrate: nil, framerate: nil, container: .legacy
                )],
                audio: ["audio": Self.audio], display: nil, rotation: nil, flip: nil,
                sections: [:], timestamp: .unscaled(0)
            ),
            mediaSource: BroadcastMediaSource(consumer: try producer.consume())
        )
    }

    private struct Source: PlaybackSource {
        let end: Bool

        func subscribePlayback(_ request: MediaTrackRequest) throws -> PlaybackStream {
            if request.name == "audio" { throw SessionError.alreadyClosed }
            return PlaybackStream(frames: AsyncThrowingStream { continuation in
                guard end else { return }
                continuation.yield(PlaybackPacket(
                    frame: MediaFrame(payload: Data([1]), timestampUs: 100_000, keyframe: false),
                    arrivalNanos: DispatchTime.now().uptimeNanoseconds,
                    droppedCount: 2, droppedBytes: 4
                ))
                continuation.finish()
            })
        }
    }
}
