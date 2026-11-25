import Foundation
import Speech

/// Fallback transcription using Apple's SFSpeechRecognizer
public final class AppleSpeechTranscriber: TranscriptionServiceProtocol {
    public let name = "Apple Speech"

    private let locale: Locale

    public init(locale: Locale = .current) {
        self.locale = locale
    }

    public var isAvailable: Bool {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { return false }
        return recognizer.isAvailable
    }

    public func transcribe(audioURL: URL) async throws -> TranscriptionResult {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw TranscriptionError.audioFileNotFound(audioURL.path)
        }

        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw TranscriptionError.serviceUnavailable("Apple Speech Recognition not available")
        }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        // Local-only: never send meeting audio to Apple's servers.
        guard recognizer.supportsOnDeviceRecognition else {
            throw TranscriptionError.serviceUnavailable("On-device speech recognition is not available for \(locale.identifier)")
        }
        request.requiresOnDeviceRecognition = true

        return try await withCheckedThrowingContinuation { continuation in
            recognizer.recognitionTask(with: request) { result, error in
                if let error = error {
                    continuation.resume(throwing: TranscriptionError.transcriptionFailed(error.localizedDescription))
                    return
                }

                guard let result = result, result.isFinal else { return }

                let segments = result.bestTranscription.segments.map { segment in
                    TranscriptSegment(
                        startTime: segment.timestamp,
                        endTime: segment.timestamp + segment.duration,
                        text: segment.substring
                    )
                }

                let transcriptionResult = TranscriptionResult(
                    fullText: result.bestTranscription.formattedString,
                    segments: segments,
                    language: self.locale.identifier
                )
                continuation.resume(returning: transcriptionResult)
            }
        }
    }
}
