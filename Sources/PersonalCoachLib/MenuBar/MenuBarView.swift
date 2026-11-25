import SwiftUI

/// Main menu bar popover view
public struct MenuBarView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var permissionsManager: PermissionsManager
    var onRecordToggle: () -> Void
    var onOpenLiveTranscript: () -> Void
    var onOpenSettings: () -> Void
    var onQuit: () -> Void

    public init(
        appState: AppState,
        permissionsManager: PermissionsManager,
        onRecordToggle: @escaping () -> Void = {},
        onOpenLiveTranscript: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {},
        onQuit: @escaping () -> Void = {}
    ) {
        self.appState = appState
        self.permissionsManager = permissionsManager
        self.onRecordToggle = onRecordToggle
        self.onOpenLiveTranscript = onOpenLiveTranscript
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Status header
            statusSection

            Divider()

            // Permissions warning if needed
            if !permissionsManager.allRequiredPermissionsGranted {
                permissionsWarningSection
                Divider()
            }

            // Error display
            if let error = appState.lastError {
                errorSection(error)
                Divider()
            }

            // Record button
            recordButton

            Divider()

            // Bottom actions
            bottomActions
        }
        .padding(12)
        .frame(width: 280)
    }

    // MARK: - Sections

    private var statusSection: some View {
        HStack {
            Image(systemName: statusIcon)
                .foregroundColor(statusColor)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("PersonalCoach")
                    .font(.headline)
                Text(appState.statusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
    }

    private var permissionsWarningSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Permissions Required", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(.orange)
            Text("\(permissionsManager.pendingRequiredCount) permission(s) needed before recording.")
                .font(.caption2)
                .foregroundColor(.secondary)
            Button("Grant access…") {
                if permissionsManager.screenRecordingState != .granted {
                    permissionsManager.requestScreenRecording()
                } else {
                    permissionsManager.openMicrophoneSettings()
                }
            }
            .font(.caption)
            .buttonStyle(.link)
        }
    }

    private func errorSection(_ error: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundColor(.red)
            Text(error)
                .font(.caption)
                .foregroundColor(.red)
                .lineLimit(2)
        }
    }

    private var recordButton: some View {
        Button(action: onRecordToggle) {
            HStack {
                Image(systemName: appState.isRecording ? "stop.circle.fill" : "record.circle.fill")
                    .foregroundColor(appState.isRecording ? .red : .primary)
                Text(recordButtonTitle)
                Spacer()
                if appState.isRecording {
                    Text(appState.formattedDuration)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
            }
        }
        .disabled(!permissionsManager.allRequiredPermissionsGranted || appState.recordingState == .stopping || appState.recordingState == .processing)
        .keyboardShortcut("r", modifiers: [.command, .shift])
    }

    private var bottomActions: some View {
        VStack(spacing: 4) {
            Button(action: onOpenLiveTranscript) {
                HStack {
                    Image(systemName: "text.bubble")
                    Text("Live Transcript")
                    Spacer()
                }
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])

            Button(action: onOpenSettings) {
                HStack {
                    Image(systemName: "gear")
                    Text("Settings…")
                    Spacer()
                }
            }
            .keyboardShortcut(",", modifiers: .command)

            Button(action: onQuit) {
                HStack {
                    Image(systemName: "power")
                    Text("Quit PersonalCoach")
                    Spacer()
                }
            }
            .keyboardShortcut("q", modifiers: .command)
        }
    }

    // MARK: - Computed Properties

    public var statusIcon: String {
        switch appState.recordingState {
        case .idle: return "circle.fill"
        case .recording: return "record.circle.fill"
        case .stopping: return "stop.circle"
        case .processing: return "gear.badge.checkmark"
        }
    }

    public var statusColor: Color {
        switch appState.recordingState {
        case .idle: return .green
        case .recording: return .red
        case .stopping: return .orange
        case .processing: return .blue
        }
    }

    public var recordButtonTitle: String {
        switch appState.recordingState {
        case .idle: return "Start Recording"
        case .recording: return "Stop Recording"
        case .stopping: return "Stopping…"
        case .processing: return "Processing…"
        }
    }
}
