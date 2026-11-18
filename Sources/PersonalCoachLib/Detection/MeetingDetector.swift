import Foundation
import Combine

/// Detection state machine states
public enum DetectionState: String, Equatable, Sendable {
    case idle              // No meeting app detected
    case appDetected       // Teams is running but no meeting window
    case meetingDetected   // Meeting window seen, waiting for debounce
    case meetingActive     // Meeting confirmed active (debounce passed)
    case meetingEnding     // Meeting window gone, in grace period
}

/// Delegate protocol for meeting detection events
public protocol MeetingDetectorDelegate: AnyObject {
    func meetingDidStart(app: MeetingApp, title: String)
    func meetingDidEnd(app: MeetingApp, duration: TimeInterval)
}

/// Coordinates process monitoring and window monitoring to detect Teams meetings
public final class MeetingDetector: ObservableObject {
    @Published public private(set) var state: DetectionState = .idle
    @Published public private(set) var currentMeetingTitle: String?
    @Published public private(set) var meetingStartTime: Date?

    public weak var delegate: MeetingDetectorDelegate?

    public let rules: MeetingDetectionRules
    private let processMonitor: ProcessMonitoring
    private let windowMonitor: WindowMonitoring

    private var pollingTimer: Timer?
    private var debounceTimer: Timer?
    private var graceTimer: Timer?

    // For testability: injectable time source
    public var currentTime: () -> Date = { Date() }

    public init(
        rules: MeetingDetectionRules = .default,
        processMonitor: ProcessMonitoring? = nil,
        windowMonitor: WindowMonitoring? = nil
    ) {
        self.rules = rules
        self.processMonitor = processMonitor ?? ProcessMonitor()
        self.windowMonitor = windowMonitor ?? WindowMonitor()
    }

    // MARK: - Public API

    public func startDetecting() {
        setupProcessMonitor()
        processMonitor.startMonitoring()

        // Check if Teams is already running
        if processMonitor.isAppRunning(bundleID: rules.teamsBundleID) {
            transition(to: .appDetected)
            startPolling()
        }
    }

    public func stopDetecting() {
        processMonitor.stopMonitoring()
        stopPolling()
        cancelDebounce()
        cancelGrace()
        transition(to: .idle)
        currentMeetingTitle = nil
        meetingStartTime = nil
    }

    /// Manually trigger a poll (useful for testing)
    public func pollNow() {
        checkWindowTitles()
    }

    /// Current meeting duration if active
    public var meetingDuration: TimeInterval? {
        guard let start = meetingStartTime else { return nil }
        return currentTime().timeIntervalSince(start)
    }

    // MARK: - Process Monitor Setup

    private func setupProcessMonitor() {
        processMonitor.onAppLaunched = { [weak self] bundleID in
            guard let self else { return }
            if bundleID == self.rules.teamsBundleID {
                self.transition(to: .appDetected)
                self.startPolling()
            }
        }

        processMonitor.onAppTerminated = { [weak self] bundleID in
            guard let self else { return }
            if bundleID == self.rules.teamsBundleID {
                self.handleAppTerminated()
            }
        }
    }

    // MARK: - Window Polling

    private func startPolling() {
        stopPolling()
        pollingTimer = Timer.scheduledTimer(
            withTimeInterval: rules.pollingInterval,
            repeats: true
        ) { [weak self] _ in
            self?.checkWindowTitles()
        }
        // Also check immediately
        checkWindowTitles()
    }

    private func stopPolling() {
        pollingTimer?.invalidate()
        pollingTimer = nil
    }

    private func checkWindowTitles() {
        let titles = windowMonitor.getWindowTitles(forBundleID: rules.teamsBundleID)
        let meetingTitle = titles.first(where: { rules.matchesMeetingTitle($0) })

        if let title = meetingTitle {
            handleMeetingWindowFound(title: title)
        } else {
            handleMeetingWindowGone()
        }
    }

    // MARK: - State Transitions

    private func handleMeetingWindowFound(title: String) {
        currentMeetingTitle = title

        switch state {
        case .idle:
            // Shouldn't happen (app must be detected first), but handle gracefully
            transition(to: .appDetected)
            startDebounce(title: title)

        case .appDetected:
            // First time seeing meeting window → start debounce
            startDebounce(title: title)

        case .meetingDetected:
            // Still in debounce period, meeting window still visible — good
            break

        case .meetingActive:
            // Meeting ongoing — no action needed
            break

        case .meetingEnding:
            // Meeting window came back during grace period → cancel grace, stay active
            cancelGrace()
            transition(to: .meetingActive)
        }
    }

    private func handleMeetingWindowGone() {
        switch state {
        case .idle, .appDetected:
            // No meeting was active — no action
            break

        case .meetingDetected:
            // Meeting window disappeared before debounce completed → cancel debounce
            cancelDebounce()
            transition(to: .appDetected)
            currentMeetingTitle = nil

        case .meetingActive:
            // Meeting window gone → start grace period
            startGrace()

        case .meetingEnding:
            // Already in grace period — no action
            break
        }
    }

    private func handleAppTerminated() {
        let wasActive = state == .meetingActive || state == .meetingEnding
        stopPolling()
        cancelDebounce()
        cancelGrace()

        if wasActive {
            let duration: TimeInterval
            if let start = meetingStartTime {
                duration = currentTime().timeIntervalSince(start)
            } else {
                duration = 0
            }
            delegate?.meetingDidEnd(app: .teams, duration: duration)
        }

        transition(to: .idle)
        currentMeetingTitle = nil
        meetingStartTime = nil
    }

    // MARK: - Debounce

    private func startDebounce(title: String) {
        cancelDebounce()
        transition(to: .meetingDetected)

        debounceTimer = Timer.scheduledTimer(
            withTimeInterval: rules.debounceInterval,
            repeats: false
        ) { [weak self] _ in
            self?.debounceCompleted(title: title)
        }
    }

    private func debounceCompleted(title: String) {
        debounceTimer = nil
        transition(to: .meetingActive)
        meetingStartTime = currentTime()
        delegate?.meetingDidStart(app: .teams, title: title)
    }

    private func cancelDebounce() {
        debounceTimer?.invalidate()
        debounceTimer = nil
    }

    // MARK: - Grace Period

    private func startGrace() {
        cancelGrace()
        transition(to: .meetingEnding)

        graceTimer = Timer.scheduledTimer(
            withTimeInterval: rules.gracePeriod,
            repeats: false
        ) { [weak self] _ in
            self?.graceExpired()
        }
    }

    private func graceExpired() {
        graceTimer = nil
        let duration: TimeInterval
        if let start = meetingStartTime {
            duration = currentTime().timeIntervalSince(start)
        } else {
            duration = 0
        }

        delegate?.meetingDidEnd(app: .teams, duration: duration)
        transition(to: processMonitor.isAppRunning(bundleID: rules.teamsBundleID) ? .appDetected : .idle)
        currentMeetingTitle = nil
        meetingStartTime = nil
    }

    private func cancelGrace() {
        graceTimer?.invalidate()
        graceTimer = nil
    }

    // MARK: - Transition

    public func transition(to newState: DetectionState) {
        guard state != newState else { return }
        state = newState
    }

    deinit {
        stopDetecting()
    }
}
