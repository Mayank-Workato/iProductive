import Foundation

/// One MCP server as iConnect reports it (`connect.servers`, `connect.server`). Never holds a secret.
public struct MCPServer: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let url: String
    public let auth: String            // oauth | query | none | auto
    public let status: String
    public let message: String
    public let tools: Int
    public let allowedTools: Int
    public let keyNames: [String]
    public let enabled: Bool
    public let role: String?
    public let signedInAt: Double?
    public let expiresAt: Double?
    /// The last read of its messages or events (servers with a role).
    public let syncAt: Double?
    public let syncNew: Int
    public let syncError: String?

    public init?(_ b: [String: Any]) {
        guard let id = b.str("id"), let name = b.str("name") else { return nil }
        self.id = id
        self.name = name
        url = b.str("url") ?? ""
        auth = b.str("auth") ?? "auto"
        status = b.str("status") ?? "checking"
        message = b.str("message") ?? ""
        tools = b.int("tools") ?? 0
        allowedTools = b.int("allowed_tools") ?? 0
        keyNames = b["key_names"] as? [String] ?? []
        enabled = b["enabled"] == nil ? true : b.bool("enabled")
        role = b.str("role")
        signedInAt = b.num("signed_in_at")
        expiresAt = b.num("expires_at")
        let sync = b.dict("sync")
        syncAt = sync?.num("at")
        syncNew = sync?.int("new") ?? 0
        syncError = sync?.str("error")
    }

    public static let roles: [(String, String)] = [("slack", "Slack"), ("gmail", "Gmail"), ("calendar", "Google Calendar"),
                                                   ("zoom", "Zoom"), ("knowledge", "Knowledge"), ("crm", "CRM"),
                                                   ("", "Other")]
    public var roleName: String { Self.roles.first { $0.0 == (role ?? "") }?.1 ?? (role ?? "Other") }

    /// "read 2 min ago, 5 new" for servers that are read on a schedule.
    public func readText(now: Double = Date().timeIntervalSince1970) -> String? {
        guard let at = syncAt else { return nil }
        let ago = max(0, now - at)
        let when = ago < 90 ? "just now" : ago < 3600 ? "\(Int(ago / 60)) min ago" : "\(Int(ago / 3600)) h ago"
        if let e = syncError { return "read \(when): \(e)" }
        return syncNew > 0 ? "read \(when), \(syncNew) new" : "read \(when)"
    }

    /// iConnect has no usable sign-in or key for it: only then is the person asked.
    public var needsPerson: Bool { status == "needs_sign_in" || status == "needs_key" }
    public var usesKey: Bool { auth == "query" || status == "needs_key" }
    public var host: String { URLComponents(string: url)?.host ?? url }

    public var statusText: String {
        switch status {
        case "ready": return "Connected"
        case "needs_sign_in": return "Sign-in needed"
        case "needs_key": return "Key needed"
        case "signing_in": return "Waiting for the browser"
        case "signed_out": return "Signed out"
        case "checking": return "Checking"
        case "locked": return "Locked"
        case "disabled": return "Off"
        case "error": return "Not reachable"
        default: return status
        }
    }
}

/// The servers iShow knows about, and which of them should open the sign-in window.
///
/// The window opens for a server the first time it needs the person in this launch. Closing the window does
/// not bring it back for the same server; a server that was connected and then lost its sign-in does.
public struct ConnectionList {
    public private(set) var servers: [MCPServer] = []
    public private(set) var storeState = "down"
    /// Servers shown in the sign-in window this launch (they stay listed, so a finished sign-in shows as done).
    public private(set) var shown: [String] = []
    private var prompted: Set<String> = []

    public init() {}

    public mutating func replace(store: String, servers list: [[String: Any]]) {
        storeState = store
        servers = list.compactMap(MCPServer.init)
        forgetConnected()
    }

    /// One `connect.server` event.
    public mutating func apply(event b: [String: Any]) {
        guard let s = MCPServer(b) else { return }
        if s.status == "removed" {
            servers.removeAll { $0.id == s.id }
            shown.removeAll { $0 == s.id }
            prompted.remove(s.id)
            return
        }
        if let i = servers.firstIndex(where: { $0.id == s.id }) {
            servers[i] = s
        } else {
            servers.append(s)
        }
        forgetConnected()
    }

    public var needingPerson: [MCPServer] { servers.filter { $0.enabled && $0.needsPerson } }

    /// Servers for the sign-in window: those needing the person, and those shown earlier this launch.
    public var forWindow: [MCPServer] {
        servers.filter { s in s.enabled && (s.needsPerson || s.status == "signing_in" || shown.contains(s.id)) }
    }

    /// Servers that need the person and were not asked about yet. Marks them asked.
    public mutating func takeNewPrompts() -> [String] {
        let new = needingPerson.map(\.id).filter { !prompted.contains($0) }
        prompted.formUnion(new)
        for id in new where !shown.contains(id) { shown.append(id) }
        return new
    }

    private mutating func forgetConnected() {
        for s in servers where s.status == "ready" { prompted.remove(s.id) }
    }
}
