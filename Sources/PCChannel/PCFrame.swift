import Foundation

/// An error carried over the channel (`err` frames) or raised locally.
public struct PCChannelError: Error, CustomStringConvertible, Sendable {
    public let code: String
    public let message: String
    public init(_ code: String, _ message: String = "") {
        self.code = code
        self.message = message
    }
    public var description: String { message.isEmpty ? code : "\(code): \(message)" }
}

/// One frame: a JSON header and a binary payload. See contracts/README.md.
public struct PCFrame: @unchecked Sendable {
    public var header: [String: Any]
    public var payload: Data

    public init(header: [String: Any], payload: Data = Data()) {
        self.header = header
        self.payload = payload
    }

    public var kind: String { header["kind"] as? String ?? "" }
    public var id: Int { (header["id"] as? NSNumber)?.intValue ?? 0 }
    public var method: String { header["method"] as? String ?? "" }
    public var topic: String { header["topic"] as? String ?? "" }
    public var body: [String: Any] { header["body"] as? [String: Any] ?? [:] }
}

public enum PCCodec {
    public static let version = 1
    public static let maxHeader = 1 << 20
    public static let maxPayload = 64 << 20

    public static func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }

    public static func header(_ kind: String, id: Int, method: String? = nil, topic: String? = nil,
                              body: [String: Any] = [:]) -> [String: Any] {
        var h: [String: Any] = ["v": version, "kind": kind, "id": id, "body": body, "ts": nowMs()]
        if let method { h["method"] = method }
        if let topic { h["topic"] = topic }
        return h
    }

    public static func encode(_ header: [String: Any], payload: Data = Data()) throws -> Data {
        let h = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys, .withoutEscapingSlashes])
        guard h.count <= maxHeader, payload.count <= maxPayload else {
            throw PCChannelError("too_large", "header \(h.count), payload \(payload.count)")
        }
        var out = Data(capacity: 8 + h.count + payload.count)
        appendU32(&out, UInt32(h.count))
        appendU32(&out, UInt32(payload.count))
        out.append(h)
        out.append(payload)
        return out
    }

    /// Decodes one frame from the start of `data`; returns the frame and the bytes it used.
    public static func decode(_ data: Data) throws -> (PCFrame, Int) {
        guard data.count >= 8 else { throw PCChannelError("short") }
        let base = data.startIndex
        let hl = Int(readU32(data, at: base)), pl = Int(readU32(data, at: base + 4))
        guard hl <= maxHeader, pl <= maxPayload else { throw PCChannelError("too_large") }
        guard data.count >= 8 + hl + pl else { throw PCChannelError("short") }
        let header = try parseHeader(data.subdata(in: (base + 8)..<(base + 8 + hl)))
        let payload = data.subdata(in: (base + 8 + hl)..<(base + 8 + hl + pl))
        return (PCFrame(header: header, payload: payload), 8 + hl + pl)
    }

    public static func parseHeader(_ data: Data) throws -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data), let h = obj as? [String: Any] else {
            throw PCChannelError("bad_header")
        }
        guard (h["v"] as? NSNumber)?.intValue == version else { throw PCChannelError("bad_version") }
        return h
    }

    static func appendU32(_ d: inout Data, _ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }

    static func readU32(_ d: Data, at i: Data.Index) -> UInt32 {
        UInt32(d[i]) << 24 | UInt32(d[i + 1]) << 16 | UInt32(d[i + 2]) << 8 | UInt32(d[i + 3])
    }
}
