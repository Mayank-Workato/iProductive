import Foundation
import PCChannel

/// Wires every macOS capability to the channel. Each area lives in its own file.
final class IOSService: @unchecked Sendable {
    let server: PCServer
    let paths: PCPaths
    private var retained: [AnyObject] = []
    private let tone = ToneGenerator()
    private let activity = ActivityMonitor()
    private let audio = AudioCapture()
    private lazy var speech = SpeechHub(audio: audio)
    private let input = InputServices()

    init(server: PCServer, paths: PCPaths) {
        self.server = server
        self.paths = paths
    }

    func retain(_ obj: AnyObject) { retained.append(obj) }

    func register() {
        server.status = { ("ok", [:]) }
        FileAccess.register(server)
        activity.register(server)
        audio.register(server)
        ScreenAccess.register(server)
        AXReader.register(server)
        SystemServices.register(server)
        speech.register(server)
        TextServices.register(server)
        input.register(server)
        server.handle("test.echo") { body, payload in (["got": body], payload) }
        server.handle("test.tone.start") { [self] body, _ in
            let track = body["track"] as? String ?? "mic"
            let chunkMs = (body["chunk_ms"] as? NSNumber)?.intValue ?? 20
            let durationMs = (body["duration_ms"] as? NSNumber)?.intValue ?? 1000
            tone.start(track: track, chunkMs: chunkMs, durationMs: durationMs) { [server] meta, samples in
                server.publish("audio", body: meta, payload: samples, lossy: true)
            }
            return (["started": true], Data())
        }
        // A sine wave through the AAC encoder, to check the encoder without a microphone.
        server.handle("test.aac") { body, _ in
            let seconds = (body["seconds"] as? NSNumber)?.doubleValue ?? 1
            let n = Int(seconds * 16_000)
            let samples = (0..<n).map { Float(sin(Double($0) * 2 * .pi * 440 / 16_000) * 0.3) }
            let enc = AACEncoder()
            var packets: [Data] = []
            for i in stride(from: 0, to: n, by: 1600) { packets += enc.encode(Array(samples[i..<min(n, i + 1600)])) }
            packets += enc.flush()
            return (["packets": packets.count], packets.joined())
        }
        server.handle("test.tone.stop") { [self] _, _ in
            tone.stop()
            return ([:], Data())
        }
    }

    func shutdown() {
        tone.stop()
        let done = DispatchSemaphore(value: 0)
        Task { await speech.stopAll(); await audio.stop(); done.signal() }
        _ = done.wait(timeout: .now() + 2)
    }
}

/// Publishes a synthetic 440 Hz tone as real-time 16 kHz audio events. Used to measure the
/// channel's delay without needing a microphone.
final class ToneGenerator: @unchecked Sendable {
    private let queue = DispatchQueue(label: "pc.tone")
    private var timer: DispatchSourceTimer?

    func start(track: String, chunkMs: Int, durationMs: Int,
               emit: @escaping ([String: Any], Data) -> Void) {
        stop()
        let rate = 16000
        let frames = rate * chunkMs / 1000
        let total = max(1, durationMs / chunkMs)
        var seq = 0
        var phase = 0.0
        let t = DispatchSource.makeTimerSource(queue: queue)
        let startWall = PCCodec.nowMs()
        t.schedule(deadline: .now() + .milliseconds(chunkMs), repeating: .milliseconds(chunkMs), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in
            var samples = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                samples[i] = Float(sin(phase) * 0.2)
                phase += 2 * Double.pi * 440 / Double(rate)
            }
            let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
            let meta: [String: Any] = [
                "track": track, "seq": seq, "start_ms": startWall + Int64(seq * chunkMs),
                "mono_ns": Int64(DispatchTime.now().uptimeNanoseconds) - Int64(chunkMs) * 1_000_000,
                "sample_rate": rate, "channels": 1, "format": "f32le", "frames": frames,
                "sent_ms": PCCodec.nowMs(),
            ]
            emit(meta, data)
            seq += 1
            if seq >= total { self?.stop() }
        }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}
