import Foundation
import AVFoundation
import CoreMedia

public enum LiveAudioTrack { case microphone, systemAudio }

/// Two parallel hybrid transcribers, one per track: the microphone is "You", system audio is "Them".
/// Separate tracks give speaker attribution for free and keep overlapping speech apart.
public final class LiveTranscriptionSession {
    private let micTranscriber: HybridTranscriber
    private let systemTranscriber: HybridTranscriber
    private let micConverter = PCMConverter()
    private let systemConverter = PCMConverter()
    private let whisper: WhisperServerProcess?

    /// `refiner` is nil when Whisper is unavailable; the session then runs on the live engine alone.
    public init(eventID: UUID, micEngine: LiveEngine, systemEngine: LiveEngine,
                refiner: SegmentRefiner?, whisper: WhisperServerProcess? = nil,
                glossary: Glossary, emit: @escaping (StoredSegment) -> Void) {
        self.whisper = whisper
        micTranscriber = HybridTranscriber(eventID: eventID, speaker: "You", engine: micEngine,
                                           refiner: refiner, glossary: glossary, emit: emit)
        systemTranscriber = HybridTranscriber(eventID: eventID, speaker: "Them", engine: systemEngine,
                                              refiner: refiner, glossary: glossary, emit: emit)
    }

    /// Builds the production session: Apple engines plus a Whisper server if the binary and model are present.
    @available(macOS 26.0, *)
    public static func makeDefault(eventID: UUID, glossary: Glossary = .load(),
                                   emit: @escaping (StoredSegment) -> Void) async -> LiveTranscriptionSession? {
        guard await AppleLiveEngine.isSupported() else {
            AppLogger.shared.log(.warning, .transcription, "SpeechTranscriber not supported for this locale")
            return nil
        }
        var server: WhisperServerProcess?
        var refiner: SegmentRefiner?
        if WhisperServerProcess.isInstalled {
            let candidate = WhisperServerProcess()
            do {
                try await candidate.start()
                if let url = candidate.baseURL {
                    server = candidate
                    refiner = WhisperServerRefiner(baseURL: url, isAvailable: { candidate.isRunning })
                }
            } catch {
                AppLogger.shared.log(.warning, .transcription, "Whisper unavailable, using live engine only: \(error.localizedDescription)")
            }
        } else {
            AppLogger.shared.log(.info, .transcription, "Whisper not installed, using live engine only")
        }
        return LiveTranscriptionSession(eventID: eventID, micEngine: AppleLiveEngine(), systemEngine: AppleLiveEngine(),
                                        refiner: refiner, whisper: server, glossary: glossary, emit: emit)
    }

    public func start() async throws {
        try await micTranscriber.start()
        try await systemTranscriber.start()
    }

    public func append(_ buffer: AVAudioPCMBuffer, track: LiveAudioTrack) {
        switch track {
        case .microphone: micTranscriber.append(samples: micConverter.convert(buffer))
        case .systemAudio: systemTranscriber.append(samples: systemConverter.convert(buffer))
        }
    }

    public func append(_ sampleBuffer: CMSampleBuffer, track: LiveAudioTrack) {
        guard let buffer = PCMConverter.pcmBuffer(from: sampleBuffer) else { return }
        append(buffer, track: track)
    }

    public func stop() async {
        await micTranscriber.stop()
        await systemTranscriber.stop()
        whisper?.stop()
    }
}
