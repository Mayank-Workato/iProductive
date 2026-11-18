import Foundation
import SQLite3

public enum SQLiteError: Error, Equatable {
    case open(String)
    case prepare(String)
    case bind(String)
    case step(String)
    case migration(String)
}

public enum SQLValue: Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)

    public init(_ value: String?) { self = value.map { .text($0) } ?? .null }
    public init(_ value: Double?) { self = value.map { .double($0) } ?? .null }
    public init(_ value: Int?) { self = value.map { .int(Int64($0)) } ?? .null }
    public init(_ value: UUID?) { self = value.map { .text($0.uuidString) } ?? .null }
    public init(_ value: Date?) { self = value.map { .double($0.timeIntervalSince1970) } ?? .null }
    public init(_ value: Bool) { self = .int(value ? 1 : 0) }
}

public struct SQLRow {
    fileprivate let values: [String: SQLValue]

    public func string(_ column: String) -> String? {
        if case .text(let s)? = values[column] { return s }
        return nil
    }

    public func int(_ column: String) -> Int64? {
        if case .int(let i)? = values[column] { return i }
        return nil
    }

    public func double(_ column: String) -> Double? {
        switch values[column] {
        case .double(let d)?: return d
        case .int(let i)?: return Double(i)
        default: return nil
        }
    }

    public func bool(_ column: String) -> Bool { (int(column) ?? 0) != 0 }

    public func uuid(_ column: String) -> UUID? { string(column).flatMap(UUID.init(uuidString:)) }

    public func date(_ column: String) -> Date? {
        double(column).map { Date(timeIntervalSince1970: $0) }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Small synchronous wrapper over the system SQLite. All access is serialized by a lock.
public final class SQLiteDatabase: @unchecked Sendable {
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()
    private var transactionDepth = 0

    /// Pass ":memory:" for an in-memory database.
    public init(path: String) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let opened = db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let db { sqlite3_close(db) }
            throw SQLiteError.open(message)
        }
        handle = opened
        _ = try query("PRAGMA journal_mode = WAL")
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA busy_timeout = 5000")
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    private var lastMessage: String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "database closed"
    }

    public var lastInsertRowID: Int64 {
        lock.lock(); defer { lock.unlock() }
        return handle.map { sqlite3_last_insert_rowid($0) } ?? 0
    }

    public var changes: Int {
        lock.lock(); defer { lock.unlock() }
        return handle.map { Int(sqlite3_changes($0)) } ?? 0
    }

    public var userVersion: Int {
        get { Int((try? query("PRAGMA user_version").first?.int("user_version")) ?? 0) }
    }

    public func setUserVersion(_ version: Int) throws {
        try executeScript("PRAGMA user_version = \(version)")
    }

    /// Runs a single statement with bound parameters.
    public func execute(_ sql: String, _ params: [SQLValue] = []) throws {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw SQLiteError.step(lastMessage) }
    }

    /// Runs one or more statements without parameters (e.g. schema scripts with triggers).
    public func executeScript(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let handle else { throw SQLiteError.step("database closed") }
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? lastMessage
            sqlite3_free(errorPointer)
            throw SQLiteError.step(message)
        }
    }

    public func query(_ sql: String, _ params: [SQLValue] = []) throws -> [SQLRow] {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }

        var rows: [SQLRow] = []
        let columnCount = sqlite3_column_count(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SQLiteError.step(lastMessage) }

            var values: [String: SQLValue] = [:]
            for i in 0..<columnCount {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: values[name] = .int(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT: values[name] = .double(sqlite3_column_double(stmt, i))
                case SQLITE_TEXT: values[name] = .text(String(cString: sqlite3_column_text(stmt, i)))
                default: values[name] = .null
                }
            }
            rows.append(SQLRow(values: values))
        }
        return rows
    }

    /// Runs `body` in a transaction. Nested calls join the outer transaction.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        if transactionDepth > 0 { return try body() }

        try executeScript("BEGIN IMMEDIATE")
        transactionDepth += 1
        defer { transactionDepth -= 1 }
        do {
            let result = try body()
            try executeScript("COMMIT")
            return result
        } catch {
            try? executeScript("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String, _ params: [SQLValue]) throws -> OpaquePointer {
        guard let handle else { throw SQLiteError.prepare("database closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            throw SQLiteError.prepare(lastMessage)
        }
        for (offset, param) in params.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch param {
            case .null: rc = sqlite3_bind_null(stmt, index)
            case .int(let v): rc = sqlite3_bind_int64(stmt, index, v)
            case .double(let v): rc = sqlite3_bind_double(stmt, index, v)
            case .text(let v): rc = sqlite3_bind_text(stmt, index, v, -1, sqliteTransient)
            }
            guard rc == SQLITE_OK else {
                let message = lastMessage
                sqlite3_finalize(stmt)
                throw SQLiteError.bind(message)
            }
        }
        return stmt
    }
}
