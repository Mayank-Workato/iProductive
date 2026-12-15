import Foundation

/// Where the apps keep their sockets. Mirrors python/pc_common/paths.py.
public struct PCPaths: Sendable {
    public static let apps = ["iosservice", "istore", "icapture", "iparse", "ibrain", "iconnect"]
    public static let maxSocketPath = 100

    public let base: URL
    public let testing: Bool

    public init(home: String? = nil) {
        if let home {
            base = URL(fileURLWithPath: home)
            testing = true
        } else if let env = ProcessInfo.processInfo.environment["PC_HOME"], !env.isEmpty {
            base = URL(fileURLWithPath: env)
            testing = true
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/PersonalCoach")
            testing = false
        }
    }

    public var run: URL {
        let preferred = base.appendingPathComponent("run")
        if preferred.appendingPathComponent("iosservice.sock").path.utf8.count <= Self.maxSocketPath {
            return preferred
        }
        return URL(fileURLWithPath: "/tmp/pc-\(getuid())")
    }

    public var logs: URL {
        testing ? base.appendingPathComponent("logs")
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PersonalCoach")
    }

    public func socket(_ app: String) -> URL { run.appendingPathComponent("\(app).sock") }

    @discardableResult
    public func ensureRunDir() throws -> URL {
        let d = run
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var st = stat()
        guard stat(d.path, &st) == 0, st.st_uid == getuid() else {
            throw PCChannelError("unavailable", "\(d.path) is not owned by this user")
        }
        if st.st_mode & 0o777 != 0o700 { chmod(d.path, 0o700) }
        return d
    }
}
