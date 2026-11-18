import Foundation

/// A single segment of a transcript with timing
public struct TranscriptSegment: Codable, Equatable {
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let text: String

    public init(startTime: TimeInterval, endTime: TimeInterval, text: String) {
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
    }

    /// Formatted time range string (e.g., "00:01:30 - 00:02:15")
    public var formattedTimeRange: String {
        "\(Self.formatTime(startTime)) - \(Self.formatTime(endTime))"
    }

    private static func formatTime(_ time: TimeInterval) -> String {
        let hours = Int(time) / 3600
        let minutes = (Int(time) % 3600) / 60
        let seconds = Int(time) % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }
}

/// Result of a transcription
public struct TranscriptionResult: Equatable {
    public let fullText: String
    public let segments: [TranscriptSegment]
    public let language: String?
    public let duration: TimeInterval?

    public init(fullText: String, segments: [TranscriptSegment], language: String? = nil, duration: TimeInterval? = nil) {
        self.fullText = fullText
        self.segments = segments
        self.language = language
        self.duration = duration
    }
}

/// Protocol for transcription backends (testable)
public protocol TranscriptionServiceProtocol {
    var isAvailable: Bool { get }
    var name: String { get }
    func transcribe(audioURL: URL) async throws -> TranscriptionResult
}

/// Transcription errors
public enum TranscriptionError: Error, Equatable {
    case serviceUnavailable(String)
    case audioFileNotFound(String)
    case transcriptionFailed(String)
    case modelNotFound(String)
}
