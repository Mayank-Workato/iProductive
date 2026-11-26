import Foundation

/// User-editable vocabulary (customers, products, teammates). It biases both engines: Whisper's initial
/// prompt and Apple's contextual strings. In the Phase 1 spike the prompt took WER from 1.3% to 0.3%.
public struct Glossary: Equatable {
    public var terms: [String]

    public init(terms: [String] = []) {
        var seen = Set<String>()
        self.terms = terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && seen.insert($0.lowercased()).inserted }
    }

    /// One term per line; blank lines and `#` comments are ignored.
    public init(text: String) {
        self.init(terms: text.split(whereSeparator: \.isNewline).map(String.init))
    }

    /// Whisper reads only the last ~224 tokens of the prompt, so cap the length (keeping the first terms).
    public func whisperPrompt(maxCharacters: Int = 600) -> String {
        var out = ""
        for term in terms {
            let next = out.isEmpty ? term : out + ", " + term
            if next.count > maxCharacters { break }
            out = next
        }
        return out
    }

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PersonalCoach/glossary.txt")
    }

    /// Creates a commented starter file if there is none, so a new user can find and edit it.
    @discardableResult
    public static func ensureFileExists(at url: URL = Glossary.defaultURL) -> URL {
        guard !FileManager.default.fileExists(atPath: url.path) else { return url }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let template = """
        # PersonalCoach glossary: one term per line. Lines starting with # are ignored.
        # Add names of customers, products and colleagues so transcripts spell them correctly.
        # Changes apply to the next recording.
        Workato

        """
        try? template.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    public static func load(from url: URL = Glossary.defaultURL) -> Glossary {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return Glossary() }
        return Glossary(text: text)
    }
}
