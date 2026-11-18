import Foundation
import AppKit
import CoreGraphics

/// Protocol for monitoring window titles (testable)
public protocol WindowMonitoring: AnyObject {
    func getWindowTitles(forBundleID bundleID: String) -> [String]
}

/// Monitors window titles using CGWindowListCopyWindowInfo
public final class WindowMonitor: WindowMonitoring {

    public init() {}

    /// Get all visible window titles for a given bundle ID
    public func getWindowTitles(forBundleID bundleID: String) -> [String] {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var titles: [String] = []
        for window in windowList {
            guard let ownerName = window[kCGWindowOwnerName as String] as? String,
                  let pid = window[kCGWindowOwnerPID as String] as? Int32 else {
                continue
            }

            // Match by PID → bundle ID
            if let app = NSRunningApplication(processIdentifier: pid),
               app.bundleIdentifier == bundleID,
               let title = window[kCGWindowName as String] as? String,
               !title.isEmpty {
                titles.append(title)
            }
        }

        return titles
    }
}
