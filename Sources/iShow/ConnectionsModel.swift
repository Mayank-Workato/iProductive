import AppKit
import Foundation
import iShowKit
import PCChannel

/// Your MCP servers as iConnect sees them. iShow only shows them and passes on what you do: sign-ins happen in
/// your browser and come back to iConnect; keys you paste go straight to iConnect, which keeps them in the
/// encrypted store. iShow keeps no token or key.
@MainActor
final class ConnectionsModel: ObservableObject {
    @Published private(set) var list = ConnectionList()
    @Published private(set) var busy: Set<String> = []
    @Published var errors: [String: String] = [:]
    @Published private(set) var reachable = false

    /// Called when a server needs a sign-in or a key that iShow has not asked about yet this launch.
    var onNeedsPerson: (() -> Void)? {
        didSet { prompt() }
    }
    /// Test and snapshot runs: never open the browser.
    var openBrowser = true

    private let hub: Hub
    private var timer: Timer?
    private var previewing = false

    init(hub: Hub) {
        self.hub = hub
        hub.subscribe("iconnect", "connect.server") { [weak self] body, _ in
            let b = body
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(b) } }
        }
        hub.subscribe("istore", "store.state") { [weak self] _, _ in
            DispatchQueue.main.async {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    await self?.refresh()
                }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        Task { await refresh() }
    }

    var servers: [MCPServer] { list.servers }
    var needing: [MCPServer] { list.needingPerson }
    var storeUnlocked: Bool { list.storeState == "unlocked" }

    func refresh() async {
        guard !previewing else { return }
        do {
            let r = try await hub.call("iconnect", "connect.servers", timeout: 5)
            list.replace(store: r.str("store") ?? "down", servers: r["servers"] as? [[String: Any]] ?? [])
            reachable = true
            prompt()
        } catch {
            reachable = false
        }
    }

    private func apply(_ b: [String: Any]) {
        guard !previewing else { return }
        list.apply(event: b)
        if let id = b.str("id"), b.str("status") == "ready" { errors[id] = nil }
        prompt()
    }

    private func prompt() {
        guard onNeedsPerson != nil, storeUnlocked else { return }
        if !list.takeNewPrompts().isEmpty { onNeedsPerson?() }
    }

    // MARK: Actions

    func signIn(_ id: String) {
        run(id) {
            // Finding the sign-in server and registering with it can take a few seconds.
            let r = try await self.hub.call("iconnect", "connect.sign_in", ["id": id], timeout: 60)
            if let s = r.dict("server") { self.apply(s) }
            if self.openBrowser, let u = r.str("url"), let url = URL(string: u) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func cancelSignIn(_ id: String) {
        run(id) { _ = try await self.hub.call("iconnect", "connect.cancel_sign_in", ["id": id]) }
    }

    func setKey(_ id: String, address: String) {
        run(id) {
            let r = try await self.hub.call("iconnect", "connect.set_key", ["id": id, "url": address], timeout: 60)
            self.apply(r)
            if r.str("status") == "needs_key" { self.errors[id] = r.str("message") }
        }
    }

    func signOut(_ id: String) {
        run(id) { self.apply(try await self.hub.call("iconnect", "connect.sign_out", ["id": id], timeout: 30)) }
    }

    func check(_ id: String) {
        run(id) { _ = try await self.hub.call("iconnect", "connect.check", ["id": id], timeout: 60) }
    }

    func readNow(_ id: String) {
        run(id) { _ = try await self.hub.call("iconnect", "connect.sync", ["id": id], timeout: 180) }
    }

    func remove(_ id: String) {
        run(id) { _ = try await self.hub.call("iconnect", "connect.remove", ["id": id]) }
    }

    func setEnabled(_ id: String, _ on: Bool) {
        run(id) { self.apply(try await self.hub.call("iconnect", "connect.update", ["id": id, "enabled": on], timeout: 60)) }
    }

    /// Adds a server. An address with a key in it (…?token=…) connects at once; one without asks for a sign-in.
    func add(address: String, name: String, role: String = "") async -> Bool {
        busy.insert("new")
        defer { busy.remove("new") }
        do {
            var body: [String: Any] = ["url": address.trimmingCharacters(in: .whitespacesAndNewlines)]
            if !name.isEmpty { body["name"] = name }
            if !role.isEmpty { body["role"] = role }
            apply(try await hub.call("iconnect", "connect.add", body, timeout: 60))
            errors["new"] = nil
            return true
        } catch {
            errors["new"] = describe(error)
            return false
        }
    }

    private func run(_ id: String, _ work: @escaping @MainActor () async throws -> Void) {
        busy.insert(id)
        errors[id] = nil
        Task { @MainActor in
            do { try await work() } catch { self.errors[id] = describe(error) }
            self.busy.remove(id)
        }
    }

    // MARK: Pictures

    func preview(signInWindow: Bool = true) {
        previewing = true
        openBrowser = false
        var l = ConnectionList()
        func s(_ id: String, _ name: String, _ url: String, _ auth: String, _ status: String, _ msg: String = "",
               tools: Int = 0, allowed: Int = 0, keys: [String] = []) -> [String: Any] {
            ["id": id, "name": name, "url": url, "auth": auth, "status": status, "message": msg, "tools": tools,
             "allowed_tools": allowed, "key_names": keys, "enabled": true, "role": id.replacingOccurrences(of: "mcp-", with: ""),
             "sync": status == "ready" ? ["at": Date().timeIntervalSince1970 - 240, "new": 6] as [String: Any] : NSNull()]
        }
        l.replace(store: "unlocked", servers: [
            s("mcp-slack", "Slack", "https://40136.apim.mcp.workato.com/", "oauth", "needs_sign_in", "Sign in to connect"),
            s("mcp-gmail", "Gmail", "https://40135.apim.mcp.workato.com/", "oauth", "signing_in", "Waiting for the browser"),
            s("mcp-calendar", "Google Calendar", "https://40134.apim.mcp.workato.com/", "oauth",
              signInWindow ? "needs_sign_in" : "ready", tools: 17, allowed: 9),
            s("mcp-kb", "Knowledge base", "https://kb.example.com/mcp", "query", "needs_key",
              "The server did not accept the key. Paste the address again.", keys: ["token"]),
        ])
        _ = l.takeNewPrompts()
        if signInWindow {
            l.apply(event: s("mcp-calendar", "Google Calendar", "https://40134.apim.mcp.workato.com/", "oauth",
                             "ready", tools: 17, allowed: 9))
        }
        list = l
        reachable = true
    }
}
