import Foundation

/// One transcription result from a live engine. Times are seconds of audio since the first sample fed.
public struct LiveUpdate: Equatable {
    public var text: String
    public var start: Double
    public var end: Double
    /// True once the engine will not revise this stretch of speech again.
    public var isFinal: Bool

    public init(text: String, start: Double, end: Double, isFinal: Bool) {
        self.text = text
        self.start = start
        self.end = end
        self.isFinal = isFinal
    }
}

/// A streaming speech engine fed 16 kHz mono Float audio. Apple's SpeechAnalyzer is the production engine;
/// tests use a scripted fake.
public protocol LiveEngine: AnyObject {
    var onUpdate: ((LiveUpdate) -> Void)? { get set }
    func start(glossary: [String]) async throws
    func append(samples: [Float])
    /// Flush: deliver any remaining finals, then stop.
    func finish() async
}
