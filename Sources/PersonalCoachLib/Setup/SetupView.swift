import SwiftUI

/// Settings → Setup: what this Mac has and what is missing, with a fix for each.
public struct SetupView: View {
    @ObservedObject var setup: SetupStatus
    @ObservedObject var installer: ModelInstaller
    @ObservedObject var permissions: PermissionsManager

    public init(setup: SetupStatus, permissions: PermissionsManager) {
        self.setup = setup
        self.installer = setup.installer
        self.permissions = permissions
    }

    public var body: some View {
        Form {
            Section("This Mac") {
                row(ok: setup.isAppleSilicon && setup.supportsLiveTranscription,
                    "macOS \(setup.macOSVersion)\(setup.isAppleSilicon ? " · Apple Silicon" : " · Intel")",
                    detail: setup.supportsLiveTranscription ? "Live transcription available"
                        : "Live transcription needs macOS 26; recordings are transcribed after the call")
            }
            Section("Transcription") {
                switch setup.whisperEngine {
                case .bundled: row(ok: true, "Whisper engine", detail: "Included with the app")
                case .homebrew(let path): row(ok: true, "Whisper engine", detail: "Using \(path)")
                case .missing: row(ok: false, "Whisper engine", detail: "Not available; Apple speech is used instead")
                }
                modelRow
                row(ok: true, "Apple speech model", detail: setup.appleSpeechModel)
                HStack {
                    row(ok: true, "Glossary", detail: "\(setup.glossaryTermCount) terms. Names and products spelled correctly in transcripts")
                    Spacer()
                    Button("Edit…") { setup.editGlossary() }
                }
            }
            Section("Permissions") {
                permissionRow("Screen & System Audio Recording", permissions.screenRecordingState) { permissions.openScreenRecordingSettings() }
                permissionRow("Microphone", permissions.microphoneState) { permissions.openMicrophoneSettings() }
                permissionRow("Calendar (optional: titles and attendees)", permissions.calendarState) {
                    if permissions.calendarState == .unknown { Task { await permissions.requestCalendar() } }
                    else { permissions.openCalendarSettings() }
                }
            }
        }
        .padding()
        .onAppear { setup.refresh() }
    }

    @ViewBuilder private var modelRow: some View {
        switch installer.state {
        case .installed:
            row(ok: true, "Whisper model", detail: "Installed (large-v3-turbo)")
        case .missing:
            HStack {
                row(ok: false, "Whisper model", detail: "Not installed: transcripts are less accurate")
                Spacer()
                Button("Download (\(installer.sizeDescription))") { installer.install() }
            }
        case .downloading(let progress):
            HStack {
                row(ok: false, "Whisper model", detail: "Downloading… \(Int(progress * 100))%")
                ProgressView(value: progress).frame(width: 120)
                Button("Cancel") { installer.cancel() }
            }
        case .verifying:
            row(ok: false, "Whisper model", detail: "Checking the download…")
        case .failed(let why):
            HStack {
                row(ok: false, "Whisper model", detail: "Download failed: \(why)")
                Spacer()
                Button("Retry") { installer.install() }
            }
        }
    }

    private func row(ok: Bool, _ title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundColor(ok ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundColor(.secondary)
            }
        }
    }

    private func permissionRow(_ title: String, _ state: PermissionState, open: @escaping () -> Void) -> some View {
        HStack {
            row(ok: state == .granted, title, detail: state == .granted ? "Allowed" : (state == .unknown ? "Not asked yet" : "Not allowed"))
            Spacer()
            if state != .granted { Button(state == .unknown ? "Allow…" : "Open Settings…", action: open) }
        }
    }
}
