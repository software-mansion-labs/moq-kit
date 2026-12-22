import AVFoundation
import CoreMedia
import Moq

// MARK: - CompressedVideoFrame

/// A compressed video frame ready for enqueuing to AVSampleBufferDisplayLayer.
struct VideoRendererSample {
    let sampleBuffer: CMSampleBuffer
    let isKeyframe: Bool
}

enum VideoFrameInsertOutcome {
    case admitted(depth: BufferDepth, evictions: [AdmissionEffect])
    case rejected(reason: AdmissionRejectReason, depth: BufferDepth)
    case invalidPayload

    var accepted: Bool {
        if case .admitted = self { return true }
        return false
    }
}

// MARK: - VideoRendererTrack

/// Owns the bounded `FrameBuffer`, `TrackTimeline`, and `VideoFrameProcessor` for one rendition.
///
/// Thread-safe: all mutable state (buffer + callback) is guarded by `lock`.
/// The playback queue owns admission and drain. Snapshot readers can run concurrently.
///
/// `onDataAvailable` is fired **outside** the lock to avoid potential deadlocks
/// with callers that re-enter under the same lock.
final class VideoRendererTrack: @unchecked Sendable {
    enum State {
        case buffering
        case pending
        case playing
    }

    struct Entry {
        let timestampUs: UInt64
        let item: VideoRendererSample
    }

    struct DequeueResult {
        let entry: Entry
        let depthBefore: BufferDepth
        let depthAfter: BufferDepth
    }

    let trackName: String
    let trackEpoch: TrackEpoch
    let processor: VideoFrameProcessor
    let timeline: TrackTimeline
    let bufferLimits: BufferLimits

    private var buffer: FrameBuffer<VideoRendererSample>
    private var mode: State = .buffering
    private var targetBufferingUs: UInt64
    private var bufferingStartedUs: UInt64?
    private var latestSubmittedSourceUs: UInt64?
    private var latestImmediateSourceUs: UInt64?
    private let lock = UnfairLock()
    private var onDataAvailable: (() -> Void)?

    init(
        trackName: String,
        epoch: TrackEpoch,
        config: Moq.Media.Video,
        targetBuffering: Duration
    ) throws {
        self.trackName = trackName
        self.trackEpoch = epoch
        self.processor = try VideoFrameProcessor(config: config)
        self.timeline = TrackTimeline(
            policy: TimelinePolicy(
                targetLatencyUs: Int64(clamping: targetBuffering.microsecondsUInt64Clamped)
            ),
            preserveDecodeDependencies: true,
            allowsForwardGaps: true,
            liveEdgeWindowUs: 1_000_000
        )
        let admissionPolicy = PipelinePolicies.admission
        self.buffer = FrameBuffer<VideoRendererSample>(
            policy: admissionPolicy, preserveInputOrder: true
        )
        self.bufferLimits = BufferLimits(
            maxFrames: admissionPolicy.maxFrames,
            maxBytes: admissionPolicy.maxBytes,
            maxDurationUs: UInt64(admissionPolicy.maxDurationUs)
        )
        self.targetBufferingUs = targetBuffering.microsecondsUInt64Clamped
    }

    // MARK: - Insertion (called on the playback queue)

    /// Process a raw frame payload through the `VideoFrameProcessor` and insert the result
    /// into the frame buffer.
    func insert(
        payload: Data,
        timestampUs: UInt64,
        keyframe: Bool
    ) -> VideoFrameInsertOutcome {
        var notify: (() -> Void)? = nil
        var outcome: VideoFrameInsertOutcome = .invalidPayload

        lock.withLock {
            do {
                let depthBefore = buffer.depth()
                guard
                    let sb = try processor.process(
                        payload: payload, timestampUs: timestampUs, keyframe: keyframe)
                else { return }

                let sample = VideoRendererSample(sampleBuffer: sb, isKeyframe: keyframe)
                guard timestampUs <= UInt64(Int64.max) else { return }
                let effects = buffer.offer(
                    PipelineFrame(
                        payload: sample,
                        timestampUs: Int64(timestampUs),
                        keyframe: keyframe,
                        sizeBytes: payload.count,
                        epoch: trackEpoch
                    )
                )
                if case .rejected(let reason) = effects.first {
                    outcome = .rejected(reason: reason, depth: depthBefore)
                    return
                }
                let accepted = buffer.contains {
                    $0.timestampUs == Int64(timestampUs) && $0.keyframe == keyframe
                }
                guard accepted else {
                    outcome = .rejected(reason: .frameTooLarge, depth: depthBefore)
                    return
                }
                outcome = .admitted(
                    depth: buffer.depth(),
                    evictions: effects.filter {
                        if case .evictedGop = $0 { return true }
                        return false
                    }
                )
                let wasEmpty = depthBefore.frames == 0
                if wasEmpty, mode == .buffering {
                    bufferingStartedUs = DispatchTime.now().uptimeNanoseconds / 1_000
                }
                let becamePlayable = updateBufferingStateIfReady()
                let pendingKeyframe = mode == .pending && keyframe

                notify = (becamePlayable || (wasEmpty && mode != .pending) || pendingKeyframe)
                    ? onDataAvailable
                    : nil
            } catch {
                KitLogger.player.error("Failed to insert video sample: \(error)")
            }
        }

        notify?()
        return outcome
    }

    // MARK: - Consumption (called from enqueueQueue)

    /// Peek at the front entry's metadata without removing it.
    func peekFront() -> (timestampUs: UInt64, isKeyframe: Bool)? {
        lock.withLock { () -> (timestampUs: UInt64, isKeyframe: Bool)? in
            guard let entry = buffer.peekFront() else { return nil }
            return (UInt64(entry.timestampUs), entry.keyframe)
        }
    }

    /// Snapshot the frame and its buffered cadence together.
    func frontForScheduling() -> (
        entry: Entry, intervalUs: UInt64?, sourceOrder: VideoDrainPolicy.SourceOrder
    )? {
        lock.withLock {
            guard mode == .playing, let frame = buffer.peekFront() else { return nil }
            let timestampUs = UInt64(frame.timestampUs)
            let sourceOrder: VideoDrainPolicy.SourceOrder
            if timestampUs == latestSubmittedSourceUs
                || latestImmediateSourceUs.map({ timestampUs <= $0 }) == true {
                sourceOrder = .obsolete
            } else if let latestSubmittedSourceUs, timestampUs < latestSubmittedSourceUs {
                sourceOrder = .reordered
            } else {
                sourceOrder = .advancing
            }
            return (
                Entry(timestampUs: timestampUs, item: frame.payload),
                buffer.frontFrameIntervalUs.map(UInt64.init),
                sourceOrder
            )
        }
    }

    func recordSubmittedSource(_ timestampUs: UInt64, immediate: Bool) {
        lock.withLock {
            latestSubmittedSourceUs = max(latestSubmittedSourceUs ?? 0, timestampUs)
            if immediate {
                latestImmediateSourceUs = max(latestImmediateSourceUs ?? 0, timestampUs)
            }
        }
    }

    /// Sparse tracks can begin on a single picture once the wall-clock buffer fills.
    func prepareForDrain(nowUs: UInt64) -> UInt64? {
        lock.withLock {
            guard mode == .buffering, buffer.peekFront() != nil else { return nil }
            let startedUs = bufferingStartedUs ?? nowUs
            let bufferedForUs = nowUs >= startedUs ? nowUs - startedUs : 0
            let delayUs = VideoDrainPolicy.startupDelayUs(
                targetUs: targetBufferingUs, bufferedForUs: bufferedForUs
            )
            guard delayUs == 0 else { return delayUs }
            mode = .playing
            return nil
        }
    }

    /// Revalidate the front before committing a decision based on its timing.
    func dequeue(expected: Entry) -> DequeueResult? {
        lock.withLock {
            guard mode == .playing, let front = buffer.peekFront(),
                front.payload.sampleBuffer === expected.item.sampleBuffer
            else { return nil }
            let depthBefore = buffer.depth()
            guard let frame = buffer.removeFront() else { return nil }
            return DequeueResult(
                entry: Entry(timestampUs: UInt64(frame.timestampUs), item: frame.payload),
                depthBefore: depthBefore,
                depthAfter: buffer.depth()
            )
        }
    }

    // MARK: - State control (called from enqueueQueue)

    func setBufferState(_ state: State) {
        lock.withLock { mode = state }
    }

    /// PTS of the first keyframe currently stored in the buffer, or `nil`.
    /// Scans from the front; safe to call from `enqueueQueue`.
    var firstKeyframePts: UInt64? {
        lock.withLock {
            buffer.first(where: \.keyframe).map { UInt64($0.timestampUs) }
        }
    }

    /// Drop non-keyframe frames whose PTS is strictly less than `pts`.
    /// Stops at the first keyframe or at the first frame with PTS ≥ `pts`.
    /// Used to align the pending buffer's front to the cut-in keyframe before swap.
    func discardNonKeyframesBeforePts(_ pts: UInt64) {
        lock.withLock {
            while let front = buffer.peekFront(),
                !front.keyframe,
                front.timestampUs < Int64(clamping: pts)
            {
                _ = buffer.removeFront()
            }
        }
    }

    /// Drop the front entry unconditionally (ignores playback state).
    /// Returns `true` if an entry was removed.
    @discardableResult
    func discardFront() -> Bool {
        lock.withLock { buffer.removeFront() != nil }
    }

    // MARK: - Configuration

    func setOnDataAvailable(_ callback: (() -> Void)?) {
        lock.withLock { onDataAvailable = callback }
    }

    @discardableResult
    func updateTargetBuffering(_ targetBuffering: Duration) -> Bool {
        timeline.setTargetLatencyUs(
            Int64(clamping: targetBuffering.microsecondsUInt64Clamped)
        )
        return lock.withLock {
            targetBufferingUs = targetBuffering.microsecondsUInt64Clamped
            return updateBufferingStateIfReady()
        }
    }

    func flush() {
        lock.withLock {
            _ = buffer.reset(epoch: trackEpoch)
            mode = .buffering
            bufferingStartedUs = nil
            latestSubmittedSourceUs = nil
            latestImmediateSourceUs = nil
        }
    }

    // MARK: - State

    var state: State {
        lock.withLock { mode }
    }

    var depthMs: Double {
        lock.withLock { Double(buffer.depth().durationUs) / 1_000 }
    }

    var depth: Duration {
        lock.withLock { .microsecondsClamped(buffer.depth().durationUs) }
    }

    var diagnosticDepth: BufferDepth {
        lock.withLock {
            buffer.depth()
        }
    }

    var targetBuffering: Duration {
        lock.withLock { .microsecondsClamped(targetBufferingUs) }
    }

    func bufferedTargetUs(starting: Bool) -> UInt64? {
        let projectedUs = timeline.targetPlaybackUs().map(UInt64.init)
        return lock.withLock {
            guard let front = buffer.peekFront(), let end = buffer.lastTimestampUs else {
                return nil
            }
            return VideoDrainPolicy.bufferedTarget(
                projectedUs: projectedUs,
                frontUs: UInt64(front.timestampUs),
                bufferedEndUs: UInt64(end),
                starting: starting
            )
        }
    }

    private func updateBufferingStateIfReady() -> Bool {
        guard mode == .buffering else { return false }
        let depth = buffer.depth()
        guard VideoDrainPolicy.canStart(
            frameCount: depth.frames,
            bufferedDurationUs: depth.durationUs,
            targetUs: targetBufferingUs,
            nextFrameIntervalUs: buffer.lastFrameIntervalUs.map(UInt64.init),
            durationLimitUs: bufferLimits.maxDurationUs
        ) else { return false }
        mode = .playing
        return true
    }
}
