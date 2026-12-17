import Foundation

/// A redaction rule: a word, phrase or regular expression replaced in every text stored from then on.
public struct RedactionRule: Identifiable, Equatable {
    public let id: String
    public let pattern: String
    public let isRegex: Bool
    public let replacement: String

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id"), let p = b.str("pattern") else { return nil }
        self.id = id
        pattern = p
        isRegex = b.bool("is_regex")
        replacement = b.str("replacement") ?? "[redacted]"
    }

    /// The row to store for a new rule; nil with the reason when it cannot be used.
    public static func row(pattern: String, isRegex: Bool, replacement: String,
                           now: Double = Date().timeIntervalSince1970) -> (row: [String: Any]?, problem: String?) {
        let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty { return (nil, "Type a word, a phrase or an expression.") }
        if p.count > 200 { return (nil, "Keep it under 200 characters.") }
        if isRegex {
            guard let rx = try? NSRegularExpression(pattern: p) else { return (nil, "That is not a valid regular expression.") }
            if rx.firstMatch(in: "", range: NSRange(location: 0, length: 0)) != nil {
                return (nil, "That expression matches empty text.")
            }
        }
        let r = replacement.trimmingCharacters(in: .whitespaces)
        return (["id": UUID().uuidString.lowercased(), "pattern": p, "is_regex": isRegex ? 1 : 0,
                 "replacement": r.isEmpty ? "[redacted]" : r, "created_at": now], nil)
    }
}

/// One thing that left the Mac (iConnect's outbound log): a knowledge search, a draft, a calendar entry, a call.
public struct OutboundRow: Identifiable, Equatable {
    public let id: String
    public let at: Double
    public let app: String
    public let kind: String
    public let summary: String

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id") else { return nil }
        self.id = id
        at = b.num("at") ?? 0
        app = b.str("app") ?? ""
        kind = b.str("kind") ?? ""
        summary = b.str("summary") ?? ""
    }

    public var kindLabel: String {
        switch kind {
        case "search": return "Search"
        case "draft": return "Draft"
        case "calendar": return "Calendar"
        case "call": return "Tool call"
        default: return kind.capitalized
        }
    }
}
