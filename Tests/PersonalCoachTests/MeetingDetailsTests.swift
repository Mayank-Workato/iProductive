import Foundation
import PersonalCoachLib

private func event(_ title: String = "Weekly sync") -> TimelineEvent {
    TimelineEvent(kind: .meeting, sourceApp: "Zoom", title: title, startedAt: Date(timeIntervalSince1970: 1_800_000_000))
}

func runMeetingDetailsTests() {
    print("\n--- Meeting details, attendees and calendar matching ---")

    test("Store: meeting details are saved, and nil fields keep what is stored") {
        let store = try UnifiedStore.inMemory()
        let e = event(); try store.upsert(e)
        let start = Date(timeIntervalSince1970: 1_800_000_000), end = start.addingTimeInterval(1800)
        try store.setMeetingDetails(MeetingDetails(appBundleID: "us.zoom.xos", timeZone: "Asia/Kolkata",
                                                   scheduledStart: start, scheduledEnd: end,
                                                   calendarEventID: "abc@1800000000", location: "https://zoom.us/j/1"),
                                    eventID: e.id)
        try store.setMeetingDetails(MeetingDetails(appBundleID: nil, timeZone: nil), eventID: e.id)   // must not wipe
        let d = try store.meetingDetails(eventID: e.id)
        try assertEqual(d?.appBundleID, "us.zoom.xos")
        try assertEqual(d?.timeZone, "Asia/Kolkata")
        try assertEqual(d?.scheduledStart, start)
        try assertEqual(d?.scheduledEnd, end)
        try assertEqual(d?.location, "https://zoom.us/j/1")
        // Re-mirroring the legacy record (as the app does on every change) keeps the details too.
        var again = e; again.title = "Renamed"; try store.upsert(again)
        try assertEqual(try store.meetingDetails(eventID: e.id)?.calendarEventID, "abc@1800000000")
    }

    test("Store: attendees are stored with role, response and organizer, one person per email") {
        let store = try UnifiedStore.inMemory()
        let a = event("A"), b = event("B")
        try store.upsert(a); try store.upsert(b)
        try store.setAttendees([
            AttendeeInput(name: "Priya Shah", email: "Priya@Acme.com", response: .accepted, isOrganizer: true),
            AttendeeInput(name: "Me", email: "me@workato.com", response: .accepted, isCurrentUser: true),
            AttendeeInput(name: "Daniel", email: nil, role: .optional, response: .tentative),
        ], eventID: a.id)
        let list = try store.attendees(eventID: a.id)
        try assertEqual(list.count, 3)
        try assertEqual(list[0].person.name, "Priya Shah", "organizer first")
        try expect(list[0].isOrganizer && list[0].response == .accepted)
        try assertEqual(list[0].person.email, "priya@acme.com", "emails are stored lower-case")
        try assertEqual(try store.me()?.email, "me@workato.com", "the calendar's current user becomes 'me'")
        try expect(list.contains { $0.person.name == "Daniel" && $0.role == .optional && $0.response == .tentative })

        // Same people in another meeting reuse their rows (email match is case-insensitive; name match without email).
        try store.setAttendees([AttendeeInput(name: "P. Shah", email: "priya@acme.com"), AttendeeInput(name: "Daniel")],
                               eventID: b.id)
        try assertEqual(try store.people().count, 3, "no duplicate people")
        let priya = try store.person(email: "PRIYA@acme.com")!
        try assertEqual(try store.events(attendedBy: priya.id).map(\.title).sorted(), ["A", "B"])
        try assertEqual(priya.name, "Priya Shah", "an existing name is not overwritten by a shorter variant")

        // Replacing the list for an event removes people no longer invited; deleting the event removes its rows.
        try store.setAttendees([AttendeeInput(name: "Daniel")], eventID: b.id)
        try assertEqual(try store.attendees(eventID: b.id).map(\.person.name), ["Daniel"])
        try store.deleteEvent(id: a.id)
        try assertEqual(try store.attendees(eventID: a.id).count, 0)
        try assertEqual(try store.people().count, 3, "people outlive the meetings they attended")
    }

    test("Schema: an existing version-1 database upgrades to version 2 without losing data") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.sqlite").path
        do {   // a database as the previous app version left it
            let db = try SQLiteDatabase(path: path)
            try db.transaction {
                try db.executeScript(Schema.migrations[0].sql)
                try db.setUserVersion(1)
            }
            try db.execute("INSERT INTO event (id, kind, source_app, title, started_at) VALUES ('11111111-1111-1111-1111-111111111111', 'meeting', 'Microsoft Teams', 'Old call', 1700000000)")
        }
        let store = try UnifiedStore(path: path)
        try assertEqual(store.db.userVersion, Schema.latestVersion)
        let old = try store.event(id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!)
        try assertEqual(old?.title, "Old call")
        try assertNil(try store.meetingDetails(eventID: old!.id)?.scheduledStart)
        try store.setAttendees([AttendeeInput(name: "X", email: "x@y.com")], eventID: old!.id)
        try assertEqual(try store.attendees(eventID: old!.id).count, 1)
    }

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func cal(_ title: String, startMin: Double, durMin: Double, url: String? = nil, attendees: [AttendeeInput] = [],
             allDay: Bool = false) -> CalendarMeeting {
        CalendarMeeting(id: title, title: title, start: now.addingTimeInterval(startMin * 60),
                        end: now.addingTimeInterval((startMin + durMin) * 60), isAllDay: allDay, url: url, attendees: attendees)
    }

    test("CalendarMatcher: picks the in-progress meeting whose link matches the call app") {
        let events = [
            cal("Focus time", startMin: -60, durMin: 120),
            cal("Customer call", startMin: -5, durMin: 30, url: "https://acme.zoom.us/j/123", attendees: [AttendeeInput(name: "A")]),
            cal("Standup", startMin: 0, durMin: 15, url: "https://meet.google.com/abc-defg-hij"),
            cal("Holiday", startMin: -600, durMin: 1440, allDay: true),
        ]
        try assertEqual(CalendarMatcher.bestMatch(events, at: now, app: MeetingApp(name: "Zoom", bundleID: "us.zoom.xos"))?.title, "Customer call")
        try assertEqual(CalendarMatcher.bestMatch(events, at: now, app: MeetingApp(name: "Google Meet (Google Chrome)", bundleID: "com.google.Chrome"))?.title, "Standup")
        // Manual recording, no app: any meeting with a link and attendees beats a block of focus time.
        try assertEqual(CalendarMatcher.bestMatch(events, at: now, app: nil)?.title, "Customer call")
    }

    test("CalendarMatcher: joining early works, finished or declined meetings and all-day events don't match") {
        try assertEqual(CalendarMatcher.bestMatch([cal("Soon", startMin: 10, durMin: 30)], at: now, app: nil)?.title, "Soon")
        try assertNil(CalendarMatcher.bestMatch([cal("Later", startMin: 20, durMin: 30)], at: now, app: nil))
        try assertNil(CalendarMatcher.bestMatch([cal("Over", startMin: -60, durMin: 50)], at: now, app: nil))
        try assertNil(CalendarMatcher.bestMatch([cal("Off", startMin: -600, durMin: 1440, allDay: true)], at: now, app: nil))
        let declined = cal("Declined", startMin: -5, durMin: 30,
                           attendees: [AttendeeInput(name: "Me", response: .declined, isCurrentUser: true)])
        try assertNil(CalendarMatcher.bestMatch([declined], at: now, app: nil))
    }

    test("MeetingSummary: one-line description for the window") {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let m = MeetingSummary(title: "Renewal", appName: "Zoom", scheduledStart: start, scheduledEnd: start.addingTimeInterval(1800),
                               attendeeNames: ["Priya", "Daniel", "Sam", "Lee", "Ana"])
        try expect(m.line.hasPrefix("Renewal · Zoom · "), m.line)
        try expect(m.line.hasSuffix("Priya, Daniel, Sam +2"), m.line)
    }
}
