import Foundation

/// One line in the live window: the original, and its translation once iParse sends one.
public struct LiveLine: Identifiable, Equatable, Sendable {
    public let id: String
    public var track: String
    public var speaker: String
    public var start: Double            // seconds from the start of the call
    public var end: Double
    public var text: String
    public var stage: String            // partial → live_final → final
    public var language: String
    public var engine: String
    public var translation: String?
    public var translationTarget: String?
    public var translationFinal = false

    public var isFinal: Bool { stage == "final" }
    public var isPartial: Bool { stage == "partial" }
}

/// The live window's lines for one call, built from iParse's `transcript` and `translation` events.
///
/// Rules: a later stage replaces an earlier one, never the reverse (a late partial cannot undo a final line); a
/// withdrawn line, or a final line with no text, is removed; a provisional translation does not replace a final one;
/// a translation that arrives before its line is held until the line does. Lines stay ordered by start time.
public struct LiveTranscript: Sendable {
    public private(set) var eventID: String?
    public private(set) var lines: [LiveLine] = []
    public var maxLines: Int

    private var held: [String: [String: String]] = [:]     // segment id -> translation fields

    public init(eventID: String? = nil, maxLines: Int = 500) {
        self.eventID = eventID
        self.maxLines = maxLines
    }

    public mutating func reset(eventID: String?) {
        self.eventID = eventID
        lines.removeAll()
        held.removeAll()
    }

    private static let rank = ["partial": 0, "live_final": 1, "final": 2]

    /// Applies a `transcript` event. Returns whether anything changed.
    @discardableResult
    public mutating func apply(transcript b: [String: Any]) -> Bool {
        guard let id = b["id"] as? String else { return false }
        if let ev = b["event_id"] as? String, ev != eventID {
            if eventID == nil {
                eventID = ev                // first line: keep translations that came just before it
            } else {
                reset(eventID: ev)          // a call this window has not seen start is the current one now
            }
        }
        let stage = b["stage"] as? String ?? "partial"
        let text = (b["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let withdrawn = (b["withdrawn"] as? NSNumber)?.boolValue ?? false
        let i = lines.firstIndex { $0.id == id }

        if withdrawn || (text.isEmpty && stage != "partial") {
            guard let i else { return false }
            lines.remove(at: i)
            return true
        }
        if let i, (Self.rank[lines[i].stage] ?? 0) > (Self.rank[stage] ?? 0) {
            return false
        }
        var line = i.map { lines[$0] } ?? LiveLine(
            id: id, track: "", speaker: "", start: 0, end: 0, text: "", stage: stage, language: "", engine: "")
        line.track = b["track"] as? String ?? line.track
        line.speaker = b["speaker"] as? String ?? line.speaker
        line.start = (b["start"] as? NSNumber)?.doubleValue ?? line.start
        line.end = (b["end"] as? NSNumber)?.doubleValue ?? line.end
        line.text = text
        line.stage = stage
        line.language = b["language"] as? String ?? line.language
        line.engine = b["engine"] as? String ?? line.engine
        if let i, lines[i] == line { return false }
        if let i { lines.remove(at: i) }
        if let t = held.removeValue(forKey: id) {
            line.translation = t["text"]
            line.translationTarget = t["target"]
            line.translationFinal = t["final"] == "1"
        }
        insert(line)
        return true
    }

    /// Applies a `translation` event. Returns whether anything changed.
    @discardableResult
    public mutating func apply(translation b: [String: Any]) -> Bool {
        guard let sid = b["segment_id"] as? String, let text = b["text"] as? String else { return false }
        if let ev = b["event_id"] as? String, eventID != nil, ev != eventID { return false }
        let final = (b["final"] as? NSNumber)?.boolValue ?? false
        let target = b["target"] as? String
        guard let i = lines.firstIndex(where: { $0.id == sid }) else {
            held[sid] = ["text": text, "target": target ?? "", "final": final ? "1" : "0"]
            if held.count > 200 { held.removeAll() }
            return false
        }
        if lines[i].translationFinal && !final && lines[i].translation != nil { return false }
        if lines[i].translation == text && lines[i].translationTarget == target
            && lines[i].translationFinal == final { return false }
        lines[i].translation = text
        lines[i].translationTarget = target
        lines[i].translationFinal = final
        return true
    }

    /// Languages heard in this call, most lines first.
    public var languages: [String] {
        var n: [String: Int] = [:]
        for l in lines where !l.language.isEmpty && l.isFinal { n[l.language, default: 0] += 1 }
        return n.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
    }

    public var hasTranslations: Bool { lines.contains { $0.translation != nil } }

    private mutating func insert(_ line: LiveLine) {
        var at = lines.count
        while at > 0 && lines[at - 1].start > line.start { at -= 1 }
        lines.insert(line, at: at)
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
    }
}

/// "12:05" from seconds.
public func clock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded(.down)))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

public let languageNames = ["en": "English", "fr": "French", "de": "German"]
