import SwiftUI
import PCChannel

/// iShow: the home app. It owns no data and calls no macOS capture APIs itself; everything it
/// shows comes from the other apps over the channel.
@main
struct IShowApp: App {
    @StateObject private var services = ServicesModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            Text(services.summary)
            Divider()
            Button("Services…") {
                openWindow(id: "services")
                NSApp.activate(ignoringOtherApps: true)
            }
            Button("Quit iShow") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        } label: {
            Image(systemName: services.allUp ? "waveform.circle" : "exclamationmark.triangle")
        }

        Window("PersonalCoach Services", id: "services") {
            ServicesView(model: services)
        }
        .windowResizability(.contentSize)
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
