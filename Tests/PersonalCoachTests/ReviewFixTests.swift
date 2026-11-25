import Foundation
import AVFoundation
import PersonalCoachLib

// Regression tests for defects found in the code review (November 2026). Each test names the defect it guards.

private func tempDir(_ tag: String) throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

/// Writes an .m4a with one AAC audio track per entry; each track holds a 440 Hz tone only within its range.
private func writeMultiTrackM4A(to url: URL, seconds: Double, toneRanges: [ClosedRange<Double>]) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
    let rate = 48_000.0
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                                   AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
    let inputs = toneRanges.map { _ in AVAssetWriterInput(mediaType: .audio, outputSettings: settings) }
    inputs.forEach { $0.expectsMediaDataInRealTime = false; writer.add($0) }
    guard writer.startWriting() else { throw TestError("writer: \(String(describing: writer.error))") }
    writer.startSession(atSourceTime: .zero)

    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    let chunk = 4_800
    let total = Int(seconds * rate)
    for (t, input) in inputs.enumerated() {
        var frame = 0
        while frame < total {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            let n = min(chunk, total - frame)
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            pcm.frameLength = AVAudioFrameCount(n)
            for i in 0..<n {
                let time = Double(frame + i) / rate
                pcm.floatChannelData![0][i] = toneRanges[t].contains(time) ? Float(0.5 * sin(2 * .pi * 440 * time)) : 0
            }
            var desc: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: format.streamDescription, layoutSize: 0, layout: nil,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
                                            presentationTimeStamp: CMTime(value: CMTimeValue(frame), timescale: Int32(rate)),
                                            decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                                 formatDescription: desc, sampleCount: n, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                 sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb)
            CMSampleBufferSetDataBufferFromAudioBufferList(sb!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                           flags: 0, bufferList: pcm.audioBufferList)
            input.append(sb!)
            frame += n
        }
        input.markAsFinished()
    }
    await writer.finishWriting()
    guard writer.status == .completed else { throw TestError("writer status \(writer.status.rawValue)") }
}

private func wavRMS(_ url: URL, from: Double, to: Double) throws -> Float {
    let file = try AVAudioFile(forReading: url)
    let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buf)
    let rate = file.processingFormat.sampleRate
    let a = Int(from * rate), b = min(Int(to * rate), Int(buf.frameLength))
    guard b > a else { return 0 }
    var sum: Float = 0
    for i in a..<b { let v = buf.floatChannelData![0][i]; sum += v * v }
    return (sum / Float(b - a)).squareRoot()
}

func runReviewFixTests() async {
    print("\n--- Review fixes (regression tests) ---")

    // AudioExtractor took only the first audio track, so the batch transcript lost the microphone side.
    await testAsync("AudioExtractor: mixes every audio track (system audio and microphone)") {
        let dir = try tempDir("extract")
        let src = dir.appendingPathComponent("two-tracks.m4a")
        // Track 1 ("system") speaks in the first second, track 2 ("mic") in the third.
        try await writeMultiTrackM4A(to: src, seconds: 4, toneRanges: [0.2...1.2, 2.2...3.2])
        let tracks = try await AVURLAsset(url: src).loadTracks(withMediaType: .audio)
        try assertEqual(tracks.count, 2, "fixture must have two audio tracks")
        let out = dir.appendingPathComponent("audio.wav")
        try await AudioExtractor().extractAudio(from: src, to: out)
        let first = try wavRMS(out, from: 0.4, to: 1.0), second = try wavRMS(out, from: 2.4, to: 3.0)
        try expect(first > 0.05, "first track missing (rms \(first))")
        try expect(second > 0.05, "second track missing (rms \(second))")
        try? FileManager.default.removeItem(at: dir)
    }

    // Whisper's output went to a Pipe read only after exit; >64 KB of output blocked it forever.
    await testAsync("WhisperTranscriber: a chatty binary (>64 KB output) does not hang, and its JSON is parsed") {
        let dir = try tempDir("whisper-fake")
        let bin = dir.appendingPathComponent("whisper-cli")
        // Writes 300 KB to stdout and stderr, then the JSON file whisper-cli would write for `-of <base>`.
        let script = """
        #!/bin/sh
        out=""
        while [ $# -gt 0 ]; do [ "$1" = "-of" ] && out="$2"; shift; done
        head -c 300000 /dev/zero | tr '\\0' 'x'
        head -c 300000 /dev/zero | tr '\\0' 'y' 1>&2
        printf '%s' '{"result":{"language":"en"},"transcription":[{"offsets":{"from":0,"to":1500},"text":" Hello Workato."}]}' > "$out.json"
        """
        try script.write(to: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let model = dir.appendingPathComponent("m.bin")
        FileManager.default.createFile(atPath: model.path, contents: Data([0]))
        let audio = dir.appendingPathComponent("audio.wav")
        FileManager.default.createFile(atPath: audio.path, contents: Data([0]))

        let w = WhisperTranscriber(modelName: "m.bin", modelsDirectory: dir, whisperBinaryPath: bin.path, glossaryPrompt: "")
        let task = Task { try await w.transcribe(audioURL: audio) }
        let watchdog = Task { try await Task.sleep(nanoseconds: 20_000_000_000); task.cancel() }
        let result = try await task.value
        watchdog.cancel()
        try expect(result.fullText.contains("Hello Workato."), "got \(result.fullText)")
        try assertEqual(result.segments.count, 1)
        try? FileManager.default.removeItem(at: dir)
    }

    // The pipeline only fell back when the primary was unavailable, not when it threw.
    await testAsync("Pipeline: falls back to the second transcriber when the first one fails") {
        let base = try tempDir("pipeline-fallback")
        let storage = RecordingStorage(baseDirectory: base)
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Fallback", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)
        let primary = MockTranscriber(); primary.shouldFail = true
        let fallback = MockTranscriber()
        let pipeline = PostProcessingPipeline(audioExtractor: MockAudioExtractor(), transcriber: primary,
                                              fallbackTranscriber: fallback, storage: storage)
        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Fallback", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)
        try expect(result.success, "error: \(result.error ?? "")")
        try assertEqual(primary.transcribeCallCount, 1)
        try assertEqual(fallback.transcribeCallCount, 1)
        try? FileManager.default.removeItem(at: base)
    }

    await testAsync("Pipeline: reports the real error when every transcriber fails") {
        let base = try tempDir("pipeline-allfail")
        let storage = RecordingStorage(baseDirectory: base)
        let folder = try storage.createMeetingFolder(app: "Teams", title: "AllFail", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)
        let a = MockTranscriber(); a.shouldFail = true
        let b = MockTranscriber(); b.shouldFail = true
        let pipeline = PostProcessingPipeline(audioExtractor: MockAudioExtractor(), transcriber: a,
                                              fallbackTranscriber: b, storage: storage)
        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "AllFail", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)
        try expect(!result.success && (result.error ?? "").contains("Mock failure"), "error: \(result.error ?? "")")
        try? FileManager.default.removeItem(at: base)
    }

    // A whisper-server outliving the app (crash, force-quit) kept running forever.
    test("WhisperServerProcess: reaps orphaned servers, keeps ones with a live parent, ignores other programs") {
        let dir = try tempDir("reap")
        WhisperServerProcess.pidFileOverride = dir.appendingPathComponent("pids")
        defer { WhisperServerProcess.pidFileOverride = nil; try? FileManager.default.removeItem(at: dir) }
        // A fake "whisper-server" that just sleeps. Compiled here: a copy of /bin/sleep is killed by macOS on
        // launch (copied platform binaries fail code-signing checks), which made an earlier version pass vacuously.
        let fake = dir.appendingPathComponent("whisper-server")
        let src = dir.appendingPathComponent("fake.c")
        try "#include <unistd.h>\nint main(void){ sleep(30); return 0; }\n".write(to: src, atomically: true, encoding: .utf8)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = [src.path, "-o", fake.path]
        try cc.run(); cc.waitUntilExit()
        guard cc.terminationStatus == 0 else { throw TestError("could not compile the fake server") }

        // 1. Orphan: started by a shell that exits at once, so launchd becomes its parent.
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", "'\(fake.path)' 30 > /dev/null 2>&1 & echo $!"]
        let pipe = Pipe(); sh.standardOutput = pipe
        try sh.run(); sh.waitUntilExit()
        let orphanText = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard let orphan = pid_t(orphanText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw TestError("no orphan pid from: \(orphanText)")
        }
        // 2. Child of this (live) process.
        let child = Process(); child.executableURL = fake; child.arguments = ["30"]
        try child.run()
        // 3. Something else entirely (this test process).
        let unrelated = ProcessInfo.processInfo.processIdentifier

        Thread.sleep(forTimeInterval: 0.3)   // let launchd adopt the orphan
        try expect(kill(orphan, 0) == 0, "fixture: the orphan must be running before the reap")
        try expect(child.isRunning, "fixture: the child must be running before the reap")
        for p in [orphan, child.processIdentifier, unrelated] { WhisperServerProcess.recordPID(p, add: true) }
        WhisperServerProcess.reapOrphans()
        Thread.sleep(forTimeInterval: 0.3)

        try expect(kill(orphan, 0) != 0, "orphaned server should have been stopped")
        try expect(child.isRunning, "a server whose parent is alive must be left alone")
        try expect(kill(unrelated, 0) == 0, "an unrelated process must never be signalled")
        child.terminate(); kill(orphan, SIGKILL)
    }

    // user_version was bumped after COMMIT, so a crash in between broke the store permanently.
    test("Schema: a fresh database ends at the latest version, and migrating twice is a no-op") {
        let dir = try tempDir("schema")
        let path = dir.appendingPathComponent("s.sqlite").path
        let db = try SQLiteDatabase(path: path)
        try SchemaMigrator.migrate(db)
        try assertEqual(db.userVersion, Schema.latestVersion)
        try SchemaMigrator.migrate(db)   // must not try to re-create tables
        try assertEqual(db.userVersion, Schema.latestVersion)
        try? FileManager.default.removeItem(at: dir)
    }

    // The old FTS cleanup test joined through transcript_segment, so stale FTS rows were invisible to it.
    test("Store: deleting an event removes its rows from the full-text index itself") {
        let store = try UnifiedStore.inMemory()
        let e = TimelineEvent(kind: .meeting, sourceApp: "Test", title: "FTS check", startedAt: Date())
        try store.upsert(e)
        try store.upsert(segments: [StoredSegment(eventID: e.id, startTime: 0, endTime: 1, text: "kickoffzebra")])
        let before = try store.db.query("SELECT count(*) AS n FROM segment_fts WHERE segment_fts MATCH 'kickoffzebra'")
        try assertEqual(before.first?.int("n"), 1)
        try store.deleteEvent(id: e.id)
        let after = try store.db.query("SELECT count(*) AS n FROM segment_fts WHERE segment_fts MATCH 'kickoffzebra'")
        try assertEqual(after.first?.int("n"), 0, "stale FTS rows left behind")
    }
}

/// Runs the real batch path (whisper-cli + installed model) over the spike recording.
/// Off by default: `PC_INTEGRATION_WAV=/path/clean.wav [PC_INTEGRATION_DUMP=dir] swift run PersonalCoachTests`
func runBatchIntegrationIfRequested() async {
    let env = ProcessInfo.processInfo.environment
    guard let wav = env["PC_INTEGRATION_WAV"] else {
        print("(skipped: batch Whisper integration — set PC_INTEGRATION_WAV to run it)")
        return
    }
    print("\n=== Batch Whisper integration (real whisper-cli) ===")
    await testAsync("Batch: real whisper-cli transcribes the recorded call") {
        let w = WhisperTranscriber()
        guard w.isAvailable else { throw TestError("whisper-cli or model missing (model: \(String(describing: w.resolvedModelURL)))") }
        let dir = try tempDir("batch")
        let audio = dir.appendingPathComponent("audio.wav")
        try FileManager.default.copyItem(atPath: wav, toPath: audio.path)
        let t0 = Date()
        let result = try await w.transcribe(audioURL: audio)
        print(String(format: "  %d segments in %.1f s using %@", result.segments.count, Date().timeIntervalSince(t0),
                     w.resolvedModelURL?.lastPathComponent ?? "?"))
        if let out = env["PC_INTEGRATION_DUMP"] {
            try result.fullText.write(toFile: out + "/batch.txt", atomically: true, encoding: .utf8)
        }
        try expect(result.segments.count > 5 && result.fullText.count > 500, "transcript too short: \(result.fullText.prefix(200))")
        try? FileManager.default.removeItem(at: dir)
    }
}
