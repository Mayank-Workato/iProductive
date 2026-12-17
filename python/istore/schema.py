"""Database schema. Versions 1 and 2 are today's Swift schema, unchanged, so today's database
imports row for row. Add new versions at the end; never edit a shipped one.

Times: existing columns keep their meaning (REAL seconds since 1970, or seconds from the start of
the event for segment times). New capture columns add wall_ms (UTC milliseconds from the system
clock) and mono_ns (monotonic clock) so a clock change mid-call cannot reorder lines.
Derived rows (made by a model) record the model in a `model` column.
"""
from __future__ import annotations

MIGRATIONS: list[tuple[int, str, str]] = [
    (1, "unified store", """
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
    (2, "meeting details and attendees", """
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
"""),
    (3, "six-app data model", """
-- One handle of a person in one source: an email address, a Slack user, a name in captions.
CREATE TABLE identity (
    id TEXT PRIMARY KEY,
    person_id TEXT REFERENCES person(id) ON DELETE CASCADE,
    source TEXT NOT NULL,
    handle TEXT NOT NULL COLLATE NOCASE,
    display_name TEXT,
    confidence REAL NOT NULL DEFAULT 1.0,
    created_at REAL NOT NULL,
    UNIQUE (source, handle)
);
CREATE INDEX idx_identity_person ON identity(person_id);

-- A configured source: an MCP server and what to read from it, or a capture source.
CREATE TABLE source (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    name TEXT NOT NULL,
    config_json TEXT,
    cursor TEXT,
    enabled INTEGER NOT NULL DEFAULT 1,
    last_sync_at REAL,
    created_at REAL NOT NULL
);

-- An email thread, Slack thread or channel conversation.
CREATE TABLE thread (
    id TEXT PRIMARY KEY,
    source TEXT NOT NULL,
    external_id TEXT NOT NULL,
    subject TEXT,
    channel TEXT,
    last_message_at REAL,
    metadata_json TEXT,
    UNIQUE (source, external_id)
);
CREATE INDEX idx_thread_last ON thread(last_message_at DESC);

ALTER TABLE message ADD COLUMN thread_ref TEXT REFERENCES thread(id) ON DELETE SET NULL;
ALTER TABLE message ADD COLUMN language TEXT;
ALTER TABLE message ADD COLUMN is_from_me INTEGER NOT NULL DEFAULT 0;
CREATE INDEX idx_message_thread_ref ON message(thread_ref, sent_at);

-- Who a message was from, to, copied to or mentioned.
CREATE TABLE message_party (
    id TEXT PRIMARY KEY,
    message_id TEXT NOT NULL REFERENCES message(id) ON DELETE CASCADE,
    role TEXT NOT NULL,
    person_id TEXT REFERENCES person(id) ON DELETE SET NULL,
    identity_id TEXT REFERENCES identity(id) ON DELETE SET NULL,
    address TEXT,
    name TEXT
);
CREATE INDEX idx_party_message ON message_party(message_id);
CREATE INDEX idx_party_person ON message_party(person_id);

-- Capture details on transcript lines.
ALTER TABLE transcript_segment ADD COLUMN track TEXT;
ALTER TABLE transcript_segment ADD COLUMN language TEXT;
ALTER TABLE transcript_segment ADD COLUMN engine TEXT;
ALTER TABLE transcript_segment ADD COLUMN confidence REAL;
ALTER TABLE transcript_segment ADD COLUMN wall_ms INTEGER;
ALTER TABLE transcript_segment ADD COLUMN mono_ns INTEGER;

-- Recordings, screenshots and other files. The bytes are in store/media/<path>, encrypted.
CREATE TABLE media (
    id TEXT PRIMARY KEY,
    event_id TEXT REFERENCES event(id) ON DELETE CASCADE,
    kind TEXT NOT NULL,
    mime TEXT,
    path TEXT NOT NULL,
    bytes INTEGER NOT NULL,
    sha256 TEXT,
    wall_ms INTEGER,
    mono_ns INTEGER,
    width INTEGER,
    height INTEGER,
    duration REAL,
    fingerprint TEXT,
    duplicate_of TEXT REFERENCES media(id) ON DELETE SET NULL,
    window_title TEXT,
    original_name TEXT,
    metadata_json TEXT,
    created_at REAL NOT NULL
);
CREATE INDEX idx_media_event ON media(event_id, wall_ms);
CREATE INDEX idx_media_duplicate ON media(duplicate_of);
CREATE INDEX idx_media_fingerprint ON media(event_id, fingerprint);

-- Text read from a screenshot.
CREATE TABLE screen_text (
    id TEXT PRIMARY KEY,
    media_id TEXT NOT NULL REFERENCES media(id) ON DELETE CASCADE,
    event_id TEXT REFERENCES event(id) ON DELETE CASCADE,
    text TEXT NOT NULL,
    language TEXT,
    engine TEXT,
    created_at REAL NOT NULL
);
CREATE INDEX idx_screen_text_media ON screen_text(media_id);

-- Captions, active-speaker changes and chat read from the call app.
CREATE TABLE caption (
    id TEXT PRIMARY KEY,
    event_id TEXT NOT NULL REFERENCES event(id) ON DELETE CASCADE,
    kind TEXT NOT NULL DEFAULT 'caption',
    speaker_name TEXT,
    person_id TEXT REFERENCES person(id) ON DELETE SET NULL,
    text TEXT,
    source_app TEXT,
    wall_ms INTEGER NOT NULL,
    mono_ns INTEGER,
    created_at REAL NOT NULL
);
CREATE INDEX idx_caption_event ON caption(event_id, wall_ms);

-- A translation of a transcript line, screen text or message.
CREATE TABLE translation (
    id TEXT PRIMARY KEY,
    segment_id TEXT REFERENCES transcript_segment(id) ON DELETE CASCADE,
    screen_text_id TEXT REFERENCES screen_text(id) ON DELETE CASCADE,
    message_id TEXT REFERENCES message(id) ON DELETE CASCADE,
    source_language TEXT NOT NULL,
    target_language TEXT NOT NULL,
    text TEXT NOT NULL,
    engine TEXT NOT NULL,
    created_at REAL NOT NULL
);
CREATE UNIQUE INDEX idx_translation_segment ON translation(segment_id, target_language) WHERE segment_id IS NOT NULL;
CREATE UNIQUE INDEX idx_translation_screen ON translation(screen_text_id, target_language) WHERE screen_text_id IS NOT NULL;
CREATE UNIQUE INDEX idx_translation_message ON translation(message_id, target_language) WHERE message_id IS NOT NULL;

-- Live suggestions: action items, reminders, nudges and answers, with the sources they used.
CREATE TABLE suggestion (
    id TEXT PRIMARY KEY,
    event_id TEXT REFERENCES event(id) ON DELETE CASCADE,
    kind TEXT NOT NULL,
    text TEXT NOT NULL,
    detail_json TEXT,
    status TEXT NOT NULL DEFAULT 'new',
    model TEXT,
    window_start_ms INTEGER,
    window_end_ms INTEGER,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE INDEX idx_suggestion_event ON suggestion(event_id, created_at);

ALTER TABLE action_item ADD COLUMN suggestion_id TEXT REFERENCES suggestion(id) ON DELETE SET NULL;
ALTER TABLE action_item ADD COLUMN model TEXT;
ALTER TABLE coaching_note ADD COLUMN model TEXT;

-- Meeting summaries, pre-meeting briefs, daily digests and thread summaries.
CREATE TABLE summary (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    event_id TEXT REFERENCES event(id) ON DELETE CASCADE,
    thread_id TEXT REFERENCES thread(id) ON DELETE CASCADE,
    day TEXT,
    text TEXT NOT NULL,
    model TEXT,
    created_at REAL NOT NULL
);
CREATE INDEX idx_summary_event ON summary(event_id);

-- Per-call coaching numbers: talk ratio, pace, filler words, interruptions, questions, WSS coverage.
CREATE TABLE coaching_metric (
    id TEXT PRIMARY KEY,
    event_id TEXT NOT NULL REFERENCES event(id) ON DELETE CASCADE,
    person_id TEXT REFERENCES person(id) ON DELETE SET NULL,
    name TEXT NOT NULL,
    value REAL,
    detail_json TEXT,
    model TEXT,
    created_at REAL NOT NULL
);
CREATE INDEX idx_metric_event ON coaching_metric(event_id, name);

-- Dictation and typed notes.
CREATE TABLE note (
    id TEXT PRIMARY KEY,
    event_id TEXT REFERENCES event(id) ON DELETE SET NULL,
    kind TEXT NOT NULL DEFAULT 'dictation',
    text TEXT NOT NULL,
    language TEXT,
    target_app TEXT,
    wall_ms INTEGER,
    created_at REAL NOT NULL
);
CREATE INDEX idx_note_created ON note(created_at DESC);

-- Vectors for semantic search. The embedding model is chosen in Phase 7.
CREATE TABLE embedding (
    id TEXT PRIMARY KEY,
    owner_kind TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    model TEXT NOT NULL,
    dim INTEGER NOT NULL,
    vector BLOB NOT NULL,
    created_at REAL NOT NULL,
    UNIQUE (owner_kind, owner_id, model)
);

CREATE VIRTUAL TABLE screen_text_fts USING fts5(text, content='screen_text', content_rowid='rowid');
CREATE TRIGGER screen_text_ai AFTER INSERT ON screen_text BEGIN
    INSERT INTO screen_text_fts(rowid, text) VALUES (new.rowid, new.text);
END;
CREATE TRIGGER screen_text_ad AFTER DELETE ON screen_text BEGIN
    INSERT INTO screen_text_fts(screen_text_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
END;
CREATE TRIGGER screen_text_au AFTER UPDATE OF text ON screen_text BEGIN
    INSERT INTO screen_text_fts(screen_text_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
    INSERT INTO screen_text_fts(rowid, text) VALUES (new.rowid, new.text);
END;

CREATE VIRTUAL TABLE note_fts USING fts5(text, content='note', content_rowid='rowid');
CREATE TRIGGER note_ai AFTER INSERT ON note BEGIN
    INSERT INTO note_fts(rowid, text) VALUES (new.rowid, new.text);
END;
CREATE TRIGGER note_ad AFTER DELETE ON note BEGIN
    INSERT INTO note_fts(note_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
END;
CREATE TRIGGER note_au AFTER UPDATE OF text ON note BEGIN
    INSERT INTO note_fts(note_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
    INSERT INTO note_fts(rowid, text) VALUES (new.rowid, new.text);
END;
"""),
    (4, "server credentials", """
-- Secrets for one source, read and written only by iConnect: OAuth tokens and the client it signed in
-- with, or the key parameters of a server address. Never searched, never shown.
CREATE TABLE credential (
    source_id TEXT PRIMARY KEY REFERENCES source(id) ON DELETE CASCADE,
    kind TEXT NOT NULL,
    data_json TEXT NOT NULL,
    updated_at REAL NOT NULL
);
"""),
    (5, "drafts, redaction and what left the Mac", """
-- Every request that carried your words off the Mac: knowledge searches, drafts and tool calls other apps
-- asked iConnect for. Reading Slack, Gmail and Calendar is not listed (it sends no text of yours).
CREATE TABLE outbound (
    id TEXT PRIMARY KEY,
    at REAL NOT NULL,
    app TEXT NOT NULL,
    source_id TEXT,
    kind TEXT NOT NULL,
    summary TEXT NOT NULL,
    detail_json TEXT
);
CREATE INDEX idx_outbound_at ON outbound(at);

-- Follow-ups iBrain proposes. Nothing is created at a service until you approve it in iShow; even then it
-- becomes a draft there (an email or Slack draft), never a sent message.
CREATE TABLE draft (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'proposed',
    event_id TEXT REFERENCES event(id) ON DELETE SET NULL,
    thread_id TEXT REFERENCES thread(id) ON DELETE SET NULL,
    action_item_id TEXT REFERENCES action_item(id) ON DELETE SET NULL,
    recipients_json TEXT,
    subject TEXT,
    body TEXT NOT NULL,
    source_id TEXT,
    external_id TEXT,
    error TEXT,
    model TEXT,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE INDEX idx_draft_status ON draft(status, created_at);

-- Terms replaced in stored text and in anything sent out (for example account numbers).
CREATE TABLE redaction (
    id TEXT PRIMARY KEY,
    pattern TEXT NOT NULL,
    is_regex INTEGER NOT NULL DEFAULT 0,
    replacement TEXT NOT NULL DEFAULT '[redacted]',
    created_at REAL NOT NULL
);
"""),
    (6, "draft details", """
-- What a draft needs besides its text: a calendar entry's start and end, a Slack channel, the message replied to.
ALTER TABLE draft ADD COLUMN detail_json TEXT;
ALTER TABLE draft ADD COLUMN approved_at REAL;
"""),
]

LATEST = MIGRATIONS[-1][0]

# Tables other apps may write through store.put / store.delete. FTS tables and meta are internal.
WRITABLE = (
    "person", "identity", "event", "event_attendee", "transcript_segment", "message", "thread",
    "message_party", "action_item", "coaching_note", "media", "screen_text", "caption", "translation",
    "suggestion", "summary", "coaching_metric", "note", "embedding", "source", "credential",
    "outbound", "draft", "redaction",
)


class SchemaError(Exception):
    pass


def migrate(db) -> int:
    """Applies pending migrations, each with its version bump in one transaction."""
    current = db.execute("PRAGMA user_version").fetchone()[0]
    if current > LATEST:
        raise SchemaError(f"database is version {current}; this iStore supports up to {LATEST}")
    for version, name, sql in MIGRATIONS:
        if version <= current:
            continue
        try:
            db.execute("BEGIN")
            for stmt in _statements(sql):
                db.execute(stmt)
            db.execute(f"PRAGMA user_version = {version}")
            db.execute("COMMIT")
        except Exception as e:
            db.execute("ROLLBACK")
            raise SchemaError(f"migration {version} ({name}) failed: {e}") from e
    return LATEST


def _statements(sql: str) -> list[str]:
    """Splits a script into statements, keeping trigger bodies whole."""
    out, buf, depth = [], [], 0
    for line in sql.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("--"):
            continue
        buf.append(line)
        upper = stripped.upper()
        if upper.startswith("CREATE TRIGGER"):
            depth = 1
        if depth and upper == "END;":
            depth = 0
            out.append("\n".join(buf))
            buf = []
        elif not depth and stripped.endswith(";"):
            out.append("\n".join(buf))
            buf = []
    if buf:
        out.append("\n".join(buf))
    return out
