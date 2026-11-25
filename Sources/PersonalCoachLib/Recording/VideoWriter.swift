import Foundation
import AVFoundation

/// Protocol for writing video+audio to file (testable)
public protocol VideoWriting: AnyObject {
    var isWriting: Bool { get }
    var outputURL: URL? { get }
    func startWriting(to url: URL, width: Int, height: Int, configuration: RecordingConfiguration) throws
    func appendVideoSample(_ sampleBuffer: CMSampleBuffer)
    func appendSystemAudioSample(_ sampleBuffer: CMSampleBuffer)
    func appendMicAudioSample(_ sampleBuffer: CMSampleBuffer)
    func finishWriting() async
}

/// Writes H.264 video + AAC audio to MP4 using AVAssetWriter
public final class VideoWriter: VideoWriting {
    public private(set) var isWriting = false
    public private(set) var outputURL: URL?

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var hasStartedSession = false
    /// Reported once per input: after the first failure AVAssetWriter rejects everything, so the log stays short.
    private var reportedFailure = Set<String>()
    public private(set) var lastError: String?

    /// Serial queue to synchronize all AVAssetWriter operations.
    /// Sample appends come from ScreenCaptureKit's background queues,
    /// while finishWriting comes from the coordinator's async context.
    /// Without serialization, concurrent append + markAsFinished causes
    /// the writer to silently fail, producing MP4s with no moov atom.
    private let writerQueue = DispatchQueue(label: "com.personalcoach.videowriter", qos: .userInteractive)

    public init() {}

    public func startWriting(to url: URL, width: Int, height: Int, configuration: RecordingConfiguration) throws {
        guard !isWriting else { throw RecordingError.alreadyRecording }

        // Remove existing file
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(url: url, fileType: .mp4)

        // Video input
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(Double(width * height) * 3.0 * configuration.videoQuality),
                AVVideoExpectedSourceFrameRateKey: configuration.fps,
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        writer.add(vInput)
        videoInput = vInput

        // System audio input
        if configuration.captureSystemAudio {
            let sysAudioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: configuration.audioSampleRate,
                AVNumberOfChannelsKey: configuration.audioChannels,
                AVEncoderBitRateKey: 128000,
            ]
            let sInput = AVAssetWriterInput(mediaType: .audio, outputSettings: sysAudioSettings)
            sInput.expectsMediaDataInRealTime = true
            writer.add(sInput)
            systemAudioInput = sInput
        }

        // Microphone audio input
        if configuration.captureMicrophone {
            let micSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: configuration.audioSampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64000,
            ]
            let mInput = AVAssetWriterInput(mediaType: .audio, outputSettings: micSettings)
            mInput.expectsMediaDataInRealTime = true
            writer.add(mInput)
            micAudioInput = mInput
        }

        guard writer.startWriting() else {
            throw RecordingError.writeFailed(writer.error?.localizedDescription ?? "Unknown error")
        }

        assetWriter = writer
        outputURL = url
        isWriting = true
        hasStartedSession = false
    }

    public func appendVideoSample(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.sync {
            guard isWriting, let input = videoInput, input.isReadyForMoreMediaData else { return }
            startSessionIfNeeded(with: sampleBuffer)
            if !input.append(sampleBuffer) { reportFailure("video", sampleBuffer) }
        }
    }

    public func appendSystemAudioSample(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.sync {
            guard isWriting, let input = systemAudioInput, input.isReadyForMoreMediaData else { return }
            startSessionIfNeeded(with: sampleBuffer)
            if !input.append(sampleBuffer) { reportFailure("system audio", sampleBuffer) }
        }
    }

    public func appendMicAudioSample(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.sync {
            guard isWriting, let input = micAudioInput, input.isReadyForMoreMediaData else { return }
            startSessionIfNeeded(with: sampleBuffer)
            if !input.append(sampleBuffer) { reportFailure("microphone", sampleBuffer) }
        }
    }

    /// Call on `writerQueue`.
    private func reportFailure(_ input: String, _ sample: CMSampleBuffer) {
        guard !reportedFailure.contains(input) else { return }
        reportedFailure.insert(input)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        let image = CMSampleBufferGetImageBuffer(sample).map { "\(CVPixelBufferGetWidth($0))x\(CVPixelBufferGetHeight($0))" } ?? "no image"
        let fmt = CMSampleBufferGetFormatDescription(sample).flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            .map { "\(Int($0.mSampleRate)) Hz, \($0.mChannelsPerFrame) ch, flags \($0.mFormatFlags)" } ?? ""
        AppLogger.shared.log(.error, .capture, "VideoWriter: failed \(input) sample pts \(pts) session start \(sessionStart) \(image) \(fmt)")
        let status = assetWriter?.status.rawValue ?? -1
        let error = assetWriter?.error.map { "\($0.localizedDescription) [\(($0 as NSError).domain) \(($0 as NSError).code)] \(($0 as NSError).userInfo)" } ?? "none"
        lastError = error
        AppLogger.shared.log(.error, .capture, "VideoWriter: \(input) append failed (writer status \(status)): \(error)")
    }

    public func finishWriting() async {
        guard isWriting, let writer = assetWriter else { return }

        // Drain the writer queue: set isWriting = false so no more appends proceed,
        // then mark inputs as finished — all on the same serial queue to avoid races.
        let hadSession = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            writerQueue.sync {
                let session = hasStartedSession
                isWriting = false  // Prevents further appends
                if session {
                    videoInput?.markAsFinished()
                    systemAudioInput?.markAsFinished()
                    micAudioInput?.markAsFinished()
                }
                continuation.resume(returning: session)
            }
        }

        if hadSession {
            await writer.finishWriting()
            if writer.status == .failed {
                let error = writer.error.map { "\($0.localizedDescription) [\(($0 as NSError).domain) \(($0 as NSError).code)]" } ?? "unknown"
                lastError = error
                AppLogger.shared.log(.error, .capture, "VideoWriter: finishWriting failed: \(error)")
            } else {
                AppLogger.shared.log(.info, .capture, "VideoWriter: finished, status \(writer.status.rawValue)")
            }
        } else {
            writer.cancelWriting()
        }
    }

    /// Whether the writer received any samples
    public var hasReceivedSamples: Bool {
        hasStartedSession
    }

    private var sessionStart: Double = .nan

    private func startSessionIfNeeded(with sampleBuffer: CMSampleBuffer) {
        guard !hasStartedSession else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        assetWriter?.startSession(atSourceTime: time)
        sessionStart = time.seconds
        hasStartedSession = true
    }
}
