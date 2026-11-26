import Foundation

/// Central settings model backed by UserDefaults
public final class AppSettings: ObservableObject {
    private let defaults: UserDefaults
    private let keychainService: KeychainServiceProtocol

    // MARK: - Recording Settings

    @Published public var videoQuality: Double {
        didSet { defaults.set(videoQuality, forKey: Keys.videoQuality) }
    }

    @Published public var fps: Int {
        didSet { defaults.set(fps, forKey: Keys.fps) }
    }

    @Published public var captureSystemAudio: Bool {
        didSet { defaults.set(captureSystemAudio, forKey: Keys.captureSystemAudio) }
    }

    @Published public var captureMicrophone: Bool {
        didSet { defaults.set(captureMicrophone, forKey: Keys.captureMicrophone) }
    }

    @Published public var outputDirectory: String {
        didSet { defaults.set(outputDirectory, forKey: Keys.outputDirectory) }
    }

    // MARK: - Detection Settings

    @Published public var autoDetectMeetings: Bool {
        didSet { defaults.set(autoDetectMeetings, forKey: Keys.autoDetectMeetings) }
    }

    @Published public var detectionDebounceSeconds: Double {
        didSet { defaults.set(detectionDebounceSeconds, forKey: Keys.detectionDebounce) }
    }

    @Published public var detectionGracePeriodSeconds: Double {
        didSet { defaults.set(detectionGracePeriodSeconds, forKey: Keys.detectionGracePeriod) }
    }

    /// Apps that never start a recording automatically (bundle identifiers).
    @Published public var ignoredCallAppIDs: [String] {
        didSet { defaults.set(ignoredCallAppIDs, forKey: Keys.ignoredCallAppIDs) }
    }

    /// Apps seen using the microphone (bundle identifier → name), listed in Settings → Detection.
    @Published public var seenCallApps: [String: String] {
        didSet { defaults.set(seenCallApps, forKey: Keys.seenCallApps) }
    }

    public func recordSeenCallApp(_ app: MeetingApp) {
        guard let id = app.bundleID, seenCallApps[id] == nil else { return }
        seenCallApps[id] = app.name
    }

    public func setCallApp(_ bundleID: String, ignored: Bool) {
        var set = Set(ignoredCallAppIDs)
        if ignored { set.insert(bundleID) } else { set.remove(bundleID) }
        ignoredCallAppIDs = set.sorted()
    }

    // MARK: - Transcription Settings

    @Published public var transcriptionEngine: TranscriptionEngine {
        didSet { defaults.set(transcriptionEngine.rawValue, forKey: Keys.transcriptionEngine) }
    }

    @Published public var autoTranscribe: Bool {
        didSet { defaults.set(autoTranscribe, forKey: Keys.autoTranscribe) }
    }

    /// Live transcription during recording (Apple SpeechAnalyzer, revised by Whisper when installed).
    @Published public var liveTranscription: Bool {
        didSet { defaults.set(liveTranscription, forKey: Keys.liveTranscription) }
    }

    /// Open the Live Transcript window when a recording starts (only has an effect with live transcription on).
    @Published public var autoOpenLiveWindow: Bool {
        didSet { defaults.set(autoOpenLiveWindow, forKey: Keys.autoOpenLiveWindow) }
    }

    /// True when starting a recording should bring up the live window.
    public var shouldAutoOpenLiveWindow: Bool { liveTranscription && autoOpenLiveWindow }

    // MARK: - Summarization Settings

    @Published public var autoSummarize: Bool {
        didSet { defaults.set(autoSummarize, forKey: Keys.autoSummarize) }
    }

    // MARK: - General Settings

    @Published public var launchAtLogin: Bool {
        didSet { defaults.set(launchAtLogin, forKey: Keys.launchAtLogin) }
    }

    @Published public var showNotifications: Bool {
        didSet { defaults.set(showNotifications, forKey: Keys.showNotifications) }
    }

    public init(defaults: UserDefaults = .standard, keychainService: KeychainServiceProtocol? = nil) {
        self.defaults = defaults
        self.keychainService = keychainService ?? KeychainService()

        // Load from UserDefaults with defaults
        self.videoQuality = defaults.object(forKey: Keys.videoQuality) as? Double ?? 0.7
        self.fps = defaults.object(forKey: Keys.fps) as? Int ?? 30
        self.captureSystemAudio = defaults.object(forKey: Keys.captureSystemAudio) as? Bool ?? true
        self.captureMicrophone = defaults.object(forKey: Keys.captureMicrophone) as? Bool ?? true
        self.autoDetectMeetings = defaults.object(forKey: Keys.autoDetectMeetings) as? Bool ?? true
        self.detectionDebounceSeconds = defaults.object(forKey: Keys.detectionDebounce) as? Double ?? 5.0
        self.detectionGracePeriodSeconds = defaults.object(forKey: Keys.detectionGracePeriod) as? Double ?? 10.0
        self.transcriptionEngine = TranscriptionEngine(
            rawValue: defaults.string(forKey: Keys.transcriptionEngine) ?? ""
        ) ?? .whisper
        self.ignoredCallAppIDs = defaults.stringArray(forKey: Keys.ignoredCallAppIDs) ?? []
        self.seenCallApps = defaults.dictionary(forKey: Keys.seenCallApps) as? [String: String] ?? [:]
        self.autoTranscribe = defaults.object(forKey: Keys.autoTranscribe) as? Bool ?? true
        self.liveTranscription = defaults.object(forKey: Keys.liveTranscription) as? Bool ?? false
        self.autoOpenLiveWindow = defaults.object(forKey: Keys.autoOpenLiveWindow) as? Bool ?? true
        self.autoSummarize = defaults.object(forKey: Keys.autoSummarize) as? Bool ?? true
        self.launchAtLogin = defaults.object(forKey: Keys.launchAtLogin) as? Bool ?? false
        self.showNotifications = defaults.object(forKey: Keys.showNotifications) as? Bool ?? true

        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let defaultOutputDir = docsDir.appendingPathComponent("MeetingRecordings").path
        self.outputDirectory = defaults.string(forKey: Keys.outputDirectory) ?? defaultOutputDir
    }

    /// Build a RecordingConfiguration from current settings
    public func buildRecordingConfiguration() -> RecordingConfiguration {
        RecordingConfiguration(
            fps: fps,
            videoQuality: videoQuality,
            captureSystemAudio: captureSystemAudio,
            captureMicrophone: captureMicrophone
        )
    }

    /// Reset all settings to defaults
    public func resetToDefaults() {
        videoQuality = 0.7
        fps = 30
        captureSystemAudio = true
        captureMicrophone = true
        autoDetectMeetings = true
        detectionDebounceSeconds = 5.0
        detectionGracePeriodSeconds = 10.0
        transcriptionEngine = .whisper
        autoTranscribe = true
        liveTranscription = false
        autoOpenLiveWindow = true
        autoSummarize = true
        launchAtLogin = false
        showNotifications = true

        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        outputDirectory = docsDir.appendingPathComponent("MeetingRecordings").path
    }

    // MARK: - API Key Management

    public func getAPIKey() -> String? {
        try? keychainService.get(key: Keys.apiKey)
    }

    public func setAPIKey(_ key: String) throws {
        try keychainService.set(key: Keys.apiKey, value: key)
    }

    public func deleteAPIKey() throws {
        try keychainService.delete(key: Keys.apiKey)
    }

    public var hasAPIKey: Bool {
        (try? keychainService.get(key: Keys.apiKey)) != nil
    }

    // MARK: - Keys

    private enum Keys {
        static let videoQuality = "settings.videoQuality"
        static let fps = "settings.fps"
        static let captureSystemAudio = "settings.captureSystemAudio"
        static let captureMicrophone = "settings.captureMicrophone"
        static let outputDirectory = "settings.outputDirectory"
        static let autoDetectMeetings = "settings.autoDetectMeetings"
        static let detectionDebounce = "settings.detectionDebounce"
        static let detectionGracePeriod = "settings.detectionGracePeriod"
        static let transcriptionEngine = "settings.transcriptionEngine"
        static let autoTranscribe = "settings.autoTranscribe"
        static let ignoredCallAppIDs = "settings.ignoredCallAppIDs"
        static let seenCallApps = "settings.seenCallApps"
        static let liveTranscription = "settings.liveTranscription"
        static let autoOpenLiveWindow = "settings.autoOpenLiveWindow"
        static let autoSummarize = "settings.autoSummarize"
        static let launchAtLogin = "settings.launchAtLogin"
        static let showNotifications = "settings.showNotifications"
        static let apiKey = "com.personalcoach.api-key"
    }
}

/// Available transcription engines
public enum TranscriptionEngine: String, CaseIterable, Equatable {
    case whisper = "whisper"
    case appleSpeech = "apple_speech"

    public var displayName: String {
        switch self {
        case .whisper: return "Whisper (Local)"
        case .appleSpeech: return "Apple Speech"
        }
    }
}
