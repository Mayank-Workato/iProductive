import Foundation
import iShowKit

/// iShow's live window: how iParse's transcript and translation events become lines.
func runIShowTests() {
    print("\n--- iShow live lines ---")

    func ev(_ id: String, _ stage: String, _ text: String, start: Double = 0, lang: String = "en",
            event: String = "e1", withdrawn: Bool = false) -> [String: Any] {
        var b: [String: Any] = ["id": id, "event_id": event, "stage": stage, "text": text, "start": start,
                                "end": start + 1, "language": lang, "speaker": "Them", "track": "system",
                                "engine": stage == "final" ? "whisper" : "apple", "final": stage == "final"]
        if withdrawn { b["withdrawn"] = true }
        return b
    }
    func tr(_ sid: String, _ text: String, final: Bool, event: String = "e1") -> [String: Any] {
        ["segment_id": sid, "event_id": event, "text": text, "target": "en", "source": "fr", "final": final,
         "stage": final ? "final" : "live_final"]
    }

    test("ishow: a line moves partial → live_final → final; a late partial is ignored") {
        var t = LiveTranscript()
        t.apply(transcript: ev("a", "partial", "hello wor"))
        t.apply(transcript: ev("a", "live_final", "hello world"))
        t.apply(transcript: ev("a", "final", "Hello, world."))
        let changed = t.apply(transcript: ev("a", "partial", "hello wo"))
        try expect(!changed, "late partial ignored")
        try assertEqual(t.lines.count, 1)
        try assertEqual(t.lines[0].text, "Hello, world.")
        try expect(t.lines[0].isFinal)
        try assertEqual(t.eventID, "e1")
    }

    test("ishow: lines stay ordered by start; withdrawn and empty finals are removed") {
        var t = LiveTranscript()
        t.apply(transcript: ev("b", "final", "second", start: 5))
        t.apply(transcript: ev("a", "final", "first", start: 1))
        t.apply(transcript: ev("c", "live_final", "third", start: 9))
        try assertEqual(t.lines.map(\.id), ["a", "b", "c"])
        t.apply(transcript: ev("b", "final", "", start: 5, withdrawn: true))
        t.apply(transcript: ev("c", "final", "", start: 9))
        try assertEqual(t.lines.map(\.id), ["a"])
    }

    test("ishow: translations attach, wait for their line, and a provisional one never replaces a final one") {
        var t = LiveTranscript()
        t.apply(translation: tr("a", "We must finalise.", final: false))      // before its line
        try expect(t.lines.isEmpty)
        t.apply(transcript: ev("a", "live_final", "Nous devons finaliser.", lang: "fr"))
        try assertEqual(t.lines[0].translation, "We must finalise.")
        t.apply(translation: tr("a", "We have to finalise the contract.", final: true))
        let changed = t.apply(translation: tr("a", "We must finalise", final: false))
        try expect(!changed)
        try assertEqual(t.lines[0].translation, "We have to finalise the contract.")
        try expect(t.lines[0].translationFinal)
        try expect(t.hasTranslations)
    }

    test("ishow: a line from another call starts a new transcript; stray translations are ignored") {
        var t = LiveTranscript()
        t.apply(transcript: ev("a", "final", "old call"))
        t.apply(transcript: ev("x", "partial", "new call", event: "e2"))
        try assertEqual(t.eventID, "e2")
        try assertEqual(t.lines.map(\.id), ["x"])
        try expect(!t.apply(translation: tr("x", "from the old call", final: true, event: "e1")))
    }

    test("ishow: languages by line count, oldest lines dropped past the limit") {
        var t = LiveTranscript(maxLines: 3)
        for (i, lang) in ["fr", "en", "fr", "de"].enumerated() {
            t.apply(transcript: ev("l\(i)", "final", "line \(i)", start: Double(i), lang: lang))
        }
        try assertEqual(t.lines.map(\.id), ["l1", "l2", "l3"])
        try assertEqual(t.languages, ["de", "en", "fr"])          // one each now; ties by name
        try assertEqual(clock(65), "1:05")
        try assertEqual(clock(3725), "1:02:05")
    }

    print("\n--- iShow server sign-ins ---")

    func srv(_ id: String, _ status: String, auth: String = "oauth") -> [String: Any] {
        ["id": id, "name": id.capitalized, "url": "https://\(id).example.com/", "auth": auth, "status": status,
         "message": "", "tools": 3, "allowed_tools": 2, "key_names": auth == "query" ? ["key"] : [], "enabled": true]
    }

    test("ishow: the sign-in window is asked for only for servers without a usable sign-in, once each") {
        var l = ConnectionList()
        l.replace(store: "unlocked", servers: [srv("slack", "ready"), srv("gmail", "needs_sign_in"),
                                               srv("kb", "needs_key", auth: "query"), srv("cal", "error"),
                                               srv("zoom", "signed_out")])
        try assertEqual(l.needingPerson.map(\.id), ["gmail", "kb"])
        try assertEqual(l.takeNewPrompts(), ["gmail", "kb"])
        try assertEqual(l.takeNewPrompts(), [])                 // closing the window does not bring it back
        l.apply(event: srv("gmail", "signing_in"))
        l.apply(event: srv("gmail", "needs_sign_in"))           // cancelled: already asked
        try assertEqual(l.takeNewPrompts(), [])
        try expect(l.servers.first { $0.id == "kb" }!.usesKey)
        try expect(!l.servers.first { $0.id == "zoom" }!.needsPerson)
    }

    test("ishow: a server that was connected and loses its sign-in asks again; done ones stay listed") {
        var l = ConnectionList()
        l.replace(store: "unlocked", servers: [srv("gmail", "needs_sign_in"), srv("slack", "ready")])
        _ = l.takeNewPrompts()
        l.apply(event: srv("gmail", "ready"))
        try assertEqual(l.forWindow.map(\.id), ["gmail"])        // shown as connected, Slack never listed
        l.apply(event: srv("gmail", "needs_sign_in"))
        try assertEqual(l.takeNewPrompts(), ["gmail"])
        l.apply(event: srv("slack", "needs_sign_in"))
        try assertEqual(l.takeNewPrompts(), ["slack"])
        l.apply(event: ["id": "slack", "name": "Slack", "status": "removed"])
        try assertEqual(l.servers.map(\.id), ["gmail"])
    }

    test("ishow: a locked store shows servers as locked, which asks for nothing") {
        var l = ConnectionList()
        l.replace(store: "locked", servers: [srv("gmail", "locked"), srv("slack", "locked")])
        try expect(l.needingPerson.isEmpty)
        try assertEqual(l.takeNewPrompts(), [])
        try assertEqual(MCPServer(srv("gmail", "needs_key", auth: "query"))!.statusText, "Key needed")
        try assertEqual(MCPServer(srv("gmail", "ready"))!.host, "gmail.example.com")
    }

    print("\n--- iShow suggestions ---")

    func sug(_ id: String, _ event: String, _ kind: String, _ at: Double, status: String = "new",
             detail: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "event_id": event, "kind": kind, "text": "t\(id)", "status": status, "created_at": at,
         "detail": detail]
    }

    test("ishow: suggestions are newest first, updated in place, dismissed ones hidden") {
        var l = SuggestionList()
        l.replace(eventID: "e1", rows: [sug("a", "e1", "action_item", 1), sug("b", "e1", "answer", 3),
                                        sug("x", "e2", "nudge", 2)])
        try assertEqual(l.shown.map(\.id), ["b", "a"])
        l.apply(sug("c", "e1", "reminder", 4))
        l.apply(sug("a", "e1", "action_item", 1, status: "accepted"))
        try assertEqual(l.shown.map(\.id), ["c", "b", "a"])
        try assertEqual(l.newCount, 2)
        l.apply(sug("b", "e1", "answer", 3, status: "dismissed"))
        try assertEqual(l.shown.map(\.id), ["c", "a"])
        l.apply(sug("n", "e9", "nudge", 9))                       // the next call starts a new list
        try assertEqual(l.shown.map(\.id), ["n"])
        try assertEqual(l.eventID, "e9")
    }

    test("ishow: an action item shows its owner and deadline; answers keep their sources") {
        let mine = Suggestion(sug("a", "e", "action_item", 1, detail: ["owner": "me", "direction": "mine", "due": "Friday"]))!
        try assertEqual(mine.ownerLine(), "You · due Friday")
        let theirs = Suggestion(sug("b", "e", "action_item", 1, detail: ["owner": "Alex Kim", "direction": "theirs"]))!
        try assertEqual(theirs.ownerLine(), "Alex Kim")
        let ans = Suggestion(sug("c", "e", "answer", 1, detail: [
            "question": "Which IdPs?", "snippets": [["source": "Docs", "title": "SSO", "url": "https://x", "text": "SAML"]]]))!
        try assertEqual(ans.question, "Which IdPs?")
        try assertEqual(ans.snippets.map(\.title), ["SSO"])
        try expect(ans.ownerLine() == nil)
        try assertEqual(ans.kindName, "Answer")
    }

    print("\n--- iShow home ---")

    test("ishow: action items read their owner, deadline, source and lateness") {
        let now = Date().timeIntervalSince1970
        let late = ActionItem(["id": "a", "text": "Send the quote", "owner": "Sam", "direction": "mine",
                               "status": "open", "due_date": now - 86400,
                               "source": ["kind": "call_summary", "event_id": "e", "title": "Acme weekly"]])!
        try expect(late.isMine && late.isOverdue(now: now))
        try expect(late.ownerLine()!.hasPrefix("You · due "))
        try assertEqual(late.sourceLine, "From the call Acme weekly")
        let slack = ActionItem(["id": "b", "text": "Review the SOW", "owner": "me", "status": "suggested",
                                "source": ["kind": "slack", "from": "Dana Lee"]])!
        try expect(!slack.isOverdue(now: now))                 // suggested items are not late yet
        try assertEqual(slack.sourceLine, "Dana Lee in Slack")
        let theirs = ActionItem(["id": "c", "text": "Send the questionnaire", "owner": "Alex Kim", "direction": "theirs",
                                 "status": "open", "source": ["kind": "gmail", "from": "me"]])!
        try assertEqual(theirs.ownerLine(), "Alex Kim")
        try assertEqual(theirs.sourceLine, "Your message in Gmail")
        try expect(ActionItem(["text": "no id"]) == nil)
    }

    test("ishow: drafts say where they go and what approving does") {
        let e = Draft(["id": "d1", "kind": "email", "status": "proposed", "subject": "Follow-up", "body": "Hi Alex",
                       "recipients": ["alex@acme.example", "priya@acme.example"], "detail": ["purpose": "follow_up"]])!
        try assertEqual(e.kindLabel, "Follow-up email")
        try assertEqual(e.destination, "To alex@acme.example, priya@acme.example")
        try assertEqual(e.statusLabel, "To review")
        try assertEqual(e.approveTitle, "Create Gmail Draft")
        try expect(e.editable)
        let dm = Draft(["id": "d2", "kind": "slack", "status": "created", "body": "Thanks",
                        "detail": ["purpose": "reply", "channel": "D02DANA", "thread_ts": NSNull()]])!
        try assertEqual(dm.destination, "Direct message")
        try assertEqual(dm.statusLabel, "In Slack drafts")
        try expect(!dm.editable)
        let ch = Draft(["id": "d3", "kind": "slack", "status": "failed", "body": "On it", "error": "sign-in",
                        "detail": ["channel": "C1", "channel_name": "general", "thread_ts": "1.2"]])!
        try assertEqual(ch.destination, "#general, in the thread")
        try expect(ch.editable && ch.statusLabel == "Not created")
        let c = Draft(["id": "d4", "kind": "calendar", "body": "Send the SOW",
                       "detail": ["start": 1_766_000_000.0, "end": 1_766_001_800.0]])!
        try expect(c.destination.hasSuffix("your calendar, no invitations"))
        try assertEqual(c.approveTitle, "Add to My Calendar")
        try expect(Draft(["kind": "email"]) == nil)
        try assertEqual(splitRecipients("a@x.com, b@y.com;c@z.com  d@w.com"), ["a@x.com", "b@y.com", "c@z.com", "d@w.com"])
    }

    test("ishow: redaction rules are checked before they are stored") {
        try expect(RedactionRule.row(pattern: "  ", isRegex: false, replacement: "").problem != nil)
        try expect(RedactionRule.row(pattern: "(oops", isRegex: true, replacement: "").problem != nil)
        try expect(RedactionRule.row(pattern: ".*", isRegex: true, replacement: "").problem != nil)
        try expect(RedactionRule.row(pattern: String(repeating: "x", count: 201), isRegex: false, replacement: "").problem != nil)
        let ok = RedactionRule.row(pattern: " Project Falcon ", isRegex: false, replacement: "")
        try assertEqual(ok.row?["pattern"] as? String, "Project Falcon")
        try assertEqual(ok.row?["replacement"] as? String, "[redacted]")
        let rx = RedactionRule.row(pattern: #"\d{4}"#, isRegex: true, replacement: "[n]").row!
        let rule = RedactionRule(rx)!
        try expect(rule.isRegex && rule.replacement == "[n]")
        let o = OutboundRow(["id": "o", "at": 1.0, "app": "ishow", "kind": "draft", "summary": "Gmail: email draft"])!
        try assertEqual(o.kindLabel, "Draft")
    }

    test("ishow: notes split into headings and bullets") {
        let s = noteSections("- Agreed on March.\n- Risk: security review.\n\nDecisions\n- Pilot starts March 3.\n\n"
                             + "Open questions\n- Who signs off?")
        try assertEqual(s.map(\.title), [nil, "Decisions", "Open questions"])
        try assertEqual(s[0].bullets, ["Agreed on March.", "Risk: security review."])
        try assertEqual(s[2].bullets, ["Who signs off?"])
        let d = noteSections("Two calls today and one overdue item.\n\n- Send the quote\n\n3 suggested action items to review.")
        try assertEqual(d.map(\.lines), [["Two calls today and one overdue item."], [], ["3 suggested action items to review."]])
        try assertEqual(d[1].bullets, ["Send the quote"])
    }

    test("ishow: people and meetings summarise themselves") {
        let now = Date().timeIntervalSince1970
        let p = Person(["id": "p", "name": "Alex Kim", "meetings": 3, "last_meeting_at": now, "open_items": 1])!
        try assertEqual(p.initials, "AK")
        try expect(p.summary.hasPrefix("3 meetings · last ") && p.summary.hasSuffix(" · 1 open item"))
        try assertEqual(Person(["id": "q", "name": "Dana", "email": "d@x.example"])!.summary, "d@x.example")
        let m = MeetingRow(["id": "m", "title": "Acme weekly", "app": "Zoom", "started_at": now, "duration": 2580,
                            "attendees": [["name": "Sam", "is_me": true], ["name": "Alex Kim"]],
                            "items": ["suggested": 2, "open": 1], "has_notes": true])!
        try assertEqual(m.attendees, ["Alex Kim"])
        try expect(m.when.hasPrefix("Today ") && m.when.hasSuffix(" · 43 min · Zoom"))
        try assertEqual(m.suggested, 2)
    }

    test("ishow: a coaching scorecard groups WSS areas and flags talk habits") {
        let sc = Scorecard([
            "talk": ["talk_ratio": 0.68, "questions": 6, "open_questions": 2, "longest_monologue_s": 130,
                     "fillers": ["um": 3, "basically": 5], "pace_wpm": 150],
            "wss": [["key": "current_state", "group": "Discovery", "title": "Current State", "covered": true, "evidence": "x"],
                    ["key": "desired_state", "group": "Discovery", "title": "Desired State", "covered": false],
                    ["key": "metrics", "group": "CUP of MEDDPICC", "title": "Metrics", "covered": true, "evidence": "y"]],
            "rubric": (1...7).map { ["key": "k\($0)", "title": "T", "level": 3, "reason": ""] },
            "strengths": ["a"], "try_next": ["b", "c"]])!
        try assertEqual(sc.coverage.map(\.group), ["Discovery", "CUP of MEDDPICC"])
        try assertEqual(sc.coverage.map(\.covered), [1, 1])
        try assertEqual(sc.coverage.map(\.total), [2, 1])
        try assertEqual(sc.fillers.map(\.word), ["basically", "um"])
        try assertEqual(sc.rubricTotal, 21)
        try assertEqual(sc.rubric[0].name, "Average")
        try assertEqual(sc.talkHints.count, 3)                         // talked most, long monologue, closed questions
        try expect(Scorecard(["talk": [String: Any]()]) == nil)
        let plain = Scorecard(["talk": ["questions": 2, "open_questions": 2]])!
        try expect(plain.areas == nil && plain.rubricTotal == nil && plain.talkHints.isEmpty)
        try assertEqual(minutesSeconds(95), "1m 35s")
        try assertEqual(percent(0.456), "46%")
    }
}
