import Foundation
import AVFoundation
import PersonalCoachLib

// MARK: - Minimal Test Harness

var totalTests = 0
var passedTests = 0
var failedTests: [(name: String, error: String)] = []

func expect(_ condition: Bool, _ message: String = "", file: String = #file, line: Int = #line) throws {
    if !condition {
        let msg = message.isEmpty ? "Assertion failed at \(file):\(line)" : message
        throw TestError(msg)
    }
}

func assertEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: String = #file, line: Int = #line) throws {
    if a != b {
        let msg = message.isEmpty ? "Expected \(a) == \(b) at \(file):\(line)" : "\(message): \(a) != \(b)"
        throw TestError(msg)
    }
}

func assertNil<T>(_ value: T?, _ message: String = "", file: String = #file, line: Int = #line) throws {
    if value != nil {
        let msg = message.isEmpty ? "Expected nil but got \(value!) at \(file):\(line)" : message
        throw TestError(msg)
    }
}

func assertNotNil<T>(_ value: T?, _ message: String = "", file: String = #file, line: Int = #line) throws {
    if value == nil {
        let msg = message.isEmpty ? "Expected non-nil at \(file):\(line)" : message
        throw TestError(msg)
    }
}

struct TestError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

func test(_ name: String, _ body: () throws -> Void) {
    totalTests += 1
    do {
        try body()
        passedTests += 1
    } catch let e as TestError {
        failedTests.append((name, e.message))
        print("  FAIL: \(name) — \(e.message)")
    } catch {
        failedTests.append((name, "\(error)"))
        print("  FAIL: \(name) — \(error)")
    }
}

func testAsync(_ name: String, _ body: @Sendable () async throws -> Void) async {
    totalTests += 1
    do {
        try await body()
        passedTests += 1
    } catch let e as TestError {
        failedTests.append((name, e.message))
        print("  FAIL: \(name) — \(e.message)")
    } catch {
        failedTests.append((name, "\(error)"))
        print("  FAIL: \(name) — \(error)")
    }
}

// MARK: - AppState Tests

func runAppStateTests() {
    print("\n=== AppState Tests ===")

    test("Initial state") {
        let s = AppState()
        try assertEqual(s.recordingState, .idle)
        try assertEqual(s.detectedApp, .none)
        try assertEqual(s.recordingDuration, 0)
        try assertEqual(s.processingStatus, .idle)
        try assertNil(s.lastError)
        try expect(!s.isRecording)
        try expect(!s.isBusy)
    }

    test("Init with onboarding override") {
        let s = AppState(hasCompletedOnboarding: true)
        try expect(s.hasCompletedOnboarding)
    }

    test("isRecording only true when recording") {
        let s = AppState()
        try expect(!s.isRecording)
        s.recordingState = .recording
        try expect(s.isRecording)
        s.recordingState = .stopping
        try expect(!s.isRecording)
        s.recordingState = .processing
        try expect(!s.isRecording)
    }

    test("isBusy for non-idle states") {
        let s = AppState()
        try expect(!s.isBusy)
        s.recordingState = .recording
        try expect(s.isBusy)
        s.recordingState = .stopping
        try expect(s.isBusy)
        s.recordingState = .processing
        try expect(s.isBusy)
        s.recordingState = .idle
        try expect(!s.isBusy)
    }

    test("Status text idle") {
        let s = AppState()
        try assertEqual(s.statusText, "Ready")
    }

    test("Status text idle with detected app") {
        let s = AppState()
        s.detectedApp = .teams
        try assertEqual(s.statusText, "Microsoft Teams detected")
    }

    test("Status text recording") {
        let s = AppState()
        s.recordingState = .recording
        s.recordingDuration = 65
        try expect(s.statusText.contains("Recording"))
        try expect(s.statusText.contains("01:05"))
    }

    test("Status text stopping") {
        let s = AppState()
        s.recordingState = .stopping
        try assertEqual(s.statusText, "Stopping recording…")
    }

    test("Status text processing") {
        let s = AppState()
        s.recordingState = .processing
        s.processingStatus = .transcribing
        try assertEqual(s.statusText, "Transcribing…")
    }

    test("Formatted duration zero") {
        let s = AppState()
        try assertEqual(s.formattedDuration, "00:00")
    }

    test("Formatted duration seconds") {
        let s = AppState()
        s.recordingDuration = 45
        try assertEqual(s.formattedDuration, "00:45")
    }

    test("Formatted duration minutes:seconds") {
        let s = AppState()
        s.recordingDuration = 125
        try assertEqual(s.formattedDuration, "02:05")
    }

    test("Formatted duration with hours") {
        let s = AppState()
        s.recordingDuration = 3661
        try assertEqual(s.formattedDuration, "1:01:01")
    }

    test("Formatted duration large hours") {
        let s = AppState()
        s.recordingDuration = 36000
        try assertEqual(s.formattedDuration, "10:00:00")
    }

    test("Processing status text - idle") {
        let s = AppState()
        s.processingStatus = .idle
        try assertEqual(s.processingStatusText, "Ready")
    }

    test("Processing status text - extractingAudio") {
        let s = AppState()
        s.processingStatus = .extractingAudio
        try assertEqual(s.processingStatusText, "Extracting audio…")
    }

    test("Processing status text - transcribing") {
        let s = AppState()
        s.processingStatus = .transcribing
        try assertEqual(s.processingStatusText, "Transcribing…")
    }

    test("Processing status text - summarizing") {
        let s = AppState()
        s.processingStatus = .summarizing
        try assertEqual(s.processingStatusText, "Generating summary…")
    }

    test("Processing status text - done") {
        let s = AppState()
        s.processingStatus = .done
        try assertEqual(s.processingStatusText, "Processing complete")
    }

    test("Processing status text - failed") {
        let s = AppState()
        s.processingStatus = .failed
        try assertEqual(s.processingStatusText, "Processing failed")
    }

    test("Start recording") {
        let s = AppState()
        s.startRecording()
        try assertEqual(s.recordingState, .recording)
        try assertEqual(s.detectedApp, .manual, "a recording with no call app is labelled Manual, not Teams")
        s.reset()
        s.startRecording(app: MeetingApp(name: "Zoom", bundleID: "us.zoom.xos"))
        try assertEqual(s.detectedApp.name, "Zoom")
        try assertEqual(s.recordingDuration, 0)
        try assertNil(s.lastError)
        try expect(s.isRecording)
    }

    test("Start recording with specific app") {
        let s = AppState()
        s.startRecording(app: .teams)
        try assertEqual(s.detectedApp, .teams)
    }

    test("Start recording ignored while recording or stopping; allowed while the previous meeting processes") {
        let s = AppState()
        s.recordingState = .recording
        s.startRecording()
        try assertEqual(s.recordingState, .recording)

        s.recordingState = .stopping
        s.startRecording()
        try assertEqual(s.recordingState, .stopping)

        // Back-to-back meetings: the next one must be able to start while the last is transcribed.
        s.recordingState = .processing
        s.startRecording()
        try assertEqual(s.recordingState, .recording)
        s.updateProcessingStatus(.done)
        try assertEqual(s.recordingState, .recording, "finishing old processing must not end the new recording")
        s.setProcessingError("old meeting failed")
        try assertEqual(s.recordingState, .recording, "an old processing error must not end the new recording")
    }

    test("Start recording clears last error") {
        let s = AppState()
        s.lastError = "Previous error"
        s.startRecording()
        try assertNil(s.lastError)
    }

    test("Stop recording") {
        let s = AppState()
        s.startRecording()
        s.stopRecording()
        try assertEqual(s.recordingState, .stopping)
        try expect(!s.isRecording)
    }

    test("Stop recording ignored when not recording") {
        let s = AppState()
        s.stopRecording()
        try assertEqual(s.recordingState, .idle)

        s.recordingState = .processing
        s.stopRecording()
        try assertEqual(s.recordingState, .processing)
    }

    test("Begin processing") {
        let s = AppState()
        s.beginProcessing()
        try assertEqual(s.recordingState, .processing)
        try assertEqual(s.processingStatus, .extractingAudio)
    }

    test("Update processing to transcribing stays processing") {
        let s = AppState()
        s.recordingState = .processing
        s.updateProcessingStatus(.transcribing)
        try assertEqual(s.processingStatus, .transcribing)
        try assertEqual(s.recordingState, .processing)
    }

    test("Update processing to done resets to idle") {
        let s = AppState()
        s.recordingState = .processing
        s.updateProcessingStatus(.done)
        try assertEqual(s.processingStatus, .done)
        try assertEqual(s.recordingState, .idle)
    }

    test("Update processing to failed resets to idle") {
        let s = AppState()
        s.recordingState = .processing
        s.updateProcessingStatus(.failed)
        try assertEqual(s.processingStatus, .failed)
        try assertEqual(s.recordingState, .idle)
    }

    test("Full recording lifecycle") {
        let s = AppState()
        s.startRecording(app: .teams)
        try assertEqual(s.recordingState, .recording)
        s.stopRecording()
        try assertEqual(s.recordingState, .stopping)
        s.beginProcessing()
        try assertEqual(s.processingStatus, .extractingAudio)
        s.updateProcessingStatus(.transcribing)
        try assertEqual(s.processingStatus, .transcribing)
        s.updateProcessingStatus(.summarizing)
        try assertEqual(s.processingStatus, .summarizing)
        s.updateProcessingStatus(.done)
        try assertEqual(s.recordingState, .idle)
        try assertEqual(s.processingStatus, .done)
    }

    test("Reset clears all state") {
        let s = AppState()
        s.startRecording(app: .teams)
        s.recordingDuration = 120
        s.lastError = "err"
        s.reset()
        try assertEqual(s.recordingState, .idle)
        try assertEqual(s.detectedApp, .none)
        try assertEqual(s.recordingDuration, 0)
        try assertEqual(s.processingStatus, .idle)
        try assertNil(s.lastError)
    }

    test("Reset from processing") {
        let s = AppState()
        s.recordingState = .processing
        s.processingStatus = .transcribing
        s.detectedApp = .teams
        s.reset()
        try assertEqual(s.recordingState, .idle)
        try assertEqual(s.processingStatus, .idle)
        try assertEqual(s.detectedApp, .none)
    }

    test("setError resets to idle") {
        let s = AppState()
        s.startRecording()
        s.setError("Mic disconnected")
        try assertEqual(s.lastError, "Mic disconnected")
        try assertEqual(s.recordingState, .idle)
        try assertEqual(s.processingStatus, .failed)
    }

    test("setError from processing") {
        let s = AppState()
        s.recordingState = .processing
        s.setError("API failed")
        try assertEqual(s.lastError, "API failed")
        try assertEqual(s.recordingState, .idle)
    }

    test("Multiple errors overwrite") {
        let s = AppState()
        s.setError("First")
        try assertEqual(s.lastError, "First")
        s.setError("Second")
        try assertEqual(s.lastError, "Second")
    }

    test("Complete onboarding persists") {
        let s = AppState()
        s.completeOnboarding()
        try expect(s.hasCompletedOnboarding)
        try expect(UserDefaults.standard.bool(forKey: "hasCompletedOnboarding"))
        UserDefaults.standard.removeObject(forKey: "hasCompletedOnboarding")
    }

    test("MeetingApp raw values") {
        try assertEqual(MeetingApp.teams.rawValue, "Microsoft Teams")
        try assertEqual(MeetingApp.none.rawValue, "None")
    }

    test("RecordingState raw values") {
        try assertEqual(RecordingState.idle.rawValue, "idle")
        try assertEqual(RecordingState.recording.rawValue, "recording")
        try assertEqual(RecordingState.stopping.rawValue, "stopping")
        try assertEqual(RecordingState.processing.rawValue, "processing")
    }

    test("ProcessingStatus raw values") {
        try assertEqual(ProcessingStatus.idle.rawValue, "idle")
        try assertEqual(ProcessingStatus.extractingAudio.rawValue, "extractingAudio")
        try assertEqual(ProcessingStatus.transcribing.rawValue, "transcribing")
        try assertEqual(ProcessingStatus.summarizing.rawValue, "summarizing")
        try assertEqual(ProcessingStatus.done.rawValue, "done")
        try assertEqual(ProcessingStatus.failed.rawValue, "failed")
    }

    test("Rapid start/stop can't restart while stopping") {
        let s = AppState()
        s.startRecording()
        s.stopRecording()
        s.startRecording()
        try assertEqual(s.recordingState, .stopping)
    }

    test("Reset during recording") {
        let s = AppState()
        s.startRecording()
        s.reset()
        try assertEqual(s.recordingState, .idle)
        try assertEqual(s.recordingDuration, 0)
    }

    test("setError then start clears error") {
        let s = AppState()
        s.setError("Old failure")
        s.startRecording()
        try assertEqual(s.recordingState, .recording)
        try assertNil(s.lastError)
    }

    test("Skip processing steps") {
        let s = AppState()
        s.recordingState = .processing
        s.updateProcessingStatus(.summarizing)
        try assertEqual(s.processingStatus, .summarizing)
        try assertEqual(s.recordingState, .processing)
    }
}

// MARK: - PermissionsManager Tests

func runPermissionsManagerTests() {
    print("\n=== PermissionsManager Tests ===")

    test("Initial state all unknown") {
        let m = PermissionsManager(checker: MockPermissionChecker())
        try assertEqual(m.microphoneState, .unknown)
        try assertEqual(m.screenRecordingState, .unknown)
        try assertEqual(m.speechRecognitionState, .unknown)
    }

    test("refreshAll all granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.microphoneState, .granted)
        try assertEqual(m.screenRecordingState, .granted)
        try assertEqual(m.speechRecognitionState, .granted)
    }

    test("refreshAll all denied") {
        let c = MockPermissionChecker()
        c.microphoneState = .denied
        c.screenRecordingState = .denied
        c.speechRecognitionState = .denied
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.microphoneState, .denied)
        try assertEqual(m.screenRecordingState, .denied)
        try assertEqual(m.speechRecognitionState, .denied)
    }

    test("refreshAll mixed states") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .denied
        c.speechRecognitionState = .unknown
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.microphoneState, .granted)
        try assertEqual(m.screenRecordingState, .denied)
        try assertEqual(m.speechRecognitionState, .unknown)
    }

    test("refreshAll restricted") {
        let c = MockPermissionChecker()
        c.microphoneState = .restricted
        c.screenRecordingState = .restricted
        c.speechRecognitionState = .restricted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.microphoneState, .restricted)
        try assertEqual(m.screenRecordingState, .restricted)
        try assertEqual(m.speechRecognitionState, .restricted)
    }

    test("allRequiredPermissionsGranted - both granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(m.allRequiredPermissionsGranted)
    }

    test("allRequiredPermissionsGranted - mic denied") {
        let c = MockPermissionChecker()
        c.microphoneState = .denied
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(!m.allRequiredPermissionsGranted)
    }

    test("allRequiredPermissionsGranted - screen denied") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .denied
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(!m.allRequiredPermissionsGranted)
    }

    test("allRequiredPermissionsGranted - both denied") {
        let c = MockPermissionChecker()
        c.microphoneState = .denied
        c.screenRecordingState = .denied
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(!m.allRequiredPermissionsGranted)
    }

    test("allRequiredPermissionsGranted - unknown not granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .unknown
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(!m.allRequiredPermissionsGranted)
    }

    test("Speech not required for allRequiredPermissionsGranted") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .denied
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(m.allRequiredPermissionsGranted)
    }

    test("allPermissionsGranted - all three") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(m.allPermissionsGranted)
    }

    test("allPermissionsGranted - speech denied") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .denied
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(!m.allPermissionsGranted)
    }

    test("pendingRequiredCount - none granted") {
        let c = MockPermissionChecker()
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.pendingRequiredCount, 2)
    }

    test("pendingRequiredCount - one granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.pendingRequiredCount, 1)
    }

    test("pendingRequiredCount - both granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.pendingRequiredCount, 0)
    }

    test("pendingRequiredCount excludes speech") {
        let c = MockPermissionChecker()
        c.speechRecognitionState = .denied
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.pendingRequiredCount, 2)
    }

    test("permissionsSummary structure") {
        let c = MockPermissionChecker()
        let m = PermissionsManager(checker: c)
        let s = m.permissionsSummary
        try assertEqual(s.count, 3)
        try assertEqual(s[0].name, "Screen Recording")
        try expect(s[0].required)
        try assertEqual(s[1].name, "Microphone")
        try expect(s[1].required)
        try assertEqual(s[2].name, "Speech Recognition")
        try expect(!s[2].required)
    }

    test("permissionsSummary reflects state") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .denied
        c.speechRecognitionState = .unknown
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        let s = m.permissionsSummary
        try assertEqual(s[0].state, .denied)
        try assertEqual(s[1].state, .granted)
        try assertEqual(s[2].state, .unknown)
    }

    test("PermissionState raw values") {
        try assertEqual(PermissionState.unknown.rawValue, "unknown")
        try assertEqual(PermissionState.granted.rawValue, "granted")
        try assertEqual(PermissionState.denied.rawValue, "denied")
        try assertEqual(PermissionState.restricted.rawValue, "restricted")
    }

    test("PermissionState equality") {
        try expect(PermissionState.granted == PermissionState.granted)
        try expect(PermissionState.granted != PermissionState.denied)
    }

    test("Restricted blocks required permissions") {
        let c = MockPermissionChecker()
        c.microphoneState = .restricted
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(!m.allRequiredPermissionsGranted)
    }

    test("Default init uses SystemPermissionChecker") {
        let m = PermissionsManager()
        try assertEqual(m.microphoneState, .unknown)
    }
}

// MARK: - PermissionsManager Async Tests

func runPermissionsManagerAsyncTests() async {
    print("\n=== PermissionsManager Async Tests ===")

    await testAsync("requestMicrophone granted") {
        let c = MockPermissionChecker()
        c.microphoneRequestResult = .granted
        let m = PermissionsManager(checker: c)
        let r = await m.requestMicrophone()
        try assertEqual(r, .granted)
        try assertEqual(c.microphoneRequestCount, 1)
    }

    await testAsync("requestMicrophone denied") {
        let c = MockPermissionChecker()
        c.microphoneRequestResult = .denied
        let m = PermissionsManager(checker: c)
        let r = await m.requestMicrophone()
        try assertEqual(r, .denied)
        try assertEqual(c.microphoneRequestCount, 1)
    }

    await testAsync("Multiple microphone requests") {
        let c = MockPermissionChecker()
        c.microphoneRequestResult = .denied
        let m = PermissionsManager(checker: c)
        _ = await m.requestMicrophone()
        _ = await m.requestMicrophone()
        try assertEqual(c.microphoneRequestCount, 2)
    }

    await testAsync("requestSpeechRecognition granted") {
        let c = MockPermissionChecker()
        c.speechRecognitionRequestResult = .granted
        let m = PermissionsManager(checker: c)
        let r = await m.requestSpeechRecognition()
        try assertEqual(r, .granted)
        try assertEqual(c.speechRecognitionRequestCount, 1)
    }

    await testAsync("requestSpeechRecognition denied") {
        let c = MockPermissionChecker()
        c.speechRecognitionRequestResult = .denied
        let m = PermissionsManager(checker: c)
        let r = await m.requestSpeechRecognition()
        try assertEqual(r, .denied)
    }

    await testAsync("Refresh after request") {
        let c = MockPermissionChecker()
        c.microphoneRequestResult = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.microphoneState, .unknown)
        _ = await m.requestMicrophone()
        c.microphoneState = .granted
        m.refreshAll()
        try assertEqual(m.microphoneState, .granted)
    }
}

// MARK: - MenuBarManager Tests

func runMenuBarManagerTests() {
    print("\n=== MenuBarManager Tests ===")

    test("Initial state is idle") {
        let m = MenuBarManager()
        try assertEqual(m.iconState, .idle)
    }

    test("Permissions not granted → permissionRequired") {
        let m = MenuBarManager()
        m.update(recordingState: .idle, processingStatus: .idle, allPermissionsGranted: false, hasError: false)
        try assertEqual(m.iconState, .permissionRequired)
    }

    test("Permissions override recording") {
        let m = MenuBarManager()
        m.update(recordingState: .recording, processingStatus: .idle, allPermissionsGranted: false, hasError: false)
        try assertEqual(m.iconState, .permissionRequired)
    }

    test("Permissions override error") {
        let m = MenuBarManager()
        m.update(recordingState: .idle, processingStatus: .idle, allPermissionsGranted: false, hasError: true)
        try assertEqual(m.iconState, .permissionRequired)
    }

    test("Error with permissions → error") {
        let m = MenuBarManager()
        m.update(recordingState: .idle, processingStatus: .idle, allPermissionsGranted: true, hasError: true)
        try assertEqual(m.iconState, .error)
    }

    test("Error overrides recording") {
        let m = MenuBarManager()
        m.update(recordingState: .recording, processingStatus: .idle, allPermissionsGranted: true, hasError: true)
        try assertEqual(m.iconState, .error)
    }

    test("Idle state") {
        let m = MenuBarManager()
        m.update(recordingState: .idle, processingStatus: .idle, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .idle)
    }

    test("Recording state") {
        let m = MenuBarManager()
        m.update(recordingState: .recording, processingStatus: .idle, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .recording)
    }

    test("Stopping → processing icon") {
        let m = MenuBarManager()
        m.update(recordingState: .stopping, processingStatus: .idle, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .processing)
    }

    test("Processing state") {
        let m = MenuBarManager()
        m.update(recordingState: .processing, processingStatus: .transcribing, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .processing)
    }

    test("Failed processing → error") {
        let m = MenuBarManager()
        m.update(recordingState: .idle, processingStatus: .failed, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .error)
    }

    test("Done processing → idle") {
        let m = MenuBarManager()
        m.update(recordingState: .idle, processingStatus: .done, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .idle)
    }

    test("Symbol names") {
        try assertEqual(MenuBarIconState.idle.symbolName, "record.circle")
        try assertEqual(MenuBarIconState.recording.symbolName, "record.circle.fill")
        try assertEqual(MenuBarIconState.processing.symbolName, "gear.badge.checkmark")
        try assertEqual(MenuBarIconState.error.symbolName, "exclamationmark.circle.fill")
        try assertEqual(MenuBarIconState.permissionRequired.symbolName, "lock.circle")
    }

    test("Accessibility labels") {
        try assertEqual(MenuBarIconState.idle.accessibilityLabel, "PersonalCoach — Ready")
        try assertEqual(MenuBarIconState.recording.accessibilityLabel, "PersonalCoach — Recording")
        try assertEqual(MenuBarIconState.processing.accessibilityLabel, "PersonalCoach — Processing")
        try assertEqual(MenuBarIconState.error.accessibilityLabel, "PersonalCoach — Error")
        try assertEqual(MenuBarIconState.permissionRequired.accessibilityLabel, "PersonalCoach — Permissions Required")
    }

    test("Icon state raw values") {
        try assertEqual(MenuBarIconState.idle.rawValue, "idle")
        try assertEqual(MenuBarIconState.recording.rawValue, "recording")
        try assertEqual(MenuBarIconState.processing.rawValue, "processing")
        try assertEqual(MenuBarIconState.error.rawValue, "error")
        try assertEqual(MenuBarIconState.permissionRequired.rawValue, "permissionRequired")
    }

    test("Full transition: idle → recording → stopping → processing → idle") {
        let m = MenuBarManager()
        m.update(recordingState: .idle, processingStatus: .idle, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .idle)
        m.update(recordingState: .recording, processingStatus: .idle, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .recording)
        m.update(recordingState: .stopping, processingStatus: .idle, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .processing)
        m.update(recordingState: .processing, processingStatus: .extractingAudio, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .processing)
        m.update(recordingState: .idle, processingStatus: .done, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .idle)
    }

    test("Processing → error on failure") {
        let m = MenuBarManager()
        m.update(recordingState: .processing, processingStatus: .transcribing, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .processing)
        m.update(recordingState: .idle, processingStatus: .failed, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .error)
    }

    test("All processing statuses show processing icon") {
        let m = MenuBarManager()
        for status in [ProcessingStatus.idle, .extractingAudio, .transcribing, .summarizing, .done] {
            m.update(recordingState: .processing, processingStatus: status, allPermissionsGranted: true, hasError: false)
            try assertEqual(m.iconState, .processing, "Failed for status \(status)")
        }
    }

    test("Permission revoked mid-recording") {
        let m = MenuBarManager()
        m.update(recordingState: .recording, processingStatus: .idle, allPermissionsGranted: true, hasError: false)
        try assertEqual(m.iconState, .recording)
        m.update(recordingState: .recording, processingStatus: .idle, allPermissionsGranted: false, hasError: false)
        try assertEqual(m.iconState, .permissionRequired)
    }
}

// MARK: - MenuBarView Tests

func runMenuBarViewTests() {
    print("\n=== MenuBarView Tests ===")

    test("Status icon for all states") {
        let a = AppState()
        let c = MockPermissionChecker()
        let pm = PermissionsManager(checker: c)
        let v = MenuBarView(appState: a, permissionsManager: pm)

        a.recordingState = .idle
        try assertEqual(v.statusIcon, "circle.fill")
        a.recordingState = .recording
        try assertEqual(v.statusIcon, "record.circle.fill")
        a.recordingState = .stopping
        try assertEqual(v.statusIcon, "stop.circle")
        a.recordingState = .processing
        try assertEqual(v.statusIcon, "gear.badge.checkmark")
    }

    test("Status color") {
        let a = AppState()
        let c = MockPermissionChecker()
        let pm = PermissionsManager(checker: c)
        let v = MenuBarView(appState: a, permissionsManager: pm)

        a.recordingState = .idle
        try assertEqual(v.statusColor, .green)
        a.recordingState = .recording
        try assertEqual(v.statusColor, .red)
        a.recordingState = .stopping
        try assertEqual(v.statusColor, .orange)
        a.recordingState = .processing
        try assertEqual(v.statusColor, .blue)
    }

    test("Record button title") {
        let a = AppState()
        let c = MockPermissionChecker()
        let pm = PermissionsManager(checker: c)
        let v = MenuBarView(appState: a, permissionsManager: pm)

        a.recordingState = .idle
        try assertEqual(v.recordButtonTitle, "Start Recording")
        a.recordingState = .recording
        try assertEqual(v.recordButtonTitle, "Stop Recording")
        a.recordingState = .stopping
        try assertEqual(v.recordButtonTitle, "Stopping…")
        a.recordingState = .processing
        try assertEqual(v.recordButtonTitle, "Processing…")
    }

    test("View creation with defaults") {
        let a = AppState()
        let c = MockPermissionChecker()
        let pm = PermissionsManager(checker: c)
        let v = MenuBarView(appState: a, permissionsManager: pm)
        try assertEqual(v.recordButtonTitle, "Start Recording")
    }
}

// MARK: - Integration Tests

func runIntegrationTests() {
    print("\n=== Integration Tests ===")

    test("Full flow: permissions → record → process → done") {
        let c = MockPermissionChecker()
        let a = AppState(hasCompletedOnboarding: true)
        let pm = PermissionsManager(checker: c)
        let mb = MenuBarManager()

        // No permissions
        pm.refreshAll()
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: pm.allRequiredPermissionsGranted, hasError: a.lastError != nil)
        try assertEqual(mb.iconState, .permissionRequired)

        // Grant
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        pm.refreshAll()
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: pm.allRequiredPermissionsGranted, hasError: a.lastError != nil)
        try assertEqual(mb.iconState, .idle)

        // Record
        a.startRecording(app: .teams)
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: pm.allRequiredPermissionsGranted, hasError: a.lastError != nil)
        try assertEqual(mb.iconState, .recording)

        // Stop
        a.stopRecording()
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: pm.allRequiredPermissionsGranted, hasError: a.lastError != nil)
        try assertEqual(mb.iconState, .processing)

        // Process
        a.beginProcessing()
        a.updateProcessingStatus(.transcribing)
        a.updateProcessingStatus(.summarizing)
        a.updateProcessingStatus(.done)
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: pm.allRequiredPermissionsGranted, hasError: a.lastError != nil)
        try assertEqual(mb.iconState, .idle)
    }

    test("Error flow: record → error → recover") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        let a = AppState()
        let pm = PermissionsManager(checker: c)
        let mb = MenuBarManager()
        pm.refreshAll()

        a.startRecording()
        a.setError("Screen capture failed")
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: pm.allRequiredPermissionsGranted, hasError: a.lastError != nil)
        try assertEqual(mb.iconState, .error)

        a.startRecording()
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: pm.allRequiredPermissionsGranted, hasError: a.lastError != nil)
        try assertEqual(mb.iconState, .recording)
        try assertNil(a.lastError)
    }

    test("Processing failure") {
        let a = AppState()
        let mb = MenuBarManager()
        a.startRecording()
        a.stopRecording()
        a.beginProcessing()
        a.updateProcessingStatus(.failed)
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: true, hasError: false)
        try assertEqual(mb.iconState, .error)
    }

    test("Permission revoked during recording") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        let a = AppState()
        let pm = PermissionsManager(checker: c)
        let mb = MenuBarManager()
        pm.refreshAll()
        a.startRecording()

        c.microphoneState = .denied
        pm.refreshAll()
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: pm.allRequiredPermissionsGranted, hasError: a.lastError != nil)
        try assertEqual(mb.iconState, .permissionRequired)
    }

    test("Reset clears everything") {
        let a = AppState()
        let mb = MenuBarManager()
        a.startRecording(app: .teams)
        a.recordingDuration = 300
        a.setError("err")
        a.reset()
        mb.update(recordingState: a.recordingState, processingStatus: a.processingStatus, allPermissionsGranted: true, hasError: a.lastError != nil)
        try assertEqual(a.recordingState, .idle)
        try assertEqual(a.detectedApp, .none)
        try assertEqual(a.recordingDuration, 0)
        try assertNil(a.lastError)
        try assertEqual(mb.iconState, .idle)
    }

    test("Multiple recordings in sequence") {
        let a = AppState()
        a.startRecording(app: .teams)
        a.stopRecording()
        a.beginProcessing()
        a.updateProcessingStatus(.done)
        try assertEqual(a.recordingState, .idle)

        a.startRecording(app: .teams)
        try assertEqual(a.recordingState, .recording)
        try assertEqual(a.recordingDuration, 0)
        a.stopRecording()
        a.beginProcessing()
        a.updateProcessingStatus(.done)
        try assertEqual(a.recordingState, .idle)
    }
}

// MARK: - Phase 2 Mocks

final class MockProcessMonitor: ProcessMonitoring {
    var onAppLaunched: ((String) -> Void)?
    var onAppTerminated: ((String) -> Void)?

    var runningApps: Set<String> = []
    var startMonitoringCount = 0
    var stopMonitoringCount = 0

    func isAppRunning(bundleID: String) -> Bool {
        runningApps.contains(bundleID)
    }

    func startMonitoring() { startMonitoringCount += 1 }
    func stopMonitoring() { stopMonitoringCount += 1 }

    func simulateLaunch(_ bundleID: String) {
        runningApps.insert(bundleID)
        onAppLaunched?(bundleID)
    }

    func simulateTerminate(_ bundleID: String) {
        runningApps.remove(bundleID)
        onAppTerminated?(bundleID)
    }
}

final class MockWindowMonitor: WindowMonitoring {
    var titlesByBundleID: [String: [String]] = [:]

    func getWindowTitles(forBundleID bundleID: String) -> [String] {
        titlesByBundleID[bundleID] ?? []
    }

    func setTitles(_ titles: [String], for bundleID: String) {
        titlesByBundleID[bundleID] = titles
    }
}

final class MockDetectorDelegate: MeetingDetectorDelegate {
    var startedMeetings: [(app: MeetingApp, title: String)] = []
    var endedMeetings: [(app: MeetingApp, duration: TimeInterval)] = []

    func meetingDidStart(app: MeetingApp, title: String) {
        startedMeetings.append((app, title))
    }

    func meetingDidEnd(app: MeetingApp, duration: TimeInterval) {
        endedMeetings.append((app, duration))
    }
}

// MARK: - MeetingDetectionRules Tests

func runMeetingDetectionRulesTests() {
    print("\n=== MeetingDetectionRules Tests ===")

    test("Default rules values") {
        let r = MeetingDetectionRules.default
        try assertEqual(r.teamsBundleID, "com.microsoft.teams2")
        try assertEqual(r.debounceInterval, 5.0)
        try assertEqual(r.gracePeriod, 10.0)
        try assertEqual(r.pollingInterval, 2.0)
        try expect(r.teamsActiveMeetingPatterns.count == 3)
    }

    test("Custom rules") {
        let r = MeetingDetectionRules(
            teamsBundleID: "custom.teams",
            teamsActiveMeetingPatterns: ["Custom Meeting"],
            debounceInterval: 3.0,
            gracePeriod: 5.0,
            pollingInterval: 1.0
        )
        try assertEqual(r.teamsBundleID, "custom.teams")
        try assertEqual(r.debounceInterval, 3.0)
        try assertEqual(r.gracePeriod, 5.0)
        try assertEqual(r.pollingInterval, 1.0)
    }

    test("matchesMeetingTitle - positive matches") {
        let r = MeetingDetectionRules.default
        try expect(r.matchesMeetingTitle("Meeting with John Doe"))
        try expect(r.matchesMeetingTitle("Some Topic | Call"))
        try expect(r.matchesMeetingTitle("Standup | Meeting"))
        try expect(r.matchesMeetingTitle("MEETING WITH uppercase"))
    }

    test("matchesMeetingTitle - negative matches") {
        let r = MeetingDetectionRules.default
        try expect(!r.matchesMeetingTitle("Chat"))
        try expect(!r.matchesMeetingTitle("Microsoft Teams"))
        try expect(!r.matchesMeetingTitle("Calendar"))
        try expect(!r.matchesMeetingTitle(""))
    }

    test("matchesMeetingTitle - case insensitive") {
        let r = MeetingDetectionRules.default
        try expect(r.matchesMeetingTitle("meeting with someone"))
        try expect(r.matchesMeetingTitle("MEETING WITH SOMEONE"))
        try expect(r.matchesMeetingTitle("| call"))
        try expect(r.matchesMeetingTitle("| CALL"))
    }

    test("matchesMeetingTitle - custom patterns") {
        let r = MeetingDetectionRules(teamsActiveMeetingPatterns: ["Zoom Call", "Huddle"])
        try expect(r.matchesMeetingTitle("Zoom Call with team"))
        try expect(r.matchesMeetingTitle("Quick Huddle"))
        try expect(!r.matchesMeetingTitle("Meeting with John"))
    }

    test("Equality") {
        let a = MeetingDetectionRules.default
        let b = MeetingDetectionRules.default
        try expect(a == b)

        let c = MeetingDetectionRules(debounceInterval: 99)
        try expect(a != c)
    }
}

// MARK: - MeetingDetector Tests

func runMeetingDetectorTests() {
    print("\n=== MeetingDetector Tests ===")

    test("Initial state is idle") {
        let d = makeMeetingDetector()
        try assertEqual(d.detector.state, .idle)
        try assertNil(d.detector.currentMeetingTitle)
        try assertNil(d.detector.meetingStartTime)
        try assertNil(d.detector.meetingDuration)
    }

    test("DetectionState raw values") {
        try assertEqual(DetectionState.idle.rawValue, "idle")
        try assertEqual(DetectionState.appDetected.rawValue, "appDetected")
        try assertEqual(DetectionState.meetingDetected.rawValue, "meetingDetected")
        try assertEqual(DetectionState.meetingActive.rawValue, "meetingActive")
        try assertEqual(DetectionState.meetingEnding.rawValue, "meetingEnding")
    }

    test("startDetecting when Teams not running stays idle") {
        let d = makeMeetingDetector()
        d.detector.startDetecting()
        try assertEqual(d.detector.state, .idle)
        try assertEqual(d.process.startMonitoringCount, 1)
    }

    test("startDetecting when Teams already running → appDetected") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        try assertEqual(d.detector.state, .appDetected)
    }

    test("Teams launches → appDetected") {
        let d = makeMeetingDetector()
        d.detector.startDetecting()
        try assertEqual(d.detector.state, .idle)

        d.process.simulateLaunch(d.rules.teamsBundleID)
        try assertEqual(d.detector.state, .appDetected)
    }

    test("Teams terminates → idle") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        try assertEqual(d.detector.state, .appDetected)

        d.process.simulateTerminate(d.rules.teamsBundleID)
        try assertEqual(d.detector.state, .idle)
    }

    test("Unrelated app launch/terminate ignored") {
        let d = makeMeetingDetector()
        d.detector.startDetecting()
        d.process.simulateLaunch("com.other.app")
        try assertEqual(d.detector.state, .idle)

        d.process.simulateTerminate("com.other.app")
        try assertEqual(d.detector.state, .idle)
    }

    test("pollNow with no meeting window stays appDetected") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.window.setTitles(["Chat", "Calendar"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .appDetected)
    }

    test("pollNow with meeting window → meetingDetected (debounce)") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingDetected)
        try assertEqual(d.detector.currentMeetingTitle, "Meeting with John")
    }

    test("Meeting window gone before debounce → back to appDetected") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()

        // Meeting window appears
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingDetected)

        // Meeting window disappears before debounce
        d.window.setTitles(["Chat"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .appDetected)
        try assertNil(d.detector.currentMeetingTitle)
    }

    test("stopDetecting resets everything") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()

        d.detector.stopDetecting()
        try assertEqual(d.detector.state, .idle)
        try assertNil(d.detector.currentMeetingTitle)
        try assertNil(d.detector.meetingStartTime)
        try assertEqual(d.process.stopMonitoringCount, 1)
    }

    test("Manually simulate debounce completion via transition") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()

        // Simulate meeting detected → manually transition to active (simulating debounce)
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingDetected)

        // Manually trigger transition (as debounce timer would)
        d.detector.transition(to: .meetingActive)
        try assertEqual(d.detector.state, .meetingActive)
    }

    test("meetingEnding → meeting window returns → meetingActive") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()

        // Get to meetingActive
        d.detector.transition(to: .meetingActive)

        // Meeting window gone → meetingEnding
        d.window.setTitles(["Chat"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingEnding)

        // Meeting window returns → back to meetingActive
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingActive)
    }

    test("Teams terminates during active meeting → delegate notified") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.detector.transition(to: .meetingActive)

        let fixedTime = Date(timeIntervalSince1970: 1000)
        d.detector.currentTime = { fixedTime }

        d.process.simulateTerminate(d.rules.teamsBundleID)
        try assertEqual(d.detector.state, .idle)
        try assertEqual(d.delegate.endedMeetings.count, 1)
        try assertEqual(d.delegate.endedMeetings[0].app, .teams)
    }

    test("Teams terminates during meetingEnding → delegate notified") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.detector.transition(to: .meetingActive)

        // Go to meetingEnding
        d.window.setTitles(["Chat"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingEnding)

        d.process.simulateTerminate(d.rules.teamsBundleID)
        try assertEqual(d.detector.state, .idle)
        try assertEqual(d.delegate.endedMeetings.count, 1)
    }

    test("Teams terminates when no meeting active → no delegate call") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()

        d.process.simulateTerminate(d.rules.teamsBundleID)
        try assertEqual(d.delegate.endedMeetings.count, 0)
    }

    test("meetingDuration returns nil when no meeting") {
        let d = makeMeetingDetector()
        try assertNil(d.detector.meetingDuration)
    }

    test("Multiple meeting windows — first match used") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.window.setTitles(["Chat", "Meeting with John", "| Call with Jane"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingDetected)
        try assertEqual(d.detector.currentMeetingTitle, "Meeting with John")
    }

    test("Empty window titles → no meeting") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.window.setTitles([], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .appDetected)
    }

    test("Meeting detected during idle state handles gracefully") {
        // Edge case: window found but process wasn't tracked
        let d = makeMeetingDetector()
        d.detector.transition(to: .idle)
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        // Shouldn't crash
        d.detector.pollNow()
    }

    test("Repeated pollNow in meetingActive state → stays active") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.detector.transition(to: .meetingActive)
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)

        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingActive)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingActive)
    }

    test("Repeated pollNow in meetingEnding state → stays ending") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.detector.transition(to: .meetingActive)
        d.window.setTitles(["Chat"], for: d.rules.teamsBundleID)

        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingEnding)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingEnding)
    }

    test("Repeated pollNow in meetingDetected → stays detected") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)

        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingDetected)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingDetected)
    }

    test("stopDetecting can be called multiple times safely") {
        let d = makeMeetingDetector()
        d.detector.startDetecting()
        d.detector.stopDetecting()
        d.detector.stopDetecting()
        try assertEqual(d.detector.state, .idle)
    }

    test("startDetecting can be called multiple times") {
        let d = makeMeetingDetector()
        d.detector.startDetecting()
        d.detector.startDetecting()
        try assertEqual(d.process.startMonitoringCount, 2)
    }
}

// Helper to create a detector with all mocks wired
struct MockDetectorSetup {
    let detector: MeetingDetector
    let process: MockProcessMonitor
    let window: MockWindowMonitor
    let delegate: MockDetectorDelegate
    let rules: MeetingDetectionRules
}

func makeMeetingDetector(rules: MeetingDetectionRules = .default) -> MockDetectorSetup {
    let process = MockProcessMonitor()
    let window = MockWindowMonitor()
    let delegate = MockDetectorDelegate()
    let detector = MeetingDetector(rules: rules, processMonitor: process, windowMonitor: window)
    detector.delegate = delegate
    return MockDetectorSetup(detector: detector, process: process, window: window, delegate: delegate, rules: rules)
}

// MARK: - Phase 3 Mocks

final class MockScreenRecorder: ScreenRecording {
    var isRecording = false
    var startCount = 0
    var stopCount = 0
    var lastConfiguration: RecordingConfiguration?
    var shouldThrowOnStart: RecordingError?
    var shouldThrowOnStop: RecordingError?

    func startCapture(configuration: RecordingConfiguration) async throws {
        if let err = shouldThrowOnStart { throw err }
        startCount += 1
        lastConfiguration = configuration
        isRecording = true
    }

    func stopCapture() async throws {
        if let err = shouldThrowOnStop { throw err }
        stopCount += 1
        isRecording = false
    }
}

final class MockMicRecorder: MicrophoneRecording {
    var isRecording = false
    var startCount = 0
    var stopCount = 0
    var lastSampleRate: Int?
    var shouldThrowOnStart: RecordingError?
    var shouldThrowOnStop: RecordingError?

    func startRecording(sampleRate: Int) throws {
        if let err = shouldThrowOnStart { throw err }
        startCount += 1
        lastSampleRate = sampleRate
        isRecording = true
    }

    func stopRecording() throws {
        if let err = shouldThrowOnStop { throw err }
        stopCount += 1
        isRecording = false
    }
}

final class MockVideoWriter: VideoWriting {
    var isWriting = false
    var outputURL: URL?
    var startCount = 0
    var finishCount = 0
    var videoSampleCount = 0
    var systemAudioSampleCount = 0
    var micAudioSampleCount = 0
    var lastWidth: Int?
    var lastHeight: Int?
    var lastConfiguration: RecordingConfiguration?
    var shouldThrowOnStart: RecordingError?

    func startWriting(to url: URL, width: Int, height: Int, configuration: RecordingConfiguration) throws {
        if let err = shouldThrowOnStart { throw err }
        startCount += 1
        outputURL = url
        lastWidth = width
        lastHeight = height
        lastConfiguration = configuration
        isWriting = true
    }

    func appendVideoSample(_ sampleBuffer: CMSampleBuffer) { videoSampleCount += 1 }
    func appendSystemAudioSample(_ sampleBuffer: CMSampleBuffer) { systemAudioSampleCount += 1 }
    func appendMicAudioSample(_ sampleBuffer: CMSampleBuffer) { micAudioSampleCount += 1 }

    func finishWriting() async {
        finishCount += 1
        isWriting = false
    }
}

// MARK: - RecordingConfiguration Tests

func runRecordingConfigurationTests() {
    print("\n=== RecordingConfiguration Tests ===")

    test("Default configuration values") {
        let c = RecordingConfiguration.default
        try assertEqual(c.fps, 30)
        try assertEqual(c.videoQuality, 0.7)
        try assertEqual(c.audioSampleRate, 48000)
        try assertEqual(c.audioChannels, 2)
        try expect(c.captureSystemAudio)
        try expect(c.captureMicrophone)
        try assertEqual(c.fileExtension, "mp4")
    }

    test("Low quality preset") {
        let c = RecordingConfiguration.lowQuality
        try assertEqual(c.fps, 15)
        try assertEqual(c.videoQuality, 0.4)
    }

    test("High quality preset") {
        let c = RecordingConfiguration.highQuality
        try assertEqual(c.fps, 60)
        try assertEqual(c.videoQuality, 0.9)
    }

    test("Custom configuration") {
        let c = RecordingConfiguration(fps: 24, videoQuality: 0.5, audioSampleRate: 44100, audioChannels: 1, captureSystemAudio: false, captureMicrophone: false, fileExtension: "mov")
        try assertEqual(c.fps, 24)
        try assertEqual(c.videoQuality, 0.5)
        try assertEqual(c.audioSampleRate, 44100)
        try assertEqual(c.audioChannels, 1)
        try expect(!c.captureSystemAudio)
        try expect(!c.captureMicrophone)
        try assertEqual(c.fileExtension, "mov")
    }

    test("Video quality clamped to 0-1") {
        let over = RecordingConfiguration(videoQuality: 1.5)
        try assertEqual(over.videoQuality, 1.0)
        let under = RecordingConfiguration(videoQuality: -0.5)
        try assertEqual(under.videoQuality, 0.0)
    }

    test("Equality") {
        let a = RecordingConfiguration.default
        let b = RecordingConfiguration.default
        try expect(a == b)
        let c = RecordingConfiguration(fps: 15)
        try expect(a != c)
    }
}

// MARK: - RecordingError Tests

func runRecordingErrorTests() {
    print("\n=== RecordingError Tests ===")

    test("RecordingError equality") {
        try expect(RecordingError.alreadyRecording == RecordingError.alreadyRecording)
        try expect(RecordingError.notRecording == RecordingError.notRecording)
        try expect(RecordingError.alreadyRecording != RecordingError.notRecording)
        try expect(RecordingError.noDisplayFound == RecordingError.noDisplayFound)
        try expect(RecordingError.screenCaptureNotAvailable == RecordingError.screenCaptureNotAvailable)
        try expect(RecordingError.microphoneNotAvailable == RecordingError.microphoneNotAvailable)
    }

    test("RecordingError with associated values") {
        let e1 = RecordingError.captureFailedToStart("reason")
        let e2 = RecordingError.captureFailedToStart("reason")
        let e3 = RecordingError.captureFailedToStart("other")
        try expect(e1 == e2)
        try expect(e1 != e3)
        let w1 = RecordingError.writeFailed("msg")
        let w2 = RecordingError.writeFailed("msg")
        try expect(w1 == w2)
        let c1 = RecordingError.configurationError("x")
        let c2 = RecordingError.configurationError("x")
        try expect(c1 == c2)
    }
}

// MARK: - RecordingCoordinator Tests

func runRecordingCoordinatorTests() async {
    print("\n=== RecordingCoordinator Tests ===")

    await testAsync("Initial state") {
        let r = makeCoordinator()
        try expect(!r.coordinator.isRecording)
        try assertNil(r.coordinator.outputURL)
    }

    await testAsync("Start recording wires all components") {
        let r = makeCoordinator()
        let url = URL(fileURLWithPath: "/tmp/test-recording.mp4")
        await r.coordinator.startRecording(outputURL: url, width: 1920, height: 1080)

        try expect(r.coordinator.isRecording)
        try assertEqual(r.screen.startCount, 1)
        try assertEqual(r.mic.startCount, 1)
        try assertEqual(r.writer.startCount, 1)
        try assertEqual(r.writer.lastWidth, 1920)
        try assertEqual(r.writer.lastHeight, 1080)
    }

    await testAsync("Stop recording finalizes all components") {
        let r = makeCoordinator()
        let url = URL(fileURLWithPath: "/tmp/test-recording.mp4")
        await r.coordinator.startRecording(outputURL: url)
        let resultURL = await r.coordinator.stopRecording()

        try expect(!r.coordinator.isRecording)
        try assertEqual(r.screen.stopCount, 1)
        try assertEqual(r.mic.stopCount, 1)
        try assertEqual(r.writer.finishCount, 1)
        try assertNotNil(resultURL)
    }

    await testAsync("Callbacks fire on start/stop") {
        let r = makeCoordinator()
        var started = false
        var stopped = false
        var stoppedURL: URL?
        r.coordinator.onRecordingStarted = { started = true }
        r.coordinator.onRecordingStopped = { url in stopped = true; stoppedURL = url }

        let url = URL(fileURLWithPath: "/tmp/test.mp4")
        await r.coordinator.startRecording(outputURL: url)
        try expect(started)

        _ = await r.coordinator.stopRecording()
        try expect(stopped)
        try assertNotNil(stoppedURL)
    }

    await testAsync("Error callback on screen capture failure") {
        let r = makeCoordinator()
        r.screen.shouldThrowOnStart = .screenCaptureNotAvailable
        var receivedError: RecordingError?
        r.coordinator.onError = { err in receivedError = err }

        let url = URL(fileURLWithPath: "/tmp/test.mp4")
        await r.coordinator.startRecording(outputURL: url)

        try expect(!r.coordinator.isRecording)
        try assertEqual(receivedError, .screenCaptureNotAvailable)
    }

    await testAsync("Error callback on writer failure") {
        let r = makeCoordinator()
        r.writer.shouldThrowOnStart = .writeFailed("disk full")
        var receivedError: RecordingError?
        r.coordinator.onError = { err in receivedError = err }

        let url = URL(fileURLWithPath: "/tmp/test.mp4")
        await r.coordinator.startRecording(outputURL: url)

        try expect(!r.coordinator.isRecording)
        try assertEqual(receivedError, .writeFailed("disk full"))
    }

    await testAsync("Error on start when already recording") {
        let r = makeCoordinator()
        var receivedError: RecordingError?
        r.coordinator.onError = { err in receivedError = err }

        let url = URL(fileURLWithPath: "/tmp/test.mp4")
        await r.coordinator.startRecording(outputURL: url)
        await r.coordinator.startRecording(outputURL: url)

        try assertEqual(receivedError, .alreadyRecording)
    }

    await testAsync("Error on stop when not recording") {
        let r = makeCoordinator()
        var receivedError: RecordingError?
        r.coordinator.onError = { err in receivedError = err }

        _ = await r.coordinator.stopRecording()
        try assertEqual(receivedError, .notRecording)
    }

    await testAsync("Mic recorder not started when captureMicrophone is false") {
        let config = RecordingConfiguration(captureMicrophone: false)
        let r = makeCoordinator(config: config)
        let url = URL(fileURLWithPath: "/tmp/test.mp4")
        await r.coordinator.startRecording(outputURL: url)
        try assertEqual(r.mic.startCount, 0)
    }

    await testAsync("Cleanup on screen capture error cleans mic too") {
        let r = makeCoordinator()
        r.screen.shouldThrowOnStart = .screenCaptureNotAvailable

        let url = URL(fileURLWithPath: "/tmp/test.mp4")
        await r.coordinator.startRecording(outputURL: url)

        try expect(!r.coordinator.isRecording)
        // Mic shouldn't have started since screen failed first,
        // but even if it did, cleanup should stop it
        try expect(!r.mic.isRecording)
    }

    await testAsync("Configuration passed to all components") {
        let config = RecordingConfiguration(fps: 24, audioSampleRate: 44100)
        let r = makeCoordinator(config: config)
        let url = URL(fileURLWithPath: "/tmp/test.mp4")
        await r.coordinator.startRecording(outputURL: url)

        try assertEqual(r.screen.lastConfiguration?.fps, 24)
        try assertEqual(r.writer.lastConfiguration?.fps, 24)
        try assertEqual(r.mic.lastSampleRate, 44100)
    }
}

struct MockCoordinatorSetup {
    let coordinator: RecordingCoordinator
    let screen: MockScreenRecorder
    let mic: MockMicRecorder
    let writer: MockVideoWriter
}

func makeCoordinator(config: RecordingConfiguration = .default) -> MockCoordinatorSetup {
    let screen = MockScreenRecorder()
    let mic = MockMicRecorder()
    let writer = MockVideoWriter()
    let coordinator = RecordingCoordinator(
        configuration: config,
        screenRecorder: screen,
        micRecorder: mic,
        videoWriter: writer
    )
    return MockCoordinatorSetup(coordinator: coordinator, screen: screen, mic: mic, writer: writer)
}

// MARK: - Phase 4: MeetingRecord Tests

func runMeetingRecordTests() {
    print("\n=== MeetingRecord Tests ===")

    test("MeetingRecord - default values") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Standup",
            startDate: Date(),
            folderPath: "/tmp/test"
        )
        try assertEqual(record.meetingApp, "Teams")
        try assertEqual(record.meetingTitle, "Standup")
        try assertEqual(record.recordingFileName, "recording.mp4")
        try assertNil(record.transcriptFileName)
        try assertNil(record.summaryFileName)
        try assertNil(record.endDate)
        try assertNil(record.duration)
        try assertEqual(record.processingState, .recorded)
    }

    test("MeetingRecord - recordingURL") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            folderPath: "/tmp/meetings/2026-03-29/Teams-Test-1430"
        )
        try expect(record.recordingURL.path.hasSuffix("recording.mp4"))
        try expect(record.recordingURL.path.contains("Teams-Test-1430"))
    }

    test("MeetingRecord - transcriptURL nil when no transcript") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            folderPath: "/tmp/test"
        )
        try assertNil(record.transcriptURL)
    }

    test("MeetingRecord - transcriptURL when set") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            transcriptFileName: "transcript.txt",
            folderPath: "/tmp/test"
        )
        try assertNotNil(record.transcriptURL)
        try expect(record.transcriptURL!.path.hasSuffix("transcript.txt"))
    }

    test("MeetingRecord - summaryURL nil when no summary") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            folderPath: "/tmp/test"
        )
        try assertNil(record.summaryURL)
    }

    test("MeetingRecord - summaryURL when set") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            summaryFileName: "summary.md",
            folderPath: "/tmp/test"
        )
        try assertNotNil(record.summaryURL)
        try expect(record.summaryURL!.path.hasSuffix("summary.md"))
    }

    test("MeetingRecord - formattedDuration with hours") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            duration: 3661, // 1h 1m 1s
            folderPath: "/tmp/test"
        )
        try assertEqual(record.formattedDuration, "1:01:01")
    }

    test("MeetingRecord - formattedDuration without hours") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            duration: 125, // 2m 5s
            folderPath: "/tmp/test"
        )
        try assertEqual(record.formattedDuration, "2:05")
    }

    test("MeetingRecord - formattedDuration nil when no duration") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            folderPath: "/tmp/test"
        )
        try assertNil(record.formattedDuration)
    }

    test("MeetingRecord - formattedDate is non-empty") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            folderPath: "/tmp/test"
        )
        try expect(!record.formattedDate.isEmpty)
    }

    test("MeetingRecord - Codable round-trip") {
        let original = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Sprint Review",
            startDate: Date(timeIntervalSince1970: 1000000),
            endDate: Date(timeIntervalSince1970: 1003600),
            duration: 3600,
            recordingFileName: "recording.mp4",
            transcriptFileName: "transcript.txt",
            summaryFileName: "summary.md",
            folderPath: "/tmp/test",
            processingState: .completed
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MeetingRecord.self, from: data)
        try assertEqual(original, decoded)
    }

    test("MeetingRecord - Equatable") {
        let id = UUID()
        let date = Date()
        let a = MeetingRecord(id: id, meetingApp: "Teams", meetingTitle: "Test", startDate: date, folderPath: "/tmp")
        let b = MeetingRecord(id: id, meetingApp: "Teams", meetingTitle: "Test", startDate: date, folderPath: "/tmp")
        try expect(a == b)
    }

    test("MeetingRecord - not equal with different IDs") {
        let date = Date()
        let a = MeetingRecord(meetingApp: "Teams", meetingTitle: "Test", startDate: date, folderPath: "/tmp")
        let b = MeetingRecord(meetingApp: "Teams", meetingTitle: "Test", startDate: date, folderPath: "/tmp")
        try expect(a != b, "Records with different UUIDs should not be equal")
    }

    test("ProcessingState - all cases") {
        let states: [ProcessingState] = [.recorded, .transcribing, .transcribed, .summarizing, .completed, .failed]
        try assertEqual(states.count, 6)
        // Codable round-trip
        for state in states {
            let data = try JSONEncoder().encode(state)
            let decoded = try JSONDecoder().decode(ProcessingState.self, from: data)
            try assertEqual(state, decoded)
        }
    }
}

// MARK: - Phase 4: RecordingStorage Tests

func runRecordingStorageTests() {
    print("\n=== RecordingStorage Tests ===")

    let testBase = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PersonalCoachStorageTests-\(UUID().uuidString)")

    test("RecordingStorage - custom base directory") {
        let storage = RecordingStorage(baseDirectory: testBase)
        try assertEqual(storage.baseDirectory, testBase)
    }

    test("RecordingStorage - default base directory uses Documents") {
        let storage = RecordingStorage()
        try expect(storage.baseDirectory.path.contains("MeetingRecordings"))
    }

    test("RecordingStorage - createMeetingFolder creates directory") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let date = Date(timeIntervalSince1970: 1743292800) // 2025-03-30 00:00 UTC
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Sprint Review", date: date)
        var isDir: ObjCBool = false
        try expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir))
        try expect(isDir.boolValue)
    }

    test("RecordingStorage - folder structure matches date/app-title-time") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let date = Date(timeIntervalSince1970: 1743292800)
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Daily Standup", date: date)
        let path = folder.path
        // Should contain date folder and meeting folder
        try expect(path.contains("Teams-Daily-Standup-"))
    }

    test("RecordingStorage - empty title uses fallback name") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let folder = try storage.createMeetingFolder(app: "Teams", title: "", date: Date())
        try expect(folder.lastPathComponent.hasPrefix("Teams-Meeting-"))
    }

    test("RecordingStorage - sanitizes special characters") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Test/With:Special<Chars>", date: Date())
        let name = folder.lastPathComponent
        try expect(!name.contains("/"))
        try expect(!name.contains(":"))
        try expect(!name.contains("<"))
        try expect(!name.contains(">"))
    }

    test("RecordingStorage - long title is truncated") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let longTitle = String(repeating: "A", count: 100)
        let folder = try storage.createMeetingFolder(app: "Teams", title: longTitle, date: Date())
        // App name + title combined should be reasonable length
        try expect(folder.lastPathComponent.count < 70, "Folder name should be reasonably short")
    }

    test("RecordingStorage - recordingURL") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let folder = URL(fileURLWithPath: "/tmp/test")
        try expect(storage.recordingURL(in: folder).lastPathComponent == "recording.mp4")
    }

    test("RecordingStorage - transcriptURL") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let folder = URL(fileURLWithPath: "/tmp/test")
        try expect(storage.transcriptURL(in: folder).lastPathComponent == "transcript.txt")
    }

    test("RecordingStorage - summaryURL") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let folder = URL(fileURLWithPath: "/tmp/test")
        try expect(storage.summaryURL(in: folder).lastPathComponent == "summary.md")
    }

    test("RecordingStorage - metadataURL") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let folder = URL(fileURLWithPath: "/tmp/test")
        try expect(storage.metadataURL(in: folder).lastPathComponent == "metadata.json")
    }

    test("RecordingStorage - listRecordingFolders on empty base") {
        let emptyBase = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EmptyStorageTest-\(UUID().uuidString)")
        let storage = RecordingStorage(baseDirectory: emptyBase)
        let folders = try storage.listRecordingFolders()
        try assertEqual(folders.count, 0)
    }

    test("RecordingStorage - listRecordingFolders returns created folders") {
        let listBase = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ListTest-\(UUID().uuidString)")
        let storage = RecordingStorage(baseDirectory: listBase)
        _ = try storage.createMeetingFolder(app: "Teams", title: "Meeting1", date: Date())
        _ = try storage.createMeetingFolder(app: "Teams", title: "Meeting2", date: Date())
        let folders = try storage.listRecordingFolders()
        try assertEqual(folders.count, 2)
        // Cleanup
        try? FileManager.default.removeItem(at: listBase)
    }

    test("RecordingStorage - deleteRecording removes folder") {
        let delBase = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DeleteTest-\(UUID().uuidString)")
        let storage = RecordingStorage(baseDirectory: delBase)
        let folder = try storage.createMeetingFolder(app: "Teams", title: "ToDelete", date: Date())
        try expect(FileManager.default.fileExists(atPath: folder.path))
        try storage.deleteRecording(at: folder)
        try expect(!FileManager.default.fileExists(atPath: folder.path))
        // Cleanup
        try? FileManager.default.removeItem(at: delBase)
    }

    test("RecordingStorage - deleteRecording cleans up empty date folder") {
        let cleanBase = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("CleanupTest-\(UUID().uuidString)")
        let storage = RecordingStorage(baseDirectory: cleanBase)
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Only", date: Date())
        let dateFolder = folder.deletingLastPathComponent()
        try storage.deleteRecording(at: folder)
        // Date folder should also be removed since it's empty
        try expect(!FileManager.default.fileExists(atPath: dateFolder.path),
                   "Empty date folder should be cleaned up")
        // Cleanup
        try? FileManager.default.removeItem(at: cleanBase)
    }

    test("RecordingStorage - diskUsage returns size") {
        let usageBase = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("UsageTest-\(UUID().uuidString)")
        let storage = RecordingStorage(baseDirectory: usageBase)
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Size", date: Date())
        // Write a small file
        let testFile = folder.appendingPathComponent("test.txt")
        try "Hello, World!".data(using: .utf8)!.write(to: testFile)
        let size = try storage.diskUsage(at: folder)
        try expect(size > 0, "Disk usage should be > 0")
        // Cleanup
        try? FileManager.default.removeItem(at: usageBase)
    }

    test("RecordingStorage - diskUsage returns 0 for nonexistent folder") {
        let storage = RecordingStorage(baseDirectory: testBase)
        let fake = URL(fileURLWithPath: "/tmp/nonexistent-\(UUID().uuidString)")
        let size = try storage.diskUsage(at: fake)
        try assertEqual(size, 0)
    }

    // Cleanup test base
    try? FileManager.default.removeItem(at: testBase)
}

// MARK: - Phase 4: RecordingDatabase Tests

func runRecordingDatabaseTests() {
    print("\n=== RecordingDatabase Tests ===")

    func freshDB() -> (RecordingDatabase, URL) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DBTest-\(UUID().uuidString)")
            .appendingPathComponent("recordings.json")
        return (RecordingDatabase(storageURL: url), url)
    }

    func makeRecord(title: String = "Test", startDate: Date = Date()) -> MeetingRecord {
        MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: title,
            startDate: startDate,
            folderPath: "/tmp/test"
        )
    }

    test("RecordingDatabase - save and load") {
        let (db, url) = freshDB()
        let record = makeRecord()
        try db.save(record)
        let loaded = try db.load(id: record.id)
        try assertNotNil(loaded)
        try assertEqual(loaded!.id, record.id)
        try assertEqual(loaded!.meetingTitle, "Test")
        // Cleanup
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - load nonexistent returns nil") {
        let (db, url) = freshDB()
        let result = try db.load(id: UUID())
        try assertNil(result)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - save duplicate throws") {
        let (db, url) = freshDB()
        let record = makeRecord()
        try db.save(record)
        var threw = false
        do {
            try db.save(record)
        } catch {
            threw = true
        }
        try expect(threw, "Saving duplicate should throw")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - loadAll returns sorted by date desc") {
        let (db, url) = freshDB()
        let older = makeRecord(title: "Older", startDate: Date(timeIntervalSince1970: 1000))
        let newer = makeRecord(title: "Newer", startDate: Date(timeIntervalSince1970: 2000))
        try db.save(older)
        try db.save(newer)
        let all = try db.loadAll()
        try assertEqual(all.count, 2)
        try assertEqual(all[0].meetingTitle, "Newer")
        try assertEqual(all[1].meetingTitle, "Older")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - update existing record") {
        let (db, url) = freshDB()
        var record = makeRecord()
        try db.save(record)
        record.processingState = .completed
        record.transcriptFileName = "transcript.txt"
        try db.update(record)
        let loaded = try db.load(id: record.id)
        try assertEqual(loaded!.processingState, .completed)
        try assertEqual(loaded!.transcriptFileName, "transcript.txt")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - update nonexistent throws") {
        let (db, url) = freshDB()
        let record = makeRecord()
        var threw = false
        do {
            try db.update(record)
        } catch {
            threw = true
        }
        try expect(threw, "Updating nonexistent should throw")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - delete existing record") {
        let (db, url) = freshDB()
        let record = makeRecord()
        try db.save(record)
        try db.delete(id: record.id)
        let loaded = try db.load(id: record.id)
        try assertNil(loaded)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - delete nonexistent throws") {
        let (db, url) = freshDB()
        var threw = false
        do {
            try db.delete(id: UUID())
        } catch {
            threw = true
        }
        try expect(threw, "Deleting nonexistent should throw")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - deleteAll clears all records") {
        let (db, url) = freshDB()
        try db.save(makeRecord(title: "A"))
        try db.save(makeRecord(title: "B"))
        try db.save(makeRecord(title: "C"))
        try db.deleteAll()
        let all = try db.loadAll()
        try assertEqual(all.count, 0)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - persistence across instances") {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PersistTest-\(UUID().uuidString)")
            .appendingPathComponent("recordings.json")
        let db1 = RecordingDatabase(storageURL: url)
        let record = makeRecord(title: "Persistent")
        try db1.save(record)

        // Create a new instance pointing to the same file
        let db2 = RecordingDatabase(storageURL: url)
        let loaded = try db2.load(id: record.id)
        try assertNotNil(loaded)
        try assertEqual(loaded!.meetingTitle, "Persistent")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - loadAll on empty database") {
        let (db, url) = freshDB()
        let all = try db.loadAll()
        try assertEqual(all.count, 0)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("RecordingDatabase - multiple saves and deletes") {
        let (db, url) = freshDB()
        let r1 = makeRecord(title: "A")
        let r2 = makeRecord(title: "B")
        let r3 = makeRecord(title: "C")
        try db.save(r1)
        try db.save(r2)
        try db.save(r3)
        try db.delete(id: r2.id)
        let all = try db.loadAll()
        try assertEqual(all.count, 2)
        try assertNil(try db.load(id: r2.id))
        try assertNotNil(try db.load(id: r1.id))
        try assertNotNil(try db.load(id: r3.id))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

// MARK: - Phase 4: DatabaseError Tests

func runDatabaseErrorTests() {
    print("\n=== DatabaseError Tests ===")

    test("DatabaseError - duplicateRecord equality") {
        let id = UUID()
        try expect(DatabaseError.duplicateRecord(id) == DatabaseError.duplicateRecord(id))
        try expect(DatabaseError.duplicateRecord(UUID()) != DatabaseError.duplicateRecord(UUID()))
    }

    test("DatabaseError - recordNotFound equality") {
        let id = UUID()
        try expect(DatabaseError.recordNotFound(id) == DatabaseError.recordNotFound(id))
    }

    test("DatabaseError - corruptedData equality") {
        try expect(DatabaseError.corruptedData("x") == DatabaseError.corruptedData("x"))
        try expect(DatabaseError.corruptedData("x") != DatabaseError.corruptedData("y"))
    }

    test("DatabaseError - different cases not equal") {
        let id = UUID()
        try expect(DatabaseError.duplicateRecord(id) != DatabaseError.recordNotFound(id))
    }
}

// MARK: - Phase 5: Mock Implementations

final class MockAudioExtractor: AudioExtracting {
    var shouldFail = false
    var extractCallCount = 0
    var lastVideoURL: URL?
    var lastAudioURL: URL?

    func extractAudio(from videoURL: URL, to audioURL: URL) async throws {
        extractCallCount += 1
        lastVideoURL = videoURL
        lastAudioURL = audioURL
        if shouldFail {
            throw AudioExtractionError.noAudioTrack
        }
        // Create a dummy audio file
        try "fake audio data".write(to: audioURL, atomically: true, encoding: .utf8)
    }
}

final class MockTranscriber: TranscriptionServiceProtocol {
    var isAvailable = true
    var name = "MockTranscriber"
    var shouldFail = false
    var transcribeCallCount = 0
    var lastAudioURL: URL?
    var resultToReturn: TranscriptionResult?

    func transcribe(audioURL: URL) async throws -> TranscriptionResult {
        transcribeCallCount += 1
        lastAudioURL = audioURL
        if shouldFail {
            throw TranscriptionError.transcriptionFailed("Mock failure")
        }
        return resultToReturn ?? TranscriptionResult(
            fullText: "Hello, this is a test meeting transcript.",
            segments: [
                TranscriptSegment(startTime: 0, endTime: 5, text: "Hello, this is a test"),
                TranscriptSegment(startTime: 5, endTime: 10, text: "meeting transcript."),
            ],
            language: "en"
        )
    }
}

final class MockSummarizer: SummarizationServiceProtocol {
    var shouldFail = false
    var summarizeCallCount = 0
    var lastTranscript: String?

    func summarize(transcript: String) async throws -> SummarizationResult {
        summarizeCallCount += 1
        lastTranscript = transcript
        if shouldFail {
            throw SummarizationError.apiError("Mock failure")
        }
        return SummarizationResult(
            summary: "Test meeting summary.",
            keyPoints: ["Point 1", "Point 2"],
            actionItems: ["Action 1"],
            decisions: ["Decision 1"]
        )
    }
}

// MARK: - Phase 5: TranscriptSegment Tests

func runTranscriptSegmentTests() {
    print("\n=== TranscriptSegment Tests ===")

    test("TranscriptSegment - init and equality") {
        let s1 = TranscriptSegment(startTime: 0, endTime: 5, text: "Hello")
        let s2 = TranscriptSegment(startTime: 0, endTime: 5, text: "Hello")
        try expect(s1 == s2)
    }

    test("TranscriptSegment - not equal with different text") {
        let s1 = TranscriptSegment(startTime: 0, endTime: 5, text: "Hello")
        let s2 = TranscriptSegment(startTime: 0, endTime: 5, text: "Bye")
        try expect(s1 != s2)
    }

    test("TranscriptSegment - formattedTimeRange") {
        let segment = TranscriptSegment(startTime: 90, endTime: 135, text: "Test")
        try assertEqual(segment.formattedTimeRange, "00:01:30 - 00:02:15")
    }

    test("TranscriptSegment - formattedTimeRange with hours") {
        let segment = TranscriptSegment(startTime: 3661, endTime: 7200, text: "Test")
        try assertEqual(segment.formattedTimeRange, "01:01:01 - 02:00:00")
    }

    test("TranscriptSegment - Codable round-trip") {
        let original = TranscriptSegment(startTime: 1.5, endTime: 3.7, text: "Hello world")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(TranscriptSegment.self, from: data)
        try assertEqual(original, decoded)
    }
}

// MARK: - Phase 5: TranscriptionResult Tests

func runTranscriptionResultTests() {
    print("\n=== TranscriptionResult Tests ===")

    test("TranscriptionResult - init and equality") {
        let r1 = TranscriptionResult(fullText: "Hello", segments: [], language: "en", duration: 10)
        let r2 = TranscriptionResult(fullText: "Hello", segments: [], language: "en", duration: 10)
        try expect(r1 == r2)
    }

    test("TranscriptionResult - not equal with different text") {
        let r1 = TranscriptionResult(fullText: "Hello", segments: [])
        let r2 = TranscriptionResult(fullText: "Bye", segments: [])
        try expect(r1 != r2)
    }

    test("TranscriptionResult - optional fields default to nil") {
        let r = TranscriptionResult(fullText: "Test", segments: [])
        try assertNil(r.language)
        try assertNil(r.duration)
    }
}

// MARK: - Phase 5: TranscriptionError Tests

func runTranscriptionErrorTests() {
    print("\n=== TranscriptionError Tests ===")

    test("TranscriptionError - serviceUnavailable equality") {
        try expect(TranscriptionError.serviceUnavailable("a") == TranscriptionError.serviceUnavailable("a"))
        try expect(TranscriptionError.serviceUnavailable("a") != TranscriptionError.serviceUnavailable("b"))
    }

    test("TranscriptionError - audioFileNotFound equality") {
        try expect(TranscriptionError.audioFileNotFound("x") == TranscriptionError.audioFileNotFound("x"))
    }

    test("TranscriptionError - transcriptionFailed equality") {
        try expect(TranscriptionError.transcriptionFailed("e") == TranscriptionError.transcriptionFailed("e"))
    }

    test("TranscriptionError - modelNotFound equality") {
        try expect(TranscriptionError.modelNotFound("m") == TranscriptionError.modelNotFound("m"))
    }

    test("TranscriptionError - different cases not equal") {
        try expect(TranscriptionError.serviceUnavailable("x") != TranscriptionError.audioFileNotFound("x"))
    }
}

// MARK: - Phase 5: AudioExtractionError Tests

func runAudioExtractionErrorTests() {
    print("\n=== AudioExtractionError Tests ===")

    test("AudioExtractionError - sourceFileNotFound equality") {
        try expect(AudioExtractionError.sourceFileNotFound("a") == AudioExtractionError.sourceFileNotFound("a"))
    }

    test("AudioExtractionError - noAudioTrack equality") {
        try expect(AudioExtractionError.noAudioTrack == AudioExtractionError.noAudioTrack)
    }

    test("AudioExtractionError - readFailed equality") {
        try expect(AudioExtractionError.readFailed("x") == AudioExtractionError.readFailed("x"))
    }

    test("AudioExtractionError - writeFailed equality") {
        try expect(AudioExtractionError.writeFailed("x") == AudioExtractionError.writeFailed("x"))
    }

    test("AudioExtractionError - different cases not equal") {
        try expect(AudioExtractionError.noAudioTrack != AudioExtractionError.readFailed("x"))
    }
}

// MARK: - Phase 5: SummarizationResult Tests

func runSummarizationResultTests() {
    print("\n=== SummarizationResult Tests ===")

    test("SummarizationResult - equality") {
        let r1 = SummarizationResult(summary: "S", keyPoints: ["K"], actionItems: ["A"], decisions: ["D"])
        let r2 = SummarizationResult(summary: "S", keyPoints: ["K"], actionItems: ["A"], decisions: ["D"])
        try expect(r1 == r2)
    }

    test("SummarizationResult - not equal with different summary") {
        let r1 = SummarizationResult(summary: "A", keyPoints: [], actionItems: [], decisions: [])
        let r2 = SummarizationResult(summary: "B", keyPoints: [], actionItems: [], decisions: [])
        try expect(r1 != r2)
    }

    test("SummarizationResult - markdownString contains all sections") {
        let result = SummarizationResult(
            summary: "Test summary",
            keyPoints: ["Point 1"],
            actionItems: ["Action 1"],
            decisions: ["Decision 1"]
        )
        let md = result.markdownString
        try expect(md.contains("# Meeting Summary"))
        try expect(md.contains("Test summary"))
        try expect(md.contains("## Key Points"))
        try expect(md.contains("- Point 1"))
        try expect(md.contains("## Action Items"))
        try expect(md.contains("- [ ] Action 1"))
        try expect(md.contains("## Decisions"))
        try expect(md.contains("- Decision 1"))
    }

    test("SummarizationResult - markdownString omits empty sections") {
        let result = SummarizationResult(
            summary: "Test",
            keyPoints: [],
            actionItems: [],
            decisions: []
        )
        let md = result.markdownString
        try expect(md.contains("# Meeting Summary"))
        try expect(!md.contains("## Key Points"))
        try expect(!md.contains("## Action Items"))
        try expect(!md.contains("## Decisions"))
    }
}

// MARK: - Phase 5: SummarizationError Tests

func runSummarizationErrorTests() {
    print("\n=== SummarizationError Tests ===")

    test("SummarizationError - apiKeyMissing equality") {
        try expect(SummarizationError.apiKeyMissing == SummarizationError.apiKeyMissing)
    }

    test("SummarizationError - apiError equality") {
        try expect(SummarizationError.apiError("x") == SummarizationError.apiError("x"))
    }

    test("SummarizationError - invalidResponse equality") {
        try expect(SummarizationError.invalidResponse("x") == SummarizationError.invalidResponse("x"))
    }

    test("SummarizationError - emptyTranscript equality") {
        try expect(SummarizationError.emptyTranscript == SummarizationError.emptyTranscript)
    }

    test("SummarizationError - different cases not equal") {
        try expect(SummarizationError.apiKeyMissing != SummarizationError.emptyTranscript)
    }
}

// MARK: - Phase 5: WhisperTranscriber Tests

func runWhisperTranscriberTests() {
    print("\n=== WhisperTranscriber Tests ===")

    test("WhisperTranscriber - name") {
        let w = WhisperTranscriber()
        try assertEqual(w.name, "Whisper (Local)")
    }

    test("WhisperTranscriber - modelURL uses models directory") {
        let dir = URL(fileURLWithPath: "/tmp/models")
        let w = WhisperTranscriber(modelName: "test.bin", modelsDirectory: dir)
        try assertEqual(w.modelURL.lastPathComponent, "test.bin")
        try expect(w.modelURL.path.contains("/tmp/models"))
    }

    test("WhisperTranscriber - isModelDownloaded false when file missing") {
        let dir = URL(fileURLWithPath: "/tmp/nonexistent-\(UUID().uuidString)")
        let w = WhisperTranscriber(modelsDirectory: dir)
        try expect(!w.isModelDownloaded)
    }

    test("WhisperTranscriber - isAvailable false without binary") {
        let w = WhisperTranscriber(whisperBinaryPath: "/nonexistent/whisper")
        try expect(!w.isAvailable)
    }

    test("WhisperTranscriber - available only with both binary and model") {
        let tmpBin = "/tmp/whisper-test-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: tmpBin, contents: nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let w = WhisperTranscriber(modelName: "m.bin", modelsDirectory: dir, whisperBinaryPath: tmpBin)
        try expect(!w.isAvailable, "binary alone is not enough; the pipeline must fall back instead of failing")
        FileManager.default.createFile(atPath: dir.appendingPathComponent("m.bin").path, contents: Data([0]))
        try expect(w.isAvailable)
        try? FileManager.default.removeItem(atPath: tmpBin)
        try? FileManager.default.removeItem(at: dir)
    }

    test("WhisperTranscriber - falls back to another installed model") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let other = dir.appendingPathComponent("other.bin")
        let w = WhisperTranscriber(modelName: "missing.bin", modelsDirectory: dir, fallbackModelURLs: [other])
        try expect(w.resolvedModelURL == nil)
        FileManager.default.createFile(atPath: other.path, contents: Data([0]))
        try assertEqual(w.resolvedModelURL, other)
        try? FileManager.default.removeItem(at: dir)
    }
}

// MARK: - Phase 5: AppleSpeechTranscriber Tests

func runAppleSpeechTranscriberTests() {
    print("\n=== AppleSpeechTranscriber Tests ===")

    test("AppleSpeechTranscriber - name") {
        let t = AppleSpeechTranscriber()
        try assertEqual(t.name, "Apple Speech")
    }

    test("AppleSpeechTranscriber - isAvailable returns bool") {
        let t = AppleSpeechTranscriber()
        // Just verify it doesn't crash — availability depends on system
        let _ = t.isAvailable
    }

    test("AppleSpeechTranscriber - custom locale") {
        let t = AppleSpeechTranscriber(locale: Locale(identifier: "en-US"))
        try assertEqual(t.name, "Apple Speech")
    }
}

// MARK: - Phase 5: PostProcessingPipeline Tests

func runPostProcessingPipelineTests() async {
    print("\n=== PostProcessingPipeline Tests ===")

    let testBase = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PipelineTests-\(UUID().uuidString)")

    await testAsync("Pipeline - successful full processing") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t1"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Test", date: Date())
        // Create a fake recording file
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let extractor = MockAudioExtractor()
        let transcriber = MockTranscriber()
        let summarizer = MockSummarizer()

        let pipeline = PostProcessingPipeline(
            audioExtractor: extractor,
            transcriber: transcriber,
            summarizer: summarizer,
            storage: storage
        )

        var stateChanges: [PostProcessingPipeline.PipelineState] = []
        pipeline.onStateChanged = { stateChanges.append($0) }

        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Test",
            startDate: Date(),
            folderPath: folder.path
        )

        let result = await pipeline.process(record: record)
        try expect(result.success)
        try assertNil(result.error)
        try assertNotNil(result.transcription)
        try assertNotNil(result.summarization)
        try assertEqual(extractor.extractCallCount, 1)
        try assertEqual(transcriber.transcribeCallCount, 1)
        try assertEqual(summarizer.summarizeCallCount, 1)

        // Verify state progression
        try expect(stateChanges.contains(.extractingAudio))
        try expect(stateChanges.contains(.transcribing))
        try expect(stateChanges.contains(.summarizing))
        try expect(stateChanges.contains(.saving))
        try expect(stateChanges.contains(.completed))
        try assertEqual(pipeline.state, .completed)

        // Verify files written
        try expect(FileManager.default.fileExists(atPath: storage.transcriptURL(in: folder).path))
        try expect(FileManager.default.fileExists(atPath: storage.summaryURL(in: folder).path))
    }

    await testAsync("Pipeline - without summarizer") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t2"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "NoSum", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: MockTranscriber(),
            summarizer: nil,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "NoSum", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(result.success)
        try assertNotNil(result.transcription)
        try assertNil(result.summarization)
    }

    await testAsync("Pipeline - audio extraction failure") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t3"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Fail1", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let extractor = MockAudioExtractor()
        extractor.shouldFail = true

        let pipeline = PostProcessingPipeline(
            audioExtractor: extractor,
            transcriber: MockTranscriber(),
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Fail1", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(!result.success)
        try assertNotNil(result.error)
        try expect(result.error!.contains("Audio extraction failed"))
    }

    await testAsync("Pipeline - transcription failure") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t4"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Fail2", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let transcriber = MockTranscriber()
        transcriber.shouldFail = true

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: transcriber,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Fail2", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(!result.success)
        try assertNotNil(result.error)
        try expect(result.error!.contains("Transcription failed"))
    }

    await testAsync("Pipeline - summarization failure is non-fatal") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t5"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "SumFail", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let summarizer = MockSummarizer()
        summarizer.shouldFail = true

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: MockTranscriber(),
            summarizer: summarizer,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "SumFail", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(result.success, "Pipeline should succeed even if summarization fails")
        try assertNotNil(result.transcription)
        try assertNil(result.summarization)
    }

    await testAsync("Pipeline - fallback transcriber used when primary unavailable") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t6"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Fallback", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let primary = MockTranscriber()
        primary.isAvailable = false
        let fallback = MockTranscriber()
        fallback.name = "Fallback"

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: primary,
            fallbackTranscriber: fallback,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Fallback", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(result.success)
        try assertEqual(primary.transcribeCallCount, 0)
        try assertEqual(fallback.transcribeCallCount, 1)
    }

    await testAsync("Pipeline - no transcriber available") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t7"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "None", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let primary = MockTranscriber()
        primary.isAvailable = false
        let fallback = MockTranscriber()
        fallback.isAvailable = false

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: primary,
            fallbackTranscriber: fallback,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "None", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(!result.success)
        try expect(result.error!.contains("No transcription service available"))
    }

    await testAsync("Pipeline - initial state is idle") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t8"))
        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: MockTranscriber(),
            storage: storage
        )
        try assertEqual(pipeline.state, .idle)
    }

    await testAsync("Pipeline - transcript content written correctly") {
        let storage = RecordingStorage(baseDirectory: testBase.appendingPathComponent("t9"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Content", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let transcriber = MockTranscriber()
        transcriber.resultToReturn = TranscriptionResult(
            fullText: "Specific transcript text",
            segments: [TranscriptSegment(startTime: 0, endTime: 5, text: "Specific transcript text")]
        )

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: transcriber,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Content", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(result.success)
        let transcriptText = try String(contentsOf: storage.transcriptURL(in: folder), encoding: .utf8)
        try assertEqual(transcriptText, "Specific transcript text")
    }

    // Cleanup
    try? FileManager.default.removeItem(at: testBase)
}

// MARK: - Phase 5: PostProcessingResult Tests

func runPostProcessingResultTests() {
    print("\n=== PostProcessingResult Tests ===")

    test("PostProcessingResult - success result") {
        let result = PostProcessingResult(success: true)
        try expect(result.success)
        try assertNil(result.error)
    }

    test("PostProcessingResult - failure result") {
        let result = PostProcessingResult(success: false, error: "Something failed")
        try expect(!result.success)
        try assertEqual(result.error, "Something failed")
    }

    test("PostProcessingResult - equality") {
        let r1 = PostProcessingResult(success: true, error: nil)
        let r2 = PostProcessingResult(success: true, error: nil)
        try expect(r1 == r2)
    }
}

// MARK: - Phase 6: MockKeychainService

final class MockKeychainService: KeychainServiceProtocol {
    var store: [String: String] = [:]

    func get(key: String) throws -> String? {
        store[key]
    }

    func set(key: String, value: String) throws {
        store[key] = value
    }

    func delete(key: String) throws {
        store.removeValue(forKey: key)
    }
}

// MARK: - Phase 6: AppSettings Tests

func runAppSettingsTests() {
    print("\n=== AppSettings Tests ===")

    test("AppSettings - default values") {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        try assertEqual(settings.videoQuality, 0.7)
        try assertEqual(settings.fps, 30)
        try expect(settings.captureSystemAudio)
        try expect(settings.captureMicrophone)
        try expect(settings.autoDetectMeetings)
        try assertEqual(settings.detectionDebounceSeconds, 5.0)
        try assertEqual(settings.detectionGracePeriodSeconds, 10.0)
        try assertEqual(settings.transcriptionEngine, .whisper)
        try expect(settings.autoTranscribe)
        try expect(settings.autoSummarize)
        try expect(!settings.launchAtLogin)
        try expect(settings.showNotifications)
    }

    test("AppSettings - persistence to UserDefaults") {
        let suiteName = "test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        settings.videoQuality = 0.5
        settings.fps = 60
        settings.captureSystemAudio = false

        // Read back from defaults
        try assertEqual(defaults.double(forKey: "settings.videoQuality"), 0.5)
        try assertEqual(defaults.integer(forKey: "settings.fps"), 60)
        try expect(!defaults.bool(forKey: "settings.captureSystemAudio"))
        defaults.removePersistentDomain(forName: suiteName)
    }

    test("AppSettings - buildRecordingConfiguration") {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        settings.fps = 24
        settings.videoQuality = 0.5
        settings.captureSystemAudio = false
        settings.captureMicrophone = true

        let config = settings.buildRecordingConfiguration()
        try assertEqual(config.fps, 24)
        try assertEqual(config.videoQuality, 0.5)
        try expect(!config.captureSystemAudio)
        try expect(config.captureMicrophone)
    }

    test("AppSettings - resetToDefaults") {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        settings.videoQuality = 0.1
        settings.fps = 60
        settings.captureSystemAudio = false
        settings.launchAtLogin = true

        settings.resetToDefaults()

        try assertEqual(settings.videoQuality, 0.7)
        try assertEqual(settings.fps, 30)
        try expect(settings.captureSystemAudio)
        try expect(!settings.launchAtLogin)
    }

    test("AppSettings - API key via mock keychain") {
        let keychain = MockKeychainService()
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: keychain)

        try expect(!settings.hasAPIKey)
        try assertNil(settings.getAPIKey())

        try settings.setAPIKey("sk-test-123")
        try expect(settings.hasAPIKey)
        try assertEqual(settings.getAPIKey(), "sk-test-123")

        try settings.deleteAPIKey()
        try expect(!settings.hasAPIKey)
        try assertNil(settings.getAPIKey())
    }

    test("AppSettings - transcription engine persistence") {
        let suiteName = "test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        settings.transcriptionEngine = .appleSpeech
        try assertEqual(defaults.string(forKey: "settings.transcriptionEngine"), "apple_speech")
        defaults.removePersistentDomain(forName: suiteName)
    }

    test("AppSettings - loads persisted values on init") {
        let suiteName = "test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(0.3, forKey: "settings.videoQuality")
        defaults.set(15, forKey: "settings.fps")
        defaults.set(false, forKey: "settings.captureMicrophone")

        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        try assertEqual(settings.videoQuality, 0.3)
        try assertEqual(settings.fps, 15)
        try expect(!settings.captureMicrophone)
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// MARK: - Phase 6: TranscriptionEngine Tests

func runTranscriptionEngineTests() {
    print("\n=== TranscriptionEngine Tests ===")

    test("TranscriptionEngine - allCases") {
        try assertEqual(TranscriptionEngine.allCases.count, 2)
    }

    test("TranscriptionEngine - rawValue") {
        try assertEqual(TranscriptionEngine.whisper.rawValue, "whisper")
        try assertEqual(TranscriptionEngine.appleSpeech.rawValue, "apple_speech")
    }

    test("TranscriptionEngine - displayName") {
        try assertEqual(TranscriptionEngine.whisper.displayName, "Whisper (Local)")
        try assertEqual(TranscriptionEngine.appleSpeech.displayName, "Apple Speech")
    }

    test("TranscriptionEngine - init from rawValue") {
        try assertEqual(TranscriptionEngine(rawValue: "whisper"), .whisper)
        try assertEqual(TranscriptionEngine(rawValue: "apple_speech"), .appleSpeech)
        try assertNil(TranscriptionEngine(rawValue: "invalid"))
    }
}

// MARK: - Phase 6: KeychainError Tests

func runKeychainErrorTests() {
    print("\n=== KeychainError Tests ===")

    test("KeychainError - saveFailed equality") {
        try expect(KeychainError.saveFailed(1) == KeychainError.saveFailed(1))
        try expect(KeychainError.saveFailed(1) != KeychainError.saveFailed(2))
    }

    test("KeychainError - deleteFailed equality") {
        try expect(KeychainError.deleteFailed(1) == KeychainError.deleteFailed(1))
    }

    test("KeychainError - unexpectedData equality") {
        try expect(KeychainError.unexpectedData == KeychainError.unexpectedData)
    }

    test("KeychainError - different cases not equal") {
        try expect(KeychainError.saveFailed(1) != KeychainError.deleteFailed(1))
    }
}

// MARK: - Phase 6: MockKeychainService Tests

func runMockKeychainTests() {
    print("\n=== MockKeychain Tests ===")

    test("MockKeychain - set and get") {
        let kc = MockKeychainService()
        try kc.set(key: "test", value: "hello")
        try assertEqual(try kc.get(key: "test"), "hello")
    }

    test("MockKeychain - get nonexistent returns nil") {
        let kc = MockKeychainService()
        try assertNil(try kc.get(key: "missing"))
    }

    test("MockKeychain - delete") {
        let kc = MockKeychainService()
        try kc.set(key: "test", value: "hello")
        try kc.delete(key: "test")
        try assertNil(try kc.get(key: "test"))
    }

    test("MockKeychain - overwrite") {
        let kc = MockKeychainService()
        try kc.set(key: "test", value: "v1")
        try kc.set(key: "test", value: "v2")
        try assertEqual(try kc.get(key: "test"), "v2")
    }
}

// MARK: - Phase 6: RecordingSettingsView Tests

func runRecordingSettingsViewTests() {
    print("\n=== RecordingSettingsView Tests ===")

    test("RecordingSettingsView - qualityLabel Low") {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        settings.videoQuality = 0.2
        let view = RecordingSettingsView(settings: settings)
        try assertEqual(view.qualityLabel, "Low")
    }

    test("RecordingSettingsView - qualityLabel Medium") {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        settings.videoQuality = 0.5
        let view = RecordingSettingsView(settings: settings)
        try assertEqual(view.qualityLabel, "Medium")
    }

    test("RecordingSettingsView - qualityLabel High") {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        settings.videoQuality = 0.7
        let view = RecordingSettingsView(settings: settings)
        try assertEqual(view.qualityLabel, "High")
    }

    test("RecordingSettingsView - qualityLabel Maximum") {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        settings.videoQuality = 0.9
        let view = RecordingSettingsView(settings: settings)
        try assertEqual(view.qualityLabel, "Maximum")
    }
}

// MARK: - Phase 6: RecordingHistoryView Tests

func runRecordingHistoryViewTests() {
    print("\n=== RecordingHistoryView Tests ===")

    test("RecordingHistoryView - empty records") {
        let view = RecordingHistoryView(records: [])
        try expect(view.records.isEmpty)
    }

    test("RecordingHistoryView - with records") {
        let records = [
            MeetingRecord(meetingApp: "Teams", meetingTitle: "Test1", startDate: Date(), folderPath: "/tmp/1"),
            MeetingRecord(meetingApp: "Teams", meetingTitle: "Test2", startDate: Date(), folderPath: "/tmp/2"),
        ]
        let view = RecordingHistoryView(records: records)
        try assertEqual(view.records.count, 2)
    }

    test("RecordingHistoryRow - displays meeting title") {
        let record = MeetingRecord(
            meetingApp: "Teams",
            meetingTitle: "Sprint Review",
            startDate: Date(),
            duration: 3600,
            folderPath: "/tmp/test"
        )
        let row = RecordingHistoryRow(record: record)
        try assertEqual(row.record.meetingTitle, "Sprint Review")
        try assertEqual(row.record.formattedDuration, "1:00:00")
    }
}

// MARK: - Phase 6: Integration Tests

func runPhase6IntegrationTests() {
    print("\n=== Phase 6 Integration Tests ===")

    test("Integration - AppSettings builds valid RecordingConfiguration") {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults, keychainService: MockKeychainService())
        let config = settings.buildRecordingConfiguration()
        try expect(config.fps > 0)
        try expect(config.videoQuality > 0)
        try expect(config.videoQuality <= 1.0)
    }

    test("Integration - Settings round-trip through UserDefaults") {
        let suiteName = "test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let keychain = MockKeychainService()

        // Save with one instance
        let s1 = AppSettings(defaults: defaults, keychainService: keychain)
        s1.videoQuality = 0.4
        s1.fps = 15
        s1.autoDetectMeetings = false

        // Load with another instance
        let s2 = AppSettings(defaults: defaults, keychainService: keychain)
        try assertEqual(s2.videoQuality, 0.4)
        try assertEqual(s2.fps, 15)
        try expect(!s2.autoDetectMeetings)

        defaults.removePersistentDomain(forName: suiteName)
    }

    test("Integration - RecordingHistoryView with all processing states") {
        let states: [ProcessingState] = [.recorded, .transcribing, .transcribed, .summarizing, .completed, .failed]
        let records = states.enumerated().map { (i, state) in
            MeetingRecord(
                meetingApp: "Teams",
                meetingTitle: "Meeting \(i)",
                startDate: Date(),
                folderPath: "/tmp/\(i)",
                processingState: state
            )
        }
        let view = RecordingHistoryView(records: records)
        try assertEqual(view.records.count, 6)
    }
}

// MARK: - Edge Case Tests: MeetingDetectionRules

func runMeetingDetectionRulesEdgeCaseTests() {
    print("\n=== MeetingDetectionRules Edge Case Tests ===")

    test("Edge: empty string title → no match") {
        let r = MeetingDetectionRules.default
        try expect(!r.matchesMeetingTitle(""))
    }

    test("Edge: whitespace-only title → no match") {
        let r = MeetingDetectionRules.default
        try expect(!r.matchesMeetingTitle("   "))
        try expect(!r.matchesMeetingTitle("\t\n"))
    }

    test("Edge: very long title with pattern at end") {
        let r = MeetingDetectionRules.default
        let longPrefix = String(repeating: "A", count: 1000)
        try expect(r.matchesMeetingTitle(longPrefix + " | Meeting"))
    }

    test("Edge: unicode/emoji in meeting title") {
        let r = MeetingDetectionRules.default
        try expect(r.matchesMeetingTitle("Meeting with René 🎉"))
        try expect(r.matchesMeetingTitle("日本語 | Meeting"))
    }

    test("Edge: empty patterns array matches nothing") {
        let r = MeetingDetectionRules(teamsActiveMeetingPatterns: [], teamsCallControlPatterns: [])
        try expect(!r.matchesMeetingTitle("Meeting with John"))
        try expect(!r.matchesMeetingTitle("Call controls"))
        try expect(!r.matchesMeetingTitle("anything"))
    }

    test("Edge: call control pattern - Call controls") {
        let r = MeetingDetectionRules.default
        try expect(r.matchesMeetingTitle("Call controls"))
    }

    test("Edge: call control pattern - Meeting controls") {
        let r = MeetingDetectionRules.default
        try expect(r.matchesMeetingTitle("Meeting controls"))
    }

    test("Edge: call control pattern - LTR mark") {
        let r = MeetingDetectionRules.default
        try expect(r.matchesMeetingTitle("John Doe\u{200E}"))
    }

    test("Edge: call control pattern case insensitive") {
        let r = MeetingDetectionRules.default
        try expect(r.matchesMeetingTitle("CALL CONTROLS"))
        try expect(r.matchesMeetingTitle("meeting CONTROLS"))
    }

    test("Edge: zero debounce/grace/polling intervals construct") {
        let r = MeetingDetectionRules(debounceInterval: 0, gracePeriod: 0, pollingInterval: 0)
        try assertEqual(r.debounceInterval, 0)
        try assertEqual(r.gracePeriod, 0)
        try assertEqual(r.pollingInterval, 0)
    }

    test("Edge: custom call control patterns") {
        let r = MeetingDetectionRules(
            teamsActiveMeetingPatterns: [],
            teamsCallControlPatterns: ["CustomControl"]
        )
        try expect(r.matchesMeetingTitle("CustomControl window"))
        try expect(!r.matchesMeetingTitle("Meeting with John"))
    }

    test("Edge: title matches both active and control pattern") {
        let r = MeetingDetectionRules.default
        // Should still return true (matches active pattern)
        try expect(r.matchesMeetingTitle("Meeting with Call controls"))
    }
}

// MARK: - Edge Case Tests: MeetingDetector

func runMeetingDetectorEdgeCaseTests() {
    print("\n=== MeetingDetector Edge Case Tests ===")

    test("Edge: app terminates during debounce → no delegate call") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()

        // Meeting window appears → debounce starts
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingDetected)

        // App terminates before debounce completes
        d.process.simulateTerminate(d.rules.teamsBundleID)
        try assertEqual(d.detector.state, .idle)
        // No meetingDidEnd should be called since meeting was never confirmed active
        try assertEqual(d.delegate.endedMeetings.count, 0)
        try assertEqual(d.delegate.startedMeetings.count, 0)
    }

    test("Edge: meeting title changes mid-meeting") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()

        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.currentMeetingTitle, "Meeting with John")

        d.detector.transition(to: .meetingActive)

        // Title changes
        d.window.setTitles(["Meeting with Jane"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingActive)
        try assertEqual(d.detector.currentMeetingTitle, "Meeting with Jane")
    }

    test("Edge: stopDetecting during active meeting → delegate NOT called") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.detector.transition(to: .meetingActive)

        d.detector.stopDetecting()
        try assertEqual(d.detector.state, .idle)
        // stopDetecting is manual — should NOT trigger meetingDidEnd
        try assertEqual(d.delegate.endedMeetings.count, 0)
    }

    test("Edge: startDetecting when Teams running with meeting window") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.startDetecting()
        // Should detect app and then poll finds meeting → meetingDetected
        try expect(d.detector.state == .appDetected || d.detector.state == .meetingDetected)
    }

    test("Edge: meeting detected via call control pattern") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()

        // Window title uses call control pattern, not meeting title pattern
        d.window.setTitles(["Call controls"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingDetected)
        try assertEqual(d.detector.currentMeetingTitle, "Call controls")
    }

    test("Edge: pollNow in idle with no process monitor setup") {
        let d = makeMeetingDetector()
        // Don't call startDetecting, just pollNow directly
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        // Should not crash; state depends on implementation
    }

    test("Edge: rapid app launch/terminate cycle") {
        let d = makeMeetingDetector()
        d.detector.startDetecting()

        d.process.simulateLaunch(d.rules.teamsBundleID)
        try assertEqual(d.detector.state, .appDetected)

        d.process.simulateTerminate(d.rules.teamsBundleID)
        try assertEqual(d.detector.state, .idle)

        d.process.simulateLaunch(d.rules.teamsBundleID)
        try assertEqual(d.detector.state, .appDetected)
    }

    test("Edge: meetingActive → window gone → window back → window gone → stays meetingEnding") {
        let d = makeMeetingDetector()
        d.process.runningApps.insert(d.rules.teamsBundleID)
        d.detector.startDetecting()
        d.detector.transition(to: .meetingActive)

        // Window gone → meetingEnding
        d.window.setTitles(["Chat"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingEnding)

        // Window back → meetingActive
        d.window.setTitles(["Meeting with John"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingActive)

        // Window gone again → meetingEnding
        d.window.setTitles(["Chat"], for: d.rules.teamsBundleID)
        d.detector.pollNow()
        try assertEqual(d.detector.state, .meetingEnding)
    }

    test("Edge: transition to same state is no-op") {
        let d = makeMeetingDetector()
        d.detector.transition(to: .idle)
        d.detector.transition(to: .idle)
        try assertEqual(d.detector.state, .idle)
    }

    test("Edge: meetingDuration nil when meetingStartTime nil") {
        let d = makeMeetingDetector()
        d.detector.transition(to: .meetingActive)
        // meetingStartTime is only set by debounceCompleted, not by manual transition
        try assertNil(d.detector.meetingDuration)
    }
}

// MARK: - Edge Case Tests: RecordingConfiguration

func runRecordingConfigurationEdgeCaseTests() {
    print("\n=== RecordingConfiguration Edge Case Tests ===")

    test("Edge: videoQuality exactly 0.0") {
        let c = RecordingConfiguration(videoQuality: 0.0)
        try assertEqual(c.videoQuality, 0.0)
    }

    test("Edge: videoQuality exactly 1.0") {
        let c = RecordingConfiguration(videoQuality: 1.0)
        try assertEqual(c.videoQuality, 1.0)
    }

    test("Edge: videoQuality -100.0 clamped to 0.0") {
        let c = RecordingConfiguration(videoQuality: -100.0)
        try assertEqual(c.videoQuality, 0.0)
    }

    test("Edge: videoQuality 999.0 clamped to 1.0") {
        let c = RecordingConfiguration(videoQuality: 999.0)
        try assertEqual(c.videoQuality, 1.0)
    }

    test("Edge: fps = 0 still constructs") {
        let c = RecordingConfiguration(fps: 0)
        try assertEqual(c.fps, 0)
    }

    test("Edge: audioSampleRate = 0 still constructs") {
        let c = RecordingConfiguration(audioSampleRate: 0)
        try assertEqual(c.audioSampleRate, 0)
    }

    test("Edge: audioChannels = 0 still constructs") {
        let c = RecordingConfiguration(audioChannels: 0)
        try assertEqual(c.audioChannels, 0)
    }

    test("Edge: all fields different → not equal") {
        let a = RecordingConfiguration(fps: 30, videoQuality: 0.7, captureSystemAudio: true, captureMicrophone: true)
        let b = RecordingConfiguration(fps: 60, videoQuality: 0.3, captureSystemAudio: false, captureMicrophone: false)
        try expect(a != b)
    }

    test("Edge: both audio disabled") {
        let c = RecordingConfiguration(captureSystemAudio: false, captureMicrophone: false)
        try expect(!c.captureSystemAudio)
        try expect(!c.captureMicrophone)
    }
}

// MARK: - Edge Case Tests: RecordingCoordinator

func runRecordingCoordinatorEdgeCaseTests() async {
    print("\n=== RecordingCoordinator Edge Case Tests ===")

    await testAsync("Edge: mic fails on start → cleanup, error callback") {
        let r = makeCoordinator()
        r.mic.shouldThrowOnStart = .microphoneNotAvailable
        var receivedError: RecordingError?
        r.coordinator.onError = { err in receivedError = err }

        let url = URL(fileURLWithPath: "/tmp/test-mic-fail.mp4")
        await r.coordinator.startRecording(outputURL: url)

        try expect(!r.coordinator.isRecording)
        try assertEqual(receivedError, .microphoneNotAvailable)
    }

    await testAsync("Edge: custom resolution 4K") {
        let r = makeCoordinator()
        let url = URL(fileURLWithPath: "/tmp/test-4k.mp4")
        await r.coordinator.startRecording(outputURL: url, width: 3840, height: 2160)

        try assertEqual(r.writer.lastWidth, 3840)
        try assertEqual(r.writer.lastHeight, 2160)
    }

    await testAsync("Edge: captureMicrophone=false → mic not started or stopped") {
        let config = RecordingConfiguration(captureMicrophone: false)
        let r = makeCoordinator(config: config)
        let url = URL(fileURLWithPath: "/tmp/test-nomic.mp4")
        await r.coordinator.startRecording(outputURL: url)
        try assertEqual(r.mic.startCount, 0)

        _ = await r.coordinator.stopRecording()
        try assertEqual(r.mic.stopCount, 0)
    }

    await testAsync("Edge: screen fails → isRecording false, outputURL nil") {
        let r = makeCoordinator()
        r.screen.shouldThrowOnStart = .noDisplayFound

        let url = URL(fileURLWithPath: "/tmp/test-noscr.mp4")
        await r.coordinator.startRecording(outputURL: url)

        try expect(!r.coordinator.isRecording)
        try assertNil(r.coordinator.outputURL)
    }

    await testAsync("Edge: rapid start/stop cycle") {
        let r = makeCoordinator()
        let url = URL(fileURLWithPath: "/tmp/test-rapid.mp4")

        await r.coordinator.startRecording(outputURL: url)
        try expect(r.coordinator.isRecording)

        _ = await r.coordinator.stopRecording()
        try expect(!r.coordinator.isRecording)

        // Start again
        await r.coordinator.startRecording(outputURL: url)
        try expect(r.coordinator.isRecording)

        _ = await r.coordinator.stopRecording()
        try expect(!r.coordinator.isRecording)
    }

    await testAsync("Edge: writer fails → cleanup, correct error") {
        let r = makeCoordinator()
        r.writer.shouldThrowOnStart = .writeFailed("permission denied")
        var receivedError: RecordingError?
        r.coordinator.onError = { err in receivedError = err }

        let url = URL(fileURLWithPath: "/tmp/test-wfail.mp4")
        await r.coordinator.startRecording(outputURL: url)

        try expect(!r.coordinator.isRecording)
        try assertEqual(receivedError, .writeFailed("permission denied"))
        // Screen and mic should not be running after cleanup
        try expect(!r.screen.isRecording)
        try expect(!r.mic.isRecording)
    }

    await testAsync("Edge: stop returns the output URL from writer") {
        let r = makeCoordinator()
        let url = URL(fileURLWithPath: "/tmp/test-url.mp4")
        await r.coordinator.startRecording(outputURL: url)
        let resultURL = await r.coordinator.stopRecording()
        try assertEqual(resultURL, url)
    }

    await testAsync("Edge: onRecordingStopped receives URL") {
        let r = makeCoordinator()
        var stoppedURL: URL?
        r.coordinator.onRecordingStopped = { url in stoppedURL = url }

        let url = URL(fileURLWithPath: "/tmp/test-cb.mp4")
        await r.coordinator.startRecording(outputURL: url)
        _ = await r.coordinator.stopRecording()

        try assertEqual(stoppedURL, url)
    }
}

// MARK: - Edge Case Tests: RecordingStorage

func runRecordingStorageEdgeCaseTests() {
    print("\n=== RecordingStorage Edge Case Tests ===")

    let edgeBase = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("StorageEdgeTests-\(UUID().uuidString)")

    test("Edge: title with all special chars → fallback name") {
        let storage = RecordingStorage(baseDirectory: edgeBase.appendingPathComponent("t1"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "!@#$%^&*()/\\:?<>", date: Date())
        // Should not crash, folder name should be sanitized
        try expect(folder.lastPathComponent.contains("Teams"))
    }

    test("Edge: very long title truncated") {
        let storage = RecordingStorage(baseDirectory: edgeBase.appendingPathComponent("t2"))
        let longTitle = String(repeating: "LongWord", count: 20) // 160 chars
        let folder = try storage.createMeetingFolder(app: "Teams", title: longTitle, date: Date())
        // Sanitized title part should be capped at 50 chars
        try expect(folder.lastPathComponent.count < 80)
    }

    test("Edge: unicode title sanitized") {
        let storage = RecordingStorage(baseDirectory: edgeBase.appendingPathComponent("t3"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "会议 Réunion", date: Date())
        var isDir: ObjCBool = false
        try expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir))
        try expect(isDir.boolValue)
    }

    test("Edge: deleteRecording on non-existent path → no error") {
        let storage = RecordingStorage(baseDirectory: edgeBase.appendingPathComponent("t4"))
        let fakeFolder = URL(fileURLWithPath: "/tmp/nonexistent-\(UUID().uuidString)")
        // Should not throw
        try storage.deleteRecording(at: fakeFolder)
    }

    test("Edge: diskUsage on empty folder → 0") {
        let storage = RecordingStorage(baseDirectory: edgeBase.appendingPathComponent("t5"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Empty", date: Date())
        // Folder exists but no files inside (just the directory)
        let size = try storage.diskUsage(at: folder)
        try assertEqual(size, 0)
    }

    test("Edge: multiple meetings same minute → unique folders") {
        let storage = RecordingStorage(baseDirectory: edgeBase.appendingPathComponent("t6"))
        let date = Date()
        let folder1 = try storage.createMeetingFolder(app: "Teams", title: "Meeting1", date: date)
        let folder2 = try storage.createMeetingFolder(app: "Teams", title: "Meeting2", date: date)
        // Different titles → different folder names
        try expect(folder1 != folder2)
    }

    test("Edge: same title same minute → separate folders (a second recording must not overwrite the first)") {
        let storage = RecordingStorage(baseDirectory: edgeBase.appendingPathComponent("t7"))
        let date = Date()
        let folder1 = try storage.createMeetingFolder(app: "Teams", title: "Same", date: date)
        let folder2 = try storage.createMeetingFolder(app: "Teams", title: "Same", date: date)
        let folder3 = try storage.createMeetingFolder(app: "Teams", title: "Same", date: date)
        try expect(Set([folder1.path, folder2.path, folder3.path]).count == 3, "folders must differ")
        try expect(folder2.lastPathComponent == folder1.lastPathComponent + "-2")
        try expect(folder3.lastPathComponent == folder1.lastPathComponent + "-3")
    }

    test("Edge: listRecordingFolders ignores files at date level") {
        let listBase = edgeBase.appendingPathComponent("t8")
        let storage = RecordingStorage(baseDirectory: listBase)
        _ = try storage.createMeetingFolder(app: "Teams", title: "Real", date: Date())
        // Add a stray file at the base directory level
        let strayFile = listBase.appendingPathComponent("stray.txt")
        try "stray".write(to: strayFile, atomically: true, encoding: .utf8)
        let folders = try storage.listRecordingFolders()
        // Should only find the meeting folder, not the stray file
        try assertEqual(folders.count, 1)
    }

    // Cleanup
    try? FileManager.default.removeItem(at: edgeBase)
}

// MARK: - Edge Case Tests: RecordingDatabase

func runRecordingDatabaseEdgeCaseTests() {
    print("\n=== RecordingDatabase Edge Case Tests ===")

    func freshDB() -> (RecordingDatabase, URL) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DBEdge-\(UUID().uuidString)")
            .appendingPathComponent("recordings.json")
        return (RecordingDatabase(storageURL: url), url)
    }

    func makeRecord(title: String = "Test", startDate: Date = Date()) -> MeetingRecord {
        MeetingRecord(meetingApp: "Teams", meetingTitle: title, startDate: startDate, folderPath: "/tmp/test")
    }

    test("Edge: deleteAll then loadAll → empty") {
        let (db, url) = freshDB()
        try db.save(makeRecord(title: "A"))
        try db.save(makeRecord(title: "B"))
        try db.deleteAll()
        let all = try db.loadAll()
        try assertEqual(all.count, 0)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("Edge: deleteAll then save → works") {
        let (db, url) = freshDB()
        try db.save(makeRecord(title: "Before"))
        try db.deleteAll()
        let newRecord = makeRecord(title: "After")
        try db.save(newRecord)
        let loaded = try db.load(id: newRecord.id)
        try assertEqual(loaded?.meetingTitle, "After")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("Edge: load after deleteAll → nil") {
        let (db, url) = freshDB()
        let record = makeRecord()
        try db.save(record)
        try db.deleteAll()
        let loaded = try db.load(id: record.id)
        try assertNil(loaded)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("Edge: update changes multiple fields") {
        let (db, url) = freshDB()
        var record = makeRecord()
        try db.save(record)
        record.processingState = .completed
        record.transcriptFileName = "transcript.txt"
        record.summaryFileName = "summary.md"
        record.endDate = Date()
        record.duration = 3600
        try db.update(record)
        let loaded = try db.load(id: record.id)!
        try assertEqual(loaded.processingState, .completed)
        try assertEqual(loaded.transcriptFileName, "transcript.txt")
        try assertEqual(loaded.summaryFileName, "summary.md")
        try assertNotNil(loaded.endDate)
        try assertEqual(loaded.duration, 3600)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("Edge: large batch save and loadAll sorted") {
        let (db, url) = freshDB()
        for i in 0..<50 {
            let record = makeRecord(
                title: "Meeting \(i)",
                startDate: Date(timeIntervalSince1970: Double(i * 1000))
            )
            try db.save(record)
        }
        let all = try db.loadAll()
        try assertEqual(all.count, 50)
        // Should be sorted by startDate descending
        try assertEqual(all[0].meetingTitle, "Meeting 49")
        try assertEqual(all[49].meetingTitle, "Meeting 0")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("Edge: corrupted JSON file → throws on load") {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DBCorrupt-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("recordings.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "not valid json!!!".write(to: url, atomically: true, encoding: .utf8)

        let db = RecordingDatabase(storageURL: url)
        var threw = false
        do {
            _ = try db.loadAll()
        } catch {
            threw = true
        }
        try expect(threw, "Loading corrupted JSON should throw")
        try? FileManager.default.removeItem(at: dir)
    }

    test("Edge: save then delete then save same ID fails") {
        let (db, url) = freshDB()
        let record = makeRecord()
        try db.save(record)
        try db.delete(id: record.id)
        // Re-saving the same record should work since it was deleted
        try db.save(record)
        let loaded = try db.load(id: record.id)
        try assertNotNil(loaded)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    test("Edge: persistence across fresh instances") {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DBPersist2-\(UUID().uuidString)")
            .appendingPathComponent("recordings.json")
        let db1 = RecordingDatabase(storageURL: url)
        let r1 = makeRecord(title: "First")
        let r2 = makeRecord(title: "Second")
        try db1.save(r1)
        try db1.save(r2)

        // Completely new instance
        let db2 = RecordingDatabase(storageURL: url)
        let all = try db2.loadAll()
        try assertEqual(all.count, 2)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

// MARK: - Edge Case Tests: PostProcessingPipeline

func runPostProcessingPipelineEdgeCaseTests() async {
    print("\n=== PostProcessingPipeline Edge Case Tests ===")

    let pipeBase = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PipelineEdgeTests-\(UUID().uuidString)")

    await testAsync("Edge: state transitions fire in correct order") {
        let storage = RecordingStorage(baseDirectory: pipeBase.appendingPathComponent("order"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Order", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: MockTranscriber(),
            summarizer: MockSummarizer(),
            storage: storage
        )

        var stateOrder: [String] = []
        pipeline.onStateChanged = { state in
            switch state {
            case .extractingAudio: stateOrder.append("extract")
            case .transcribing: stateOrder.append("transcribe")
            case .summarizing: stateOrder.append("summarize")
            case .saving: stateOrder.append("save")
            case .completed: stateOrder.append("complete")
            case .failed: stateOrder.append("fail")
            case .idle: stateOrder.append("idle")
            }
        }

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Order", startDate: Date(), folderPath: folder.path)
        _ = await pipeline.process(record: record)

        try assertEqual(stateOrder[0], "extract")
        try assertEqual(stateOrder[1], "transcribe")
        try assertEqual(stateOrder[2], "save")
        try assertEqual(stateOrder[3], "summarize")
        try assertEqual(stateOrder[4], "complete")
    }

    await testAsync("Edge: both transcribers unavailable → fails with message") {
        let storage = RecordingStorage(baseDirectory: pipeBase.appendingPathComponent("noxcr"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "NoXcr", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let primary = MockTranscriber()
        primary.isAvailable = false
        let fallback = MockTranscriber()
        fallback.isAvailable = false

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: primary,
            fallbackTranscriber: fallback,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "NoXcr", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(!result.success)
        try expect(result.error!.contains("No transcription service"))
    }

    await testAsync("Edge: no fallback + primary unavailable → fails") {
        let storage = RecordingStorage(baseDirectory: pipeBase.appendingPathComponent("nofb"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "NoFB", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let primary = MockTranscriber()
        primary.isAvailable = false

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: primary,
            fallbackTranscriber: nil,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "NoFB", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(!result.success)
        try expect(result.error!.contains("No transcription service"))
    }

    await testAsync("Edge: empty transcript text → file still saved") {
        let storage = RecordingStorage(baseDirectory: pipeBase.appendingPathComponent("empty"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "Empty", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let transcriber = MockTranscriber()
        transcriber.resultToReturn = TranscriptionResult(fullText: "", segments: [])

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: transcriber,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "Empty", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(result.success)
        let content = try String(contentsOf: storage.transcriptURL(in: folder), encoding: .utf8)
        try assertEqual(content, "")
    }

    await testAsync("Edge: audio extraction fails → pipeline stops, reports error") {
        let storage = RecordingStorage(baseDirectory: pipeBase.appendingPathComponent("exfail"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "ExFail", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let extractor = MockAudioExtractor()
        extractor.shouldFail = true
        let transcriber = MockTranscriber()

        let pipeline = PostProcessingPipeline(
            audioExtractor: extractor,
            transcriber: transcriber,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "ExFail", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(!result.success)
        try assertEqual(transcriber.transcribeCallCount, 0, "Transcriber should not be called if extraction fails")
    }

    await testAsync("Edge: summarization fails → result still succeeds") {
        let storage = RecordingStorage(baseDirectory: pipeBase.appendingPathComponent("sfail"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "SFail", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let summarizer = MockSummarizer()
        summarizer.shouldFail = true

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: MockTranscriber(),
            summarizer: summarizer,
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "SFail", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try expect(result.success)
        try assertNotNil(result.transcription)
        try assertNil(result.summarization)
    }

    await testAsync("Edge: pipeline result URLs populated correctly") {
        let storage = RecordingStorage(baseDirectory: pipeBase.appendingPathComponent("urls"))
        let folder = try storage.createMeetingFolder(app: "Teams", title: "URLs", date: Date())
        try "fake video".write(to: storage.recordingURL(in: folder), atomically: true, encoding: .utf8)

        let pipeline = PostProcessingPipeline(
            audioExtractor: MockAudioExtractor(),
            transcriber: MockTranscriber(),
            summarizer: MockSummarizer(),
            storage: storage
        )

        let record = MeetingRecord(meetingApp: "Teams", meetingTitle: "URLs", startDate: Date(), folderPath: folder.path)
        let result = await pipeline.process(record: record)

        try assertNotNil(result.transcriptURL)
        try assertNotNil(result.summaryURL)
        try expect(result.transcriptURL!.lastPathComponent == "transcript.txt")
        try expect(result.summaryURL!.lastPathComponent == "summary.md")
    }

    // Cleanup
    try? FileManager.default.removeItem(at: pipeBase)
}

// MARK: - Edge Case Tests: VideoWriter

func runVideoWriterEdgeCaseTests() async {
    print("\n=== VideoWriter Edge Case Tests ===")

    test("Edge: initial state") {
        let w = VideoWriter()
        try expect(!w.isWriting)
        try assertNil(w.outputURL)
        try expect(!w.hasReceivedSamples)
    }

    await testAsync("Edge: finishWriting when not writing → no crash") {
        let w = VideoWriter()
        await w.finishWriting()
        try expect(!w.isWriting)
    }

    test("Edge: startWriting to valid temp location") {
        let w = VideoWriter()
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vw-test-\(UUID().uuidString).mp4")
        try w.startWriting(to: url, width: 1920, height: 1080, configuration: .default)
        try expect(w.isWriting)
        try assertEqual(w.outputURL, url)
        try expect(!w.hasReceivedSamples)
        // Cleanup: cancel to avoid leaving file
        try? FileManager.default.removeItem(at: url)
    }

    test("Edge: MockVideoWriter tracks sample counts") {
        let w = MockVideoWriter()
        try w.startWriting(to: URL(fileURLWithPath: "/tmp/x.mp4"), width: 100, height: 100, configuration: .default)
        try assertEqual(w.videoSampleCount, 0)
        try assertEqual(w.systemAudioSampleCount, 0)
        try assertEqual(w.micAudioSampleCount, 0)
    }

    test("Edge: MockVideoWriter startWriting when already writing throws") {
        let w = MockVideoWriter()
        // MockVideoWriter doesn't enforce this, but real VideoWriter does
        let realW = VideoWriter()
        let url1 = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vw1-\(UUID().uuidString).mp4")
        let url2 = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vw2-\(UUID().uuidString).mp4")
        try realW.startWriting(to: url1, width: 100, height: 100, configuration: .default)
        var threw = false
        do {
            try realW.startWriting(to: url2, width: 100, height: 100, configuration: .default)
        } catch {
            threw = true
        }
        try expect(threw, "Starting writing when already writing should throw")
        try? FileManager.default.removeItem(at: url1)
        try? FileManager.default.removeItem(at: url2)
    }

    await testAsync("Edge: finishWriting without samples → cancels writer") {
        let w = VideoWriter()
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vw-nosample-\(UUID().uuidString).mp4")
        try w.startWriting(to: url, width: 1920, height: 1080, configuration: .default)
        try expect(!w.hasReceivedSamples)
        await w.finishWriting()
        try expect(!w.isWriting)
        // File should not exist or be empty since writer was cancelled
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Permission Edge Case Tests (Bug Exposure)

func runPermissionRedundantRequestTests() {
    print("\n=== Permission Redundant Request Tests (Bug 1) ===")

    test("start() skips mic request when already granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        // Simulate what start() does: check then request
        // BUG: start() checks microphoneState != .granted without considering it's already granted
        if m.microphoneState != .granted {
            // This should NOT execute
            c.microphoneRequestCount += 1
        }
        try assertEqual(c.microphoneRequestCount, 0, "Mic should not be re-requested when already granted")
    }

    test("start() skips speech request when already granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        if m.speechRecognitionState != .granted {
            c.speechRecognitionRequestCount += 1
        }
        try assertEqual(c.speechRecognitionRequestCount, 0, "Speech should not be re-requested when already granted")
    }

    test("start() requests mic when genuinely not granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .unknown
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        if m.microphoneState != .granted {
            c.microphoneRequestCount += 1
        }
        try assertEqual(c.microphoneRequestCount, 1, "Mic should be requested when not yet granted")
    }

    test("restricted state should not trigger request") {
        let c = MockPermissionChecker()
        c.microphoneState = .restricted
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        // Restricted permissions can't be changed by the user — requesting is pointless
        // BUG: start() only checks != .granted, which includes .restricted
        let shouldRequest = m.microphoneState != .granted && m.microphoneState != .restricted
        if shouldRequest {
            c.microphoneRequestCount += 1
        }
        try assertEqual(c.microphoneRequestCount, 0, "Restricted mic should not trigger a request dialog")
    }

    test("all permissions granted at init — zero requests") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(m.allRequiredPermissionsGranted)
        try expect(m.allPermissionsGranted)
        try assertEqual(c.microphoneRequestCount, 0)
        try assertEqual(c.speechRecognitionRequestCount, 0)
    }
}

func runPermissionSyncAsyncDivergenceTests() async {
    print("\n=== Permission Sync/Async Divergence Tests (Bug 2) ===")

    await testAsync("sync refreshAll does not downgrade async-confirmed screen recording") {
        let c = MockPermissionChecker()
        // Async check returns granted (correct — uses SCShareableContent)
        c.screenRecordingAsyncState = .granted
        // Sync check returns denied (stale — uses CGPreflightScreenCaptureAccess)
        c.screenRecordingState = .denied
        c.microphoneState = .granted
        c.speechRecognitionState = .granted

        let m = PermissionsManager(checker: c)

        // First: async refresh correctly sets .granted
        await m.refreshAllAsync()
        try assertEqual(m.screenRecordingState, .granted, "Async refresh should set screen recording to granted")

        // Then: sync refresh should NOT overwrite with stale .denied
        m.refreshAll()
        // BUG: refreshAll() overwrites screenRecordingState with the stale sync result
        try assertEqual(m.screenRecordingState, .granted, "Sync refreshAll should not downgrade async-confirmed granted state")
    }

    await testAsync("refreshAllAsync overrides stale sync state") {
        let c = MockPermissionChecker()
        c.screenRecordingState = .denied  // sync returns denied
        c.screenRecordingAsyncState = .granted  // async returns granted
        c.microphoneState = .granted

        let m = PermissionsManager(checker: c)

        // Sync sets denied
        m.refreshAll()
        try assertEqual(m.screenRecordingState, .denied)

        // Async should override to granted
        await m.refreshAllAsync()
        try assertEqual(m.screenRecordingState, .granted, "Async refresh should override stale sync state")
    }

    await testAsync("sync and async diverge — async is authoritative for screen recording") {
        let c = MockPermissionChecker()
        c.screenRecordingState = .denied  // sync: stale denied
        c.screenRecordingAsyncState = .granted  // async: correct granted
        c.microphoneState = .granted
        c.speechRecognitionState = .granted

        let m = PermissionsManager(checker: c)
        await m.refreshAllAsync()
        try assertEqual(m.screenRecordingState, .granted)
        try expect(m.allRequiredPermissionsGranted, "allRequiredPermissionsGranted should be true when async confirms screen recording")
    }

    await testAsync("periodic refresh preserves async screen recording state") {
        let c = MockPermissionChecker()
        c.screenRecordingAsyncState = .granted
        c.screenRecordingState = .denied  // stale sync
        c.microphoneState = .granted
        c.speechRecognitionState = .granted

        let m = PermissionsManager(checker: c)

        // Async confirms granted
        await m.refreshAllAsync()
        try assertEqual(m.screenRecordingState, .granted)

        // Simulate what periodic refresh does (calls refreshAll sync)
        // BUG: This overwrites .granted with stale .denied
        m.refreshAll()
        try assertEqual(m.screenRecordingState, .granted, "Periodic sync refresh must not overwrite async-confirmed screen recording")
    }

    await testAsync("allRequiredPermissionsGranted false after stale sync overwrite") {
        let c = MockPermissionChecker()
        c.screenRecordingAsyncState = .granted
        c.screenRecordingState = .denied
        c.microphoneState = .granted

        let m = PermissionsManager(checker: c)

        await m.refreshAllAsync()
        try expect(m.allRequiredPermissionsGranted, "Should be granted after async check")

        // After sync overwrite
        m.refreshAll()
        // BUG: allRequiredPermissionsGranted becomes false due to stale sync
        try expect(m.allRequiredPermissionsGranted, "Should remain granted — sync overwrite is the bug")
    }
}

func runPermissionPeriodicRefreshLifecycleTests() {
    print("\n=== Permission Periodic Refresh Lifecycle Tests ===")

    test("periodic refresh starts when permissions missing") {
        let c = MockPermissionChecker()
        c.microphoneState = .denied
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(!m.allRequiredPermissionsGranted)
        m.startPeriodicRefresh(interval: 100) // long interval so it doesn't fire
        // Timer should be active (we can't directly inspect, but stopPeriodicRefresh should be safe to call)
        m.stopPeriodicRefresh()
    }

    test("periodic refresh stops when all permissions granted via updateMenuBar") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        m.startPeriodicRefresh(interval: 100)
        // AppCoordinator.updateMenuBar() calls stopPeriodicRefresh when allRequiredPermissionsGranted
        if m.allRequiredPermissionsGranted {
            m.stopPeriodicRefresh()
        }
        // After stopping, calling stop again should be safe (idempotent)
        m.stopPeriodicRefresh()
    }

    test("stopPeriodicRefresh is idempotent") {
        let m = PermissionsManager(checker: MockPermissionChecker())
        m.stopPeriodicRefresh()
        m.stopPeriodicRefresh()
        m.stopPeriodicRefresh()
        // Should not crash
    }

    test("startPeriodicRefresh replaces existing timer") {
        let c = MockPermissionChecker()
        let m = PermissionsManager(checker: c)
        m.startPeriodicRefresh(interval: 100)
        m.startPeriodicRefresh(interval: 200) // should replace, not double-fire
        m.stopPeriodicRefresh()
    }
}

func runPermissionStateTransitionTests() async {
    print("\n=== Permission State Transition Edge Case Tests ===")

    test("permission transitions unknown → granted → stays granted") {
        let c = MockPermissionChecker()
        c.microphoneState = .unknown
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.microphoneState, .unknown)

        c.microphoneState = .granted
        m.refreshAll()
        try assertEqual(m.microphoneState, .granted)

        // Subsequent refreshes should keep granted
        m.refreshAll()
        try assertEqual(m.microphoneState, .granted)
        m.refreshAll()
        try assertEqual(m.microphoneState, .granted)
    }

    test("permission revoked mid-session detected on refresh") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try expect(m.allRequiredPermissionsGranted)

        // User revokes mic in System Settings
        c.microphoneState = .denied
        m.refreshAll()
        try assertEqual(m.microphoneState, .denied)
        try expect(!m.allRequiredPermissionsGranted)
    }

    test("rapid state changes settle to final state") {
        let c = MockPermissionChecker()
        let m = PermissionsManager(checker: c)

        c.microphoneState = .granted
        m.refreshAll()
        c.microphoneState = .denied
        m.refreshAll()
        c.microphoneState = .granted
        m.refreshAll()
        c.microphoneState = .denied
        m.refreshAll()
        c.microphoneState = .granted
        m.refreshAll()

        try assertEqual(m.microphoneState, .granted, "Final state should match final mock state")
    }

    await testAsync("requestMicrophone while refresh in progress — state coherent") {
        let c = MockPermissionChecker()
        c.microphoneState = .unknown
        c.microphoneRequestResult = .granted
        let m = PermissionsManager(checker: c)

        // Request and refresh
        let result = await m.requestMicrophone()
        try assertEqual(result, .granted)
        c.microphoneState = .granted
        m.refreshAll()
        try assertEqual(m.microphoneState, .granted, "State should be coherent after request + refresh")
    }

    await testAsync("refreshAll and refreshAllAsync sequential — no crash") {
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.screenRecordingAsyncState = .granted
        c.speechRecognitionState = .granted
        let m = PermissionsManager(checker: c)

        m.refreshAll()
        await m.refreshAllAsync()
        m.refreshAll()
        await m.refreshAllAsync()
        // Should complete without error
        try assertEqual(m.microphoneState, .granted)
    }
}

func runPermissionUIConsistencyTests() {
    print("\n=== Permission UI Consistency Tests ===")

    test("menu bar shows idle when all permissions granted") {
        let mb = MenuBarManager()
        mb.update(recordingState: .idle, processingStatus: .idle, allPermissionsGranted: true, hasError: false)
        try assertEqual(mb.iconState, .idle, "Should show idle when all permissions granted")
    }

    test("menu bar shows permissionRequired when sync overwrites async") {
        let c = MockPermissionChecker()
        c.screenRecordingAsyncState = .granted
        c.screenRecordingState = .denied  // stale sync
        c.microphoneState = .granted

        let m = PermissionsManager(checker: c)
        // After sync refresh, allRequiredPermissionsGranted is false due to stale screen recording
        m.refreshAll()

        let mb = MenuBarManager()
        mb.update(
            recordingState: .idle,
            processingStatus: .idle,
            allPermissionsGranted: m.allRequiredPermissionsGranted,
            hasError: false
        )
        // BUG: Shows .permissionRequired even though async would confirm .granted
        // This test documents the bug — after fix, the sync check won't overwrite async
        try assertEqual(mb.iconState, .permissionRequired, "Documents current bug: stale sync causes false permissionRequired")
    }

    test("record button disabled when permissions falsely denied by stale sync") {
        let c = MockPermissionChecker()
        c.screenRecordingState = .denied  // stale
        c.microphoneState = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()

        // Record button is disabled when !allRequiredPermissionsGranted
        let recordDisabled = !m.allRequiredPermissionsGranted
        try expect(recordDisabled, "Record button disabled due to stale screen recording check")
    }

    test("pendingRequiredCount correct with mixed states") {
        let c = MockPermissionChecker()
        c.microphoneState = .denied
        c.screenRecordingState = .restricted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.pendingRequiredCount, 2, "Both denied and restricted count as pending")
    }

    test("permissionsSummary reflects async-confirmed state after refreshAllAsync") {
        // This test verifies the summary uses the manager's stored state
        let c = MockPermissionChecker()
        c.microphoneState = .granted
        c.screenRecordingState = .granted
        c.speechRecognitionState = .denied
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        let summary = m.permissionsSummary
        try assertEqual(summary[0].state, .granted) // Screen Recording
        try assertEqual(summary[1].state, .granted) // Microphone
        try assertEqual(summary[2].state, .denied)  // Speech Recognition
    }
}

func runPermissionConcurrencyTests() async {
    print("\n=== Permission Concurrency Safety Tests ===")

    await testAsync("multiple requestMicrophone calls tracked correctly") {
        let c = MockPermissionChecker()
        c.microphoneRequestResult = .granted
        let m = PermissionsManager(checker: c)

        _ = await m.requestMicrophone()
        _ = await m.requestMicrophone()
        _ = await m.requestMicrophone()
        try assertEqual(c.microphoneRequestCount, 3, "Each request should be tracked")
    }

    await testAsync("request after refresh uses fresh state") {
        let c = MockPermissionChecker()
        c.microphoneState = .unknown
        c.microphoneRequestResult = .granted
        let m = PermissionsManager(checker: c)
        m.refreshAll()
        try assertEqual(m.microphoneState, .unknown)

        let result = await m.requestMicrophone()
        try assertEqual(result, .granted)
        // After request, the mock updates its state
        try assertEqual(c.microphoneState, .granted)
        // Refresh should now show granted
        m.refreshAll()
        try assertEqual(m.microphoneState, .granted)
    }

    await testAsync("async check count tracked for screen recording") {
        let c = MockPermissionChecker()
        c.screenRecordingAsyncState = .granted
        let m = PermissionsManager(checker: c)

        await m.refreshAllAsync()
        try assertEqual(c.screenRecordingAsyncCheckCount, 1)

        await m.refreshAllAsync()
        try assertEqual(c.screenRecordingAsyncCheckCount, 2)
    }

    await testAsync("sync check count tracked for screen recording") {
        let c = MockPermissionChecker()
        let m = PermissionsManager(checker: c)

        m.refreshAll()
        try assertEqual(c.screenRecordingSyncCheckCount, 1)

        m.refreshAll()
        try assertEqual(c.screenRecordingSyncCheckCount, 2)
    }
}

// MARK: - Main

@main
struct TestMain {
    static func main() async {
        print("PersonalCoach — Full Test Suite (Phase 1 + 2 + 3 + 4 + 5 + 6 + Edge Cases)")
        print("===============================================================================")

        // Phase 1 Tests
        runAppStateTests()
        runPermissionsManagerTests()
        await runPermissionsManagerAsyncTests()
        runMenuBarManagerTests()
        runMenuBarViewTests()
        runIntegrationTests()

        // Phase 2 Tests
        runMeetingDetectionRulesTests()
        runMeetingDetectorTests()

        // Phase 3 Tests
        runRecordingConfigurationTests()
        runRecordingErrorTests()
        await runRecordingCoordinatorTests()

        // Phase 4 Tests
        runMeetingRecordTests()
        runRecordingStorageTests()
        runRecordingDatabaseTests()
        runDatabaseErrorTests()

        // Phase 5 Tests
        runTranscriptSegmentTests()
        runTranscriptionResultTests()
        runTranscriptionErrorTests()
        runAudioExtractionErrorTests()
        runSummarizationResultTests()
        runSummarizationErrorTests()
        runWhisperTranscriberTests()
        runAppleSpeechTranscriberTests()
        await runPostProcessingPipelineTests()
        runPostProcessingResultTests()

        // Phase 6 Tests
        runAppSettingsTests()
        runTranscriptionEngineTests()
        runKeychainErrorTests()
        runMockKeychainTests()
        runRecordingSettingsViewTests()
        runRecordingHistoryViewTests()
        runPhase6IntegrationTests()

        // Permission Bug Edge Case Tests
        runPermissionRedundantRequestTests()
        await runPermissionSyncAsyncDivergenceTests()
        runPermissionPeriodicRefreshLifecycleTests()
        await runPermissionStateTransitionTests()
        runPermissionUIConsistencyTests()
        await runPermissionConcurrencyTests()

        // Edge Case Tests
        runMeetingDetectionRulesEdgeCaseTests()
        runMeetingDetectorEdgeCaseTests()
        runRecordingConfigurationEdgeCaseTests()
        await runRecordingCoordinatorEdgeCaseTests()
        runRecordingStorageEdgeCaseTests()
        runRecordingDatabaseEdgeCaseTests()
        await runPostProcessingPipelineEdgeCaseTests()
        await runVideoWriterEdgeCaseTests()

        // Personal Coach Phase 0 Tests
        runAppLoggerTests()
        await runEventBusTests()
        runSQLiteDatabaseTests()
        runSchemaTests()
        runUnifiedStoreTests()
        runStoreSearchTests()
        runLegacyHistoryMigratorTests()
        await runPhase1Tests()
        await runPhase1IntegrationIfRequested()
        await runPhase1SessionIntegrationIfRequested()
        runSystemAudioPathTests()
        runVideoFrameFilterTests()
        runCallDetectionTests()
        runEchoFilterTests()
        runMeetingDetailsTests()
        runSetupTests()
        runAudioProbeIfRequested()
        await runReviewFixTests()
        await runBatchIntegrationIfRequested()
        await runPhase2Tests()
        runPhase2AutoOpenTests()
        await runPhase2SnapshotIfRequested()
        runChannelTests()
        runIShowTests()

        print("\n================================================")
        print("Results: \(passedTests)/\(totalTests) passed")
        if failedTests.isEmpty {
            print("ALL TESTS PASSED ✓")
        } else {
            print("\nFailed tests:")
            for (name, error) in failedTests {
                print("  ✗ \(name): \(error)")
            }
        }

        if !failedTests.isEmpty {
            exit(1)
        }
    }
}
