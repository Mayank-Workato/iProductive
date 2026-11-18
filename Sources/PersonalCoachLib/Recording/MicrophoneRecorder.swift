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

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, time in
            self?.onAudioBuffer?(buffer, time)
        }

        engine.prepare()
        try engine.start()

        audioEngine = engine
        isRecording = true
    }

    public func stopRecording() throws {
        guard isRecording else { throw RecordingError.notRecording }

        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        isRecording = false
    }

    deinit {
        if isRecording {
            try? stopRecording()
        }
    }
}
