import Foundation

/// On-device transcription using whisper.cpp via command-line process
/// Downloads the model on first use to ~/Library/Application Support/PersonalCoach/models/
public final class WhisperTranscriber: TranscriptionServiceProtocol {
    public let name = "Whisper (Local)"

    private let modelName: String
    private let modelsDirectory: URL
    private let whisperBinaryPath: String?

    public init(
        modelName: String = "ggml-base.bin",
        modelsDirectory: URL? = nil,
        whisperBinaryPath: String? = nil
    ) {
        self.modelName = modelName
        self.whisperBinaryPath = whisperBinaryPath
        if let dir = modelsDirectory {
            self.modelsDirectory = dir
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.modelsDirectory = appSupport
                .appendingPathComponent("PersonalCoach")
                .appendingPathComponent("models")
        }
    }

    public var isAvailable: Bool {
        // Check if whisper binary exists
        if let path = whisperBinaryPath {
            return FileManager.default.fileExists(atPath: path)
        }
        // Check common locations
        let commonPaths = [
            "/usr/local/bin/whisper-cpp",
            "/opt/homebrew/bin/whisper-cpp",
        ]
        return commonPaths.contains { FileManager.default.fileExists(atPath: $0) }
    }

    public var modelURL: URL {
        modelsDirectory.appendingPathComponent(modelName)
    }

    public var isModelDownloaded: Bool {
        FileManager.default.fileExists(atPath: modelURL.path)
    }

    /// Download the whisper model if not already present
    public func downloadModelIfNeeded() async throws {
        guard !isModelDownloaded else { return }

        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        let baseURL = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main"
        guard let downloadURL = URL(string: "\(baseURL)/\(modelName)") else {
            throw TranscriptionError.modelNotFound("Invalid model URL for \(modelName)")
        }

        let (tempURL, response) = try await URLSession.shared.download(from: downloadURL)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw TranscriptionError.modelNotFound("Failed to download model: HTTP error")
        }

        try FileManager.default.moveItem(at: tempURL, to: modelURL)
    }

    public func transcribe(audioURL: URL) async throws -> TranscriptionResult {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw TranscriptionError.audioFileNotFound(audioURL.path)
        }

        guard isAvailable else {
            throw TranscriptionError.serviceUnavailable("whisper-cpp binary not found")
        }

        guard isModelDownloaded else {
            throw TranscriptionError.modelNotFound("Model \(modelName) not downloaded")
        }

        let binaryPath = resolvedBinaryPath
        guard let binaryPath = binaryPath else {
            throw TranscriptionError.serviceUnavailable("whisper-cpp binary not found")
        }

        // Run whisper-cpp and capture output
        let outputFile = audioURL.deletingPathExtension().appendingPathExtension("json")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binaryPath)
        process.arguments = [
            "-m", modelURL.path,
            "-f", audioURL.path,
            "--output-json",
            "-of", audioURL.deletingPathExtension().path,
            "--language", "auto",
        ]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw TranscriptionError.transcriptionFailed("whisper-cpp exited with code \(process.terminationStatus): \(output)")
        }

        // Parse JSON output
        return try parseWhisperJSON(at: outputFile)
    }

    private var resolvedBinaryPath: String? {
        if let path = whisperBinaryPath, FileManager.default.fileExists(atPath: path) {
            return path
        }
        let commonPaths = [
            "/usr/local/bin/whisper-cpp",
            "/opt/homebrew/bin/whisper-cpp",
        ]
        return commonPaths.first { FileManager.default.fileExists(atPath: $0) }
    }

    private func parseWhisperJSON(at url: URL) throws -> TranscriptionResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TranscriptionError.transcriptionFailed("Output JSON not found at \(url.path)")
        }

        let data = try Data(contentsOf: url)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard let transcription = json?["transcription"] as? [[String: Any]] else {
            throw TranscriptionError.transcriptionFailed("Invalid whisper JSON format")
        }

        var segments: [TranscriptSegment] = []
        var fullText = ""

        for item in transcription {
            guard let text = item["text"] as? String else { continue }

            let startMs = (item["offsets"] as? [String: Any])?["from"] as? Int ?? 0
            let endMs = (item["offsets"] as? [String: Any])?["to"] as? Int ?? 0

            let segment = TranscriptSegment(
                startTime: Double(startMs) / 1000.0,
                endTime: Double(endMs) / 1000.0,
                text: text.trimmingCharacters(in: .whitespaces)
            )
            segments.append(segment)
            fullText += text
        }

        let language: String?
        if let resultDict = json?["result"] as? [String: Any] {
            language = resultDict["language"] as? String
        } else {
            language = nil
        }

        return TranscriptionResult(
            fullText: fullText.trimmingCharacters(in: .whitespacesAndNewlines),
            segments: segments,
            language: language
        )
    }
}
