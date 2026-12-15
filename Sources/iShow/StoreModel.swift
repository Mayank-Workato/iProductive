import AppKit
import Foundation
import iShowKit
import PCChannel

/// The encrypted store as iShow sees it: its state, and the passphrase, recovery-key and backup actions.
/// iShow never keeps a passphrase or recovery key: each is passed to iStore once and dropped.
@MainActor
final class StoreModel: ObservableObject {
    @Published private(set) var state = "down"          // new | locked | unlocked | down
    @Published private(set) var spoolPending = 0
    @Published private(set) var lastBackupAt: Double?
    @Published private(set) var backupDir: String?

    /// Called when the state changes, after the first answer from iStore; and at once if that answer came before
    /// the handler was set.
    var onStateChange: ((String) -> Void)? {
        didSet { if known && state != "down" { onStateChange?(state) } }
    }

    private let hub: Hub
    private var timer: Timer?
    private var known = false

    static let minimumLength = 8

    init(hub: Hub) {
        self.hub = hub
        hub.subscribe("istore", "store.state") { [weak self] _, _ in
            DispatchQueue.main.async { Task { await self?.refresh() } }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        Task { await refresh() }
    }

    var isUnlocked: Bool { state == "unlocked" }

    var summary: String {
        switch state {
        case "new": return "Encryption not set up"
        case "locked": return spoolPending > 0 ? "Locked (\(spoolPending) waiting)" : "Locked"
        case "unlocked": return "Unlocked"
        default: return "Store not running"
        }
    }

    func refresh() async {
        var next = "down"
        do {
            let s = try await hub.call("istore", "store.status", timeout: 5)
            next = s.str("state") ?? "down"
            spoolPending = s.int("spool_pending") ?? 0
            lastBackupAt = s.num("last_backup_at")
            if next == "unlocked", backupDir == nil,
               let d = try? await hub.call("istore", "store.backup_dir", timeout: 5) {
                backupDir = d.str("dest")
            }
        } catch {
            next = "down"
        }
        let changed = next != state || !known
        state = next
        if changed && next != "down" {
            known = true
            onStateChange?(next)
        }
    }

    /// Sample state for `iShow --snapshot`.
    func preview(state: String, spool: Int) {
        self.state = state
        spoolPending = spool
        backupDir = "~/Library/Application Support/PersonalCoach/backups"
        lastBackupAt = Date().timeIntervalSince1970 - 3600
    }

    /// Why a new passphrase can't be used, or nil.
    static func problem(_ passphrase: String, _ confirm: String) -> String? {
        if passphrase.count < minimumLength { return "Use at least \(minimumLength) characters." }
        if passphrase != confirm { return "The two passphrases are different." }
        return nil
    }

    func setup(passphrase: String) async throws -> String {
        let r = try await hub.call("istore", "store.setup", ["passphrase": passphrase], timeout: 120)
        await refresh()
        guard let key = r.str("recovery_key") else { throw PCChannelError("internal", "iStore sent no recovery key") }
        return key
    }

    /// Unlocks with the passphrase, or with the recovery key. Returns how many writes made while locked were added.
    @discardableResult
    func unlock(passphrase: String? = nil, recoveryKey: String? = nil) async throws -> Int {
        var body: Hub.Body = [:]
        if let passphrase { body["passphrase"] = passphrase }
        if let recoveryKey { body["recovery_key"] = recoveryKey }
        let r = try await hub.call("istore", "store.unlock", body, timeout: 300)
        await refresh()
        return r.int("applied") ?? 0
    }

    func resetPassphrase(recoveryKey: String, passphrase: String) async throws {
        _ = try await hub.call("istore", "store.reset_passphrase",
                               ["recovery_key": recoveryKey, "passphrase": passphrase], timeout: 120)
        await refresh()
    }

    func changePassphrase(current: String, passphrase: String) async throws {
        _ = try await hub.call("istore", "store.change_passphrase", ["current": current, "passphrase": passphrase],
                               timeout: 120)
    }

    func newRecoveryKey(current: String) async throws -> String {
        let r = try await hub.call("istore", "store.new_recovery_key", ["current": current], timeout: 120)
        guard let key = r.str("recovery_key") else { throw PCChannelError("internal", "iStore sent no recovery key") }
        return key
    }

    func lock() async {
        _ = try? await hub.call("istore", "store.lock", timeout: 10)
        await refresh()
    }

    func backupNow() async throws -> String {
        let r = try await hub.call("istore", "store.backup", timeout: 1800)
        await refresh()
        let snap = r.str("snapshot").map { URL(fileURLWithPath: $0).lastPathComponent } ?? "a snapshot"
        return "Backed up (\(snap), \(r.int("media_copied") ?? 0) new recording files)."
    }

    func setBackupDir(_ path: String) async throws {
        let r = try await hub.call("istore", "store.backup_dir", ["dest": path], timeout: 10)
        backupDir = r.str("dest")
    }

    /// Imports the old app's database and recordings.
    func importLegacy() async throws -> String {
        let r = try await hub.call("istore", "store.import_legacy", ["with_media": true], timeout: 3600)
        let tables = r.dict("tables") ?? [:]
        let added = tables.values.compactMap { ($0 as? [String: Any])?.int("added") }.reduce(0, +)
        let meetings = (tables["event"] as? [String: Any])?.int("added") ?? 0
        let files = r.dict("media")?.int("files") ?? 0
        return "Imported \(meetings) meetings, \(added) rows in all, and \(files) recording files."
    }
}

/// Puts a secret on the clipboard and takes it off again after a minute, if it is still there.
@MainActor
func copySecret(_ text: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
    let count = pb.changeCount
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
        if pb.changeCount == count { pb.clearContents() }
    }
}
