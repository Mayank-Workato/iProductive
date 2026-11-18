import Foundation

/// Represents the visual state of the menu bar icon
public enum MenuBarIconState: String, Equatable, Sendable {
    case idle
    case recording
    case processing
    case error
    case permissionRequired

    /// SF Symbol name for this state
    public var symbolName: String {
        switch self {
        case .idle:
            return "record.circle"
        case .recording:
            return "record.circle.fill"
        case .processing:
            return "gear.badge.checkmark"
        case .error:
            return "exclamationmark.circle.fill"
        case .permissionRequired:
            return "lock.circle"
        }
    }

    /// Accessibility label for this state
    public var accessibilityLabel: String {
        switch self {
        case .idle:
            return "PersonalCoach — Ready"
        case .recording:
            return "PersonalCoach — Recording"
        case .processing:
            return "PersonalCoach — Processing"
        case .error:
            return "PersonalCoach — Error"
        case .permissionRequired:
            return "PersonalCoach — Permissions Required"
        }
    }
}

/// Manages the menu bar icon state based on AppState and PermissionsManager
public final class MenuBarManager: ObservableObject {
    @Published public var iconState: MenuBarIconState = .idle

    public init() {}

    /// Derive the icon state from the current app state and permissions
    public func update(recordingState: RecordingState, processingStatus: ProcessingStatus, allPermissionsGranted: Bool, hasError: Bool) {
        if !allPermissionsGranted {
            iconState = .permissionRequired
        } else if hasError {
            iconState = .error
        } else {
            switch recordingState {
            case .idle:
                iconState = processingStatus == .failed ? .error : .idle
            case .recording:
                iconState = .recording
            case .stopping, .processing:
                iconState = .processing
            }
        }
    }
}
