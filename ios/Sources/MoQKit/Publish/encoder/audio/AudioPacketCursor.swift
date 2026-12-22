import CoreMedia

/// Keeps packet time in output samples and gradually follows the source clock.
struct AudioPacketCursor {
    private var anchor: CMTime?
    private var inputDuration: Double = 0
    private var sourceClockOffset: Double = 0
    private var outputSamples: Int64 = 0
    private var packetClockOffset: Double = 0

    func isDiscontinuous(at pts: CMTime, packetDuration: Double) -> Bool {
        guard let error = sourceClockError(at: pts) else { return false }
        return abs(error) > packetDuration
    }

    mutating func acceptInput(at pts: CMTime, duration: Double) {
        if let error = sourceClockError(at: pts) {
            // Smooth timestamp jitter over roughly two seconds of input.
            sourceClockOffset += error * min(duration / 2, 1)
        } else {
            anchor = pts
        }
        inputDuration += duration
    }

    mutating func nextPacket(samples: Int64, sampleRate: CMTimeScale) -> CMTime {
        let offset = CMTime(value: outputSamples, timescale: sampleRate)
        let timestamp = CMTimeAdd(anchor ?? .invalid, offset)
        let correction = CMTime(seconds: packetClockOffset, preferredTimescale: 1_000_000_000)

        // Bound each packet interval to within 0.1% of its nominal duration.
        let maximumStep = Double(samples) / Double(sampleRate) * 0.001
        let error = sourceClockOffset - packetClockOffset
        packetClockOffset += max(-maximumStep, min(error, maximumStep))
        outputSamples += samples
        return correction.value == 0 ? timestamp : CMTimeAdd(timestamp, correction)
    }

    private func sourceClockError(at pts: CMTime) -> Double? {
        guard let anchor else { return nil }
        return CMTimeSubtract(pts, anchor).seconds - inputDuration - sourceClockOffset
    }
}
