import Foundation

/// Launches and supervises a local `whisper-server` (whisper.cpp) bound to 127.0.0.1 on a free port.
/// Model: large-v3-turbo q5_0 (same accuracy as the full model at a third of the memory; Phase 1 spike).
public final class WhisperServerProcess {
    public static let modelFileName = "ggml-large-v3-turbo-q5_0.bin"
    public static let binaryCandidates = ["/opt/homebrew/bin/whisper-server", "/usr/local/bin/whisper-server"]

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
        try p.run()
        lock.withLock { process = p }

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
        if p?.isRunning == true { p?.terminate() }
        baseURL = nil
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
