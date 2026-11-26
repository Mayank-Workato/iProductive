import Foundation

/// Known call apps and browsers. Detection works for any app; this list only improves names and
/// lets calendar events be matched by their meeting link.
public enum CallApps {
    public struct Known {
        public let name: String
        /// Substrings of a meeting link or calendar location that belong to this service.
        public let linkHints: [String]
    }

    public static let apps: [String: Known] = [
        "us.zoom.xos": Known(name: "Zoom", linkHints: ["zoom.us", "zoomgov.com"]),
        "com.amazon.Amazon-Chime": Known(name: "Amazon Chime", linkHints: ["chime.aws", "chime.amazon"]),
        "com.microsoft.teams2": Known(name: "Microsoft Teams", linkHints: ["teams.microsoft.com", "teams.live.com"]),
        "com.microsoft.teams": Known(name: "Microsoft Teams", linkHints: ["teams.microsoft.com", "teams.live.com"]),
        "com.tinyspeck.slackmacgap": Known(name: "Slack", linkHints: ["slack.com"]),
        "Cisco-Systems.Spark": Known(name: "Webex", linkHints: ["webex.com"]),
        "com.cisco.webexmeetingsapp": Known(name: "Webex", linkHints: ["webex.com"]),
        "com.apple.FaceTime": Known(name: "FaceTime", linkHints: ["facetime.apple.com"]),
        "com.hnc.Discord": Known(name: "Discord", linkHints: ["discord.com", "discord.gg"]),
        "net.whatsapp.WhatsApp": Known(name: "WhatsApp", linkHints: ["whatsapp.com"]),
    ]

    /// Browsers host Google Meet, and the web versions of Chime, Zoom and Teams.
    public static let browsers: [String: String] = [
        "com.google.Chrome": "Google Chrome",
        "com.apple.Safari": "Safari",
        "com.microsoft.edgemac": "Microsoft Edge",
        "org.mozilla.firefox": "Firefox",
        "company.thebrowser.Browser": "Arc",
        "com.brave.Browser": "Brave",
        "com.vivaldi.Vivaldi": "Vivaldi",
        "com.operasoftware.Opera": "Opera",
    ]

    /// Web meeting services, recognised from a browser window title or a calendar link.
    public static let webServices: [(name: String, titleHints: [String], linkHints: [String])] = [
        ("Google Meet", ["Meet - ", "Meet – ", "Google Meet"], ["meet.google.com"]),
        ("Amazon Chime", ["Amazon Chime", "Chime"], ["chime.aws", "chime.amazon"]),
        ("Zoom", ["Zoom"], ["zoom.us"]),
        ("Microsoft Teams", ["Microsoft Teams"], ["teams.microsoft.com", "teams.live.com"]),
        ("Webex", ["Webex"], ["webex.com"]),
    ]

    public static func isBrowser(_ bundleID: String?) -> Bool {
        bundleID.map { browsers[$0] != nil } ?? false
    }

    public static func isKnownCallApp(_ bundleID: String?) -> Bool {
        bundleID.map { apps[$0] != nil } ?? false
    }

    /// Link hints for the service behind `app` (used to pick the matching calendar event).
    public static func linkHints(for app: MeetingApp) -> [String] {
        if let id = app.bundleID, let known = apps[id] { return known.linkHints }
        return webServices.first { app.name.hasPrefix($0.name) }?.linkHints ?? []
    }

    /// Name for an app, refined by its window title for browsers: "Google Meet (Google Chrome)".
    public static func displayName(bundleID: String?, appName: String, windowTitle: String?) -> String {
        if let id = bundleID, let known = apps[id] { return known.name }
        if let id = bundleID, let browser = browsers[id] {
            if let title = windowTitle,
               let service = webServices.first(where: { s in s.titleHints.contains { title.contains($0) } }) {
                return "\(service.name) (\(browser))"
            }
            return browser
        }
        return appName
    }

    /// Strips browser and recording-indicator noise from a window title.
    /// "Meet - abc-defg-hij - Camera and microphone recording - Google Chrome - Work" → "Meet - abc-defg-hij"
    public static func cleanTitle(_ raw: String) -> String {
        let noise = Set(browsers.values) .union([
            "Camera and microphone recording", "Microphone recording", "Camera recording", "Audio playing",
            "Google Chrome", "Mozilla Firefox", "High memory usage",
        ])
        var parts = raw.components(separatedBy: " - ").flatMap { $0.components(separatedBy: " — ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // Drop trailing noise; Chrome also appends the profile name after the browser name.
        while let last = parts.last, parts.count > 1,
              noise.contains(last) || (parts.count >= 2 && noise.contains(parts[parts.count - 2])) {
            parts.removeLast()
        }
        parts.removeAll { noise.contains($0) }
        let title = parts.joined(separator: " - ")
        return title.isEmpty ? raw : title
    }
}
