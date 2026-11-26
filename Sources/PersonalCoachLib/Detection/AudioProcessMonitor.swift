import Foundation
import AppKit
import CoreAudio
import CoreGraphics
import Darwin

/// One process that Core Audio reports as using audio.
public struct AudioProcessActivity: Equatable {
    public let pid: pid_t
    public let bundleID: String?
    public let usingInput: Bool
    public let usingOutput: Bool

    public init(pid: pid_t, bundleID: String?, usingInput: Bool, usingOutput: Bool) {
        self.pid = pid
        self.bundleID = bundleID
        self.usingInput = usingInput
        self.usingOutput = usingOutput
    }
}

public protocol AudioActivityProviding {
    /// Processes currently using the microphone or speakers.
    func currentActivity() -> [AudioProcessActivity]
}

/// The user-facing app that owns a process (a browser owns its audio helper process).
public struct OwningApp: Equatable, Hashable {
    public let pid: pid_t
    public let bundleID: String?
    public let name: String

    public init(pid: pid_t, bundleID: String?, name: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
    }
}

public protocol AppResolving {
    /// The regular (Dock) app responsible for `pid`, or nil for system daemons and command-line tools.
    func owningApp(of pid: pid_t) -> OwningApp?
}

public protocol WindowTitleProviding {
    /// Titles of the app's on-screen windows, largest first.
    func windowTitles(forPID pid: pid_t) -> [String]
}

// MARK: - Core Audio

/// Reads per-process audio activity from Core Audio (macOS 14.2+). Needs no permission: it reports *that* a
/// process uses the microphone, not what it hears.
public final class CoreAudioProcessMonitor: AudioActivityProviding {
    public init() {}

    public func currentActivity() -> [AudioProcessActivity] {
        guard #available(macOS 14.2, *) else { return [] }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }

        return ids.compactMap { id in
            let input = Self.uint32(id, kAudioProcessPropertyIsRunningInput) != 0
            let output = Self.uint32(id, kAudioProcessPropertyIsRunningOutput) != 0
            guard input || output else { return nil }
            return AudioProcessActivity(pid: Self.pid(id), bundleID: Self.bundleID(id),
                                        usingInput: input, usingOutput: output)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func pid(_ id: AudioObjectID) -> pid_t {
        var address = address(kAudioProcessPropertyPID)
        var value: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : -1
    }

    private static func bundleID(_ id: AudioObjectID) -> String? {
        var address = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() as String?, !string.isEmpty else { return nil }
        return string
    }
}

// MARK: - Owning app

/// Maps a process to its app. Browsers and WebKit play and record audio in helper processes; macOS tracks a
/// "responsible" process for each, which is the app the user sees. Falls back to walking parent processes.
public final class RunningAppResolver: AppResolving {
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private let responsible: ResponsibleFn? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFn.self)
    }()

    public init() {}

    public func owningApp(of pid: pid_t) -> OwningApp? {
        guard pid > 0 else { return nil }
        var candidates: [pid_t] = []
        if let responsible, case let r = responsible(pid), r > 0 { candidates.append(r) }
        candidates.append(pid)
        var current = pid
        for _ in 0..<5 {
            let parent = Self.parentPID(of: current)
            guard parent > 1 else { break }
            candidates.append(parent)
            current = parent
        }
        for candidate in candidates {
            if let app = NSRunningApplication(processIdentifier: candidate), app.activationPolicy == .regular {
                return OwningApp(pid: candidate, bundleID: app.bundleIdentifier,
                                 name: app.localizedName ?? app.bundleIdentifier ?? "App")
            }
        }
        return nil
    }

    private static func parentPID(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return -1 }
        return pid_t(info.pbi_ppid)
    }
}

// MARK: - Window titles

/// Reads window titles from the window server (needs the Screen Recording permission the app already has).
public final class WindowServerTitleProvider: WindowTitleProviding {
    public init() {}

    public func windowTitles(forPID pid: pid_t) -> [String] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let windows = list.filter {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
        }
        func area(_ w: [String: Any]) -> Double {
            guard let b = w[kCGWindowBounds as String] as? [String: Double] else { return 0 }
            return (b["Width"] ?? 0) * (b["Height"] ?? 0)
        }
        let titled = windows.compactMap { w -> (String, Double)? in
            guard let name = w[kCGWindowName as String] as? String, !name.isEmpty else { return nil }
            return (name, area(w))
        }
        return titled.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
