import Foundation

/// Detects calls in any app: Zoom, Amazon Chime, Google Meet in a browser, Teams, Slack huddles, FaceTime, …
///
/// A call starts when a regular app (not PersonalCoach) has been using the microphone for `debounce` seconds
/// and is also playing audio (or is a known call app). It ends once that app has stopped using the microphone
/// for `grace` seconds, which rides out brief gaps. Dictation and voice-memo apps use the microphone without
/// playing audio, so they don't count; any app can also be ignored in Settings.
public final class CallDetector {
    public struct Config {
        public var debounce: TimeInterval
        public var grace: TimeInterval
        public var ignoredBundleIDs: Set<String>
        public init(debounce: TimeInterval = 5, grace: TimeInterval = 10, ignoredBundleIDs: Set<String> = []) {
            self.debounce = debounce
            self.grace = grace
            self.ignoredBundleIDs = ignoredBundleIDs
        }
    }

    public weak var delegate: MeetingDetectorDelegate?
    /// Read on every poll, so Settings changes apply without a restart.
    public var config: () -> Config
    /// Called (main thread) the first time an app is seen using the microphone, for the Settings list.
    public var onAppSeen: ((MeetingApp) -> Void)?

    public private(set) var activeCall: (app: MeetingApp, title: String, startedAt: Date)?

    private let activity: AudioActivityProviding
    private let resolver: AppResolving
    private let titles: WindowTitleProviding
    private let ownPID: pid_t
    private let ownBundleID: String?
    private var timer: Timer?
    private var candidates: [String: (app: OwningApp, since: Date, sawOutput: Bool)] = [:]
    private var activeKey: String?
    private var lastInputAt: Date?
    private var seen = Set<String>()
    private var resolveCache: [pid_t: OwningApp?] = [:]

    public init(activity: AudioActivityProviding = CoreAudioProcessMonitor(),
                resolver: AppResolving = RunningAppResolver(),
                titles: WindowTitleProviding = WindowServerTitleProvider(),
                ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
                ownBundleID: String? = Bundle.main.bundleIdentifier,
                config: @escaping () -> Config = { Config() }) {
        self.activity = activity
        self.resolver = resolver
        self.titles = titles
        self.ownPID = ownPID
        self.ownBundleID = ownBundleID
        self.config = config
    }

    // MARK: - Running

    /// Must be called on the main thread (the poll timer uses the main run loop).
    public func startDetecting(interval: TimeInterval = 1) {
        stopDetecting()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick(now: Date()) }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick(now: Date())
    }

    public func stopDetecting() {
        timer?.invalidate()
        timer = nil
        candidates = [:]
    }

    /// The app currently using the microphone for a call, if any (labels manual recordings).
    public func currentCallApp() -> (app: MeetingApp, title: String)? {
        if let call = activeCall { return (call.app, call.title) }
        guard let first = appsUsingInput(config: config()).first else { return nil }
        return describe(first.entry.app)
    }

    // MARK: - Decision logic

    /// One poll. Public so tests can drive it with fake activity and a fake clock.
    public func tick(now: Date) {
        let cfg = config()
        let inputApps = appsUsingInput(config: cfg)
        let byKey = Dictionary(inputApps.map { ($0.key, $0.entry) }, uniquingKeysWith: { a, _ in a })

        for (_, entry) in inputApps {
            let key = Self.key(entry.app)
            if !seen.contains(key) {
                seen.insert(key)
                onAppSeen?(describe(entry.app).app)
            }
        }

        if let key = activeKey, let call = activeCall {
            if byKey[key] != nil {
                lastInputAt = now
            } else if let last = lastInputAt, now.timeIntervalSince(last) >= cfg.grace || cfg.ignoredBundleIDs.contains(call.app.bundleID ?? "") {
                let duration = last.timeIntervalSince(call.startedAt)
                activeCall = nil; activeKey = nil; lastInputAt = nil
                candidates = [:]
                delegate?.meetingDidEnd(app: call.app, duration: max(0, duration))
            }
            return
        }

        // Track candidates; forget apps that stopped using the microphone.
        candidates = candidates.filter { byKey[$0.key] != nil }
        for (key, entry) in byKey {
            if var c = candidates[key] {
                c.sawOutput = c.sawOutput || entry.output
                candidates[key] = c
            } else {
                candidates[key] = (entry.app, now, entry.output)
            }
        }

        let ready = candidates
            .filter { now.timeIntervalSince($0.value.since) >= cfg.debounce
                      && ($0.value.sawOutput || CallApps.isKnownCallApp($0.value.app.bundleID)) }
            .min { $0.value.since < $1.value.since }
        guard let ready else { return }
        let described = describe(ready.value.app)
        activeKey = ready.key
        activeCall = (described.app, described.title, ready.value.since)
        lastInputAt = now
        delegate?.meetingDidStart(app: described.app, title: described.title)
    }

    // MARK: - Helpers

    private typealias Entry = (app: OwningApp, output: Bool)

    /// Regular apps currently using the microphone (not this app, not ignored), oldest pid first.
    private func appsUsingInput(config cfg: Config) -> [(key: String, entry: Entry)] {
        let current = activity.currentActivity()
        var outputByApp: [String: Bool] = [:]
        var inputApps: [String: OwningApp] = [:]
        for process in current {
            guard process.pid != ownPID, let app = resolve(process.pid) else { continue }
            if app.pid == ownPID || (app.bundleID != nil && app.bundleID == ownBundleID) { continue }
            if let id = app.bundleID, cfg.ignoredBundleIDs.contains(id) { continue }
            let key = Self.key(app)
            if process.usingOutput { outputByApp[key] = true }
            if process.usingInput { inputApps[key] = app }
        }
        return inputApps.map { (key: $0.key, entry: (app: $0.value, output: outputByApp[$0.key] ?? false)) }
            .sorted { $0.entry.app.pid < $1.entry.app.pid }
    }

    private func resolve(_ pid: pid_t) -> OwningApp? {
        if let cached = resolveCache[pid] { return cached }
        let app = resolver.owningApp(of: pid)
        if resolveCache.count > 500 { resolveCache.removeAll() }
        resolveCache[pid] = app
        return app
    }

    private static func key(_ app: OwningApp) -> String { app.bundleID ?? "pid:\(app.pid)" }

    /// Display name and meeting title. For browsers, prefer the window whose title names a meeting service.
    private func describe(_ app: OwningApp) -> (app: MeetingApp, title: String) {
        let all = titles.windowTitles(forPID: app.pid)
        let meetingTitle = all.first { t in CallApps.webServices.contains { s in s.titleHints.contains { t.contains($0) } } }
        let raw = meetingTitle ?? all.first
        let name = CallApps.displayName(bundleID: app.bundleID, appName: app.name, windowTitle: raw)
        let title = raw.map(CallApps.cleanTitle).flatMap { $0.isEmpty ? nil : $0 } ?? name
        return (MeetingApp(name: name, bundleID: app.bundleID), title)
    }
}
