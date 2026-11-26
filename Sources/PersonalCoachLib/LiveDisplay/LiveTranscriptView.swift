import SwiftUI

/// Full-screen friendly live transcript for a second monitor.
public struct LiveTranscriptView: View {
    @ObservedObject var model: LiveTranscriptModel
    @ObservedObject var appState: AppState
    @ObservedObject var permissions: PermissionsManager
    @ObservedObject var settings: AppSettings
    @ObservedObject var installer: ModelInstaller
    var onToggleRecording: () -> Void
    var onOpenSettings: () -> Void
    @AppStorage("live.fontSize") private var fontSize: Double = 28
    @AppStorage("calendar.bannerDismissed") private var calendarBannerDismissed = false

    public init(model: LiveTranscriptModel, appState: AppState, permissions: PermissionsManager,
                settings: AppSettings, installer: ModelInstaller = ModelInstaller(),
                onToggleRecording: @escaping () -> Void = {}, onOpenSettings: @escaping () -> Void = {}) {
        self.installer = installer
        self.model = model
        self.appState = appState
        self.permissions = permissions
        self.settings = settings
        self.onToggleRecording = onToggleRecording
        self.onOpenSettings = onOpenSettings
    }

    public static func color(for speaker: String) -> Color {
        switch speaker {
        case "You": return Color(red: 0.40, green: 0.70, blue: 1.0)
        case "Them": return Color(red: 1.0, green: 0.70, blue: 0.35)
        default: return Color(red: 0.75, green: 0.60, blue: 1.0)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            if let meeting = appState.currentMeeting { meetingLine(meeting) }
            if !permissions.allRequiredPermissionsGranted { permissionBanner }
            if permissions.calendarState != .granted && !calendarBannerDismissed { calendarBanner }
            if !settings.liveTranscription { liveOffBanner }
            if !installer.isInstalled && WhisperServerProcess.binaryPath != nil { modelBanner }
            Divider()
            transcript
        }
        .frame(minWidth: 480, minHeight: 320)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private var recordTitle: String {
        if appState.isStartingRecording { return "Starting…" }
        switch appState.recordingState {
        case .recording: return "Stop"
        case .stopping: return "Stopping…"
        default: return "Record"
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button(action: onToggleRecording) {
                Label(recordTitle, systemImage: appState.recordingState == .recording ? "stop.circle.fill" : "record.circle")
            }
            .buttonStyle(.borderedProminent)
            .tint(appState.recordingState == .recording ? .red : .accentColor)
            .disabled(!permissions.allRequiredPermissionsGranted || appState.recordingState == .stopping)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .help("Start or stop recording (⇧⌘R while this window is focused)")
            HStack(spacing: 8) {
                Circle()
                    .fill(appState.recordingState == .recording ? Color.red : Color.gray)
                    .frame(width: 12, height: 12)
                Text(statusText).font(.headline).monospacedDigit()
            }
            Spacer()
            Button { fontSize = max(14, fontSize - 4) } label: { Text("A−") }
                .help("Smaller text")
            Button { fontSize = min(72, fontSize + 4) } label: { Text("A+") }
                .help("Larger text")
            Button { model.clear() } label: { Image(systemName: "trash") }
                .help("Clear the screen (the saved transcript is kept)")
            Button { model.togglePause() } label: {
                Label(model.state.isPaused ? "Resume" : "Pause",
                      systemImage: model.state.isPaused ? "play.fill" : "pause.fill")
            }
            .keyboardShortcut(.space, modifiers: [])
            .help("Freeze the screen so you can read; recording continues")
            Button(action: onOpenSettings) { Image(systemName: "gearshape") }
                .help("Settings")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var statusText: String {
        switch appState.recordingState {
        case .recording: return "Recording \(appState.formattedDuration)"
        case .processing: return appState.statusText
        case .stopping: return "Stopping…"
        case .idle: return appState.lastError.map { "Error: \($0)" } ?? "Not recording"
        }
    }

    private var permissionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            Text(missingPermissionsText).font(.callout)
            Spacer()
            Button("Grant access…") {
                if permissions.screenRecordingState != .granted { permissions.requestScreenRecording() }
                else { permissions.openMicrophoneSettings() }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.orange.opacity(0.15))
    }

    private var missingPermissionsText: String {
        var missing: [String] = []
        if permissions.screenRecordingState != .granted { missing.append("Screen & System Audio Recording") }
        if permissions.microphoneState != .granted { missing.append("Microphone") }
        return "Recording needs " + missing.joined(separator: " and ") + " access."
    }

    private func meetingLine(_ meeting: MeetingSummary) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "calendar").foregroundColor(.secondary)
            Text(meeting.line).font(.callout).foregroundColor(.secondary).lineLimit(1).truncationMode(.tail)
            Spacer()
        }
        .padding(.horizontal, 16).padding(.bottom, 8)
        .help(meeting.attendeeNames.joined(separator: "\n"))
    }

    private var calendarBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "calendar.badge.plus").foregroundColor(.secondary)
            Text("Allow Calendar access to save each meeting's title, time and attendees.").font(.callout)
            Spacer()
            Button("Not now") { calendarBannerDismissed = true }
            Button("Allow…") {
                if permissions.calendarState == .unknown {
                    Task { await permissions.requestCalendar() }
                } else {
                    permissions.openCalendarSettings()
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.gray.opacity(0.15))
    }

    private var modelBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle").foregroundColor(.secondary)
            switch installer.state {
            case .downloading(let p):
                Text("Downloading the Whisper model… \(Int(p * 100))%").font(.callout)
                ProgressView(value: p).frame(width: 160)
                Spacer()
                Button("Cancel") { installer.cancel() }
            case .verifying:
                Text("Checking the downloaded model…").font(.callout); Spacer()
            case .failed(let why):
                Text("Model download failed: \(why)").font(.callout).lineLimit(1); Spacer()
                Button("Retry") { installer.install() }
            default:
                Text("Download the Whisper model (\(installer.sizeDescription)) for more accurate transcripts.").font(.callout)
                Spacer()
                Button("Download") { installer.install() }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.gray.opacity(0.15))
    }

    private var liveOffBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.bubble").foregroundColor(.secondary)
            Text("Live transcription is off. Recordings are transcribed after they end.").font(.callout)
            Spacer()
            Button("Turn on") { settings.liveTranscription = true }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.gray.opacity(0.15))
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    let lines = model.state.displayedLines
                    if lines.isEmpty { placeholder }
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        VStack(alignment: .leading, spacing: 2) {
                            if index == 0 || lines[index - 1].speaker != line.speaker {
                                Text(line.speaker.uppercased())
                                    .font(.system(size: max(12, fontSize * 0.45), weight: .bold))
                                    .foregroundColor(Self.color(for: line.speaker))
                                    .padding(.top, index == 0 ? 0 : 10)
                            }
                            Text(line.text)
                                .font(.system(size: fontSize))
                                .foregroundColor(line.isFinal ? .white : .white.opacity(0.6))
                                .italic(!line.isFinal)
                                .textSelection(.enabled)
                        }
                        .id(line.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.state.displayedLines) { _, _ in
                guard !model.state.isPaused else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .overlay(alignment: .bottom) { pausedBanner }
        }
    }

    @ViewBuilder private var pausedBanner: some View {
        if model.state.isPaused {
            let n = model.state.hiddenUpdateCount
            Button { model.setPaused(false) } label: {
                Text(n > 0 ? "Paused — \(n) new update\(n == 1 ? "" : "s"). Click to resume"
                           : "Paused. Click to resume")
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .padding(.bottom, 16)
        }
    }

    private var placeholder: some View {
        Text(model.state.isRecording
             ? "Listening…"
             : "Press Record to start. The transcript appears here as people speak.")
            .font(.system(size: max(16, fontSize * 0.6)))
            .foregroundColor(.gray)
    }
}
