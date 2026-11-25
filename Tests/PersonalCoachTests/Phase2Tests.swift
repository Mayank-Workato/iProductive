import Foundation
import SwiftUI
import AppKit
import PersonalCoachLib
private func seg(_ event: UUID, _ text: String, start: Double, id: UUID = UUID(),
                 speaker: String = "You", final: Bool = true) -> StoredSegment {
    StoredSegment(id: id, eventID: event, startTime: start, endTime: start + 1, text: text,
                  speaker: speaker, isFinal: final)
}

func runPhase2Tests() async {
    print("\n--- Phase 2: live display ---")

    test("Phase2: partial is revised in place and becomes final") {
        var s = LiveTranscriptState(); let e = UUID(); let id = UUID()
        s.apply(.recordingStarted(eventID: e))
        s.apply(.transcriptSegment(seg(e, "hello wor", start: 0, id: id, final: false)))
        s.apply(.transcriptSegment(seg(e, "Hello world.", start: 0, id: id, final: true)))
        try expect(s.lines.count == 1)
        try expect(s.lines[0].text == "Hello world." && s.lines[0].isFinal)
        try expect(s.isRecording)
    }

    test("Phase2: two tracks interleave by start time, arrival order breaks ties") {
        var s = LiveTranscriptState(); let e = UUID()
        s.apply(.recordingStarted(eventID: e))
        s.apply(.transcriptSegment(seg(e, "b", start: 5, speaker: "Them")))
        s.apply(.transcriptSegment(seg(e, "a", start: 1, speaker: "You")))
        s.apply(.transcriptSegment(seg(e, "c", start: 5, speaker: "You")))
        try expect(s.lines.map(\.text) == ["a", "b", "c"], "\(s.lines.map(\.text))")
    }

    test("Phase2: a revision that moves start time re-sorts") {
        var s = LiveTranscriptState(); let e = UUID(); let id = UUID()
        s.apply(.recordingStarted(eventID: e))
        s.apply(.transcriptSegment(seg(e, "late", start: 9, id: id, final: false)))
        s.apply(.transcriptSegment(seg(e, "other", start: 5)))
        s.apply(.transcriptSegment(seg(e, "early", start: 2, id: id)))
        try expect(s.lines.map(\.text) == ["early", "other"])
    }

    test("Phase2: empty or whitespace text is never shown, and removes a line revised to empty") {
        var s = LiveTranscriptState(); let e = UUID(); let id = UUID()
        s.apply(.recordingStarted(eventID: e))
        s.apply(.transcriptSegment(seg(e, "  \n", start: 0)))
        try expect(s.lines.isEmpty)
        s.apply(.transcriptSegment(seg(e, "hi", start: 1, id: id, final: false)))
        s.apply(.transcriptSegment(seg(e, "", start: 1, id: id)))
        try expect(s.lines.isEmpty)
    }

    test("Phase2: pause freezes the display while updates keep arriving") {
        var s = LiveTranscriptState(); let e = UUID(); let id = UUID()
        s.apply(.recordingStarted(eventID: e))
        s.apply(.transcriptSegment(seg(e, "first", start: 0, id: id, final: false)))
        s.setPaused(true)
        s.apply(.transcriptSegment(seg(e, "First.", start: 0, id: id)))
        s.apply(.transcriptSegment(seg(e, "second", start: 3)))
        try expect(s.displayedLines.map(\.text) == ["first"], "frozen view must not change")
        try expect(s.lines.count == 2, "data keeps accumulating")
        try expect(s.hiddenUpdateCount == 2, "\(s.hiddenUpdateCount)")
        s.setPaused(false)
        try expect(s.displayedLines.map(\.text) == ["First.", "second"])
        try expect(s.hiddenUpdateCount == 0)
    }

    test("Phase2: stopping keeps the transcript on screen and clears the recording flag") {
        var s = LiveTranscriptState(); let e = UUID()
        s.apply(.recordingStarted(eventID: e))
        s.apply(.transcriptSegment(seg(e, "kept", start: 0)))
        s.apply(.recordingStopped(eventID: e, duration: 10))
        try expect(!s.isRecording && s.lines.count == 1)
    }

    test("Phase2: a new recording clears the previous call") {
        var s = LiveTranscriptState(); let e1 = UUID(), e2 = UUID()
        s.apply(.recordingStarted(eventID: e1))
        s.apply(.transcriptSegment(seg(e1, "old", start: 0)))
        s.apply(.recordingStopped(eventID: e1, duration: 1))
        s.apply(.recordingStarted(eventID: e2))
        try expect(s.lines.isEmpty && s.isRecording && s.eventID == e2)
    }

    test("Phase2: a segment arriving before recordingStarted adopts its event; stragglers from the old call are ignored") {
        var s = LiveTranscriptState(); let e1 = UUID(), e2 = UUID()
        s.apply(.transcriptSegment(seg(e1, "early", start: 0)))
        try expect(s.eventID == e1 && s.lines.count == 1)
        s.apply(.recordingStarted(eventID: e1))
        try expect(s.lines.count == 1, "same event keeps its lines")
        s.apply(.transcriptSegment(seg(e2, "intruder", start: 0)))
        try expect(s.lines.count == 1 && s.eventID == e1, "a live recording ignores other events")
    }

    test("Phase2: clear empties the screen but not future updates; works while paused") {
        var s = LiveTranscriptState(); let e = UUID()
        s.apply(.recordingStarted(eventID: e))
        s.apply(.transcriptSegment(seg(e, "one", start: 0)))
        s.setPaused(true); s.clear()
        try expect(s.displayedLines.isEmpty)
        s.apply(.transcriptSegment(seg(e, "two", start: 2)))
        try expect(s.displayedLines.isEmpty && s.hiddenUpdateCount == 1)
        s.setPaused(false)
        try expect(s.displayedLines.map(\.text) == ["two"])
    }

    test("Phase2: unrelated events are ignored") {
        var s = LiveTranscriptState()
        s.apply(.meetingDetected(app: "Zoom", title: "x"))
        s.apply(.failure(category: .transcription, message: "boom"))
        try expect(s == LiveTranscriptState())
    }

    await testAsync("Phase2: model applies bus events on the main queue") {
        let bus = EventBus(); let model = LiveTranscriptModel(eventBus: bus); let e = UUID()
        bus.publish(.recordingStarted(eventID: e))
        bus.publish(.transcriptSegment(seg(e, "via bus", start: 0)))
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { done.signal() }
        // The marker queued after the bus events runs once the main queue has delivered them.
        let ok = await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: done.wait(timeout: .now() + 2) == .success) }
        }
        try expect(ok)
        let lines = await MainActor.run { model.state.lines.map(\.text) }
        try expect(lines == ["via bus"], "\(lines)")
    }
}

/// Renders the live window with sample text to a PNG. Off by default: `PC_SNAPSHOT=/path/out.png`.
@MainActor private func render<V: View>(_ view: V, size: NSSize, to path: String, dark: Bool = true) async {
    let host = NSHostingView(rootView: view)
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    host.appearance = appearance
    let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    win.appearance = appearance
    win.contentView = host
    host.frame = NSRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    try? await Task.sleep(nanoseconds: 300_000_000)
    host.layoutSubtreeIfNeeded()
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { print("snapshot failed"); return }
    host.cacheDisplay(in: host.bounds, to: rep)
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path)); print("snapshot written: \(path)")
    }
}

/// Renders the main window (with sample text) and Settings to PNGs. Off by default: `PC_SNAPSHOT=/dir`.
@MainActor func runPhase2SnapshotIfRequested() async {
    guard let dir = ProcessInfo.processInfo.environment["PC_SNAPSHOT"] else { return }
    let bus = EventBus(); let model = LiveTranscriptModel(eventBus: bus); let e = UUID()
    let appState = AppState(); appState.recordingState = .recording; appState.recordingDuration = 754
    let lines: [(String, String, Bool)] = [
        ("Them", "Thanks for joining everyone. Today I want to walk through the renewal plan for Acme.", true),
        ("Them", "And the open items on the Workato migration.", true),
        ("You", "Sure. Before we start, we signed off on the revised statement of work last Thursday.", true),
        ("Them", "Great. I'll send the order form by Friday and Priya will", false),
    ]
    bus.publish(.recordingStarted(eventID: e))
    for (i, l) in lines.enumerated() { bus.publish(.transcriptSegment(seg(e, l.1, start: Double(i) * 4, speaker: l.0, final: l.2))) }
    try? await Task.sleep(nanoseconds: 300_000_000)
    let settings = AppSettings(defaults: UserDefaults(suiteName: "pc-snap-\(UUID().uuidString)")!, keychainService: MockKeychainService())
    settings.liveTranscription = true
    await render(LiveTranscriptView(model: model, appState: appState, permissions: grantedPermissions(), settings: settings),
                 size: NSSize(width: 900, height: 520), to: dir + "/main-window-recording.png")

    // Idle, live transcription off, Screen Recording missing: what a new user sees.
    let idle = AppState()
    let offSettings = AppSettings(defaults: UserDefaults(suiteName: "pc-snap-\(UUID().uuidString)")!, keychainService: MockKeychainService())
    let missing = MockPermissionChecker(); missing.microphoneState = .granted; missing.screenRecordingState = .denied
    let pm = PermissionsManager(checker: missing); pm.refreshAll()
    await render(LiveTranscriptView(model: LiveTranscriptModel(eventBus: EventBus()), appState: idle, permissions: pm, settings: offSettings),
                 size: NSSize(width: 900, height: 360), to: dir + "/main-window-first-run.png")
    await render(SettingsView(settings: offSettings), size: NSSize(width: 560, height: 420), to: dir + "/settings.png", dark: false)
}

/// A PermissionsManager with everything granted (for UI snapshots).
func grantedPermissions() -> PermissionsManager {
    let checker = MockPermissionChecker()
    checker.microphoneState = .granted
    checker.screenRecordingState = .granted
    checker.speechRecognitionState = .granted
    let manager = PermissionsManager(checker: checker)
    manager.refreshAll()
    return manager
}

func runPhase2AutoOpenTests() {
    func settings() -> AppSettings {
        let d = UserDefaults(suiteName: "pc-test-\(UUID().uuidString)")!
        return AppSettings(defaults: d, keychainService: MockKeychainService())
    }
    test("Phase2: auto-open defaults on but needs live transcription") {
        let s = settings()
        try expect(s.autoOpenLiveWindow && !s.liveTranscription)
        try expect(!s.shouldAutoOpenLiveWindow)
        s.liveTranscription = true
        try expect(s.shouldAutoOpenLiveWindow)
        s.autoOpenLiveWindow = false
        try expect(!s.shouldAutoOpenLiveWindow)
    }
}
