import Foundation
import Combine

/// Represents the current processing status of a recording
public enum ProcessingStatus: String, Equatable, Sendable {
    case idle
    case extractingAudio
    case transcribing
    case summarizing
    case done
    case failed
}

/// Represents which meeting app is detected
public enum MeetingApp: String, Equatable, Sendable {
    case teams = "Microsoft Teams"
    case none = "None"
}

/// Represents the overall app recording state
public enum RecordingState: String, Equatable, Sendable {
    case idle
    case recording
    case stopping
    case processing
}

/// Central app state, observable by all UI components
public final class AppState: ObservableObject {
    @Published public var recordingState: RecordingState = .idle
    @Published public var detectedApp: MeetingApp = .none
    @Published public var recordingDuration: TimeInterval = 0
    @Published public var processingStatus: ProcessingStatus = .idle
    @Published public var lastError: String?
    @Published public var hasCompletedOnboarding: Bool
    /// A start was requested and capture is not running yet (Whisper and capture setup can take a moment).
    @Published public var isStartingRecording = false

    private var durationTimer: Timer?
    private var recordingStartTime: Date?

    public init(hasCompletedOnboarding: Bool = false) {
        self.hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
        if hasCompletedOnboarding {
            self.hasCompletedOnboarding = true
        }
    }

    /// Whether the app is actively recording
    public var isRecording: Bool {
        recordingState == .recording
    }

    /// Whether the app is busy (recording or processing)
    public var isBusy: Bool {
        recordingState != .idle
    }

    /// Human-readable status string for the menu bar
    public var statusText: String {
        switch recordingState {
        case .idle:
            return detectedApp == .none ? "Ready" : "\(detectedApp.rawValue) detected"
        case .recording:
            return "Recording — \(formattedDuration)"
        case .stopping:
            return "Stopping recording…"
        case .processing:
            return processingStatusText
        }
    }

    /// Formatted recording duration as HH:MM:SS
    public var formattedDuration: String {
        let hours = Int(recordingDuration) / 3600
        let minutes = (Int(recordingDuration) % 3600) / 60
        let seconds = Int(recordingDuration) % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// Detailed processing status text
    public var processingStatusText: String {
        switch processingStatus {
        case .idle:
            return "Ready"
        case .extractingAudio:
            return "Extracting audio…"
        case .transcribing:
            return "Transcribing…"
        case .summarizing:
            return "Generating summary…"
        case .done:
            return "Processing complete"
        case .failed:
            return "Processing failed"
        }
    }

    // MARK: - Recording Lifecycle

    /// Call when recording starts
    public func startRecording(app: MeetingApp = .teams) {
        // A new meeting may start while the previous one is still being processed.
        guard recordingState == .idle || recordingState == .processing else { return }
        recordingState = .recording
        detectedApp = app
        recordingDuration = 0
        recordingStartTime = Date()
        lastError = nil
        startDurationTimer()
    }

    /// Call when recording stops
    public func stopRecording() {
        guard recordingState == .recording else { return }
        recordingState = .stopping
        stopDurationTimer()
    }

    /// Transition to processing state
    public func beginProcessing() {
        recordingState = .processing
        processingStatus = .extractingAudio
    }

    /// Update the processing step
    public func updateProcessingStatus(_ status: ProcessingStatus) {
        processingStatus = status
        // Only leave the processing state; a recording that started meanwhile keeps its state.
        if (status == .done || status == .failed) && recordingState == .processing {
            recordingState = .idle
            if status == .failed {
                // Keep last error if set
            }
        }
    }

    /// Reset to idle state (e.g., after error or cancellation)
    public func reset() {
        stopDurationTimer()
        recordingState = .idle
        detectedApp = .none
        recordingDuration = 0
        recordingStartTime = nil
        processingStatus = .idle
        lastError = nil
    }

    /// Set an error message and reset to idle
    public func setError(_ message: String) {
        lastError = message
        stopDurationTimer()
        recordingState = .idle
        processingStatus = .failed
    }

    /// A post-processing failure. Unlike `setError`, it leaves a recording that started meanwhile running.
    public func setProcessingError(_ message: String) {
        lastError = message
        processingStatus = .failed
        if recordingState == .processing { recordingState = .idle }
    }

    /// Mark onboarding as completed
    public func completeOnboarding() {
        hasCompletedOnboarding = true
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
    }

    // MARK: - Duration Timer

    private func startDurationTimer() {
        stopDurationTimer()
        // Added to the main run loop explicitly: a timer scheduled from a background thread never fires.
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, let start = self.recordingStartTime else { return }
            self.recordingDuration = Date().timeIntervalSince(start)
        }
        RunLoop.main.add(timer, forMode: .common)
        durationTimer = timer
    }

    private func stopDurationTimer() {
        durationTimer?.invalidate()
        durationTimer = nil
    }
}
