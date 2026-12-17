import AppKit
import iShowKit
import SwiftUI

/// The live window's right-hand column: iBrain's suggestions for this call, newest first.
struct SuggestionsPanel: View {
    @ObservedObject var model: SuggestionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Suggestions").font(.headline)
                Spacer()
                if model.list.newCount > 0 {
                    Text("\(model.list.newCount) new").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            if let note = model.modelState ?? model.error {
                Text(note).font(.caption).foregroundStyle(.orange)
                    .padding(.horizontal, 12).padding(.bottom, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if model.shown.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "sparkles").font(.title2).foregroundStyle(.tertiary)
                    Text("Action items, reminders and answers show up here during a call.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Spacer()
                }
                .padding(16)
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(model.shown) { s in
                            SuggestionCard(s: s, model: model)
                        }
                    }
                    .padding(10)
                }
            }
        }
        .frame(minWidth: 240, idealWidth: 290, maxWidth: 360)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }
}

struct SuggestionCard: View {
    let s: Suggestion
    @ObservedObject var model: SuggestionsModel
    @State private var editing = false
    @State private var text = ""
    @State private var owner = ""
    @State private var due = ""

    private var accepted: Bool { s.status == "accepted" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: s.symbol).foregroundStyle(tint)
                Text(s.kindName).font(.caption.weight(.semibold)).foregroundStyle(tint)
                Spacer()
                if accepted {
                    Label("Saved", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon)
                        .font(.caption).foregroundStyle(.green)
                }
            }
            if let q = s.question {
                Text(q).font(.caption).foregroundStyle(.secondary).italic()
                    .fixedSize(horizontal: false, vertical: true)
            }
            if editing {
                TextField("Action item", text: $text, axis: .vertical).textFieldStyle(.roundedBorder)
                HStack {
                    TextField("Owner", text: $owner).textFieldStyle(.roundedBorder)
                    TextField("Due", text: $due).textFieldStyle(.roundedBorder).frame(width: 90)
                }
            } else {
                Text(s.text).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let o = s.ownerLine() {
                    Text(o).font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(s.snippets.enumerated()), id: \.offset) { _, sn in
                HStack(spacing: 4) {
                    Image(systemName: "doc.text").font(.caption2)
                    if let u = URL(string: sn.url), !sn.url.isEmpty {
                        Link(sn.title.isEmpty ? sn.source : "\(sn.source): \(sn.title)", destination: u)
                    } else {
                        Text(sn.title.isEmpty ? sn.source : "\(sn.source): \(sn.title)")
                    }
                }
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            buttons
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.15)))
        .opacity(model.busy.contains(s.id) ? 0.6 : 1)
    }

    private var tint: Color {
        switch s.kind {
        case "action_item": return .accentColor
        case "reminder": return .orange
        case "nudge": return .purple
        default: return .teal
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: 6) {
            if s.kind == "action_item" {
                if editing {
                    Button("Save") {
                        model.accept(s, text: text, owner: owner, due: due)
                        editing = false
                    }
                    .keyboardShortcut(.defaultAction)
                    Button("Cancel") { editing = false }
                } else {
                    if !accepted {
                        Button { model.accept(s) } label: { Label("Accept", systemImage: "checkmark") }
                    }
                    Button { startEditing() } label: { Label("Edit", systemImage: "pencil") }
                }
            }
            Spacer()
            if !editing {
                Button { model.dismiss(s) } label: { Image(systemName: "xmark") }
                    .help(accepted ? "Remove this action item" : "Dismiss")
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(model.busy.contains(s.id))
    }

    private func startEditing() {
        text = s.text
        owner = s.direction == "mine" ? "me" : s.owner
        due = s.due
        editing = true
    }
}
