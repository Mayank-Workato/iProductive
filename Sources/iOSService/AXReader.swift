import ApplicationServices
import Foundation
import PCChannel

/// Reads the text a call app shows (captions, speaker names, chat) through the Accessibility API.
/// iCapture's per-app adapters pick the captions out of this list.
///
///   ax.trusted {prompt?}                       -> {trusted}
///   ax.texts {pid, max_nodes?: 3000, max_depth?: 40, window_title?, web?: true}
///       web: asks Chromium and Electron apps to expose their web content (AXManualAccessibility),
///       which Meet in Chrome, Teams and Slack need before their captions can be read.
///       -> {nodes: [{depth, role, subrole, id, title, value, desc, x, y, w, h}], truncated}
///   Only nodes that carry text are returned, in document order; `depth` keeps the structure.
enum AXReader {
    static func register(_ server: PCServer) {
        server.handle("ax.trusted") { body, _ in
            let prompt = (body["prompt"] as? Bool) ?? false
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
            return (["trusted": AXIsProcessTrustedWithOptions(opts)], Data())
        }
        server.handle("ax.texts") { body, _ in
            guard AXIsProcessTrusted() else { throw PCChannelError("forbidden", "Accessibility permission is off") }
            guard let pid = (body["pid"] as? NSNumber)?.int32Value else { throw PCChannelError("bad_request", "pid") }
            let maxNodes = (body["max_nodes"] as? NSNumber)?.intValue ?? 3000
            let maxDepth = (body["max_depth"] as? NSNumber)?.intValue ?? 40
            let titleFilter = body["window_title"] as? String
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.5)
            if (body["web"] as? Bool) ?? true {
                AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }
            var nodes: [[String: Any]] = []
            var visited = 0
            var truncated = false
            for window in children(app, attribute: kAXWindowsAttribute) {
                if let t = titleFilter, string(window, kAXTitleAttribute)?.contains(t) != true { continue }
                walk(window, depth: 0, maxDepth: maxDepth, maxNodes: maxNodes, visited: &visited,
                     truncated: &truncated, out: &nodes)
            }
            return (["nodes": nodes, "truncated": truncated], Data())
        }
    }

    private static func walk(_ el: AXUIElement, depth: Int, maxDepth: Int, maxNodes: Int, visited: inout Int,
                             truncated: inout Bool, out: inout [[String: Any]]) {
        visited += 1
        if visited > maxNodes { truncated = true; return }
        let role = string(el, kAXRoleAttribute) ?? ""
        let title = string(el, kAXTitleAttribute)
        let value = string(el, kAXValueAttribute)
        let desc = string(el, kAXDescriptionAttribute)
        if [title, value, desc].contains(where: { !($0 ?? "").isEmpty }) {
            var node: [String: Any] = ["depth": depth, "role": role]
            if let s = string(el, kAXSubroleAttribute) { node["subrole"] = s }
            if let s = string(el, kAXIdentifierAttribute) { node["id"] = s }
            if let title, !title.isEmpty { node["title"] = title }
            if let value, !value.isEmpty { node["value"] = value }
            if let desc, !desc.isEmpty { node["desc"] = desc }
            if let f = frame(el) { node["x"] = f.minX; node["y"] = f.minY; node["w"] = f.width; node["h"] = f.height }
            out.append(node)
        }
        guard depth < maxDepth else { truncated = true; return }
        for child in children(el, attribute: kAXChildrenAttribute) {
            walk(child, depth: depth + 1, maxDepth: maxDepth, maxNodes: maxNodes, visited: &visited,
                 truncated: &truncated, out: &out)
            if visited > maxNodes { return }
        }
    }

    private static func children(_ el: AXUIElement, attribute: String) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &ref) == .success,
              let list = ref as? [AXUIElement] else { return [] }
        return list
    }

    private static func string(_ el: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &ref) == .success else { return nil }
        if let s = ref as? String { return s }
        if let n = ref as? NSNumber { return n.stringValue }
        return nil
    }

    private static func frame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &p)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }
}
