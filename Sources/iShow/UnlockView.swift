import AppKit
import iShowKit
import SwiftUI

/// First run (choose a passphrase, then see the recovery key once), unlock, and recovery with the recovery key.
struct UnlockView: View {
    @ObservedObject var store: StoreModel
    var done: () -> Void = {}

    enum Mode { case passphrase, recovery }
    @State private var mode = Mode.passphrase
    @State private var passphrase = ""
    @State private var confirm = ""
    @State private var recoveryKey = ""
    @State private var busy = false
    @State private var error: String?
    @State private var shownKey: String?
    @State private var saved = false
    @State private var unlocked: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let key = shownKey {
                RecoveryKeyView(key: key, saved: $saved) {
                    shownKey = nil
                    done()
                }
            } else if store.state == "new" {
                setup
            } else if store.state == "unlocked" {
                unlockedView
            } else if mode == .recovery {
                recovery
            } else {
                unlock
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout)
            }
        }
        .padding(24)
        .frame(width: 460)
        .disabled(busy)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Set up encryption").font(.title2.bold())
            Text("Everything PersonalCoach keeps — recordings, transcripts, messages — is encrypted with a key that only "
                 + "your passphrase opens. There is no way to read it without the passphrase or the recovery key.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
            SecureField("Passphrase", text: $passphrase)
            SecureField("Passphrase again", text: $confirm)
            Text("At least \(StoreModel.minimumLength) characters. Four or more unrelated words are easy to remember and hard to guess.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Create encrypted store") { run {
                    if let p = StoreModel.problem(passphrase, confirm) { throw Problem(p) }
                    shownKey = try await store.setup(passphrase: passphrase)
                    passphrase = ""; confirm = ""
                } }
                .keyboardShortcut(.defaultAction)
                .disabled(passphrase.isEmpty)
            }
        }
    }

    private var unlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Unlock PersonalCoach").font(.title2.bold())
            Text(store.spoolPending > 0
                 ? "\(store.spoolPending) items recorded while locked will be added when you unlock."
                 : "Recording works while locked; reading and searching need the passphrase.")
                .foregroundStyle(.secondary)
            SecureField("Passphrase", text: $passphrase)
                .onSubmit(submitUnlock)
            HStack {
                Button("Forgot it? Use the recovery key") { mode = .recovery; error = nil }
                    .buttonStyle(.link)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Unlock", action: submitUnlock)
                    .keyboardShortcut(.defaultAction)
                    .disabled(passphrase.isEmpty)
            }
        }
    }

    private func submitUnlock() {
        run {
            let n = try await store.unlock(passphrase: passphrase)
            passphrase = ""
            unlocked = n > 0 ? "Unlocked. \(n) items recorded while locked were added." : nil
            if n == 0 { done() }
        }
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recover with the recovery key").font(.title2.bold())
            Text("Enter the recovery key you saved at setup, and choose a new passphrase.")
                .foregroundStyle(.secondary)
            TextField("Recovery key", text: $recoveryKey)
                .font(.body.monospaced())
            SecureField("New passphrase", text: $passphrase)
            SecureField("New passphrase again", text: $confirm)
            HStack {
                Button("Back") { mode = .passphrase; error = nil }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Set new passphrase") { run {
                    if let p = StoreModel.problem(passphrase, confirm) { throw Problem(p) }
                    try await store.resetPassphrase(recoveryKey: recoveryKey.trimmingCharacters(in: .whitespaces),
                                                    passphrase: passphrase)
                    recoveryKey = ""; passphrase = ""; confirm = ""
                    mode = .passphrase
                    unlocked = "Unlocked with the recovery key; your new passphrase is set. The recovery key still works."
                } }
                .keyboardShortcut(.defaultAction)
                .disabled(recoveryKey.isEmpty || passphrase.isEmpty)
            }
        }
    }

    private var unlockedView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Unlocked", systemImage: "lock.open.fill").font(.title2.bold())
            Text(unlocked ?? "Your data is open to PersonalCoach until you lock it or log out.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Lock now") { run { await store.lock() } }
                Spacer()
                Button("Close") { unlocked = nil; done() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    struct Problem: LocalizedError {
        let text: String
        init(_ t: String) { text = t }
        var errorDescription: String? { text }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        error = nil
        Task { @MainActor in
            do { try await work() } catch { self.error = (error as? Problem)?.text ?? describe(error) }
            busy = false
        }
    }
}

/// Shown once: the recovery key, with copy and save, and a check before it goes away.
struct RecoveryKeyView: View {
    let key: String
    @Binding var saved: Bool
    var done: () -> Void
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your recovery key").font(.title2.bold())
            Text("If you forget your passphrase, this key is the only way back in. It is shown once. Keep it somewhere "
                 + "safe and separate from this Mac, such as a password manager or on paper.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(key)
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
            HStack {
                Button("Copy") {
                    copySecret(key)
                    note = "Copied. The clipboard is cleared in a minute."
                }
                Button("Save to a file…") { save() }
                Spacer()
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            Toggle("I have saved the recovery key somewhere safe", isOn: $saved)
            HStack {
                Spacer()
                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!saved)
            }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "PersonalCoach recovery key.txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = "PersonalCoach recovery key\n\n\(key)\n\nCreated \(Date().formatted(date: .long, time: .shortened)).\n"
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            note = "Saved to \(url.lastPathComponent). Move it off this Mac if you can."
        } catch {
            note = "Could not save: \(error.localizedDescription)"
        }
    }
}
