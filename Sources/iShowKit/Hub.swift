import Foundation
import PCChannel

/// One channel client per app, shared by every part of iShow. Clients reconnect on their own, and a
/// subscription made while an app is down is sent when it comes up.
public final class Hub: @unchecked Sendable {
    public typealias Body = [String: Any]

    public let paths: PCPaths
    private let lock = NSLock()
    private var clients: [String: PCClient] = [:]

    public init(paths: PCPaths = PCPaths()) {
        self.paths = paths
    }

    public func client(_ app: String) -> PCClient {
        lock.lock(); defer { lock.unlock() }
        if let c = clients[app] { return c }
        let c = PCClient(app: app, paths: paths)
        clients[app] = c
        return c
    }

    public func call(_ app: String, _ method: String, _ body: Body = [:], timeout: TimeInterval = 10) async throws -> Body {
        try await client(app).call(method, body: body, timeout: timeout)
    }

    /// Subscribes off the caller's thread. `handler` runs on a channel thread.
    public func subscribe(_ app: String, _ topic: String, filter: Body = [:],
                          handler: @escaping PCClient.EventHandler) {
        let c = client(app)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? c.subscribe(topic, filter: filter, timeout: 2, handler: handler)
        }
    }

    public func close() {
        lock.lock(); let all = Array(clients.values); lock.unlock()
        all.forEach { $0.close() }
    }
}

/// Reading loosely typed channel bodies.
public extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? { self[k] as? String }
    func num(_ k: String) -> Double? { (self[k] as? NSNumber)?.doubleValue }
    func int(_ k: String) -> Int? { (self[k] as? NSNumber)?.intValue }
    func bool(_ k: String) -> Bool { (self[k] as? NSNumber)?.boolValue ?? false }
    func dict(_ k: String) -> [String: Any]? { self[k] as? [String: Any] }
}

/// A channel error as a sentence for the person using the app.
public func describe(_ error: Error) -> String {
    if let e = error as? PCChannelError {
        switch e.code {
        case "wrong_secret": return "That passphrase or recovery key is not right."
        case "unavailable": return e.message.isEmpty ? "A PersonalCoach service is not running." : e.message
        case "locked": return "The store is locked."
        case "not_installed": return e.message.isEmpty ? "Not downloaded on this Mac." : e.message
        case "forbidden": return e.message.isEmpty ? "macOS has not given permission for this." : e.message
        case "sign_in_needed": return e.message.isEmpty ? "This server needs a sign-in." : e.message
        case "exists": return "That server is already added."
        default: return e.message.isEmpty ? e.code : e.message
        }
    }
    return error.localizedDescription
}
