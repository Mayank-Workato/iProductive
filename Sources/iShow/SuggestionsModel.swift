import Foundation
import iShowKit
import PCChannel

/// iBrain's suggestions for the call in the live window. Accepting an action item stores it; iShow keeps nothing.
@MainActor
final class SuggestionsModel: ObservableObject {
    @Published private(set) var list = SuggestionList()
    @Published private(set) var busy: Set<String> = []
    @Published var error: String?
    @Published private(set) var modelState: String?   // "loading", "not downloaded: …", nil when fine

    private let hub: Hub
    private var previewing = false

    init(hub: Hub) {
        self.hub = hub
        hub.subscribe("ibrain", "brain.suggestion") { [weak self] body, _ in
            let b = body
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(b) } }
        }
        hub.subscribe("ibrain", "brain.cycle") { [weak self] body, _ in
            let err = body.str("error")
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.previewing == false { self?.error = err } } }
        }
    }

    var shown: [Suggestion] { list.shown }

    /// The call in the live window changed (or iShow started during one).
    func load(eventID: String?) async {
        guard !previewing, let eventID else { return }
        do {
            let r = try await hub.call("ibrain", "brain.suggestions", ["event_id": eventID], timeout: 5)
            list.replace(eventID: eventID, rows: r["suggestions"] as? [[String: Any]] ?? [])
            let st = try await hub.call("ibrain", "brain.status", timeout: 5)
            if let chat = st.dict("models")?.dict("chat") {
                modelState = chat.bool("installed") ? nil : "The AI model is not downloaded yet."
            }
        } catch {
            modelState = "iBrain is not running."
        }
    }

    private func apply(_ b: [String: Any]) {
        guard !previewing else { return }
        list.apply(b)
    }

    func accept(_ s: Suggestion, text: String? = nil, owner: String? = nil, due: String? = nil) {
        var body: [String: Any] = ["id": s.id, "action": "accept"]
        if let text, text != s.text { body["text"] = text }
        if let owner, owner != s.owner { body["owner"] = owner }
        if let due, due != s.due { body["due"] = due }
        act(s.id, body)
    }

    func dismiss(_ s: Suggestion) { act(s.id, ["id": s.id, "action": "dismiss"]) }
    func reopen(_ s: Suggestion) { act(s.id, ["id": s.id, "action": "reopen"]) }

    private func act(_ id: String, _ body: [String: Any]) {
        busy.insert(id)
        Task {
            defer { busy.remove(id) }
            do {
                let r = try await hub.call("ibrain", "brain.act", body, timeout: 10)
                if let s = r.dict("suggestion") { list.apply(s) }
                error = nil
            } catch {
                self.error = iShowKit.describe(error)
            }
        }
    }

    /// Sample suggestions for snapshots; nothing is fetched while previewing.
    func preview(eventID: String) {
        previewing = true
        let now = Date().timeIntervalSince1970
        let friday = now + 3 * 86400
        list.replace(eventID: eventID, rows: [
            ["id": "s1", "event_id": eventID, "kind": "action_item", "text": "Send the pricing deck to Alex",
             "status": "new", "created_at": now - 30,
             "detail": ["owner": "me", "direction": "mine", "due": "Friday", "due_date": friday]],
            ["id": "s2", "event_id": eventID, "kind": "answer",
             "text": "SSO supports SAML 2.0 and OpenID Connect; Okta, Entra ID and OneLogin are tested.",
             "status": "new", "created_at": now - 20,
             "detail": ["question": "Which identity providers does single sign-on support?",
                        "snippets": [["source": "Docs", "title": "SSO setup", "url": "https://kb.example/sso",
                                      "text": "Single sign-on supports SAML 2.0 and OpenID Connect."]]]],
            ["id": "s3", "event_id": eventID, "kind": "action_item", "text": "Confirm the renewal budget",
             "status": "accepted", "created_at": now - 90,
             "detail": ["owner": "Alex Kim", "direction": "theirs", "due": "", "action_item_id": "a1"]],
            ["id": "s4", "event_id": eventID, "kind": "reminder", "text": "Ask about the security questionnaire",
             "status": "new", "created_at": now - 60, "detail": [:]],
            ["id": "s5", "event_id": eventID, "kind": "nudge", "text": "You have talked for 4 minutes; ask a question.",
             "status": "new", "created_at": now - 10, "detail": [:]],
        ])
    }
}
