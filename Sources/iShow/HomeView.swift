import AppKit
import iShowKit
import SwiftUI

/// The Home window: a sidebar of sections and what each shows.
struct HomeView: View {
    @ObservedObject var model: HomeModel
    @ObservedObject var store: StoreModel
    var unlock: () -> Void = {}

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(HomeModel.Section.allCases) { s in
                    Button { model.section = s } label: {
                        HStack(spacing: 8) {
                            Image(systemName: s.symbol).frame(width: 18)
                            Text(s.title)
                            Spacer()
                            if s == .items && model.counts.suggested > 0 {
                                Text("\(model.counts.suggested)").font(.caption.bold()).foregroundStyle(.secondary)
                            }
                            if s == .drafts && model.draftCounts.proposed + model.draftCounts.failed > 0 {
                                Text("\(model.draftCounts.proposed + model.draftCounts.failed)")
                                    .font(.caption.bold()).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6)
                            .fill(model.section == s ? Color.accentColor.opacity(0.18) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(8)
            .frame(width: 190)
            .background(Color(nsColor: .underPageBackgroundColor).opacity(0.5))
            Divider()
            VStack(spacing: 0) {
                if store.state != "unlocked" && !Snapshots.isSnapshotRun {
                    LockedNote(state: store.state, unlock: unlock)
                } else {
                    switch model.section {
                    case .today: TodaySection(model: model)
                    case .meetings: MeetingsSection(model: model)
                    case .people: PeopleSection(model: model)
                    case .items: ItemsSection(model: model)
                    case .drafts: DraftsSection(model: model)
                    case .coaching: CoachingSection(model: model)
                    case .search: SearchSection(model: model)
                    }
                }
                if let e = model.error {
                    Divider()
                    Text(e).font(.caption).foregroundStyle(.orange).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: model.section) { await model.reload() }
    }
}

private struct LockedNote: View {
    let state: String
    let unlock: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock").font(.largeTitle).foregroundStyle(.secondary)
            Text(state == "new" ? "Set up encryption to start keeping meetings." : "Unlock to see your meetings and items.")
                .foregroundStyle(.secondary)
            Button(state == "new" ? "Set Up…" : "Unlock…", action: unlock)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Today

private struct TodaySection: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Card(title: "Your day", symbol: "sun.max") {
                    if let d = model.digest {
                        NoteText(text: d)
                    } else {
                        HStack {
                            Text("The digest is written each morning.").foregroundStyle(.secondary)
                            Spacer()
                            WorkButton(model: model, key: "digest:", title: "Write It Now") { model.write("digest") }
                        }
                    }
                }
                Card(title: "Meetings today", symbol: "calendar") {
                    if model.today.isEmpty {
                        Text("No meetings on your calendar today.").foregroundStyle(.secondary)
                    }
                    ForEach(model.today) { e in
                        TodayMeeting(e: e, model: model)
                        if e.id != model.today.last?.id { Divider() }
                    }
                }
                if !model.overdue.isEmpty || !model.dueToday.isEmpty {
                    Card(title: "Due", symbol: "exclamationmark.circle") {
                        ForEach(model.overdue + model.dueToday) { i in ItemRow(item: i, model: model) }
                    }
                }
                if !model.waiting.isEmpty {
                    Card(title: "Waiting for your reply", symbol: "arrowshape.turn.up.left") {
                        ForEach(model.waiting) { w in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(w.from).bold()
                                    Text("in \(w.app)").foregroundStyle(.secondary)
                                    Spacer()
                                    Text(dayAndTime(w.at)).font(.caption).foregroundStyle(.secondary)
                                }
                                HStack(alignment: .top) {
                                    Text(w.subject.map { "\($0): \(w.text)" } ?? w.text).lineLimit(2)
                                    Spacer()
                                    WorkButton(model: model, key: "propose:reply:\(w.id)", title: "Draft Reply") {
                                        model.propose("reply", id: w.id)
                                    }
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                if model.counts.suggested > 0 {
                    Button("\(model.counts.suggested) suggested action item\(model.counts.suggested == 1 ? "" : "s") to review") {
                        model.itemFilter = "suggested"
                        model.section = .items
                    }
                    .buttonStyle(.link)
                }
            }
            .padding(20)
        }
    }
}

private struct TodayMeeting: View {
    let e: TodayEvent
    @ObservedObject var model: HomeModel
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(clockTime(e.startedAt)).font(.body.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.title).bold()
                    if !e.attendees.isEmpty {
                        Text(e.attendees.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let rid = e.recordedID {
                    Button("Notes") {
                        model.selectedMeeting = rid
                        model.section = .meetings
                    }
                } else if e.brief == nil && e.startedAt > Date().timeIntervalSince1970 {
                    WorkButton(model: model, key: "brief:\(e.id)", title: "Prepare") { model.write("brief", id: e.id) }
                }
            }
            if let b = e.brief {
                DisclosureGroup("Brief", isExpanded: $open) { NoteText(text: b).padding(.top, 4) }
                    .padding(.leading, 56)
                    .onAppear { open = e.startedAt > Date().timeIntervalSince1970 }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: Meetings

private struct MeetingsSection: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Search meetings", text: $model.meetingQuery)
                    .textFieldStyle(.roundedBorder).padding(8)
                    .onSubmit { Task { await model.loadMeetings() } }
                List(model.meetings, selection: $model.selectedMeeting) { m in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(m.title).bold().lineLimit(1)
                            Spacer()
                            if m.suggested > 0 {
                                Text("\(m.suggested)").font(.caption2.bold()).padding(.horizontal, 5)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                            }
                        }
                        Text(m.when).font(.caption).foregroundStyle(.secondary)
                        if let h = m.headline { Text(h).font(.caption).lineLimit(2) }
                    }
                    .padding(.vertical, 3)
                    .tag(m.id)
                }
            }
            .frame(minWidth: 240, idealWidth: 290, maxWidth: 380)
            Group {
                if let m = model.meeting {
                    MeetingPage(m: m, model: model)
                } else {
                    Text(model.meetings.isEmpty ? "Recorded meetings show up here." : "Choose a meeting.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct MeetingPage: View {
    let m: HomeModel.MeetingDetail
    @ObservedObject var model: HomeModel
    @State private var showTranscript = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(m.title).font(.title2.bold())
                    Text([dayAndTime(m.startedAt), m.app].filter { !$0.isEmpty }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                    if !m.attendees.isEmpty {
                        HStack {
                            Text("With " + m.attendees.joined(separator: ", ")).font(.callout)
                            Spacer()
                            WorkButton(model: model, key: "propose:follow_up:\(m.id)", title: "Draft Follow-up Email") {
                                model.propose("follow_up", id: m.id)
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Card(title: "Notes", symbol: "doc.text") {
                    if let n = m.notes {
                        NoteText(text: n)
                    } else {
                        HStack {
                            Text("No notes yet. They are written after the call.").foregroundStyle(.secondary)
                            Spacer()
                            WorkButton(model: model, key: "notes:\(m.id)", title: "Write Notes") { model.write("notes", id: m.id) }
                        }
                    }
                }
                if !m.items.isEmpty {
                    Card(title: "Action items", symbol: "checklist") {
                        ForEach(m.items) { i in ItemRow(item: i, model: model) }
                    }
                }
                if let b = m.brief {
                    Card(title: "Brief before the call", symbol: "list.bullet.rectangle") { NoteText(text: b) }
                }
                if let sc = m.scorecard {
                    CoachingCard(sc: sc, meetingID: m.id, model: model)
                } else if !m.transcript.isEmpty {
                    Card(title: "Coaching", symbol: "chart.bar.xaxis") {
                        HStack {
                            Text("Worked out after the call from the transcript.").foregroundStyle(.secondary)
                            Spacer()
                            WorkButton(model: model, key: "coaching:\(m.id)", title: "Work It Out") {
                                model.write("coaching", id: m.id)
                            }
                        }
                    }
                }
                if !m.chat.isEmpty {
                    Card(title: "Meeting chat", symbol: "bubble.left.and.bubble.right") {
                        ForEach(Array(m.chat.enumerated()), id: \.offset) { _, c in
                            Text("\(c.mine ? "You" : c.from): ").bold() + Text(c.text)
                        }
                    }
                }
                if !m.transcript.isEmpty {
                    DisclosureGroup("Transcript (\(m.transcript.count) lines)", isExpanded: $showTranscript) {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(m.transcript.enumerated()), id: \.offset) { _, l in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(String(format: "%02d:%02d", Int(l.t) / 60, Int(l.t) % 60))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(l.speaker).font(.callout.bold()).frame(width: 110, alignment: .leading).lineLimit(1)
                                    Text(l.text).font(.callout).textSelection(.enabled)
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: People

private struct PeopleSection: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Search people", text: $model.peopleQuery)
                    .textFieldStyle(.roundedBorder).padding(8)
                    .onSubmit { Task { await model.loadPeople() } }
                List(model.people, selection: $model.selectedPerson) { p in
                    HStack(spacing: 10) {
                        Initials(text: p.initials)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.isMe ? "\(p.name) (you)" : p.name).bold().lineLimit(1)
                            Text(p.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(p.id)
                }
            }
            .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
            Group {
                if let p = model.person {
                    PersonPage(d: p, model: model)
                } else {
                    Text("People you meet and write with show up here.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct PersonPage: View {
    let d: HomeModel.PersonDetail
    @ObservedObject var model: HomeModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Initials(text: d.person.initials, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.person.name).font(.title2.bold())
                        if let e = d.person.email { Text(e).foregroundStyle(.secondary) }
                        Text(d.person.summary).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !d.upcoming.isEmpty {
                    Card(title: "Next", symbol: "calendar") {
                        ForEach(d.upcoming, id: \.id) { u in
                            HStack { Text(u.title); Spacer(); Text(dayAndTime(u.at)).foregroundStyle(.secondary) }
                        }
                    }
                }
                if !d.items.isEmpty {
                    Card(title: "Their open items", symbol: "checklist") {
                        ForEach(d.items) { i in ItemRow(item: i, model: model) }
                    }
                }
                if !d.meetings.isEmpty {
                    Card(title: "Meetings", symbol: "person.3") {
                        ForEach(d.meetings, id: \.id) { m in
                            Button {
                                model.selectedMeeting = m.id
                                model.section = .meetings
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack { Text(m.title).bold(); Spacer(); Text(dayAndTime(m.at)).foregroundStyle(.secondary) }
                                    if let h = m.headline { Text(h).font(.caption).foregroundStyle(.secondary) }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if !d.messages.isEmpty {
                    Card(title: "Recent messages", symbol: "envelope") {
                        ForEach(Array(d.messages.enumerated()), id: \.offset) { _, m in
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(m.app.capitalized) · \(dayAndTime(m.at))").font(.caption).foregroundStyle(.secondary)
                                Text(m.text).lineLimit(3)
                            }
                        }
                    }
                }
                if !d.identities.isEmpty {
                    Text(d.identities.joined(separator: "   ")).font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: Items

private struct ItemsSection: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.itemFilter) {
                Text("Suggested (\(model.counts.suggested))").tag("suggested")
                Text("Open (\(model.counts.open))").tag("open")
                Text("Done").tag("done")
                Text("Dismissed").tag("dismissed")
            }
            .pickerStyle(.segmented).labelsHidden().padding(10)
            Divider()
            if model.items.isEmpty {
                Text(model.itemFilter == "suggested"
                     ? "Action items found in calls, Slack and email wait here for you to accept or dismiss."
                     : "Nothing here.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).padding(30)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.items) { i in
                            ItemRow(item: i, model: model, showSource: true).padding(.horizontal, 16)
                            Divider()
                        }
                    }
                }
            }
        }
    }
}

struct ItemRow: View {
    let item: ActionItem
    @ObservedObject var model: HomeModel
    var showSource = false
    @State private var editing = false
    @State private var text = ""
    @State private var owner = ""
    @State private var hasDue = false
    @State private var due = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).foregroundStyle(item.isOverdue() ? .red : .secondary).frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.text).strikethrough(item.status == "done")
                    HStack(spacing: 6) {
                        if let o = item.ownerLine() {
                            Text(o).foregroundStyle(item.isOverdue() ? .red : .secondary)
                        }
                        if showSource { Text(item.sourceLine).foregroundStyle(.tertiary) }
                    }
                    .font(.caption)
                }
                Spacer()
                if model.working.contains(item.id) {
                    ProgressView().controlSize(.small)
                } else {
                    buttons
                }
            }
            if editing { editor.padding(.leading, 26) }
        }
        .padding(.vertical, 6)
    }

    private var icon: String {
        switch item.status {
        case "suggested": return "sparkles"
        case "done": return "checkmark.circle.fill"
        case "dismissed": return "xmark.circle"
        default: return "circle"
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: 6) {
            switch item.status {
            case "suggested":
                Button("Accept") { model.act(item, "accept") }.controlSize(.small)
                Button("Edit") { startEdit() }.controlSize(.small)
                Button("Dismiss") { model.act(item, "dismiss") }.controlSize(.small)
            case "open":
                Button("Done") { model.act(item, "done") }.controlSize(.small)
                Button("Edit") { startEdit() }.controlSize(.small)
                if item.isMine {
                    Button { model.propose("calendar", id: item.id) } label: { Image(systemName: "calendar.badge.plus") }
                        .controlSize(.small).help("Block time on your calendar for this (no invitations)")
                }
            default:
                Button("Reopen") { model.act(item, "reopen") }.controlSize(.small)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("What", text: $text).textFieldStyle(.roundedBorder)
            HStack {
                TextField("Who (me, or a name)", text: $owner).textFieldStyle(.roundedBorder).frame(width: 200)
                Toggle("Due", isOn: $hasDue)
                if hasDue { DatePicker("", selection: $due, displayedComponents: .date).labelsHidden() }
                Spacer()
                Button("Cancel") { editing = false }
                Button(item.status == "suggested" ? "Accept" : "Save") {
                    model.act(item, item.status == "suggested" ? "accept" : "edit", text: text, owner: owner,
                              due: .some(hasDue ? Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: due) : nil))
                    editing = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func startEdit() {
        text = item.text
        owner = item.isMine ? "me" : item.owner
        hasDue = item.dueDate != nil
        due = item.dueDate.map { Date(timeIntervalSince1970: $0) } ?? Date()
        editing = true
    }
}

// MARK: Drafts

private struct DraftsSection: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.draftFilter) {
                Text("To review (\(model.draftCounts.proposed + model.draftCounts.failed))").tag("proposed")
                Text("Created").tag("created")
                Text("Discarded").tag("discarded")
            }
            .pickerStyle(.segmented).labelsHidden().padding(10)
            Divider()
            if model.drafts.isEmpty {
                Text(model.draftFilter == "proposed"
                     ? "Follow-up emails after customer calls, replies and calendar entries wait here. Nothing is "
                        + "created in Gmail, Slack or your calendar until you approve it, and nothing is ever sent."
                     : "Nothing here.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).padding(30)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(model.drafts) { d in DraftCard(d: d, model: model) }
                    }
                    .padding(16)
                }
            }
        }
    }
}

private struct DraftCard: View {
    let d: Draft
    @ObservedObject var model: HomeModel
    @State private var subject = ""
    @State private var text = ""
    @State private var to = ""
    @State private var start = Date()
    @State private var end = Date()
    @State private var loadedAt: Double = -1

    private var dirty: Bool {
        text != d.body || (d.kind != "slack" && subject != (d.subject ?? ""))
            || (d.kind == "email" && splitRecipients(to) != d.recipients)
            || (d.kind == "calendar" && (start.timeIntervalSince1970 != (d.start ?? 0) || end.timeIntervalSince1970 != (d.end ?? 0)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: d.kind == "calendar" ? "calendar" : (d.kind == "slack" ? "number" : "envelope"))
                    .foregroundStyle(.secondary)
                Text(d.kindLabel).font(.headline)
                Text(d.destination).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text(d.statusLabel).font(.caption.bold())
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(statusColor.opacity(0.18)))
                    .foregroundStyle(statusColor)
            }
            if d.editable {
                if d.kind == "email" {
                    TextField("To", text: $to).textFieldStyle(.roundedBorder)
                }
                if d.kind != "slack" {
                    TextField(d.kind == "calendar" ? "Title" : "Subject", text: $subject).textFieldStyle(.roundedBorder)
                }
                if d.kind == "calendar" {
                    HStack {
                        DatePicker("From", selection: $start)
                        DatePicker("to", selection: $end, displayedComponents: .hourAndMinute)
                        Spacer()
                    }
                }
                TextEditor(text: $text)
                    .font(.body)
                    .frame(minHeight: d.kind == "calendar" ? 50 : 140)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
                if d.status == "failed", let e = d.error {
                    Label(e, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.working.contains(d.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Discard") { model.draftAction(d, "discard") }
                        if dirty {
                            Button("Save") { save("edit") }
                        }
                        Button(d.status == "failed" ? "Try Again" : d.approveTitle) {
                            save(d.status == "failed" ? "retry" : "approve")
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || (d.kind == "email" && splitRecipients(to).isEmpty && d.purpose != "reply"))
                    }
                }
            } else {
                if let s = d.subject, d.kind != "slack" { Text(s).bold() }
                Text(d.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
        .onAppear(perform: load)
        .onChange(of: d.updatedAt) { _, _ in load() }
    }

    private var note: String {
        switch d.kind {
        case "email": return "Goes to your Gmail drafts. You send it yourself from Gmail."
        case "slack": return "Goes to your Slack drafts. You send it yourself from Slack."
        default: return "Only on your calendar. Nobody is invited."
        }
    }

    private var statusColor: Color {
        switch d.status {
        case "created": return .green
        case "failed": return .orange
        case "discarded": return .secondary
        default: return .accentColor
        }
    }

    private func load() {
        guard loadedAt != d.updatedAt else { return }
        loadedAt = d.updatedAt
        subject = d.subject ?? ""
        text = d.body
        to = d.recipients.joined(separator: ", ")
        start = Date(timeIntervalSince1970: d.start ?? Date().timeIntervalSince1970)
        end = Date(timeIntervalSince1970: d.end ?? Date().timeIntervalSince1970 + 1800)
    }

    /// Saves your edits first when there are any; approving then uses the text as you left it.
    private func save(_ action: String) {
        guard dirty else {
            if action != "edit" { model.draftAction(d, action) }
            return
        }
        model.draftAction(d, "edit", subject: d.kind == "slack" ? nil : subject, body: text,
                          recipients: d.kind == "email" ? splitRecipients(to) : nil,
                          start: d.kind == "calendar" ? start : nil, end: d.kind == "calendar" ? end : nil,
                          then: action == "edit" ? nil : action)
    }
}

// MARK: Coaching

private struct CoachingCard: View {
    let sc: Scorecard
    let meetingID: String
    @ObservedObject var model: HomeModel
    @State private var showAreas = false
    @State private var showRubric = false

    var body: some View {
        Card(title: "Coaching", symbol: "chart.bar.xaxis") {
            HStack(alignment: .top, spacing: 18) {
                Stat(label: "You talked", value: percent(sc.talkRatio), bar: sc.talkRatio)
                Stat(label: "Questions", value: "\(sc.questions)", note: "\(sc.openQuestions) open")
                Stat(label: "Monologue", value: minutesSeconds(sc.longestMonologue), note: "longest")
                Stat(label: "Pace", value: sc.pace.map { "\(Int($0)) wpm" } ?? "–")
                Stat(label: "Fillers", value: sc.fillerPer100.map { String(format: "%.1f", $0) } ?? "–",
                     note: "per 100 words")
            }
            if !sc.fillers.isEmpty || sc.interruptionsByYou + sc.interruptionsOfYou > 0 {
                Text([sc.fillers.prefix(4).map { "“\($0.word)” ×\($0.count)" }.joined(separator: "  "),
                      "you cut in \(sc.interruptionsByYou)×, were cut off \(sc.interruptionsOfYou)×"]
                    .filter { !$0.isEmpty }.joined(separator: "   ·   "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(sc.talkHints, id: \.self) { h in
                Label(h, systemImage: "lightbulb").font(.callout).foregroundStyle(.orange)
            }
            if sc.areas != nil {
                Divider()
                HStack(spacing: 14) {
                    Text("WSS").font(.subheadline.bold())
                    ForEach(sc.coverage, id: \.group) { c in
                        Text("\(c.group == "CUP of MEDDPICC" ? "MEDDPICC" : c.group) \(c.covered)/\(c.total)")
                            .font(.callout).lineLimit(1).fixedSize()
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(Double(c.covered) / Double(max(1, c.total)) * 0.3 + 0.05)))
                    }
                    Spacer()
                    if let t = sc.rubricTotal { Text("Rubric \(t)/35").font(.callout.bold()).fixedSize() }
                }
                if !sc.strengths.isEmpty || !sc.tryNext.isEmpty {
                    HStack(alignment: .top, spacing: 16) {
                        Bullets(title: "Went well", symbol: "hand.thumbsup", items: sc.strengths)
                        Bullets(title: "Try next time", symbol: "arrow.forward.circle", items: sc.tryNext)
                    }
                }
                DisclosureGroup("Discovery areas", isExpanded: $showAreas) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(sc.areas ?? []) { a in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: a.covered ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(a.covered ? .green : .secondary)
                                Text(a.title).frame(width: 210, alignment: .leading)
                                Text(a.covered ? "“\(a.evidence)”" : "not covered")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
                if !sc.rubric.isEmpty {
                    DisclosureGroup("Rubric (the model's estimate)", isExpanded: $showRubric) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(sc.rubric) { r in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(r.title).frame(width: 230, alignment: .leading)
                                    LevelDots(level: r.level)
                                    Text(r.name).font(.caption.bold()).frame(width: 80, alignment: .leading)
                                    Text(r.reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                        .padding(.top, 4)
                    }
                }
            }
            HStack {
                Spacer()
                WorkButton(model: model, key: "coaching:\(meetingID)", title: "Work It Out Again") {
                    model.write("coaching", id: meetingID)
                }
                .controlSize(.small)
            }
        }
    }
}

private struct CoachingSection: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Your last \(model.trends.count) calls").font(.title2.bold())
                HStack(alignment: .top, spacing: 18) {
                    Stat(label: "You talked", value: percent(model.averages["talk_ratio"]), bar: model.averages["talk_ratio"])
                    Stat(label: "Questions", value: model.averages["questions"].map { "\(Int($0.rounded()))" } ?? "–",
                         note: model.averages["open_questions"].map { "\(Int($0.rounded())) open" })
                    Stat(label: "Longest monologue", value: minutesSeconds(model.averages["longest_monologue_s"]))
                    Stat(label: "Pace", value: model.averages["pace_wpm"].map { "\(Int($0)) wpm" } ?? "–")
                    Stat(label: "WSS areas", value: model.averages["wss_covered"].map { "\(Int($0.rounded()))/20" } ?? "–")
                    Stat(label: "Rubric", value: model.averages["rubric_avg"].map { String(format: "%.1f/5", $0) } ?? "–")
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                if model.trends.isEmpty {
                    Text("Coaching shows up here after your first recorded call.").foregroundStyle(.secondary)
                } else {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                        GridRow {
                            ForEach(["Call", "Talked", "Questions", "Monologue", "Fillers", "WSS", "Rubric"], id: \.self) {
                                Text($0).font(.caption.bold()).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                        ForEach(model.trends) { c in
                            GridRow {
                                Button {
                                    model.selectedMeeting = c.id
                                    model.section = .meetings
                                } label: {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(c.title).lineLimit(1)
                                        Text(shortDay(c.startedAt)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                                HStack(spacing: 6) {
                                    Bar(value: c.talkRatio ?? 0).frame(width: 50)
                                    Text(percent(c.talkRatio)).monospacedDigit()
                                }
                                Text(c.questions.map { "\($0) (\(c.openQuestions ?? 0) open)" } ?? "–").monospacedDigit()
                                Text(minutesSeconds(c.longestMonologue)).monospacedDigit()
                                    .foregroundStyle((c.longestMonologue ?? 0) > 90 ? .orange : .primary)
                                Text(c.fillerPer100.map { String(format: "%.1f", $0) } ?? "–").monospacedDigit()
                                Text(c.wssCovered.map { "\($0)/\(c.wssTotal ?? 20)" } ?? "–").monospacedDigit()
                                Text(c.rubricAverage.map { String(format: "%.1f", $0) } ?? "–").monospacedDigit()
                            }
                        }
                    }
                }
                Text("Talk numbers come from the transcript. WSS areas and rubric levels are the local model's reading "
                     + "of customer calls; each covered area quotes the call.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct Stat: View {
    let label: String
    let value: String
    var note: String? = nil
    var bar: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            Text(value).font(.title3.bold().monospacedDigit()).lineLimit(1).fixedSize()
            if let bar { Bar(value: bar).frame(width: 70) }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

private struct Bar: View {
    let value: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(value > 0.6 ? Color.orange : Color.accentColor)
                    .frame(width: g.size.width * min(1, max(0, value)))
            }
        }
        .frame(height: 6)
    }
}

private struct LevelDots: View {
    let level: Int

    var body: some View {
        HStack(spacing: 3) {
            ForEach(1...5, id: \.self) { i in
                Circle().fill(i <= level ? Color.accentColor : Color.primary.opacity(0.12)).frame(width: 7, height: 7)
            }
        }
    }
}

private struct Bullets: View {
    let title: String
    let symbol: String
    let items: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: symbol).font(.subheadline.bold())
            ForEach(items, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•").foregroundStyle(.secondary)
                    Text(i).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Search & ask

private struct SearchSection: View {
    @ObservedObject var model: HomeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Ask about your meetings, messages and notes", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.ask() }
                Button("Ask") { model.ask() }.keyboardShortcut(.defaultAction)
                Button("Search") { model.search() }
            }
            if model.working.contains("ask") || model.working.contains("search") {
                ProgressView().controlSize(.small)
            }
            if let a = model.answer {
                Card(title: "Answer", symbol: "text.bubble") {
                    Text(a).textSelection(.enabled)
                    if !model.answerSources.isEmpty {
                        Text("From " + model.answerSources.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !model.hits.isEmpty {
                List(model.hits) { h in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(h.title).bold()
                            Text(h.kind.replacingOccurrences(of: "_", with: " ")).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if let at = h.at { Text(dayAndTime(at)).font(.caption).foregroundStyle(.secondary) }
                        }
                        Text(h.text).font(.callout).lineLimit(3)
                    }
                }
            }
            Text("Answers come from this Mac only: your meetings, messages and notes, read by the local model.")
                .font(.caption).foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(20)
    }
}

// MARK: Pieces

private struct Card<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.headline)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// Notes, briefs and digests: headings and bullets.
struct NoteText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(noteSections(text).enumerated()), id: \.offset) { _, s in
                VStack(alignment: .leading, spacing: 3) {
                    if let t = s.title { Text(t).font(.subheadline.bold()).foregroundStyle(.secondary) }
                    ForEach(Array(s.lines.enumerated()), id: \.offset) { _, l in Text(l) }
                    ForEach(Array(s.bullets.enumerated()), id: \.offset) { _, b in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•").foregroundStyle(.secondary)
                            Text(b).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
    }
}

private struct WorkButton: View {
    @ObservedObject var model: HomeModel
    let key: String
    let title: String
    let action: () -> Void

    var body: some View {
        if model.working.contains(key) {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Writing…").foregroundStyle(.secondary) }
        } else {
            Button(title, action: action)
        }
    }
}

private struct Initials: View {
    let text: String
    var size: CGFloat = 28

    var body: some View {
        Text(text).font(.system(size: size * 0.4, weight: .semibold))
            .frame(width: size, height: size)
            .background(Circle().fill(Color.accentColor.opacity(0.18)))
    }
}
