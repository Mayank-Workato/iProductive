import Foundation
import AVFoundation
import CoreMedia

public enum LiveAudioTrack { case microphone, systemAudio }

/// A refiner that becomes available later (for example once whisper-server has loaded its model).
/// Until then it reports unavailable, so segments fall back to the live engine's text.
public final class DeferredRefiner: SegmentRefiner {
    private let lock = NSLock()
    private var inner: SegmentRefiner?

    public init() {}

    public func attach(_ refiner: SegmentRefiner?) { lock.withLock { inner = refiner } }

    public var isAvailable: Bool { lock.withLock { inner }?.isAvailable ?? false }

    public func refine(samples: [Float], sampleRate: Int, prompt: String) async throws -> String {
        guard let inner = lock.withLock({ inner }) else {
            throw TranscriptionError.serviceUnavailable("refiner not ready")
        }
        return try await inner.refine(samples: samples, sampleRate: sampleRate, prompt: prompt)
    }
}

/// Two parallel hybrid transcribers, one per track: the microphone is "You", system audio is "Them".
/// Separate tracks give speaker attribution for free and keep overlapping speech apart.
public final class LiveTranscriptionSession {
    private let micTranscriber: HybridTranscriber
    private let systemTranscriber: HybridTranscriber
    private let micConverter = PCMConverter()
    private let systemConverter = PCMConverter()
    /// One lock per track: conversion and append must happen in arrival order.
    private let micLock = NSLock()
    private let systemLock = NSLock()

    private let echoFilter: EchoFilter
    private let lock = NSLock()
    private var whisper: WhisperServerProcess?
    private let whisperLauncher: (() async -> WhisperServerProcess?)?
    private var whisperTask: Task<Void, Never>?
    private var stopped = false

    /// `refiner` is nil when Whisper is unavailable; the session then runs on the live engine alone.
    /// `whisperLauncher`, if given, runs in the background from `start()`; the server it returns is stopped
    /// with the session (also when it finishes launching after `stop()`).
    public init(eventID: UUID, micEngine: LiveEngine, systemEngine: LiveEngine,
                refiner: SegmentRefiner?, whisper: WhisperServerProcess? = nil,
                whisperLauncher: (() async -> WhisperServerProcess?)? = nil,
                glossary: Glossary, emit: @escaping (StoredSegment) -> Void) {
        self.whisper = whisper
        self.whisperLauncher = whisperLauncher
        // Both tracks go through the echo filter: without headphones the mic also hears the other side.
        let filter = EchoFilter(forward: emit)
        echoFilter = filter
        micTranscriber = HybridTranscriber(eventID: eventID, speaker: EchoFilter.mic, engine: micEngine,
                                           refiner: refiner, glossary: glossary, emit: filter.handle)
        systemTranscriber = HybridTranscriber(eventID: eventID, speaker: EchoFilter.system, engine: systemEngine,
                                              refiner: refiner, glossary: glossary, emit: filter.handle)
    }

    /// Builds the production session: Apple engines, plus a Whisper server started in the background when the
    /// binary and model are installed. Segments finalized before the server is ready keep Apple's text.
    @available(macOS 26.0, *)
    public static func makeDefault(eventID: UUID, glossary: Glossary = .load(),
                                   emit: @escaping (StoredSegment) -> Void) async -> LiveTranscriptionSession? {
        guard await AppleLiveEngine.isSupported() else {
            AppLogger.shared.log(.warning, .transcription, "SpeechTranscriber not supported for this locale")
            return nil
        }
        guard WhisperServerProcess.isInstalled else {
            AppLogger.shared.log(.info, .transcription, "Whisper not installed, using live engine only")
            return LiveTranscriptionSession(eventID: eventID, micEngine: AppleLiveEngine(), systemEngine: AppleLiveEngine(),
                                            refiner: nil, glossary: glossary, emit: emit)
        }
        let deferred = DeferredRefiner()
        let launcher: () async -> WhisperServerProcess? = {
            let server = WhisperServerProcess()
            do {
                try await server.start()
                if let url = server.baseURL {
                    deferred.attach(WhisperServerRefiner(baseURL: url, isAvailable: { server.isRunning }))
                }
                return server
            } catch {
                AppLogger.shared.log(.warning, .transcription, "Whisper unavailable, using live engine only: \(error.localizedDescription)")
                server.stop()
                return nil
            }
        }
        return LiveTranscriptionSession(eventID: eventID, micEngine: AppleLiveEngine(), systemEngine: AppleLiveEngine(),
                                        refiner: deferred, whisperLauncher: launcher, glossary: glossary, emit: emit)
    }

    public func start() async throws {
        if let launcher = whisperLauncher {
            let task = Task { [weak self] in
                let server = await launcher()
                guard let self else { server?.stop(); return }
                let stopNow = self.lock.withLock { () -> Bool in
                    if self.stopped { return true }
                    self.whisper = server
                    return false
                }
                if stopNow { server?.stop() }
            }
            lock.withLock { whisperTask = task }
        }
        try await micTranscriber.start()
        try await systemTranscriber.start()
    }

    public func append(_ buffer: AVAudioPCMBuffer, track: LiveAudioTrack) {
        switch track {
        case .microphone:
            micLock.withLock { micTranscriber.append(samples: micConverter.convert(buffer)) }
        case .systemAudio:
            systemLock.withLock { systemTranscriber.append(samples: systemConverter.convert(buffer)) }
        }
    }

    public func append(_ sampleBuffer: CMSampleBuffer, track: LiveAudioTrack) {
        guard let buffer = PCMConverter.pcmBuffer(from: sampleBuffer) else { return }
        append(buffer, track: track)
    }

    /// Flushes both tracks, waits for queued refinements, then stops the Whisper server.
    public func stop() async {
        await micTranscriber.stop()
        await systemTranscriber.stop()
        let (server, task) = lock.withLock { () -> (WhisperServerProcess?, Task<Void, Never>?) in
            stopped = true
            let parts = (whisper, whisperTask)
            whisper = nil
            return parts
        }
        server?.stop()
        // A launch still in flight sees `stopped` and stops its own server; don't wait for it.
        _ = task
    }
}
