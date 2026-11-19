import Foundation

/// Rolling window of mono PCM so a finished segment's audio can be re-decoded after the fact.
/// Sample 0 is the first sample ever appended, so `seconds` here lines up with the speech engine's
/// audio time (both start at the first buffer fed).
public final class AudioRing {
    public let sampleRate: Int
    private let capacity: Int
    private var samples: [Float] = []
    private var droppedSamples = 0
    private let lock = NSLock()

    public init(sampleRate: Int = 16_000, capacitySeconds: Double = 120) {
        self.sampleRate = sampleRate
        self.capacity = Int(Double(sampleRate) * capacitySeconds)
    }

    /// Seconds of audio appended since the start.
    public var totalSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(droppedSamples + samples.count) / Double(sampleRate)
    }

    public func append(_ new: [Float]) {
        lock.lock(); defer { lock.unlock() }
        samples.append(contentsOf: new)
        // Trim in blocks so the cost is amortized.
        if samples.count > capacity + capacity / 4 {
            let drop = samples.count - capacity
            samples.removeFirst(drop)
            droppedSamples += drop
        }
    }

    /// Audio between two stream times, clamped to what is still held. Nil if nothing in the range is available.
    public func slice(from start: Double, to end: Double) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        let first = max(Int((start * Double(sampleRate)).rounded(.down)), droppedSamples)
        let last = min(Int((end * Double(sampleRate)).rounded(.up)), droppedSamples + samples.count)
        guard last > first else { return nil }
        return Array(samples[(first - droppedSamples)..<(last - droppedSamples)])
    }
}
