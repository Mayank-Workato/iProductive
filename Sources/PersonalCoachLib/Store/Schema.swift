import Foundation

public struct Migration {
    public let version: Int
    public let name: String
    public let sql: String
}

/// Versioned schema. Add new migrations to the end; never edit a shipped one.
public enum Schema {
    public static let migrations: [Migration] = [
        Migration(version: 1, name: "unified store", sql: """
        CREATE TABLE meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE TABLE person (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            email TEXT COLLATE NOCASE,
            slack_id TEXT,
            is_me INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL
        );
        CREATE UNIQUE INDEX idx_person_email ON person(email) WHERE email IS NOT NULL;
        CREATE UNIQUE INDEX idx_person_slack ON person(slack_id) WHERE slack_id IS NOT NULL;

        CREATE TABLE event (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            source_app TEXT NOT NULL,
            title TEXT NOT NULL,
            started_at REAL NOT NULL,
            ended_at REAL,
            duration REAL,
            folder_path TEXT,
            recording_file TEXT,
            transcript_file TEXT,
            summary_file TEXT,
            processing_state TEXT,
            external_id TEXT,
            metadata_json TEXT
        );
        CREATE INDEX idx_event_started ON event(started_at DESC);
        CREATE UNIQUE INDEX idx_event_external ON event(kind, external_id) WHERE external_id IS NOT NULL;

        CREATE TABLE transcript_segment (
            id TEXT PRIMARY KEY,
            event_id TEXT NOT NULL REFERENCES event(id) ON DELETE CASCADE,
            start_time REAL NOT NULL,
            end_time REAL NOT NULL,
            text TEXT NOT NULL,
            speaker TEXT,
            person_id TEXT REFERENCES person(id) ON DELETE SET NULL,
            is_final INTEGER NOT NULL DEFAULT 1,
            created_at REAL NOT NULL
        );
        CREATE INDEX idx_segment_event ON transcript_segment(event_id, start_time);

        CREATE TABLE message (
            id TEXT PRIMARY KEY,
            event_id TEXT REFERENCES event(id) ON DELETE SET NULL,
            source TEXT NOT NULL,
            external_id TEXT NOT NULL,
            thread_id TEXT,
            sender_person_id TEXT REFERENCES person(id) ON DELETE SET NULL,
            sender_name TEXT,
            subject TEXT,
            body TEXT NOT NULL,
            sent_at REAL NOT NULL,
            metadata_json TEXT,
            UNIQUE (source, external_id)
        );
        CREATE INDEX idx_message_sent ON message(sent_at DESC);
        CREATE INDEX idx_message_thread ON message(source, thread_id);

        CREATE TABLE action_item (
            id TEXT PRIMARY KEY,
            text TEXT NOT NULL,
            owner_person_id TEXT REFERENCES person(id) ON DELETE SET NULL,
            owner_name TEXT,
            direction TEXT NOT NULL DEFAULT 'unknown',
            due_date REAL,
            status TEXT NOT NULL DEFAULT 'open',
            confidence REAL NOT NULL DEFAULT 1.0,
            source_kind TEXT NOT NULL DEFAULT 'manual',
            source_event_id TEXT REFERENCES event(id) ON DELETE SET NULL,
            source_message_id TEXT REFERENCES message(id) ON DELETE SET NULL,
            source_timestamp REAL,
            dedupe_key TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX idx_action_status ON action_item(status, due_date);
        CREATE INDEX idx_action_dedupe ON action_item(dedupe_key);
        CREATE INDEX idx_action_event ON action_item(source_event_id);

        CREATE TABLE coaching_note (
            id TEXT PRIMARY KEY,
            event_id TEXT REFERENCES event(id) ON DELETE CASCADE,
            category TEXT NOT NULL,
            text TEXT NOT NULL,
            metric_json TEXT,
            created_at REAL NOT NULL
        );
        CREATE INDEX idx_coaching_event ON coaching_note(event_id);

        CREATE VIRTUAL TABLE segment_fts USING fts5(
            text, content='transcript_segment', content_rowid='rowid'
        );
        CREATE TRIGGER segment_ai AFTER INSERT ON transcript_segment BEGIN
            INSERT INTO segment_fts(rowid, text) VALUES (new.rowid, new.text);
        END;
        CREATE TRIGGER segment_ad AFTER DELETE ON transcript_segment BEGIN
            INSERT INTO segment_fts(segment_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
        END;
        CREATE TRIGGER segment_au AFTER UPDATE OF text ON transcript_segment BEGIN
            INSERT INTO segment_fts(segment_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
            INSERT INTO segment_fts(rowid, text) VALUES (new.rowid, new.text);
        END;

        CREATE VIRTUAL TABLE message_fts USING fts5(
            subject, body, content='message', content_rowid='rowid'
        );
        CREATE TRIGGER message_ai AFTER INSERT ON message BEGIN
            INSERT INTO message_fts(rowid, subject, body) VALUES (new.rowid, COALESCE(new.subject, ''), new.body);
        END;
        CREATE TRIGGER message_ad AFTER DELETE ON message BEGIN
            INSERT INTO message_fts(message_fts, rowid, subject, body)
                VALUES ('delete', old.rowid, COALESCE(old.subject, ''), old.body);
        END;
        CREATE TRIGGER message_au AFTER UPDATE OF subject, body ON message BEGIN
            INSERT INTO message_fts(message_fts, rowid, subject, body)
                VALUES ('delete', old.rowid, COALESCE(old.subject, ''), old.body);
            INSERT INTO message_fts(rowid, subject, body) VALUES (new.rowid, COALESCE(new.subject, ''), new.body);
        END;
        """),
        Migration(version: 2, name: "meeting details and attendees", sql: """
        ALTER TABLE event ADD COLUMN app_bundle_id TEXT;
        ALTER TABLE event ADD COLUMN time_zone TEXT;
        ALTER TABLE event ADD COLUMN scheduled_start REAL;
        ALTER TABLE event ADD COLUMN scheduled_end REAL;
        ALTER TABLE event ADD COLUMN calendar_event_id TEXT;
        ALTER TABLE event ADD COLUMN location TEXT;
        CREATE INDEX idx_event_calendar ON event(calendar_event_id) WHERE calendar_event_id IS NOT NULL;

        CREATE TABLE event_attendee (
            event_id TEXT NOT NULL REFERENCES event(id) ON DELETE CASCADE,
            person_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
            role TEXT NOT NULL DEFAULT 'required',
            response TEXT NOT NULL DEFAULT 'unknown',
            is_organizer INTEGER NOT NULL DEFAULT 0,
            source TEXT NOT NULL DEFAULT 'calendar',
            PRIMARY KEY (event_id, person_id)
        );
        CREATE INDEX idx_attendee_person ON event_attendee(person_id);
        """)
    ]

    public static var latestVersion: Int { migrations.last?.version ?? 0 }
}

public enum SchemaMigrator {
    /// Applies pending migrations, each in its own transaction.
    /// Refuses to open a database written by a newer version of the app.
    public static func migrate(_ db: SQLiteDatabase) throws {
        let current = db.userVersion
        if current > Schema.latestVersion {
            throw SQLiteError.migration("Database is version \(current), app supports up to \(Schema.latestVersion)")
        }
        for migration in Schema.migrations where migration.version > current {
            do {
                // The version bump is part of the transaction (user_version is transactional), so a crash
                // between the two can't leave tables created but the version unchanged.
                try db.transaction {
                    try db.executeScript(migration.sql)
                    try db.setUserVersion(migration.version)
                }
            } catch {
                throw SQLiteError.migration("Migration \(migration.version) (\(migration.name)) failed: \(error)")
            }
        }
    }
}
