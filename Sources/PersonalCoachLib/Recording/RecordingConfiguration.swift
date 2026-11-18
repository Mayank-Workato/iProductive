import Foundation

/// Configuration for a recording session
public struct RecordingConfiguration: Equatable, Sendable {
    /// Frames per second for video capture
    public let fps: Int

    /// Video quality (0.0 to 1.0)
    public let videoQuality: Double

    /// Audio sample rate in Hz
    public let audioSampleRate: Int

    /// Number of audio channels
    public let audioChannels: Int

    /// Whether to capture system audio
    public let captureSystemAudio: Bool

    /// Whether to capture microphone audio
    public let captureMicrophone: Bool

    /// Output file extension
    public let fileExtension: String

    public init(
        fps: Int = 30,
        videoQuality: Double = 0.7,
        audioSampleRate: Int = 48000,
        audioChannels: Int = 2,
        captureSystemAudio: Bool = true,
        captureMicrophone: Bool = true,
        fileExtension: String = "mp4"
    ) {
        self.fps = fps
        self.videoQuality = min(1.0, max(0.0, videoQuality))
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
        self.fileExtension = fileExtension
    }

    public static let `default` = RecordingConfiguration()

    public static let lowQuality = RecordingConfiguration(
        fps: 15,
        videoQuality: 0.4
    )

    public static let highQuality = RecordingConfiguration(
        fps: 60,
        videoQuality: 0.9
    )
}
