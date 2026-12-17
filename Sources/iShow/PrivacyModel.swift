import AppKit
import Foundation
import iShowKit

/// Settings › Privacy: redaction rules, applying them to stored text, the decrypted export, and what left the Mac.
@MainActor
final class PrivacyModel: ObservableObject {
    @Published private(set) var rules: [RedactionRule] = []
    @Published private(set) var outbound: [OutboundRow] = []
    @Published private(set) var busy = false
    @Published var message: String?
    @Published private(set) var exportedFolder: String?

    private let hub: Hub
    private var previewing = false

    init(hub: Hub) {
        self.hub = hub
    }

    func load() async {
        guard !previewing else { return }
        if let r = try? await hub.call("istore", "store.query", ["table": "redaction", "order_by": "created_at",
                                                                  "limit": 500], timeout: 5) {
            rules = (r["rows"] as? [[String: Any]] ?? []).compactMap(RedactionRule.init)
        }
        if let o = try? await hub.call("iconnect", "connect.outbound", ["limit": 200], timeout: 5) {
            outbound = (o["rows"] as? [[String: Any]] ?? []).compactMap(OutboundRow.init)
        }
    }

    /// Adds a rule; it applies to everything stored from now on. Returns false when it was refused.
    func add(pattern: String, isRegex: Bool, replacement: String) async -> Bool {
        let (row, problem) = RedactionRule.row(pattern: pattern, isRegex: isRegex, replacement: replacement)
        guard let row else { message = problem; return false }
        return await run { _ = try await self.hub.call("istore", "store.put", ["table": "redaction", "rows": [row]], timeout: 10) }
    }

    func remove(_ rule: RedactionRule) async {
        _ = await run { _ = try await self.hub.call("istore", "store.delete", ["table": "redaction", "ids": [rule.id]], timeout: 10) }
    }

    /// Rewrites text stored earlier with the rules. Only after the person confirmed: it cannot be undone.
    func applyToStored() async {
        var changed = 0
        let ok = await run {
            let r = try await self.hub.call("istore", "store.redact_existing", ["confirm": true], timeout: 600)
            changed = (r.dict("changed") ?? [:]).values.compactMap { ($0 as? NSNumber)?.intValue }.reduce(0, +)
        }
        if ok { message = changed == 0 ? "Nothing stored earlier matched the rules." : "Rewrote \(changed) stored text\(changed == 1 ? "" : "s")." }
    }

    /// Writes a decrypted copy of your data into a new folder inside `folder`. Only after the person confirmed.
    func export(to folder: URL) async {
        exportedFolder = nil
        var path: String?
        let ok = await run {
            let r = try await self.hub.call("istore", "store.export", ["dest": folder.path], timeout: 900)
            path = r.str("folder")
        }
        if ok, let path {
            exportedFolder = path
            message = "Exported to \((path as NSString).lastPathComponent)."
        }
    }

    func showExport() {
        guard let p = exportedFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    }

    private func run(_ work: @escaping () async throws -> Void) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            try await work()
            message = nil
            await load()
            return true
        } catch {
            message = describe(error)
            return false
        }
    }

    /// Sample state for `iShow --snapshot`.
    func preview() {
        previewing = true
        let now = Date().timeIntervalSince1970
        rules = [["id": "r1", "pattern": "Project Falcon", "is_regex": 0, "replacement": "[project]"],
                 ["id": "r2", "pattern": #"\b\d{4}[ -]?\d{4}[ -]?\d{4}[ -]?\d{4}\b"#, "is_regex": 1,
                  "replacement": "[card]"]].compactMap(RedactionRule.init)
        outbound = [
            ["id": "o1", "at": now - 300, "app": "ishow", "kind": "draft",
             "summary": "Gmail: email draft — Follow-up: Acme integration review"],
            ["id": "o2", "at": now - 4000, "app": "ibrain", "kind": "search",
             "summary": "Docs: \"retry options for failed invoice sync jobs\""],
            ["id": "o3", "at": now - 9000, "app": "ishow", "kind": "calendar",
             "summary": "Google Calendar: calendar entry — Send the Acme renewal quote"],
        ].compactMap(OutboundRow.init)
    }
}
