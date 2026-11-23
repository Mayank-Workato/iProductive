import SwiftUI

/// Full-screen friendly live transcript for a second monitor.
public struct LiveTranscriptView: View {
    @ObservedObject var model: LiveTranscriptModel
    @ObservedObject var appState: AppState
    @AppStorage("live.fontSize") private var fontSize: Double = 28

    public init(model: LiveTranscriptModel, appState: AppState) {
        self.model = model
        self.appState = appState
    }

    public static func color(for speaker: String) -> Color {
        switch speaker {
        case "You": return Color(red: 0.40, green: 0.70, blue: 1.0)
        case "Them": return Color(red: 1.0, green: 0.70, blue: 0.35)
        default: return Color(red: 0.75, green: 0.60, blue: 1.0)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            transcript
        }
        .frame(minWidth: 480, minHeight: 320)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.state.isRecording ? Color.red : Color.gray)
                    .frame(width: 12, height: 12)
                Text(model.state.isRecording ? "Recording \(appState.formattedDuration)" : "Not recording")
                    .font(.headline).monospacedDigit()
            }
            Spacer()
            Button { fontSize = max(14, fontSize - 4) } label: { Text("A−") }
                .help("Smaller text")
            Button { fontSize = min(72, fontSize + 4) } label: { Text("A+") }
                .help("Larger text")
            Button { model.clear() } label: { Image(systemName: "trash") }
                .help("Clear the screen (the saved transcript is kept)")
            Button { model.togglePause() } label: {
                Label(model.state.isPaused ? "Resume" : "Pause",
                      systemImage: model.state.isPaused ? "play.fill" : "pause.fill")
            }
            .keyboardShortcut(.space, modifiers: [])
            .help("Freeze the screen so you can read; recording continues")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    let lines = model.state.displayedLines
                    if lines.isEmpty { placeholder }
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        VStack(alignment: .leading, spacing: 2) {
                            if index == 0 || lines[index - 1].speaker != line.speaker {
                                Text(line.speaker.uppercased())
                                    .font(.system(size: max(12, fontSize * 0.45), weight: .bold))
                                    .foregroundColor(Self.color(for: line.speaker))
                                    .padding(.top, index == 0 ? 0 : 10)
                            }
                            Text(line.text)
                                .font(.system(size: fontSize))
                                .foregroundColor(line.isFinal ? .white : .white.opacity(0.6))
                                .italic(!line.isFinal)
                                .textSelection(.enabled)
                        }
                        .id(line.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.state.displayedLines) { _, _ in
                guard !model.state.isPaused else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .overlay(alignment: .bottom) { pausedBanner }
        }
    }

    @ViewBuilder private var pausedBanner: some View {
        if model.state.isPaused {
            let n = model.state.hiddenUpdateCount
            Button { model.setPaused(false) } label: {
                Text(n > 0 ? "Paused — \(n) new update\(n == 1 ? "" : "s"). Click to resume"
                           : "Paused. Click to resume")
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .padding(.bottom, 16)
        }
    }

    private var placeholder: some View {
        Text(model.state.isRecording
             ? "Listening…"
             : "Start a recording to see the live transcript here.\nTurn on “Live transcription” in Settings → Transcription.")
            .font(.system(size: max(16, fontSize * 0.6)))
            .foregroundColor(.gray)
    }
}
