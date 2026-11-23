import Foundation

/// One line of the live transcript: a segment, revised in place until it is final.
public struct LiveLine: Identifiable, Equatable {
    public let id: UUID
    public var speaker: String
    public var text: String
    public var start: TimeInterval
    public var isFinal: Bool
}

/// Pure state behind the live window. Kept free of SwiftUI so the rules are testable.
public struct LiveTranscriptState: Equatable {
    public private(set) var eventID: UUID?
    public private(set) var lines: [LiveLine] = []
    public private(set) var isRecording = false
    public private(set) var isPaused = false
    /// What the screen shows while paused: a frozen copy, so text stops moving under the reader.
    private var frozen: [LiveLine]?

    public init() {}

    public var displayedLines: [LiveLine] { frozen ?? lines }

    /// Lines that are new or changed since the pause began.
    public var hiddenUpdateCount: Int {
        guard let frozen else { return 0 }
        let before = Dictionary(uniqueKeysWithValues: frozen.map { ($0.id, $0.text) })
        return lines.filter { before[$0.id] != $0.text }.count
    }

    public mutating func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        frozen = paused ? lines : nil
    }

    public mutating func clear() {
        lines = []
        frozen = isPaused ? [] : nil
    }

    public mutating func apply(_ event: AppEvent) {
        switch event {
        case .recordingStarted(let id):
            begin(id)
        case .recordingStopped:
            isRecording = false
        case .transcriptSegment(let seg):
            // A segment from another event means a new call started; adopt it unless a different one is live.
            if eventID != seg.eventID {
                guard eventID == nil || !isRecording else { return }
                begin(seg.eventID, recording: false)
            }
            upsert(seg)
        default:
            break
        }
    }

    private mutating func begin(_ id: UUID, recording: Bool = true) {
        if eventID != id {
            lines = []
            frozen = isPaused ? [] : nil
        }
        eventID = id
        if recording { isRecording = true }
    }

    private mutating func upsert(_ seg: StoredSegment) {
        let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = LiveLine(id: seg.id, speaker: seg.speaker ?? "?", text: text,
                            start: seg.startTime, isFinal: seg.isFinal)
        if let i = lines.firstIndex(where: { $0.id == seg.id }) {
            if text.isEmpty { lines.remove(at: i) } else { lines[i] = line; lines.sort { $0.start < $1.start } }
            return
        }
        guard !text.isEmpty else { return }
        // Insert after the last line that starts at or before this one, so arrival order breaks ties.
        let at = lines.lastIndex(where: { $0.start <= line.start }).map { $0 + 1 } ?? 0
        lines.insert(line, at: at)
    }
}
