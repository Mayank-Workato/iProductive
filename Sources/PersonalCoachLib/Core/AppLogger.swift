import Foundation
import os

public enum LogLevel: Int, Comparable, CustomStringConvertible {
    case debug = 0, info, warning, error

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }
}

public enum LogCategory: String, CaseIterable {
    case app, capture, transcription, store, ingest, llm, coaching, ui
}

public struct LogEntry: Equatable {
    public let date: Date
    public let level: LogLevel
    public let category: LogCategory
    public let message: String
}

public protocol LogSink: AnyObject {
    func write(_ entry: LogEntry)
}

/// Writes to the unified macOS log. Messages are marked private so that, unless
/// the user explicitly enables private logging, transcript or message text
/// that ends up in a log line is redacted.
public final class OSLogSink: LogSink {
    private var loggers: [LogCategory: os.Logger] = [:]

    public init(subsystem: String = "com.personalcoach.app") {
        for category in LogCategory.allCases {
            loggers[category] = os.Logger(subsystem: subsystem, category: category.rawValue)
        }
    }

    public func write(_ entry: LogEntry) {
        guard let logger = loggers[entry.category] else { return }
        switch entry.level {
        case .debug: logger.debug("\(entry.message, privacy: .private)")
        case .info: logger.info("\(entry.message, privacy: .private)")
        case .warning: logger.warning("\(entry.message, privacy: .private)")
        case .error: logger.error("\(entry.message, privacy: .private)")
        }
    }
}

/// Appends entries to ~/Library/Logs/PersonalCoach/app.log, so problems can be diagnosed after the fact.
/// The OS log redacts messages (they are private), so this file is the readable record.
public final class FileLogSink: LogSink {
    public static var defaultURL: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/PersonalCoach/app.log")
    }
    private let handle: FileHandle?
    private let lock = NSLock()
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    public init(url: URL = FileLogSink.defaultURL, maxBytes: Int = 5_000_000) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Keep one previous file when this one grows too large.
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int), size > maxBytes {
            let old = url.deletingPathExtension().appendingPathExtension("1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    public func write(_ entry: LogEntry) {
        let line = "\(formatter.string(from: entry.date)) [\(entry.level)] \(entry.category.rawValue): \(entry.message)\n"
        lock.withLock { try? handle?.write(contentsOf: Data(line.utf8)) }
    }
}

/// Keeps the most recent entries in memory (for a future diagnostics view and for tests).
public final class MemoryLogSink: LogSink {
    private let lock = NSLock()
    private var buffer: [LogEntry] = []
    private let capacity: Int

    public init(capacity: Int = 500) { self.capacity = max(1, capacity) }

    public func write(_ entry: LogEntry) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(entry)
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
    }

    public var entries: [LogEntry] {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }
}

/// App-wide logger. Never log transcript, email or Slack content above `.debug`.
public final class AppLogger {
    public static let shared = AppLogger(sinks: [OSLogSink()])

    public var minimumLevel: LogLevel
    private let lock = NSLock()
    private var sinks: [LogSink]

    public init(minimumLevel: LogLevel = .info, sinks: [LogSink] = []) {
        self.minimumLevel = minimumLevel
        self.sinks = sinks
    }

    public func addSink(_ sink: LogSink) {
        lock.lock(); defer { lock.unlock() }
        sinks.append(sink)
    }

    public func log(_ level: LogLevel, _ category: LogCategory, _ message: @autoclosure () -> String) {
        guard level >= minimumLevel else { return }
        let entry = LogEntry(date: Date(), level: level, category: category, message: message())
        lock.lock()
        let current = sinks
        lock.unlock()
        for sink in current { sink.write(entry) }
    }

    public func debug(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.debug, category, message()) }
    public func info(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.info, category, message()) }
    public func warning(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.warning, category, message()) }
    public func error(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.error, category, message()) }
}
