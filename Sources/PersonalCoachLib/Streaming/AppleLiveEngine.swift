import Foundation
import AVFoundation
import Speech

/// macOS 26 SpeechAnalyzer / SpeechTranscriber with volatile results: ~2 s lag, ~180 MB, robust to
/// continuous speech (Phase 1 spike). Fully on-device.
@available(macOS 26.0, *)
public final class AppleLiveEngine: LiveEngine {
    public var onUpdate: ((LiveUpdate) -> Void)?

    private let locale: Locale
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                             channels: 1, interleaved: false)!
    private let lock = NSLock()

    public init(locale: Locale = Locale(identifier: "en-US")) {
        self.locale = locale
    }

    /// True when the locale's speech model is installed (or installable) on this Mac.
    public static func isSupported(locale: Locale = Locale(identifier: "en-US")) async -> Bool {
        guard SpeechTranscriber.isAvailable else { return false }
        let supported = await SpeechTranscriber.supportedLocales
        return supported.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
    }

    public func start(glossary: [String]) async throws {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults],
                                            attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let converter = AVAudioConverter(from: sourceFormat, to: format) else {
            throw TranscriptionError.serviceUnavailable("no compatible audio format for SpeechAnalyzer")
        }

        if !glossary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = glossary
            try await analyzer.setContext(context)
        }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        lock.withLock {
            self.analyzer = analyzer
            self.continuation = continuation
            self.converter = converter
            self.targetFormat = format
        }

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    self?.onUpdate?(LiveUpdate(text: String(result.text.characters),
                                               start: result.range.start.seconds,
                                               end: result.range.end.seconds,
                                               isFinal: result.isFinal))
                }
            } catch {
                AppLogger.shared.log(.error, .transcription, "SpeechTranscriber results ended: \(error.localizedDescription)")
            }
        }
        try await analyzer.start(inputSequence: stream)
    }

    public func append(samples: [Float]) {
        lock.lock()
        let converter = self.converter, target = self.targetFormat, continuation = self.continuation
        lock.unlock()
        guard let converter, let target, let continuation, !samples.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }

        let capacity = AVAudioFrameCount(Double(samples.count) * target.sampleRate / sourceFormat.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error else { return }
        continuation.yield(AnalyzerInput(buffer: output))
    }

    public func finish() async {
        let (analyzer, continuation) = lock.withLock { () -> (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?) in
            let pair = (self.analyzer, self.continuation)
            self.continuation = nil
            return pair
        }
        continuation?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
    }
}
