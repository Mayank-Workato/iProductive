import Foundation
import AVFoundation

/// Protocol for extracting audio from video files (testable)
public protocol AudioExtracting {
    func extractAudio(from videoURL: URL, to audioURL: URL) async throws
}

/// Extracts audio track from MP4 video using AVAssetReader/Writer
public final class AudioExtractor: AudioExtracting {
    public init() {}

    public func extractAudio(from videoURL: URL, to audioURL: URL) async throws {
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            throw AudioExtractionError.sourceFileNotFound(videoURL.path)
        }

        // Remove existing output
        try? FileManager.default.removeItem(at: audioURL)

        let asset = AVURLAsset(url: videoURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        guard !audioTracks.isEmpty else {
            throw AudioExtractionError.noAudioTrack
        }

        // Recordings have one track per source (system audio, then microphone). Mix all of them, otherwise the
        // transcript only contains one side of the conversation.
        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderAudioMixOutput(
            audioTracks: audioTracks,
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        reader.add(readerOutput)

        // Set up writer
        let writer = try AVAssetWriter(url: audioURL, fileType: .wav)
        let writerInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        writer.add(writerInput)

        guard reader.startReading() else {
            throw AudioExtractionError.readFailed(reader.error?.localizedDescription ?? "Unknown")
        }
        guard writer.startWriting() else {
            throw AudioExtractionError.writeFailed(writer.error?.localizedDescription ?? "Unknown")
        }
        writer.startSession(atSourceTime: .zero)

        // Copy samples. A nil buffer means end of input *or* a read error; reader.status tells them apart.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writerInput.requestMediaDataWhenReady(on: DispatchQueue(label: "audio.extract")) {
                while writerInput.isReadyForMoreMediaData {
                    if let buffer = readerOutput.copyNextSampleBuffer() {
                        writerInput.append(buffer)
                    } else {
                        writerInput.markAsFinished()
                        continuation.resume()
                        return
                    }
                }
            }
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw AudioExtractionError.readFailed(reader.error?.localizedDescription ?? "Reading the recording failed")
        }

        await writer.finishWriting()

        guard writer.status == .completed else {
            throw AudioExtractionError.writeFailed(writer.error?.localizedDescription ?? "Writer did not complete")
        }
    }
}

/// Audio extraction errors
public enum AudioExtractionError: Error, Equatable {
    case sourceFileNotFound(String)
    case noAudioTrack
    case readFailed(String)
    case writeFailed(String)
}
