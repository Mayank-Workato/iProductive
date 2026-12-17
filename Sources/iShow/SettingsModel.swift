import AppKit
import Foundation
import iShowKit
import PCChannel

/// Settings kept by iParse and iCapture, plus iShow's own (in UserDefaults).
@MainActor
final class SettingsModel: ObservableObject {
    // iParse
    @Published var primary = "en"
    @Published var mirror = true
    @Published var startLanguage = "en"
    @Published var dictationLanguage = "auto"
    @Published var afterCall = true
    // iCapture
    @Published var debounce = 3.0
    @Published var grace = 20.0
    // iBrain
    @Published var model = "qwen3.5-9b"
    @Published var liveSuggestions = true
    @Published var knowledgeAnswers = true
    @Published var interval = 15.0
    @Published var insights = true
    @Published var digestHour = 7
    @Published var coaching = true
    @Published var wss = true
    @Published var drafts = true
    @Published private(set) var models: [(key: String, name: String, installed: Bool, gb: Double)] = []
    @Published private(set) var brainLoaded = false
    // iShow
    @Published var openLiveOnCall: Bool { didSet { defaults.set(openLiveOnCall, forKey: "openLiveOnCall") } }
    @Published var liveOnTop: Bool { didSet { defaults.set(liveOnTop, forKey: "liveOnTop"); onLiveOnTop?(liveOnTop) } }

    @Published private(set) var loaded = false
    @Published var message: String?

    var onLiveOnTop: ((Bool) -> Void)?

    private let hub: Hub
    private let defaults = UserDefaults.standard

    init(hub: Hub) {
        self.hub = hub
        defaults.register(defaults: ["openLiveOnCall": true, "liveOnTop": true])
        openLiveOnCall = defaults.bool(forKey: "openLiveOnCall")
        liveOnTop = defaults.bool(forKey: "liveOnTop")
    }

    var glossaryURL: URL { hub.paths.base.appendingPathComponent("glossary.txt") }

    func load() async {
        if let s = try? await hub.call("iparse", "settings.get", timeout: 5) {
            primary = s.str("primary") ?? primary
            mirror = (s["mirror"] as? NSNumber)?.boolValue ?? mirror
            startLanguage = s.str("start_language") ?? startLanguage
            dictationLanguage = s.str("dictation_language") ?? dictationLanguage
            afterCall = (s["after_call"] as? NSNumber)?.boolValue ?? afterCall
            loaded = true
        }
        if let c = try? await hub.call("icapture", "call.status", timeout: 5), let d = c.dict("detector") {
            debounce = d.num("debounce") ?? debounce
            grace = d.num("grace") ?? grace
        }
        if let b = try? await hub.call("ibrain", "settings.get", timeout: 5),
           let m = try? await hub.call("ibrain", "brain.models", timeout: 5) {
            model = b.str("model") ?? model
            liveSuggestions = (b["live"] as? NSNumber)?.boolValue ?? liveSuggestions
            knowledgeAnswers = (b["knowledge"] as? NSNumber)?.boolValue ?? knowledgeAnswers
            interval = b.num("interval_s") ?? interval
            insights = (b["insights"] as? NSNumber)?.boolValue ?? insights
            digestHour = b.int("digest_hour") ?? digestHour
            coaching = (b["coaching"] as? NSNumber)?.boolValue ?? coaching
            wss = (b["wss"] as? NSNumber)?.boolValue ?? wss
            drafts = (b["drafts"] as? NSNumber)?.boolValue ?? drafts
            models = (m["chat"] as? [[String: Any]] ?? []).compactMap {
                guard let k = $0.str("key") else { return nil }
                return (k, $0.str("name") ?? k, $0.bool("installed"), ($0.num("bytes") ?? 0) / 1e9)
            }
            brainLoaded = true
        }
    }

    func saveBrain() async {
        do {
            _ = try await hub.call("ibrain", "settings.set", [
                "model": model, "live": liveSuggestions, "knowledge": knowledgeAnswers, "interval_s": interval,
                "insights": insights, "digest_hour": digestHour, "coaching": coaching, "wss": wss,
                "drafts": drafts],
                timeout: 5)
            message = nil
        } catch {
            message = describe(error)
        }
    }

    /// Sample state for `iShow --snapshot`.
    func preview() {
        loaded = true
        brainLoaded = true
        models = [("qwen3.5-9b", "Qwen3.5 9B", true, 5.7), ("gemma-4-12b", "Gemma 4 12B", false, 7.1)]
    }

    func saveParse() async {
        do {
            _ = try await hub.call("iparse", "settings.set", [
                "primary": primary, "mirror": mirror, "start_language": startLanguage,
                "dictation_language": dictationLanguage, "after_call": afterCall], timeout: 5)
            message = nil
        } catch {
            message = describe(error)
        }
    }

    func saveCapture() async {
        do {
            _ = try await hub.call("icapture", "settings.set", ["debounce": debounce, "grace": grace], timeout: 5)
            message = nil
        } catch {
            message = describe(error)
        }
    }

    func openGlossary() {
        let url = glossaryURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? "# One term per line: names, products, jargon. Helps both speech engines.\n"
                .write(to: url, atomically: true, encoding: .utf8)
        }
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// What the Setup window checks: store, login, permissions, Whisper, Apple speech, translation, old data.
@MainActor
final class SetupModel: ObservableObject {
    struct Item: Identifiable {
        let id: String
        var title: String
        var detail: String
        var ok: Bool?           // nil: not known
    }

    @Published private(set) var permissions: [String: String] = [:]
    @Published private(set) var speechInstalled: [String] = []
    @Published private(set) var speechSupported: [String] = []
    @Published private(set) var translationPairs: [(String, String, String)] = []
    @Published private(set) var whisper: String = "unknown"
    @Published private(set) var installing: Set<String> = []
    @Published var message: String?

    static let permissionKinds: [(String, String, String)] = [
        ("microphone", "Microphone", "Your side of calls and dictation"),
        ("screen", "Screen recording", "The other side's audio and screenshots"),
        ("speech", "Speech recognition", "Apple's live transcription"),
        ("accessibility", "Accessibility", "Captions, names, and typing dictated text"),
        ("calendar", "Calendar", "Matching calls to meetings and attendees"),
        ("notifications", "Notifications", "Reminders and notices"),
    ]

    private let hub: Hub

    init(hub: Hub) {
        self.hub = hub
    }

    func refresh() async {
        if let p = try? await hub.call("iosservice", "permissions.status", timeout: 5) {
            permissions = p.compactMapValues { $0 as? String }
        }
        if let s = try? await hub.call("iosservice", "speech.locales", timeout: 10) {
            speechInstalled = s["installed"] as? [String] ?? []
            speechSupported = s["supported"] as? [String] ?? []
        }
        if let t = try? await hub.call("iosservice", "translate.status", timeout: 10),
           let pairs = t["pairs"] as? [[String: Any]] {
            translationPairs = pairs.map { ($0.str("source") ?? "", $0.str("target") ?? "", $0.str("status") ?? "") }
        }
        if let p = try? await hub.call("iparse", "parse.status", timeout: 5) {
            if let w = p.dict("whisper") {
                whisper = w.bool("available") ? "ready" : (w.str("error") ?? "starting")
            } else {
                whisper = "off"
            }
        } else {
            whisper = "iParse not running"
        }
    }

    func request(_ kind: String) async {
        do {
            let r = try await hub.call("iosservice", "permissions.request", ["kind": kind], timeout: 300)
            message = r.str("state") == "granted" ? nil
                : "macOS did not grant it. Open System Settings > Privacy & Security and allow iOSService."
        } catch {
            message = describe(error)
        }
        await refresh()
    }

    /// Downloads Apple's speech model for a locale. Only ever started by the person pressing the button.
    func installSpeech(_ locale: String) async {
        installing.insert(locale)
        defer { installing.remove(locale) }
        do {
            _ = try await hub.call("iosservice", "speech.install", ["locale": locale], timeout: 3600)
            message = nil
        } catch {
            message = describe(error)
        }
        await refresh()
    }

    /// Sample state for `iShow --snapshot`: this Mac as measured in Phase 4.
    func preview() {
        permissions = ["microphone": "granted", "screen": "granted", "speech": "granted", "accessibility": "denied",
                       "calendar": "granted", "notifications": "unknown"]
        speechInstalled = ["en-GB", "en-US"]
        speechSupported = ["de-DE", "en-GB", "en-US", "fr-FR"]
        translationPairs = [("en", "fr", "installed"), ("fr", "en", "installed"), ("en", "de", "installed"),
                            ("de", "en", "installed"), ("fr", "de", "installed"), ("de", "fr", "installed")]
        whisper = "ready"
    }

    func hasSpeech(_ lang: String) -> Bool {
        speechInstalled.contains { $0.hasPrefix(lang + "-") || $0 == lang }
    }

    var missingPairs: [String] {
        translationPairs.filter { $0.2 != "installed" }.map { "\($0.0)→\($0.1)" }
    }
}
