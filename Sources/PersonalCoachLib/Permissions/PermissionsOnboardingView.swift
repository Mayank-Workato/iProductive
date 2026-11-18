import SwiftUI

/// First-run onboarding view that guides the user through granting permissions
public struct PermissionsOnboardingView: View {
    @ObservedObject var permissionsManager: PermissionsManager

    public init(permissionsManager: PermissionsManager) {
        self.permissionsManager = permissionsManager
    }

    public var body: some View {
        VStack(spacing: 20) {
            // Header
            header

            // Permission rows
            VStack(spacing: 12) {
                ForEach(permissionsManager.permissionsSummary, id: \.name) { item in
                    PermissionRow(
                        name: item.name,
                        state: item.state,
                        required: item.required,
                        onRequest: { requestPermission(named: item.name) }
                    )
                }
            }

            Divider()

            // Status footer
            footer
        }
        .padding(24)
        .frame(width: 450, height: 380)
        .task {
            await permissionsManager.refreshAllAsync()
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            Image(systemName: "shield.checkered")
                .font(.system(size: 40))
                .foregroundColor(.accentColor)
            Text("Permissions Required")
                .font(.title2)
                .fontWeight(.semibold)
            Text("PersonalCoach needs the following permissions to record your meetings.")
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if permissionsManager.allRequiredPermissionsGranted {
                Label("All required permissions granted!", systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.callout)
            } else {
                Label(
                    "\(permissionsManager.pendingRequiredCount) required permission(s) remaining",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundColor(.orange)
                .font(.callout)
            }

            Button("Refresh Status") {
                Task { await permissionsManager.refreshAllAsync() }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func requestPermission(named name: String) {
        Task {
            switch name {
            case "Microphone":
                await permissionsManager.requestMicrophone()
            case "Screen Recording":
                permissionsManager.openScreenRecordingSettings()
            case "Speech Recognition":
                await permissionsManager.requestSpeechRecognition()
            default:
                break
            }
        }
    }
}

/// A single row displaying a permission's name, status, and action button
struct PermissionRow: View {
    let name: String
    let state: PermissionState
    let required: Bool
    let onRequest: () -> Void

    var body: some View {
        HStack {
            // Status indicator
            Image(systemName: stateIcon)
                .foregroundColor(stateColor)
                .frame(width: 24)

            // Permission info
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(name)
                        .font(.body)
                        .fontWeight(.medium)
                    if required {
                        Text("Required")
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.15))
                            .foregroundColor(.red)
                            .cornerRadius(3)
                    } else {
                        Text("Optional")
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15))
                            .foregroundColor(.secondary)
                            .cornerRadius(3)
                    }
                }
                Text(stateDescription)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            // Action button
            if state != .granted {
                Button(actionTitle) {
                    onRequest()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(state == .restricted)
            }
        }
        .padding(.vertical, 4)
    }

    private var stateIcon: String {
        switch state {
        case .granted: return "checkmark.circle.fill"
        case .denied: return "xmark.circle.fill"
        case .restricted: return "lock.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private var stateColor: Color {
        switch state {
        case .granted: return .green
        case .denied: return .red
        case .restricted: return .orange
        case .unknown: return .secondary
        }
    }

    private var stateDescription: String {
        switch state {
        case .granted: return "Permission granted"
        case .denied: return "Permission denied — open System Settings to grant"
        case .restricted: return "Restricted by system policy"
        case .unknown: return "Not yet requested"
        }
    }

    private var actionTitle: String {
        switch state {
        case .denied: return "Open Settings"
        case .unknown: return "Grant"
        case .restricted: return "Restricted"
        case .granted: return ""
        }
    }
}
