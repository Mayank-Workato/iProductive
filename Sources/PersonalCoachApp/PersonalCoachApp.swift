import SwiftUI
import PersonalCoachLib

@main
struct PersonalCoachApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var coordinator = AppCoordinator()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                appState: coordinator.appState,
                permissionsManager: coordinator.permissionsManager,
                onRecordToggle: { coordinator.toggleRecording() },
                onOpenLiveTranscript: openLiveTranscript,
                onOpenSettings: openSettings,
                onQuit: quit
            )
        } label: {
            MenuBarLabel(coordinator: coordinator)
        }

        Window("Live Transcript", id: "live-transcript") {
            LiveTranscriptView(model: coordinator.liveTranscript, appState: coordinator.appState)
        }
        .defaultSize(width: 900, height: 600)

        // A plain window instead of the `Settings` scene: that scene's action does not open from a menu-bar-only app.
        Window("PersonalCoach Settings", id: "settings") {
            SettingsView(settings: coordinator.appSettings)
        }
        .windowResizability(.contentSize)
    }

    private func openLiveTranscript() {
        openWindow(id: "live-transcript")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openSettings() {
        openWindow(id: "settings")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func quit() {
        coordinator.stop()
        NSApplication.shared.terminate(nil)
    }
}

/// Menu bar icon. It lives for the whole app run, so it also listens for "open the live window" requests.
struct MenuBarLabel: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var menuBarManager: MenuBarManager
    @Environment(\.openWindow) private var openWindow

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        self.menuBarManager = coordinator.menuBarManager
    }

    var body: some View {
        Image(systemName: menuBarManager.iconState.symbolName)
            .accessibilityLabel(menuBarManager.iconState.accessibilityLabel)
            .onReceive(coordinator.liveWindowRequests) {
                // No app activation: the window appears without taking focus from the call.
                openWindow(id: "live-transcript")
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Cleanup handled by AppCoordinator.stop()
    }
}
