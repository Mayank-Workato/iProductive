import Foundation

/// Orchestrates the post-processing pipeline: extract audio → transcribe → summarize → save
public final class PostProcessingPipeline {
    public enum PipelineState: Equatable {
        case idle
        case extractingAudio
        case transcribing
        case summarizing
        case saving
        case completed
        case failed(String)
    }

    public private(set) var state: PipelineState = .idle

    /// Callbacks
    public var onStateChanged: ((PipelineState) -> Void)?

    private let audioExtractor: AudioExtracting
    private let transcriber: TranscriptionServiceProtocol
    private let fallbackTranscriber: TranscriptionServiceProtocol?
    private let summarizer: SummarizationServiceProtocol?
    private let storage: RecordingStoring

    public init(
        audioExtractor: AudioExtracting,
        transcriber: TranscriptionServiceProtocol,
        fallbackTranscriber: TranscriptionServiceProtocol? = nil,
        summarizer: SummarizationServiceProtocol? = nil,
        storage: RecordingStoring
    ) {
        self.audioExtractor = audioExtractor
        self.transcriber = transcriber
        self.fallbackTranscriber = fallbackTranscriber
        self.summarizer = summarizer
        self.storage = storage
    }

    /// Process a recording: extract audio, transcribe, optionally summarize
    public func process(record: MeetingRecord) async -> PostProcessingResult {
        let folderURL = URL(fileURLWithPath: record.folderPath)
        let videoURL = record.recordingURL
        let audioURL = folderURL.appendingPathComponent("audio.wav")
        let transcriptTextURL = storage.transcriptURL(in: folderURL)
        let transcriptJSONURL = folderURL.appendingPathComponent("transcript.json")
        let summaryURL = storage.summaryURL(in: folderURL)

        // Step 1: Extract audio
        updateState(.extractingAudio)
        do {
            try await audioExtractor.extractAudio(from: videoURL, to: audioURL)
        } catch {
            let msg = "Audio extraction failed: \(error.localizedDescription)"
            updateState(.failed(msg))
            return PostProcessingResult(success: false, error: msg)
        }

        // Step 2: Transcribe
        updateState(.transcribing)
        // Try the primary, then the fallback, both when unavailable and when the primary fails.
        var transcription: TranscriptionResult?
        var lastError: Error?
        for service in [transcriber, fallbackTranscriber].compactMap({ $0 }) where service.isAvailable {
            do {
                transcription = try await service.transcribe(audioURL: audioURL)
                break
            } catch {
                lastError = error
            }
        }
        guard let transcription else {
            let msg = lastError.map { "Transcription failed: \($0.localizedDescription)" } ?? "No transcription service available"
            updateState(.failed(msg))
            return PostProcessingResult(success: false, error: msg)
        }

        // Step 3: Save transcript
        updateState(.saving)
        do {
            try transcription.fullText.write(to: transcriptTextURL, atomically: true, encoding: .utf8)
            let segmentData = try JSONEncoder().encode(transcription.segments)
            try segmentData.write(to: transcriptJSONURL, options: .atomic)
        } catch {
            let msg = "Failed to save transcript: \(error.localizedDescription)"
            updateState(.failed(msg))
            return PostProcessingResult(success: false, error: msg)
        }

        // Step 4: Summarize (optional)
        var summarization: SummarizationResult?
        if let summarizer = summarizer {
            updateState(.summarizing)
            do {
                summarization = try await summarizer.summarize(transcript: transcription.fullText)
                try summarization?.markdownString.write(to: summaryURL, atomically: true, encoding: .utf8)
            } catch {
                // Summarization failure is non-fatal
                summarization = nil
            }
        }

        updateState(.completed)
        return PostProcessingResult(
            success: true,
            transcription: transcription,
            summarization: summarization,
            transcriptURL: transcriptTextURL,
            summaryURL: summarization != nil ? summaryURL : nil
        )
    }

    private func updateState(_ newState: PipelineState) {
        state = newState
        onStateChanged?(newState)
    }
}

/// Result of the post-processing pipeline
public struct PostProcessingResult: Equatable {
    public let success: Bool
    public let error: String?
    public let transcription: TranscriptionResult?
    public let summarization: SummarizationResult?
    public let transcriptURL: URL?
    public let summaryURL: URL?

    public init(
        success: Bool,
        error: String? = nil,
        transcription: TranscriptionResult? = nil,
        summarization: SummarizationResult? = nil,
        transcriptURL: URL? = nil,
        summaryURL: URL? = nil
    ) {
        self.success = success
        self.error = error
        self.transcription = transcription
        self.summarization = summarization
        self.transcriptURL = transcriptURL
        self.summaryURL = summaryURL
    }
}
