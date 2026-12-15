import AVFoundation
import Foundation
import PCChannel
import PersonalCoachLib
import ScreenCaptureKit

/// The two call tracks: "mic" (you) from the microphone, "system" (them) from the Mac's audio
/// output through ScreenCaptureKit. Each track is published twice:
///
///   topic audio      {track, seq, start_ms, mono_ns, sample_rate: 16000, channels: 1, format: "f32le", frames}
///                    payload: float32 samples, for speech engines (lossy topic)
///   topic audio.aac  {track, seq, start_ms, packets, sample_rate: 16000, bitrate}
///                    payload: AAC-LC ADTS frames, appendable into a playable .aac file (not lossy)
///
///   capture.start {tracks?: ["mic", "system"]}  -> {tracks, started_ms}
///   capture.stop                                -> {}
///   capture.status                              -> {running, tracks}
///
/// start_ms is the system clock at the first sample plus the samples since, so a track's timeline
/// has no gaps or jumps even if the clock changes during a call; mono_ns is the same on the
/// monotonic clock.
final class AudioCapture: NSObject, @unchecked Sendable, SCStreamDelegate {
    private weak var server: PCServer?
    private let lock = NSLock()
    private var mic: MicrophoneRecorder?
    private var stream: SCStream?
    private var output: AudioOutput?
    private var tracks: [String: TrackState] = [:]
    private let audioQueue = DispatchQueue(label: "pc.capture.system", qos: .userInteractive)

    func register(_ server: PCServer) {
        self.server = server
        server.handle("capture.start") { [self] body, _ in
            let wanted = (body["tracks"] as? [String]) ?? ["mic", "system"]
            try await start(wanted)
            return (["tracks": wanted, "started_ms": PCCodec.nowMs()], Data())
        }
        server.handle("capture.stop") { [self] _, _ in
            await stop()
            return ([:], Data())
        }
        server.handle("capture.status") { [self] _, _ in
            let names = lock.withLock { Array(tracks.keys).sorted() }
            return (["running": !names.isEmpty, "tracks": names], Data())
        }
    }

    func start(_ wanted: [String]) async throws {
        if lock.withLock({ !tracks.isEmpty }) { await stop() }
        if wanted.contains("mic") {
            let state = TrackState(name: "mic", server: server)
            let recorder = MicrophoneRecorder()
            recorder.onAudioBuffer = { buffer, _ in state.append(buffer) }
            try recorder.startRecording()
            lock.withLock { tracks["mic"] = state; mic = recorder }
        }
        if wanted.contains("system") {
            let state = TrackState(name: "system", server: server)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { throw PCChannelError("unavailable", "no display") }
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            // Audio only: keep the unused video as small and slow as allowed.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.queueDepth = 3
            let out = AudioOutput { sample in
                if let buffer = PCMConverter.pcmBuffer(from: sample) { state.append(buffer) }
            }
            let s = SCStream(filter: filter, configuration: config, delegate: self)
            try s.addStreamOutput(out, type: .audio, sampleHandlerQueue: audioQueue)
            try await s.startCapture()
            lock.withLock { tracks["system"] = state; stream = s; output = out }
        }
    }

    func stop() async {
        let (m, s, states) = lock.withLock { () -> (MicrophoneRecorder?, SCStream?, [TrackState]) in
            let parts = (mic, stream, Array(tracks.values))
            mic = nil; stream = nil; output = nil; tracks = [:]
            return parts
        }
        try? m?.stopRecording()
        try? await s?.stopCapture()
        states.forEach { $0.finish() }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        FileHandle.standardError.write("system audio stopped: \(error.localizedDescription)\n".data(using: .utf8)!)
    }
}

private final class AudioOutput: NSObject, SCStreamOutput {
    let onAudio: (CMSampleBuffer) -> Void
    init(onAudio: @escaping (CMSampleBuffer) -> Void) { self.onAudio = onAudio }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        onAudio(sampleBuffer)
    }
}

/// One track: converts to 16 kHz mono, keeps the sample clock, publishes raw and AAC.
private final class TrackState: @unchecked Sendable {
    let name: String
    weak var server: PCServer?
    private let converter = PCMConverter()
    private let aac = AACEncoder()
    private let lock = NSLock()
    private var startMs: Int64 = 0
    private var startMono: Int64 = 0
    private var samples: Int64 = 0
    private var seq = 0
    private var aacSeq = 0
    private var aacSamples: Int64 = 0

    init(name: String, server: PCServer?) {
        self.name = name
        self.server = server
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let pcm = converter.convert(buffer)
        guard !pcm.isEmpty else { return }
        lock.lock()
        if samples == 0 {
            startMs = PCCodec.nowMs() - Int64(pcm.count) * 1000 / 16_000
            startMono = Int64(DispatchTime.now().uptimeNanoseconds) - Int64(pcm.count) * 62_500
        }
        let body: [String: Any] = [
            "track": name, "seq": seq, "start_ms": startMs + samples * 1000 / 16_000,
            "mono_ns": startMono + samples * 62_500, "sample_rate": 16_000, "channels": 1,
            "format": "f32le", "frames": pcm.count,
        ]
        let aacStart = startMs + aacSamples * 1000 / 16_000
        samples += Int64(pcm.count)
        seq += 1
        let packets = aac.encode(pcm)
        var aacBody: [String: Any]?
        if !packets.isEmpty {
            aacBody = ["track": name, "seq": aacSeq, "start_ms": aacStart, "packets": packets.count,
                       "sample_rate": 16_000, "bitrate": AACEncoder.bitrate]
            aacSeq += 1
            aacSamples += Int64(packets.count * 1024)
        }
        lock.unlock()
        let data = pcm.withUnsafeBufferPointer { Data(buffer: $0) }
        server?.publish("audio", body: body, payload: data, lossy: true)
        if let aacBody { server?.publish("audio.aac", body: aacBody, payload: packets.joined()) }
    }

    func finish() {
        lock.lock()
        let packets = aac.flush()
        let body: [String: Any] = ["track": name, "seq": aacSeq, "start_ms": startMs + aacSamples * 1000 / 16_000,
                                   "packets": packets.count, "sample_rate": 16_000, "bitrate": AACEncoder.bitrate,
                                   "last": true]
        lock.unlock()
        server?.publish("audio.aac", body: body, payload: packets.joined())
    }
}

extension Array where Element == Data {
    func joined() -> Data { reduce(into: Data()) { $0.append($1) } }
}

/// 16 kHz mono float → AAC-LC packets, each with a 7-byte ADTS header.
final class AACEncoder {
    static let bitrate = 32_000
    private let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let converter: AVAudioConverter?
    private var pending: [Float] = []

    init() {
        var desc = AudioStreamBasicDescription(mSampleRate: 16_000, mFormatID: kAudioFormatMPEG4AAC,
                                               mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
                                               mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        let out = AVAudioFormat(streamDescription: &desc)!
        converter = AVAudioConverter(from: input, to: out)
        converter?.bitRate = Self.bitrate
    }

    /// Encodes whole 1024-sample frames; the rest waits for more samples or flush().
    func encode(_ samples: [Float]) -> [Data] {
        pending += samples
        let whole = pending.count / 1024 * 1024
        guard whole > 0 else { return [] }
        let chunk = Array(pending[0..<whole])
        pending.removeFirst(whole)
        return run(chunk)
    }

    /// Encodes what is left and drains the encoder (it holds back about two frames).
    func flush() -> [Data] {
        let padded = pending + [Float](repeating: 0, count: (1024 - pending.count % 1024) % 1024)
        pending = []
        return run(padded, end: true)
    }

    private func run(_ samples: [Float], end: Bool = false) -> [Data] {
        guard let converter,
              let pcm = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(max(samples.count, 1)))
        else { return [] }
        pcm.frameLength = AVAudioFrameCount(samples.count)
        if !samples.isEmpty {
            samples.withUnsafeBufferPointer { pcm.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        }
        var out: [Data] = []
        var supplied = false
        while true {
            let buf = AVAudioCompressedBuffer(format: converter.outputFormat, packetCapacity: 8,
                                              maximumPacketSize: converter.maximumOutputPacketSize)
            var error: NSError?
            let status = converter.convert(to: buf, error: &error) { _, inputStatus in
                if supplied || samples.isEmpty { inputStatus.pointee = end ? .endOfStream : .noDataNow; return nil }
                supplied = true
                inputStatus.pointee = .haveData
                return pcm
            }
            for i in 0..<Int(buf.packetCount) {
                guard let d = buf.packetDescriptions?[i] else { continue }
                let bytes = Data(bytes: buf.data.advanced(by: Int(d.mStartOffset)), count: Int(d.mDataByteSize))
                out.append(Self.adts(length: bytes.count) + bytes)
            }
            if status != .haveData || buf.packetCount == 0 { break }
        }
        return out
    }

    /// ADTS header: AAC-LC, 16 kHz (index 8), one channel.
    static func adts(length: Int) -> Data {
        let full = length + 7
        let profile = 1, freq = 8, chan = 1
        return Data([
            0xFF, 0xF1,
            UInt8((profile << 6) | (freq << 2) | (chan >> 2)),
            UInt8(((chan & 3) << 6) | (full >> 11)),
            UInt8((full >> 3) & 0xFF),
            UInt8(((full & 7) << 5) | 0x1F),
            0xFC,
        ])
    }
}
