import Foundation

/// What the Home window shows, read from iBrain (`brain.home`, `brain.meetings`, `brain.meeting`, `brain.people`,
/// `brain.person`, `brain.items`). iShow keeps nothing: every view is read again when iBrain says it changed.

public struct ActionItem: Identifiable, Equatable {
    public struct Source: Equatable {
        public let kind: String          // call | call_summary | slack | gmail | meeting_chat | manual
        public let eventID: String?
        public let title: String?
        public let from: String?
        public let app: String?
        public let subject: String?
        public let at: Double?
        public let excerpt: String?
    }

    public let id: String
    public let text: String
    public let owner: String
    public let direction: String
    public let dueDate: Double?
    public let status: String            // suggested | open | done | dismissed
    public let createdAt: Double
    public let source: Source

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id"), let text = b.str("text") else { return nil }
        self.id = id
        self.text = text
        owner = b.str("owner") ?? ""
        direction = b.str("direction") ?? "unknown"
        dueDate = b.num("due_date")
        status = b.str("status") ?? "open"
        createdAt = b.num("created_at") ?? 0
        let s = b.dict("source") ?? [:]
        source = Source(kind: s.str("kind") ?? "manual", eventID: s.str("event_id"), title: s.str("title"),
                        from: s.str("from"), app: s.str("app"), subject: s.str("subject"), at: s.num("at"),
                        excerpt: s.str("excerpt"))
    }

    public var isMine: Bool { direction == "mine" || ["me", "i", "you"].contains(owner.lowercased()) }

    public func isOverdue(now: Double = Date().timeIntervalSince1970) -> Bool {
        status == "open" && (dueDate.map { $0 < now } ?? false)
    }

    /// "You · due Fri Dec 18" or "Alex Kim".
    public func ownerLine(me: String = "You") -> String? {
        var parts: [String] = []
        if isMine { parts.append(me) } else if !owner.isEmpty { parts.append(owner) }
        if let d = dueDate { parts.append("due \(shortDay(d))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Where it came from: "Acme weekly" or "Dana Lee in Slack".
    public var sourceLine: String {
        switch source.kind {
        case "call", "call_summary":
            return source.title.map { "From the call \($0)" } ?? "From a call"
        case "slack", "gmail", "meeting_chat":
            let app = ["slack": "Slack", "gmail": "Gmail", "meeting_chat": "meeting chat"][source.kind] ?? source.kind
            if let from = source.from, !from.isEmpty, from != "me" { return "\(from) in \(app)" }
            return "Your message in \(app)"
        default:
            return "Added by you"
        }
    }
}

public struct Person: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let email: String?
    public let isMe: Bool
    public let meetings: Int
    public let lastMeetingAt: Double?
    public let nextMeetingAt: Double?
    public let openItems: Int
    public let messages: Int
    public let lastMessageAt: Double?

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id"), let name = b.str("name") else { return nil }
        self.id = id
        self.name = name
        email = b.str("email")
        isMe = b.bool("is_me")
        meetings = b.int("meetings") ?? 0
        lastMeetingAt = b.num("last_meeting_at")
        nextMeetingAt = b.num("next_meeting_at")
        openItems = b.int("open_items") ?? 0
        messages = b.int("messages") ?? 0
        lastMessageAt = b.num("last_message_at")
    }

    public var initials: String {
        let w = name.split(separator: " ").prefix(2).compactMap(\.first)
        return w.isEmpty ? "?" : String(w).uppercased()
    }

    /// "3 meetings · last Dec 9 · 2 open items"
    public var summary: String {
        var parts: [String] = []
        if meetings > 0 { parts.append("\(meetings) meeting\(meetings == 1 ? "" : "s")") }
        if meetings == 0 && messages > 0 { parts.append("\(messages) message\(messages == 1 ? "" : "s")") }
        let last = max(lastMeetingAt ?? 0, lastMessageAt ?? 0)
        if last > 0 { parts.append("last \(shortDay(last))") }
        if openItems > 0 { parts.append("\(openItems) open item\(openItems == 1 ? "" : "s")") }
        return parts.isEmpty ? (email ?? "") : parts.joined(separator: " · ")
    }
}

public struct MeetingRow: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let app: String
    public let startedAt: Double
    public let duration: Double?
    public let attendees: [String]
    public let hasNotes: Bool
    public let headline: String?
    public let suggested: Int
    public let open: Int

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id") else { return nil }
        self.id = id
        title = b.str("title") ?? "Untitled meeting"
        app = b.str("app") ?? ""
        startedAt = b.num("started_at") ?? 0
        duration = b.num("duration")
        attendees = (b["attendees"] as? [[String: Any]] ?? []).filter { !$0.bool("is_me") }.compactMap { $0.str("name") }
        hasNotes = b.bool("has_notes")
        headline = b.str("headline")
        let items = b.dict("items") ?? [:]
        suggested = items.int("suggested") ?? 0
        open = items.int("open") ?? 0
    }

    /// "Tue Dec 15, 14:00 · 42 min · Zoom"
    public var when: String {
        var parts = [dayAndTime(startedAt)]
        if let d = duration, d > 0 { parts.append("\(Int((d / 60).rounded())) min") }
        if !app.isEmpty { parts.append(app) }
        return parts.joined(separator: " · ")
    }
}

public struct TodayEvent: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let startedAt: Double
    public let endedAt: Double?
    public let attendees: [String]
    public let brief: String?
    public let recordedID: String?

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id") else { return nil }
        self.id = id
        title = b.str("title") ?? "Untitled"
        startedAt = b.num("started_at") ?? 0
        endedAt = b.num("ended_at")
        attendees = (b["attendees"] as? [[String: Any]] ?? []).filter { !$0.bool("is_me") }.compactMap { $0.str("name") }
        brief = b.str("brief")
        recordedID = b.str("recorded_id")
    }
}

public struct WaitingMessage: Identifiable, Equatable {
    public let id: String
    public let from: String
    public let app: String
    public let subject: String?
    public let text: String
    public let at: Double

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id") else { return nil }
        self.id = id
        from = b.str("from") ?? "Someone"
        app = ["slack": "Slack", "gmail": "Gmail"][b.str("app") ?? ""] ?? (b.str("app") ?? "")
        subject = b.str("subject")
        text = b.str("text") ?? ""
        at = b.num("at") ?? 0
    }
}

/// Notes, briefs and digests are short bullet lists under plain headings ("Decisions", "Open questions").
public struct NoteSection: Equatable {
    public let title: String?
    public let bullets: [String]
    public let lines: [String]   // lines that are not bullets (a digest's headline)
}

public func noteSections(_ text: String) -> [NoteSection] {
    var out: [NoteSection] = []
    var title: String?
    var bullets: [String] = []
    var lines: [String] = []
    func flush() {
        if title != nil || !bullets.isEmpty || !lines.isEmpty {
            out.append(NoteSection(title: title, bullets: bullets, lines: lines))
        }
        title = nil; bullets = []; lines = []
    }
    for raw in text.components(separatedBy: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            if !bullets.isEmpty || !lines.isEmpty { flush() }
            continue
        }
        if line.hasPrefix("- ") {
            bullets.append(String(line.dropFirst(2)))
        } else if bullets.isEmpty && lines.isEmpty && title == nil && line.count <= 40 && !line.hasSuffix(".") {
            title = line
        } else {
            lines.append(line)
        }
    }
    flush()
    return out
}

/// "Fri Dec 18"
public func shortDay(_ t: Double) -> String {
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("EEE MMM d")
    return f.string(from: Date(timeIntervalSince1970: t))
}

/// "Tue Dec 15, 14:00", or "Today 14:00" / "Yesterday 14:00".
public func dayAndTime(_ t: Double, now: Date = Date()) -> String {
    let d = Date(timeIntervalSince1970: t)
    let time = DateFormatter()
    time.setLocalizedDateFormatFromTemplate("HH:mm")
    let cal = Calendar.current
    if cal.isDate(d, inSameDayAs: now) { return "Today \(time.string(from: d))" }
    if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) {
        return "Yesterday \(time.string(from: d))"
    }
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("EEE MMM d HH:mm")
    return f.string(from: d)
}

public func clockTime(_ t: Double) -> String {
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("HH:mm")
    return f.string(from: Date(timeIntervalSince1970: t))
}

/// One call's coaching (`brain.coaching`, or `coaching` in `brain.meeting`).
public struct Scorecard: Equatable {
    public struct Area: Equatable, Identifiable {
        public let id: String
        public let group: String
        public let title: String
        public let covered: Bool
        public let evidence: String
    }
    public struct Level: Equatable, Identifiable {
        public let id: String
        public let title: String
        public let level: Int
        public let reason: String
        public var name: String { ["", "Poor", "Insufficient", "Average", "Uncommon", "Elite"][max(0, min(5, level))] }
    }

    public let talkRatio: Double?
    public let pace: Double?
    public let questions: Int
    public let openQuestions: Int
    public let fillerPer100: Double?
    public let fillers: [(word: String, count: Int)]
    public let longestMonologue: Double?
    public let interruptionsByYou: Int
    public let interruptionsOfYou: Int
    public let questionExamples: [String]
    public let areas: [Area]?        // nil: not a customer call, or not checked
    public let rubric: [Level]
    public let strengths: [String]
    public let tryNext: [String]

    public static func == (a: Scorecard, b: Scorecard) -> Bool {
        a.talkRatio == b.talkRatio && a.questions == b.questions && a.areas == b.areas && a.rubric == b.rubric
            && a.strengths == b.strengths && a.tryNext == b.tryNext
    }

    public init?(_ b: [String: Any]) {
        let t = b.dict("talk") ?? [:]
        guard !t.isEmpty else { return nil }
        talkRatio = t.num("talk_ratio")
        pace = t.num("pace_wpm")
        questions = t.int("questions") ?? 0
        openQuestions = t.int("open_questions") ?? 0
        fillerPer100 = t.num("filler_per_100")
        fillers = ((t["fillers"] as? [String: Any]) ?? [:])
            .compactMap { k, v in (v as? NSNumber).map { (word: k, count: $0.intValue) } }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.word < $1.word }
        longestMonologue = t.num("longest_monologue_s")
        interruptionsByYou = t.int("interruptions_by_you") ?? 0
        interruptionsOfYou = t.int("interruptions_of_you") ?? 0
        questionExamples = t["question_examples"] as? [String] ?? []
        areas = (b["wss"] as? [[String: Any]]).map { rows in
            rows.compactMap { a in
                a.str("key").map { Area(id: $0, group: a.str("group") ?? "", title: a.str("title") ?? $0,
                                        covered: a.bool("covered"), evidence: a.str("evidence") ?? "") }
            }
        }
        rubric = (b["rubric"] as? [[String: Any]] ?? []).compactMap { r in
            guard let k = r.str("key"), let l = r.int("level") else { return nil }
            return Level(id: k, title: r.str("title") ?? k, level: l, reason: r.str("reason") ?? "")
        }
        strengths = b["strengths"] as? [String] ?? []
        tryNext = b["try_next"] as? [String] ?? []
    }

    /// Covered areas per WSS group, in order: [("Discovery", 4, 6), ...].
    public var coverage: [(group: String, covered: Int, total: Int)] {
        var out: [(group: String, covered: Int, total: Int)] = []
        for a in areas ?? [] {
            if let i = out.firstIndex(where: { $0.group == a.group }) {
                out[i].total += 1
                if a.covered { out[i].covered += 1 }
            } else {
                out.append((a.group, a.covered ? 1 : 0, 1))
            }
        }
        return out
    }

    public var rubricTotal: Int? { rubric.count == 7 ? rubric.reduce(0) { $0 + $1.level } : nil }

    /// Plain notes on the talk numbers (rules of thumb for discovery calls, not WSS).
    public var talkHints: [String] {
        var h: [String] = []
        if let r = talkRatio, r > 0.6 { h.append("You talked for most of the call; on discovery calls the buyer should talk more.") }
        if let m = longestMonologue, m > 90 { h.append("Your longest monologue was over 90 seconds; pause and ask.") }
        if questions > 0 && openQuestions * 2 < questions { h.append("Most of your questions were closed (yes/no).") }
        if let p = pace, p > 180 { h.append("Your pace was fast (\(Int(p)) words per minute).") }
        return h
    }
}

public struct CoachingTrendRow: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let startedAt: Double
    public let talkRatio: Double?
    public let pace: Double?
    public let fillerPer100: Double?
    public let questions: Int?
    public let openQuestions: Int?
    public let longestMonologue: Double?
    public let wssCovered: Int?
    public let wssTotal: Int?
    public let rubricAverage: Double?

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id") else { return nil }
        self.id = id
        title = b.str("title") ?? "Untitled"
        startedAt = b.num("started_at") ?? 0
        talkRatio = b.num("talk_ratio")
        pace = b.num("pace_wpm")
        fillerPer100 = b.num("filler_per_100")
        questions = b.int("questions")
        openQuestions = b.int("open_questions")
        longestMonologue = b.num("longest_monologue_s")
        wssCovered = b.int("wss_covered")
        wssTotal = b.int("wss_total")
        rubricAverage = b.num("rubric_avg")
    }
}

public func percent(_ x: Double?) -> String { x.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }

public func minutesSeconds(_ s: Double?) -> String {
    guard let s else { return "–" }
    return s >= 60 ? "\(Int(s) / 60)m \(Int(s) % 60)s" : "\(Int(s))s"
}

// MARK: Drafts

/// A draft iBrain proposed: an email or Slack message, or a calendar entry. It stays on the Mac until you approve
/// it; then iConnect creates it as a draft in Gmail or Slack (you send it from there) or as an entry on your own
/// calendar with no invitations.
public struct Draft: Identifiable, Equatable {
    public let id: String
    public let kind: String              // email | slack | calendar
    public let status: String            // proposed | approved | created | failed | discarded
    public let subject: String?
    public let body: String
    public let recipients: [String]
    public let error: String?
    public let updatedAt: Double
    public let purpose: String?          // follow_up | reply | calendar
    public let channel: String?          // a channel's name; nil for direct messages
    public let channelID: String?
    public let inThread: Bool
    public let start: Double?
    public let end: Double?
    public let eventID: String?

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id"), let kind = b.str("kind") else { return nil }
        self.id = id
        self.kind = kind
        status = b.str("status") ?? "proposed"
        subject = b.str("subject")
        body = b.str("body") ?? ""
        recipients = (b["recipients"] as? [Any] ?? []).compactMap { $0 as? String }
        error = b.str("error")
        updatedAt = b.num("updated_at") ?? 0
        let d = b.dict("detail") ?? [:]
        purpose = d.str("purpose")
        channel = d.str("channel_name")
        channelID = d.str("channel")
        inThread = d.str("thread_ts") != nil
        start = d.num("start")
        end = d.num("end")
        eventID = b.str("event_id")
    }

    public var editable: Bool { status == "proposed" || status == "failed" }

    public var kindLabel: String {
        switch kind {
        case "email": return purpose == "reply" ? "Email reply" : (purpose == "follow_up" ? "Follow-up email" : "Email")
        case "slack": return "Slack message"
        case "calendar": return "Calendar entry"
        default: return kind.capitalized
        }
    }

    /// Where it goes: the addresses, the Slack conversation, or the time on your calendar.
    public var destination: String {
        switch kind {
        case "email": return recipients.isEmpty ? "No recipient yet" : "To " + recipients.joined(separator: ", ")
        case "slack":
            let place = channel.map { "#\($0)" }
                ?? ((channelID ?? "").hasPrefix("D") ? "Direct message" : (channelID ?? "Slack"))
            return inThread ? "\(place), in the thread" : place
        case "calendar":
            guard let s = start else { return "No time yet" }
            return dayAndTime(s) + (end.map { "–" + clockTime($0) } ?? "") + " · your calendar, no invitations"
        default: return ""
        }
    }

    public var statusLabel: String {
        switch status {
        case "proposed": return "To review"
        case "approved": return "Creating…"
        case "created":
            switch kind {
            case "email": return "In Gmail drafts"
            case "slack": return "In Slack drafts"
            default: return "On your calendar"
            }
        case "failed": return "Not created"
        case "discarded": return "Discarded"
        default: return status.capitalized
        }
    }

    /// What approving does, said on the button.
    public var approveTitle: String {
        switch kind {
        case "email": return "Create Gmail Draft"
        case "slack": return "Create Slack Draft"
        default: return "Add to My Calendar"
        }
    }
}

/// Addresses typed into one field, separated by commas, semicolons or spaces.
public func splitRecipients(_ s: String) -> [String] {
    s.split(whereSeparator: { ",; \n".contains($0) }).map(String.init).filter { !$0.isEmpty }
}
