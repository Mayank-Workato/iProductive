import Foundation
import AppKit
import AVFoundation

/// Central coordinator that wires MeetingDetector, RecordingCoordinator,
/// PostProcessingPipeline, Storage, and AppState together for end-to-end operation.
public final class AppCoordinator: ObservableObject, MeetingDetectorDelegate {
    public let appState: AppState
    public let appSettings: AppSettings
    public let permissionsManager: PermissionsManager
    public let menuBarManager: MenuBarManager

    private let meetingDetector: MeetingDetector
    private var recordingCoordinator: RecordingCoordinator?
    private let recordingStorage: RecordingStorage
    private let recordingDatabase: RecordingDatabase

    private var currentRecord: MeetingRecord?

    public init(
        appState: AppState = AppState(),
        appSettings: AppSettings = AppSettings(),
        permissionsManager: PermissionsManager = PermissionsManager(),
        menuBarManager: MenuBarManager = MenuBarManager()
    ) {
        self.appState = appState
        self.appSettings = appSettings
        self.permissionsManager = permissionsManager
        self.menuBarManager = menuBarManager

        let rules = MeetingDetectionRules(
            debounceInterval: appSettings.detectionDebounceSeconds,
            gracePeriod: appSettings.detectionGracePeriodSeconds
        )
        self.meetingDetector = MeetingDetector(rules: rules)

        let baseDir = URL(fileURLWithPath: appSettings.outputDirectory)
        self.recordingStorage = RecordingStorage(baseDirectory: baseDir)
        self.recordingDatabase = RecordingDatabase()

        self.meetingDetector.delegate = self

        // Start permission checks and meeting detection immediately at init.
        // The async work runs in a Task after init completes.
        start()
    }

    private var hasStarted = false

    // MARK: - Lifecycle

    /// Call on app launch to start monitoring and request permissions.
    /// Safe to call multiple times — only runs once.
    public func start() {
        guard !hasStarted else { return }
        hasStarted = true

        // Immediately set best-guess state from sync checks so the UI
        // doesn't flash "permissions required" while the async check runs.
        permissionsManager.refreshAll()
        updateMenuBar()

        Task {
            // Refine with the accurate async screen recording check
            await permissionsManager.refreshAllAsync()
            await MainActor.run { updateMenuBar() }

            // Only prompt for permissions on first launch (before onboarding is complete)
            if !appState.hasCompletedOnboarding {
                // Request microphone if not yet determined (skip if already granted, denied, or restricted)
                if permissionsManager.microphoneState == .unknown {
                    await permissionsManager.requestMicrophone()
                }
                if permissionsManager.speechRecognitionState == .unknown {
                    await permissionsManager.requestSpeechRecognition()
                }
                // Screen Recording can't be requested programmatically — open Settings only if not yet granted
                if permissionsManager.screenRecordingState == .unknown || permissionsManager.screenRecordingState == .denied {
                    permissionsManager.openScreenRecordingSettings()
                }

                await permissionsManager.refreshAllAsync()
                await MainActor.run { updateMenuBar() }
            }

            // Periodically re-check permissions so UI updates when user grants in System Settings
            if !permissionsManager.allRequiredPermissionsGranted {
                permissionsManager.startPeriodicRefresh(interval: 3.0)
            }

            if appSettings.autoDetectMeetings {
                meetingDetector.startDetecting()
            }
        }
    }

    /// Call on app quit to clean up
    public func stop() {
        if appState.isRecording {
            Task { await stopRecording() }
        }
        meetingDetector.stopDetecting()
    }

    // MARK: - Manual Recording Toggle

    /// Toggle recording on/off (from menu bar button)
    public func toggleRecording() {
        if appState.isRecording {
            Task { await stopRecording() }
        } else {
            Task { await startRecording(title: "Manual Recording") }
        }
    }

    // MARK: - MeetingDetectorDelegate

    public func meetingDidStart(app: MeetingApp, title: String) {
        guard appSettings.autoDetectMeetings else { return }
        guard !appState.isRecording else { return }
        Task { @MainActor in
            await startRecording(title: title)
        }
    }

    public func meetingDidEnd(app: MeetingApp, duration: TimeInterval) {
        guard appState.isRecording else { return }
        Task { @MainActor in
            await stopRecording()
        }
    }

    // MARK: - Recording

    @MainActor
    private func startRecording(title: String) async {
        guard permissionsManager.allRequiredPermissionsGranted else {
            appState.setError("Permissions not granted")
            updateMenuBar()
            return
        }

        let config = appSettings.buildRecordingConfiguration()
        let coordinator = RecordingCoordinator(configuration: config)
        self.recordingCoordinator = coordinator

        // Create storage folder
        let folder: URL
        do {
            folder = try recordingStorage.createMeetingFolder(
                app: MeetingApp.teams.rawValue,
                title: title,
                date: Date()
            )
        } catch {
            appState.setError("Failed to create recording folder: \(error.localizedDescription)")
            updateMenuBar()
            return
        }

        let outputURL = recordingStorage.recordingURL(in: folder)

        // Create the meeting record
        let record = MeetingRecord(
            meetingApp: MeetingApp.teams.rawValue,
            meetingTitle: title,
            startDate: Date(),
            folderPath: folder.path
        )
        self.currentRecord = record

        // Save record to database
        do {
            try recordingDatabase.save(record)
        } catch {
            appState.setError("Failed to save meeting record: \(error.localizedDescription)")
            updateMenuBar()
            return
        }

        // Wire up callbacks
        coordinator.onRecordingStarted = { [weak self] in
            self?.appState.startRecording(app: .teams)
            self?.updateMenuBar()
        }

        coordinator.onError = { [weak self] error in
            self?.appState.setError(error.localizedDescription)
            self?.updateMenuBar()
        }

        // Start recording
        await coordinator.startRecording(outputURL: outputURL)
    }

    @MainActor
    private func stopRecording() async {
        guard let coordinator = recordingCoordinator else { return }

        appState.stopRecording()
        updateMenuBar()

        let outputURL = await coordinator.stopRecording()
        self.recordingCoordinator = nil

        // Update the meeting record
        if var record = currentRecord {
            record.endDate = Date()
            if let start = record.startDate as Date? {
                record.duration = Date().timeIntervalSince(start)
            }
            try? recordingDatabase.update(record)
            self.currentRecord = record

            // Start post-processing if enabled and recording file is valid
            if appSettings.autoTranscribe, let url = outputURL {
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
                if fileSize > 1000 {
                    // Check file is a valid MP4 (has moov atom)
                    let asset = AVURLAsset(url: url)
                    let tracks = try? await asset.loadTracks(withMediaType: .audio)
                    if tracks != nil && !(tracks?.isEmpty ?? true) {
                        await runPostProcessing(record: record)
                    } else {
                        appState.setError("Recording has no audio track — was the recording too short?")
                    }
                } else {
                    appState.setError("Recording file is too small or empty — try recording for longer")
                }
            } else {
                appState.updateProcessingStatus(.done)
                updateMenuBar()
            }
        } else {
            appState.updateProcessingStatus(.done)
            updateMenuBar()
        }
    }

    // MARK: - Post-Processing

    @MainActor
    private func runPostProcessing(record: MeetingRecord) async {
        appState.beginProcessing()
        updateMenuBar()

        let audioExtractor = AudioExtractor()

        // Choose transcriber based on settings
        let transcriber: TranscriptionServiceProtocol
        let fallbackTranscriber: TranscriptionServiceProtocol?

        switch appSettings.transcriptionEngine {
        case .whisper:
            transcriber = WhisperTranscriber()
            fallbackTranscriber = AppleSpeechTranscriber()
        case .appleSpeech:
            transcriber = AppleSpeechTranscriber()
            fallbackTranscriber = WhisperTranscriber()
        }

        // Set up summarizer if API key exists
        let summarizer: SummarizationServiceProtocol?
        if appSettings.autoSummarize, let apiKey = appSettings.getAPIKey(), !apiKey.isEmpty {
            summarizer = ClaudeSummarizer(apiKey: apiKey)
        } else {
            summarizer = nil
        }

        let pipeline = PostProcessingPipeline(
            audioExtractor: audioExtractor,
            transcriber: transcriber,
            fallbackTranscriber: fallbackTranscriber,
            summarizer: summarizer,
            storage: recordingStorage
        )

        pipeline.onStateChanged = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .extractingAudio:
                    self?.appState.updateProcessingStatus(.extractingAudio)
                case .transcribing:
                    self?.appState.updateProcessingStatus(.transcribing)
                case .summarizing:
                    self?.appState.updateProcessingStatus(.summarizing)
                case .completed:
                    self?.appState.updateProcessingStatus(.done)
                case .failed(let msg):
                    self?.appState.setError(msg)
                default:
                    break
                }
                self?.updateMenuBar()
            }
        }

        let result = await pipeline.process(record: record)

        // Update the database record with results
        var updatedRecord = record
        if result.success {
            updatedRecord.processingState = .completed
            updatedRecord.transcriptFileName = "transcript.txt"
            if result.summaryURL != nil {
                updatedRecord.summaryFileName = "summary.md"
            }
        } else {
            updatedRecord.processingState = .failed
        }
        try? recordingDatabase.update(updatedRecord)
        self.currentRecord = nil
        updateMenuBar()
    }

    // MARK: - Helpers

    public func updateMenuBar() {
        menuBarManager.update(
            recordingState: appState.recordingState,
            processingStatus: appState.processingStatus,
            allPermissionsGranted: permissionsManager.allRequiredPermissionsGranted,
            hasError: appState.lastError != nil
        )
        // Stop polling once all permissions are granted
        if permissionsManager.allRequiredPermissionsGranted {
            permissionsManager.stopPeriodicRefresh()
        }
    }

    /// Get recent recordings for display
    public func recentRecordings() -> [MeetingRecord] {
        (try? recordingDatabase.loadAll()) ?? []
    }

    /// Open a recording folder in Finder
    public func openInFinder(record: MeetingRecord) {
        NSWorkspace.shared.open(URL(fileURLWithPath: record.folderPath))
    }

    /// Delete a recording
    public func deleteRecording(_ record: MeetingRecord) {
        let folderURL = URL(fileURLWithPath: record.folderPath)
        try? recordingStorage.deleteRecording(at: folderURL)
        try? recordingDatabase.delete(id: record.id)
    }
}
