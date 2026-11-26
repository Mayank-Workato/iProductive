import SwiftUI

/// Main settings window with tabs
public struct SettingsView: View {
    @ObservedObject public var settings: AppSettings
    private let setup: SetupStatus?
    private let permissions: PermissionsManager?
    @State private var tab: Tab = .recording

    enum Tab: String, CaseIterable, Identifiable {
        case setup = "Setup", recording = "Recording", detection = "Detection", transcription = "Transcription", api = "API", general = "General"
        var id: String { rawValue }
    }

    public init(settings: AppSettings, setup: SetupStatus? = nil, permissions: PermissionsManager? = nil) {
        self.settings = settings
        self.setup = setup
        self.permissions = permissions
        _tab = State(initialValue: setup != nil && permissions != nil ? .setup : .recording)
    }

    private var tabs: [Tab] { Tab.allCases.filter { $0 != .setup || (setup != nil && permissions != nil) } }

    // Tabs are a segmented control inside the content. A TabView in a plain Window puts its tabs in the
    // toolbar, where macOS 26 collapses them into a ">>" overflow menu at this width.
    public var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $tab) {
                ForEach(tabs) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 8)

            Group {
                switch tab {
                case .setup:
                    if let setup, let permissions { SetupView(setup: setup, permissions: permissions) }
                case .recording: RecordingSettingsView(settings: settings)
                case .detection: DetectionSettingsView(settings: settings)
                case .transcription: TranscriptionSettingsView(settings: settings)
                case .api: APISettingsView(settings: settings)
                case .general: GeneralSettingsView(settings: settings)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: 600, height: 460)
    }
}

/// Recording quality and source settings
public struct RecordingSettingsView: View {
    @ObservedObject public var settings: AppSettings

    public init(settings: AppSettings) {
        self.settings = settings
    }

    public var body: some View {
        Form {
            Section("Video Quality") {
                Slider(value: $settings.videoQuality, in: 0.1...1.0, step: 0.1) {
                    Text("Quality: \(qualityLabel)")
                }
                Picker("Frame Rate", selection: $settings.fps) {
                    Text("15 fps").tag(15)
                    Text("24 fps").tag(24)
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
            }

            Section("Audio Sources") {
                Toggle("Capture System Audio", isOn: $settings.captureSystemAudio)
                Toggle("Capture Microphone", isOn: $settings.captureMicrophone)
            }

            Section("Output") {
                HStack {
                    Text(settings.outputDirectory)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose...") {
                        chooseOutputDirectory()
                    }
                }
            }
        }
        .padding()
    }

    public var qualityLabel: String {
        if settings.videoQuality <= 0.3 { return "Low" }
        if settings.videoQuality <= 0.6 { return "Medium" }
        if settings.videoQuality <= 0.8 { return "High" }
        return "Maximum"
    }

    private func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settings.outputDirectory = url.path
        }
    }
}

/// Meeting detection settings
public struct DetectionSettingsView: View {
    @ObservedObject public var settings: AppSettings

    public init(settings: AppSettings) {
        self.settings = settings
    }

    public var body: some View {
        Form {
            Section("Auto-Detection") {
                Toggle("Record calls automatically", isOn: $settings.autoDetectMeetings)
                Text("Starts when an app uses the microphone and plays audio for a few seconds: Zoom, Amazon Chime, Google Meet in a browser, Teams, Slack, FaceTime and others.")
                    .font(.caption).foregroundColor(.secondary)
            }

            Section("Apps") {
                if settings.seenCallApps.isEmpty {
                    Text("Apps appear here after they use the microphone.")
                        .font(.caption).foregroundColor(.secondary)
                } else {
                    ForEach(settings.seenCallApps.sorted { $0.value < $1.value }, id: \.key) { id, name in
                        Toggle(name, isOn: Binding(
                            get: { !settings.ignoredCallAppIDs.contains(id) },
                            set: { settings.setCallApp(id, ignored: !$0) }
                        ))
                        .help(id)
                    }
                }
            }

            Section("Timing") {
                HStack {
                    Text("Start delay (seconds)")
                    Spacer()
                    TextField("", value: $settings.detectionDebounceSeconds, format: .number)
                        .frame(width: 60)
                }
                HStack {
                    Text("Stop grace period (seconds)")
                    Spacer()
                    TextField("", value: $settings.detectionGracePeriodSeconds, format: .number)
                        .frame(width: 60)
                }
            }
        }
        .padding()
    }
}

/// Transcription engine settings
public struct TranscriptionSettingsView: View {
    @ObservedObject public var settings: AppSettings

    public init(settings: AppSettings) {
        self.settings = settings
    }

    public var body: some View {
        Form {
            Section("Transcription") {
                Toggle("Live transcription during recording", isOn: $settings.liveTranscription)
                Text("Shows text as people speak in the Live Transcript window. Uses Whisper to correct it when installed.")
                    .font(.caption).foregroundColor(.secondary)
                Toggle("Open Live Transcript window when recording starts", isOn: $settings.autoOpenLiveWindow)
                    .disabled(!settings.liveTranscription)
                Toggle("Auto-transcribe after recording", isOn: $settings.autoTranscribe)
                Picker("Engine", selection: $settings.transcriptionEngine) {
                    ForEach(TranscriptionEngine.allCases, id: \.self) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
            }

            Section("Summarization") {
                Toggle("Auto-summarize after transcription", isOn: $settings.autoSummarize)
                if !settings.hasAPIKey {
                    Text("Claude API key required for summarization")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding()
    }
}

/// API key settings
public struct APISettingsView: View {
    @ObservedObject public var settings: AppSettings
    @State private var apiKeyInput: String = ""
    @State private var showKey: Bool = false
    @State private var statusMessage: String?

    public init(settings: AppSettings) {
        self.settings = settings
    }

    public var body: some View {
        Form {
            Section("Claude API Key") {
                HStack {
                    if showKey {
                        TextField("API Key", text: $apiKeyInput)
                    } else {
                        SecureField("API Key", text: $apiKeyInput)
                    }
                    Button(showKey ? "Hide" : "Show") {
                        showKey.toggle()
                    }
                }

                HStack {
                    Button("Save") {
                        saveAPIKey()
                    }
                    .disabled(apiKeyInput.isEmpty)

                    Button("Delete") {
                        deleteAPIKey()
                    }
                    .disabled(!settings.hasAPIKey)

                    if let status = statusMessage {
                        Text(status)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                if settings.hasAPIKey {
                    Label("API key is stored in Keychain", systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.caption)
                }
            }

            Section("Info") {
                Text("Your API key is stored securely in the macOS Keychain and never sent anywhere except the Anthropic API.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .onAppear {
            if let key = settings.getAPIKey() {
                apiKeyInput = key
            }
        }
    }

    private func saveAPIKey() {
        do {
            try settings.setAPIKey(apiKeyInput)
            statusMessage = "Saved"
        } catch {
            statusMessage = "Save failed"
        }
    }

    private func deleteAPIKey() {
        do {
            try settings.deleteAPIKey()
            apiKeyInput = ""
            statusMessage = "Deleted"
        } catch {
            statusMessage = "Delete failed"
        }
    }
}

/// General app settings
public struct GeneralSettingsView: View {
    @ObservedObject public var settings: AppSettings

    public init(settings: AppSettings) {
        self.settings = settings
    }

    public var body: some View {
        Form {
            Section("Startup") {
                Toggle("Launch at login", isOn: $settings.launchAtLogin)
            }

            Section("Notifications") {
                Toggle("Show notifications", isOn: $settings.showNotifications)
            }

            Section {
                Button("Reset All Settings") {
                    settings.resetToDefaults()
                }
            }
        }
        .padding()
    }
}
