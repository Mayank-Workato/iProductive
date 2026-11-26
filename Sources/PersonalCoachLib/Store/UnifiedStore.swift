import Foundation

/// Single SQLite-backed store for events, transcripts, messages, people,
/// action items and coaching notes.
public final class UnifiedStore {
    public let db: SQLiteDatabase

    public init(path: String) throws {
        db = try SQLiteDatabase(path: path)
        try SchemaMigrator.migrate(db)
    }

    public static func inMemory() throws -> UnifiedStore {
        try UnifiedStore(path: ":memory:")
    }

    public static func defaultURL(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("PersonalCoach")
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("personalcoach.sqlite")
    }

    // MARK: - Meta

    public func metaValue(_ key: String) throws -> String? {
        try db.query("SELECT value FROM meta WHERE key = ?", [.text(key)]).first?.string("value")
    }

    public func setMeta(_ key: String, _ value: String) throws {
        try db.execute(
            "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [.text(key), .text(value)]
        )
    }

    // MARK: - Events

    public func upsert(_ e: TimelineEvent) throws {
        try db.execute("""
            INSERT INTO event (id, kind, source_app, title, started_at, ended_at, duration, folder_path,
                               recording_file, transcript_file, summary_file, processing_state,
                               external_id, metadata_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                kind = excluded.kind, source_app = excluded.source_app, title = excluded.title,
                started_at = excluded.started_at, ended_at = excluded.ended_at,
                duration = excluded.duration, folder_path = excluded.folder_path,
                recording_file = excluded.recording_file, transcript_file = excluded.transcript_file,
                summary_file = excluded.summary_file, processing_state = excluded.processing_state,
                external_id = excluded.external_id, metadata_json = excluded.metadata_json
            """, [
                .text(e.id.uuidString), .text(e.kind.rawValue), .text(e.sourceApp), .text(e.title),
                .double(e.startedAt.timeIntervalSince1970), SQLValue(e.endedAt), SQLValue(e.duration),
                SQLValue(e.folderPath), SQLValue(e.recordingFile), SQLValue(e.transcriptFile),
                SQLValue(e.summaryFile), SQLValue(e.processingState?.rawValue),
                SQLValue(e.externalID), SQLValue(e.metadataJSON)
            ])
    }

    public func event(id: UUID) throws -> TimelineEvent? {
        try db.query("SELECT * FROM event WHERE id = ?", [.text(id.uuidString)]).first.flatMap(Self.event(from:))
    }

    public func events(kind: EventKind? = nil, limit: Int = 100) throws -> [TimelineEvent] {
        let rows: [SQLRow]
        if let kind {
            rows = try db.query("SELECT * FROM event WHERE kind = ? ORDER BY started_at DESC LIMIT ?",
                                [.text(kind.rawValue), .int(Int64(limit))])
        } else {
            rows = try db.query("SELECT * FROM event ORDER BY started_at DESC LIMIT ?", [.int(Int64(limit))])
        }
        return rows.compactMap(Self.event(from:))
    }

    /// Deletes an event and, by cascade, its transcript segments and coaching notes.
    public func deleteEvent(id: UUID) throws {
        try db.execute("DELETE FROM event WHERE id = ?", [.text(id.uuidString)])
    }

    public func eventCount() throws -> Int {
        Int(try db.query("SELECT COUNT(*) AS n FROM event").first?.int("n") ?? 0)
    }

    private static func event(from r: SQLRow) -> TimelineEvent? {
        guard let id = r.uuid("id"), let kindRaw = r.string("kind"), let kind = EventKind(rawValue: kindRaw),
              let app = r.string("source_app"), let title = r.string("title"),
              let started = r.date("started_at") else { return nil }
        return TimelineEvent(
            id: id, kind: kind, sourceApp: app, title: title, startedAt: started,
            endedAt: r.date("ended_at"), duration: r.double("duration"),
            folderPath: r.string("folder_path"), recordingFile: r.string("recording_file"),
            transcriptFile: r.string("transcript_file"), summaryFile: r.string("summary_file"),
            processingState: r.string("processing_state").flatMap(ProcessingState.init(rawValue:)),
            externalID: r.string("external_id"), metadataJSON: r.string("metadata_json")
        )
    }

    // MARK: - Meeting details and attendees

    /// Sets an event's meeting details. A nil field leaves the stored value unchanged.
    public func setMeetingDetails(_ d: MeetingDetails, eventID: UUID) throws {
        try db.execute("""
            UPDATE event SET
                app_bundle_id = COALESCE(?, app_bundle_id), time_zone = COALESCE(?, time_zone),
                scheduled_start = COALESCE(?, scheduled_start), scheduled_end = COALESCE(?, scheduled_end),
                calendar_event_id = COALESCE(?, calendar_event_id), location = COALESCE(?, location)
            WHERE id = ?
            """, [SQLValue(d.appBundleID), SQLValue(d.timeZone),
                  SQLValue(d.scheduledStart?.timeIntervalSince1970), SQLValue(d.scheduledEnd?.timeIntervalSince1970),
                  SQLValue(d.calendarEventID), SQLValue(d.location), .text(eventID.uuidString)])
    }

    public func meetingDetails(eventID: UUID) throws -> MeetingDetails? {
        guard let r = try db.query("SELECT * FROM event WHERE id = ?", [.text(eventID.uuidString)]).first else { return nil }
        return MeetingDetails(appBundleID: r.string("app_bundle_id"), timeZone: r.string("time_zone"),
                              scheduledStart: r.date("scheduled_start"), scheduledEnd: r.date("scheduled_end"),
                              calendarEventID: r.string("calendar_event_id"), location: r.string("location"))
    }

    /// Replaces the attendees an event has from `source`. People are matched by email (case-insensitive), or by
    /// name when there is no email, so the same person is one row across all their meetings.
    @discardableResult
    public func setAttendees(_ inputs: [AttendeeInput], eventID: UUID, source: String = "calendar") throws -> [EventAttendee] {
        try db.transaction {
            try db.execute("DELETE FROM event_attendee WHERE event_id = ? AND source = ?",
                           [.text(eventID.uuidString), .text(source)])
            var seen = Set<UUID>()
            let hasMe = try me() != nil
            for input in inputs {
                let email = input.email?.trimmingCharacters(in: .whitespaces).lowercased()
                let name = input.name.trimmingCharacters(in: .whitespaces)
                var person: Person
                if let email, !email.isEmpty, let existing = try self.person(email: email) {
                    person = existing
                    if person.name.isEmpty || person.name == email, !name.isEmpty { person.name = name }
                } else if (email ?? "").isEmpty, !name.isEmpty,
                          let existing = try db.query("SELECT * FROM person WHERE name = ? AND email IS NULL LIMIT 1",
                                                      [.text(name)]).first.flatMap(Self.person(from:)) {
                    person = existing
                } else {
                    person = Person(name: name.isEmpty ? (email ?? "Unknown") : name,
                                    email: (email ?? "").isEmpty ? nil : email)
                }
                if input.isCurrentUser && !hasMe { person.isMe = true }
                try upsert(person)
                guard seen.insert(person.id).inserted else { continue }
                try db.execute("""
                    INSERT INTO event_attendee (event_id, person_id, role, response, is_organizer, source)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(event_id, person_id) DO UPDATE SET role = excluded.role, response = excluded.response,
                        is_organizer = excluded.is_organizer, source = excluded.source
                    """, [.text(eventID.uuidString), .text(person.id.uuidString), .text(input.role.rawValue),
                          .text(input.response.rawValue), SQLValue(input.isOrganizer), .text(source)])
            }
            return try attendees(eventID: eventID)
        }
    }

    /// Attendees of an event, organizer first, then by name.
    public func attendees(eventID: UUID) throws -> [EventAttendee] {
        try db.query("""
            SELECT p.*, a.role AS a_role, a.response AS a_response, a.is_organizer AS a_org, a.source AS a_source
            FROM event_attendee a JOIN person p ON p.id = a.person_id
            WHERE a.event_id = ? ORDER BY a.is_organizer DESC, p.name COLLATE NOCASE
            """, [.text(eventID.uuidString)]).compactMap { r in
            guard let person = Self.person(from: r) else { return nil }
            return EventAttendee(person: person,
                                 role: AttendeeRole(rawValue: r.string("a_role") ?? "") ?? .unknown,
                                 response: AttendeeResponse(rawValue: r.string("a_response") ?? "") ?? .unknown,
                                 isOrganizer: r.bool("a_org"), source: r.string("a_source") ?? "calendar")
        }
    }

    /// Meetings a person attended, newest first.
    public func events(attendedBy personID: UUID, limit: Int = 100) throws -> [TimelineEvent] {
        try db.query("""
            SELECT e.* FROM event e JOIN event_attendee a ON a.event_id = e.id
            WHERE a.person_id = ? ORDER BY e.started_at DESC LIMIT ?
            """, [.text(personID.uuidString), .int(Int64(limit))]).compactMap(Self.event(from:))
    }

    // MARK: - People

    public func upsert(_ p: Person) throws {
        try db.execute("""
            INSERT INTO person (id, name, email, slack_id, is_me, created_at) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, email = excluded.email,
                slack_id = excluded.slack_id, is_me = excluded.is_me
            """, [.text(p.id.uuidString), .text(p.name), SQLValue(p.email), SQLValue(p.slackID),
                  SQLValue(p.isMe), .double(p.createdAt.timeIntervalSince1970)])
    }

    public func person(id: UUID) throws -> Person? {
        try db.query("SELECT * FROM person WHERE id = ?", [.text(id.uuidString)]).first.flatMap(Self.person(from:))
    }

    public func person(email: String) throws -> Person? {
        try db.query("SELECT * FROM person WHERE email = ?", [.text(email)]).first.flatMap(Self.person(from:))
    }

    public func person(slackID: String) throws -> Person? {
        try db.query("SELECT * FROM person WHERE slack_id = ?", [.text(slackID)]).first.flatMap(Self.person(from:))
    }

    public func people() throws -> [Person] {
        try db.query("SELECT * FROM person ORDER BY name COLLATE NOCASE").compactMap(Self.person(from:))
    }

    /// The user's own record, used to label "You" in transcripts and to set action direction.
    public func me() throws -> Person? {
        try db.query("SELECT * FROM person WHERE is_me = 1 LIMIT 1").first.flatMap(Self.person(from:))
    }

    private static func person(from r: SQLRow) -> Person? {
        guard let id = r.uuid("id"), let name = r.string("name") else { return nil }
        return Person(id: id, name: name, email: r.string("email"), slackID: r.string("slack_id"),
                      isMe: r.bool("is_me"), createdAt: r.date("created_at") ?? Date())
    }

    // MARK: - Transcript segments

    /// Removes one segment (and its full-text index row, via trigger). Used when a live line is withdrawn.
    public func deleteSegment(id: UUID) throws {
        try db.execute("DELETE FROM transcript_segment WHERE id = ?", [.text(id.uuidString)])
    }

    /// Inserts segments, or revises existing ones with the same id (partial -> final).
    public func upsert(segments: [StoredSegment]) throws {
        try db.transaction {
            for s in segments {
                try db.execute("""
                    INSERT INTO transcript_segment (id, event_id, start_time, end_time, text, speaker,
                                                    person_id, is_final, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET start_time = excluded.start_time,
                        end_time = excluded.end_time, text = excluded.text, speaker = excluded.speaker,
                        person_id = excluded.person_id, is_final = excluded.is_final
                    """, [.text(s.id.uuidString), .text(s.eventID.uuidString), .double(s.startTime),
                          .double(s.endTime), .text(s.text), SQLValue(s.speaker), SQLValue(s.personID),
                          SQLValue(s.isFinal), .double(s.createdAt.timeIntervalSince1970)])
            }
        }
    }

    public func segments(eventID: UUID) throws -> [StoredSegment] {
        try db.query("SELECT * FROM transcript_segment WHERE event_id = ? ORDER BY start_time, created_at",
                     [.text(eventID.uuidString)]).compactMap { r in
            guard let id = r.uuid("id"), let eid = r.uuid("event_id"), let text = r.string("text"),
                  let start = r.double("start_time"), let end = r.double("end_time") else { return nil }
            return StoredSegment(id: id, eventID: eid, startTime: start, endTime: end, text: text,
                                 speaker: r.string("speaker"), personID: r.uuid("person_id"),
                                 isFinal: r.bool("is_final"), createdAt: r.date("created_at") ?? Date())
        }
    }

    public func segmentCount(eventID: UUID) throws -> Int {
        Int(try db.query("SELECT COUNT(*) AS n FROM transcript_segment WHERE event_id = ?",
                         [.text(eventID.uuidString)]).first?.int("n") ?? 0)
    }

    // MARK: - Messages

    /// Inserts a message, or updates it when the same (source, externalID) was already ingested.
    /// Returns the stored message id, which is the existing id on an update.
    @discardableResult
    public func upsert(_ m: StoredMessage) throws -> UUID {
        try db.execute("""
            INSERT INTO message (id, event_id, source, external_id, thread_id, sender_person_id,
                                 sender_name, subject, body, sent_at, metadata_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(source, external_id) DO UPDATE SET event_id = excluded.event_id,
                thread_id = excluded.thread_id, sender_person_id = excluded.sender_person_id,
                sender_name = excluded.sender_name, subject = excluded.subject, body = excluded.body,
                sent_at = excluded.sent_at, metadata_json = excluded.metadata_json
            """, [.text(m.id.uuidString), SQLValue(m.eventID), .text(m.source.rawValue), .text(m.externalID),
                  SQLValue(m.threadID), SQLValue(m.senderPersonID), SQLValue(m.senderName),
                  SQLValue(m.subject), .text(m.body), .double(m.sentAt.timeIntervalSince1970),
                  SQLValue(m.metadataJSON)])
        let row = try db.query("SELECT id FROM message WHERE source = ? AND external_id = ?",
                               [.text(m.source.rawValue), .text(m.externalID)]).first
        return row?.uuid("id") ?? m.id
    }

    public func messages(source: MessageSource? = nil, limit: Int = 100) throws -> [StoredMessage] {
        let rows: [SQLRow]
        if let source {
            rows = try db.query("SELECT * FROM message WHERE source = ? ORDER BY sent_at DESC LIMIT ?",
                                [.text(source.rawValue), .int(Int64(limit))])
        } else {
            rows = try db.query("SELECT * FROM message ORDER BY sent_at DESC LIMIT ?", [.int(Int64(limit))])
        }
        return rows.compactMap { r in
            guard let id = r.uuid("id"), let srcRaw = r.string("source"), let src = MessageSource(rawValue: srcRaw),
                  let ext = r.string("external_id"), let body = r.string("body"),
                  let sent = r.date("sent_at") else { return nil }
            return StoredMessage(id: id, eventID: r.uuid("event_id"), source: src, externalID: ext,
                                 threadID: r.string("thread_id"), senderPersonID: r.uuid("sender_person_id"),
                                 senderName: r.string("sender_name"), subject: r.string("subject"),
                                 body: body, sentAt: sent, metadataJSON: r.string("metadata_json"))
        }
    }

    // MARK: - Action items

    public func upsert(_ a: ActionItem) throws {
        try db.execute("""
            INSERT INTO action_item (id, text, owner_person_id, owner_name, direction, due_date, status,
                                     confidence, source_kind, source_event_id, source_message_id,
                                     source_timestamp, dedupe_key, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET text = excluded.text, owner_person_id = excluded.owner_person_id,
                owner_name = excluded.owner_name, direction = excluded.direction, due_date = excluded.due_date,
                status = excluded.status, confidence = excluded.confidence, source_kind = excluded.source_kind,
                source_event_id = excluded.source_event_id, source_message_id = excluded.source_message_id,
                source_timestamp = excluded.source_timestamp, dedupe_key = excluded.dedupe_key,
                updated_at = excluded.updated_at
            """, [.text(a.id.uuidString), .text(a.text), SQLValue(a.ownerPersonID), SQLValue(a.ownerName),
                  .text(a.direction.rawValue), SQLValue(a.dueDate), .text(a.status.rawValue),
                  .double(a.confidence), .text(a.sourceKind.rawValue), SQLValue(a.sourceEventID),
                  SQLValue(a.sourceMessageID), SQLValue(a.sourceTimestamp), SQLValue(a.dedupeKey),
                  .double(a.createdAt.timeIntervalSince1970), .double(a.updatedAt.timeIntervalSince1970)])
    }

    public func setStatus(_ status: ActionItemStatus, forActionItem id: UUID, at date: Date = Date()) throws {
        try db.execute("UPDATE action_item SET status = ?, updated_at = ? WHERE id = ?",
                       [.text(status.rawValue), .double(date.timeIntervalSince1970), .text(id.uuidString)])
    }

    public func actionItems(status: ActionItemStatus? = nil, eventID: UUID? = nil) throws -> [ActionItem] {
        var sql = "SELECT * FROM action_item WHERE 1 = 1"
        var params: [SQLValue] = []
        if let status { sql += " AND status = ?"; params.append(.text(status.rawValue)) }
        if let eventID { sql += " AND source_event_id = ?"; params.append(.text(eventID.uuidString)) }
        sql += " ORDER BY created_at DESC"
        return try db.query(sql, params).compactMap { r in
            guard let id = r.uuid("id"), let text = r.string("text"),
                  let created = r.date("created_at"), let updated = r.date("updated_at") else { return nil }
            return ActionItem(
                id: id, text: text, ownerPersonID: r.uuid("owner_person_id"), ownerName: r.string("owner_name"),
                direction: r.string("direction").flatMap(ActionDirection.init(rawValue:)) ?? .unknown,
                dueDate: r.date("due_date"),
                status: r.string("status").flatMap(ActionItemStatus.init(rawValue:)) ?? .open,
                confidence: r.double("confidence") ?? 1.0,
                sourceKind: r.string("source_kind").flatMap(ActionSourceKind.init(rawValue:)) ?? .manual,
                sourceEventID: r.uuid("source_event_id"), sourceMessageID: r.uuid("source_message_id"),
                sourceTimestamp: r.double("source_timestamp"), dedupeKey: r.string("dedupe_key"),
                createdAt: created, updatedAt: updated)
        }
    }

    // MARK: - Coaching notes

    public func add(_ n: CoachingNote) throws {
        try db.execute("""
            INSERT INTO coaching_note (id, event_id, category, text, metric_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET category = excluded.category, text = excluded.text,
                metric_json = excluded.metric_json
            """, [.text(n.id.uuidString), SQLValue(n.eventID), .text(n.category), .text(n.text),
                  SQLValue(n.metricJSON), .double(n.createdAt.timeIntervalSince1970)])
    }

    public func coachingNotes(eventID: UUID) throws -> [CoachingNote] {
        try db.query("SELECT * FROM coaching_note WHERE event_id = ? ORDER BY created_at",
                     [.text(eventID.uuidString)]).compactMap { r in
            guard let id = r.uuid("id"), let cat = r.string("category"), let text = r.string("text") else { return nil }
            return CoachingNote(id: id, eventID: r.uuid("event_id"), category: cat, text: text,
                                metricJSON: r.string("metric_json"), createdAt: r.date("created_at") ?? Date())
        }
    }

    // MARK: - Search

    /// Turns free text into a safe FTS5 query: each word is quoted, so punctuation and
    /// operators typed by the user cannot cause a syntax error. All words must match.
    public static func ftsQuery(_ text: String) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map { word -> String in
            let cleaned = word.replacingOccurrences(of: "\"", with: "")
            return "\"\(cleaned)\""
        }.filter { $0 != "\"\"" }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    /// Full-text search across transcript segments and messages, newest first.
    public func search(_ text: String, limit: Int = 50) throws -> [SearchHit] {
        guard let match = Self.ftsQuery(text) else { return [] }

        let segmentRows = try db.query("""
            SELECT s.id AS id, s.event_id AS event_id, e.started_at + s.start_time AS ts,
                   snippet(segment_fts, 0, '[', ']', '…', 12) AS snip
            FROM segment_fts
            JOIN transcript_segment s ON s.rowid = segment_fts.rowid
            JOIN event e ON e.id = s.event_id
            WHERE segment_fts MATCH ?
            ORDER BY ts DESC LIMIT ?
            """, [.text(match), .int(Int64(limit))])

        let messageRows = try db.query("""
            SELECT m.id AS id, m.event_id AS event_id, m.sent_at AS ts,
                   snippet(message_fts, 1, '[', ']', '…', 12) AS snip
            FROM message_fts
            JOIN message m ON m.rowid = message_fts.rowid
            WHERE message_fts MATCH ?
            ORDER BY m.sent_at DESC LIMIT ?
            """, [.text(match), .int(Int64(limit))])

        let hits = segmentRows.compactMap { r -> SearchHit? in
            guard let id = r.uuid("id") else { return nil }
            return SearchHit(kind: .segment, id: id, eventID: r.uuid("event_id"),
                             snippet: r.string("snip") ?? "", timestamp: r.date("ts"))
        } + messageRows.compactMap { r -> SearchHit? in
            guard let id = r.uuid("id") else { return nil }
            return SearchHit(kind: .message, id: id, eventID: r.uuid("event_id"),
                             snippet: r.string("snip") ?? "", timestamp: r.date("ts"))
        }
        return Array(hits.sorted { ($0.timestamp ?? .distantPast) > ($1.timestamp ?? .distantPast) }.prefix(limit))
    }
}
