import AppKit
import iShowKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: SettingsModel
    @ObservedObject var store: StoreModel
    let connections: ConnectionsModel
    let privacy: PrivacyModel

    var body: some View {
        TabView {
            LanguagesTab(settings: settings)
                .tabItem { Label("Languages", systemImage: "globe") }
            RecordingTab(settings: settings)
                .tabItem { Label("Recording", systemImage: "record.circle") }
            AssistantTab(settings: settings)
                .tabItem { Label("Assistant", systemImage: "sparkles") }
            SecurityTab(store: store)
                .tabItem { Label("Security", systemImage: "lock") }
            BackupsTab(store: store)
                .tabItem { Label("Backups", systemImage: "externaldrive") }
            ConnectionsTab(model: connections)
                .tabItem { Label("Connections", systemImage: "network") }
            PrivacyTab(model: privacy, store: store)
                .tabItem { Label("Privacy", systemImage: "hand.raised") }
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

private struct AssistantTab: View {
    @ObservedObject var settings: SettingsModel

    var body: some View {
        Form {
            Section {
                Picker("AI model", selection: $settings.model) {
                    ForEach(settings.models, id: \.key) { m in
                        Text(m.installed ? m.name : "\(m.name) (not downloaded)").tag(m.key)
                    }
                }
                Text("Runs on this Mac only. The larger model writes better suggestions and needs more memory "
                     + "beside the call.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Suggestions during calls", isOn: $settings.liveSuggestions)
                LabeledContent("Every") {
                    Stepper("\(Int(settings.interval)) s", value: $settings.interval, in: 10...120, step: 5)
                }
                .disabled(!settings.liveSuggestions)
                Toggle("Answers from knowledge servers", isOn: $settings.knowledgeAnswers)
                Text("For an answer, a short search phrase goes to your knowledge servers in Connections; never "
                     + "the transcript. Each phrase is logged.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Notes, commitments, briefs and digest", isOn: $settings.insights)
                Picker("Morning digest after", selection: $settings.digestHour) {
                    ForEach(4..<13, id: \.self) { h in Text(String(format: "%02d:00", h)).tag(h) }
                }
                .disabled(!settings.insights)
                Text("Between calls the model writes meeting notes, finds commitments in Slack and Gmail, "
                     + "prepares a brief for meetings in the next 3 hours, and writes a digest each morning.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Coaching numbers and nudges", isOn: $settings.coaching)
                Toggle("WSS scorecard after customer calls", isOn: $settings.wss)
                    .disabled(!settings.coaching)
                Text("Talk ratio, questions and monologues from the transcript; during a call, a nudge after a "
                     + "long monologue. After customer calls, which WSS areas were covered, with quotes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Propose a follow-up email after customer calls", isOn: $settings.drafts)
                    .disabled(!settings.insights)
                Text("Drafts wait in Home › Drafts. Nothing reaches Gmail, Slack or your calendar until you approve "
                     + "it there, and PersonalCoach never sends anything: you send drafts yourself.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            footer(settings) { await settings.saveBrain() }
        }
        .formStyle(.grouped)
        .disabled(!settings.brainLoaded)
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

struct PrivacyTab: View {
    @ObservedObject var model: PrivacyModel
    @ObservedObject var store: StoreModel
    @State private var pattern = ""
    @State private var isRegex = false
    @State private var replacement = ""
    @State private var confirmApply = false
    @State private var exportFolder: URL?

    var body: some View {
        Form {
            Section {
                ForEach(model.rules) { r in
                    HStack {
                        Text(r.pattern).font(r.isRegex ? .body.monospaced() : .body).lineLimit(1).truncationMode(.middle)
                        if r.isRegex { Text("expression").font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Text("→ \(r.replacement)").foregroundStyle(.secondary)
                        Button { Task { await model.remove(r) } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove this rule (text already stored stays as it is)")
                    }
                }
                HStack {
                    TextField("Rule", text: $pattern, prompt: Text("Word, phrase or expression"))
                        .textFieldStyle(.roundedBorder).labelsHidden()
                    Toggle("Expression", isOn: $isRegex).toggleStyle(.checkbox).fixedSize()
                    TextField("Replace with", text: $replacement, prompt: Text("[redacted]"))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 110)
                    Button("Add") {
                        Task { if await model.add(pattern: pattern, isRegex: isRegex, replacement: replacement) {
                            pattern = ""; replacement = ""; isRegex = false
                        } }
                    }
                    .disabled(pattern.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                HStack {
                    Text("Replaced in every transcript, message, note and draft stored from now on, so it never "
                         + "leaves the Mac either.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Apply to Stored Text…") { confirmApply = true }.disabled(model.rules.isEmpty)
                }
            } header: { Text("Redaction") }
            Section {
                HStack {
                    Text("A decrypted copy of your meetings, messages, notes and items, one JSON Lines file per "
                         + "table. Sign-ins, vectors and recordings are left out.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Export…") { chooseExportFolder() }
                }
                if model.exportedFolder != nil {
                    Button("Show the export in Finder") { model.showExport() }.buttonStyle(.link)
                }
            } header: { Text("Export") }
            Section {
                if model.outbound.isEmpty {
                    Text("Nothing has left the Mac yet.").foregroundStyle(.secondary)
                }
                ForEach(model.outbound) { o in
                    HStack(alignment: .firstTextBaseline) {
                        Text(o.kindLabel).font(.caption.bold()).frame(width: 64, alignment: .leading)
                        Text(o.summary).lineLimit(1).truncationMode(.tail)
                        Spacer()
                        Text(dayAndTime(o.at)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("What left the Mac") }
            if model.message != nil || model.busy {
                HStack {
                    if let m = model.message { Text(m).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(!store.isUnlocked || model.busy)
        .task { await model.load() }
        .confirmationDialog("Rewrite text stored earlier?", isPresented: $confirmApply) {
            Button("Rewrite Stored Text", role: .destructive) { Task { await model.applyToStored() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every stored transcript, message, note, item and draft that matches a rule is changed for good. "
                 + "This cannot be undone, and backups made before keep the original text.")
        }
        .confirmationDialog("Export your data unencrypted?", isPresented: Binding(
            get: { exportFolder != nil }, set: { if !$0 { exportFolder = nil } })) {
            Button("Export") {
                if let f = exportFolder { Task { await model.export(to: f) } }
                exportFolder = nil
            }
            Button("Cancel", role: .cancel) { exportFolder = nil }
        } message: {
            Text("The copy in \(exportFolder?.lastPathComponent ?? "that folder") is not encrypted: anyone who can "
                 + "open the folder can read your meetings and messages. Delete it when you no longer need it.")
        }
    }

    private func chooseExportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "A new folder named \"PersonalCoach export …\" is made inside the folder you choose."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportFolder = url
    }
}
