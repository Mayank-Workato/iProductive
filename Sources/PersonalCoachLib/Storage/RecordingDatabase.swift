import Foundation

/// Protocol for the recording metadata database (testable)
public protocol RecordingDatabaseProtocol {
    func save(_ record: MeetingRecord) throws
    func load(id: UUID) throws -> MeetingRecord?
    func loadAll() throws -> [MeetingRecord]
    func update(_ record: MeetingRecord) throws
    func delete(id: UUID) throws
    func deleteAll() throws
}

/// JSON-file-based metadata store for meeting records
public final class RecordingDatabase: RecordingDatabaseProtocol {
    private let storageURL: URL
    private let fileManager: FileManager
    private var cache: [UUID: MeetingRecord]?

    public init(storageURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let url = storageURL {
            self.storageURL = url
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let appDir = appSupport.appendingPathComponent("PersonalCoach")
            try? fileManager.createDirectory(at: appDir, withIntermediateDirectories: true)
            self.storageURL = appDir.appendingPathComponent("recordings.json")
        }
    }

    public func save(_ record: MeetingRecord) throws {
        var records = try loadAllInternal()
        if records[record.id] != nil {
            throw DatabaseError.duplicateRecord(record.id)
        }
        records[record.id] = record
        try persist(records)
    }

    public func load(id: UUID) throws -> MeetingRecord? {
        let records = try loadAllInternal()
        return records[id]
    }

    public func loadAll() throws -> [MeetingRecord] {
        let records = try loadAllInternal()
        return records.values.sorted { $0.startDate > $1.startDate }
    }

    public func update(_ record: MeetingRecord) throws {
        var records = try loadAllInternal()
        guard records[record.id] != nil else {
            throw DatabaseError.recordNotFound(record.id)
        }
        records[record.id] = record
        try persist(records)
    }

    public func delete(id: UUID) throws {
        var records = try loadAllInternal()
        guard records.removeValue(forKey: id) != nil else {
            throw DatabaseError.recordNotFound(id)
        }
        try persist(records)
    }

    public func deleteAll() throws {
        try persist([:])
    }

    // MARK: - Internal

    private func loadAllInternal() throws -> [UUID: MeetingRecord] {
        if let cache = cache { return cache }

        guard fileManager.fileExists(atPath: storageURL.path) else {
            cache = [:]
            return [:]
        }

        let data = try Data(contentsOf: storageURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = try decoder.decode([MeetingRecord].self, from: data)
        let dict = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        cache = dict
        return dict
    }

    private func persist(_ records: [UUID: MeetingRecord]) throws {
        let sortedRecords = records.values.sorted { $0.startDate > $1.startDate }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(sortedRecords)

        let dir = storageURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try data.write(to: storageURL, options: .atomic)
        cache = records
    }
}

/// Database-specific errors
public enum DatabaseError: Error, Equatable {
    case duplicateRecord(UUID)
    case recordNotFound(UUID)
    case corruptedData(String)

    public static func == (lhs: DatabaseError, rhs: DatabaseError) -> Bool {
        switch (lhs, rhs) {
        case (.duplicateRecord(let a), .duplicateRecord(let b)): return a == b
        case (.recordNotFound(let a), .recordNotFound(let b)): return a == b
        case (.corruptedData(let a), .corruptedData(let b)): return a == b
        default: return false
        }
    }
}
