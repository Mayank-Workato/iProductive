import Foundation
import iShowKit
import PCChannel

struct CallInfo: Equatable {
    var eventID: String
    var app: String
    var title: String
    var startedMs: Double
    var manual: Bool

    init?(_ b: [String: Any]) {
        guard let id = b.str("event_id") else { return nil }
        eventID = id
        app = b.str("app") ?? "Call"
        title = b.str("title") ?? ""
        startedMs = b.num("started_ms") ?? Date().timeIntervalSince1970 * 1000
        manual = b.bool("manual")
    }

    var name: String { title.isEmpty || title == app ? app : "\(app) — \(title)" }
}

struct DictationState: Equatable {
    var state = "idle"          // idle | listening | partial | done | error
    var text = ""
    var message: String?
}

/// The call in progress and its lines, from iCapture's `call` topic and iParse's `transcript`, `translation`,
/// `dictation` and `parse.notice` topics. Events are applied on the main queue in the order they arrive.
@MainActor
final class LiveModel: ObservableObject {
    @Published private(set) var call: CallInfo?
    @Published private(set) var lastCall: CallInfo?
    @Published private(set) var transcript = LiveTranscript()
    @Published private(set) var notices: [String] = []
    @Published private(set) var dictation = DictationState()
    @Published var actionError: String?

    var onCallStarted: ((CallInfo) -> Void)?
    var onCallEnded: ((CallInfo) -> Void)?
    var onDictation: ((DictationState) -> Void)?

    private let hub: Hub

    init(hub: Hub) {
        self.hub = hub
        on("icapture", "call") { m, b in m.handleCall(b) }
        on("iparse", "transcript") { m, b in m.transcript.apply(transcript: b) }
        on("iparse", "translation") { m, b in m.transcript.apply(translation: b) }
        on("iparse", "dictation") { m, b in m.handleDictation(b) }
        on("iparse", "parse.notice") { m, b in m.addNotice(b.str("message") ?? b.str("code") ?? "") }
        Task { await loadStatus() }
    }

    private func on(_ app: String, _ topic: String, _ apply: @escaping @MainActor (LiveModel, [String: Any]) -> Void) {
        hub.subscribe(app, topic) { [weak self] body, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    apply(self, body)
                }
            }
        }
    }

    var isRecording: Bool { call != nil }

    /// Sample state for `iShow --snapshot`.
    func preview(call b: [String: Any]?, lines: [[String: Any]], translations: [[String: Any]] = [],
                 notices: [String] = []) {
        call = b.flatMap(CallInfo.init)
        transcript.reset(eventID: call?.eventID)
        lines.forEach { transcript.apply(transcript: $0) }
        translations.forEach { transcript.apply(translation: $0) }
        self.notices = notices
    }

    /// The call shown in the live window: the one in progress, or the last one.
    var shown: CallInfo? { call ?? lastCall }

    func loadStatus() async {
        guard let s = try? await hub.call("icapture", "call.status", timeout: 5) else { return }
        if s.bool("active"), let info = s.dict("call").flatMap(CallInfo.init), call?.eventID != info.eventID {
            call = info
            if transcript.eventID != info.eventID { transcript.reset(eventID: info.eventID) }
            await loadHistory(info.eventID)
            onCallStarted?(info)
        }
    }

    /// Lines already stored for a call that was running before iShow started (needs the store unlocked).
    func loadHistory(_ eventID: String) async {
        guard let r = try? await hub.call("istore", "store.query", [
            "table": "transcript_segment", "where": ["event_id": eventID], "order_by": "start_time",
            "limit": transcript.maxLines], timeout: 10),
              let rows = r["rows"] as? [[String: Any]], !rows.isEmpty else { return }
        for row in rows {
            transcript.apply(transcript: [
                "id": row["id"] ?? "", "event_id": eventID, "stage": "final", "text": row["text"] ?? "",
                "start": row["start_time"] ?? 0, "end": row["end_time"] ?? 0, "speaker": row["speaker"] ?? "",
                "track": row["track"] ?? "", "language": row["language"] ?? "", "engine": row["engine"] ?? ""])
        }
        let ids = rows.compactMap { $0.str("id") }
        if let t = try? await hub.call("istore", "store.query", [
            "table": "translation", "where": ["segment_id": ids], "limit": 1000], timeout: 10),
           let trs = t["rows"] as? [[String: Any]] {
            for tr in trs {
                transcript.apply(translation: ["segment_id": tr["segment_id"] ?? "", "event_id": eventID,
                                               "text": tr["text"] ?? "", "target": tr["target_language"] ?? "",
                                               "final": true])
            }
        }
    }

    private func handleCall(_ b: [String: Any]) {
        guard let info = CallInfo(b) else { return }
        if b.str("state") == "started" {
            call = info
            if transcript.eventID != info.eventID { transcript.reset(eventID: info.eventID) }
            notices.removeAll()
            onCallStarted?(info)
        } else if b.str("state") == "ended" {
            if call?.eventID == info.eventID || call == nil {
                lastCall = call ?? info
                call = nil
                onCallEnded?(info)
            }
        }
    }

    private func handleDictation(_ b: [String: Any]) {
        var d = dictation
        d.state = b.str("state") ?? "idle"
        d.text = b.str("text") ?? (d.state == "listening" ? "" : d.text)
        d.message = d.state == "error" ? b.str("message") : (b.str("error") ?? nil)
        dictation = d
        onDictation?(d)
    }

    private func addNotice(_ message: String) {
        guard !message.isEmpty, !notices.contains(message) else { return }
        notices.append(message)
        if notices.count > 5 { notices.removeFirst() }
    }

    func startRecording() async {
        do {
            _ = try await hub.call("icapture", "call.start", timeout: 30)
            actionError = nil
            await loadStatus()
        } catch {
            actionError = describe(error)
        }
    }

    func stopRecording() async {
        do {
            _ = try await hub.call("icapture", "call.stop", timeout: 60)
            actionError = nil
        } catch {
            actionError = describe(error)
        }
    }
}
