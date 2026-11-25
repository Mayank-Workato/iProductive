import Foundation
import ScreenCaptureKit
import AVFoundation

/// Protocol for screen recording (testable)
public protocol ScreenRecording: AnyObject {
    var isRecording: Bool { get }
    func startCapture(configuration: RecordingConfiguration) async throws
    func stopCapture() async throws
}

/// Recording errors
public enum RecordingError: Error, Equatable {
    case screenCaptureNotAvailable
    case noDisplayFound
    case alreadyRecording
    case notRecording
    case captureFailedToStart(String)
    case writeFailed(String)
    case microphoneNotAvailable
    case configurationError(String)
}

/// Captures screen video and system audio using ScreenCaptureKit
public final class ScreenRecorder: NSObject, ScreenRecording {
    public private(set) var isRecording = false

    private var stream: SCStream?
    private var streamOutput: StreamOutputHandler?
    /// Serial queues: a concurrent queue lets consecutive audio buffers run in parallel and arrive out of order.
    private let videoQueue = DispatchQueue(label: "personalcoach.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "personalcoach.capture.audio", qos: .userInteractive)

    /// Called with each video sample buffer
    public var onVideoSampleBuffer: ((CMSampleBuffer) -> Void)?
    /// Called with each audio sample buffer (system audio)
    public var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?

    public override init() {
        super.init()
    }

    public func startCapture(configuration: RecordingConfiguration) async throws {
        guard !isRecording else { throw RecordingError.alreadyRecording }

        let availableContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

        guard let display = availableContent.displays.first else {
            throw RecordingError.noDisplayFound
        }

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = display.width
        streamConfig.height = display.height
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(configuration.fps))
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.queueDepth = 6

        if configuration.captureSystemAudio {
            streamConfig.capturesAudio = true
            // Don't capture the app's own sounds (alerts, previews) as "Them".
            streamConfig.excludesCurrentProcessAudio = true
            streamConfig.sampleRate = configuration.audioSampleRate
            streamConfig.channelCount = configuration.audioChannels
        }

        streamOutput = StreamOutputHandler(
            onVideo: { [weak self] buffer in self?.onVideoSampleBuffer?(buffer) },
            onAudio: { [weak self] buffer in self?.onAudioSampleBuffer?(buffer) }
        )

        stream = SCStream(filter: filter, configuration: streamConfig, delegate: nil)
        try stream?.addStreamOutput(streamOutput!, type: .screen, sampleHandlerQueue: videoQueue)
        if configuration.captureSystemAudio {
            try stream?.addStreamOutput(streamOutput!, type: .audio, sampleHandlerQueue: audioQueue)
        }

        try await stream?.startCapture()
        isRecording = true
    }

    public func stopCapture() async throws {
        guard isRecording else { throw RecordingError.notRecording }
        try await stream?.stopCapture()
        stream = nil
        streamOutput = nil
        isRecording = false
    }
}

// MARK: - Stream Output Handler

private final class StreamOutputHandler: NSObject, SCStreamOutput {
    let onVideo: (CMSampleBuffer) -> Void
    let onAudio: (CMSampleBuffer) -> Void

    init(onVideo: @escaping (CMSampleBuffer) -> Void, onAudio: @escaping (CMSampleBuffer) -> Void) {
        self.onVideo = onVideo
        self.onAudio = onAudio
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            onVideo(sampleBuffer)
        case .audio:
            onAudio(sampleBuffer)
        @unknown default:
            break
        }
    }
}
