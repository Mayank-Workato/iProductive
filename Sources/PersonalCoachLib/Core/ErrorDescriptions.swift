import Foundation

// Readable messages for errors the app shows to the user. Without these, `localizedDescription` is
// "The operation couldn't be completed. (… error 2.)" and the actual reason is lost.

extension TranscriptionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .serviceUnavailable(let why): return "Transcription service unavailable: \(why)"
        case .audioFileNotFound(let path): return "Audio file not found: \(path)"
        case .transcriptionFailed(let why): return why
        case .modelNotFound(let what): return "Speech model not found: \(what)"
        }
    }
}

extension AudioExtractionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .sourceFileNotFound(let path): return "Recording not found: \(path)"
        case .noAudioTrack: return "The recording has no audio track"
        case .readFailed(let why): return "Could not read the recording: \(why)"
        case .writeFailed(let why): return "Could not write the audio file: \(why)"
        }
    }
}

extension SummarizationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .apiKeyMissing: return "No API key is set for summaries"
        case .apiError(let why): return "Summary request failed: \(why)"
        case .invalidResponse(let why): return "Unexpected summary response: \(why)"
        case .emptyTranscript: return "The transcript is empty, so there is nothing to summarize"
        }
    }
}

extension RecordingError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .screenCaptureNotAvailable: return "Screen capture is not available"
        case .noDisplayFound: return "No display found to record"
        case .alreadyRecording: return "A recording is already running"
        case .notRecording: return "No recording is running"
        case .captureFailedToStart(let why): return "Recording could not start: \(why)"
        case .writeFailed(let why): return "Could not write the recording: \(why)"
        case .microphoneNotAvailable: return "No microphone is available"
        case .configurationError(let why): return "Recording settings problem: \(why)"
        }
    }
}
