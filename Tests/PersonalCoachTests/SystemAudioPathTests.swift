import Foundation
import AVFoundation
import CoreMedia
import PersonalCoachLib

/// Builds a CMSampleBuffer shaped like ScreenCaptureKit system audio: 48 kHz, 2 channels, Float32, non-interleaved.
func makeSystemAudioSampleBuffer(frames: Int, left: (Int) -> Float, right: (Int) -> Float,
                                 startFrame: Int = 0) -> CMSampleBuffer? {
    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false),
          let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
          let ch = pcm.floatChannelData else { return nil }
    pcm.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames { ch[0][i] = left(startFrame + i); ch[1][i] = right(startFrame + i) }

    var desc: CMAudioFormatDescription?
    guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription,
                                         layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                         extensions: nil, formatDescriptionOut: &desc) == noErr, let desc else { return nil }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                    presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: 48_000),
                                    decodeTimeStamp: .invalid)
    var sb: CMSampleBuffer?
    guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                               makeDataReadyCallback: nil, refcon: nil, formatDescription: desc,
                               sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                               sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb) == noErr,
          let sb else { return nil }
    guard CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: kCFAllocatorDefault,
                                                         blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
                                                         bufferList: pcm.audioBufferList) == noErr else { return nil }
    return sb
}

private func rms(_ x: [Float]) -> Float {
    guard !x.isEmpty else { return 0 }
    return (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
}

func runSystemAudioPathTests() {
    print("\n--- System audio path (ScreenCaptureKit-shaped buffers) ---")
    let tone: (Int) -> Float = { 0.5 * sin(2 * .pi * 440 * Float($0) / 48_000) }
    let silent: (Int) -> Float = { _ in 0 }

    test("SystemAudio: CMSampleBuffer converts to PCM with the right shape and content") {
        guard let sb = makeSystemAudioSampleBuffer(frames: 4_800, left: tone, right: tone),
              let pcm = PCMConverter.pcmBuffer(from: sb) else { throw TestError("could not build/convert buffer") }
        try expect(pcm.frameLength == 4_800 && pcm.format.channelCount == 2 && pcm.format.sampleRate == 48_000)
        let r = pcm.floatChannelData![1]
        try expect(abs(r[100] - tone(100)) < 1e-6, "right channel samples must survive the copy")
    }

    test("SystemAudio: 2 s of 48 kHz stereo becomes ~2 s of 16 kHz mono") {
        let c = PCMConverter(); var out: [Float] = []
        for k in 0..<20 {
            guard let sb = makeSystemAudioSampleBuffer(frames: 4_800, left: tone, right: tone, startFrame: k * 4_800),
                  let pcm = PCMConverter.pcmBuffer(from: sb) else { throw TestError("buffer \(k)") }
            out += c.convert(pcm)
        }
        try expect(abs(out.count - 32_000) < 600, "got \(out.count) samples")
        try expect(rms(Array(out.dropFirst(2_000))) > 0.2, "rms \(rms(out))")
    }

    test("SystemAudio: speech panned fully right is not lost when downmixing to mono") {
        let c = PCMConverter(); var out: [Float] = []
        for k in 0..<10 {
            guard let sb = makeSystemAudioSampleBuffer(frames: 4_800, left: silent, right: tone, startFrame: k * 4_800),
                  let pcm = PCMConverter.pcmBuffer(from: sb) else { throw TestError("buffer \(k)") }
            out += c.convert(pcm)
        }
        try expect(rms(Array(out.dropFirst(2_000))) > 0.1, "right-only audio came out with rms \(rms(out))")
    }
}
