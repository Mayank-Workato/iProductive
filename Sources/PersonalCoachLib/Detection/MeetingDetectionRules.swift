import Foundation

/// Configurable rules for detecting active meetings by window title patterns
public struct MeetingDetectionRules: Equatable, Sendable {
    /// Bundle identifier for MS Teams
    public let teamsBundleID: String

    /// Window title patterns that indicate an active Teams meeting
    public let teamsActiveMeetingPatterns: [String]

    /// Debounce interval: wait this long before confirming a meeting started (seconds)
    public let debounceInterval: TimeInterval

    /// Grace period: wait this long before confirming a meeting ended (seconds)
    public let gracePeriod: TimeInterval

    /// Polling interval for window title checks (seconds)
    public let pollingInterval: TimeInterval

    /// Window title substrings that indicate the Teams call controls window
    /// (always present during any active call regardless of title)
    public let teamsCallControlPatterns: [String]

    public init(
        teamsBundleID: String = "com.microsoft.teams2",
        teamsActiveMeetingPatterns: [String] = ["Meeting with", "| Call", "| Meeting"],
        teamsCallControlPatterns: [String] = ["Call controls", "Meeting controls", "\u{200E}"],
        debounceInterval: TimeInterval = 5.0,
        gracePeriod: TimeInterval = 10.0,
        pollingInterval: TimeInterval = 2.0
    ) {
        self.teamsBundleID = teamsBundleID
        self.teamsActiveMeetingPatterns = teamsActiveMeetingPatterns
        self.teamsCallControlPatterns = teamsCallControlPatterns
        self.debounceInterval = debounceInterval
        self.gracePeriod = gracePeriod
        self.pollingInterval = pollingInterval
    }

    /// Check if a window title matches any active meeting pattern.
    /// Uses both explicit meeting title patterns and Teams call control window patterns
    /// to detect any call regardless of its title.
    public func matchesMeetingTitle(_ title: String) -> Bool {
        // Check explicit meeting title patterns
        for pattern in teamsActiveMeetingPatterns {
            if title.localizedCaseInsensitiveContains(pattern) {
                return true
            }
        }
        // Check call control window patterns (present during any active call)
        for pattern in teamsCallControlPatterns {
            if title.localizedCaseInsensitiveContains(pattern) {
                return true
            }
        }
        return false
    }

    /// Default rules
    public static let `default` = MeetingDetectionRules()
}
