import Foundation
import iShowKit
import PCChannel

/// The Home window: today, meetings, people, action items and search. Everything is read from iBrain when a
/// section opens and again when iBrain says something changed (`brain.changed`); iShow keeps nothing.
@MainActor
final class HomeModel: ObservableObject {
    enum Section: String, CaseIterable, Identifiable {
        case today, meetings, people, items, drafts, coaching, search
        var id: String { rawValue }
        var title: String {
            switch self {
            case .today: return "Today"
            case .meetings: return "Meetings"
            case .people: return "People"
            case .items: return "Action Items"
            case .drafts: return "Drafts"
            case .coaching: return "Coaching"
            case .search: return "Search & Ask"
            }
        }
        var symbol: String {
            switch self {
            case .today: return "sun.max"
            case .meetings: return "person.3"
            case .people: return "person.crop.circle"
            case .items: return "checklist"
            case .drafts: return "square.and.pencil"
            case .coaching: return "chart.bar.xaxis"
            case .search: return "magnifyingglass"
            }
        }
    }

    struct MeetingDetail {
        var id: String
        var title: String
        var startedAt: Double
        var app: String
        var attendees: [String]
        var notes: String?
        var brief: String?
        var items: [ActionItem]
        var transcript: [(t: Double, speaker: String, text: String)]
        var chat: [(from: String, mine: Bool, text: String)]
        var scorecard: Scorecard?
    }

    struct PersonDetail {
        var person: Person
        var identities: [String]
        var meetings: [(id: String, title: String, at: Double, headline: String?)]
        var upcoming: [(id: String, title: String, at: Double)]
        var items: [ActionItem]
        var messages: [(app: String, text: String, at: Double)]
    }

    struct Hit: Identifiable {
        let id: String
        let kind: String
        let title: String
        let text: String
        let at: Double?
    }

    @Published var section: Section = .today
    @Published var error: String?
    @Published var working: Set<String> = []

    // Today
    @Published private(set) var digest: String?
    @Published private(set) var today: [TodayEvent] = []
    @Published private(set) var overdue: [ActionItem] = []
    @Published private(set) var dueToday: [ActionItem] = []
    @Published private(set) var waiting: [WaitingMessage] = []
    @Published private(set) var counts: (suggested: Int, open: Int) = (0, 0)

    // Meetings
    @Published var meetingQuery = ""
    @Published private(set) var meetings: [MeetingRow] = []
    @Published var selectedMeeting: String? { didSet { if selectedMeeting != oldValue { Task { await loadMeeting() } } } }
    @Published private(set) var meeting: MeetingDetail?

    // People
    @Published var peopleQuery = ""
    @Published private(set) var people: [Person] = []
    @Published var selectedPerson: String? { didSet { if selectedPerson != oldValue { Task { await loadPerson() } } } }
    @Published private(set) var person: PersonDetail?

    // Items
    @Published var itemFilter = "suggested" { didSet { Task { await loadItems() } } }
    @Published private(set) var items: [ActionItem] = []

    // Coaching
    @Published var draftFilter = "proposed" { didSet { Task { await loadDrafts() } } }
    @Published private(set) var drafts: [Draft] = []
    @Published private(set) var draftCounts: (proposed: Int, failed: Int) = (0, 0)

    @Published private(set) var trends: [CoachingTrendRow] = []
    @Published private(set) var averages: [String: Double] = [:]

    // Search & ask
    @Published var query = ""
    @Published private(set) var hits: [Hit] = []
    @Published private(set) var answer: String?
    @Published private(set) var answerSources: [String] = []

    private let hub: Hub
    private var previewing = false

    init(hub: Hub) {
        self.hub = hub
        hub.subscribe("ibrain", "brain.changed") { [weak self] _, _ in
            Task { @MainActor in await self?.reload() }
        }
    }

    // MARK: Loading

    func reload() async {
        guard !previewing else { return }
        switch section {
        case .today: await loadToday()
        case .meetings:
            await loadMeetings()
            await loadMeeting()
        case .people:
            await loadPeople()
            await loadPerson()
        case .items: await loadItems()
        case .drafts: await loadDrafts()
        case .coaching: await loadTrends()
        case .search: break
        }
    }

    private func call(_ method: String, _ body: [String: Any] = [:], timeout: Double = 10) async -> [String: Any]? {
        do {
            let r = try await hub.call("ibrain", method, body, timeout: timeout)
            error = nil
            return r
        } catch {
            self.error = iShowKit.describe(error)
            return nil
        }
    }

    func loadToday() async {
        guard !previewing, let r = await call("brain.home") else { return }
        applyToday(r)
    }

    private func applyToday(_ r: [String: Any]) {
        digest = r.str("digest")
        today = (r["today"] as? [[String: Any]] ?? []).compactMap(TodayEvent.init)
        overdue = (r["overdue"] as? [[String: Any]] ?? []).compactMap(ActionItem.init)
        dueToday = (r["due_today"] as? [[String: Any]] ?? []).compactMap(ActionItem.init)
        waiting = (r["waiting"] as? [[String: Any]] ?? []).compactMap(WaitingMessage.init)
        let c = r.dict("counts") ?? [:]
        counts = (c.int("suggested") ?? 0, c.int("open") ?? 0)
    }

    func loadMeetings() async {
        guard !previewing else { return }
        var body: [String: Any] = ["limit": 100]
        if !meetingQuery.isEmpty { body["query"] = meetingQuery }
        guard let r = await call("brain.meetings", body) else { return }
        meetings = (r["meetings"] as? [[String: Any]] ?? []).compactMap(MeetingRow.init)
        if selectedMeeting == nil { selectedMeeting = meetings.first?.id }
    }

    func loadMeeting() async {
        guard !previewing else { return }
        guard let id = selectedMeeting else { meeting = nil; return }
        guard let r = await call("brain.meeting", ["id": id], timeout: 20) else { return }
        meeting = Self.meetingDetail(r)
    }

    static func meetingDetail(_ r: [String: Any]) -> MeetingDetail {
        let m = r.dict("meeting") ?? [:]
        return MeetingDetail(
            id: m.str("id") ?? "", title: m.str("title") ?? "Untitled meeting", startedAt: m.num("started_at") ?? 0,
            app: m.str("app") ?? "",
            attendees: (r["attendees"] as? [[String: Any]] ?? []).filter { !$0.bool("is_me") }.compactMap { $0.str("name") },
            notes: r.dict("notes")?.str("text"), brief: r.dict("brief")?.str("text"),
            items: (r["items"] as? [[String: Any]] ?? []).compactMap(ActionItem.init),
            transcript: (r["transcript"] as? [[String: Any]] ?? []).map {
                ($0.num("t") ?? 0, $0.str("speaker") ?? "", $0.str("text") ?? "")
            },
            chat: (r["chat"] as? [[String: Any]] ?? []).map { ($0.str("from") ?? "", $0.bool("mine"), $0.str("text") ?? "") },
            scorecard: r.dict("coaching").flatMap(Scorecard.init))
    }

    func loadPeople() async {
        guard !previewing else { return }
        var body: [String: Any] = ["limit": 300]
        if !peopleQuery.isEmpty { body["query"] = peopleQuery }
        guard let r = await call("brain.people", body) else { return }
        people = (r["people"] as? [[String: Any]] ?? []).compactMap(Person.init)
        if selectedPerson == nil { selectedPerson = people.first(where: { !$0.isMe })?.id }
    }

    func loadPerson() async {
        guard !previewing else { return }
        guard let id = selectedPerson else { person = nil; return }
        guard let r = await call("brain.person", ["id": id]), let p = Person(r.dict("person") ?? [:]) else { return }
        person = PersonDetail(
            person: p,
            identities: (r["identities"] as? [[String: Any]] ?? []).compactMap { i in
                i.str("handle").map { "\(i.str("source") ?? ""): \($0)" }
            },
            meetings: (r["meetings"] as? [[String: Any]] ?? []).map {
                ($0.str("id") ?? "", $0.str("title") ?? "", $0.num("started_at") ?? 0, $0.str("headline"))
            },
            upcoming: (r["upcoming"] as? [[String: Any]] ?? []).map {
                ($0.str("id") ?? "", $0.str("title") ?? "", $0.num("started_at") ?? 0)
            },
            items: (r["items"] as? [[String: Any]] ?? []).compactMap(ActionItem.init),
            messages: (r["messages"] as? [[String: Any]] ?? []).map {
                ($0.str("app") ?? "", $0.str("text") ?? "", $0.num("at") ?? 0)
            })
    }

    func loadItems() async {
        guard !previewing else { return }
        guard let r = await call("brain.items", ["status": [itemFilter], "limit": 300]) else { return }
        items = (r["items"] as? [[String: Any]] ?? []).compactMap(ActionItem.init)
        let c = r.dict("counts") ?? [:]
        counts = (c.int("suggested") ?? 0, c.int("open") ?? 0)
    }

    func loadDrafts() async {
        guard !previewing else { return }
        let status: [String] = draftFilter == "proposed" ? ["proposed", "failed", "approved"]
            : (draftFilter == "created" ? ["created"] : ["discarded"])
        guard let r = await call("brain.drafts", ["status": status, "limit": 200]) else { return }
        applyDrafts(r)
    }

    private func applyDrafts(_ r: [String: Any]) {
        drafts = (r["drafts"] as? [[String: Any]] ?? []).compactMap(Draft.init)
        let c = r.dict("counts") ?? [:]
        draftCounts = (c.int("proposed") ?? 0, c.int("failed") ?? 0)
    }

    func loadTrends() async {
        guard !previewing, let r = await call("brain.trends", ["limit": 20]) else { return }
        applyTrends(r)
    }

    private func applyTrends(_ r: [String: Any]) {
        trends = (r["calls"] as? [[String: Any]] ?? []).compactMap(CoachingTrendRow.init)
        averages = (r.dict("average") ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue }
    }

    // MARK: Actions

    /// accept | done | dismiss | reopen | edit (with text, owner, due).
    func act(_ item: ActionItem, _ action: String, text: String? = nil, owner: String? = nil, due: Date?? = nil) {
        var body: [String: Any] = ["id": item.id, "action": action]
        if let text, text != item.text { body["text"] = text }
        if let owner, owner != item.owner { body["owner"] = owner }
        if let due { body["due"] = due.map { $0.timeIntervalSince1970 } ?? "" }
        working.insert(item.id)
        Task {
            defer { working.remove(item.id) }
            if await call("brain.item", body) != nil { await reload() }
        }
    }

    /// Writes notes (or a brief, or today's digest) with the local model; takes up to a few minutes.
    func write(_ what: String, id: String? = nil) {
        let key = "\(what):\(id ?? "")"
        working.insert(key)
        Task {
            defer { working.remove(key) }
            switch what {
            case "notes": _ = await call("brain.summarize", ["event_id": id ?? ""], timeout: 600)
            case "brief": _ = await call("brain.brief", ["event_id": id ?? ""], timeout: 300)
            case "coaching": _ = await call("brain.coach", ["event_id": id ?? ""], timeout: 600)
            default: _ = await call("brain.digest", [:], timeout: 300)
            }
            await reload()
        }
    }

    /// Proposes a draft (follow_up for a meeting, reply for a message, calendar for an action item) and shows it.
    func propose(_ kind: String, id: String) {
        let key = "propose:\(kind):\(id)"
        var body: [String: Any] = ["kind": kind]
        body[kind == "follow_up" ? "event_id" : (kind == "reply" ? "message_id" : "item_id")] = id
        working.insert(key)
        Task {
            defer { working.remove(key) }
            guard await call("brain.propose", body, timeout: kind == "calendar" ? 10 : 300) != nil else { return }
            draftFilter = "proposed"
            section = .drafts
            await loadDrafts()
        }
    }

    /// edit | approve | retry | discard. Approving is your decision: iConnect then creates the draft at the service.
    /// With `then`, the edit is saved first and the second action (approve or retry) follows once it is.
    func draftAction(_ d: Draft, _ action: String, subject: String? = nil, body text: String? = nil,
                     recipients: [String]? = nil, start: Date? = nil, end: Date? = nil, then next: String? = nil) {
        var body: [String: Any] = ["id": d.id, "action": action]
        if let subject, subject != (d.subject ?? "") { body["subject"] = subject }
        if let text, text != d.body { body["body"] = text }
        if let recipients, recipients != d.recipients { body["recipients"] = recipients }
        if let start, let end {
            body["detail"] = ["start": start.timeIntervalSince1970, "end": end.timeIntervalSince1970]
        }
        working.insert(d.id)
        Task {
            defer { working.remove(d.id) }
            var r = await call("brain.draft", body, timeout: 150)
            if r != nil, let next {
                r = await call("brain.draft", ["id": d.id, "action": next], timeout: 150)
            }
            if let r, let nd = Draft(r), nd.status == "failed", ["approve", "retry"].contains(next ?? action) {
                error = "Not created: " + (nd.error ?? "the service refused it")
            }
            await loadDrafts()
        }
    }

    func search() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        working.insert("search")
        Task {
            defer { working.remove("search") }
            guard let r = await call("brain.search", ["query": q, "limit": 20], timeout: 20) else { return }
            hits = (r["hits"] as? [[String: Any]] ?? []).compactMap { h in
                guard let id = h.str("id") else { return nil }
                return Hit(id: id, kind: h.str("kind") ?? "", title: h.str("title") ?? (h.str("kind") ?? ""),
                           text: h.str("text") ?? h.str("snippet") ?? "", at: h.num("ts"))
            }
        }
    }

    func ask() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        working.insert("ask")
        answer = nil
        Task {
            defer { working.remove("ask") }
            guard let r = await call("brain.ask", ["question": q], timeout: 120) else { return }
            let a = r.str("answer") ?? ""
            answer = a.isEmpty ? "Nothing in your meetings, messages or notes answers that." : a
            answerSources = (r["sources"] as? [[String: Any]] ?? []).compactMap { $0.str("source") }
        }
    }

    // MARK: Sample data for snapshots

    static let sampleCoaching: [String: Any] = {
        let areas: [(String, String, String, String)] = [
            ("current_state", "Discovery", "Current State & Pain Points", "Today we reconcile invoices by hand in spreadsheets."),
            ("negative_effects", "Discovery", "Negative Effects", "It costs us about twenty hours a week."),
            ("desired_state", "Discovery", "Desired State", "Ideally the close takes two days."),
            ("business_outcomes", "Discovery", "Specific Business Outcomes", ""),
            ("solution_requirements", "Discovery", "Solution Requirements", "It needs to work with NetSuite and Coupa."),
            ("acceptance_criteria", "Discovery", "Acceptance Criteria", ""),
            ("enterprise_agility", "Value Drivers", "Enterprise Agility", ""),
            ("efficiency_orca", "Value Drivers", "Efficiency & OrCA", "nobody copies numbers by hand"),
            ("risk_reduction", "Value Drivers", "Risk Reduction", "audit findings keep coming back"),
            ("revenue_growth", "Value Drivers", "Revenue Growth", ""),
            ("compelling_event", "CUP of MEDDPICC", "Compelling Event", "the renewal of our current tool is in March"),
            ("first_value", "CUP of MEDDPICC", "Use Case for Rapid First Value", "start with invoice matching"),
            ("partners", "CUP of MEDDPICC", "Partner Ecosystem", ""),
            ("metrics", "CUP of MEDDPICC", "Metrics", "twenty hours a week"),
            ("economic_buyer", "CUP of MEDDPICC", "Economic Buyer", "Our CFO signs off on anything over fifty thousand."),
            ("decision_criteria", "CUP of MEDDPICC", "Decision Criteria", ""),
            ("decision_process", "CUP of MEDDPICC", "Decision Process", ""),
            ("identify_pain", "CUP of MEDDPICC", "Identify Pain", "audit findings keep coming back"),
            ("champion", "CUP of MEDDPICC", "Champion", ""),
            ("competition", "CUP of MEDDPICC", "Competition", "We also looked at MuleSoft last year."),
        ]
        let levels: [(String, String, Int, String)] = [
            ("value_drivers", "Value Drivers", 4, "Anchored on close speed and audit risk, both board-level topics."),
            ("current_state", "Current State & Negative Effects", 4, "Quantified 20 hours a week of manual work."),
            ("desired_state", "Desired State & Business Outcomes", 3, "Two-day close named; no revenue or cost figure."),
            ("solution_requirements", "Solution Requirements", 3, "NetSuite and Coupa named; no acceptance criteria."),
            ("proof", "PoV, Trends, Proof Points", 2, "No customer story was shared."),
            ("discovery_questions", "Discovery Questions", 4, "Mostly open questions with good follow-ups."),
            ("communication", "Communication Style", 4, "Summarised back what Alex said twice."),
        ]
        return [
            "talk": ["talk_ratio": 0.46, "pace_wpm": 152, "questions": 14, "open_questions": 9, "filler_per_100": 1.8,
                     "fillers": ["um": 6, "you know": 4, "basically": 3], "longest_monologue_s": 74,
                     "interruptions_by_you": 2, "interruptions_of_you": 1,
                     "question_examples": ["How do you handle invoice reconciliation right now?",
                                           "What would ideal look like for your team?"]],
            "wss": areas.map { ["key": $0.0, "group": $0.1, "title": $0.2, "covered": !$0.3.isEmpty, "evidence": $0.3] },
            "rubric": levels.map { ["key": $0.0, "title": $0.1, "level": $0.2, "reason": $0.3] },
            "strengths": ["Quantified the manual effort (20 hours a week) early.",
                          "Found the economic buyer and the March renewal deadline."],
            "try_next": ["Ask how they will measure success for invoice matching (acceptance criteria).",
                         "Share a finance customer story to tie the two-day close to an outcome.",
                         "Ask who else is involved in the decision and what procurement needs."],
        ]
    }()

    func preview(section: Section = .today) {
        previewing = true
        self.section = section
        let now = Date().timeIntervalSince1970
        let day = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        func item(_ id: String, _ text: String, _ owner: String, _ dir: String, due: Double?, status: String,
                  source: [String: Any]) -> [String: Any] {
            var b: [String: Any] = ["id": id, "text": text, "owner": owner, "direction": dir, "status": status,
                                    "created_at": now - 3600, "source": source]
            if let due { b["due_date"] = due }
            return b
        }
        let call: [String: Any] = ["kind": "call_summary", "event_id": "m1", "title": "Acme integration review"]
        let slack: [String: Any] = ["kind": "slack", "from": "Dana Lee", "app": "slack"]
        applyToday([
            "digest": "Two customer calls today and the renewal quote for Acme is two days late.\n\n"
                + "- Send the Acme renewal quote (overdue since Sun)\n- Prepare the pilot plan before the 14:00 call with Alex\n"
                + "- Reply to Dana about the SOW review\n\n3 suggested action items to review.",
            "today": [
                ["id": "c1", "title": "Acme pilot check-in", "started_at": day + 14 * 3600, "ended_at": day + 14.5 * 3600,
                 "attendees": [["name": "Alex Kim"], ["name": "Priya Shah"]],
                 "brief": "Context\n- Last met Dec 9: agreed to start the pilot in March.\n\nOpen items\n"
                    + "- Alex: send the security questionnaire (due Fri)\n\nTalking points\n- Confirm who signs off on the budget"],
                ["id": "c2", "title": "Team sync", "started_at": day + 16 * 3600, "attendees": [["name": "Jonas Weber"]]],
            ],
            "overdue": [item("i1", "Send the Acme renewal quote", "me", "mine", due: now - 2 * 86400, status: "open",
                             source: call)],
            "due_today": [item("i2", "Review the SOW draft", "me", "mine", due: day + 17 * 3600, status: "open",
                               source: slack)],
            "waiting": [["id": "w1", "from": "Dana Lee", "app": "slack", "text": "Did you get a chance to look at the SOW?",
                         "at": now - 5400]],
            "counts": ["suggested": 3, "open": 7],
        ])
        meetings = [
            ["id": "m1", "title": "Acme integration review", "app": "Zoom", "started_at": now - 86400, "duration": 2580,
             "attendees": [["name": "Alex Kim"], ["name": "Priya Shah"]], "has_notes": true,
             "headline": "Agreed to start the pilot in March with two recipes.", "items": ["suggested": 2, "open": 1]],
            ["id": "m2", "title": "Weekly pipeline", "app": "Teams", "started_at": now - 3 * 86400, "duration": 1800,
             "attendees": [["name": "Jonas Weber"]], "has_notes": false, "items": ["suggested": 0, "open": 0]],
        ].compactMap(MeetingRow.init)
        selectedMeeting = "m1"
        meeting = Self.meetingDetail([
            "meeting": ["id": "m1", "title": "Acme integration review", "started_at": now - 86400, "app": "Zoom"],
            "attendees": [["name": "Alex Kim"], ["name": "Priya Shah"]],
            "notes": ["text": "- Agreed to start the pilot in March with two recipes.\n- Security review is the main risk.\n\n"
                + "Decisions\n- Pilot starts March 3.\n\nOpen questions\n- Who signs off on the budget?"],
            "items": [item("i3", "Send the security questionnaire", "Alex Kim", "theirs", due: now + 3 * 86400,
                           status: "suggested", source: call),
                      item("i4", "Set up the sandbox for Acme's team", "me", "mine", due: nil, status: "open", source: call)],
            "transcript": [["t": 12, "speaker": "You", "text": "Thanks for joining, let's go through the rollout."],
                           ["t": 31, "speaker": "Alex Kim", "text": "We agreed to start the pilot in March."]],
            "chat": [["from": "Priya Shah", "mine": false, "text": "Sharing the doc link now"]],
            "coaching": Self.sampleCoaching,
        ])
        applyTrends(["calls": [
            ["id": "m1", "title": "Acme integration review", "started_at": now - 86400, "talk_ratio": 0.46, "pace_wpm": 152,
             "filler_per_100": 1.8, "questions": 14, "open_questions": 9, "longest_monologue_s": 74, "wss_covered": 13,
             "wss_total": 20, "rubric_avg": 3.4],
            ["id": "m3", "title": "Globex discovery", "started_at": now - 4 * 86400, "talk_ratio": 0.63, "pace_wpm": 171,
             "filler_per_100": 3.1, "questions": 8, "open_questions": 3, "longest_monologue_s": 142, "wss_covered": 7,
             "wss_total": 20, "rubric_avg": 2.4],
            ["id": "m4", "title": "Initech renewal", "started_at": now - 8 * 86400, "talk_ratio": 0.52, "pace_wpm": 160,
             "filler_per_100": 2.2, "questions": 11, "open_questions": 6, "longest_monologue_s": 95, "wss_covered": 10,
             "wss_total": 20, "rubric_avg": 3.0],
        ], "average": ["talk_ratio": 0.54, "pace_wpm": 161, "filler_per_100": 2.37, "questions": 11, "open_questions": 6,
                       "longest_monologue_s": 103.7, "wss_covered": 10, "rubric_avg": 2.93]])
        people = [
            ["id": "p1", "name": "Alex Kim", "email": "alex@acme.example", "meetings": 4, "last_meeting_at": now - 86400,
             "open_items": 2],
            ["id": "p2", "name": "Priya Shah", "email": "priya@acme.example", "meetings": 2, "last_meeting_at": now - 86400],
            ["id": "p3", "name": "Dana Lee", "messages": 12, "last_message_at": now - 5400],
        ].compactMap(Person.init)
        selectedPerson = "p1"
        person = PersonDetail(person: people[0], identities: ["email: alex@acme.example", "slack: U02ALEX"],
                              meetings: [("m1", "Acme integration review", now - 86400,
                                          "Agreed to start the pilot in March with two recipes.")],
                              upcoming: [("c1", "Acme pilot check-in", day + 14 * 3600)],
                              items: [ActionItem(item("i3", "Send the security questionnaire", "Alex Kim", "theirs",
                                                      due: now + 3 * 86400, status: "open", source: call))!],
                              messages: [("slack", "Questionnaire is with our security team.", now - 7200)])
        items = [
            item("i3", "Send the security questionnaire", "Alex Kim", "theirs", due: now + 3 * 86400, status: "suggested",
                 source: call),
            item("i5", "Review the SOW draft by Friday", "me", "mine", due: now + 3 * 86400, status: "suggested",
                 source: slack),
            item("i6", "Book the onsite for January", "me", "mine", due: nil, status: "suggested",
                 source: ["kind": "gmail", "from": "me", "app": "gmail"]),
        ].compactMap(ActionItem.init)
        applyDrafts(["drafts": [
            ["id": "d1", "kind": "email", "status": "proposed", "subject": "Follow-up: Acme integration review",
             "recipients": ["alex@acme.example", "priya@acme.example"], "updated_at": now - 600, "event_id": "m1",
             "body": "Hi Alex,\n\nThank you for your time today.\n\n- Pilot starts March 3 with two recipes.\n"
                + "- Security review is the main risk.\n\nNext steps\n- Alex: send the security questionnaire by Friday.\n"
                + "- Me: set up the sandbox for your team.\n\nBest,\nSam",
             "detail": ["purpose": "follow_up"]],
            ["id": "d2", "kind": "slack", "status": "proposed", "recipients": ["Dana Lee"], "updated_at": now - 1200,
             "body": "Thanks Dana, I will review the SOW this afternoon and come back to you by 5.",
             "detail": ["purpose": "reply", "channel": "D02DANA", "thread_ts": NSNull()]],
            ["id": "d3", "kind": "calendar", "status": "failed", "subject": "Send the Acme renewal quote",
             "recipients": [], "updated_at": now - 3000, "error": "Google Calendar needs a sign-in",
             "body": "Send the Acme renewal quote\nFrom the meeting Acme integration review on Dec 14",
             "detail": ["purpose": "calendar", "start": day + 86400 + 9 * 3600, "end": day + 86400 + 9.5 * 3600]],
        ], "counts": ["proposed": 2, "failed": 1]])
        query = "Which identity providers does Acme use?"
        answer = "Acme uses Okta for single sign-on (Alex, Dec 9 call)."
        answerSources = ["Acme integration review"]
    }
}
