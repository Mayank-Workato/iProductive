import Foundation

/// Removes "You" lines that are really the other side leaking from the speakers into the microphone.
///
/// Without headphones, the microphone hears the call audio, so the same sentence is transcribed twice: once from
/// system audio ("Them") and once, slightly later and noisier, from the microphone ("You"). When a final "You"
/// segment overlaps a final "Them" segment in time and most of its words are in it, the "You" copy is withdrawn:
/// it is re-published with empty text, which removes it from the window and the store. With headphones nothing
/// matches and nothing is removed.
public final class EchoFilter {
    public var timeTolerance: TimeInterval = 2.5
    /// Share of the "You" segment's words that must appear in the "Them" segment.
    public var minimumWordShare = 0.7
    public static let mic = "You", system = "Them"

    private let lock = NSLock()
    private let forward: (StoredSegment) -> Void
    private var recentMic: [StoredSegment] = []
    private var recentSystem: [StoredSegment] = []
    private var withdrawn = Set<UUID>()

    public init(forward: @escaping (StoredSegment) -> Void) {
        self.forward = forward
    }

    public func handle(_ segment: StoredSegment) {
        var out: [StoredSegment] = []
        lock.withLock {
            if withdrawn.contains(segment.id) { return }   // never resurrect a withdrawn echo
            guard segment.isFinal, !segment.text.isEmpty else { out = [segment]; return }

            if segment.speaker == Self.mic {
                if recentSystem.contains(where: { isEcho(mic: segment, of: $0) }) {
                    withdrawn.insert(segment.id)
                    out = [withdrawal(of: segment)]
                } else {
                    remember(segment, in: &recentMic)
                    out = [segment]
                }
            } else if segment.speaker == Self.system {
                remember(segment, in: &recentSystem)
                out = [segment]
                // A "You" copy may have finished first; withdraw it now.
                for echo in recentMic where isEcho(mic: echo, of: segment) {
                    withdrawn.insert(echo.id)
                    out.append(withdrawal(of: echo))
                }
                recentMic.removeAll { withdrawn.contains($0.id) }
            } else {
                out = [segment]
            }
        }
        out.forEach(forward)
    }

    private func withdrawal(of segment: StoredSegment) -> StoredSegment {
        var gone = segment
        gone.text = ""
        gone.isFinal = true
        return gone
    }

    private func remember(_ segment: StoredSegment, in list: inout [StoredSegment]) {
        list.append(segment)
        let horizon = segment.endTime - 60
        list.removeAll { $0.endTime < horizon }
    }

    private func isEcho(mic: StoredSegment, of system: StoredSegment) -> Bool {
        let overlaps = mic.startTime <= system.endTime + timeTolerance && system.startTime <= mic.endTime + timeTolerance
        guard overlaps else { return false }
        let micWords = Self.words(mic.text), systemWords = Set(Self.words(system.text))
        guard !micWords.isEmpty else { return false }
        if micWords.count < 3 {
            // Very short lines ("Great.") only count when identical and nearly simultaneous.
            return micWords == Self.words(system.text) && abs(mic.startTime - system.startTime) <= 1.5
        }
        let shared = micWords.filter { systemWords.contains($0) }.count
        return Double(shared) / Double(micWords.count) >= minimumWordShare
    }

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "[^a-z0-9' ]", with: " ", options: .regularExpression)
            .split(separator: " ").map(String.init)
    }
}
