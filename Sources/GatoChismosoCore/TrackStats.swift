import AVFoundation
import Foundation

public final class TrackStats {
    public let name: String
    private let lock = NSLock()
    private var frames: AVAudioFramePosition = 0
    private var buffers = 0
    private var peak: Float = 0
    private var currentLevel: Float = 0
    private var lastBufferAt: Date?
    private var lastAudibleAt: Date?

    public init(name: String) {
        self.name = name
    }

    public func record(buffer: AVAudioPCMBuffer) {
        var localPeak: Float = 0
        var sumSquares: Double = 0
        var sampleCount = 0

        if let channels = buffer.floatChannelData {
            let channelCount = Int(buffer.format.channelCount)
            let frameLength = Int(buffer.frameLength)
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for frame in 0..<frameLength {
                    let sample = samples[frame]
                    localPeak = max(localPeak, abs(sample))
                    sumSquares += Double(sample * sample)
                    sampleCount += 1
                }
            }
        }

        let rms = sampleCount > 0 ? Float(sqrt(sumSquares / Double(sampleCount))) : 0
        let decibels = rms > 0 ? 20 * log10(rms) : -60
        let normalized = max(0, min(1, (decibels + 60) / 60))
        let now = Date()

        lock.lock()
        buffers += 1
        frames += AVAudioFramePosition(buffer.frameLength)
        peak = max(peak, localPeak)
        currentLevel = normalized
        lastBufferAt = now
        if localPeak > 0.002 {
            lastAudibleAt = now
        }
        lock.unlock()
    }

    public func snapshot() -> MeterSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return MeterSnapshot(
            frames: Int64(frames),
            buffers: buffers,
            peak: peak,
            level: currentLevel,
            lastBufferAt: lastBufferAt,
            lastAudibleAt: lastAudibleAt
        )
    }

    public func hasFrames() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return frames > 0
    }

    public func hasAudibleFrames() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastAudibleAt != nil
    }

    public func healthDictionary() -> [String: Any] {
        let value = snapshot()
        return [
            "name": name,
            "frames": value.frames,
            "buffers": value.buffers,
            "peak": value.peak,
            "lastBufferAt": value.lastBufferAt?.ISO8601Format() as Any,
            "lastAudibleAt": value.lastAudibleAt?.ISO8601Format() as Any
        ]
    }
}
