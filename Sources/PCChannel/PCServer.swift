import Foundation

/// Serves one app's socket: requests, subscriptions and published events.
public final class PCServer: @unchecked Sendable {
    public typealias Body = [String: Any]
    public typealias Handler = (_ body: Body, _ payload: Data) async throws -> (Body, Data)

    public let app: String
    public let paths: PCPaths
    public let version: String
    public let startedMs = PCCodec.nowMs()
    /// Returns the health status and details for `health.ping`.
    public var status: () -> (String, Body) = { ("ok", [:]) }
    /// Called when a client subscribes to a topic, with its filter.
    public var onSubscribe: [String: (Body) -> Void] = [:]

    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    private var conns: [ObjectIdentifier: PCConnection] = [:]
    private var subs: [String: [String: (PCConnection, Int, Body)]] = [:]
    private var droppedClosed = 0
    private var listenFD: Int32 = -1
    private var running = false

    public init(app: String, version: String = "0.1.0", paths: PCPaths = PCPaths()) {
        self.app = app
        self.version = version
        self.paths = paths
        handle("health.ping") { [unowned self] _, _ in
            var (status, details) = self.status()
            details["dropped_events"] = self.dropped
            return (["app": self.app, "version": self.version, "pid": Int(getpid()),
                     "started_ms": self.startedMs, "status": status, "details": details], Data())
        }
    }

    public func handle(_ method: String, _ handler: @escaping Handler) {
        lock.lock(); handlers[method] = handler; lock.unlock()
    }

    public var dropped: Int {
        lock.lock(); defer { lock.unlock() }
        return droppedClosed + conns.values.reduce(0) { $0 + $1.droppedCount }
    }

    public func subscriberCount(_ topic: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return subs[topic]?.count ?? 0
    }

    public func start() throws {
        try paths.ensureRunDir()
        let path = paths.socket(app).path
        if FileManager.default.fileExists(atPath: path) {
            if let fd = PCSocket.connect(path) {
                Darwin.close(fd)
                throw PCChannelError("unavailable", "\(app) is already running")
            }
            unlink(path)
        }
        var addr = try PCSocket.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PCChannelError("unavailable", "socket() failed") }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0, listen(fd, 64) == 0 else {
            Darwin.close(fd)
            throw PCChannelError("unavailable", "bind/listen failed: \(errno)")
        }
        chmod(path, 0o600)
        lock.lock(); listenFD = fd; running = true; lock.unlock()
        let t = Thread { [self] in acceptLoop(fd) }
        t.name = "pc.accept.\(app)"
        t.start()
    }

    public func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        let all = Array(conns.values)
        lock.unlock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        all.forEach { $0.close() }
        unlink(paths.socket(app).path)
    }

    @discardableResult
    public func publish(_ topic: String, body: Body, payload: Data = Data(), lossy: Bool = false) -> Int {
        lock.lock()
        let targets = Array(subs[topic]?.values ?? [:].values)
        lock.unlock()
        var sent = 0
        for (conn, sid, filter) in targets where Self.matches(filter, body) {
            conn.send(header: PCCodec.header("evt", id: sid, topic: topic, body: body), payload: payload, lossy: lossy)
            sent += 1
        }
        return sent
    }

    static func matches(_ filter: Body, _ body: Body) -> Bool {
        for (k, v) in filter {
            guard let b = body[k] else { return false }
            if !(b as AnyObject).isEqual(v) { return false }
        }
        return true
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                break
            }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else { Darwin.close(c); continue }
            let conn = PCConnection(fd: c)
            let key = ObjectIdentifier(conn)
            conn.onFrame = { [weak self, unowned conn] frame in self?.received(frame, on: conn) }
            conn.onClose = { [weak self] in self?.closed(key) }
            lock.lock(); conns[key] = conn; lock.unlock()
            conn.start()
        }
    }

    private func closed(_ key: ObjectIdentifier) {
        lock.lock()
        if let conn = conns.removeValue(forKey: key) {
            droppedClosed += conn.droppedCount
            let prefix = "\(key.hashValue)/"
            for topic in subs.keys {
                subs[topic] = subs[topic]?.filter { !$0.key.hasPrefix(prefix) }
            }
        }
        lock.unlock()
    }

    private func received(_ frame: PCFrame, on conn: PCConnection) {
        let key = "\(ObjectIdentifier(conn).hashValue)/\(frame.id)"
        switch frame.kind {
        case "req":
            lock.lock(); let h = handlers[frame.method]; lock.unlock()
            let id = frame.id, method = frame.method
            let body = frame.body, payload = frame.payload
            Task {
                do {
                    guard let h else { throw PCChannelError("unknown_method", method) }
                    let (out, data) = try await h(body, payload)
                    conn.send(header: PCCodec.header("res", id: id, body: out), payload: data)
                } catch let e as PCChannelError {
                    conn.send(header: PCCodec.header("err", id: id, body: ["code": e.code, "message": e.message]))
                } catch {
                    // System errors carry a readable reason (for example a missing permission); never data.
                    let ns = error as NSError
                    let message = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
                    conn.send(header: PCCodec.header("err", id: id, body: ["code": "internal", "message": message]))
                }
            }
        case "sub":
            let topic = frame.topic
            lock.lock(); subs[topic, default: [:]][key] = (conn, frame.id, frame.body); lock.unlock()
            conn.send(header: PCCodec.header("res", id: frame.id, body: ["topic": topic]))
            lock.lock(); let hook = onSubscribe[topic]; lock.unlock()
            hook?(frame.body)
        case "unsub":
            lock.lock()
            for topic in subs.keys { subs[topic]?[key] = nil }
            lock.unlock()
        default:
            break
        }
    }
}
