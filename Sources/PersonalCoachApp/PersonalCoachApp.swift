import SwiftUI
import PersonalCoachLib

@main
struct PersonalCoachApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var coordinator = AppCoordinator()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                appState: coordinator.appState,
                permissionsManager: coordinator.permissionsManager,
                onRecordToggle: { coordinator.toggleRecording() },
                onOpenSettings: openSettings,
                onQuit: quit
            )
        } label: {
            Image(systemName: coordinator.menuBarManager.iconState.symbolName)
                .accessibilityLabel(coordinator.menuBarManager.iconState.accessibilityLabel)
        }

        Settings {
            SettingsView(settings: coordinator.appSettings)
        }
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
