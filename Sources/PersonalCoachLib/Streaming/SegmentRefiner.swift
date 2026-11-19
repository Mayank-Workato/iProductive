import Foundation

/// Re-decodes a finished segment's audio with a slower, more accurate model.
public protocol SegmentRefiner: AnyObject {
    var isAvailable: Bool { get }
    /// `samples` are mono Float at `sampleRate`. Returns the refined text (possibly empty).
    func refine(samples: [Float], sampleRate: Int, prompt: String) async throws -> String
}

/// Decides whether a refined text can replace the live engine's text. Whisper can hallucinate on short or
/// quiet audio, so a refinement that is empty, a tag, or very different in length is rejected.
public enum RefinementGuard {
    public static func choose(live: String, refined: String) -> (text: String, usedRefined: Bool) {
        let liveText = live.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = refined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty else { return (liveText, false) }
        // "[BLANK_AUDIO]", "(music)", "♪ ..." and similar non-speech tags
        if (new.hasPrefix("[") && new.hasSuffix("]")) || (new.hasPrefix("(") && new.hasSuffix(")"))
            || new.contains("♪") { return (liveText, false) }
        let liveWords = liveText.split(separator: " ").count
        let newWords = new.split(separator: " ").count
        if liveWords > 0 {
            let ratio = Double(newWords) / Double(liveWords)
            let (lo, hi) = liveWords >= 4 ? (0.5, 2.0) : (0.25, 3.0)
            guard ratio >= lo && ratio <= hi else { return (liveText, false) }
        }
        return (new, true)
    }
}

/// Refinement audio is padded on both sides, and segment ranges from the live engine are approximate, so a
/// refined segment can begin with the last words of the previous one. Drop that repeated lead-in.
public enum OverlapTrimmer {
    private static func normalized(_ w: Substring) -> String {
        w.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
    }

    /// `live` is the engine's own text for this segment: if it also starts with the repeated words, they are
    /// really there (for example "Exactly right." then "Right, thanks"), so nothing is trimmed.
    public static func trimLeading(refined: String, previous: String?, live: String? = nil, maxWords: Int = 4) -> String {
        guard let previous, !previous.isEmpty else { return refined }
        let words = refined.split(separator: " ")
        let prev = previous.split(separator: " ").map(normalized)
        guard words.count > 1, !prev.isEmpty else { return refined }
        for k in stride(from: min(maxWords, prev.count, words.count - 1), through: 1, by: -1) {
            let tail = Array(prev.suffix(k))
            let head = words.prefix(k).map(normalized)
            guard tail == head, !tail.contains("") else { continue }
            if let live {
                let liveHead = live.split(separator: " ").prefix(k).map(normalized)
                if liveHead == head { return refined }
            }
            return words.dropFirst(k).joined(separator: " ")
        }
        return refined
    }
}

public enum WhisperServerError: Error, Equatable {
    case badResponse(String)
    case notRunning
}

/// Talks to a local `whisper-server` (whisper.cpp) over HTTP on 127.0.0.1.
public final class WhisperServerRefiner: SegmentRefiner {
    private let baseURL: URL
    private let language: String
    private let session: URLSession
    public var isAvailable: Bool { available() }
    private let available: () -> Bool

    public init(baseURL: URL, language: String = "en", requestTimeout: TimeInterval = 15,
                isAvailable: @escaping () -> Bool = { true }) {
        self.baseURL = baseURL
        self.language = language
        self.available = isAvailable
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        self.session = URLSession(configuration: config)
    }

    public func refine(samples: [Float], sampleRate: Int, prompt: String) async throws -> String {
        let boundary = "pc-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("temperature", "0.0")
        field("response_format", "json")
        field("language", language)
        if !prompt.isEmpty { field("prompt", prompt) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(WAVEncoder.encode(samples: samples, sampleRate: sampleRate))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: baseURL.appendingPathComponent("inference"))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, _) = try await session.data(for: request)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String else {
            throw WhisperServerError.badResponse(String(data: data.prefix(200), encoding: .utf8) ?? "")
        }
        // whisper-server wraps long text with newlines; collapse all whitespace runs.
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
