import Foundation
import PCChannel
import PersonalCoachLib
import Speech

/// Apple's on-device live speech, one engine per audio track, fed in-process from AudioCapture.
///
///   speech.start {track, locale, glossary?}  -> {track, locale}
///        Starts (or restarts with a new locale) the engine for a track. The track need not exist yet:
///        the engine starts with its first sample. Fails with not_installed if the locale's model is
///        not on this Mac; models are never downloaded without speech.install.
///   speech.stop {track?}                     -> {stopped: [track]}   (finals are published first)
///   speech.locales                           -> {supported: [bcp47], installed: [bcp47]}
///   speech.install {locale}                  -> {installed: true}    (downloads Apple's model)
///   topic speech {track, locale, seq, text, start, end, final, track_start_ms}
///        start/end are seconds since the track's first sample, so they line up with the audio topic's
///        index / 16000 even when the engine was restarted mid-track.
final class SpeechHub: @unchecked Sendable {
    static let languages = ["en", "fr", "de"]
    private weak var server: PCServer?
    private let audio: AudioCapture
    private let lock = NSLock()
    private var running: [String: Running] = [:]

    private final class Running: @unchecked Sendable {
        let locale: String
        let engine: LiveEngine
        var tap: UUID?
        var offset: Double?        // track seconds at the engine's first sample
        var trackStartMs: Int64 = 0
        var seq = 0
        init(locale: String, engine: LiveEngine) { self.locale = locale; self.engine = engine }
    }

    init(audio: AudioCapture) { self.audio = audio }

    func register(_ server: PCServer) {
        self.server = server
        server.handle("speech.start") { [self] body, _ in
            guard let track = body["track"] as? String else { throw PCChannelError("bad_request", "track is required") }
            let locale = body["locale"] as? String ?? "en-US"
            let glossary = body["glossary"] as? [String] ?? []
            try await start(track: track, locale: locale, glossary: glossary)
            return (["track": track, "locale": locale], Data())
        }
        server.handle("speech.stop") { [self] body, _ in
            let names = (body["track"] as? String).map { [$0] } ?? lock.withLock { Array(running.keys) }
            for name in names { await stop(track: name) }
            return (["stopped": names], Data())
        }
        server.handle("speech.locales") { _, _ in
            guard #available(macOS 26.0, *) else { return (["supported": [], "installed": []], Data()) }
            let keep = { (l: Locale) in Self.languages.contains(l.language.languageCode?.identifier ?? "") }
            let supported = await SpeechTranscriber.supportedLocales.filter(keep).map { $0.identifier(.bcp47) }
            let installed = await SpeechTranscriber.installedLocales.filter(keep).map { $0.identifier(.bcp47) }
            return (["supported": supported.sorted(), "installed": installed.sorted()], Data())
        }
        server.handle("speech.install") { body, _ in
            guard #available(macOS 26.0, *) else { throw PCChannelError("unavailable", "needs macOS 26") }
            guard let id = body["locale"] as? String else { throw PCChannelError("bad_request", "locale is required") }
            let transcriber = SpeechTranscriber(locale: Locale(identifier: id), transcriptionOptions: [],
                                                reportingOptions: [], attributeOptions: [])
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            return (["installed": true], Data())
        }
    }

    static func isInstalled(_ id: String) async -> Bool {
        guard #available(macOS 26.0, *) else { return false }
        let want = Locale(identifier: id).identifier(.bcp47)
        return await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == want }
    }

    func start(track: String, locale: String, glossary: [String]) async throws {
        guard #available(macOS 26.0, *) else { throw PCChannelError("unavailable", "Apple speech needs macOS 26") }
        guard await Self.isInstalled(locale) else {
            throw PCChannelError("not_installed", "speech model for \(locale) is not installed")
        }
        await stop(track: track)
        let engine = AppleLiveEngine(locale: Locale(identifier: locale))
        let run = Running(locale: locale, engine: engine)
        engine.onUpdate = { [weak self, weak run] update in
            guard let self, let run else { return }
            self.publish(track: track, run: run, update: update)
        }
        try await engine.start(glossary: glossary)
        run.tap = audio.addTap(track) { [weak run] samples, index, trackStart in
            guard let run else { return }
            if run.offset == nil {
                run.offset = Double(index) / 16_000
                run.trackStartMs = trackStart
            }
            run.engine.append(samples: samples)
        }
        lock.withLock { running[track] = run }
    }

    func stop(track: String) async {
        guard let run = lock.withLock({ running.removeValue(forKey: track) }) else { return }
        if let tap = run.tap { audio.removeTap(tap) }
        // Finalizing an analyzer that never received audio does not return, and nothing is left to flush.
        guard run.offset != nil else { return }
        // A stuck analyzer must not hold up the caller: give it 10 s to deliver its last lines.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = Once()
            Task { await run.engine.finish(); if once.claim() { cont.resume() } }
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if once.claim() { cont.resume() }
            }
        }
    }

    func stopAll() async {
        for name in lock.withLock({ Array(running.keys) }) { await stop(track: name) }
    }

    private func publish(track: String, run: Running, update: LiveUpdate) {
        let offset = run.offset ?? 0
        let seq = lock.withLock { () -> Int in run.seq += 1; return run.seq }
        server?.publish("speech", body: [
            "track": track, "locale": run.locale, "seq": seq, "text": update.text,
            "start": update.start + offset, "end": update.end + offset, "final": update.isFinal,
            "track_start_ms": run.trackStartMs,
        ])
    }
}

/// True for the first caller only.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}
