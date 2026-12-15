import iShowKit
import SwiftUI

/// Everything PersonalCoach needs on this Mac, with a button for each step that needs you.
struct SetupView: View {
    @ObservedObject var setup: SetupModel
    @ObservedObject var store: StoreModel
    @ObservedObject var services: ServicesModel
    var openUnlock: () -> Void = {}
    @State private var importNote: String?
    @State private var importing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Setup").font(.title2.bold())
                section("Encryption") {
                    row(store.state == "unlocked" || store.state == "locked", store.summary) {
                        if store.state == "new" { Button("Set up…", action: openUnlock) }
                        if store.state == "locked" { Button("Unlock…", action: openUnlock) }
                    }
                }
                section("Start at login") {
                    row(services.allAtLogin,
                        services.allAtLogin ? "iShow and the six services start at login"
                            : (services.needsApproval ? "Waiting for your OK in Login Items" : "Not registered")) {
                        if !services.allAtLogin { Button("Start at login") { services.registerAgents() } }
                        if services.needsApproval { Button("Open Login Items…") { services.openLoginItems() } }
                    }
                }
                section("Permissions (asked for iOSService, the one app macOS sees)") {
                    ForEach(SetupModel.permissionKinds, id: \.0) { kind, name, why in
                        let state = setup.permissions[kind] ?? (kind == "notifications" ? "unknown" : "–")
                        row(state == "granted" ? true : (state == "–" || state == "unknown" ? nil : false),
                            "\(name): \(why)", trailing: state) {
                            if state != "granted" {
                                Button("Ask") { Task { await setup.request(kind) } }
                            }
                        }
                    }
                }
                section("Speech") {
                    row(setup.whisper == "ready", "Whisper (corrects each line): \(setup.whisper)") { EmptyView() }
                    ForEach([("en", "en-US", "English"), ("fr", "fr-FR", "French"), ("de", "de-DE", "German")],
                            id: \.0) { lang, locale, name in
                        let has = setup.hasSpeech(lang)
                        row(has, has ? "Apple live speech: \(name)"
                                     : "Apple live speech: \(name) not downloaded — Whisper writes \(name) lines a moment later") {
                            if !has && setup.speechSupported.contains(locale) {
                                if setup.installing.contains(locale) {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Button("Download") { Task { await setup.installSpeech(locale) } }
                                }
                            }
                        }
                    }
                }
                section("Translation") {
                    let missing = setup.missingPairs
                    row(setup.translationPairs.isEmpty ? nil : missing.isEmpty,
                        setup.translationPairs.isEmpty ? "Unknown"
                            : (missing.isEmpty ? "English, French and German, both ways, on this Mac"
                                               : "Not downloaded: \(missing.joined(separator: ", ")) — System Settings › General › Language & Region › Translation Languages")) {
                        EmptyView()
                    }
                }
                section("Old app's data") {
                    row(nil, importNote ?? "Meetings, transcripts and recordings from the previous PersonalCoach app.") {
                        if importing {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Import") {
                                importing = true
                                Task { @MainActor in
                                    do { importNote = try await store.importLegacy() } catch { importNote = describe(error) }
                                    importing = false
                                }
                            }
                            .disabled(!store.isUnlocked)
                        }
                    }
                }
                if let m = setup.message {
                    Text(m).font(.callout).foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("Check again") { Task { await setup.refresh(); await store.refresh() } }
                }
            }
            .padding(22)
        }
        .frame(width: 620, height: 760)
        .task { await setup.refresh() }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }

    private func row<A: View>(_ ok: Bool?, _ text: String, trailing: String? = nil,
                              @ViewBuilder action: () -> A) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: ok == true ? "checkmark.circle.fill" : (ok == false ? "exclamationmark.circle.fill" : "circle.dashed"))
                .foregroundStyle(ok == true ? Color.green : (ok == false ? Color.orange : Color.secondary))
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if let trailing { Text(trailing).font(.caption).foregroundStyle(.secondary) }
            action()
        }
    }
}
