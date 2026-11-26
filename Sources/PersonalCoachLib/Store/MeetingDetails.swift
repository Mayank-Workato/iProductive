import Foundation

/// When and where a meeting happened, beyond the recording's own start and end times.
public struct MeetingDetails: Equatable {
    /// Bundle identifier of the call app (us.zoom.xos, com.google.Chrome, …).
    public var appBundleID: String?
    /// Time zone the meeting was recorded in (IANA name, e.g. "Asia/Kolkata"), so times display correctly later.
    public var timeZone: String?
    /// Scheduled times from the calendar; the event's started_at / ended_at are the actual recording times.
    public var scheduledStart: Date?
    public var scheduledEnd: Date?
    /// Calendar item identifier, so the same meeting is recognised again.
    public var calendarEventID: String?
    /// Meeting link or room from the calendar.
    public var location: String?

    public init(appBundleID: String? = nil, timeZone: String? = TimeZone.current.identifier,
                scheduledStart: Date? = nil, scheduledEnd: Date? = nil,
                calendarEventID: String? = nil, location: String? = nil) {
        self.appBundleID = appBundleID
        self.timeZone = timeZone
        self.scheduledStart = scheduledStart
        self.scheduledEnd = scheduledEnd
        self.calendarEventID = calendarEventID
        self.location = location
    }
}

public enum AttendeeRole: String, Codable, CaseIterable {
    case required, optional, chair, nonParticipant = "non_participant", unknown
}

public enum AttendeeResponse: String, Codable, CaseIterable {
    case accepted, declined, tentative, pending, unknown
}

/// One attendee as reported by a source (the calendar), before it is matched to a stored person.
public struct AttendeeInput: Equatable {
    public var name: String
    public var email: String?
    public var role: AttendeeRole
    public var response: AttendeeResponse
    public var isOrganizer: Bool
    /// The calendar marks the user's own entry.
    public var isCurrentUser: Bool

    public init(name: String, email: String? = nil, role: AttendeeRole = .required,
                response: AttendeeResponse = .unknown, isOrganizer: Bool = false, isCurrentUser: Bool = false) {
        self.name = name
        self.email = email
        self.role = role
        self.response = response
        self.isOrganizer = isOrganizer
        self.isCurrentUser = isCurrentUser
    }
}

/// A stored attendee: the person plus how they relate to this meeting.
public struct EventAttendee: Equatable {
    public let person: Person
    public let role: AttendeeRole
    public let response: AttendeeResponse
    public let isOrganizer: Bool
    public let source: String
}
