import iShowKit
import SwiftUI

/// The live window: each line as it is heard, with its translation beside it.
struct LiveView: View {
    @ObservedObject var live: LiveModel
    @ObservedObject var store: StoreModel
    @ObservedObject var settings: SettingsModel
    @ObservedObject var suggestions: SuggestionsModel
    var unlock: () -> Void = {}
    @State private var follow = true
    @AppStorage("PersonalCoach.showSuggestions") private var showSuggestions = true

    var body: some View {
        VStack(spacing: 0) {
            header
            banners
            Divider()
            HStack(spacing: 0) {
                Group {
                    if live.transcript.lines.isEmpty {
                        empty
                    } else {
                        lines
                    }
                }
                .frame(maxWidth: .infinity)
                if showSuggestions {
                    Divider()
                    SuggestionsPanel(model: suggestions)
                }
            }
        }
        .frame(minWidth: 520, minHeight: 260)
        .task(id: live.shown?.eventID) { await suggestions.load(eventID: live.shown?.eventID) }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(live.isRecording ? Color.red : Color.secondary.opacity(0.4))
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(live.shown?.name ?? "No call")
                    .font(.headline)
                    .lineLimit(1)
                if let call = live.call {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text("Recording · \(clock(ctx.date.timeIntervalSince1970 - call.startedMs / 1000))")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                } else if live.lastCall != nil {
                    Text("Call ended").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !live.transcript.languages.isEmpty {
                Text(live.transcript.languages.map { $0.uppercased() }.joined(separator: " · "))
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Toggle(isOn: $follow) { Image(systemName: "arrow.down.to.line") }
                .toggleStyle(.button).help("Follow new lines")
            Toggle(isOn: $showSuggestions) {
                Image(systemName: "sidebar.right")
                    .overlay(alignment: .topTrailing) {
                        if !showSuggestions && suggestions.list.newCount > 0 {
                            Circle().fill(Color.accentColor).frame(width: 6, height: 6).offset(x: 3, y: -3)
                        }
                    }
            }
            .toggleStyle(.button).help("Show suggestions")
            Toggle(isOn: $settings.liveOnTop) { Image(systemName: "pin") }
                .toggleStyle(.button).help("Keep this window above other windows")
            if live.isRecording {
                Button("Stop") { Task { await live.stopRecording() } }
            } else {
                Button("Record") { Task { await live.startRecording() } }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var banners: some View {
        if store.state == "locked" || store.state == "new" {
            banner(store.state == "new" ? "Encryption is not set up yet: nothing is being saved."
                                        : "The store is locked. Lines are kept and saved when you unlock.",
                   symbol: "lock.fill", action: ("Unlock…", unlock))
        }
        if let err = live.actionError {
            banner(err, symbol: "exclamationmark.triangle.fill", action: nil)
        }
        ForEach(live.notices, id: \.self) { n in
            banner(n, symbol: "info.circle.fill", action: nil)
        }
    }

    private func banner(_ text: String, symbol: String, action: (String, () -> Void)?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.orange)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if let action { Button(action.0, action: action.1).controlSize(.small) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.10))
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: live.isRecording ? "waveform" : "phone.down")
                .font(.system(size: 28)).foregroundStyle(.secondary)
            Text(live.isRecording ? "Listening…" : "No call in progress")
                .foregroundStyle(.secondary)
            if !live.isRecording {
                Text("A call in Zoom, Teams, Meet and others starts recording by itself, or press Record.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Lines

    private var showTranslations: Bool {
        live.transcript.hasTranslations || live.transcript.lines.contains { $0.language != settings.primary }
    }

    private var lines: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if showTranslations {
                        HStack {
                            Spacer().frame(width: 96)
                            Text("Original").frame(maxWidth: .infinity, alignment: .leading)
                            Text("Translation").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    ForEach(live.transcript.lines) { line in
                        LineRow(line: line, primary: settings.primary, twoColumns: showTranslations)
                            .id(line.id)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(14)
            }
            .onChange(of: live.transcript.lines.last?.text) { _, _ in
                if follow { proxy.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: follow) { _, on in
                if on { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }
}

struct LineRow: View {
    let line: LiveLine
    let primary: String
    let twoColumns: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(clock(line.start))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
            Text(line.speaker.isEmpty ? "–" : line.speaker)
                .font(.callout.weight(.semibold))
                .foregroundStyle(line.speaker == "You" ? Color.accentColor : Color.green)
                .frame(width: 44, alignment: .leading)
            original
                .frame(maxWidth: .infinity, alignment: .leading)
            if twoColumns {
                translation
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var original: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !line.language.isEmpty && line.language != primary {
                Text(line.language.uppercased())
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
            }
            Text(line.text)
                .foregroundStyle(line.isPartial ? .secondary : .primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var translation: some View {
        if let t = line.translation {
            Text(t)
                .foregroundStyle(line.translationFinal ? Color.primary.opacity(0.85) : Color.secondary)
                .italic(!line.translationFinal && !line.isFinal)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } else if line.language != primary && !line.isPartial {
            Text("…").foregroundStyle(.tertiary)
        } else {
            Text(" ")
        }
    }
}

/// The small panel shown while you dictate. It never takes focus from the app you are typing into.
struct DictationHUD: View {
    let state: DictationState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(state.state == "error" ? Color.orange : (listening ? Color.red : Color.green))
            Text(caption)
                .font(.system(size: 13))
                .lineLimit(2)
                .truncationMode(.head)
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 420, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }

    private var listening: Bool { state.state == "listening" || state.state == "partial" }

    private var symbol: String {
        switch state.state {
        case "error": return "exclamationmark.triangle.fill"
        case "done": return "checkmark.circle.fill"
        default: return "mic.fill"
        }
    }

    private var caption: String {
        switch state.state {
        case "listening": return "Listening… release ⌥Space to type"
        case "partial": return state.text.isEmpty ? "Listening…" : state.text
        case "done": return state.text.isEmpty ? "Nothing heard" : (state.message.map { "Not typed: \($0)" } ?? state.text)
        case "error": return state.message ?? "Dictation failed"
        default: return ""
        }
    }
}
