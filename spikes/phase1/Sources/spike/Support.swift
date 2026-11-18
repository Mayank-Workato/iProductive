import Foundation
import AVFoundation

/// Wall clock started at construction.
final class RunClock {
    private let start = DispatchTime.now()
    var now: Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9 }
}

/// Thread-safe holder for the amount of audio fed so far (seconds).
final class FedPosition {
    private let lock = NSLock()
    private var value = 0.0
    var seconds: Double {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// Appends one JSON object per line. Each event records when it arrived (wall) and how much
/// audio had been fed at that moment (audioPos); with real-time pacing these are ~equal.
final class EventLog {
    private let handle: FileHandle
    private let lock = NSLock()

    init(path: String) throws {
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    }

    func write(_ fields: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        lock.lock(); defer { lock.unlock() }
        handle.write(data)
        handle.write(Data("\n".utf8))
    }

    func close() { try? handle.close() }
}

/// Reads a mono WAV (any rate) into Float32 samples.
func loadSamples(path: String) throws -> (samples: [Float], rate: Double) {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.processingFormat.sampleRate,
                               channels: 1, interleaved: false)!
    let frames = AVAudioFrameCount(file.length)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
        throw SpikeError("cannot allocate buffer")
    }
    try file.read(into: buffer)
    let ptr = buffer.floatChannelData![0]
    return (Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength))), format.sampleRate)
}

/// 16-bit PCM mono WAV bytes.
func wavData(samples: ArraySlice<Float>, rate: Int) -> Data {
    var pcm = Data(capacity: samples.count * 2)
    for s in samples {
        let v = Int16(max(-1, min(1, s)) * 32767)
        withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
    }
    func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    var d = Data()
    d.append("RIFF".data(using: .ascii)!); d.append(le32(UInt32(36 + pcm.count)))
    d.append("WAVE".data(using: .ascii)!); d.append("fmt ".data(using: .ascii)!)
    d.append(le32(16)); d.append(le16(1)); d.append(le16(1))
    d.append(le32(UInt32(rate))); d.append(le32(UInt32(rate * 2))); d.append(le16(2)); d.append(le16(16))
    d.append("data".data(using: .ascii)!); d.append(le32(UInt32(pcm.count)))
    d.append(pcm)
    return d
}

struct SpikeError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

/// Sleeps until `clock.now >= due`.
func sleepUntil(_ due: Double, clock: RunClock) async {
    let wait = due - clock.now
    if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
}
