import AppKit
import iShowKit
import PCChannel
import SwiftUI

/// iShow: the home app. It owns no data and calls no macOS capture APIs itself; everything it
/// shows comes from the other apps over the channel.
@main
struct IShowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var app = AppState.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(app: app, live: app.live, store: app.store, services: app.services,
                        connections: app.connections)
        } label: {
            MenuIcon(live: app.live, store: app.store, services: app.services, connections: app.connections)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            if let i = CommandLine.arguments.firstIndex(of: "--snapshot") {
                let dir = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : "."
                Snapshots.write(to: URL(fileURLWithPath: dir))
                exit(0)
            }
            AppState.shared.start()
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    let hub: Hub
    let services: ServicesModel
    let store: StoreModel
    let live: LiveModel
    let settings: SettingsModel
    let setup: SetupModel
    let connections: ConnectionsModel
    let suggestions: SuggestionsModel
    let home: HomeModel
    let privacy: PrivacyModel
    private(set) lazy var windows = Windows(app: self)
    private var askedToUnlock = false

    init() {
        // A snapshot run uses an empty folder, so it never talks to the real services.
        hub = Snapshots.isSnapshotRun
            ? Hub(paths: PCPaths(home: FileManager.default.temporaryDirectory
                .appendingPathComponent("ishow-snapshot-\(getpid())").path))
            : Hub()
        services = ServicesModel(hub: hub)
        store = StoreModel(hub: hub)
        live = LiveModel(hub: hub)
        settings = SettingsModel(hub: hub)
        setup = SetupModel(hub: hub)
        connections = ConnectionsModel(hub: hub)
        suggestions = SuggestionsModel(hub: hub)
        home = HomeModel(hub: hub)
        privacy = PrivacyModel(hub: hub)
    }

    func start() {
        // Test runs: windows off-screen and never focused. Set before anything can open a window.
        let snapshots = ProcessInfo.processInfo.environment["PC_ISHOW_SNAPSHOTS"].flatMap { $0.isEmpty ? nil : $0 }
        windows.offscreen = snapshots != nil
        live.onCallStarted = { [weak self] _ in
            guard let self, self.settings.openLiveOnCall else { return }
            self.windows.show(.live, activate: false)
        }
        live.onDictation = { [weak self] d in self?.windows.showDictation(d) }
        settings.onLiveOnTop = { [weak self] on in self?.windows.applyLiveLevel(on) }
        store.onStateChange = { [weak self] state in
            // Once per launch: ask for the passphrase (or to set one up) when the store first answers.
            guard let self, !self.askedToUnlock, state == "locked" || state == "new" else { return }
            self.askedToUnlock = true
            self.windows.show(.unlock, activate: state == "new" || self.live.call == nil)
        }
        // Only when iConnect has no usable sign-in or key for a server; never takes focus from a call.
        connections.openBrowser = snapshots == nil
        connections.onNeedsPerson = { [weak self] in
            guard let self else { return }
            self.windows.show(.signIn, activate: self.live.call == nil)
        }
        // A call already running when iShow started.
        if let call = live.call { live.onCallStarted?(call) }
        if let dir = snapshots {
            windows.show(.live, activate: false)
            Snapshots.watch(self, dir: URL(fileURLWithPath: dir))
        }
    }
}

struct MenuIcon: View {
    @ObservedObject var live: LiveModel
    @ObservedObject var store: StoreModel
    @ObservedObject var services: ServicesModel
    @ObservedObject var connections: ConnectionsModel

    var body: some View {
        if live.isRecording {
            Image(systemName: "record.circle.fill")
        } else if !services.allUp && services.rows.contains(where: { $0.status == "down" && $0.app != "ibrain" && $0.app != "iconnect" }) {
            Image(systemName: "exclamationmark.triangle")
        } else if store.state == "locked" || store.state == "new" {
            Image(systemName: "lock.circle")
        } else if !connections.needing.isEmpty {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
        } else {
            Image(systemName: "waveform.circle")
        }
    }
}

struct MenuContent: View {
    let app: AppState
    @ObservedObject var live: LiveModel
    @ObservedObject var store: StoreModel
    @ObservedObject var services: ServicesModel
    @ObservedObject var connections: ConnectionsModel

    var body: some View {
        if let call = live.call {
            Text("Recording: \(call.name)")
        } else {
            Text("No call")
        }
        Text(store.summary)
        Text(services.summary)
        Divider()
        Button("Open PersonalCoach") { app.windows.show(.home) }
            .keyboardShortcut("o")
        Button("Show Live Window") { app.windows.show(.live) }
            .keyboardShortcut("l")
        if live.isRecording {
            Button("Stop Recording") { Task { await live.stopRecording() } }
        } else {
            Button("Start Recording") { Task { await live.startRecording() } }
        }
        Divider()
        switch store.state {
        case "new": Button("Set Up Encryption…") { app.windows.show(.unlock) }
        case "locked": Button("Unlock…") { app.windows.show(.unlock) }
        case "unlocked": Button("Lock") { Task { await store.lock() } }
        default: EmptyView()
        }
        let needing = connections.needing.count
        if needing > 0 {
            Button(needing == 1 ? "Sign In to \(connections.needing[0].name)…" : "Sign In to \(needing) Servers…") {
                app.windows.show(.signIn)
            }
        }
        Button("Settings…") { app.windows.show(.settings) }
            .keyboardShortcut(",")
        Button("Setup…") { app.windows.show(.setup) }
        Button("Services…") { app.windows.show(.services) }
        Divider()
        Button("Quit iShow") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

struct ServicesView: View {
    @ObservedObject var model: ServicesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow {
                    Text("App").bold()
                    Text("Status").bold()
                    Text("PID").bold()
                    Text("Reply").bold()
                    Text("Starts at login").bold()
                }
                Divider()
                ForEach(model.rows) { row in
                    GridRow {
                        Text(row.app).font(.body.monospaced())
                        Label(row.status, systemImage: row.symbol)
                            .foregroundStyle(row.color)
                        Text(row.pid.map(String.init) ?? "–").font(.body.monospaced())
                        Text(row.rttMs.map { String(format: "%.1f ms", $0) } ?? "–").font(.body.monospaced())
                        Text(row.agent)
                    }
                }
            }
            Divider()
            HStack {
                Button("Start at login") { model.registerAgents() }
                Button("Remove from login") { model.unregisterAgents() }
                Spacer()
                if model.needsApproval {
                    Button("Open Login Items…") { model.openLoginItems() }
                }
            }
            if let note = model.note {
                Text(note).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(minWidth: 620)
    }
}
