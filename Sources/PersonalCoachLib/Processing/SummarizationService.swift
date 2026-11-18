import Foundation

/// Result of meeting summarization
public struct SummarizationResult: Equatable {
    public let summary: String
    public let keyPoints: [String]
    public let actionItems: [String]
    public let decisions: [String]

    public init(summary: String, keyPoints: [String], actionItems: [String], decisions: [String]) {
        self.summary = summary
        self.keyPoints = keyPoints
        self.actionItems = actionItems
        self.decisions = decisions
    }

    /// Render as Markdown
    public var markdownString: String {
        var md = "# Meeting Summary\n\n"
        md += summary + "\n\n"

        if !keyPoints.isEmpty {
            md += "## Key Points\n\n"
            for point in keyPoints {
                md += "- \(point)\n"
            }
            md += "\n"
        }

        if !actionItems.isEmpty {
            md += "## Action Items\n\n"
            for item in actionItems {
                md += "- [ ] \(item)\n"
            }
            md += "\n"
        }

        if !decisions.isEmpty {
            md += "## Decisions\n\n"
            for decision in decisions {
                md += "- \(decision)\n"
            }
            md += "\n"
        }

        return md
    }
}

/// Protocol for summarization backends (testable)
public protocol SummarizationServiceProtocol {
    func summarize(transcript: String) async throws -> SummarizationResult
}

/// Summarization errors
public enum SummarizationError: Error, Equatable {
    case apiKeyMissing
    case apiError(String)
    case invalidResponse(String)
    case emptyTranscript
}

/// Summarizes meeting transcripts using the Claude API
public final class ClaudeSummarizer: SummarizationServiceProtocol {
    private let apiKey: String
    private let model: String
    private let baseURL: String
    private let urlSession: URLSession

    public init(
        apiKey: String,
        model: String = "claude-sonnet-4-20250514",
        baseURL: String = "https://api.anthropic.com",
        urlSession: URLSession = .shared
    ) {
        self.apiKey = apiKey
        self.model = model
        self.baseURL = baseURL
        self.urlSession = urlSession
    }

    public func summarize(transcript: String) async throws -> SummarizationResult {
        guard !apiKey.isEmpty else {
            throw SummarizationError.apiKeyMissing
        }

        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SummarizationError.emptyTranscript
        }

        let prompt = buildPrompt(transcript: transcript)

        guard let url = URL(string: "\(baseURL)/v1/messages") else {
            throw SummarizationError.apiError("Invalid API URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 4096,
            "messages": [
                ["role": "user", "content": prompt]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SummarizationError.apiError("Invalid response")
        }

        guard httpResponse.statusCode == 200 else {
            let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw SummarizationError.apiError("HTTP \(httpResponse.statusCode): \(errorBody)")
        }

        return try parseResponse(data: data)
    }

    private func buildPrompt(transcript: String) -> String {
        """
        You are a meeting notes assistant. Analyze the following meeting transcript and provide:
        1. A brief summary (2-3 sentences)
        2. Key discussion points
        3. Action items (who needs to do what)
        4. Decisions made

        Format your response as JSON with this structure:
        {
            "summary": "...",
            "key_points": ["..."],
            "action_items": ["..."],
            "decisions": ["..."]
        }

        Transcript:
        \(transcript)
        """
    }

    private func parseResponse(data: Data) throws -> SummarizationResult {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let firstBlock = content.first,
              let text = firstBlock["text"] as? String else {
            throw SummarizationError.invalidResponse("Could not parse API response")
        }

        // Extract JSON from the response text
        guard let jsonStart = text.firstIndex(of: "{"),
              let jsonEnd = text.lastIndex(of: "}") else {
            throw SummarizationError.invalidResponse("No JSON found in response")
        }

        let jsonString = String(text[jsonStart...jsonEnd])
        guard let jsonData = jsonString.data(using: .utf8),
              let parsed = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw SummarizationError.invalidResponse("Invalid JSON in response")
        }

        return SummarizationResult(
            summary: parsed["summary"] as? String ?? "",
            keyPoints: parsed["key_points"] as? [String] ?? [],
            actionItems: parsed["action_items"] as? [String] ?? [],
            decisions: parsed["decisions"] as? [String] ?? []
        )
    }
}
