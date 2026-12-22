import CoreMedia
import ReplayKit
import XCTest
@testable import MoQKit

final class ScreenCaptureTests: XCTestCase {
    @MainActor
    func testTerminalErrorAllowsRestartAndLateErrorLeavesNewCaptureActive() async throws {
        let recorder = TestScreenRecorder()
        let capture = ScreenCapture(recorder: recorder)
        let sample = try makeSample()
        let frameReceived = expectation(description: "Frame from restarted capture")
        frameReceived.assertForOverFulfill = true
        capture.videoSource.onFrame = { _ in
            frameReceived.fulfill()
            return true
        }

        try await capture.start()
        recorder.handlers[0](sample, .video, TestError.captureEnded)
        recorder.handlers[0](sample, .video, nil)
        try await capture.start()
        XCTAssertEqual(recorder.handlers.count, 2)

        recorder.handlers[0](sample, .video, TestError.captureEnded)
        try await capture.start()
        XCTAssertEqual(recorder.handlers.count, 2)
        recorder.handlers[1](sample, .video, nil)
        await fulfillment(of: [frameReceived], timeout: 1)

        await capture.stop()
        XCTAssertEqual(recorder.stopCount, 1)
    }

    @MainActor
    func testRestartWaitsForStartupOfFailedCapture() async throws {
        let recorder = TestScreenRecorder()
        let startupSuspended = expectation(description: "Recorder startup suspended")
        recorder.suspendFirstStart = { startupSuspended.fulfill() }
        let capture = ScreenCapture(recorder: recorder)
        let sample = try makeSample()

        let first = Task { try await capture.start() }
        await fulfillment(of: [startupSuspended], timeout: 1)
        recorder.handlers[0](sample, .video, TestError.captureEnded)
        let restartRequested = expectation(description: "Restart requested")
        let restart = Task {
            restartRequested.fulfill()
            try await capture.start()
        }
        await fulfillment(of: [restartRequested], timeout: 1)
        XCTAssertEqual(recorder.handlers.count, 1)
        recorder.finishFirstStart()

        do {
            try await first.value
            XCTFail("The failed capture reported a successful start")
        } catch is CancellationError {}
        try await restart.value
        XCTAssertEqual(recorder.handlers.count, 2)
        await capture.stop()
    }

    private enum TestError: Error { case captureEnded }

    private func makeSample() throws -> CMSampleBuffer {
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            formatDescription: nil,
            sampleCount: 0,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sample
        ), noErr)
        return try XCTUnwrap(sample)
    }
}

@MainActor
private final class TestScreenRecorder: ScreenCaptureRecorder {
    var isAvailable = true
    var suspendFirstStart: (() -> Void)?
    private(set) var handlers: [ScreenCaptureHandler] = []
    private(set) var stopCount = 0
    private var firstStartup: CheckedContinuation<Void, Never>?

    func startCapture(_ handler: @escaping ScreenCaptureHandler) async throws {
        handlers.append(handler)
        if handlers.count == 1, let suspendFirstStart {
            await withCheckedContinuation { continuation in
                firstStartup = continuation
                suspendFirstStart()
            }
        }
    }

    func finishFirstStart() {
        firstStartup?.resume()
        firstStartup = nil
    }

    func stopCapture() async {
        stopCount += 1
    }
}
