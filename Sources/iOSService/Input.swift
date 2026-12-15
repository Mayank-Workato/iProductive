import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import PCChannel

/// The dictation key and typing into the app in front.
///
///   topic hotkey {name: "dictation", state: "down"|"up", wall_ms, app}   (⌥Space held / released)
///   hotkey.status -> {registered, key}
///   type.text {text} -> {typed, app, app_name}
///        Types the text into the frontmost app as keyboard input. Needs the Accessibility permission.
final class InputServices: @unchecked Sendable {
    static let keyName = "⌥Space"
    private weak var server: PCServer?
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var isDown = false
    private(set) var registered = false

    func register(_ server: PCServer) {
        self.server = server
        // Carbon hot keys need no permission and report both press and release. A test instance leaves the
        // key to the real one unless PC_HOTKEY is set.
        if !server.paths.testing || ProcessInfo.processInfo.environment["PC_HOTKEY"] != nil {
            DispatchQueue.main.async { self.registered = self.installHotKey() }
        }
        server.handle("hotkey.status") { [self] _, _ in
            (["registered": registered, "key": Self.keyName], Data())
        }
        server.handle("type.text") { body, _ in
            guard let text = body["text"] as? String else { throw PCChannelError("bad_request", "text is required") }
            guard AXIsProcessTrusted() else {
                throw PCChannelError("forbidden", "Accessibility permission is off for iOSService")
            }
            let app = await MainActor.run { NSWorkspace.shared.frontmostApplication }
            let typed = await Task.detached { Self.type(text) }.value
            return (["typed": typed, "app": app?.bundleIdentifier ?? "", "app_name": app?.localizedName ?? ""], Data())
        }
    }

    private func installHotKey() -> Bool {
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let me = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            guard let event, let user else { return noErr }
            let input = Unmanaged<InputServices>.fromOpaque(user).takeUnretainedValue()
            input.changed(down: GetEventKind(event) == UInt32(kEventHotKeyPressed))
            return noErr
        }, 2, &types, me, &handlerRef)
        guard installed == noErr else { return false }
        let id = EventHotKeyID(signature: OSType(0x5043_4448), id: 1)   // "PCDH"
        return RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(), 0,
                                   &hotKeyRef) == noErr
    }

    private func changed(down: Bool) {
        guard down != isDown else { return }   // ignore key repeat
        isDown = down
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        server?.publish("hotkey", body: ["name": "dictation", "state": down ? "down" : "up",
                                         "wall_ms": PCCodec.nowMs(), "app": app])
    }

    /// Posts the text as Unicode keyboard events, 20 UTF-16 units at a time, with no modifier keys.
    static func type(_ text: String) -> Int {
        let source = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            var n = min(20, units.count - i)
            if i + n < units.count, UTF16.isLeadSurrogate(units[i + n - 1]) { n -= 1 }
            let chunk = Array(units[i..<(i + n)])
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: n, unicodeString: chunk)
                event.post(tap: .cghidEventTap)
            }
            i += n
            usleep(3000)
        }
        return text.count
    }
}
