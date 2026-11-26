import SwiftUI
import PersonalCoachLib

/// One coordinator for the app's lifetime, reachable from the app delegate (quit handling, test hooks).
enum AppEnvironment {
    static let coordinator: AppCoordinator = {
        AppLogger.shared.addSink(FileLogSink())
        AppLogger.shared.log(.info, .app, "PersonalCoach launched")
        return AppCoordinator()
    }()
}

@main
struct PersonalCoachApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var coordinator = AppEnvironment.coordinator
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

        // The main window: record button, status, permissions and the live transcript.
        Window("PersonalCoach", id: "live-transcript") {
            LiveTranscriptView(model: coordinator.liveTranscript, appState: coordinator.appState,
                               permissions: coordinator.permissionsManager, settings: coordinator.appSettings,
                               installer: coordinator.setup.installer,
                               onToggleRecording: { coordinator.toggleRecording() },
                               onOpenSettings: openSettings)
        }
        .defaultSize(width: 900, height: 600)

        // A plain window instead of the `Settings` scene: that scene's action does not open from a menu-bar-only app.
        Window("PersonalCoach Settings", id: "settings") {
            SettingsView(settings: coordinator.appSettings, setup: coordinator.setup,
                         permissions: coordinator.permissionsManager)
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
        // applicationShouldTerminate finishes a recording in progress before the app exits.
        NSApplication.shared.terminate(nil)
    }
}

/// Menu bar icon. It lives for the whole app run, so it also listens for "open a window" requests.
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
            .onReceive(NotificationCenter.default.publisher(for: AppDelegate.showMainWindowNotification)) { _ in
                openWindow(id: "live-transcript")
                NSApp.activate(ignoringOtherApps: true)
            }
            .onReceive(coordinator.liveWindowRequests) {
                // No app activation: the window appears without taking focus from the call.
                openWindow(id: "live-transcript")
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Posted when the app is opened again while running (Finder, Spotlight, `open`). The app has no Dock icon,
    /// so without this, opening it a second time shows nothing.
    static let showMainWindowNotification = Notification.Name("PersonalCoach.showMainWindow")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        #if DEBUG
        TestHooks.runIfRequested(coordinator: AppEnvironment.coordinator)
        #endif
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NotificationCenter.default.post(name: Self.showMainWindowNotification, object: nil)
        return false
    }

    private var readyToQuit = false

    /// Quitting during a recording would leave an unplayable video and a whisper-server running.
    /// Cancel this quit, finalize the recording, then quit again. (`.terminateLater` is not used: it waits in a
    /// nested event loop that cannot run the main queue when quit was requested from a main-queue block, so the
    /// shutdown task never ran and the app hung.)
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let coordinator = AppEnvironment.coordinator
        if readyToQuit || !coordinator.needsShutdownBeforeQuit { return .terminateNow }
        AppLogger.shared.log(.info, .app, "Quit requested during a recording; finalizing first")
        Task { @MainActor in
            await coordinator.shutdown()
            self.readyToQuit = true
            AppLogger.shared.log(.info, .app, "Recording finalized; quitting")
            NSApp.terminate(nil)
        }
        return .terminateCancel
    }
}

#if DEBUG
/// Debug-build automation so the full capture path can be exercised without clicking:
///   open PersonalCoach.app --args --pc-test-record 40
/// starts a recording a few seconds after launch and stops it after the given number of seconds.
/// `--pc-test-quit-during` quits while still recording instead of stopping (tests quit handling).
enum TestHooks {
    static func runIfRequested(coordinator: AppCoordinator) {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--pc-test-record"), i + 1 < args.count,
              let seconds = Double(args[i + 1]) else { return }
        let quitDuring = args.contains("--pc-test-quit-during")
        AppLogger.shared.log(.info, .app, "Test hook: recording for \(seconds)s (quit during: \(quitDuring))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            coordinator.toggleRecording()
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                AppLogger.shared.log(.info, .app, "Test hook: UI shows \(coordinator.appState.formattedDuration) elapsed, state \(coordinator.appState.recordingState)")
                if quitDuring {
                    NSApplication.shared.terminate(nil)
                } else {
                    coordinator.toggleRecording()
                }
            }
        }
    }
}
#endif
