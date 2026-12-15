import AppKit
import iShowKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: SettingsModel
    @ObservedObject var store: StoreModel

    var body: some View {
        TabView {
            LanguagesTab(settings: settings)
                .tabItem { Label("Languages", systemImage: "globe") }
            RecordingTab(settings: settings)
                .tabItem { Label("Recording", systemImage: "record.circle") }
            SecurityTab(store: store)
                .tabItem { Label("Security", systemImage: "lock") }
            BackupsTab(store: store)
                .tabItem { Label("Backups", systemImage: "externaldrive") }
        }
        .padding(.top, 8)
        .frame(width: 600, height: 520)
        .task { await settings.load() }
    }
}

private let languageChoices = [("en", "English"), ("fr", "French"), ("de", "German")]

private struct LanguagesTab: View {
    @ObservedObject var settings: SettingsModel

    var body: some View {
        Form {
            Picker("Translate into", selection: $settings.primary) {
                ForEach(languageChoices, id: \.0) { Text($0.1).tag($0.0) }
            }
            Toggle("Also translate my lines into the meeting's language", isOn: $settings.mirror)
            Picker("First guess for each call", selection: $settings.startLanguage) {
                ForEach(languageChoices, id: \.0) { Text($0.1).tag($0.0) }
            }
            Text("Lines in another language are recognised on their own.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Dictation language", selection: $settings.dictationLanguage) {
                Text("Detect").tag("auto")
                ForEach(languageChoices, id: \.0) { Text($0.1).tag($0.0) }
            }
            Toggle("Second, more accurate transcript after each call", isOn: $settings.afterCall)
            LabeledContent("Names and terms to listen for") {
                Button("Edit glossary…") { settings.openGlossary() }
            }
            footer(settings) { await settings.saveParse() }
        }
        .formStyle(.grouped)
        .disabled(!settings.loaded)
    }
}

private struct RecordingTab: View {
    @ObservedObject var settings: SettingsModel

    var body: some View {
        Form {
            Toggle("Open the live window when a call starts", isOn: $settings.openLiveOnCall)
            Toggle("Keep the live window above other windows", isOn: $settings.liveOnTop)
            LabeledContent("Start recording after") {
                Stepper("\(Int(settings.debounce)) s of call audio", value: $settings.debounce, in: 1...30)
            }
            LabeledContent("Stop recording after") {
                Stepper("\(Int(settings.grace)) s of silence", value: $settings.grace, in: 5...300, step: 5)
            }
            footer(settings) { await settings.saveCapture() }
        }
        .formStyle(.grouped)
    }
}

@MainActor
private func footer(_ settings: SettingsModel, save: @escaping () async -> Void) -> some View {
    HStack {
        if let m = settings.message { Text(m).font(.caption).foregroundStyle(.orange) }
        Spacer()
        Button("Save") { Task { await save() } }.keyboardShortcut(.defaultAction)
    }
}

private struct SecurityTab: View {
    @ObservedObject var store: StoreModel
    @State private var current = ""
    @State private var new1 = ""
    @State private var new2 = ""
    @State private var keyPassphrase = ""
    @State private var newKey: String?
    @State private var saved = false
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        if let key = newKey {
            RecoveryKeyView(key: key, saved: $saved) { newKey = nil; saved = false }
        } else {
            Form {
                Section("Change passphrase") {
                    SecureField("Current passphrase", text: $current)
                    SecureField("New passphrase", text: $new1)
                    SecureField("New passphrase again", text: $new2)
                    HStack {
                        Spacer()
                        Button("Change") { run {
                            if let p = StoreModel.problem(new1, new2) { message = p; return }
                            try await store.changePassphrase(current: current, passphrase: new1)
                            current = ""; new1 = ""; new2 = ""
                            message = "Passphrase changed."
                        } }
                        .disabled(current.isEmpty || new1.isEmpty || !store.isUnlocked)
                    }
                }
                Section("Recovery key") {
                    SecureField("Passphrase", text: $keyPassphrase)
                    HStack {
                        Text("A new key replaces the old one, which stops working.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Make a new recovery key") { run {
                            newKey = try await store.newRecoveryKey(current: keyPassphrase)
                            keyPassphrase = ""
                        } }
                        .disabled(keyPassphrase.isEmpty || !store.isUnlocked)
                    }
                }
                HStack {
                    if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button("Lock now") { run { await store.lock() } }.disabled(!store.isUnlocked)
                }
            }
            .formStyle(.grouped)
            .disabled(busy)
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = nil
        Task { @MainActor in
            do { try await work() } catch { message = describe(error) }
            busy = false
        }
    }
}

private struct BackupsTab: View {
    @ObservedObject var store: StoreModel
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        Form {
            LabeledContent("Folder") {
                HStack {
                    Text(store.backupDir ?? "–").lineLimit(1).truncationMode(.middle)
                    Button("Choose…") { choose() }
                }
            }
            Text("Backups stay encrypted. A folder on another disk survives this Mac failing; one on the same disk does not.")
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent("Last backup") {
                Text(store.lastBackupAt.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) }
                     ?? "never")
            }
            HStack {
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Back up now") {
                    busy = true
                    Task { @MainActor in
                        do { message = try await store.backupNow() } catch { message = describe(error) }
                        busy = false
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(!store.isUnlocked || busy)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use for backups"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in
            do { try await store.setBackupDir(url.path) } catch { message = describe(error) }
        }
    }
}
