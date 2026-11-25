import Foundation
import AVFoundation
import Speech

/// macOS 26 SpeechAnalyzer / SpeechTranscriber with volatile results: ~2 s lag, ~180 MB, robust to
/// continuous speech (Phase 1 spike). Fully on-device.
///
/// Audio appended before `start` finishes is buffered (up to `maxPendingSeconds`) and fed in order once the
/// analyzer is ready, so recording can begin immediately without losing the first words.
@available(macOS 26.0, *)
public final class AppleLiveEngine: LiveEngine {
    public var onUpdate: ((LiveUpdate) -> Void)?
    public static let maxPendingSeconds = 60.0

    private let locale: Locale
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var pending: [Float] = []
    private var finished = false
    private let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                             channels: 1, interleaved: false)!
    /// Guards all state above and serializes conversion (AVAudioConverter is not thread-safe).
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
        // Supported is not the same as installed: fetch the on-device model if this Mac doesn't have it yet.
        let installed = await SpeechTranscriber.installedLocales
        if !installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }),
           let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            AppLogger.shared.log(.info, .transcription, "Installing on-device speech model for \(locale.identifier)")
            try await request.downloadAndInstall()
        }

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
        let task = Task { [weak self] in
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
        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            continuation.finish()
            task.cancel()
            throw error
        }

        // Publish the analyzer and flush buffered audio in one critical section, so no later append can
        // overtake the buffered samples.
        lock.withLock {
            self.analyzer = analyzer
            self.resultsTask = task
            self.targetFormat = format
            self.converter = converter
            if finished {
                continuation.finish()
            } else {
                self.continuation = continuation
                if !pending.isEmpty { feedLocked(pending) }
            }
            pending = []
        }
    }

    public func append(samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.withLock {
            guard !finished else { return }
            if continuation == nil {
                pending.append(contentsOf: samples)
                let cap = Int(Self.maxPendingSeconds * sourceFormat.sampleRate)
                if pending.count > cap { pending.removeFirst(pending.count - cap) }
                return
            }
            feedLocked(samples)
        }
    }

    /// Call with `lock` held.
    private func feedLocked(_ samples: [Float]) {
        guard let converter, let target = targetFormat, let continuation,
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
        let (analyzer, continuation, task) = lock.withLock {
            () -> (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?) in
            finished = true
            pending = []
            let parts = (self.analyzer, self.continuation, self.resultsTask)
            self.continuation = nil
            return parts
        }
        continuation?.finish()
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            AppLogger.shared.log(.warning, .transcription, "SpeechAnalyzer finalize failed: \(error.localizedDescription)")
            task?.cancel()
        }
        await task?.value
    }
}
