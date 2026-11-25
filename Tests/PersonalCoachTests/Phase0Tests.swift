import Foundation
import PersonalCoachLib

// MARK: - Helpers

private func makeTempDir(_ name: String = "p0") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("PersonalCoachP0-\(name)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func whole(_ secondsAgo: Double) -> Date {
    Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 - secondsAgo))
}

private func makeEvent(_ title: String = "Weekly sync", kind: EventKind = .meeting, startedAt: Date = whole(3600)) -> TimelineEvent {
    TimelineEvent(kind: kind, sourceApp: "Microsoft Teams", title: title, startedAt: startedAt)
}

// MARK: - Logger

func runAppLoggerTests() {
    print("\n=== AppLogger Tests ===")

    test("Logger: filters below minimum level") {
        let sink = MemoryLogSink()
        let log = AppLogger(minimumLevel: .warning, sinks: [sink])
        log.debug(.app, "d"); log.info(.app, "i"); log.warning(.app, "w"); log.error(.app, "e")
        try assertEqual(sink.entries.map(\.message), ["w", "e"])
    }

    test("Logger: message closure is not evaluated when filtered out") {
        let sink = MemoryLogSink()
        let log = AppLogger(minimumLevel: .error, sinks: [sink])
        var evaluated = false
        log.info(.store, { evaluated = true; return "expensive" }())
        try expect(!evaluated, "autoclosure should be skipped below the minimum level")
    }

    test("Logger: entries carry level and category") {
        let sink = MemoryLogSink()
        let log = AppLogger(minimumLevel: .debug, sinks: [sink])
        log.error(.llm, "boom")
        try assertEqual(sink.entries.first?.level, .error)
        try assertEqual(sink.entries.first?.category, .llm)
    }

    test("Logger: memory sink keeps only the newest entries") {
        let sink = MemoryLogSink(capacity: 3)
        let log = AppLogger(minimumLevel: .debug, sinks: [sink])
        for i in 1...5 { log.info(.app, "m\(i)") }
        try assertEqual(sink.entries.map(\.message), ["m3", "m4", "m5"])
    }

    test("Logger: sinks added later receive subsequent entries") {
        let log = AppLogger(minimumLevel: .debug)
        let sink = MemoryLogSink()
        log.info(.app, "before")
        log.addSink(sink)
        log.info(.app, "after")
        try assertEqual(sink.entries.map(\.message), ["after"])
    }

    test("Logger: shared instance exists and can log without crashing") {
        AppLogger.shared.debug(.app, "phase0 smoke test")
        try expect(true)
    }
}

// MARK: - EventBus

func runEventBusTests() async {
    print("\n=== EventBus Tests ===")

    test("EventBus: delivers events to every subscriber in order") {
        let bus = EventBus()
        var a: [AppEvent] = [], b: [AppEvent] = []
        bus.subscribe { a.append($0) }
        bus.subscribe { b.append($0) }
        bus.publish(.meetingDetected(app: "Teams", title: "x"))
        bus.publish(.meetingEnded(app: "Teams", duration: 5))
        try assertEqual(a.count, 2)
        try assertEqual(a, b)
        try assertEqual(a.first, .meetingDetected(app: "Teams", title: "x"))
    }

    test("EventBus: cancel stops delivery and is idempotent") {
        let bus = EventBus()
        var count = 0
        let sub = bus.subscribe { _ in count += 1 }
        bus.publish(.actionItemsChanged(eventID: nil))
        sub.cancel()
        sub.cancel()
        bus.publish(.actionItemsChanged(eventID: nil))
        try assertEqual(count, 1)
        try assertEqual(bus.subscriberCount, 0)
    }

    test("EventBus: publishing with no subscribers is a no-op") {
        EventBus().publish(.failure(category: .app, message: "nobody listening"))
        try expect(true)
    }

    test("EventBus: a handler may cancel itself during delivery") {
        let bus = EventBus()
        var count = 0
        var sub: EventSubscription?
        sub = bus.subscribe { _ in count += 1; sub?.cancel() }
        bus.publish(.actionItemsChanged(eventID: nil))
        bus.publish(.actionItemsChanged(eventID: nil))
        try assertEqual(count, 1)
    }

    test("EventBus: queue subscribers receive events on that queue") {
        let bus = EventBus()
        let queue = DispatchQueue(label: "p0.test.queue")
        let done = DispatchSemaphore(value: 0)
        var onQueue = false
        bus.subscribe(on: queue) { _ in
            dispatchPrecondition(condition: .onQueue(queue))
            onQueue = true
            done.signal()
        }
        bus.publish(.actionItemsChanged(eventID: nil))
        try expect(done.wait(timeout: .now() + 2) == .success, "handler never ran")
        try expect(onQueue)
    }

    test("EventBus: concurrent publish from many threads loses nothing") {
        let bus = EventBus()
        let lock = NSLock()
        var count = 0
        bus.subscribe { _ in lock.lock(); count += 1; lock.unlock() }
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            bus.publish(.actionItemsChanged(eventID: nil))
        }
        try assertEqual(count, 200)
    }

    test("EventBus: transcriptSegment event carries the segment") {
        let seg = StoredSegment(eventID: UUID(), startTime: 1, endTime: 2, text: "hello", speaker: "You", isFinal: false)
        let bus = EventBus()
        var got: AppEvent?
        bus.subscribe { got = $0 }
        bus.publish(.transcriptSegment(seg))
        try assertEqual(got, .transcriptSegment(seg))
    }

    await testAsync("EventBus: stream yields events and unsubscribes when finished") {
        let bus = EventBus()

        // AsyncStream releases its subscription when the stream value is released, so the
        // stream is created and consumed inside one scope, as callers normally do.
        func consume() async -> [String] {
            let stream = bus.stream()
            bus.publish(.meetingDetected(app: "A", title: "1"))
            bus.publish(.meetingDetected(app: "A", title: "2"))
            var titles: [String] = []
            for await event in stream {
                if case .meetingDetected(_, let t) = event { titles.append(t) }
                if titles.count == 2 { break }
            }
            return titles
        }

        try assertEqual(await consume(), ["1", "2"])
        try expect(bus.subscriberCount == 0, "stream should unsubscribe once it goes out of scope")
    }
}

// MARK: - SQLite wrapper

func runSQLiteDatabaseTests() {
    print("\n=== SQLiteDatabase Tests ===")

    test("SQLite: opens an in-memory database") {
        _ = try SQLiteDatabase(path: ":memory:")
        try expect(true)
    }

    test("SQLite: round-trips every value type") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE t (i INTEGER, d REAL, s TEXT, n TEXT)")
        try db.execute("INSERT INTO t VALUES (?, ?, ?, ?)", [.int(42), .double(1.5), .text("héllo ✓"), .null])
        let row = try db.query("SELECT * FROM t").first
        try assertEqual(row?.int("i"), 42)
        try assertEqual(row?.double("d"), 1.5)
        try assertEqual(row?.string("s"), "héllo ✓")
        try assertNil(row?.string("n"))
    }

    test("SQLite: bound parameters neutralize SQL injection text") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE t (s TEXT)")
        let evil = "x'); DROP TABLE t; --"
        try db.execute("INSERT INTO t VALUES (?)", [.text(evil)])
        try assertEqual(try db.query("SELECT s FROM t").first?.string("s"), evil)
    }

    test("SQLite: invalid SQL throws prepare error") {
        let db = try SQLiteDatabase(path: ":memory:")
        do { try db.execute("SELEKT nonsense"); throw TestError("expected throw") }
        catch SQLiteError.prepare { /* expected */ }
    }

    test("SQLite: constraint violation throws step error") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)")
        try db.execute("INSERT INTO t VALUES (1)")
        do { try db.execute("INSERT INTO t VALUES (1)"); throw TestError("expected throw") }
        catch SQLiteError.step { /* expected */ }
    }

    test("SQLite: transaction commits on success") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE t (id INTEGER)")
        try db.transaction {
            try db.execute("INSERT INTO t VALUES (1)")
            try db.execute("INSERT INTO t VALUES (2)")
        }
        try assertEqual(try db.query("SELECT COUNT(*) AS n FROM t").first?.int("n"), 2)
    }

    test("SQLite: transaction rolls back on error") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)")
        do {
            try db.transaction {
                try db.execute("INSERT INTO t VALUES (1)")
                try db.execute("INSERT INTO t VALUES (1)")
            }
            throw TestError("expected throw")
        } catch SQLiteError.step { /* expected */ }
        try assertEqual(try db.query("SELECT COUNT(*) AS n FROM t").first?.int("n"), 0)
    }

    test("SQLite: nested transaction joins the outer one and rolls back with it") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE t (id INTEGER)")
        struct Boom: Error {}
        do {
            try db.transaction {
                try db.execute("INSERT INTO t VALUES (1)")
                try db.transaction { try db.execute("INSERT INTO t VALUES (2)") }
                throw Boom()
            }
        } catch is Boom { /* expected */ }
        try assertEqual(try db.query("SELECT COUNT(*) AS n FROM t").first?.int("n"), 0)
    }

    test("SQLite: foreign keys are enforced") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE p (id INTEGER PRIMARY KEY)")
        try db.execute("CREATE TABLE c (pid INTEGER REFERENCES p(id))")
        do { try db.execute("INSERT INTO c VALUES (99)"); throw TestError("expected throw") }
        catch SQLiteError.step { /* expected */ }
    }

    test("SQLite: user_version round-trips") {
        let db = try SQLiteDatabase(path: ":memory:")
        try assertEqual(db.userVersion, 0)
        try db.setUserVersion(7)
        try assertEqual(db.userVersion, 7)
    }

    test("SQLite: file database persists across connections (WAL)") {
        let dir = makeTempDir("sqlite")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("t.sqlite").path
        do {
            let db = try SQLiteDatabase(path: path)
            try db.execute("CREATE TABLE t (s TEXT)")
            try db.execute("INSERT INTO t VALUES ('kept')")
        }
        let reopened = try SQLiteDatabase(path: path)
        try assertEqual(try reopened.query("SELECT s FROM t").first?.string("s"), "kept")
    }

    test("SQLite: concurrent writers do not corrupt data") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE t (id INTEGER)")
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            try? db.execute("INSERT INTO t VALUES (?)", [.int(Int64(i))])
        }
        try assertEqual(try db.query("SELECT COUNT(*) AS n FROM t").first?.int("n"), 100)
    }
}

// MARK: - Schema

func runSchemaTests() {
    print("\n=== Schema Tests ===")

    test("Schema: migration versions are strictly increasing from 1") {
        let versions = Schema.migrations.map(\.version)
        try expect(versions.first == 1)
        try expect(zip(versions, versions.dropFirst()).allSatisfy { $0 < $1 })
    }

    test("Schema: fresh database migrates to the latest version") {
        let store = try UnifiedStore.inMemory()
        try assertEqual(store.db.userVersion, Schema.latestVersion)
    }

    test("Schema: all expected tables, indexes and FTS tables exist") {
        let store = try UnifiedStore.inMemory()
        let names = Set(try store.db.query("SELECT name FROM sqlite_master").compactMap { $0.string("name") })
        for table in ["meta", "person", "event", "transcript_segment", "message", "action_item",
                      "coaching_note", "segment_fts", "message_fts"] {
            try expect(names.contains(table), "missing \(table)")
        }
    }

    test("Schema: migrating twice is a no-op") {
        let store = try UnifiedStore.inMemory()
        try SchemaMigrator.migrate(store.db)
        try assertEqual(store.db.userVersion, Schema.latestVersion)
    }

    test("Schema: refuses a database written by a newer app version") {
        let db = try SQLiteDatabase(path: ":memory:")
        try db.setUserVersion(Schema.latestVersion + 1)
        do { try SchemaMigrator.migrate(db); throw TestError("expected throw") }
        catch SQLiteError.migration { /* expected */ }
    }

    test("Schema: reopening an existing file keeps its data") {
        let dir = makeTempDir("schema")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("pc.sqlite").path
        let event = makeEvent()
        do { try UnifiedStore(path: path).upsert(event) }
        let reopened = try UnifiedStore(path: path)
        try assertEqual(try reopened.event(id: event.id)?.title, event.title)
    }
}

// MARK: - UnifiedStore

func runUnifiedStoreTests() {
    print("\n=== UnifiedStore Tests ===")

    test("Store: event round-trips every field") {
        let store = try UnifiedStore.inMemory()
        let e = TimelineEvent(kind: .meeting, sourceApp: "Zoom", title: "Design review",
                              startedAt: whole(600), endedAt: whole(300), duration: 300,
                              folderPath: "/tmp/x", recordingFile: "recording.mp4",
                              transcriptFile: "transcript.txt", summaryFile: "summary.md",
                              processingState: .completed, externalID: "cal-1", metadataJSON: "{\"a\":1}")
        try store.upsert(e)
        try assertEqual(try store.event(id: e.id), e)
    }

    test("Store: upserting an event again updates it instead of duplicating") {
        let store = try UnifiedStore.inMemory()
        var e = makeEvent()
        try store.upsert(e)
        e.title = "Renamed"
        e.processingState = .transcribed
        try store.upsert(e)
        try assertEqual(try store.eventCount(), 1)
        try assertEqual(try store.event(id: e.id)?.title, "Renamed")
        try assertEqual(try store.event(id: e.id)?.processingState, .transcribed)
    }

    test("Store: missing event returns nil") {
        try assertNil(try UnifiedStore.inMemory().event(id: UUID()))
    }

    test("Store: events are newest first and filterable by kind") {
        let store = try UnifiedStore.inMemory()
        let old = makeEvent("old", startedAt: whole(7200))
        let new = makeEvent("new", startedAt: whole(60))
        let dictation = makeEvent("note", kind: .dictation, startedAt: whole(30))
        for e in [old, new, dictation] { try store.upsert(e) }
        try assertEqual(try store.events().map(\.title), ["note", "new", "old"])
        try assertEqual(try store.events(kind: .meeting).map(\.title), ["new", "old"])
        try assertEqual(try store.events(limit: 1).count, 1)
    }

    test("Store: external ids are unique per kind") {
        let store = try UnifiedStore.inMemory()
        var a = makeEvent("a"); a.externalID = "x"
        var b = makeEvent("b"); b.externalID = "x"
        try store.upsert(a)
        do { try store.upsert(b); throw TestError("expected throw") }
        catch SQLiteError.step { /* expected */ }
        var c = makeEvent("c", kind: .email); c.externalID = "x"
        try store.upsert(c)
        try assertEqual(try store.eventCount(), 2)
    }

    test("Store: deleting an event cascades to segments and coaching notes") {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent()
        try store.upsert(e)
        try store.upsert(segments: [StoredSegment(eventID: e.id, startTime: 0, endTime: 1, text: "kickoff")])
        try store.add(CoachingNote(eventID: e.id, category: "pace", text: "slow down"))
        try store.deleteEvent(id: e.id)
        try assertEqual(try store.segmentCount(eventID: e.id), 0)
        try assertEqual(try store.coachingNotes(eventID: e.id).count, 0)
        try assertEqual(try store.search("kickoff").count, 0, "FTS index should be cleaned up too")
    }

    test("Store: deleting an event keeps its action items but clears the link") {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent()
        try store.upsert(e)
        let item = ActionItem(text: "Send deck", sourceKind: .event, sourceEventID: e.id)
        try store.upsert(item)
        try store.deleteEvent(id: e.id)
        let items = try store.actionItems()
        try assertEqual(items.count, 1)
        try assertNil(items.first?.sourceEventID)
    }

    test("Store: segment for a missing event is rejected") {
        let store = try UnifiedStore.inMemory()
        do {
            try store.upsert(segments: [StoredSegment(eventID: UUID(), startTime: 0, endTime: 1, text: "orphan")])
            throw TestError("expected throw")
        } catch SQLiteError.step { /* expected */ }
    }

    test("Store: segments come back ordered by start time") {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent(); try store.upsert(e)
        try store.upsert(segments: [
            StoredSegment(eventID: e.id, startTime: 20, endTime: 25, text: "third"),
            StoredSegment(eventID: e.id, startTime: 0, endTime: 5, text: "first"),
            StoredSegment(eventID: e.id, startTime: 10, endTime: 15, text: "second"),
        ])
        try assertEqual(try store.segments(eventID: e.id).map(\.text), ["first", "second", "third"])
    }

    test("Store: a partial segment is revised in place to its final text") {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent(); try store.upsert(e)
        var seg = StoredSegment(eventID: e.id, startTime: 0, endTime: 2, text: "ship the", speaker: "You", isFinal: false)
        try store.upsert(segments: [seg])
        seg.text = "ship the proposal friday"
        seg.endTime = 4
        seg.isFinal = true
        try store.upsert(segments: [seg])
        let stored = try store.segments(eventID: e.id)
        try assertEqual(stored.count, 1)
        try assertEqual(stored.first?.text, "ship the proposal friday")
        try expect(stored.first?.isFinal == true)
        try assertEqual(stored.first?.speaker, "You")
    }

    test("Store: segment batch is atomic") {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent(); try store.upsert(e)
        let good = StoredSegment(eventID: e.id, startTime: 0, endTime: 1, text: "good")
        let bad = StoredSegment(eventID: UUID(), startTime: 0, endTime: 1, text: "bad")
        _ = try? store.upsert(segments: [good, bad])
        try assertEqual(try store.segmentCount(eventID: e.id), 0)
    }

    test("Store: people round-trip, lookup by email and slack id, and me()") {
        let store = try UnifiedStore.inMemory()
        let me = Person(name: "Mayank", email: "Me@Example.com", isMe: true)
        let other = Person(name: "Priya", slackID: "U123")
        try store.upsert(me); try store.upsert(other)
        try assertEqual(try store.me()?.id, me.id)
        try assertEqual(try store.person(email: "me@example.com")?.id, me.id, "email lookup is case-insensitive")
        try assertEqual(try store.person(slackID: "U123")?.id, other.id)
        try assertEqual(try store.people().map(\.name), ["Mayank", "Priya"])
    }

    test("Store: duplicate email is rejected") {
        let store = try UnifiedStore.inMemory()
        try store.upsert(Person(name: "A", email: "a@x.com"))
        do { try store.upsert(Person(name: "B", email: "A@x.com")); throw TestError("expected throw") }
        catch SQLiteError.step { /* expected */ }
    }

    test("Store: no me() until one is set") {
        try assertNil(try UnifiedStore.inMemory().me())
    }

    test("Store: re-ingesting the same message updates it and returns the original id") {
        let store = try UnifiedStore.inMemory()
        let first = StoredMessage(source: .slack, externalID: "1700.1", threadID: "t1", senderName: "Priya",
                                  body: "I will send the SOW", sentAt: whole(100))
        let id1 = try store.upsert(first)
        let edited = StoredMessage(source: .slack, externalID: "1700.1", threadID: "t1", senderName: "Priya",
                                   body: "I will send the SOW tomorrow", sentAt: whole(100))
        let id2 = try store.upsert(edited)
        try assertEqual(id1, first.id)
        try assertEqual(id2, id1)
        let all = try store.messages()
        try assertEqual(all.count, 1)
        try assertEqual(all.first?.body, "I will send the SOW tomorrow")
    }

    test("Store: same external id on different sources are separate messages") {
        let store = try UnifiedStore.inMemory()
        try store.upsert(StoredMessage(source: .slack, externalID: "1", body: "s", sentAt: whole(10)))
        try store.upsert(StoredMessage(source: .email, externalID: "1", subject: "e", body: "e", sentAt: whole(5)))
        try assertEqual(try store.messages().count, 2)
        try assertEqual(try store.messages(source: .email).count, 1)
    }

    test("Store: action items filter by status and event, and status updates persist") {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent(); try store.upsert(e)
        let a = ActionItem(text: "A", direction: .mine, sourceKind: .event, sourceEventID: e.id, sourceTimestamp: 42)
        let b = ActionItem(text: "B", direction: .theirs)
        try store.upsert(a); try store.upsert(b)
        try assertEqual(try store.actionItems(status: .open).count, 2)
        try assertEqual(try store.actionItems(eventID: e.id).map(\.text), ["A"])
        try store.setStatus(.done, forActionItem: a.id)
        try assertEqual(try store.actionItems(status: .done).map(\.text), ["A"])
        try assertEqual(try store.actionItems(status: .open).map(\.text), ["B"])
        let loaded = try store.actionItems(eventID: e.id).first
        try assertEqual(loaded?.sourceTimestamp, 42)
        try assertEqual(loaded?.direction, .mine)
    }

    test("Store: action item round-trips owner, due date, confidence and dedupe key") {
        let store = try UnifiedStore.inMemory()
        let owner = Person(name: "Priya"); try store.upsert(owner)
        let due = whole(-86_400)
        let item = ActionItem(text: "Send SOW", ownerPersonID: owner.id, ownerName: "Priya", direction: .theirs,
                              dueDate: due, confidence: 0.72, sourceKind: .message, dedupeKey: "send-sow",
                              createdAt: whole(50), updatedAt: whole(40))
        try store.upsert(item)
        try assertEqual(try store.actionItems().first, item)
    }

    test("Store: coaching notes round-trip in creation order") {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent(); try store.upsert(e)
        try store.add(CoachingNote(eventID: e.id, category: "talk-ratio", text: "62% you", metricJSON: "{\"you\":0.62}", createdAt: whole(20)))
        try store.add(CoachingNote(eventID: e.id, category: "fillers", text: "12 ums", createdAt: whole(10)))
        let notes = try store.coachingNotes(eventID: e.id)
        try assertEqual(notes.map(\.category), ["talk-ratio", "fillers"])
        try assertEqual(notes.first?.metricJSON, "{\"you\":0.62}")
    }

    test("Store: meta key/value upsert") {
        let store = try UnifiedStore.inMemory()
        try assertNil(try store.metaValue("k"))
        try store.setMeta("k", "1"); try store.setMeta("k", "2")
        try assertEqual(try store.metaValue("k"), "2")
    }

    test("Store: TimelineEvent maps from a legacy MeetingRecord") {
        let record = MeetingRecord(meetingApp: "Microsoft Teams", meetingTitle: "QBR", startDate: whole(500),
                                   endDate: whole(100), duration: 400, transcriptFileName: "transcript.txt",
                                   folderPath: "/tmp/qbr", processingState: .completed)
        let e = TimelineEvent(meetingRecord: record)
        try assertEqual(e.id, record.id)
        try assertEqual(e.kind, .meeting)
        try assertEqual(e.title, "QBR")
        try assertEqual(e.processingState, .completed)
        try assertEqual(e.folderPath, "/tmp/qbr")
        try assertEqual(e.transcriptFile, "transcript.txt")
    }
}

// MARK: - Search

func runStoreSearchTests() {
    print("\n=== Store Search Tests ===")

    func seeded() throws -> (UnifiedStore, TimelineEvent) {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent("Pricing call", startedAt: whole(1000))
        try store.upsert(e)
        try store.upsert(segments: [
            StoredSegment(eventID: e.id, startTime: 5, endTime: 9, text: "We agreed the renewal discount is ten percent"),
            StoredSegment(eventID: e.id, startTime: 30, endTime: 35, text: "I will send the revised proposal on Friday"),
        ])
        try store.upsert(StoredMessage(source: .email, externalID: "m1", subject: "Renewal paperwork",
                                       body: "Attached is the renewal order form", sentAt: whole(500)))
        return (store, e)
    }

    test("Search: finds transcript segments and returns the event id") {
        let (store, e) = try seeded()
        let hits = try store.search("proposal")
        try assertEqual(hits.count, 1)
        try assertEqual(hits.first?.kind, .segment)
        try assertEqual(hits.first?.eventID, e.id)
        try expect(hits.first?.snippet.contains("[proposal]") == true, "snippet should highlight the match")
    }

    test("Search: searches messages too, newest hit first across sources") {
        let (store, _) = try seeded()
        let hits = try store.search("renewal")
        try assertEqual(hits.count, 2)
        try assertEqual(hits.map(\.kind), [.message, .segment])
    }

    test("Search: all words must match") {
        let (store, _) = try seeded()
        try assertEqual(try store.search("renewal discount").count, 1)
        try assertEqual(try store.search("renewal banana").count, 0)
    }

    test("Search: FTS operators and punctuation in user input do not cause errors") {
        let (store, _) = try seeded()
        for q in ["renewal AND", "\"unbalanced", "NEAR(", "pro*", "a:b", "'; DROP TABLE event; --", "(((", "-"] {
            _ = try store.search(q)
        }
        try assertEqual(try store.eventCount(), 1)
        // Stray punctuation around a real word must find the same results as the word alone.
        let plain = try store.search("renewal").count
        try expect(plain > 0)
        for q in ["renewal\"", "(renewal", "renewal:", "\"renewal\""] {
            try assertEqual(try store.search(q).count, plain, "query \(q) should match like 'renewal'")
        }
    }

    test("Search: empty or whitespace query returns nothing") {
        let (store, _) = try seeded()
        try assertEqual(try store.search("").count, 0)
        try assertEqual(try store.search("   \n ").count, 0)
    }

    test("Search: revised segment text replaces the old text in the index") {
        let store = try UnifiedStore.inMemory()
        let e = makeEvent(); try store.upsert(e)
        var seg = StoredSegment(eventID: e.id, startTime: 0, endTime: 2, text: "budget review", isFinal: false)
        try store.upsert(segments: [seg])
        seg.text = "pipeline review"
        try store.upsert(segments: [seg])
        try assertEqual(try store.search("budget").count, 0)
        try assertEqual(try store.search("pipeline").count, 1)
    }

    test("Search: edited message is re-indexed") {
        let store = try UnifiedStore.inMemory()
        try store.upsert(StoredMessage(source: .slack, externalID: "1", body: "lunch at noon", sentAt: whole(10)))
        try store.upsert(StoredMessage(source: .slack, externalID: "1", body: "dinner at seven", sentAt: whole(10)))
        try assertEqual(try store.search("lunch").count, 0)
        try assertEqual(try store.search("dinner").count, 1)
    }

    test("Search: respects the limit") {
        let store = try UnifiedStore.inMemory()
        for i in 0..<10 {
            try store.upsert(StoredMessage(source: .slack, externalID: "\(i)", body: "ping \(i)", sentAt: whole(Double(i))))
        }
        try assertEqual(try store.search("ping", limit: 3).count, 3)
    }

    test("Search: ftsQuery quotes words and drops stray quotes") {
        try assertEqual(UnifiedStore.ftsQuery("hello world"), "\"hello\" \"world\"")
        try assertEqual(UnifiedStore.ftsQuery("say \"hi\""), "\"say\" \"hi\"")
        try assertNil(UnifiedStore.ftsQuery("\"\""))
    }
}

// MARK: - Legacy migration

func runLegacyHistoryMigratorTests() {
    print("\n=== LegacyHistoryMigrator Tests ===")

    struct Fixture {
        let root: URL
        let json: URL
        let records: [MeetingRecord]
    }

    func makeFixture(withTranscript: Bool = true) throws -> Fixture {
        let root = makeTempDir("legacy")
        var records: [MeetingRecord] = []
        for i in 0..<2 {
            let folder = root.appendingPathComponent("meeting\(i)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if withTranscript && i == 0 {
                let segs = [TranscriptSegment(startTime: 0, endTime: 4, text: "hello from the old app"),
                            TranscriptSegment(startTime: 4, endTime: 9, text: "second line")]
                try JSONEncoder().encode(segs).write(to: folder.appendingPathComponent("transcript.json"))
            }
            records.append(MeetingRecord(meetingApp: "Microsoft Teams", meetingTitle: "Legacy \(i)",
                                         startDate: whole(Double(10_000 * (i + 1))),
                                         endDate: whole(Double(10_000 * (i + 1) - 60)), duration: 60,
                                         folderPath: folder.path, processingState: .completed))
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = root.appendingPathComponent("recordings.json")
        try encoder.encode(records).write(to: json)
        return Fixture(root: root, json: json, records: records)
    }

    test("Migrator: imports legacy events with their original ids and fields") {
        let fx = try makeFixture(); defer { try? FileManager.default.removeItem(at: fx.root) }
        let store = try UnifiedStore.inMemory()
        let report = LegacyHistoryMigrator(store: store, sources: [fx.json], logger: AppLogger()).migrate()
        try assertEqual(report.eventsImported, 2)
        try assertEqual(report.errors.count, 0)
        for record in fx.records {
            let e = try store.event(id: record.id)
            try assertEqual(e?.title, record.meetingTitle)
            try assertEqual(e?.startedAt, record.startDate)
            try assertEqual(e?.folderPath, record.folderPath)
            try assertEqual(e?.processingState, .completed)
        }
    }

    test("Migrator: imports transcript.json segments and makes them searchable") {
        let fx = try makeFixture(); defer { try? FileManager.default.removeItem(at: fx.root) }
        let store = try UnifiedStore.inMemory()
        let report = LegacyHistoryMigrator(store: store, sources: [fx.json], logger: AppLogger()).migrate()
        try assertEqual(report.segmentsImported, 2)
        try assertEqual(try store.segments(eventID: fx.records[0].id).map(\.text), ["hello from the old app", "second line"])
        try assertEqual(try store.segmentCount(eventID: fx.records[1].id), 0)
        try assertEqual(try store.search("old app").count, 1)
    }

    test("Migrator: runs once per source, so re-runs are skipped") {
        let fx = try makeFixture(); defer { try? FileManager.default.removeItem(at: fx.root) }
        let store = try UnifiedStore.inMemory()
        let migrator = LegacyHistoryMigrator(store: store, sources: [fx.json], logger: AppLogger())
        _ = migrator.migrate()
        let second = migrator.migrate()
        try assertEqual(second.sourcesSkipped, 1)
        try assertEqual(second.eventsImported, 0)
        try assertEqual(try store.eventCount(), 2)
    }

    test("Migrator: a meeting deleted after import is not resurrected by a re-run") {
        let fx = try makeFixture(); defer { try? FileManager.default.removeItem(at: fx.root) }
        let store = try UnifiedStore.inMemory()
        let migrator = LegacyHistoryMigrator(store: store, sources: [fx.json], logger: AppLogger())
        _ = migrator.migrate()
        try store.deleteEvent(id: fx.records[0].id)
        _ = migrator.migrate()
        try assertNil(try store.event(id: fx.records[0].id))
    }

    test("Migrator: leaves the legacy files untouched") {
        let fx = try makeFixture(); defer { try? FileManager.default.removeItem(at: fx.root) }
        let before = try Data(contentsOf: fx.json)
        let store = try UnifiedStore.inMemory()
        _ = LegacyHistoryMigrator(store: store, sources: [fx.json], logger: AppLogger()).migrate()
        try expect(try Data(contentsOf: fx.json) == before, "recordings.json must not be modified")
        try expect(FileManager.default.fileExists(atPath: fx.records[0].folderPath))
    }

    test("Migrator: missing sources are ignored") {
        let store = try UnifiedStore.inMemory()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString).json")
        let report = LegacyHistoryMigrator(store: store, sources: [missing], logger: AppLogger()).migrate()
        try assertEqual(report.sourcesFound, 0)
        try assertEqual(try store.eventCount(), 0)
    }

    test("Migrator: corrupt JSON is reported and not marked done, so a fixed file can retry") {
        let root = makeTempDir("corrupt"); defer { try? FileManager.default.removeItem(at: root) }
        let json = root.appendingPathComponent("recordings.json")
        try Data("{ not json".utf8).write(to: json)
        let store = try UnifiedStore.inMemory()
        let migrator = LegacyHistoryMigrator(store: store, sources: [json], logger: AppLogger())
        let first = migrator.migrate()
        try assertEqual(first.errors.count, 1)
        try assertEqual(first.eventsImported, 0)

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Fixed", startDate: whole(100), folderPath: root.path)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([record]).write(to: json)
        let second = migrator.migrate()
        try assertEqual(second.eventsImported, 1)
        try assertEqual(second.errors.count, 0)
    }

    test("Migrator: a bad transcript.json does not block importing the event") {
        let root = makeTempDir("badtranscript"); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("m"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: folder.appendingPathComponent("transcript.json"))
        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Odd", startDate: whole(100), folderPath: folder.path)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let json = root.appendingPathComponent("recordings.json")
        try encoder.encode([record]).write(to: json)
        let store = try UnifiedStore.inMemory()
        let report = LegacyHistoryMigrator(store: store, sources: [json], logger: AppLogger()).migrate()
        try assertEqual(report.eventsImported, 1)
        try assertEqual(report.segmentsImported, 0)
    }

    test("Migrator: two sources with the same meeting id import it once") {
        let fx = try makeFixture(); defer { try? FileManager.default.removeItem(at: fx.root) }
        let copy = fx.root.appendingPathComponent("copy.json")
        try FileManager.default.copyItem(at: fx.json, to: copy)
        let store = try UnifiedStore.inMemory()
        let report = LegacyHistoryMigrator(store: store, sources: [fx.json, copy], logger: AppLogger()).migrate()
        try assertEqual(report.sourcesFound, 2)
        try assertEqual(try store.eventCount(), 2)
    }

    test("Migrator: an empty history imports cleanly") {
        let root = makeTempDir("empty"); defer { try? FileManager.default.removeItem(at: root) }
        let json = root.appendingPathComponent("recordings.json")
        try Data("[]".utf8).write(to: json)
        let store = try UnifiedStore.inMemory()
        let report = LegacyHistoryMigrator(store: store, sources: [json], logger: AppLogger()).migrate()
        try assertEqual(report.errors.count, 0)
        try assertEqual(report.eventsImported, 0)
    }

    test("Migrator: default sources cover the PersonalCoach and MeetingCapture folders") {
        let paths = LegacyHistoryMigrator.defaultSources().map(\.path)
        try expect(paths.contains { $0.hasSuffix("PersonalCoach/recordings.json") })
        try expect(paths.contains { $0.hasSuffix("MeetingCapture/recordings.json") })
    }
}
