import Foundation
import AppKit
import AVFoundation
import Combine

/// Central coordinator that wires MeetingDetector, RecordingCoordinator,
/// PostProcessingPipeline, Storage, and AppState together for end-to-end operation.
public final class AppCoordinator: ObservableObject, MeetingDetectorDelegate {
    public let appState: AppState
    public let appSettings: AppSettings
    public let permissionsManager: PermissionsManager
    public let menuBarManager: MenuBarManager

    /// Detects calls in any app from microphone use (Zoom, Chime, Meet in a browser, Teams, …).
    private let callDetector: CallDetector
    /// Auto-stop only applies to recordings that auto-detection started; a manual one is the user's to stop.
    private var recordingStartedByDetection = false
    /// Source of meeting titles, times and attendees.
    private let calendar: CalendarProviding
    private var currentApp: MeetingApp = .manual
    private var currentCalendarMeeting: CalendarMeeting?
    private var recordingCoordinator: RecordingCoordinator?
    private let recordingStorage: RecordingStorage
    private let recordingDatabase: RecordingDatabase

    private var currentRecord: MeetingRecord?
    private var liveSession: LiveTranscriptionSession?
    private var liveStartTask: Task<Void, Never>?
    /// Events whose transcript came from the live session; batch post-processing must not store a second copy.
    /// Written from transcription threads, read on main, so it is locked.
    private var eventsWithLiveTranscript = Set<UUID>()
    private let liveEventsLock = NSLock()
    /// True from the moment a start is requested until capture is running or the start failed (main thread only).
    private var isStartingRecording = false
    /// A stop that arrived while a start was still in progress; honoured once the start finishes.
    private var stopRequestedDuringStart = false
    private var cancellables = Set<AnyCancellable>()

    /// App-wide event bus. Later phases (live transcript, extraction, coaching) subscribe here.
    public let eventBus: EventBus
    /// Drives the live transcript window.
    public let liveTranscript: LiveTranscriptModel
    /// What this Mac has (engine, model, permissions); drives Settings → Setup and the model download.
    public let setup = SetupStatus()
    /// Fires when the UI should bring up the live window (recording started with live transcription and auto-open on).
    public let liveWindowRequests = PassthroughSubject<Void, Never>()
    /// Unified SQLite store. `nil` if it could not be opened; the app then keeps working on the
    /// legacy JSON history only.
    public let store: UnifiedStore?
    private let logger = AppLogger.shared

    public init(
        appState: AppState = AppState(),
        appSettings: AppSettings = AppSettings(),
        permissionsManager: PermissionsManager = PermissionsManager(),
        menuBarManager: MenuBarManager = MenuBarManager(),
        eventBus: EventBus = EventBus(),
        store: UnifiedStore? = AppCoordinator.openDefaultStore(),
        calendar: CalendarProviding = EventKitCalendarProvider()
    ) {
        self.calendar = calendar
        self.appState = appState
        self.appSettings = appSettings
        self.permissionsManager = permissionsManager
        self.menuBarManager = menuBarManager
        self.eventBus = eventBus
        self.liveTranscript = LiveTranscriptModel(eventBus: eventBus)
        self.store = store

        // Settings are read on every poll, so changes apply without a restart.
        self.callDetector = CallDetector(config: {
            CallDetector.Config(debounce: appSettings.detectionDebounceSeconds,
                                grace: appSettings.detectionGracePeriodSeconds,
                                ignoredBundleIDs: Set(appSettings.ignoredCallAppIDs))
        })

        let baseDir = URL(fileURLWithPath: appSettings.outputDirectory)
        self.recordingStorage = RecordingStorage(baseDirectory: baseDir)
        self.recordingDatabase = RecordingDatabase()

        self.callDetector.delegate = self
        self.callDetector.onAppSeen = { [weak appSettings] app in appSettings?.recordSeenCallApp(app) }

        // Bring old recording history into the unified store without blocking launch.
        if let store {
            Task.detached(priority: .utility) {
                LegacyHistoryMigrator(store: store).migrate()
            }
        }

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

        Glossary.ensureFileExists()
        // A crash or force-quit can leave a whisper-server behind; clean it up before anything else.
        DispatchQueue.global(qos: .utility).async { WhisperServerProcess.reapOrphans() }

        permissionsManager.refreshAll()
        updateMenuBar()

        // Keep the menu bar icon in step with permission changes (granting in System Settings, polling).
        permissionsManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateMenuBar() } }
            .store(in: &cancellables)

        // Turning auto-detection on or off in Settings takes effect immediately.
        appSettings.$autoDetectMeetings
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled { self.callDetector.startDetecting() } else { self.callDetector.stopDetecting() }
            }
            .store(in: &cancellables)

        Task { @MainActor in
            await permissionsManager.refreshAllAsync()
            updateMenuBar()

            // Ask for permissions once, on first launch. Later launches only check, so nothing re-prompts.
            if !appState.hasCompletedOnboarding {
                if permissionsManager.microphoneState == .unknown {
                    await permissionsManager.requestMicrophone()
                }
                if permissionsManager.speechRecognitionState == .unknown {
                    await permissionsManager.requestSpeechRecognition()
                }
                if permissionsManager.calendarState == .unknown {
                    await permissionsManager.requestCalendar()
                }
                if permissionsManager.screenRecordingState != .granted {
                    permissionsManager.requestScreenRecording()
                }
                appState.completeOnboarding()
                await permissionsManager.refreshAllAsync()
                updateMenuBar()
            }

            // Re-check periodically so the UI updates when the user grants access in System Settings.
            if !permissionsManager.allRequiredPermissionsGranted {
                permissionsManager.startPeriodicRefresh(interval: 3.0)
            }

            // Detection timers need the main run loop, so this must run on the main thread.
            if appSettings.autoDetectMeetings {
                callDetector.startDetecting()
            }
        }
    }

    /// Call on app quit. Stops a recording in progress and waits until the file and transcript are finalized.
    @MainActor
    public func shutdown() async {
        callDetector.stopDetecting()
        permissionsManager.stopPeriodicRefresh()
        if isStartingRecording { stopRequestedDuringStart = true }
        while isStartingRecording { try? await Task.sleep(nanoseconds: 100_000_000) }
        if recordingCoordinator != nil { await stopRecording(runProcessing: false) }
    }

    /// Fire-and-forget variant kept for callers that cannot await.
    public func stop() {
        Task { @MainActor in await shutdown() }
    }

    // MARK: - Manual Recording Toggle

    /// Toggle recording on/off (menu bar button, live window button)
    public func toggleRecording() {
        Task { @MainActor in
            if isStartingRecording {
                stopRequestedDuringStart = true
            } else if appState.isRecording {
                await stopRecording()
            } else {
                await startRecording(title: "Recording")
            }
        }
    }

    /// True while a recording is being started or is running.
    @MainActor public var isRecordingOrStarting: Bool { isStartingRecording || appState.isRecording }

    /// Whether quitting now would cut off a recording (main thread only). Quit must call `shutdown()` first.
    public var needsShutdownBeforeQuit: Bool { isStartingRecording || recordingCoordinator != nil }

    // MARK: - MeetingDetectorDelegate

    public func meetingDidStart(app: MeetingApp, title: String) {
        eventBus.publish(.meetingDetected(app: app.rawValue, title: title))
        Task { @MainActor in
            guard appSettings.autoDetectMeetings, !isRecordingOrStarting else { return }
            await startRecording(title: title, app: app, byDetection: true)
        }
    }

    public func meetingDidEnd(app: MeetingApp, duration: TimeInterval) {
        eventBus.publish(.meetingEnded(app: app.rawValue, duration: duration))
        Task { @MainActor in
            // Only auto-stop what auto-detection started; a manual recording is the user's to stop.
            guard appSettings.autoDetectMeetings, recordingStartedByDetection else { return }
            if isStartingRecording { stopRequestedDuringStart = true; return }
            guard appState.isRecording else { return }
            await stopRecording()
        }
    }

    // MARK: - Recording

    @MainActor
    private func startRecording(title requestedTitle: String, app requestedApp: MeetingApp? = nil,
                                byDetection: Bool = false) async {
        guard !isStartingRecording, recordingCoordinator == nil else { return }
        // A manual start during a call is labelled with the app that is on the call.
        let current = requestedApp == nil ? callDetector.currentCallApp() : nil
        let app = requestedApp ?? current?.app ?? .manual
        // A calendar event in progress gives the real meeting name, its times and attendees.
        let meeting = calendarMeeting(at: Date(), app: app == .manual ? nil : app)
        let title = meeting?.title ?? current?.title ?? requestedTitle
        guard permissionsManager.allRequiredPermissionsGranted else {
            appState.setError("Permissions not granted")
            updateMenuBar()
            return
        }
        isStartingRecording = true
        recordingStartedByDetection = byDetection
        appState.isStartingRecording = true
        stopRequestedDuringStart = false
        defer { isStartingRecording = false; appState.isStartingRecording = false }

        let config = appSettings.buildRecordingConfiguration()
        let coordinator = RecordingCoordinator(configuration: config)

        // Create storage folder
        let folder: URL
        do {
            folder = try recordingStorage.createMeetingFolder(
                app: app.name,
                title: title,
                date: Date()
            )
        } catch {
            appState.setError("Failed to create recording folder: \(error.localizedDescription)")
            updateMenuBar()
            return
        }

        let outputURL = recordingStorage.recordingURL(in: folder)

        let record = MeetingRecord(
            meetingApp: app.name,
            meetingTitle: title,
            startDate: Date(),
            folderPath: folder.path
        )

        do {
            try recordingDatabase.save(record)
        } catch {
            appState.setError("Failed to save meeting record: \(error.localizedDescription)")
            updateMenuBar()
            return
        }
        self.recordingCoordinator = coordinator
        self.currentRecord = record
        mirrorToStore(record)
        currentApp = app
        currentCalendarMeeting = meeting
        saveMeetingDetails(for: record, app: app, meeting: meeting)

        // RecordingCoordinator calls these from background threads; UI state and timers belong on main.
        coordinator.onRecordingStarted = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.appState.startRecording(app: app)
                self.eventBus.publish(.recordingStarted(eventID: record.id))
                if self.appSettings.shouldAutoOpenLiveWindow { self.liveWindowRequests.send() }
                self.updateMenuBar()
            }
        }
        coordinator.onError = { [weak self] error in
            DispatchQueue.main.async {
                self?.appState.setError(error.localizedDescription)
                self?.updateMenuBar()
            }
        }

        // Live transcription starts alongside capture rather than before it: the engines buffer early audio,
        // and Whisper loads in the background, so the first seconds of the meeting are not lost.
        await prepareLiveTranscription(for: record, coordinator: coordinator)

        await coordinator.startRecording(outputURL: outputURL)

        guard coordinator.isRecording else {
            // Capture failed to start: release everything this attempt created.
            logger.error(.capture, "Recording did not start; cleaning up")
            coordinator.onLiveAudio = nil
            await stopLiveSession()
            recordingCoordinator = nil
            currentRecord = nil
            try? recordingDatabase.delete(id: record.id)
            try? store?.deleteEvent(id: record.id)
            try? recordingStorage.deleteRecording(at: folder)
            updateMenuBar()
            return
        }

        if stopRequestedDuringStart {
            stopRequestedDuringStart = false
            isStartingRecording = false
            // Let the main-queue started callback run first so the state machine is in .recording.
            await Task.yield()
            DispatchQueue.main.async { [weak self] in Task { @MainActor in await self?.stopRecording() } }
        }
    }

    /// Optional live transcript. Any failure leaves recording and batch transcription unaffected.
    @MainActor
    private func prepareLiveTranscription(for record: MeetingRecord, coordinator: RecordingCoordinator) async {
        guard appSettings.liveTranscription, #available(macOS 26.0, *) else { return }
        let eventID = record.id
        let session = await LiveTranscriptionSession.makeDefault(eventID: eventID) { [weak self] segment in
            self?.publishLive(segment)
        }
        guard let session else { return }
        liveSession = session
        coordinator.onLiveAudio = { [weak session] buffer, track in session?.append(buffer, track: track) }
        liveStartTask = Task { [weak self] in
            do {
                try await session.start()
            } catch {
                self?.logger.error(.transcription, "Live transcription could not start: \(error)")
                await MainActor.run { coordinator.onLiveAudio = nil }
            }
        }
    }

    @MainActor
    private func stopLiveSession() async {
        await liveStartTask?.value
        liveStartTask = nil
        if let session = liveSession {
            await session.stop()
            liveSession = nil
        }
    }

    /// Live segments go to the bus (UI, extractors) and the store (partials are revised in place by id).
    private func publishLive(_ segment: StoredSegment) {
        eventBus.publish(.transcriptSegment(segment))
        guard let store else { return }
        do {
            // Empty text withdraws a line (an echo of the other side picked up by the mic).
            if segment.text.isEmpty { try store.deleteSegment(id: segment.id); return }
            try store.upsert(segments: [segment])
            if segment.isFinal { liveEventsLock.withLock { _ = eventsWithLiveTranscript.insert(segment.eventID) } }
        } catch {
            logger.error(.store, "Could not store live segment: \(error)")
        }
    }

    @MainActor
    private func stopRecording(runProcessing: Bool = true) async {
        guard let coordinator = recordingCoordinator else { return }
        self.recordingCoordinator = nil

        appState.stopRecording()
        updateMenuBar()

        // Stop capture first, then detach the tap, so the last audio still reaches the transcriber.
        let outputURL = await coordinator.stopRecording()
        coordinator.onLiveAudio = nil
        await stopLiveSession()

        // Update the meeting record
        if var record = currentRecord {
            // No calendar match at the start (joined very early, or access granted mid-call): try the middle.
            if currentCalendarMeeting == nil {
                let middle = record.startDate.addingTimeInterval(Date().timeIntervalSince(record.startDate) / 2)
                if let meeting = calendarMeeting(at: middle, app: currentApp == .manual ? nil : currentApp) {
                    currentCalendarMeeting = meeting
                    record.meetingTitle = meeting.title
                    saveMeetingDetails(for: record, app: currentApp, meeting: meeting)
                }
            }
            record.endDate = Date()
            if let start = record.startDate as Date? {
                record.duration = Date().timeIntervalSince(start)
            }
            try? recordingDatabase.update(record)
            self.currentRecord = record
            mirrorToStore(record)
            eventBus.publish(.recordingStopped(eventID: record.id, duration: record.duration ?? 0))

            // Start post-processing if enabled and recording file is valid
            if runProcessing, appSettings.autoTranscribe, let url = outputURL {
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
                if fileSize > 1000 {
                    // Check file is a valid MP4 (has moov atom)
                    let asset = AVURLAsset(url: url)
                    let tracks = try? await asset.loadTracks(withMediaType: .audio)
                    if tracks != nil && !(tracks?.isEmpty ?? true) {
                        await runPostProcessing(record: record)
                    } else {
                        appState.setProcessingError("Recording has no audio track — was the recording too short?")
                    }
                } else {
                    appState.setProcessingError("Recording file is too small or empty — try recording for longer")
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
                    self?.eventBus.publish(.processingStateChanged(eventID: record.id, state: .transcribing))
                case .summarizing:
                    self?.appState.updateProcessingStatus(.summarizing)
                    self?.eventBus.publish(.processingStateChanged(eventID: record.id, state: .summarizing))
                case .completed:
                    self?.appState.updateProcessingStatus(.done)
                case .failed(let msg):
                    self?.appState.setProcessingError(msg)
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
        mirrorToStore(updatedRecord)
        if let segments = result.transcription?.segments {
            storeSegments(segments, for: updatedRecord)
        }
        eventBus.publish(.processingStateChanged(eventID: record.id, state: updatedRecord.processingState))
        // A new meeting may have started while this one was processing; leave its record alone.
        if currentRecord?.id == record.id { self.currentRecord = nil }
        updateMenuBar()
    }

    // MARK: - Calendar and meeting details

    /// The calendar event this call belongs to, if calendar access is granted and one matches.
    @MainActor
    private func calendarMeeting(at time: Date, app: MeetingApp?) -> CalendarMeeting? {
        guard permissionsManager.calendarState == .granted else { return nil }
        let events = calendar.events(from: time.addingTimeInterval(-CalendarMatcher.lateEnd),
                                     to: time.addingTimeInterval(CalendarMatcher.earlyJoin))
        return CalendarMatcher.bestMatch(events, at: time, app: app)
    }

    /// Stores the app, time zone, scheduled times, link and attendees, and updates the window's meeting line.
    @MainActor
    private func saveMeetingDetails(for record: MeetingRecord, app: MeetingApp, meeting: CalendarMeeting?) {
        let details = MeetingDetails(appBundleID: app.bundleID,
                                     timeZone: meeting?.timeZone ?? TimeZone.current.identifier,
                                     scheduledStart: meeting?.start, scheduledEnd: meeting?.end,
                                     calendarEventID: meeting?.id, location: meeting?.place)
        var names: [String] = []
        if let store {
            do {
                try store.setMeetingDetails(details, eventID: record.id)
                if let meeting {
                    names = try store.setAttendees(meeting.attendees, eventID: record.id).map(\.person.name)
                }
            } catch {
                logger.error(.store, "Could not save meeting details for \(record.id): \(error)")
            }
        }
        appState.currentMeeting = MeetingSummary(title: record.meetingTitle, appName: app.name,
                                                 scheduledStart: meeting?.start, scheduledEnd: meeting?.end,
                                                 attendeeNames: names)
        logger.info(.app, "Meeting details: app \(app.name), calendar match \(meeting == nil ? "none" : "found"), \(names.count) attendees")
    }

    // MARK: - Unified store

    /// Opens the default on-disk store. Returns nil (and logs) rather than crashing on failure.
    public static func openDefaultStore() -> UnifiedStore? {
        do {
            return try UnifiedStore(path: UnifiedStore.defaultURL().path)
        } catch {
            AppLogger.shared.error(.store, "Could not open unified store: \(error)")
            return nil
        }
    }

    /// Dual-write during the transition: the JSON database still drives the UI,
    /// the unified store receives the same events.
    private func mirrorToStore(_ record: MeetingRecord) {
        guard let store else { return }
        do {
            try store.upsert(TimelineEvent(meetingRecord: record))
        } catch {
            logger.error(.store, "Could not mirror meeting \(record.id) to store: \(error)")
        }
    }

    private func storeSegments(_ segments: [TranscriptSegment], for record: MeetingRecord) {
        guard let store else { return }
        guard !liveEventsLock.withLock({ eventsWithLiveTranscript.contains(record.id) }) else {
            logger.info(.store, "Keeping live transcript for \(record.id); skipping batch copy")
            return
        }
        let stored = segments.map {
            StoredSegment(eventID: record.id, startTime: $0.startTime, endTime: $0.endTime,
                          text: $0.text, speaker: nil, isFinal: true)
        }
        do {
            try store.upsert(segments: stored)
        } catch {
            logger.error(.store, "Could not store transcript for \(record.id): \(error)")
        }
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
        try? store?.deleteEvent(id: record.id)
    }
}
