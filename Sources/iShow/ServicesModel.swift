import Foundation
import iShowKit
import PCChannel
import ServiceManagement
import SwiftUI

/// Health of every app, polled over the channel, plus their launch agents.
@MainActor
final class ServicesModel: ObservableObject {
    struct Row: Identifiable {
        let app: String
        var status = "down"
        var pid: Int?
        var rttMs: Double?
        var agent = "–"
        var id: String { app }

        var symbol: String {
            switch status {
            case "ok": return "checkmark.circle.fill"
            case "down": return "xmark.circle.fill"
            default: return "minus.circle.fill"
            }
        }

        var color: Color {
            switch status {
            case "ok": return .green
            case "down": return .red
            default: return .orange
            }
        }
    }

    @Published private(set) var rows: [Row] = PCPaths.apps.map { Row(app: $0) }
    @Published private(set) var note: String?

    private let clients: [String: PCClient]
    private var timer: Timer?

    init(hub: Hub) {
        var c: [String: PCClient] = [:]
        for app in PCPaths.apps { c[app] = hub.client(app) }
        clients = c
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    var allUp: Bool { rows.allSatisfy { $0.status != "down" } }
    var needsApproval: Bool { rows.contains { $0.agent == "needs approval" } || appAtLogin == "needs approval" }
    var allAtLogin: Bool { rows.allSatisfy { $0.agent == "yes" } && appAtLogin == "yes" }

    var summary: String {
        let up = rows.filter { $0.status != "down" }.count
        return "\(up) of \(rows.count) services running"
    }

    func refresh() {
        appAtLogin = Self.describe(SMAppService.mainApp.status)
        for (i, row) in rows.enumerated() {
            rows[i].agent = Self.describe(Self.agent(row.app).status)
            guard let client = clients[row.app] else { continue }
            if !client.isConnected {
                // Starts connecting in the background without waiting.
                try? client.connect(timeout: 0)
                rows[i].status = "down"
                rows[i].pid = nil
                rows[i].rttMs = nil
                continue
            }
            let start = Date()
            DispatchQueue.global().async { client.request("health.ping", timeout: 1.5) { result in
                let rtt = Date().timeIntervalSince(start) * 1000
                Task { @MainActor [weak self] in
                    guard let self, let idx = self.rows.firstIndex(where: { $0.app == row.app }) else { return }
                    switch result {
                    case .success(let (body, _)):
                        self.rows[idx].status = body["status"] as? String ?? "?"
                        self.rows[idx].pid = (body["pid"] as? NSNumber)?.intValue
                        self.rows[idx].rttMs = rtt
                    case .failure:
                        self.rows[idx].status = "down"
                        self.rows[idx].pid = nil
                        self.rows[idx].rttMs = nil
                    }
                }
            } }
        }
    }

    // MARK: Launch agents (Contents/Library/LaunchAgents/com.personalcoach.<app>.plist)

    static func agent(_ app: String) -> SMAppService {
        SMAppService.agent(plistName: "com.personalcoach.\(app).plist")
    }

    static func describe(_ s: SMAppService.Status) -> String {
        switch s {
        case .enabled: return "yes"
        case .requiresApproval: return "needs approval"
        case .notRegistered: return "no"
        case .notFound: return "not in this build"
        @unknown default: return "?"
        }
    }

    /// iShow itself, so the menu bar and the live window are there when a call starts.
    @Published private(set) var appAtLogin = ServicesModel.describe(SMAppService.mainApp.status)

    /// Only ever run from the person's button press.
    func registerAgents() {
        var failures: [String] = []
        for app in PCPaths.apps {
            do { try Self.agent(app).register() } catch { failures.append("\(app): \(error.localizedDescription)") }
        }
        do { try SMAppService.mainApp.register() } catch { failures.append("iShow: \(error.localizedDescription)") }
        note = failures.isEmpty ? "Registered. macOS may ask you to allow them in Login Items."
                                : failures.joined(separator: "\n")
        refresh()
    }

    func unregisterAgents() {
        for app in PCPaths.apps { try? Self.agent(app).unregister() }
        try? SMAppService.mainApp.unregister()
        note = "Removed from login; running services stop."
        refresh()
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
