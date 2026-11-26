import Foundation

/// Represents a recorded meeting with metadata
public struct MeetingRecord: Codable, Equatable, Identifiable {
    public let id: UUID
    public let meetingApp: String
    public var meetingTitle: String
    public let startDate: Date
    public var endDate: Date?
    public var duration: TimeInterval?

    /// File paths (relative to the meeting folder)
    public let recordingFileName: String
    public var transcriptFileName: String?
    public var summaryFileName: String?

    /// Absolute folder path
    public let folderPath: String

    /// Processing state
    public var processingState: ProcessingState

    public init(
        id: UUID = UUID(),
        meetingApp: String,
        meetingTitle: String,
        startDate: Date,
        endDate: Date? = nil,
        duration: TimeInterval? = nil,
        recordingFileName: String = "recording.mp4",
        transcriptFileName: String? = nil,
        summaryFileName: String? = nil,
        folderPath: String,
        processingState: ProcessingState = .recorded
    ) {
        self.id = id
        self.meetingApp = meetingApp
        self.meetingTitle = meetingTitle
        self.startDate = startDate
        self.endDate = endDate
        self.duration = duration
        self.recordingFileName = recordingFileName
        self.transcriptFileName = transcriptFileName
        self.summaryFileName = summaryFileName
        self.folderPath = folderPath
        self.processingState = processingState
    }

    /// Full path to the recording file
    public var recordingURL: URL {
        URL(fileURLWithPath: folderPath).appendingPathComponent(recordingFileName)
    }

    /// Full path to the transcript file, if available
    public var transcriptURL: URL? {
        transcriptFileName.map { URL(fileURLWithPath: folderPath).appendingPathComponent($0) }
    }

    /// Full path to the summary file, if available
    public var summaryURL: URL? {
        summaryFileName.map { URL(fileURLWithPath: folderPath).appendingPathComponent($0) }
    }

    /// Formatted date string for display
    public var formattedDate: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: startDate)
    }

    /// Formatted duration for display
    public var formattedDuration: String? {
        guard let duration = duration else { return nil }
        let hours = Int(duration) / 3600
        let minutes = (Int(duration) % 3600) / 60
        let seconds = Int(duration) % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Processing state of a meeting recording
public enum ProcessingState: String, Codable, Equatable {
    case recorded
    case transcribing
    case transcribed
    case summarizing
    case completed
    case failed
}
