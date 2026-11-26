import Foundation
import AVFoundation
import ScreenCaptureKit
import Speech

/// Represents the authorization state of a single permission
public enum PermissionState: String, Equatable, Sendable {
    case unknown
    case granted
    case denied
    case restricted
}

/// Protocol to abstract system permission checks for testability
public protocol PermissionChecking: AnyObject {
    func checkMicrophonePermission() -> PermissionState
    func requestMicrophonePermission() async -> PermissionState
    func checkScreenRecordingPermission() -> PermissionState
    func checkScreenRecordingPermissionAsync() async -> PermissionState
    func checkSpeechRecognitionPermission() -> PermissionState
    func requestSpeechRecognitionPermission() async -> PermissionState
}

/// Manages all macOS permissions required by the app
public final class PermissionsManager: ObservableObject {
    @Published public var microphoneState: PermissionState = .unknown
    @Published public var screenRecordingState: PermissionState = .unknown
    @Published public var speechRecognitionState: PermissionState = .unknown
    /// Optional: lets recordings pick up the meeting title and attendees from the calendar.
    @Published public var calendarState: PermissionState = .unknown
    /// Injectable for tests.
    public var calendarStatus: () -> PermissionState = { EventKitCalendarProvider.accessState }
    public var calendarRequest: () async -> PermissionState = { await EventKitCalendarProvider.requestAccess() }

    private let checker: PermissionChecking
    private var refreshTimer: Timer?
    /// Tracks whether the async check has confirmed screen recording as granted.
    /// The sync check (CGPreflightScreenCaptureAccess) can return stale results,
    /// so once the async check confirms granted, sync must not downgrade it.
    private var screenRecordingAsyncConfirmed = false

    public init(checker: PermissionChecking? = nil) {
        self.checker = checker ?? SystemPermissionChecker()
    }

    /// Whether all required permissions (screen recording + microphone) are granted
    public var allRequiredPermissionsGranted: Bool {
        microphoneState == .granted && screenRecordingState == .granted
    }

    /// Whether all permissions including optional ones are granted
    public var allPermissionsGranted: Bool {
        allRequiredPermissionsGranted && speechRecognitionState == .granted
    }

    /// Human-readable summary of permission states
    public var permissionsSummary: [(name: String, state: PermissionState, required: Bool)] {
        [
            ("Screen Recording", screenRecordingState, true),
            ("Microphone", microphoneState, true),
            ("Speech Recognition", speechRecognitionState, false),
        ]
    }

    /// Number of permissions that still need to be granted
    public var pendingRequiredCount: Int {
        var count = 0
        if microphoneState != .granted { count += 1 }
        if screenRecordingState != .granted { count += 1 }
        return count
    }

    /// Refresh all permission states from the system.
    /// Note: The sync screen recording check (CGPreflightScreenCaptureAccess) can return
    /// stale results. If the async check has previously confirmed granted, this method
    /// will not downgrade the screen recording state.
    public func refreshAll() {
        microphoneState = checker.checkMicrophonePermission()
        let syncScreenState = checker.checkScreenRecordingPermission()
        if !(screenRecordingAsyncConfirmed && syncScreenState != .granted) {
            screenRecordingState = syncScreenState
        }
        speechRecognitionState = checker.checkSpeechRecognitionPermission()
        calendarState = calendarStatus()
    }

    /// Refresh with async screen recording check (more accurate on macOS 15+)
    public func refreshAllAsync() async {
        let mic = checker.checkMicrophonePermission()
        let screen = await checker.checkScreenRecordingPermissionAsync()
        let speech = checker.checkSpeechRecognitionPermission()
        await MainActor.run {
            microphoneState = mic
            screenRecordingState = screen
            if screen == .granted {
                screenRecordingAsyncConfirmed = true
            } else {
                // Async check says not granted — reset the flag so sync can update freely
                screenRecordingAsyncConfirmed = false
            }
            speechRecognitionState = speech
            calendarState = calendarStatus()
        }
    }

    /// Shows the system Calendar prompt (only the first time; afterwards it is changed in System Settings).
    @discardableResult
    public func requestCalendar() async -> PermissionState {
        let state = await calendarRequest()
        await MainActor.run { calendarState = state }
        return state
    }

    public func openCalendarSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }

    private var periodicRefreshTask: Task<Void, Never>?

    /// Start periodic refresh so the UI updates when the user grants permissions in System Settings.
    /// Uses the async check for screen recording to avoid stale CGPreflightScreenCaptureAccess results.
    public func startPeriodicRefresh(interval: TimeInterval = 3.0) {
        stopPeriodicRefresh()
        periodicRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.refreshAllAsync()
            }
        }
    }

    /// Stop periodic refresh (call once all permissions are granted)
    public func stopPeriodicRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        periodicRefreshTask?.cancel()
        periodicRefreshTask = nil
    }

    /// Request microphone permission
    @discardableResult
    public func requestMicrophone() async -> PermissionState {
        let state = await checker.requestMicrophonePermission()
        await MainActor.run { microphoneState = state }
        return state
    }

    /// Request speech recognition permission
    @discardableResult
    public func requestSpeechRecognition() async -> PermissionState {
        let state = await checker.requestSpeechRecognitionPermission()
        await MainActor.run { speechRecognitionState = state }
        return state
    }

    /// Shows the system Screen Recording prompt once (and adds the app to the list in System Settings).
    /// Call on first launch or from a user action, never in a loop.
    public func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() {
            openScreenRecordingSettings()
        }
    }

    /// Open System Settings to the Screen Recording pane
    public func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Open System Settings to the Microphone pane
    public func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - System Permission Checker (real implementation)

public final class SystemPermissionChecker: PermissionChecking {

    public init() {}

    public func checkMicrophonePermission() -> PermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .unknown
        @unknown default: return .unknown
        }
    }

    public func requestMicrophonePermission() async -> PermissionState {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        return granted ? .granted : .denied
    }

    public func checkScreenRecordingPermission() -> PermissionState {
        if #available(macOS 15.0, *) {
            let hasAccess = CGPreflightScreenCaptureAccess()
            return hasAccess ? .granted : .denied
        } else {
            return .unknown
        }
    }

    public func checkScreenRecordingPermissionAsync() async -> PermissionState {
        // Status check only. Probing with SCShareableContent starts a capture request, which shows the
        // "would like to record this computer's screen" prompt whenever access is missing. Polled every few
        // seconds, that re-opened the prompt over and over. CGPreflightScreenCaptureAccess never prompts; its
        // old "stale after rebuild" problem came from unsigned builds changing identity, fixed by stable signing.
        CGPreflightScreenCaptureAccess() ? .granted : .denied
    }

    public func checkSpeechRecognitionPermission() -> PermissionState {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .unknown
        @unknown default: return .unknown
        }
    }

    public func requestSpeechRecognitionPermission() async -> PermissionState {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                switch status {
                case .authorized: continuation.resume(returning: .granted)
                case .denied: continuation.resume(returning: .denied)
                case .restricted: continuation.resume(returning: .restricted)
                case .notDetermined: continuation.resume(returning: .unknown)
                @unknown default: continuation.resume(returning: .unknown)
                }
            }
        }
    }
}
