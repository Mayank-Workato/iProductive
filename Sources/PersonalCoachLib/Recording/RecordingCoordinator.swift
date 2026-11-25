import Foundation
import AVFoundation
import CoreMedia

/// Orchestrates screen recording, microphone capture, and video writing
public final class RecordingCoordinator: ObservableObject {
    @Published public private(set) var isRecording = false
    @Published public private(set) var outputURL: URL?

    public let configuration: RecordingConfiguration

    private let screenRecorder: ScreenRecording
    private let micRecorder: MicrophoneRecording
    private let videoWriter: VideoWriting

    /// Callbacks
    public var onRecordingStarted: (() -> Void)?
    public var onRecordingStopped: ((URL?) -> Void)?
    public var onError: ((RecordingError) -> Void)?
    /// Raw audio tap for live transcription. Called on the capture threads; keep it cheap.
    /// Locked because it is set on the main thread while capture threads read it.
    public var onLiveAudio: ((AVAudioPCMBuffer, LiveAudioTrack) -> Void)? {
        get { liveAudioLock.withLock { _onLiveAudio } }
        set { liveAudioLock.withLock { _onLiveAudio = newValue } }
    }
    private var _onLiveAudio: ((AVAudioPCMBuffer, LiveAudioTrack) -> Void)?
    private let liveAudioLock = NSLock()

    public init(
        configuration: RecordingConfiguration = .default,
        screenRecorder: ScreenRecording? = nil,
        micRecorder: MicrophoneRecording? = nil,
        videoWriter: VideoWriting? = nil
    ) {
        self.configuration = configuration
        self.screenRecorder = screenRecorder ?? ScreenRecorder()
        self.micRecorder = micRecorder ?? MicrophoneRecorder()
        self.videoWriter = videoWriter ?? VideoWriter()
    }

    /// Start recording to the given output URL
    public func startRecording(outputURL: URL, width: Int = 1920, height: Int = 1080) async {
        guard !isRecording else {
            onError?(.alreadyRecording)
            return
        }

        do {
            // 1. Start video writer
            try videoWriter.startWriting(to: outputURL, width: width, height: height, configuration: configuration)

            // 2. Start screen capture
            if let sr = screenRecorder as? ScreenRecorder {
                sr.onVideoSampleBuffer = { [weak self] buffer in
                    self?.videoWriter.appendVideoSample(buffer)
                }
                sr.onAudioSampleBuffer = { [weak self] buffer in
                    self?.videoWriter.appendSystemAudioSample(buffer)
                    if let tap = self?.onLiveAudio, let pcm = PCMConverter.pcmBuffer(from: buffer) {
                        tap(pcm, .systemAudio)
                    }
                }
            }
            try await screenRecorder.startCapture(configuration: configuration)

            // 3. Start microphone and wire audio buffers to VideoWriter
            if configuration.captureMicrophone {
                if let mic = micRecorder as? MicrophoneRecorder {
                    mic.onAudioBuffer = { [weak self] buffer, time in
                        guard let self = self else { return }
                        self.onLiveAudio?(buffer, .microphone)
                        if let sampleBuffer = Self.convertPCMBufferToSampleBuffer(buffer, time: time) {
                            self.videoWriter.appendMicAudioSample(sampleBuffer)
                        }
                    }
                }
                try micRecorder.startRecording(sampleRate: configuration.audioSampleRate)
            }

            self.outputURL = outputURL
            self.isRecording = true
            onRecordingStarted?()

        } catch let error as RecordingError {
            await cleanup()
            onError?(error)
        } catch {
            await cleanup()
            onError?(.captureFailedToStart(error.localizedDescription))
        }
    }

    /// Stop recording and finalize the output file
    public func stopRecording() async -> URL? {
        guard isRecording else {
            onError?(.notRecording)
            return nil
        }

        // 1. Stop capture sources — after this, no new samples should be generated
        try? await screenRecorder.stopCapture()
        if configuration.captureMicrophone {
            try? micRecorder.stopRecording()
        }

        // 2. Nil out callbacks to prevent any in-flight samples from reaching the writer
        if let sr = screenRecorder as? ScreenRecorder {
            sr.onVideoSampleBuffer = nil
            sr.onAudioSampleBuffer = nil
        }
        if let mic = micRecorder as? MicrophoneRecorder {
            mic.onAudioBuffer = nil
        }

        // 3. Finalize video file — the writer's serial queue ensures any
        //    already-queued appends complete before markAsFinished runs
        await videoWriter.finishWriting()

        let url = videoWriter.outputURL
        isRecording = false
        onRecordingStopped?(url)
        return url
    }

    /// Convert an AVAudioPCMBuffer to a CMSampleBuffer for the VideoWriter
    static func convertPCMBufferToSampleBuffer(_ pcmBuffer: AVAudioPCMBuffer, time: AVAudioTime) -> CMSampleBuffer? {
        let format = pcmBuffer.format
        let frameCount = pcmBuffer.frameLength
        guard frameCount > 0 else { return nil }

        var asbd = format.streamDescription.pointee

        var formatDesc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard status == noErr, let desc = formatDesc else { return nil }

        // Convert AVAudioTime to CMTime
        let hostTime = time.hostTime
        let cmTime = CMClockMakeHostTimeFromSystemUnits(hostTime)

        var sampleBuffer: CMSampleBuffer?

        guard let audioBufferList = pcmBuffer.audioBufferList.pointee.mBuffers.mData else { return nil }
        let dataSize = Int(pcmBuffer.audioBufferList.pointee.mBuffers.mDataByteSize)

        let blockBuffer: UnsafeMutablePointer<CMBlockBuffer?> = .allocate(capacity: 1)
        defer { blockBuffer.deallocate() }

        CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataSize,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataSize,
            flags: 0,
            blockBufferOut: blockBuffer
        )

        guard let block = blockBuffer.pointee else { return nil }

        CMBlockBufferReplaceDataBytes(
            with: audioBufferList,
            blockBuffer: block,
            offsetIntoDestination: 0,
            dataLength: dataSize
        )

        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: desc,
            sampleCount: CMItemCount(frameCount),
            presentationTimeStamp: cmTime,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )

        return sampleBuffer
    }

    private func cleanup() async {
        if screenRecorder.isRecording {
            try? await screenRecorder.stopCapture()
        }
        if micRecorder.isRecording {
            try? micRecorder.stopRecording()
        }
        isRecording = false
        outputURL = nil
    }
}
