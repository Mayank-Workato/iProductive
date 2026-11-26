import Foundation

/// On-device transcription using whisper.cpp via command-line process
/// Downloads the model on first use to ~/Library/Application Support/PersonalCoach/models/
public final class WhisperTranscriber: TranscriptionServiceProtocol {
    public let name = "Whisper (Local)"

    private let modelName: String
    private let modelsDirectory: URL
    private let whisperBinaryPath: String?
    /// Other models to use when `modelName` is not present. In the app this is the live transcriber's
    /// large-v3-turbo model, so the batch pass works without a second download.
    private let fallbackModelURLs: [URL]
    private let glossaryPrompt: String

    public init(
        modelName: String = "ggml-base.bin",
        modelsDirectory: URL? = nil,
        whisperBinaryPath: String? = nil,
        fallbackModelURLs: [URL]? = nil,
        glossaryPrompt: String? = nil
    ) {
        self.modelName = modelName
        self.whisperBinaryPath = whisperBinaryPath
        self.fallbackModelURLs = fallbackModelURLs ?? (modelsDirectory == nil ? [WhisperServerProcess.modelURL] : [])
        self.glossaryPrompt = glossaryPrompt ?? (modelsDirectory == nil ? Glossary.load().whisperPrompt() : "")
        if let dir = modelsDirectory {
            self.modelsDirectory = dir
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.modelsDirectory = appSupport
                .appendingPathComponent("PersonalCoach")
                .appendingPathComponent("models")
        }
    }

    /// Homebrew's whisper.cpp 1.8+ installs `whisper-cli`; older builds installed `whisper-cpp`.
    static var candidateBinaryPaths: [String] { [BundledTools.path("whisper-cli")].compactMap { $0 } + [
        "/opt/homebrew/bin/whisper-cli",
        "/usr/local/bin/whisper-cli",
        "/opt/homebrew/bin/whisper-cpp",
        "/usr/local/bin/whisper-cpp",
    ] }

    /// Needs both the binary and a model; otherwise the pipeline moves on to its fallback transcriber.
    public var isAvailable: Bool {
        let hasBinary: Bool
        if let path = whisperBinaryPath {
            hasBinary = FileManager.default.fileExists(atPath: path)
        } else {
            hasBinary = resolvedBinaryPath != nil
        }
        return hasBinary && isModelDownloaded
    }

    public var modelURL: URL {
        modelsDirectory.appendingPathComponent(modelName)
    }

    /// The model that will actually be used: `modelURL` if present, else the first fallback that exists.
    public var resolvedModelURL: URL? {
        ([modelURL] + fallbackModelURLs).first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public var isModelDownloaded: Bool {
        resolvedModelURL != nil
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

        guard let model = resolvedModelURL else {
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
        var arguments = [
            "-m", model.path,
            "-f", audioURL.path,
            "--output-json",
            "-of", audioURL.deletingPathExtension().path,
            "--language", "auto",
        ]
        if !glossaryPrompt.isEmpty { arguments += ["--prompt", glossaryPrompt] }
        process.arguments = arguments

        // Output goes to a log file, not a Pipe: whisper-cli prints every segment, and a Pipe that is only read
        // after exit fills up (64 KB) on long meetings, blocking whisper-cli forever.
        let logURL = audioURL.deletingLastPathComponent().appendingPathComponent("whisper.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        process.standardOutput = log
        process.standardError = log

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in c.resume() }
            do { try process.run() } catch { process.terminationHandler = nil; c.resume(throwing: error) }
        }

        guard process.terminationStatus == 0 else {
            let tail = ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").suffix(2_000)
            throw TranscriptionError.transcriptionFailed("whisper-cli exited with code \(process.terminationStatus): \(tail)")
        }

        // Parse JSON output
        return try parseWhisperJSON(at: outputFile)
    }

    private var resolvedBinaryPath: String? {
        if let path = whisperBinaryPath, FileManager.default.fileExists(atPath: path) {
            return path
        }
        return Self.candidateBinaryPaths.first { FileManager.default.fileExists(atPath: $0) }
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
