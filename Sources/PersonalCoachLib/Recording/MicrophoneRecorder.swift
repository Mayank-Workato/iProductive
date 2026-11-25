import Foundation
import AVFoundation

/// Protocol for microphone recording (testable)
public protocol MicrophoneRecording: AnyObject {
    var isRecording: Bool { get }
    func startRecording(sampleRate: Int) throws
    func stopRecording() throws
}

/// Captures microphone audio using AVAudioEngine
public final class MicrophoneRecorder: MicrophoneRecording {
    public private(set) var isRecording = false

    private var audioEngine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?

    /// Called with each audio buffer from the microphone
    public var onAudioBuffer: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?

    public init() {}

    public func startRecording(sampleRate: Int = 48000) throws {
        guard !isRecording else { throw RecordingError.alreadyRecording }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        guard inputFormat.sampleRate > 0 else {
            throw RecordingError.microphoneNotAvailable
        }

        installTap(on: engine, format: inputFormat)

        engine.prepare()
        try engine.start()

        audioEngine = engine
        isRecording = true

        // The engine stops itself when the input device changes (AirPods connect, default mic changes).
        // Without a restart the "You" track would go silent for the rest of the call.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.restartAfterConfigurationChange() }
    }

    private func installTap(on engine: AVAudioEngine, format: AVAudioFormat) {
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
            self?.onAudioBuffer?(buffer, time)
        }
    }

    private func restartAfterConfigurationChange() {
        guard isRecording, let engine = audioEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            AppLogger.shared.log(.error, .capture, "Microphone input disappeared after a device change")
            return
        }
        installTap(on: engine, format: format)
        do {
            engine.prepare()
            try engine.start()
            AppLogger.shared.log(.info, .capture, "Microphone restarted after a device change (\(Int(format.sampleRate)) Hz)")
        } catch {
            AppLogger.shared.log(.error, .capture, "Microphone could not restart after a device change: \(error.localizedDescription)")
        }
    }

    public func stopRecording() throws {
        guard isRecording else { throw RecordingError.notRecording }

        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        isRecording = false
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
    }

    deinit {
        if isRecording {
            try? stopRecording()
        }
    }
}
