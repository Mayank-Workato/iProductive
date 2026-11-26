import Foundation
import EventKit

/// A calendar event, reduced to what a recording needs.
public struct CalendarMeeting: Equatable {
    /// Stable per occurrence: the item's external id plus its start time (recurring events share the id).
    public let id: String
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    public let timeZone: String?
    public let location: String?
    public let url: String?
    public let notes: String?
    public let attendees: [AttendeeInput]

    public init(id: String, title: String, start: Date, end: Date, isAllDay: Bool = false, timeZone: String? = nil,
                location: String? = nil, url: String? = nil, notes: String? = nil, attendees: [AttendeeInput] = []) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.timeZone = timeZone
        self.location = location
        self.url = url
        self.notes = notes
        self.attendees = attendees
    }

    /// Meeting link or room, preferring a link.
    public var place: String? {
        if let url, !url.isEmpty { return url }
        if let location, !location.isEmpty { return location }
        return nil
    }

    var searchableText: String { [location, url, notes].compactMap { $0 }.joined(separator: " ").lowercased() }
}

public protocol CalendarProviding: AnyObject {
    /// Events overlapping the interval, from every calendar the user has in macOS Calendar.
    func events(from: Date, to: Date) -> [CalendarMeeting]
}

/// Picks the calendar event a recording belongs to.
public enum CalendarMatcher {
    /// How early a meeting may be joined, and how late after its end a recording may still belong to it.
    public static let earlyJoin: TimeInterval = 15 * 60
    public static let lateEnd: TimeInterval = 5 * 60

    /// The best event for a call happening at `time` in `app`: in progress (or about to start), not all-day,
    /// not declined by the user; preferring one whose meeting link matches the app, then one with attendees,
    /// then the one that starts closest to `time`.
    public static func bestMatch(_ events: [CalendarMeeting], at time: Date, app: MeetingApp?) -> CalendarMeeting? {
        let hints = app.map(CallApps.linkHints(for:)) ?? []
        let allLinks = CallApps.webServices.flatMap(\.linkHints) + CallApps.apps.values.flatMap(\.linkHints)
        let candidates = events.filter { e in
            !e.isAllDay
                && e.start.addingTimeInterval(-earlyJoin) <= time
                && time <= e.end.addingTimeInterval(lateEnd)
                && !e.attendees.contains { $0.isCurrentUser && $0.response == .declined }
        }
        func score(_ e: CalendarMeeting) -> Int {
            let text = e.searchableText
            var s = 0
            if !hints.isEmpty, hints.contains(where: text.contains) { s += 4 }
            if allLinks.contains(where: text.contains) { s += 2 }
            if !e.attendees.isEmpty { s += 1 }
            return s
        }
        return candidates.max { a, b in
            let (sa, sb) = (score(a), score(b))
            if sa != sb { return sa < sb }
            return abs(a.start.timeIntervalSince(time)) > abs(b.start.timeIntervalSince(time))
        }
    }
}

/// Reads macOS Calendar (which includes Google, Exchange and iCloud accounts added in System Settings).
public final class EventKitCalendarProvider: CalendarProviding {
    private let store = EKEventStore()

    public init() {}

    public static var accessState: PermissionState {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return .granted
        case .notDetermined: return .unknown
        case .restricted: return .restricted
        case .denied, .writeOnly: return .denied
        @unknown default: return .unknown
        }
    }

    public static func requestAccess() async -> PermissionState {
        do {
            return try await EKEventStore().requestFullAccessToEvents() ? .granted : .denied
        } catch {
            AppLogger.shared.log(.warning, .app, "Calendar access request failed: \(error.localizedDescription)")
            return .denied
        }
    }

    public func events(from: Date, to: Date) -> [CalendarMeeting] {
        guard Self.accessState == .granted else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: predicate).map(Self.meeting(from:))
    }

    static func meeting(from e: EKEvent) -> CalendarMeeting {
        var people: [AttendeeInput] = (e.attendees ?? []).map { attendee(from: $0) }
        if let organizer = e.organizer {
            let o = attendee(from: organizer, isOrganizer: true)
            if let i = people.firstIndex(where: { same($0, o) }) {
                people[i].isOrganizer = true
            } else {
                people.insert(o, at: 0)
            }
        }
        let external = e.calendarItemExternalIdentifier ?? e.eventIdentifier ?? UUID().uuidString
        return CalendarMeeting(
            id: "\(external)@\(Int(e.startDate.timeIntervalSince1970))",
            title: e.title ?? "Meeting", start: e.startDate, end: e.endDate, isAllDay: e.isAllDay,
            timeZone: e.timeZone?.identifier, location: e.location, url: e.url?.absoluteString, notes: e.notes,
            attendees: people)
    }

    static func attendee(from p: EKParticipant, isOrganizer: Bool = false) -> AttendeeInput {
        let email = Self.email(from: p.url)
        let name = p.name?.trimmingCharacters(in: .whitespaces) ?? ""
        return AttendeeInput(name: name.isEmpty ? (email ?? "Unknown") : name, email: email,
                             role: role(p.participantRole), response: response(p.participantStatus),
                             isOrganizer: isOrganizer, isCurrentUser: p.isCurrentUser)
    }

    static func email(from url: URL) -> String? {
        let s = url.absoluteString
        guard s.lowercased().hasPrefix("mailto:") else { return nil }
        let address = String(s.dropFirst("mailto:".count)).removingPercentEncoding ?? String(s.dropFirst(7))
        return address.contains("@") ? address.lowercased() : nil
    }

    private static func same(_ a: AttendeeInput, _ b: AttendeeInput) -> Bool {
        if let x = a.email, let y = b.email { return x == y }
        return a.name == b.name
    }

    private static func role(_ r: EKParticipantRole) -> AttendeeRole {
        switch r {
        case .required: return .required
        case .optional: return .optional
        case .chair: return .chair
        case .nonParticipant: return .nonParticipant
        default: return .unknown
        }
    }

    private static func response(_ s: EKParticipantStatus) -> AttendeeResponse {
        switch s {
        case .accepted: return .accepted
        case .declined: return .declined
        case .tentative: return .tentative
        case .pending: return .pending
        default: return .unknown
        }
    }
}
