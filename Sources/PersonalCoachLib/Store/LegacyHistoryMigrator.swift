import Foundation

public struct LegacyMigrationReport: Equatable {
    public var sourcesFound = 0
    public var sourcesSkipped = 0
    public var eventsImported = 0
    public var segmentsImported = 0
    public var errors: [String] = []
}

/// Copies the old JSON recording history (`recordings.json`) into the unified store.
///
/// - Read-only on the legacy files: nothing is moved, rewritten or deleted.
/// - Runs once per source file (tracked in `meta`), so records the user later
///   deletes are not brought back by a re-run.
/// - Safe to re-run after a partial failure: events keep their original ids and
///   segments are only imported for events that have none.
public final class LegacyHistoryMigrator {
    private let store: UnifiedStore
    private let sources: [URL]
    private let fileManager: FileManager
    private let logger: AppLogger

    public static func defaultSources(fileManager: FileManager = .default) -> [URL] {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return ["PersonalCoach", "MeetingCapture"].map {
            appSupport.appendingPathComponent($0).appendingPathComponent("recordings.json")
        }
    }

    public init(store: UnifiedStore, sources: [URL] = LegacyHistoryMigrator.defaultSources(),
                fileManager: FileManager = .default, logger: AppLogger = .shared) {
        self.store = store
        self.sources = sources
        self.fileManager = fileManager
        self.logger = logger
    }

    @discardableResult
    public func migrate() -> LegacyMigrationReport {
        var report = LegacyMigrationReport()
        for source in sources where fileManager.fileExists(atPath: source.path) {
            report.sourcesFound += 1
            let key = "legacy_import_done:\(source.path)"
            if (try? store.metaValue(key)) != nil {
                report.sourcesSkipped += 1
                continue
            }
            do {
                try importSource(source, into: &report)
                try store.setMeta(key, ISO8601DateFormatter().string(from: Date()))
            } catch {
                report.errors.append("\(source.lastPathComponent): \(error)")
                logger.error(.store, "Legacy import failed for \(source.path): \(error)")
            }
        }
        logger.info(.store, "Legacy import: \(report.eventsImported) events, \(report.segmentsImported) segments, \(report.errors.count) errors")
        return report
    }

    private func importSource(_ url: URL, into report: inout LegacyMigrationReport) throws {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = try decoder.decode([MeetingRecord].self, from: data)

        for record in records {
            try store.upsert(TimelineEvent(meetingRecord: record))
            report.eventsImported += 1
            report.segmentsImported += importSegments(for: record)
        }
    }

    /// Reads `transcript.json` next to the recording (written by the old pipeline).
    private func importSegments(for record: MeetingRecord) -> Int {
        guard (try? store.segmentCount(eventID: record.id)) == 0 else { return 0 }
        let url = URL(fileURLWithPath: record.folderPath).appendingPathComponent("transcript.json")
        guard let data = try? Data(contentsOf: url),
              let legacy = try? JSONDecoder().decode([TranscriptSegment].self, from: data) else { return 0 }

        let segments = legacy.map {
            StoredSegment(eventID: record.id, startTime: $0.startTime, endTime: $0.endTime,
                          text: $0.text, speaker: nil, isFinal: true, createdAt: record.startDate)
        }
        do {
            try store.upsert(segments: segments)
            return segments.count
        } catch {
            logger.warning(.store, "Could not import transcript for \(record.id): \(error)")
            return 0
        }
    }
}
