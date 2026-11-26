import Foundation
import Darwin

/// Tools shipped inside the app bundle (Contents/Helpers), see scripts/bundle-whisper.sh.
public enum BundledTools {
    public static func path(_ name: String, in bundle: Bundle = .main) -> String? {
        let url = bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url.path : nil
    }
}

/// Launches and supervises a local `whisper-server` (whisper.cpp) bound to 127.0.0.1 on a free port.
/// Model: large-v3-turbo q5_0 (same accuracy as the full model at a third of the memory; Phase 1 spike).
public final class WhisperServerProcess {
    public static let modelFileName = "ggml-large-v3-turbo-q5_0.bin"
    /// The copy bundled inside the app comes first, so other Macs need no Homebrew; Homebrew is the fallback
    /// (development builds, or a build made without whisper-cpp installed).
    public static var binaryCandidates: [String] {
        [BundledTools.path("whisper-server"), "/opt/homebrew/bin/whisper-server", "/usr/local/bin/whisper-server"]
            .compactMap { $0 }
    }

    public private(set) var baseURL: URL?
    private var process: Process?
    private let lock = NSLock()

    public init() {}

    /// `PERSONALCOACH_WHISPER_MODEL` overrides the default location in Application Support.
    public static var modelURL: URL {
        if let override = ProcessInfo.processInfo.environment["PERSONALCOACH_WHISPER_MODEL"] {
            return URL(fileURLWithPath: override)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PersonalCoach/models/\(modelFileName)")
    }

    public static var binaryPath: String? {
        binaryCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static var isInstalled: Bool {
        binaryPath != nil && FileManager.default.fileExists(atPath: modelURL.path)
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return process?.isRunning ?? false
    }

    /// Starts the server and waits until it answers. Throws if it cannot be started.
    public func start(threads: Int = 8, readyTimeout: TimeInterval = 30) async throws {
        guard let binary = Self.binaryPath else {
            throw TranscriptionError.serviceUnavailable("whisper-server not found (brew install whisper-cpp)")
        }
        guard FileManager.default.fileExists(atPath: Self.modelURL.path) else {
            throw TranscriptionError.modelNotFound(Self.modelURL.path)
        }
        let port = try Self.freePort()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["-m", Self.modelURL.path, "--host", "127.0.0.1", "--port", String(port),
                       "-t", String(threads), "-l", "en"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        Self.reapOrphans()
        try p.run()
        lock.withLock { process = p }
        Self.recordPID(p.processIdentifier, add: true)

        let url = URL(string: "http://127.0.0.1:\(port)")!
        let deadline = Date().addingTimeInterval(readyTimeout)
        while Date() < deadline {
            guard p.isRunning else { throw TranscriptionError.serviceUnavailable("whisper-server exited during startup") }
            var request = URLRequest(url: url)
            request.timeoutInterval = 1
            if (try? await URLSession.shared.data(for: request)) != nil {
                baseURL = url
                AppLogger.shared.log(.info, .transcription, "whisper-server ready on port \(port)")
                return
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        stop()
        throw TranscriptionError.serviceUnavailable("whisper-server did not become ready in \(Int(readyTimeout))s")
    }

    public func stop() {
        lock.lock(); let p = process; process = nil; lock.unlock()
        if let p {
            if p.isRunning { p.terminate() }
            Self.recordPID(p.processIdentifier, add: false)
        }
        baseURL = nil
    }

    // MARK: - Orphans

    /// Servers we launched, so ones left behind by a crash or force-quit can be cleaned up later.
    /// Tests point this at a temporary file so they never touch the real one.
    public static var pidFileOverride: URL?
    static var pidFileURL: URL {
        if let pidFileOverride { return pidFileOverride }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PersonalCoach/whisper-server.pids")
    }
    private static let pidLock = NSLock()

    private static func readPIDs() -> [pid_t] {
        ((try? String(contentsOf: pidFileURL, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
    }

    private static func writePIDs(_ pids: [pid_t]) {
        try? FileManager.default.createDirectory(at: pidFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? pids.map(String.init).joined(separator: "\n").write(to: pidFileURL, atomically: true, encoding: .utf8)
    }

    public static func recordPID(_ pid: pid_t, add: Bool) {
        pidLock.withLock {
            var pids = readPIDs().filter { $0 != pid }
            if add { pids.append(pid) }
            writePIDs(pids)
        }
    }

    /// Kills recorded whisper-server processes whose parent has died (re-parented to launchd).
    /// A server still owned by a live PersonalCoach process is left alone.
    public static func reapOrphans() {
        pidLock.withLock {
            var keep: [pid_t] = []
            for pid in readPIDs() {
                guard isWhisperServer(pid) else { continue }   // gone, or the pid was reused by something else
                if parentPID(of: pid) == 1 {
                    kill(pid, SIGTERM)
                    AppLogger.shared.log(.info, .transcription, "Stopped orphaned whisper-server \(pid)")
                } else {
                    keep.append(pid)
                }
            }
            writePIDs(keep)
        }
    }

    private static func isWhisperServer(_ pid: pid_t) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return String(cString: buffer).hasSuffix("/whisper-server")
    }

    private static func parentPID(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return -1 }
        return pid_t(info.pbi_ppid)
    }

    deinit { stop() }

    public static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TranscriptionError.serviceUnavailable("no socket") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw TranscriptionError.serviceUnavailable("could not bind a free port") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard got == 0 else { throw TranscriptionError.serviceUnavailable("could not read port") }
        return UInt16(bigEndian: addr.sin_port)
    }
}
