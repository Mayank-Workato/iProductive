import Foundation
import PersonalCoachLib

private final class FakeActivity: AudioActivityProviding {
    var processes: [AudioProcessActivity] = []
    func currentActivity() -> [AudioProcessActivity] { processes }
}

private final class FakeResolver: AppResolving {
    var apps: [pid_t: OwningApp] = [:]
    func owningApp(of pid: pid_t) -> OwningApp? { apps[pid] }
}

private final class FakeTitles: WindowTitleProviding {
    var titles: [pid_t: [String]] = [:]
    func windowTitles(forPID pid: pid_t) -> [String] { titles[pid] ?? [] }
}

private final class Events: MeetingDetectorDelegate {
    var started: [(MeetingApp, String)] = []
    var ended: [(MeetingApp, TimeInterval)] = []
    func meetingDidStart(app: MeetingApp, title: String) { started.append((app, title)) }
    func meetingDidEnd(app: MeetingApp, duration: TimeInterval) { ended.append((app, duration)) }
}

private struct Rig {
    let activity = FakeActivity(), resolver = FakeResolver(), titles = FakeTitles(), events = Events()
    let detector: CallDetector
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    init(ownPID: pid_t = 999, ignored: Set<String> = []) {
        let cfg = CallDetector.Config(debounce: 5, grace: 10, ignoredBundleIDs: ignored)
        detector = CallDetector(activity: activity, resolver: resolver, titles: titles, ownPID: ownPID,
                                ownBundleID: "com.personalcoach.app", config: { cfg })
        detector.delegate = events
    }

    func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }
    func run(from: Double, to: Double) { var s = from; while s <= to { detector.tick(now: at(s)); s += 1 } }
}

func runCallDetectionTests() {
    print("\n--- Call detection (any app) ---")
    let zoom = OwningApp(pid: 100, bundleID: "us.zoom.xos", name: "zoom.us")
    let chrome = OwningApp(pid: 200, bundleID: "com.google.Chrome", name: "Google Chrome")
    let notes = OwningApp(pid: 300, bundleID: "com.example.Dictation", name: "Dictation Pad")

    test("CallDetector: a known call app using the mic for the start delay starts a call") {
        let rig = Rig()
        rig.resolver.apps = [100: zoom]
        rig.activity.processes = [AudioProcessActivity(pid: 100, bundleID: "us.zoom.xos", usingInput: true, usingOutput: false)]
        rig.titles.titles = [100: ["Zoom Meeting"]]
        rig.run(from: 0, to: 4)
        try expect(rig.events.started.isEmpty, "must wait for the start delay")
        rig.run(from: 5, to: 5)
        try assertEqual(rig.events.started.count, 1)
        try assertEqual(rig.events.started[0].0.name, "Zoom")
        try assertEqual(rig.events.started[0].1, "Zoom Meeting")
    }

    test("CallDetector: Google Meet in Chrome via its audio helper process is named from the meeting tab") {
        let rig = Rig()
        // Chrome records and plays through a helper (pid 201) that resolves to Chrome (pid 200).
        rig.resolver.apps = [201: chrome]
        rig.activity.processes = [AudioProcessActivity(pid: 201, bundleID: "com.google.Chrome.helper", usingInput: true, usingOutput: true)]
        rig.titles.titles = [200: ["Inbox - Gmail - Google Chrome", "Meet - abc-defg-hij - Camera and microphone recording - Google Chrome - Work"]]
        rig.run(from: 0, to: 6)
        try assertEqual(rig.events.started.count, 1)
        try assertEqual(rig.events.started[0].0.name, "Google Meet (Google Chrome)")
        try assertEqual(rig.events.started[0].1, "Meet - abc-defg-hij")
    }

    test("CallDetector: an unknown app needs to play audio too (dictation alone is not a call)") {
        let rig = Rig()
        rig.resolver.apps = [300: notes]
        rig.activity.processes = [AudioProcessActivity(pid: 300, bundleID: notes.bundleID, usingInput: true, usingOutput: false)]
        rig.run(from: 0, to: 30)
        try expect(rig.events.started.isEmpty, "input without output must not start a call")
        rig.activity.processes = [AudioProcessActivity(pid: 300, bundleID: notes.bundleID, usingInput: true, usingOutput: true)]
        rig.run(from: 31, to: 31)
        try assertEqual(rig.events.started.count, 1, "input for 30 s plus output now is a call")
    }

    test("CallDetector: system daemons and PersonalCoach itself never start a call") {
        let rig = Rig(ownPID: 999)
        rig.resolver.apps = [999: OwningApp(pid: 999, bundleID: "com.personalcoach.app", name: "PersonalCoach")]
        rig.activity.processes = [
            AudioProcessActivity(pid: 999, bundleID: "com.personalcoach.app", usingInput: true, usingOutput: true),
            AudioProcessActivity(pid: 50, bundleID: "com.apple.CoreSpeech", usingInput: true, usingOutput: true), // unresolved daemon
        ]
        rig.run(from: 0, to: 30)
        try expect(rig.events.started.isEmpty)
    }

    test("CallDetector: the call ends only after the grace period without the mic") {
        let rig = Rig()
        rig.resolver.apps = [100: zoom]
        let on = [AudioProcessActivity(pid: 100, bundleID: "us.zoom.xos", usingInput: true, usingOutput: true)]
        rig.activity.processes = on
        rig.run(from: 0, to: 20)
        try assertEqual(rig.events.started.count, 1)
        rig.activity.processes = []
        rig.run(from: 21, to: 26)              // a short gap (mute, device switch)
        rig.activity.processes = on
        rig.run(from: 27, to: 40)
        try expect(rig.events.ended.isEmpty, "a gap shorter than the grace period must not end the call")
        rig.activity.processes = []
        rig.run(from: 41, to: 49)
        try expect(rig.events.ended.isEmpty)
        rig.run(from: 50, to: 51)
        try assertEqual(rig.events.ended.count, 1)
        try expect(abs(rig.events.ended[0].1 - 40) < 1.5, "duration \(rig.events.ended[0].1) should be ~40 s (start to last mic use)")
    }

    test("CallDetector: an app switched off in Settings is ignored") {
        let rig = Rig(ignored: ["us.zoom.xos"])
        rig.resolver.apps = [100: zoom]
        rig.activity.processes = [AudioProcessActivity(pid: 100, bundleID: "us.zoom.xos", usingInput: true, usingOutput: true)]
        rig.run(from: 0, to: 30)
        try expect(rig.events.started.isEmpty)
    }

    test("CallDetector: reports apps seen using the mic once each, and the current call app") {
        let rig = Rig()
        var seen: [String] = []
        rig.detector.onAppSeen = { seen.append($0.name) }
        rig.resolver.apps = [100: zoom]
        rig.activity.processes = [AudioProcessActivity(pid: 100, bundleID: "us.zoom.xos", usingInput: true, usingOutput: true)]
        rig.run(from: 0, to: 3)
        try assertEqual(seen, ["Zoom"])
        try assertEqual(rig.detector.currentCallApp()?.app.name, "Zoom", "a manual start mid-call is labelled with the app")
    }

    test("CallApps: browser titles lose browser and recording-indicator noise") {
        try assertEqual(CallApps.cleanTitle("Meet - abc-defg-hij - Camera and microphone recording - Google Chrome - Work"), "Meet - abc-defg-hij")
        try assertEqual(CallApps.cleanTitle("Amazon Chime - Weekly sync — Mozilla Firefox"), "Amazon Chime - Weekly sync")
        try assertEqual(CallApps.cleanTitle("Zoom Meeting"), "Zoom Meeting")
        try assertEqual(CallApps.displayName(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Amazon Chime"), "Amazon Chime (Safari)")
        try assertEqual(CallApps.displayName(bundleID: "com.example.x", appName: "Some App", windowTitle: nil), "Some App")
        try assertEqual(CallApps.linkHints(for: MeetingApp(name: "Google Meet (Google Chrome)", bundleID: "com.google.Chrome")), ["meet.google.com"])
    }
}

/// Prints what Core Audio reports right now, resolved to apps. Off by default: `PC_PROBE_AUDIO=1`.
func runAudioProbeIfRequested() {
    guard ProcessInfo.processInfo.environment["PC_PROBE_AUDIO"] != nil else { return }
    print("\n=== Audio activity probe (real Core Audio) ===")
    let resolver = RunningAppResolver(), titles = WindowServerTitleProvider()
    for p in CoreAudioProcessMonitor().currentActivity() {
        let app = resolver.owningApp(of: p.pid)
        print("  pid \(p.pid) \(p.bundleID ?? "-") in=\(p.usingInput) out=\(p.usingOutput) -> \(app.map { "\($0.name) [\($0.bundleID ?? "-")] pid \($0.pid)" } ?? "no app") \(app.flatMap { titles.windowTitles(forPID: $0.pid).first } ?? "")")
    }
}

private func seg(_ speaker: String, _ text: String, _ start: Double, _ end: Double, final: Bool = true,
                 id: UUID = UUID(), event: UUID) -> StoredSegment {
    StoredSegment(id: id, eventID: event, startTime: start, endTime: end, text: text, speaker: speaker, isFinal: final)
}

func runEchoFilterTests() {
    print("\n--- Echo filter (speakers leaking into the mic) ---")
    let e = UUID()

    test("EchoFilter: a You line that repeats a Them line at the same time is withdrawn") {
        var out: [StoredSegment] = []
        let f = EchoFilter { out.append($0) }
        f.handle(seg("Them", "Priya, can you send the updated order form to procurement by Friday?", 16.7, 20.9, event: e))
        let echo = seg("You", "Priya can you send the updated order form to procurement by Friday the 14th", 16.5, 21.0, event: e)
        f.handle(echo)
        try assertEqual(out.count, 2)
        try expect(out[1].id == echo.id && out[1].text.isEmpty && out[1].isFinal, "the echo must be withdrawn")
    }

    test("EchoFilter: an echo that finished before the Them line is withdrawn when the Them line arrives") {
        var out: [StoredSegment] = []
        let f = EchoFilter { out.append($0) }
        let echo = seg("You", "we need to move the sales force to NetSuite recipes into production", 29.3, 34.0, event: e)
        f.handle(echo)
        f.handle(seg("Them", "We need to move the Salesforce to NetSuite recipes into production before quarter end.", 29.5, 34.5, event: e))
        let last = out.last!
        try expect(last.id == echo.id && last.text.isEmpty, "got \(out.map(\.text))")
        // A later update for the same id must not bring it back.
        f.handle(seg("You", "we need to move the sales force", 29.3, 34.0, id: echo.id, event: e))
        try expect(out.last!.text.isEmpty, "a withdrawn line must stay withdrawn")
    }

    test("EchoFilter: different sentences, far-apart times and partials pass through") {
        var out: [StoredSegment] = []
        let f = EchoFilter { out.append($0) }
        f.handle(seg("Them", "Can you send the order form by Friday?", 10, 13, event: e))
        f.handle(seg("You", "Sure, I will send it by end of day Thursday.", 13.5, 16, event: e))           // a real answer
        f.handle(seg("You", "Can you send the order form by Friday?", 40, 43, event: e))                 // same words, much later
        f.handle(seg("You", "can you send the order", 10.2, 12, final: false, event: e))                  // partial
        try expect(out.allSatisfy { !$0.text.isEmpty }, "nothing should be withdrawn: \(out.map(\.text))")
        try assertEqual(out.count, 4)
    }

    test("EchoFilter: one-word lines only match when identical and nearly simultaneous") {
        var out: [StoredSegment] = []
        let f = EchoFilter { out.append($0) }
        f.handle(seg("Them", "Great.", 15.6, 16.0, event: e))
        f.handle(seg("You", "Great.", 15.5, 16.1, event: e))    // echo
        f.handle(seg("You", "Perfect.", 15.7, 16.2, event: e))  // different word
        try expect(out[1].text.isEmpty, "identical simultaneous one-word line is an echo")
        try assertEqual(out[2].text, "Perfect.")
    }
}
