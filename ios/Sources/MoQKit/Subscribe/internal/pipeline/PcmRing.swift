import Foundation

struct PcmRingPolicy: Sendable {
    var maxBytes: UInt64 = 64 * 1024 * 1024
    var maxFrames: Int = .max
    var maxDurationUs: UInt64

    init(
        maxBytes: UInt64 = 64 * 1024 * 1024,
        maxFrames: Int = .max,
        maxDurationUs: UInt64
    ) {
        precondition(maxBytes > 0)
        precondition(maxFrames > 0)
        self.maxBytes = maxBytes
        self.maxFrames = maxFrames
        self.maxDurationUs = max(1, maxDurationUs)
    }
}

struct PcmWriteResult: Equatable {
    let acceptedFrames: Int
    let rejectedOldFrames: Int
    let evictedFrames: Int
    let silenceFrames: Int
    let diagnostics: PcmWriteDiagnostics?

    init(
        acceptedFrames: Int,
        rejectedOldFrames: Int = 0,
        evictedFrames: Int = 0,
        silenceFrames: Int = 0,
        diagnostics: PcmWriteDiagnostics? = nil
    ) {
        self.acceptedFrames = acceptedFrames
        self.rejectedOldFrames = rejectedOldFrames
        self.evictedFrames = evictedFrames
        self.silenceFrames = silenceFrames
        self.diagnostics = diagnostics
    }
}

struct PcmWriteDiagnostics: Equatable {
    let depthBefore: BufferDepth
    let peakDepth: BufferDepth
    let depthAfter: BufferDepth
    let playheadUs: UInt64
    let timestampDeltaUs: Int64
    let bufferLimits: BufferLimits
}

/// Timestamp-positioned Float32 PCM ring (non-interleaved, per channel) with explicit
/// bounded-admission effects.
struct PcmRing {
    private var buffer: [[Float32]]
    private var writeIndex: Int = 0
    private var readIndex: Int = 0
    private var bufferLimits: BufferLimits

    let rate: Int
    let channels: Int
    private(set) var stalled: Bool = true

    init(rate: Int, channels: Int, policy: PcmRingPolicy) {
        precondition(channels > 0, "invalid channels")
        precondition(rate > 0, "invalid sample rate")
        self.rate = rate
        self.channels = channels
        self.buffer = Self.makeStorage(rate: rate, channels: channels, policy: policy)
        self.bufferLimits = BufferLimits(
            maxFrames: policy.maxFrames,
            maxBytes: policy.maxBytes,
            maxDurationUs: policy.maxDurationUs
        )
    }

    /// Timestamp of the current read position in microseconds.
    var timestampUs: UInt64 {
        UInt64(Double(readIndex) / Double(rate) * 1_000_000)
    }

    /// Number of samples available to read.
    var length: Int {
        writeIndex - readIndex
    }

    /// Total capacity in samples.
    var capacity: Int {
        buffer[0].count
    }

    /// Current fill level in milliseconds.
    var fillMs: Double {
        Double(length) / Double(rate) * 1000.0
    }

    // MARK: - Bulk copy helpers

    /// Copy `count` samples from `src` into ring buffer `channel` starting at logical `pos`.
    /// Splits at the wrap point — at most 2 memcpy operations.
    private mutating func ringCopy(channel: Int, pos: Int, src: UnsafePointer<Float32>, count: Int)
    {
        let cap = buffer[channel].count
        let start = pos % cap
        let firstChunk = min(count, cap - start)

        buffer[channel].withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.advanced(by: start)
                .update(from: src, count: firstChunk)
            if firstChunk < count {
                dst.baseAddress!
                    .update(from: src.advanced(by: firstChunk), count: count - firstChunk)
            }
        }
    }

    /// Copy `count` samples from ring buffer `channel` starting at logical `pos` into `dst`.
    private func ringRead(channel: Int, pos: Int, dst: UnsafeMutablePointer<Float32>, count: Int) {
        let cap = buffer[channel].count
        let start = pos % cap
        let firstChunk = min(count, cap - start)

        buffer[channel].withUnsafeBufferPointer { src in
            dst.update(from: src.baseAddress!.advanced(by: start), count: firstChunk)
            if firstChunk < count {
                dst.advanced(by: firstChunk)
                    .update(from: src.baseAddress!, count: count - firstChunk)
            }
        }
    }

    /// Zero-fill `count` samples in ring buffer `channel` starting at logical `pos`.
    private mutating func ringZero(channel: Int, pos: Int, count: Int) {
        let cap = buffer[channel].count
        let start = pos % cap
        let firstChunk = min(count, cap - start)

        buffer[channel].withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.advanced(by: start)
                .initialize(repeating: 0, count: firstChunk)
            if firstChunk < count {
                dst.baseAddress!
                    .initialize(repeating: 0, count: count - firstChunk)
            }
        }
    }

    // MARK: - Write / Read / Resize / Reset

    static func makeStorage(rate: Int, channels: Int, policy: PcmRingPolicy) -> [[Float32]] {
        let durationFrames = ceil(Double(rate) * Double(policy.maxDurationUs) / 1_000_000)
        let byteFrames = Int(clamping: policy.maxBytes / UInt64(
            channels * MemoryLayout<Float32>.size
        ))
        let frameLimit = min(policy.maxFrames, byteFrames)
        let samples = max(1, durationFrames >= Double(frameLimit) ? frameLimit : Int(durationFrames))
        return (0..<channels).map { _ in [Float32](repeating: 0, count: samples) }
    }

    /// Preserves the newest samples at their logical positions and refills to the new target.
    mutating func resize(policy: PcmRingPolicy) {
        var storage = Self.makeStorage(rate: rate, channels: channels, policy: policy)
        resize(policy: policy, storage: &storage)
    }

    /// The caller can allocate the replacement and release the old storage outside its lock.
    mutating func resize(policy: PcmRingPolicy, storage: inout [[Float32]]) {
        let newCapacity = storage[0].count
        bufferLimits = BufferLimits(
            maxFrames: policy.maxFrames,
            maxBytes: policy.maxBytes,
            maxDurationUs: policy.maxDurationUs
        )
        guard newCapacity != capacity else { return }

        let samplesToKeep = min(length, newCapacity)
        let copyStart = writeIndex - samplesToKeep
        if samplesToKeep > 0 {
            let slot = copyStart % newCapacity
            let firstChunk = min(samplesToKeep, newCapacity - slot)
            for channel in 0..<channels {
                storage[channel].withUnsafeMutableBufferPointer { dst in
                    ringRead(
                        channel: channel, pos: copyStart, dst: dst.baseAddress!.advanced(by: slot),
                        count: firstChunk)
                    if firstChunk < samplesToKeep {
                        ringRead(
                            channel: channel, pos: copyStart + firstChunk, dst: dst.baseAddress!,
                            count: samplesToKeep - firstChunk)
                    }
                }
            }
        }

        swap(&buffer, &storage)
        readIndex = copyStart
        stalled = samplesToKeep < newCapacity
    }

    /// Write samples at the position determined by the timestamp.
    /// Accepts raw channel pointers directly from `AVAudioPCMBuffer.floatChannelData`.
    /// Returns explicit admission effects for diagnostics and statistics.
    @discardableResult
    mutating func write(
        timestampUs: UInt64,
        channelData: UnsafePointer<UnsafeMutablePointer<Float32>>,
        frameCount: Int
    ) -> PcmWriteResult {
        guard frameCount > 0 else { return PcmWriteResult(acceptedFrames: 0) }
        let framesBefore = length
        var start = Int(round(Double(timestampUs) / 1_000_000.0 * Double(rate)))
        var samples = frameCount
        var discarded = 0
        var silenceFrames = 0

        // First write after init/reset: anchor indices to the incoming timestamp
        // so we don't treat the gap from 0 as overflow.
        if stalled && writeIndex == 0 && readIndex == 0 {
            readIndex = start
            writeIndex = start
        }

        let playheadUs = self.timestampUs
        let timestampDeltaUs = Int64(clamping: timestampUs) - Int64(clamping: playheadUs)

        // Ignore samples that are too old (before the read index)
        let offset = readIndex - start
        if offset >= samples {
            return PcmWriteResult(
                acceptedFrames: 0,
                rejectedOldFrames: samples,
                diagnostics: makeWriteDiagnostics(
                    framesBefore: framesBefore,
                    peakFrames: framesBefore,
                    playheadUs: playheadUs,
                    timestampDeltaUs: timestampDeltaUs
                )
            )
        } else if offset > 0 {
            discarded += offset
            samples -= offset
            start += offset
        }

        let end = start + samples
        let peakFrames = max(length, end - readIndex)

        let overflow = max(0, end - readIndex - capacity)
        if peakFrames >= capacity {
            stalled = false
            readIndex += overflow
        }

        // Fill only the part of the gap that remains readable.
        let gapStart = max(writeIndex, readIndex)
        if start > gapStart {
            silenceFrames = start - gapStart
            for channel in 0..<channels {
                ringZero(channel: channel, pos: gapStart, count: silenceFrames)
            }
        }

        // A single packet can exceed capacity. Copy only its newest readable suffix.
        let copyStart = max(start, readIndex)
        let copyCount = end - copyStart
        let srcOffset = frameCount - copyCount
        for channel in 0..<channels {
            let src = UnsafePointer(channelData[channel])
            ringCopy(channel: channel, pos: copyStart, src: src.advanced(by: srcOffset), count: copyCount)
        }

        if end > writeIndex {
            writeIndex = end
        }

        let rejectedOldFrames = discarded
        let evictedFrames = overflow
        return PcmWriteResult(
            acceptedFrames: samples,
            rejectedOldFrames: rejectedOldFrames,
            evictedFrames: evictedFrames,
            silenceFrames: silenceFrames,
            diagnostics: rejectedOldFrames > 0 || evictedFrames > 0
                ? makeWriteDiagnostics(
                    framesBefore: framesBefore,
                    peakFrames: peakFrames,
                    playheadUs: playheadUs,
                    timestampDeltaUs: timestampDeltaUs
                )
                : nil
        )
    }

    private func makeWriteDiagnostics(
        framesBefore: Int,
        peakFrames: Int,
        playheadUs: UInt64,
        timestampDeltaUs: Int64
    ) -> PcmWriteDiagnostics {
        PcmWriteDiagnostics(
            depthBefore: makeDiagnosticDepth(frames: framesBefore),
            peakDepth: makeDiagnosticDepth(frames: peakFrames),
            depthAfter: makeDiagnosticDepth(frames: length),
            playheadUs: playheadUs,
            timestampDeltaUs: timestampDeltaUs,
            bufferLimits: bufferLimits
        )
    }

    private func makeDiagnosticDepth(frames: Int) -> BufferDepth {
        let boundedFrames = max(0, frames)
        return BufferDepth(
            frames: boundedFrames,
            bytes: UInt64(boundedFrames * channels * MemoryLayout<Float32>.size),
            durationUs: UInt64(
                max(0, Double(boundedFrames) / Double(rate) * 1_000_000)
            )
        )
    }

    /// With no more input, even a partial startup buffer is ready to play.
    mutating func beginDrain() {
        if length > 0 { stalled = false }
    }

    /// Reset all cursors and re-enter stalled mode.
    mutating func reset() {
        writeIndex = 0
        readIndex = 0
        stalled = true
    }

    /// Read up to `frameCount` samples into the provided output arrays. Returns how many samples were read.
    /// Returns 0 while stalled.
    mutating func read(into output: inout [[Float32]], frameCount: Int) -> Int {
        precondition(output.count == channels, "wrong number of channels")
        let samples = readableFrames(upTo: frameCount)
        guard samples > 0 else { return 0 }
        for channel in 0..<channels {
            precondition(output[channel].count >= samples, "output buffer too small")
            output[channel].withUnsafeMutableBufferPointer { dst in
                ringRead(channel: channel, pos: readIndex, dst: dst.baseAddress!, count: samples)
            }
        }
        readIndex += samples
        return samples
    }

    mutating func read(frameCount: Int, channelPointer: (Int) -> UnsafeMutablePointer<Float32>) -> Int {
        let samples = readableFrames(upTo: frameCount)
        guard samples > 0 else { return 0 }
        for channel in 0..<channels {
            ringRead(channel: channel, pos: readIndex, dst: channelPointer(channel), count: samples)
        }
        readIndex += samples
        return samples
    }

    private func readableFrames(upTo frameCount: Int) -> Int {
        stalled ? 0 : min(length, frameCount)
    }
}
