import Foundation

/// Connects to one app. Reconnects by itself and re-subscribes after a reconnect.
public final class PCClient: @unchecked Sendable {
    public typealias Body = [String: Any]
    public typealias EventHandler = (_ body: Body, _ payload: Data) -> Void

    public let app: String
    public let paths: PCPaths
    public let reconnect: Bool

    private let lock = NSLock()
    private var nextID = 1
    private var conn: PCConnection?
    private var pending: [Int: (Result<(Body, Data), Error>) -> Void] = [:]
    private var subs: [Int: (String, Body, EventHandler)] = [:]
    private var started = false
    private var closing = false
    private let connectedSignal = NSCondition()

    public init(app: String, paths: PCPaths = PCPaths(), reconnect: Bool = true) {
        self.app = app
        self.paths = paths
        self.reconnect = reconnect
    }

    public var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return conn != nil }

    /// Starts connecting in the background; waits up to `timeout` for the first connection.
    public func connect(timeout: TimeInterval = 5) throws {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        if first {
            let t = Thread { [self] in runLoop() }
            t.name = "pc.client.\(app)"
            t.start()
        }
        let deadline = Date().addingTimeInterval(timeout)
        connectedSignal.lock()
        defer { connectedSignal.unlock() }
        while !isConnected {
            if !connectedSignal.wait(until: deadline) {
                if isConnected { break }
                throw PCChannelError("unavailable", "\(app) is not running")
            }
        }
    }

    public func close() {
        lock.lock()
        closing = true
        let c = conn
        lock.unlock()
        c?.close()
    }

    private func takeID() -> Int {
        lock.lock(); defer { lock.unlock() }
        let id = nextID
        nextID += 1
        return id
    }

    private func runLoop() {
        var delay = 0.05
        let path = paths.socket(app).path
        while true {
            lock.lock(); let stop = closing; lock.unlock()
            if stop { return }
            guard let fd = PCSocket.connect(path) else {
                if !reconnect { return }
                Thread.sleep(forTimeInterval: delay)
                delay = min(delay * 2, 1.0)
                continue
            }
            delay = 0.05
            let c = PCConnection(fd: fd)
            let done = DispatchSemaphore(value: 0)
            c.onFrame = { [weak self] in self?.dispatch($0) }
            c.onClose = { done.signal() }
            lock.lock()
            conn = c
            let resub = subs
            lock.unlock()
            c.start()
            for (sid, (topic, body, _)) in resub {
                c.send(header: PCCodec.header("sub", id: sid, topic: topic, body: body))
            }
            connectedSignal.lock(); connectedSignal.broadcast(); connectedSignal.unlock()
            done.wait()
            lock.lock()
            conn = nil
            let failed = pending
            pending.removeAll()
            lock.unlock()
            for (_, f) in failed { f(.failure(PCChannelError("unavailable", "lost connection to \(app)"))) }
            if !reconnect { return }
        }
    }

    private func dispatch(_ frame: PCFrame) {
        switch frame.kind {
        case "res", "err":
            lock.lock(); let f = pending.removeValue(forKey: frame.id); lock.unlock()
            if frame.kind == "res" {
                f?(.success((frame.body, frame.payload)))
            } else {
                let b = frame.body
                f?(.failure(PCChannelError(b["code"] as? String ?? "internal", b["message"] as? String ?? "")))
            }
        case "evt":
            lock.lock(); let h = subs[frame.id]?.2; lock.unlock()
            h?(frame.body, frame.payload)
        default:
            break
        }
    }

    /// Sends a request and calls `completion` once with the answer, an error, or a timeout.
    public func request(_ method: String, body: Body = [:], payload: Data = Data(), timeout: TimeInterval = 10,
                        completion: @escaping (Result<(Body, Data), Error>) -> Void) {
        if !isConnected { try? connect(timeout: min(timeout, 5)) }
        let id = takeID()
        lock.lock()
        guard let c = conn else {
            lock.unlock()
            completion(.failure(PCChannelError("unavailable", "\(app) is not running")))
            return
        }
        pending[id] = completion
        lock.unlock()
        c.send(header: PCCodec.header("req", id: id, method: method, body: body), payload: payload)
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let f = self.pending.removeValue(forKey: id); self.lock.unlock()
            f?(.failure(PCChannelError("unavailable", "\(self.app) did not answer \(method)")))
        }
    }

    public func request(_ method: String, body: Body = [:], payload: Data = Data(),
                        timeout: TimeInterval = 10) async throws -> (Body, Data) {
        // The callback variant may wait for a connection, so keep it off Swift's cooperative threads.
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                self.request(method, body: body, payload: payload, timeout: timeout) { cont.resume(with: $0) }
            }
        }
    }

    public func call(_ method: String, body: Body = [:], timeout: TimeInterval = 10) async throws -> Body {
        try await request(method, body: body, timeout: timeout).0
    }

    /// Blocking variant for code that is not async.
    public func requestSync(_ method: String, body: Body = [:], payload: Data = Data(),
                            timeout: TimeInterval = 10) throws -> (Body, Data) {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<(Body, Data), Error> = .failure(PCChannelError("unavailable"))
        request(method, body: body, payload: payload, timeout: timeout) { result = $0; sem.signal() }
        sem.wait()
        return try result.get()
    }

    @discardableResult
    public func subscribe(_ topic: String, filter: Body = [:], timeout: TimeInterval = 5,
                          handler: @escaping EventHandler) throws -> Int {
        let sid = takeID()
        lock.lock(); subs[sid] = (topic, filter, handler); lock.unlock()
        if !isConnected { try connect(timeout: timeout) }
        let sem = DispatchSemaphore(value: 0)
        var outcome: Result<(Body, Data), Error> = .failure(PCChannelError("unavailable"))
        lock.lock()
        pending[sid] = { outcome = $0; sem.signal() }
        let c = conn
        lock.unlock()
        c?.send(header: PCCodec.header("sub", id: sid, topic: topic, body: filter))
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock(); pending[sid] = nil; lock.unlock()
            throw PCChannelError("unavailable", "\(app) did not confirm \(topic)")
        }
        _ = try outcome.get()
        return sid
    }

    public func unsubscribe(_ sid: Int) {
        lock.lock()
        subs[sid] = nil
        let c = conn
        lock.unlock()
        c?.send(header: PCCodec.header("unsub", id: sid))
    }
}
