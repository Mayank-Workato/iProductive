import Foundation
import AVFoundation
import PersonalCoachLib

// MARK: - Fakes

private final class FakeEngine: LiveEngine {
    var onUpdate: ((LiveUpdate) -> Void)?
    var startedWith: [String]?
    var finished = false
    func start(glossary: [String]) async throws { startedWith = glossary }
    func append(samples: [Float]) {}
    func finish() async { finished = true }
    func send(_ text: String, _ start: Double, _ end: Double, final: Bool) {
        onUpdate?(LiveUpdate(text: text, start: start, end: end, isFinal: final))
    }
}

private final class FakeRefiner: SegmentRefiner {
    var isAvailable = true
    var result: Result<String, Error> = .success("")
    private let lock = NSLock()
    private var _calls: [(count: Int, prompt: String)] = []
    var calls: [(count: Int, prompt: String)] { lock.withLock { _calls } }
    func refine(samples: [Float], sampleRate: Int, prompt: String) async throws -> String {
        lock.withLock { _calls.append((samples.count, prompt)) }
        return try result.get()
    }
}

private final class Collected {
    private let lock = NSLock()
    private var items: [StoredSegment] = []
    func add(_ s: StoredSegment) { lock.withLock { items.append(s) } }
    var all: [StoredSegment] { lock.withLock { items } }
}

private struct Boom: Error {}

private func makeHybrid(refiner: SegmentRefiner?, glossary: Glossary = Glossary(), offset: Double = 0)
    -> (HybridTranscriber, FakeEngine, Collected) {
    let engine = FakeEngine()
    let out = Collected()
    let h = HybridTranscriber(eventID: UUID(), speaker: "You", engine: engine, refiner: refiner,
                              glossary: glossary, timeOffset: offset, emit: out.add)
    return (h, engine, out)
}

/// Feeds `seconds` of silence so the ring holds audio for the segment ranges used below.
private func feed(_ h: HybridTranscriber, seconds: Double) {
    h.append(samples: [Float](repeating: 0.1, count: Int(seconds * 16_000)))
}

// MARK: - Tests

func runPhase1Tests() async {
    print("\n=== Phase 1: Streaming transcription ===")

    test("AudioRing: slice returns the requested range") {
        let ring = AudioRing(capacitySeconds: 10)
        ring.append((0..<32_000).map { Float($0) })   // 2 s
        let s = ring.slice(from: 0.5, to: 1.0)
        try assertEqual(s?.count, 8_000)
        try assertEqual(s?.first, 8_000)
        try assertEqual(ring.totalSeconds, 2.0)
    }

    test("AudioRing: old audio is dropped but times stay absolute") {
        let ring = AudioRing(capacitySeconds: 2)
        for _ in 0..<10 { ring.append([Float](repeating: 1, count: 16_000)) }   // 10 s
        try assertEqual(ring.totalSeconds, 10.0)
        try assertNil(ring.slice(from: 0, to: 1), "first second should be gone")
        try assertNotNil(ring.slice(from: 9, to: 10))
        let clamped = ring.slice(from: 0, to: 10)
        try expect((clamped?.count ?? 0) <= 2 * 16_000 + 4_000, "window should stay near capacity")
    }

    test("AudioRing: empty and inverted ranges are nil") {
        let ring = AudioRing(capacitySeconds: 5)
        ring.append([Float](repeating: 0, count: 16_000))
        try assertNil(ring.slice(from: 2, to: 3))
        try assertNil(ring.slice(from: 0.8, to: 0.2))
    }

    test("WAVEncoder: header and length") {
        let wav = WAVEncoder.encode(samples: [0, 1, -1, 0.5], sampleRate: 16_000)
        try assertEqual(wav.count, 44 + 8)
        try assertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
        try assertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        let rate = wav.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        try assertEqual(UInt32(littleEndian: rate), 16_000)
    }

    test("Glossary: ignores comments, blanks and case-insensitive duplicates") {
        let g = Glossary(text: "Workato\n# customers\n\n  NetSuite \nworkato\nPriya")
        try assertEqual(g.terms, ["Workato", "NetSuite", "Priya"])
    }

    test("Glossary: whisper prompt is capped and keeps the first terms") {
        let g = Glossary(terms: (0..<200).map { "Term\($0)" })
        let prompt = g.whisperPrompt(maxCharacters: 50)
        try expect(prompt.count <= 50)
        try expect(prompt.hasPrefix("Term0, Term1"))
        try assertEqual(Glossary().whisperPrompt(), "")
    }

    test("RefinementGuard: accepts a normal refinement") {
        let c = RefinementGuard.choose(live: "send the order form by friday", refined: "Send the order form by Friday.")
        try expect(c.usedRefined)
        try assertEqual(c.text, "Send the order form by Friday.")
    }

    test("RefinementGuard: rejects empty, tags and wildly different length") {
        try expect(!RefinementGuard.choose(live: "hello there everyone today", refined: "  ").usedRefined)
        try expect(!RefinementGuard.choose(live: "hello there everyone today", refined: "[BLANK_AUDIO]").usedRefined)
        try expect(!RefinementGuard.choose(live: "hello there everyone today", refined: "(music)").usedRefined)
        try expect(!RefinementGuard.choose(live: "hello there everyone today", refined: "♪ la la ♪").usedRefined)
        let long = String(repeating: "thanks for watching ", count: 10)
        let c = RefinementGuard.choose(live: "hello there everyone today", refined: long)
        try expect(!c.usedRefined)
        try assertEqual(c.text, "hello there everyone today")
    }

    test("OverlapTrimmer: drops words repeated from the end of the previous segment") {
        try assertEqual(OverlapTrimmer.trimLeading(refined: "Absolutely. I will draft an agenda", previous: "maybe 45 minutes. Absolutely"),
                        "I will draft an agenda")
        try assertEqual(OverlapTrimmer.trimLeading(refined: "the open items", previous: "walk through the open"),
                        "items")
    }

    test("OverlapTrimmer: keeps repeated words that the live text also starts with") {
        try assertEqual(OverlapTrimmer.trimLeading(refined: "Right, thanks again", previous: "Exactly right.",
                                                   live: "Right, thanks again"), "Right, thanks again")
        try assertEqual(OverlapTrimmer.trimLeading(refined: "Absolutely I will draft", previous: "in December Absolutely",
                                                   live: "I will draft"), "I will draft")
    }

    test("OverlapTrimmer: leaves unrelated text alone") {
        try assertEqual(OverlapTrimmer.trimLeading(refined: "Next topic please", previous: "That was it"), "Next topic please")
        try assertEqual(OverlapTrimmer.trimLeading(refined: "Okay", previous: "Okay"), "Okay", "never trim a segment to nothing")
        try assertEqual(OverlapTrimmer.trimLeading(refined: "Hello there", previous: nil), "Hello there")
    }

    test("RefinementGuard: short segments tolerate more length change") {
        try expect(RefinementGuard.choose(live: "okay", refined: "Okay, sure.").usedRefined)
    }

    await testAsync("Hybrid: partials share one id and are not final") {
        let (h, engine, out) = makeHybrid(refiner: nil)
        try await h.start()
        engine.send("send the", 0, 1, final: false)
        engine.send("send the order form", 0, 2, final: false)
        let segs = out.all
        try assertEqual(segs.count, 2)
        try assertEqual(segs[0].id, segs[1].id)
        try expect(!segs[0].isFinal && !segs[1].isFinal)
        try assertEqual(segs[1].text, "send the order form")
        try assertEqual(segs[1].speaker, "You")
    }

    await testAsync("Hybrid: without a refiner the live final is final immediately") {
        let (h, engine, out) = makeHybrid(refiner: nil)
        try await h.start()
        engine.send("hello", 0, 2, final: false)
        engine.send("Hello there.", 0, 2, final: true)
        let segs = out.all
        try assertEqual(segs.last?.isFinal, true)
        try assertEqual(segs.last?.text, "Hello there.")
        try assertEqual(segs.first?.id, segs.last?.id)
    }

    await testAsync("Hybrid: refined text replaces the live text under the same id") {
        let refiner = FakeRefiner()
        refiner.result = .success("Today I want to walk through the Workato migration.")
        let (h, engine, out) = makeHybrid(refiner: refiner, glossary: Glossary(terms: ["Workato", "NetSuite"]))
        try await h.start()
        feed(h, seconds: 8)
        engine.send("today I want to walk through the Wercado migration", 0, 6, final: false)
        engine.send("Today I want to walk through the Wercado migration.", 0, 6, final: true)
        await h.stop()
        let segs = out.all
        try assertEqual(segs.count, 3)                     // partial, pending live final, refined final
        try expect(!segs[1].isFinal, "live final must stay pending while Whisper runs")
        try expect(segs[2].isFinal)
        try assertEqual(segs[2].text, "Today I want to walk through the Workato migration.")
        try assertEqual(Set(segs.map(\.id)).count, 1)
        try assertEqual(refiner.calls.count, 1)
        try assertEqual(refiner.calls[0].prompt, "Workato, NetSuite")
        // 6 s segment plus 0.15 s padding on the trailing side (the leading side clamps at 0)
        try expect(abs(Double(refiner.calls[0].count) / 16_000 - 6.15) < 0.01, "refiner got \(refiner.calls[0].count) samples")
    }

    await testAsync("Hybrid: refiner error falls back to the live text as final") {
        let refiner = FakeRefiner()
        refiner.result = .failure(Boom())
        let (h, engine, out) = makeHybrid(refiner: refiner)
        try await h.start()
        feed(h, seconds: 4)
        engine.send("hello world again", 0, 3, final: true)
        await h.stop()
        try assertEqual(out.all.last?.isFinal, true)
        try assertEqual(out.all.last?.text, "hello world again")
    }

    await testAsync("Hybrid: a hallucinated refinement is rejected") {
        let refiner = FakeRefiner()
        refiner.result = .success("[BLANK_AUDIO]")
        let (h, engine, out) = makeHybrid(refiner: refiner)
        try await h.start()
        feed(h, seconds: 4)
        engine.send("we should ship this week", 0, 3, final: true)
        await h.stop()
        try assertEqual(out.all.last?.text, "we should ship this week")
        try assertEqual(out.all.last?.isFinal, true)
    }

    await testAsync("Hybrid: very short segments are not sent to Whisper") {
        let refiner = FakeRefiner()
        refiner.result = .success("Great.")
        let (h, engine, out) = makeHybrid(refiner: refiner)
        try await h.start()
        feed(h, seconds: 2)
        engine.send("Great.", 0, 0.4, final: true)
        await h.stop()
        try assertEqual(refiner.calls.count, 0)
        try assertEqual(out.all.last?.isFinal, true)
    }

    await testAsync("Hybrid: an unavailable refiner behaves like none") {
        let refiner = FakeRefiner()
        refiner.isAvailable = false
        let (h, engine, out) = makeHybrid(refiner: refiner)
        try await h.start()
        feed(h, seconds: 4)
        engine.send("hello world again", 0, 3, final: true)
        await h.stop()
        try assertEqual(refiner.calls.count, 0)
        try assertEqual(out.all.count, 1)
        try assertEqual(out.all[0].isFinal, true)
    }

    await testAsync("Hybrid: a queued refinement past its deadline is skipped") {
        let refiner = FakeRefiner()
        refiner.result = .success("This should never be used.")
        let (h, engine, out) = makeHybrid(refiner: refiner)
        h.refineDeadline = -1
        try await h.start()
        feed(h, seconds: 4)
        engine.send("hello world again", 0, 3, final: true)
        await h.stop()
        try assertEqual(refiner.calls.count, 0)
        try assertEqual(out.all.last?.text, "hello world again")
        try assertEqual(out.all.last?.isFinal, true)
    }

    await testAsync("Hybrid: each segment after a final gets a new id, refinements run in order") {
        let refiner = FakeRefiner()
        refiner.result = .success("Second sentence here now.")
        let (h, engine, out) = makeHybrid(refiner: refiner)
        try await h.start()
        feed(h, seconds: 12)
        engine.send("first sentence", 0, 3, final: true)
        engine.send("second sentence here", 4, 8, final: true)
        await h.stop()
        let finals = out.all.filter(\.isFinal)
        try assertEqual(finals.count, 2)
        try expect(finals[0].id != finals[1].id)
        try expect(finals[0].startTime < finals[1].startTime)
    }

    await testAsync("Hybrid: overlap with the previous final is trimmed from the refinement") {
        let refiner = FakeRefiner()
        let (h, engine, out) = makeHybrid(refiner: refiner)
        try await h.start()
        feed(h, seconds: 12)
        refiner.result = .success("maybe 45 minutes in December Absolutely")
        engine.send("maybe 45 minutes in December Absolutely", 0, 4, final: true)
        await h.stop()
        refiner.result = .success("Absolutely I will draft the agenda")
        engine.send("I will draft the agenda", 4, 8, final: true)
        await h.stop()
        let finals = out.all.filter(\.isFinal)
        try assertEqual(finals.last?.text, "I will draft the agenda")
    }

    await testAsync("Hybrid: the previous segment's text is passed to Whisper as context") {
        let refiner = FakeRefiner()
        refiner.result = .success("first sentence about Workato")
        let (h, engine, _) = makeHybrid(refiner: refiner, glossary: Glossary(terms: ["Workato"]))
        try await h.start()
        feed(h, seconds: 12)
        engine.send("first sentence about Workato", 0, 3, final: true)
        engine.send("second sentence here today", 4, 8, final: true)
        await h.stop()
        try assertEqual(refiner.calls.count, 2)
        try assertEqual(refiner.calls[0].prompt, "Workato")
        try expect(refiner.calls[1].prompt.hasPrefix("Workato. "), "prompt was \(refiner.calls[1].prompt)")
        try expect(refiner.calls[1].prompt.hasSuffix("first sentence about Workato"), "prompt was \(refiner.calls[1].prompt)")
    }

    await testAsync("Hybrid: empty updates are ignored; an empty final finalizes the open segment with its last partial") {
        let (h, engine, out) = makeHybrid(refiner: nil)
        try await h.start()
        engine.send("   ", 0, 1, final: false)
        try assertEqual(out.all.count, 0)
        engine.send("", 0, 1, final: true)
        try assertEqual(out.all.count, 0, "an empty final with nothing open emits nothing")
        engine.send("hello", 0, 1, final: false)
        engine.send("", 0, 1, final: true)
        engine.send("next", 2, 3, final: false)
        let all = out.all
        try assertEqual(all.count, 3)
        try expect(all[1].id == all[0].id && all[1].isFinal && all[1].text == "hello", "open partial must end final")
        try expect(all[2].id != all[0].id, "segment after the empty final starts fresh")
    }

    await testAsync("Hybrid: stop finalizes a segment the engine left open") {
        let (h, engine, out) = makeHybrid(refiner: nil)
        try await h.start()
        engine.send("trailing words", 4, 5, final: false)
        await h.stop()
        let last = out.all.last
        try expect(last?.isFinal == true && last?.text == "trailing words", "got \(String(describing: last))")
        try expect(Set(out.all.map(\.id)).count == 1)
    }

    await testAsync("Hybrid: Whisper context follows segment order even when a short final skips refinement") {
        let refiner = FakeRefiner(); refiner.result = .success("long refined")
        let (h, engine, _) = makeHybrid(refiner: refiner)
        feed(h, seconds: 10)
        try await h.start()
        engine.send("first long segment", 0, 3, final: true)     // queued for refinement
        engine.send("ok", 3.1, 3.3, final: true)                  // too short: final at once
        engine.send("third long segment", 4, 7, final: true)      // queued after the first
        await h.stop()
        try assertEqual(refiner.calls.count, 2)
        try expect(!refiner.calls[0].prompt.contains("ok"), "first segment must not see later text: \(refiner.calls[0].prompt)")
        try expect(refiner.calls[1].prompt.hasSuffix("ok"), "third segment's context is the short one before it: \(refiner.calls[1].prompt)")
    }

    await testAsync("DeferredRefiner: unavailable until attached, then delegates") {
        let d = DeferredRefiner()
        try expect(!d.isAvailable)
        var threw = false
        do { _ = try await d.refine(samples: [], sampleRate: 16_000, prompt: "") } catch { threw = true }
        try expect(threw)
        let inner = FakeRefiner(); inner.result = .success("x")
        d.attach(inner)
        try expect(d.isAvailable)
        try assertEqual(try await d.refine(samples: [0], sampleRate: 16_000, prompt: "p"), "x")
    }

    await testAsync("Hybrid: before the refiner is ready, finals keep the live text") {
        let d = DeferredRefiner()
        let (h, engine, out) = makeHybrid(refiner: d)
        feed(h, seconds: 5)
        try await h.start()
        engine.send("early words here", 0, 2, final: true)
        await h.stop()
        try expect(out.all.last?.isFinal == true && out.all.last?.text == "early words here")
    }

    await testAsync("Hybrid: time offset shifts stored times but not the audio slice") {
        let refiner = FakeRefiner()
        refiner.result = .success("hello there my friend")
        let (h, engine, out) = makeHybrid(refiner: refiner, offset: 100)
        try await h.start()
        feed(h, seconds: 5)
        engine.send("hello there my friend", 1, 3, final: true)
        await h.stop()
        try assertEqual(out.all.last?.startTime, 101)
        try assertEqual(out.all.last?.endTime, 103)
        try expect(abs(Double(refiner.calls[0].count) / 16_000 - 2.3) < 0.01)
    }

    await testAsync("Hybrid: start passes the glossary to the engine and stop finishes it") {
        let (h, engine, _) = makeHybrid(refiner: nil, glossary: Glossary(terms: ["Workato", "Priya"]))
        try await h.start()
        try assertEqual(engine.startedWith, ["Workato", "Priya"])
        await h.stop()
        try expect(engine.finished)
    }

    await testAsync("Hybrid: segments flow into the unified store and revise in place") {
        let dbPath = FileManager.default.temporaryDirectory.appendingPathComponent("PersonalCoachP1-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: dbPath) }
        let store = try UnifiedStore(path: dbPath)
        let event = TimelineEvent(kind: .meeting, sourceApp: "Test", title: "t", startedAt: Date())
        try store.upsert(event)
        let refiner = FakeRefiner()
        refiner.result = .success("Today we ship Workato recipes.")
        let engine = FakeEngine()
        let h = HybridTranscriber(eventID: event.id, speaker: "Them", engine: engine, refiner: refiner) { seg in
            try? store.upsert(segments: [seg])
        }
        try await h.start()
        feed(h, seconds: 6)
        engine.send("today we ship workato recipes", 0, 4, final: false)
        engine.send("Today we ship Wercado recipes.", 0, 4, final: true)
        await h.stop()
        let rows = try store.segments(eventID: event.id)
        try assertEqual(rows.count, 1)
        try assertEqual(rows[0].text, "Today we ship Workato recipes.")
        try expect(rows[0].isFinal)
        try assertEqual(rows[0].speaker, "Them")
    }

    test("PCMConverter: 48 kHz stereo stream becomes 16 kHz mono without losing audio") {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let converter = PCMConverter()
        var total = 0
        var peak: Float = 0
        // The resampler holds back a few hundred samples of latency, so judge the stream, not one buffer.
        for _ in 0..<20 {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            buffer.frameLength = 4_800
            for c in 0..<2 { for i in 0..<4_800 { buffer.floatChannelData![c][i] = sinf(Float(i) * 0.05) * 0.5 } }
            let out = converter.convert(buffer)
            total += out.count
            peak = max(peak, out.map(abs).max() ?? 0)
        }
        let expected = 20 * 1_600
        try expect(total > expected - 400 && total <= expected, "got \(total) of \(expected) samples")
        try expect(peak > 0.1, "signal should survive conversion")
    }

    test("PCMConverter: empty buffer gives no samples") {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 100)!
        try assertEqual(PCMConverter().convert(buffer).count, 0)
    }

    test("WhisperServerProcess: free port is an unprivileged, bindable port") {
        let a = try WhisperServerProcess.freePort()
        try expect(a > 1024)
        // The port must really be free: binding it again succeeds.
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
        var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1"); addr.sin_port = a.bigEndian
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try assertEqual(rc, 0, "port \(a) was not free")
    }
}

// MARK: - Optional end-to-end check (real engines)

/// Runs the real Apple engine and a real whisper-server over the spike's call recording, in real time.
/// Off by default: `PC_INTEGRATION_WAV=/path/clean.wav PERSONALCOACH_WHISPER_MODEL=/path/model.bin
/// PC_INTEGRATION_REF=/path/reference.json swift run PersonalCoachTests`
func runPhase1IntegrationIfRequested() async {
    let env = ProcessInfo.processInfo.environment
    guard #available(macOS 26.0, *), let wavPath = env["PC_INTEGRATION_WAV"] else {
        print("\n(skipped: Phase 1 integration — set PC_INTEGRATION_WAV to run it)")
        return
    }
    print("\n=== Phase 1 integration (real Apple engine + Whisper) ===")

    func words(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "[^a-z0-9' ]", with: " ", options: .regularExpression)
            .split(separator: " ").map(String.init)
    }
    func wer(_ ref: [String], _ hyp: [String]) -> Double {
        var d = Array(0...hyp.count)
        for i in 1...max(ref.count, 1) {
            var prev = d[0]; d[0] = i
            for j in 1...max(hyp.count, 1) where j <= hyp.count {
                let tmp = d[j]
                d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (ref[i - 1] == hyp[j - 1] ? 0 : 1))
                prev = tmp
            }
        }
        return Double(d[hyp.count]) / Double(max(ref.count, 1))
    }

    do {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: wavPath))
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return }
        try file.read(into: buf)
        let samples = PCMConverter().convert(buf)

        let glossary = Glossary(terms: (env["PC_INTEGRATION_TERMS"] ?? "Workato,NetSuite,Salesforce,MCP,Priya,Daniel,Acme")
            .split(separator: ",").map(String.init))
        let out = Collected()
        var server: WhisperServerProcess?
        var refiner: SegmentRefiner?
        if WhisperServerProcess.isInstalled {
            let s = WhisperServerProcess()
            try await s.start()
            server = s
            refiner = WhisperServerRefiner(baseURL: s.baseURL!, isAvailable: { s.isRunning })
        }
        defer { server?.stop() }
        print("  whisper refiner: \(refiner == nil ? "NOT available" : "running")")

        let h = HybridTranscriber(eventID: UUID(), speaker: "You", engine: AppleLiveEngine(), refiner: refiner,
                                  glossary: glossary, emit: out.add)
        if env["PC_NO_CONTEXT"] != nil { h.usePreviousTextAsContext = false }
        if let v = env["PC_PAD_LEAD"], let d = Double(v) { h.refineLeadPadding = d }
        if let v = env["PC_PAD_TRAIL"], let d = Double(v) { h.refineTrailPadding = d }
        try await h.start()
        let t0 = Date()
        var firstText: Double?
        let chunk = 1_600
        var i = 0
        while i < samples.count {
            let n = min(chunk, samples.count - i)
            let due = Double(i) / 16_000
            let wait = due - Date().timeIntervalSince(t0)
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            h.append(samples: Array(samples[i..<(i + n)]))
            if firstText == nil, !out.all.isEmpty { firstText = Date().timeIntervalSince(t0) }
            i += n
        }
        await h.stop()

        let all = out.all
        var latest: [UUID: StoredSegment] = [:]
        for s in all { latest[s.id] = s }
        let finals = latest.values.sorted { $0.startTime < $1.startTime }
        print("  first text after \(String(format: "%.1f", firstText ?? -1)) s; \(all.count) updates, \(finals.count) segments, " +
              "all final: \(finals.allSatisfy(\.isFinal))")
        var lastLive: [UUID: String] = [:]
        for s in all where !s.isFinal { lastLive[s.id] = s.text }
        for s in finals {
            let live = lastLive[s.id] ?? ""
            let same = words(live) == words(s.text)
            print(String(format: "   [%5.1f-%5.1f] ", s.startTime, s.endTime) + s.text)
            if !same { print("        live: " + live) }
        }
        if let dir = env["PC_INTEGRATION_DUMP"] {
            try? finals.map(\.text).joined(separator: " ").write(toFile: dir + "/hybrid.txt", atomically: true, encoding: .utf8)
            try? finals.map { lastLive[$0.id] ?? $0.text }.joined(separator: " ")
                .write(toFile: dir + "/live.txt", atomically: true, encoding: .utf8)
        }
        let liveWords = words(finals.map { lastLive[$0.id] ?? $0.text }.joined(separator: " "))
        if let refPath = env["PC_INTEGRATION_REF"],
           let data = try? Data(contentsOf: URL(fileURLWithPath: refPath)),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            let ref = words(arr.compactMap { $0["text"] as? String }.joined(separator: " "))
            let hyp = words(finals.map(\.text).joined(separator: " "))
            print(String(format: "  WER vs script: %.1f%% hybrid, %.1f%% live-only (%d ref words)",
                         wer(ref, hyp) * 100, wer(ref, liveWords) * 100, ref.count))
        }
        try expect(finals.allSatisfy(\.isFinal), "every segment should end final")
        passedTests += 1; totalTests += 1
    } catch {
        failedTests.append(("Phase1 integration", "\(error)")); totalTests += 1
        print("  FAIL: integration — \(error)")
    }
}

/// Drives the production `LiveTranscriptionSession.makeDefault` (its own whisper-server, two Apple engines)
/// with one wav per track in real time. Off by default:
/// `PC_SESSION_MIC_WAV=a.wav PC_SESSION_SYS_WAV=b.wav swift run PersonalCoachTests`
func runPhase1SessionIntegrationIfRequested() async {
    let env = ProcessInfo.processInfo.environment
    guard #available(macOS 26.0, *), let micPath = env["PC_SESSION_MIC_WAV"],
          let sysPath = env["PC_SESSION_SYS_WAV"] else {
        print("(skipped: Phase 1 session integration — set PC_SESSION_MIC_WAV and PC_SESSION_SYS_WAV to run it)")
        return
    }
    print("\n=== Phase 1 session integration (makeDefault, two tracks) ===")
    do {
        let out = Collected()
        let t0 = Date()
        guard let session = await LiveTranscriptionSession.makeDefault(eventID: UUID(), emit: out.add) else {
            throw NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "makeDefault returned nil"])
        }
        print(String(format: "  session ready after %.1f s (includes whisper-server start)", Date().timeIntervalSince(t0)))
        try await session.start()

        let mic = try AVAudioFile(forReading: URL(fileURLWithPath: micPath))
        let sys = try AVAudioFile(forReading: URL(fileURLWithPath: sysPath))
        let secondsPerChunk = 0.1
        let start = Date()
        var tick = 0
        func feed(_ f: AVAudioFile, _ track: LiveAudioTrack) throws -> Bool {
            let frames = AVAudioFrameCount(f.processingFormat.sampleRate * secondsPerChunk)
            guard f.framePosition < f.length,
                  let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: frames) else { return false }
            try f.read(into: b, frameCount: frames)
            session.append(b, track: track)
            return true
        }
        while true {
            let m = try feed(mic, .microphone), s = try feed(sys, .systemAudio)
            if !m && !s { break }
            tick += 1
            let wait = Double(tick) * secondsPerChunk - Date().timeIntervalSince(start)
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
        }
        await session.stop()

        var latest: [UUID: StoredSegment] = [:]
        for s in out.all { latest[s.id] = s }
        let segs = latest.values.sorted { $0.startTime < $1.startTime }
        // Both tracks carry the same script here, so the echo filter withdraws most "You" lines (empty text).
        for who in ["You", "Them"] {
            let mine = segs.filter { $0.speaker == who }
            let kept = mine.filter { !$0.text.isEmpty }
            print("  \(who): \(mine.count) segments (\(mine.count - kept.count) withdrawn as echo), all final: \(mine.allSatisfy(\.isFinal))")
            for s in kept.prefix(3) { print(String(format: "     [%5.1f] ", s.startTime) + s.text) }
            try expect(!mine.isEmpty, "\(who) track produced no segments")
        }
        try expect(!segs.filter { $0.speaker == "Them" && !$0.text.isEmpty }.isEmpty, "Them lines must survive the echo filter")
        try expect(segs.allSatisfy(\.isFinal), "every segment should end final")
        passedTests += 1; totalTests += 1
    } catch {
        failedTests.append(("Phase1 session integration", "\(error)")); totalTests += 1
        print("  FAIL: session integration — \(error)")
    }
}
