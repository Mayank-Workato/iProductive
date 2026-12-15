import Foundation
import PCChannel

/// Reads files the other apps cannot reach without their own macOS permission (folders under
/// ~/Documents). Only the folders listed in `roots` are served, so this is not a general way
/// around macOS privacy controls.
///
///   files.list {folder}                 -> {files: [names]}   (regular files only)
///   files.read {path, offset, length}   -> {eof, size} + bytes (at most 8 MiB per call)
enum FileAccess {
    static let maxRead = 8 << 20
    nonisolated(unsafe) static var testing = false

    static var roots: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var r = ["\(home)/Documents/MeetingRecordings",
                 "\(home)/Library/Application Support/PersonalCoach"]
        // Extra folders for tests only: honoured only with a test home (--home or PC_HOME).
        if testing, let extra = ProcessInfo.processInfo.environment["PC_FILE_ROOTS"] {
            r += extra.split(separator: ":").map(String.init)
        }
        return r.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
    }

    /// The resolved path, if it is inside an allowed folder.
    static func allowed(_ path: String) -> String? {
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        for root in roots where resolved == root || resolved.hasPrefix(root + "/") {
            return resolved
        }
        return nil
    }

    static func register(_ server: PCServer) {
        testing = server.paths.testing
        server.handle("files.list") { body, _ in
            guard let folder = body["folder"] as? String, let dir = allowed(folder) else {
                throw PCChannelError("forbidden", "folder is outside the allowed folders")
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
                throw PCChannelError("not_found", "no such folder")
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: dir).filter { name in
                var d: ObjCBool = false
                return FileManager.default.fileExists(atPath: dir + "/" + name, isDirectory: &d) && !d.boolValue
            }.sorted()
            return (["files": names], Data())
        }

        server.handle("files.read") { body, _ in
            guard let path = body["path"] as? String, let file = allowed(path) else {
                throw PCChannelError("forbidden", "file is outside the allowed folders")
            }
            let offset = (body["offset"] as? NSNumber)?.uint64Value ?? 0
            let length = min((body["length"] as? NSNumber)?.intValue ?? maxRead, maxRead)
            guard let h = FileHandle(forReadingAtPath: file) else { throw PCChannelError("not_found", "no such file") }
            defer { try? h.close() }
            let size = try h.seekToEnd()
            try h.seek(toOffset: min(offset, size))
            let data = try h.read(upToCount: length) ?? Data()
            return (["eof": offset + UInt64(data.count) >= size, "size": size], data)
        }
    }
}
