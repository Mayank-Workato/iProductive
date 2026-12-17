import AppKit
import iShowKit
import SwiftUI

/// iShow's windows, made with AppKit so they can open by themselves (the live window when a call starts, the
/// unlock window at launch) without taking focus from the call.
@MainActor
final class Windows: NSObject, NSWindowDelegate {
    enum Kind: String, CaseIterable { case home, live, unlock, settings, setup, services, signIn }

    private unowned let app: AppState
    private var windows: [Kind: NSWindow] = [:]
    private var hud: NSPanel?
    private var hudHide: DispatchWorkItem?
    /// Test runs with PC_ISHOW_SNAPSHOTS: windows open off-screen and never take focus.
    var offscreen = false

    init(app: AppState) {
        self.app = app
    }

    func isVisible(_ kind: Kind) -> Bool { windows[kind]?.isVisible ?? false }

    func window(_ kind: Kind) -> NSWindow? { windows[kind] }

    /// Shows a window. `activate: false` brings it to the front without taking focus (used during calls).
    func show(_ kind: Kind, activate: Bool = true) {
        let w = windows[kind] ?? make(kind)
        windows[kind] = w
        if kind == .live { applyLiveLevel(app.settings.liveOnTop) }
        if offscreen {
            w.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            w.orderFrontRegardless()
            return
        }
        if activate {
            NSApp.activate()
            w.makeKeyAndOrderFront(nil)
        } else {
            w.orderFrontRegardless()
        }
    }

    func close(_ kind: Kind) {
        windows[kind]?.orderOut(nil)
    }

    func applyLiveLevel(_ onTop: Bool) {
        windows[.live]?.level = onTop ? .floating : .normal
    }

    private func make(_ kind: Kind) -> NSWindow {
        let (view, title, size, resizable) = content(kind)
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if resizable { style.insert(.resizable) }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: view)
        w.delegate = self
        if kind == .live {
            // Shows over a full-screen call too.
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            w.setFrameAutosaveName("PersonalCoach.live")
            if !w.setFrameUsingName("PersonalCoach.live") { placeLive(w) }
        } else if kind == .home {
            w.setFrameAutosaveName("PersonalCoach.home")
            if !w.setFrameUsingName("PersonalCoach.home") { w.center() }
        } else {
            w.center()
        }
        return w
    }

    private func placeLive(_ w: NSWindow) {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let size = NSSize(width: min(1080, screen.width * 0.6), height: min(560, screen.height * 0.6))
        w.setFrame(NSRect(x: screen.maxX - size.width - 20, y: screen.minY + 20, width: size.width, height: size.height),
                   display: false)
    }

    func content(_ kind: Kind) -> (AnyView, String, NSSize, Bool) {
        switch kind {
        case .home:
            return (AnyView(HomeView(model: app.home, store: app.store, unlock: { [weak self] in self?.show(.unlock) })),
                    "PersonalCoach", NSSize(width: 1040, height: 680), true)
        case .live:
            return (AnyView(LiveView(live: app.live, store: app.store, settings: app.settings,
                                     suggestions: app.suggestions, unlock: { [weak self] in self?.show(.unlock) })),
                    "PersonalCoach — Live", NSSize(width: 1080, height: 560), true)
        case .unlock:
            return (AnyView(UnlockView(store: app.store, done: { [weak self] in self?.close(.unlock) })),
                    "PersonalCoach", NSSize(width: 460, height: 320), false)
        case .settings:
            return (AnyView(SettingsView(settings: app.settings, store: app.store, connections: app.connections,
                                             privacy: app.privacy)),
                    "PersonalCoach Settings", NSSize(width: 600, height: 520), false)
        case .setup:
            return (AnyView(SetupView(setup: app.setup, store: app.store, services: app.services,
                                      openUnlock: { [weak self] in self?.show(.unlock) })),
                    "PersonalCoach Setup", NSSize(width: 620, height: 760), false)
        case .services:
            return (AnyView(ServicesView(model: app.services)), "PersonalCoach Services", NSSize(width: 620, height: 300), false)
        case .signIn:
            return (AnyView(SignInView(model: app.connections, close: { [weak self] in self?.close(.signIn) })),
                    "PersonalCoach — Sign In", NSSize(width: 540, height: 580), false)
        }
    }

    // MARK: Dictation panel

    func showDictation(_ state: DictationState) {
        hudHide?.cancel()
        if state.state == "idle" {
            hud?.orderOut(nil)
            return
        }
        let panel = hud ?? makeHUD()
        hud = panel
        let host = NSHostingView(rootView: DictationHUD(state: state))
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if let screen = NSScreen.main?.visibleFrame {
            let size = host.fittingSize
            panel.setFrameOrigin(NSPoint(x: screen.midX - size.width / 2, y: screen.minY + 80))
        }
        if offscreen { panel.setFrameOrigin(NSPoint(x: -20000, y: -20000)) }
        panel.orderFrontRegardless()
        if state.state == "done" || state.state == "error" {
            let hide = DispatchWorkItem { [weak panel] in panel?.orderOut(nil) }
            hudHide = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + (state.state == "error" ? 4 : 1.5), execute: hide)
        }
    }

    private func makeHUD() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 44),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isReleasedWhenClosed = false
        return p
    }
}

/// Draws a view into a PNG through AppKit, as it would appear in a window. Needs no screen-recording permission:
/// it only reads iShow's own views.
@MainActor
func renderPNG<V: View>(_ view: V, size: NSSize, to url: URL, dark: Bool = false) throws {
    let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = host.appearance
    window.backgroundColor = dark ? .windowBackgroundColor : .windowBackgroundColor
    window.contentView = host
    window.orderFrontRegardless()
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
        throw CocoaError(.fileWriteUnknown)
    }
    host.cacheDisplay(in: host.bounds, to: rep)
    window.orderOut(nil)
    guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: url)
}
