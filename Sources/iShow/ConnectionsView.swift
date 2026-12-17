import AppKit
import iShowKit
import SwiftUI

/// Opens by itself only when iConnect has no usable sign-in or key for a server. Lists just those servers (and
/// ones finished from here this launch, so you can see them turn connected).
struct SignInView: View {
    @ObservedObject var model: ConnectionsModel
    var close: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Sign in to your servers", systemImage: "person.badge.key")
                .font(.title2.weight(.semibold))
            Text("PersonalCoach has no working sign-in for these servers, so it cannot read them. Servers that are "
                 + "already signed in are not shown.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            let rows = model.list.forWindow
            if rows.isEmpty {
                Label("All servers are connected.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(rows) { s in
                            ServerCard(server: s, model: model)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            HStack {
                Text("Sign-ins open in your browser. What you sign in with stays encrypted on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(rows.allSatisfy { $0.status == "ready" } ? "Done" : "Later") { close() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 540, height: 580)
    }
}

/// One server in the sign-in window: a Sign in button, or a field for the address with its key.
private struct ServerCard: View {
    let server: MCPServer
    @ObservedObject var model: ConnectionsModel
    @State private var address = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.name).font(.headline)
                    Text(server.host).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                StatusPill(server: server)
            }
            if server.status == "ready" {
                EmptyView()
            } else if server.usesKey {
                HStack {
                    SecureField("Server address with its key", text: $address)
                        .textFieldStyle(.roundedBorder)
                    Button("Save") { model.setKey(server.id, address: address); address = "" }
                        .disabled(address.isEmpty || model.busy.contains(server.id))
                }
            } else if server.status == "signing_in" {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser.").font(.callout)
                    Spacer()
                    Button("Open again") { model.signIn(server.id) }
                    Button("Cancel") { model.cancelSignIn(server.id) }
                }
            } else {
                HStack {
                    if !server.message.isEmpty && server.message != "Sign in to connect" {
                        Text(server.message).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if model.busy.contains(server.id) { ProgressView().controlSize(.small) }
                    Button("Sign in…") { model.signIn(server.id) }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy.contains(server.id))
                }
            }
            if server.usesKey, server.status == "needs_key", !server.message.isEmpty {
                Text(server.message).font(.caption).foregroundStyle(.secondary)
            }
            if let e = model.errors[server.id] {
                Text(e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2)))
    }
}

struct StatusPill: View {
    let server: MCPServer

    var body: some View {
        Label(server.statusText, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    private var symbol: String {
        switch server.status {
        case "ready": return "checkmark.circle.fill"
        case "needs_sign_in", "needs_key": return "key.fill"
        case "signing_in", "checking": return "hourglass"
        case "error": return "exclamationmark.triangle.fill"
        case "locked": return "lock.fill"
        default: return "circle"
        }
    }

    private var color: Color {
        switch server.status {
        case "ready": return .green
        case "needs_sign_in", "needs_key": return .orange
        case "error": return .red
        default: return .secondary
        }
    }
}

/// Settings › Connections: every server, with sign in / sign out, check, remove, and adding one.
struct ConnectionsTab: View {
    @ObservedObject var model: ConnectionsModel
    @State private var address = ""
    @State private var name = ""
    @State private var role = "slack"
    @State private var confirmRemove: MCPServer?

    var body: some View {
        Form {
            if !model.reachable {
                Text("iConnect is not running. Start it from Services.").foregroundStyle(.secondary)
            } else if !model.storeUnlocked {
                Text("Unlock the store to see your servers: their sign-ins are kept in it.")
                    .foregroundStyle(.secondary)
            }
            Section("Servers") {
                if model.servers.isEmpty {
                    Text("No servers yet.").foregroundStyle(.secondary)
                }
                ForEach(model.servers) { s in
                    row(s)
                }
            }
            Section("Add a server") {
                TextField("Name", text: $name)
                Picker("Kind", selection: $role) {
                    ForEach(MCPServer.roles, id: \.0) { Text($0.1).tag($0.0) }
                }
                TextField("Address", text: $address, prompt: Text("https://…  (with ?key=… if it signs in with a key)"))
                HStack {
                    if let e = model.errors["new"] { Text(e).font(.caption).foregroundStyle(.red) }
                    Spacer()
                    if model.busy.contains("new") { ProgressView().controlSize(.small) }
                    Button("Add") {
                        Task { if await model.add(address: address, name: name, role: role) { address = ""; name = "" } }
                    }
                    .disabled(address.isEmpty || model.busy.contains("new"))
                }
                Text("An address with a key in it connects at once. One without opens a sign-in when you press Sign in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .disabled(!model.storeUnlocked)
        .confirmationDialog("Remove \(confirmRemove?.name ?? "")?", isPresented: Binding(
            get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }), presenting: confirmRemove) { s in
            Button("Remove", role: .destructive) { model.remove(s.id) }
        } message: { _ in
            Text("Its sign-in is forgotten on this Mac. Messages already read stay in the store.")
        }
        .task { await model.refresh() }
    }

    @ViewBuilder
    private func row(_ s: MCPServer) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.name)
                    Text(detail(s)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                StatusPill(server: s)
                Menu {
                    if (s.needsPerson || s.status == "signed_out") && !s.usesKey {
                        Button("Sign in…") { model.signIn(s.id) }
                    }
                    if s.status == "ready", ["slack", "gmail", "calendar", "zoom"].contains(s.role ?? "") {
                        Button("Read now") { model.readNow(s.id) }
                    }
                    if s.status == "ready" || s.status == "error" {
                        Button("Check now") { model.check(s.id) }
                        Button(s.usesKey ? "Forget key" : "Sign out") { model.signOut(s.id) }
                    }
                    Button(s.enabled ? "Turn off" : "Turn on") { model.setEnabled(s.id, !s.enabled) }
                    Divider()
                    Button("Remove…", role: .destructive) { confirmRemove = s }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 28)
            }
            if s.usesKey && (s.needsPerson || s.status == "signed_out") {
                KeyField(id: s.id, model: model)
            }
            if s.status == "error" || (!s.message.isEmpty && s.needsPerson && s.message != "Sign in to connect") {
                Text(s.message).font(.caption).foregroundStyle(s.status == "error" ? .red : .secondary)
            }
            if let e = model.errors[s.id] { Text(e).font(.caption).foregroundStyle(.red) }
        }
    }

    private func detail(_ s: MCPServer) -> String {
        var parts = [s.roleName, s.host]
        if let read = s.readText() {
            parts.append(read)
        } else if s.tools > 0 {
            parts.append("\(s.tools) tools, \(s.allowedTools) for reading")
        }
        return parts.joined(separator: " · ")
    }
}

private struct KeyField: View {
    let id: String
    @ObservedObject var model: ConnectionsModel
    @State private var address = ""

    var body: some View {
        HStack {
            SecureField("Server address with its key", text: $address).textFieldStyle(.roundedBorder)
            Button("Save") { model.setKey(id, address: address); address = "" }
                .disabled(address.isEmpty || model.busy.contains(id))
        }
    }
}
