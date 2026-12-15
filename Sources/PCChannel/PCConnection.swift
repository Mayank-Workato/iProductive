import Foundation

/// One Unix socket: a reader thread that delivers frames in order, and a writer thread with an
/// ordered queue. Lossy frames are dropped, oldest first, when the peer falls more than
/// `lossyLimit` bytes behind.
final class PCConnection: @unchecked Sendable {
    static let lossyLimit = 2 << 20

    let fd: Int32
    private let cond = NSCondition()
    private var queue: [(Data, Bool)] = []
    private var queued = 0
    private(set) var dropped = 0
    private var closed = false
    private var alive = 2

    var onFrame: ((PCFrame) -> Void)?
    var onClose: (() -> Void)?

    init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    func start() {
        let r = Thread { [self] in readLoop() }
        r.name = "pc.read"
        r.start()
        let w = Thread { [self] in writeLoop() }
        w.name = "pc.write"
        w.start()
    }

    var isClosed: Bool { cond.lock(); defer { cond.unlock() }; return closed }
    var droppedCount: Int { cond.lock(); defer { cond.unlock() }; return dropped }

    func send(_ data: Data, lossy: Bool = false) {
        cond.lock()
        defer { cond.unlock() }
        if closed { return }
        if lossy && queued + data.count > Self.lossyLimit {
            var kept: [(Data, Bool)] = []
            for item in queue {
                if item.1 && queued + data.count > Self.lossyLimit {
                    queued -= item.0.count
                    dropped += 1
                } else {
                    kept.append(item)
                }
            }
            queue = kept
            if queued + data.count > Self.lossyLimit {
                dropped += 1
                return
            }
        }
        queue.append((data, lossy))
        queued += data.count
        cond.signal()
    }

    func send(header: [String: Any], payload: Data = Data(), lossy: Bool = false) {
        if let data = try? PCCodec.encode(header, payload: payload) { send(data, lossy: lossy) }
    }

    func close() {
        cond.lock()
        let wasClosed = closed
        closed = true
        cond.broadcast()
        cond.unlock()
        if !wasClosed { shutdown(fd, SHUT_RDWR) }
    }

    private func writeLoop() {
        while true {
            cond.lock()
            while queue.isEmpty && !closed { cond.wait() }
            if closed { cond.unlock(); break }
            let (data, _) = queue.removeFirst()
            queued -= data.count
            cond.unlock()
            if !writeAll(data) { close(); break }
        }
        finished()
    }

    /// The second of the two threads to finish closes the descriptor, so neither thread can touch
    /// a reused descriptor number.
    private func finished() {
        cond.lock()
        alive -= 1
        let last = alive == 0
        cond.unlock()
        if last {
            Darwin.close(fd)
            onClose?()
        }
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base + off, raw.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    private func readExactly(_ count: Int) -> Data? {
        if count == 0 { return Data() }
        var buf = Data(count: count)
        var off = 0
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while off < count {
                let n = Darwin.read(fd, base + off, count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
        return ok ? buf : nil
    }

    private func readLoop() {
        while true {
            guard let head = readExactly(8) else { break }
            let hl = Int(PCCodec.readU32(head, at: 0)), pl = Int(PCCodec.readU32(head, at: 4))
            guard hl <= PCCodec.maxHeader, pl <= PCCodec.maxPayload,
                  let hdata = readExactly(hl), let payload = readExactly(pl),
                  let header = try? PCCodec.parseHeader(hdata) else { break }
            onFrame?(PCFrame(header: header, payload: payload))
        }
        close()
        finished()
    }
}

enum PCSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw PCChannelError("bad_request", "socket path too long")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for (i, b) in bytes.enumerated() { dst[i] = b }
            dst[bytes.count] = 0
        }
        return addr
    }

    static func connect(_ path: String) -> Int32? {
        guard var addr = try? address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 { Darwin.close(fd); return nil }
        return fd
    }
}
