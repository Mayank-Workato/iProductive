import Foundation

/// One suggestion from iBrain (`brain.suggestions`, topic `brain.suggestion`).
public struct Suggestion: Identifiable, Equatable {
    public struct Snippet: Equatable {
        public let source: String
        public let title: String
        public let url: String
        public let text: String
    }

    public let id: String
    public let eventID: String
    public let kind: String            // action_item | reminder | nudge | answer
    public let text: String
    public let status: String          // new | accepted | dismissed
    public let createdAt: Double
    public let owner: String
    public let direction: String
    public let due: String
    public let dueDate: Double?
    public let question: String?
    public let snippets: [Snippet]
    public let actionItemID: String?

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id"), let kind = b.str("kind"), let text = b.str("text") else { return nil }
        self.id = id
        self.kind = kind
        self.text = text
        eventID = b.str("event_id") ?? ""
        status = b.str("status") ?? "new"
        createdAt = b.num("created_at") ?? 0
        let d = b.dict("detail") ?? [:]
        owner = d.str("owner") ?? ""
        direction = d.str("direction") ?? "unknown"
        due = d.str("due") ?? ""
        dueDate = d.num("due_date")
        question = d.str("question")
        actionItemID = d.str("action_item_id")
        snippets = (d["snippets"] as? [[String: Any]] ?? []).map {
            Snippet(source: $0.str("source") ?? "", title: $0.str("title") ?? "", url: $0.str("url") ?? "",
                    text: $0.str("text") ?? "")
        }
    }

    public var symbol: String {
        switch kind {
        case "action_item": return "checklist"
        case "reminder": return "bell"
        case "nudge": return "lightbulb"
        case "answer": return "text.bubble"
        default: return "sparkles"
        }
    }

    public var kindName: String {
        switch kind {
        case "action_item": return "Action item"
        case "reminder": return "Reminder"
        case "nudge": return "Tip"
        case "answer": return "Answer"
        default: return kind.capitalized
        }
    }

    /// "You · due Fri, Dec 18" or "Alex Kim".
    public func ownerLine(me: String = "You") -> String? {
        guard kind == "action_item" else { return nil }
        var parts: [String] = []
        let o = owner.lowercased()
        if direction == "mine" || ["me", "i", "you"].contains(o) { parts.append(me) } else if !owner.isEmpty { parts.append(owner) }
        if let d = dueDate {
            let f = DateFormatter()
            f.setLocalizedDateFormatFromTemplate("EEE MMM d")
            parts.append("due \(f.string(from: Date(timeIntervalSince1970: d)))")
        } else if !due.isEmpty {
            parts.append("due \(due)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Suggestions of one call, newest first; dismissed ones are kept but not shown.
public struct SuggestionList: Equatable {
    public private(set) var all: [Suggestion] = []
    public private(set) var eventID: String?

    public init() {}

    public mutating func replace(eventID: String?, rows: [[String: Any]]) {
        self.eventID = eventID
        all = rows.compactMap(Suggestion.init).filter { eventID == nil || $0.eventID == eventID }
        all.sort { $0.createdAt > $1.createdAt }
    }

    /// A `brain.suggestion` event. Another call's suggestion switches the list to that call.
    public mutating func apply(_ b: [String: Any]) {
        guard let s = Suggestion(b) else { return }
        if eventID != s.eventID {
            eventID = s.eventID
            all = []
        }
        if let i = all.firstIndex(where: { $0.id == s.id }) {
            all[i] = s
        } else {
            all.append(s)
            all.sort { $0.createdAt > $1.createdAt }
        }
    }

    public var shown: [Suggestion] { all.filter { $0.status != "dismissed" } }
    public var newCount: Int { all.filter { $0.status == "new" }.count }
}
