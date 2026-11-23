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
            Image(systemName: coordinator.menuBarManager.iconState.symbolName)
                .accessibilityLabel(coordinator.menuBarManager.iconState.accessibilityLabel)
        }

        Window("Live Transcript", id: "live-transcript") {
            LiveTranscriptView(model: coordinator.liveTranscript, appState: coordinator.appState)
        }
        .defaultSize(width: 900, height: 600)

        Settings {
            SettingsView(settings: coordinator.appSettings)
        }
    }

    private func openLiveTranscript() {
        openWindow(id: "live-transcript")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openSettings() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }

    private func quit() {
        coordinator.stop()
        NSApplication.shared.terminate(nil)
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
