import Foundation

/// Protocol for managing recording file storage (testable)
public protocol RecordingStoring {
    var baseDirectory: URL { get }
    func createMeetingFolder(app: String, title: String, date: Date) throws -> URL
    func recordingURL(in folder: URL) -> URL
    func transcriptURL(in folder: URL) -> URL
    func summaryURL(in folder: URL) -> URL
    func metadataURL(in folder: URL) -> URL
    func listRecordingFolders() throws -> [URL]
    func deleteRecording(at folder: URL) throws
    func diskUsage(at folder: URL) throws -> UInt64
}

/// Manages file paths and folder creation for recordings
public final class RecordingStorage: RecordingStoring {
    public let baseDirectory: URL

    private let fileManager: FileManager

    public init(baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let base = baseDirectory {
            self.baseDirectory = base
        } else {
            let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.baseDirectory = docs.appendingPathComponent("MeetingRecordings")
        }
    }

    /// Creates a dated subfolder for a meeting recording
    /// Structure: baseDir/YYYY-MM-DD/AppName-Title-HHmm/
    public func createMeetingFolder(app: String, title: String, date: Date) throws -> URL {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let dateFolder = dateFormatter.string(from: date)

        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HHmm"
        let timeStr = timeFormatter.string(from: date)

        let sanitizedApp = sanitizeFileName(app)
        let sanitizedTitle = sanitizeFileName(title)
        let meetingFolder = sanitizedTitle.isEmpty
            ? "\(sanitizedApp)-Meeting-\(timeStr)"
            : "\(sanitizedApp)-\(sanitizedTitle)-\(timeStr)"

        // Two recordings with the same title in the same minute must not share a folder: the second would
        // overwrite the first one's recording.mp4. Add a counter until the name is free.
        let dayURL = baseDirectory.appendingPathComponent(dateFolder)
        var folderURL = dayURL.appendingPathComponent(meetingFolder)
        var counter = 2
        while fileManager.fileExists(atPath: folderURL.path) {
            folderURL = dayURL.appendingPathComponent("\(meetingFolder)-\(counter)")
            counter += 1
        }
        try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
        return folderURL
    }

    public func recordingURL(in folder: URL) -> URL {
        folder.appendingPathComponent("recording.mp4")
    }

    public func transcriptURL(in folder: URL) -> URL {
        folder.appendingPathComponent("transcript.txt")
    }

    public func summaryURL(in folder: URL) -> URL {
        folder.appendingPathComponent("summary.md")
    }

    public func metadataURL(in folder: URL) -> URL {
        folder.appendingPathComponent("metadata.json")
    }

    /// Lists all recording folders (date folders containing meeting subfolders)
    public func listRecordingFolders() throws -> [URL] {
        guard fileManager.fileExists(atPath: baseDirectory.path) else { return [] }

        let dateFolders = try fileManager.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ).filter { url in
            var isDir: ObjCBool = false
            return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }

        var meetingFolders: [URL] = []
        for dateFolder in dateFolders {
            let subfolders = try fileManager.contentsOfDirectory(
                at: dateFolder,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ).filter { url in
                var isDir: ObjCBool = false
                return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }
            meetingFolders.append(contentsOf: subfolders)
        }

        return meetingFolders.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Delete a recording folder and all its contents
    public func deleteRecording(at folder: URL) throws {
        guard fileManager.fileExists(atPath: folder.path) else { return }
        try fileManager.removeItem(at: folder)

        // Clean up empty date folder
        let dateFolder = folder.deletingLastPathComponent()
        let remaining = try? fileManager.contentsOfDirectory(atPath: dateFolder.path)
        if remaining?.isEmpty == true {
            try? fileManager.removeItem(at: dateFolder)
        }
    }

    /// Total disk usage of a folder in bytes
    public func diskUsage(at folder: URL) throws -> UInt64 {
        guard fileManager.fileExists(atPath: folder.path) else { return 0 }
        var totalSize: UInt64 = 0
        let contents = try fileManager.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        for file in contents {
            let attrs = try file.resourceValues(forKeys: [.fileSizeKey])
            totalSize += UInt64(attrs.fileSize ?? 0)
        }
        return totalSize
    }

    /// Sanitize a string for use as a folder name
    private func sanitizeFileName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let sanitized = name.unicodeScalars.filter { allowed.contains($0) }
        let result = String(String.UnicodeScalarView(sanitized))
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ", with: "-")
        // Limit length
        if result.count > 50 {
            return String(result.prefix(50))
        }
        return result
    }
}
