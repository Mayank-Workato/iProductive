import Foundation
import PCChannel

/// The Swift side of the local channel: shared fixtures, request/response, subscriptions,
/// errors, reconnects and lossy dropping.
func runChannelTests() {
    print("\n--- Local channel (Swift) ---")

    test("channel: shared fixtures decode and re-encode") {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../contracts/fixtures/frames.json").standardized
        let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [[String: Any]]
        try expect(cases.count >= 5, "fixtures present")
        for c in cases {
            let name = c["name"] as! String
            let frame = Data(hex: c["frame_hex"] as! String)
            let (f, used) = try PCCodec.decode(frame)
            try assertEqual(used, frame.count, name)
            try expect(NSDictionary(dictionary: f.header).isEqual(to: c["header"] as! [String: Any]), "\(name) header")
            try assertEqual(f.payload, Data(hex: c["payload_hex"] as! String), "\(name) payload")
            let again = try PCCodec.encode(f.header, payload: f.payload)
            let (f2, _) = try PCCodec.decode(again)
            try expect(NSDictionary(dictionary: f2.header).isEqual(to: f.header), "\(name) round trip")
        }
    }

    test("channel: rejects a wrong version") {
        let bad = try PCCodec.encode(["v": 2, "kind": "req"])
        var threw = false
        do { _ = try PCCodec.decode(bad) } catch { threw = true }
        try expect(threw)
    }

    let dir = "/tmp/pcs\(getpid())"
    try? FileManager.default.removeItem(atPath: dir)
    let paths = PCPaths(home: dir)

    test("channel: request, error, subscribe, filter, reconnect") {
        let server = PCServer(app: "istore", paths: paths)
        server.handle("test.echo") { body, payload in (["got": body], payload) }
        try server.start()
        var mode = stat()
        stat(paths.run.path, &mode)
        try assertEqual(Int(mode.st_mode & 0o777), 0o700, "run folder private")
        stat(paths.socket("istore").path, &mode)
        try assertEqual(Int(mode.st_mode & 0o777), 0o600, "socket private")

        let client = PCClient(app: "istore", paths: paths)
        try client.connect()
        let (body, payload) = try client.requestSync("test.echo", body: ["a": "é"], payload: Data([0, 1]))
        try assertEqual((body["got"] as? [String: Any])?["a"] as? String, "é")
        try assertEqual(payload, Data([0, 1]))

        do {
            _ = try client.requestSync("nope")
            throw TestError("unknown method must fail")
        } catch let e as PCChannelError {
            try assertEqual(e.code, "unknown_method")
        }
        let health = try client.requestSync("health.ping").0
        try assertEqual(health["app"] as? String, "istore")
        try assertEqual(health["status"] as? String, "ok")

        let got = Locked<[String]>([])
        let sid = try client.subscribe("audio", filter: ["track": "mic"]) { b, _ in got.mutate { $0.append(b["track"] as! String) } }
        server.publish("audio", body: ["track": "system"])
        server.publish("audio", body: ["track": "mic"])
        Thread.sleep(forTimeInterval: 0.1)
        try assertEqual(got.value, ["mic"])

        // Restart the server: the client reconnects and re-subscribes.
        server.stop()
        let server2 = PCServer(app: "istore", paths: paths)
        server2.handle("test.echo") { body, payload in (["got": body], payload) }
        try server2.start()
        var waited = 0
        while (server2.subscriberCount("audio") == 0 || !client.isConnected) && waited < 200 {
            Thread.sleep(forTimeInterval: 0.02); waited += 1
        }
        server2.publish("audio", body: ["track": "mic"])
        Thread.sleep(forTimeInterval: 0.1)
        try assertEqual(got.value, ["mic", "mic"], "re-subscribed after restart")
        client.unsubscribe(sid)
        Thread.sleep(forTimeInterval: 0.05)
        try assertEqual(server2.subscriberCount("audio"), 0)

        // Round trip time.
        var times: [Double] = []
        for _ in 0..<300 {
            let t = Date()
            _ = try client.requestSync("test.echo", body: ["i": 1])
            times.append(Date().timeIntervalSince(t) * 1000)
        }
        times.sort()
        let p95 = times[Int(Double(times.count) * 0.95)]
        print("  channel round trip Swift↔Swift p50 \(String(format: "%.2f", times[times.count / 2])) ms, p95 \(String(format: "%.2f", p95)) ms")
        try expect(p95 < 5, "p95 \(p95) ms")
        client.close()
        server2.stop()
    }

    test("channel: second instance is refused") {
        let a = PCServer(app: "icapture", paths: paths)
        try a.start()
        defer { a.stop() }
        var threw = false
        do { try PCServer(app: "icapture", paths: paths).start() } catch { threw = true }
        try expect(threw)
    }

    try? FileManager.default.removeItem(atPath: dir)
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return v }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}

extension Data {
    init(hex: String) {
        var d = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            d.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        self = d
    }
}
