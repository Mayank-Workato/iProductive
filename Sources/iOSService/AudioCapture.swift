import AVFoundation
import Foundation
import PCChannel
import PersonalCoachLib
import ScreenCaptureKit

/// The two call tracks: "mic" (you) from the microphone, "system" (them) from the Mac's audio
/// output through ScreenCaptureKit, plus "dictation" while the dictation key is held. Each track
/// is published twice:
///
///   topic audio      {track, seq, index, start_ms, mono_ns, sample_rate: 16000, channels: 1, format: "f32le", frames}
///                    payload: float32 samples, for speech engines (lossy topic). index is the
///                    track's sample count before this chunk, so a reader can place chunks after a drop.
///   topic audio.aac  {track, seq, start_ms, packets, sample_rate: 16000, bitrate}
///                    payload: AAC-LC ADTS frames, appendable into a playable .aac file (not lossy;
///                    call tracks only)
///
///   capture.start {tracks?: ["mic", "system"]}  -> {tracks, started_ms}
///   capture.stop                                -> {}
///   capture.status                              -> {running, tracks}
///   dictation.start                             -> {started_ms}   (own microphone track, no AAC)
///   dictation.stop                              -> {seconds}
///   audio.decode {format: "aac"} + ADTS bytes   -> {frames, sample_rate} + float32 samples
///   test.feed {track, path, speed?, aac?}       -> {seconds}   (test homes only: a sound file as a track)
///
/// start_ms is the system clock at the first sample plus the samples since, so a track's timeline
/// has no gaps or jumps even if the clock changes during a call; mono_ns is the same on the
/// monotonic clock.
final class AudioCapture: NSObject, @unchecked Sendable, SCStreamDelegate {
    /// Receives every chunk of a track in order: samples, index of the first one, track start (ms).
    typealias Tap = ([Float], Int64, Int64) -> Void

    private weak var server: PCServer?
    private let lock = NSLock()
    private var mic: MicrophoneRecorder?
    private var stream: SCStream?
    private var output: AudioOutput?
    private var tracks: [String: TrackState] = [:]
    private var dictation: (MicrophoneRecorder, TrackState)?
    private var taps: [String: [UUID: Tap]] = [:]
    private let audioQueue = DispatchQueue(label: "pc.capture.system", qos: .userInteractive)

    /// In-process listeners (Apple speech) get the same samples as the audio topic, without the channel.
    func addTap(_ track: String, _ fn: @escaping Tap) -> UUID {
        let id = UUID()
        lock.withLock { taps[track, default: [:]][id] = fn }
        return id
    }

    func removeTap(_ id: UUID) {
        lock.withLock { for k in taps.keys { taps[k]?[id] = nil } }
    }

    fileprivate func tapsFor(_ track: String) -> [Tap] {
        lock.withLock { taps[track].map { Array($0.values) } ?? [] }
    }

    private func makeTrack(_ name: String, aac: Bool = true) -> TrackState {
        TrackState(name: name, server: server, aac: aac) { [weak self] in self?.tapsFor(name) ?? [] }
    }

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
        server.handle("dictation.start") { [self] _, _ in
            try startDictation()
            return (["started_ms": PCCodec.nowMs()], Data())
        }
        server.handle("dictation.stop") { [self] _, _ in
            let seconds = stopDictation()
            return (["seconds": seconds], Data())
        }
        server.handle("audio.decode") { body, payload in
            guard (body["format"] as? String ?? "aac") == "aac" else {
                throw PCChannelError("bad_request", "only aac is supported")
            }
            let samples = try await Task.detached { try AACDecoder.decode(payload) }.value
            let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
            return (["frames": samples.count, "sample_rate": 16_000], data)
        }
        server.handle("test.feed") { [self] body, _ in
            guard server.paths.testing else { throw PCChannelError("forbidden", "test.feed needs a test home") }
            guard let path = body["path"] as? String else { throw PCChannelError("bad_request", "path is required") }
            let track = body["track"] as? String ?? "mic"
            let speed = (body["speed"] as? NSNumber)?.doubleValue ?? 1
            let aac = body["aac"] as? Bool ?? false
            let seconds = try await feed(path: path, track: track, speed: speed, aac: aac)
            return (["seconds": seconds], Data())
        }
    }

    func start(_ wanted: [String]) async throws {
        if lock.withLock({ !tracks.isEmpty }) { await stop() }
        if wanted.contains("mic") {
            let state = makeTrack("mic")
            let recorder = MicrophoneRecorder()
            recorder.onAudioBuffer = { buffer, _ in state.append(buffer) }
            try recorder.startRecording()
            lock.withLock { tracks["mic"] = state; mic = recorder }
        }
        if wanted.contains("system") {
            let state = makeTrack("system")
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
        _ = stopDictation()
    }

    /// A separate microphone tap, so dictation works with or without a call in progress.
    func startDictation() throws {
        _ = stopDictation()
        let state = makeTrack("dictation", aac: false)
        let recorder = MicrophoneRecorder()
        recorder.onAudioBuffer = { buffer, _ in state.append(buffer) }
        try recorder.startRecording()
        lock.withLock { dictation = (recorder, state) }
    }

    func stopDictation() -> Double {
        guard let (recorder, state) = lock.withLock({ () -> (MicrophoneRecorder, TrackState)? in
            let d = dictation; dictation = nil; return d
        }) else { return 0 }
        try? recorder.stopRecording()
        state.finish()
        return state.seconds
    }

    /// Plays a sound file into a track as if it were captured, at `speed` times real time (0: as fast as possible).
    func feed(path: String, track: String, speed: Double, aac: Bool) async throws -> Double {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        let chunk = AVAudioFrameCount(format.sampleRate / 10)
        let state = makeTrack(track, aac: aac)
        while file.framePosition < file.length {
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
            try file.read(into: buf, frameCount: chunk)
            if buf.frameLength == 0 { break }
            state.append(buf)
            if speed > 0 { try await Task.sleep(nanoseconds: UInt64(100_000_000 / speed)) }
        }
        state.finish()
        return state.seconds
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

/// One track: converts to 16 kHz mono, keeps the sample clock, publishes raw and AAC, feeds taps.
private final class TrackState: @unchecked Sendable {
    let name: String
    weak var server: PCServer?
    private let converter = PCMConverter()
    private let aac: AACEncoder?
    private let taps: () -> [AudioCapture.Tap]
    private let lock = NSLock()
    private var startMs: Int64 = 0
    private var startMono: Int64 = 0
    private var samples: Int64 = 0
    private var seq = 0
    private var aacSeq = 0
    private var aacSamples: Int64 = 0

    init(name: String, server: PCServer?, aac: Bool, taps: @escaping () -> [AudioCapture.Tap]) {
        self.name = name
        self.server = server
        self.aac = aac ? AACEncoder() : nil
        self.taps = taps
    }

    var seconds: Double { lock.withLock { Double(samples) / 16_000 } }

    func append(_ buffer: AVAudioPCMBuffer) {
        let pcm = converter.convert(buffer)
        guard !pcm.isEmpty else { return }
        lock.lock()
        if samples == 0 {
            startMs = PCCodec.nowMs() - Int64(pcm.count) * 1000 / 16_000
            startMono = Int64(DispatchTime.now().uptimeNanoseconds) - Int64(pcm.count) * 62_500
        }
        let index = samples
        let trackStart = startMs
        let body: [String: Any] = [
            "track": name, "seq": seq, "index": index, "start_ms": startMs + samples * 1000 / 16_000,
            "mono_ns": startMono + samples * 62_500, "sample_rate": 16_000, "channels": 1,
            "format": "f32le", "frames": pcm.count,
        ]
        let aacStart = startMs + aacSamples * 1000 / 16_000
        samples += Int64(pcm.count)
        seq += 1
        let packets = aac?.encode(pcm) ?? []
        var aacBody: [String: Any]?
        if !packets.isEmpty {
            aacBody = ["track": name, "seq": aacSeq, "start_ms": aacStart, "packets": packets.count,
                       "sample_rate": 16_000, "bitrate": AACEncoder.bitrate]
            aacSeq += 1
            aacSamples += Int64(packets.count * 1024)
        }
        // Taps run inside the lock so chunks reach them in order even when two threads append.
        for tap in taps() { tap(pcm, index, trackStart) }
        lock.unlock()
        let data = pcm.withUnsafeBufferPointer { Data(buffer: $0) }
        server?.publish("audio", body: body, payload: data, lossy: true)
        if let aacBody { server?.publish("audio.aac", body: aacBody, payload: packets.joined()) }
    }

    func finish() {
        guard let aac else { return }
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

/// ADTS AAC-LC (as written by AACEncoder) back to 16 kHz mono float, for the after-call transcript.
/// The decoder's priming delay is trimmed, so sample 0 lines up with the track's first sample.
enum AACDecoder {
    static let primingFrames = 2112

    static func decode(_ data: Data) throws -> [Float] {
        let bytes = [UInt8](data)
        var packets: [(start: Int, length: Int)] = []
        var i = 0
        while i + 7 <= bytes.count {
            guard bytes[i] == 0xFF, bytes[i + 1] & 0xF0 == 0xF0 else {
                throw PCChannelError("bad_request", "not an ADTS stream at byte \(i)")
            }
            let header = (bytes[i + 1] & 1) == 1 ? 7 : 9
            let length = (Int(bytes[i + 3] & 3) << 11) | (Int(bytes[i + 4]) << 3) | (Int(bytes[i + 5]) >> 5)
            guard length > header, i + length <= bytes.count else { break }
            packets.append((i + header, length - header))
            i += length
        }
        guard !packets.isEmpty else { return [] }

        var desc = AudioStreamBasicDescription(mSampleRate: 16_000, mFormatID: kAudioFormatMPEG4AAC,
                                               mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
                                               mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &desc),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else {
            throw PCChannelError("unavailable", "no AAC decoder")
        }
        let maxPacket = packets.map(\.length).max() ?? 1
        let batch = 64
        var next = 0
        var out: [Float] = []
        out.reserveCapacity(packets.count * 1024)
        while true {
            guard let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(batch * 1024)) else { break }
            var error: NSError?
            let status = converter.convert(to: pcm, error: &error) { _, inputStatus in
                guard next < packets.count else { inputStatus.pointee = .endOfStream; return nil }
                let n = min(batch, packets.count - next)
                let buf = AVAudioCompressedBuffer(format: input, packetCapacity: AVAudioPacketCount(n), maximumPacketSize: maxPacket)
                var offset = 0
                bytes.withUnsafeBufferPointer { src in
                    for k in 0..<n {
                        let p = packets[next + k]
                        buf.data.advanced(by: offset).copyMemory(from: src.baseAddress! + p.start, byteCount: p.length)
                        buf.packetDescriptions![k] = AudioStreamPacketDescription(mStartOffset: Int64(offset),
                                                                                 mVariableFramesInPacket: 0,
                                                                                 mDataByteSize: UInt32(p.length))
                        offset += p.length
                    }
                }
                buf.packetCount = AVAudioPacketCount(n)
                buf.byteLength = UInt32(offset)
                next += n
                inputStatus.pointee = .haveData
                return buf
            }
            if status == .error { throw PCChannelError("internal", "AAC decode failed: \(error?.localizedDescription ?? "")") }
            if pcm.frameLength > 0 {
                out.append(contentsOf: UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)))
            }
            if status == .endOfStream || (status == .inputRanDry && next >= packets.count) { break }
        }
        return Array(out.dropFirst(min(primingFrames, out.count)))
    }
}
