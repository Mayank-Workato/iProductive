import AppKit
import Foundation
import PCChannel
import PersonalCoachLib

/// Which apps use the microphone and speakers, once a second, for iCapture's call detection.
///
///   topic activity     {apps: [{pid, bundle_id, name, input, output, titles}], ts}
///   activity.now       -> same body
final class ActivityMonitor: @unchecked Sendable {
    private let monitor = CoreAudioProcessMonitor()
    private let resolver = RunningAppResolver()
    private let titles = WindowServerTitleProvider()
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "pc.activity")
    private var cache: [pid_t: OwningApp?] = [:]

    func register(_ server: PCServer) {
        server.handle("activity.now") { [self] _, _ in (queue.sync { snapshot() }, Data()) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1.0, leeway: .milliseconds(100))
        t.setEventHandler { [weak self, weak server] in
            guard let self, let server, server.subscriberCount("activity") > 0 else { return }
            server.publish("activity", body: self.snapshot(), lossy: true)
        }
        t.resume()
        timer = t
    }

    /// Apps (not processes) using audio input or output. Helper processes are folded into the app
    /// the user sees, so a browser tab's call shows as the browser.
    private func snapshot() -> [String: Any] {
        var apps: [String: [String: Any]] = [:]
        for p in monitor.currentActivity() where p.usingInput || p.usingOutput {
            let owner: OwningApp?
            if let cached = cache[p.pid] { owner = cached } else {
                owner = resolver.owningApp(of: p.pid)
                if cache.count > 500 { cache.removeAll() }
                cache[p.pid] = owner
            }
            guard let app = owner else { continue }
            let key = app.bundleID ?? "pid:\(app.pid)"
            var entry = apps[key] ?? ["pid": Int(app.pid), "bundle_id": app.bundleID ?? NSNull(), "name": app.name,
                                      "input": false, "output": false]
            if p.usingInput { entry["input"] = true }
            if p.usingOutput { entry["output"] = true }
            apps[key] = entry
        }
        for (key, var entry) in apps where (entry["input"] as? Bool) == true {
            entry["titles"] = titles.windowTitles(forPID: pid_t(entry["pid"] as! Int))
            apps[key] = entry
        }
        return ["apps": Array(apps.values).sorted { ($0["pid"] as! Int) < ($1["pid"] as! Int) },
                "ts": PCCodec.nowMs()]
    }
}
