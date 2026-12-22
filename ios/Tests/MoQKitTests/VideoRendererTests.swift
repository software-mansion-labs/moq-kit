import AVFoundation
import CoreMedia
@testable import MoQKit
import Moq
import XCTest

final class VideoRendererTests: XCTestCase {
    func testAudioLedTimelineResetSchedulesInTheRewoundClockDomain() throws {
        let playback = try Fixture()
        playback.clock.setRate(0, timeUs: 600_000_000)
        playback.submit(600_000_000, keyframe: true)
        XCTAssertEqual(playback.samples.map(\.presentationUs), [600_000_000])

        playback.queue.sync {
            playback.track.flush()
            playback.renderer.resetTimeline(for: playback.track)
            playback.clock.anchorAudio(
                timestampUs: 1_000_000,
                at: CMClockGetTime(CMClockGetHostTimeClock())
            )
            playback.clock.setRate(0)
        }
        playback.submit(1_100_000, keyframe: true)

        XCTAssertEqual(playback.samples, [
            .init(presentationUs: 1_100_000, immediate: false, hidden: false),
        ])
    }

    func testFutureReorderedPicturesStayScheduledAfterTheirReferencePicture() throws {
        let playback = try Fixture()
        playback.submit(0, keyframe: true)
        playback.submit(100_000)
        playback.submit(33_333)
        playback.submit(66_666)
        playback.clock.setTimeUs(80_000)
        playback.submit(50_000)

        XCTAssertEqual(playback.samples, [
            .init(presentationUs: 0, immediate: false, hidden: false),
            .init(presentationUs: 100_000, immediate: false, hidden: false),
            .init(presentationUs: 33_333, immediate: false, hidden: false),
            .init(presentationUs: 66_666, immediate: false, hidden: false),
            .init(presentationUs: 50_000, immediate: false, hidden: true),
        ])
    }

    func testImmediatePictureMakesEarlierPicturesObsoleteAcrossClockReanchor() throws {
        let playback = try Fixture()
        playback.clock.setTimeUs(1_000_000)
        playback.submit(100_000, keyframe: true)
        playback.clock.setTimeUs(0)
        playback.submit(33_333)

        XCTAssertEqual(playback.samples, [
            .init(presentationUs: 100_000, immediate: true, hidden: false),
            .init(presentationUs: 33_333, immediate: false, hidden: true),
        ])
    }

    func testVideoTakesOverFromUnstartedAudioWhileRenderTargetIsFull() throws {
        let playback = try Fixture(capacity: 2)
        playback.submit(600_000_000, keyframe: true)
        playback.submit(600_033_333)
        XCTAssertEqual(playback.samples.count, 2)
        XCTAssertEqual(playback.clock.currentTimeUs, 0)

        playback.renderer.takeOverForVideo()

        XCTAssertTrue(playback.clock.isVideoDriven)
        XCTAssertGreaterThanOrEqual(playback.clock.currentTimeUs, 600_033_333)
        XCTAssertEqual(playback.samples.count, 2)
    }
}

private final class Fixture {
    let queue = DispatchQueue(label: "VideoRendererTests.playback")
    let clock: AudioDrivenClock
    let track: VideoRendererTrack
    let renderer: VideoRenderer
    private let target: RecordingRenderTarget
    private let delegate = RendererDelegate()

    init(capacity: Int = .max) throws {
        clock = try AudioDrivenClock()
        track = try VideoRendererTrack(
            trackName: "video",
            epoch: 1,
            config: Moq.Media.Video(
                codec: "avc3.64000A", description: nil, coded: nil,
                displayAspect: nil, bitrate: nil, framerate: nil, container: .legacy
            ),
            targetBuffering: .zero
        )
        target = RecordingRenderTarget(capacity: capacity)
        let bus = PipelineBus()
        renderer = VideoRenderer(
            timing: clock, track: track, layer: AVSampleBufferDisplayLayer(),
            delegate: delegate, pipelineBus: bus, stallAttributor: PipelineStallAttributor(bus: bus),
            enqueueQueue: queue, renderTarget: target
        )
        renderer.start()
    }

    deinit { renderer.stop() }

    var samples: [RecordingRenderTarget.Sample] { queue.sync { target.samples } }

    func submit(_ timestampUs: UInt64, keyframe: Bool = false) {
        // A 64×64 H.264 format description and synthetic slices suffice to
        // inspect the CMSampleBuffers submitted to the recording target.
        let keyframePayload = Data(base64Encoded: "AAAAAWdkAAqs2UQmwEQAAAMABAAAAwDwPEiWWAAAAAFo6+PLIsAAAAABZYg=")!
        let payload = keyframe ? keyframePayload : Data([0, 0, 0, 1, 0x41, 0x9a])
        queue.sync {
            XCTAssertTrue(track.insert(
                payload: payload, timestampUs: timestampUs, keyframe: keyframe
            ).accepted)
        }
        queue.sync {}
    }
}

private final class RendererDelegate: VideoRendererDelegate {
    func videoRenderer(
        _ renderer: VideoRenderer, didStartPlayback context: PlaybackStartContext,
        presentationTimeUs: UInt64, clockTimeUs: UInt64, buffer: Duration
    ) {}
}

/// Accessed on the serial playback queue.
private final class RecordingRenderTarget: VideoSampleRendering, @unchecked Sendable {
    struct Sample: Equatable {
        let presentationUs: UInt64
        let immediate: Bool
        let hidden: Bool
    }

    let capacity: Int
    private(set) var samples: [Sample] = []
    let status: AVQueuedSampleBufferRenderingStatus = .rendering
    let error: Error? = nil
    let requiresFlushToResumeDecoding = false

    init(capacity: Int) { self.capacity = capacity }

    var isReadyForMoreMediaData: Bool { samples.count < capacity }

    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void) {
        if isReadyForMoreMediaData { block() }
    }

    func stopRequestingMediaData() {}

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        samples.append(.init(
            presentationUs: MediaClockTime.timestampUs(from: CMSampleBufferGetPresentationTimeStamp(sampleBuffer)),
            immediate: hasAttachment(kCMSampleAttachmentKey_DisplayImmediately, in: sampleBuffer),
            hidden: hasAttachment(kCMSampleAttachmentKey_DoNotDisplay, in: sampleBuffer)
        ))
    }

    func flush(removeDisplayedImage: Bool) { samples.removeAll() }

    private func hasAttachment(_ key: CFString, in sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false
        ), let pointer = CFArrayGetValueAtIndex(attachments, 0) else { return false }
        let dictionary = unsafeBitCast(pointer, to: CFDictionary.self)
        return CFDictionaryContainsKey(dictionary, Unmanaged.passUnretained(key).toOpaque())
    }
}
