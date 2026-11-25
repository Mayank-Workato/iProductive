import Foundation
import AVFoundation
import CoreMedia

/// Converts capture buffers (any rate, any channel count) to 16 kHz mono Float samples.
/// One instance per audio source; it keeps a converter per input format.
public final class PCMConverter {
    public static let targetRate = 16_000.0
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: PCMConverter.targetRate,
                                       channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private let lock = NSLock()

    public init() {}

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard buffer.frameLength > 0 else { return [] }
        if converterInput != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            // Without downmix the converter keeps only channel 0, dropping anything panned right.
            converter?.downmix = true
            converterInput = buffer.format
        }
        guard let converter else { return [] }

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.targetRate / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let data = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }

    /// ScreenCaptureKit delivers system audio as CMSampleBuffers.
    public static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return nil }
        var streamDescription = asbd.pointee
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }
}
