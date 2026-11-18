import Foundation
import ServiceManagement

/// Protocol for launch-at-login management (testable)
public protocol LaunchAtLoginManaging {
    var isEnabled: Bool { get }
    func enable() throws
    func disable() throws
}

/// Manages launch-at-login using SMAppService (macOS 13+)
public final class LaunchAtLoginManager: LaunchAtLoginManaging {
    public init() {}

    public var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public func enable() throws {
        try SMAppService.mainApp.register()
    }

    public func disable() throws {
        try SMAppService.mainApp.unregister()
    }
}
