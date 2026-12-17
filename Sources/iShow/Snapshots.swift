import AppKit
import iShowKit
import PCChannel
import SwiftUI

/// Pictures of iShow's windows for checking the layout without a screen-recording permission:
///   iShow --snapshot DIR            sample data, every window, light and dark; then exits
///   PC_ISHOW_SNAPSHOTS=DIR iShow    while running, the open windows every 2 s (test homes)
@MainActor
enum Snapshots {
    static var isSnapshotRun: Bool { CommandLine.arguments.contains("--snapshot") }

    static func write(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let app = AppState.shared
        sample(app)
        let w = app.windows
        var written: [String] = []
        for dark in [false, true] {
            for kind in Windows.Kind.allCases {
                let (view, _, size, _) = w.content(kind)
                let name = "\(kind.rawValue)\(dark ? "-dark" : "").png"
                if (try? renderPNG(view, size: size, to: dir.appendingPathComponent(name), dark: dark)) != nil {
                    written.append(name)
                }
            }
        }
        // Unlock window in its other states, the recovery key, and the dictation panel.
        app.store.preview(state: "locked", spool: 3)
        try? renderPNG(UnlockView(store: app.store), size: NSSize(width: 460, height: 300),
                       to: dir.appendingPathComponent("unlock-locked.png"))
        try? renderPNG(RecoveryKeyView(key: "7KQ4-M2XD-9PLR-WB3T-HZ6N-C8VF-QJ5E-RT2A", saved: .constant(false), done: {})
                        .padding(24),
                       size: NSSize(width: 460, height: 380), to: dir.appendingPathComponent("recovery-key.png"))
        for (i, d) in [DictationState(state: "listening"),
                       DictationState(state: "partial", text: "Send the updated order form to Priya by Thursday"),
                       DictationState(state: "done", text: "Send the updated order form to Priya by Thursday.")]
            .enumerated() {
            try? renderPNG(DictationHUD(state: d).padding(10), size: NSSize(width: 440, height: 64),
                           to: dir.appendingPathComponent("dictation-\(i).png"))
        }
        app.connections.preview(signInWindow: false)
        try? renderPNG(ConnectionsTab(model: app.connections), size: NSSize(width: 600, height: 520),
                       to: dir.appendingPathComponent("settings-connections.png"))
        app.connections.preview(signInWindow: true)
        app.privacy.preview()
        app.store.preview(state: "unlocked", spool: 0)
        try? renderPNG(PrivacyTab(model: app.privacy, store: app.store), size: NSSize(width: 600, height: 620),
                       to: dir.appendingPathComponent("settings-privacy.png"))
        app.live.preview(call: nil, lines: [])
        app.suggestions.preview(eventID: "none")
        try? renderPNG(LiveView(live: app.live, store: app.store, settings: app.settings, suggestions: app.suggestions),
                       size: NSSize(width: 1080, height: 360), to: dir.appendingPathComponent("live-idle.png"))
        // The Home window's other sections.
        for s in [HomeModel.Section.meetings, .people, .items, .drafts, .coaching, .search] {
            app.home.preview(section: s)
            try? renderPNG(HomeView(model: app.home, store: app.store),
                           size: NSSize(width: 1040, height: s == .meetings ? 1500 : (s == .drafts ? 900 : 680)),
                           to: dir.appendingPathComponent("home-\(s.rawValue).png"))
        }
        print("wrote \(written.count + 14) pictures to \(dir.path)")
    }

    /// Sample state: a call mixing English, French and German, with translations.
    static func sample(_ app: AppState) {
        app.store.preview(state: "new", spool: 0)
        let started = Date().timeIntervalSince1970 * 1000 - 754_000
        let call: [String: Any] = ["event_id": "sample", "app": "Zoom", "title": "Acme integration review",
                                   "started_ms": started]
        func line(_ id: String, _ speaker: String, _ start: Double, _ text: String, _ lang: String,
                  _ stage: String = "final") -> [String: Any] {
            ["id": id, "event_id": "sample", "speaker": speaker, "track": speaker == "You" ? "mic" : "system",
             "start": start, "end": start + 3, "text": text, "language": lang, "stage": stage,
             "engine": stage == "final" ? "whisper" : "apple"]
        }
        let lines: [[String: Any]] = [
            line("1", "You", 2.1, "Thanks for joining. Let's review the integration plan for the customer.", "en"),
            line("2", "Them", 8.4, "Bonjour à tous. Nous devons finaliser le contrat avant vendredi.", "fr"),
            line("3", "Them", 14.9, "Le service juridique a déjà validé la nouvelle version du document.", "fr"),
            line("4", "You", 21.0, "Great. Can you send me the updated order form by Thursday?", "en"),
            line("5", "Them", 27.5, "Guten Morgen. Die Integration läuft seit Montag stabil.", "de"),
            line("6", "Them", 33.2, "Wir brauchen noch die Freigabe vom Einkauf für die", "de", "partial"),
        ]
        let translations: [[String: Any]] = [
            ["segment_id": "1", "text": "Merci d'être là. Passons en revue le plan d'intégration pour le client.",
             "target": "fr", "final": true],
            ["segment_id": "2", "text": "Hello everyone. We must finalize the contract before Friday.", "target": "en",
             "final": true],
            ["segment_id": "3", "text": "The legal department has already validated the new version of the document.",
             "target": "en", "final": true],
            ["segment_id": "5", "text": "Good morning. The integration has been running smoothly since Monday.",
             "target": "en", "final": false],
        ]
        app.live.preview(call: call, lines: lines, translations: translations,
                         notices: ["German speech is not downloaded on this Mac: Whisper writes those lines "
                                   + "(Setup › Speech › Download)"])
        app.setup.preview()
        app.settings.preview()
        app.connections.preview()
        app.suggestions.preview(eventID: "sample")
        app.home.preview()
    }

    /// While running: pictures of the open windows every 2 s, for checking a live call end to end.
    static func watch(_ app: AppState, dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated {
                for kind in Windows.Kind.allCases where app.windows.isVisible(kind) {
                    app.windows.snapshot(kind, to: dir.appendingPathComponent("\(kind.rawValue).png"))
                }
                let d = app.live.dictation
                if d.state != "idle" {
                    try? "\(d.state)\t\(d.text)\n".appendLine(to: dir.appendingPathComponent("dictation.log"))
                }
            }
        }
    }
}

extension Windows {
    func snapshot(_ kind: Kind, to url: URL) {
        guard isVisible(kind), let view = window(kind)?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

private extension String {
    func appendLine(to url: URL) throws {
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            h.seekToEndOfFile()
            h.write(Data(utf8))
        } else {
            try write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
