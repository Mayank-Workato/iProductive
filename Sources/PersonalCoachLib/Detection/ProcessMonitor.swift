import Foundation
import AppKit

/// Protocol for monitoring running processes (testable)
public protocol ProcessMonitoring: AnyObject {
    var onAppLaunched: ((String) -> Void)? { get set }
    var onAppTerminated: ((String) -> Void)? { get set }
    func isAppRunning(bundleID: String) -> Bool
    func startMonitoring()
    func stopMonitoring()
}

/// Monitors NSWorkspace for app launch/termination events
public final class ProcessMonitor: ProcessMonitoring {
    public var onAppLaunched: ((String) -> Void)?
    public var onAppTerminated: ((String) -> Void)?

    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?

    public init() {}

    public func isAppRunning(bundleID: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == bundleID
        }
    }

    public func startMonitoring() {
        let center = NSWorkspace.shared.notificationCenter

        launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = app.bundleIdentifier else { return }
            self?.onAppLaunched?(bundleID)
        }

        terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = app.bundleIdentifier else { return }
            self?.onAppTerminated?(bundleID)
        }
    }

    public func stopMonitoring() {
        let center = NSWorkspace.shared.notificationCenter
        if let observer = launchObserver {
            center.removeObserver(observer)
            launchObserver = nil
        }
        if let observer = terminateObserver {
            center.removeObserver(observer)
            terminateObserver = nil
        }
    }

    deinit {
        stopMonitoring()
    }
}
