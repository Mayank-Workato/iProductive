import AVFoundation
import EventKit
import Foundation
import PCChannel
import PersonalCoachLib
import Speech
import UserNotifications

/// Permissions, calendar and notifications.
///
///   permissions.status                 -> {microphone, screen, accessibility, speech, calendar}: granted|denied|unknown|restricted
///   permissions.request {kind}         -> {state}   (shows macOS's prompt for iOSService)
///   calendar.events {from_ms, to_ms}   -> {events: [{id, title, start_ms, end_ms, all_day, time_zone, location,
///                                          url, notes, attendees: [{name, email, role, response, is_organizer,
///                                          is_current_user}]}]}
///   notify {title, body}               -> {}
enum SystemServices {
    static let checker = SystemPermissionChecker()

    static func register(_ server: PCServer) {
        server.handle("permissions.status") { _, _ in
            (["microphone": checker.checkMicrophonePermission().rawValue,
              "screen": CGPreflightScreenCaptureAccess() ? "granted" : "denied",
              "accessibility": AXIsProcessTrusted() ? "granted" : "denied",
              "speech": checker.checkSpeechRecognitionPermission().rawValue,
              "calendar": EventKitCalendarProvider.accessState.rawValue], Data())
        }

        server.handle("permissions.request") { body, _ in
            let state: String
            switch body["kind"] as? String {
            case "microphone": state = await checker.requestMicrophonePermission().rawValue
            case "speech": state = await checker.requestSpeechRecognitionPermission().rawValue
            case "calendar": state = await EventKitCalendarProvider.requestAccess().rawValue
            case "screen": state = CGRequestScreenCaptureAccess() ? "granted" : "denied"
            case "accessibility":
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                state = AXIsProcessTrustedWithOptions(opts) ? "granted" : "denied"
            case "notifications":
                let ok = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
                state = ok ? "granted" : "denied"
            default: throw PCChannelError("bad_request", "kind is microphone, screen, accessibility, speech, calendar or notifications")
            }
            return (["state": state], Data())
        }

        let calendar = EventKitCalendarProvider()
        server.handle("calendar.events") { body, _ in
            guard EventKitCalendarProvider.accessState == .granted else {
                throw PCChannelError("forbidden", "Calendar permission is off")
            }
            let from = Date(timeIntervalSince1970: ((body["from_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000)
            let to = Date(timeIntervalSince1970: ((body["to_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000)
            let events = calendar.events(from: from, to: to).map { e -> [String: Any] in
                ["id": e.id, "title": e.title, "start_ms": Int64(e.start.timeIntervalSince1970 * 1000),
                 "end_ms": Int64(e.end.timeIntervalSince1970 * 1000), "all_day": e.isAllDay,
                 "time_zone": e.timeZone ?? NSNull(), "location": e.location ?? NSNull(), "url": e.url ?? NSNull(),
                 "notes": e.notes ?? NSNull(),
                 "attendees": e.attendees.map { a -> [String: Any] in
                     ["name": a.name, "email": a.email ?? NSNull(), "role": a.role.rawValue,
                      "response": a.response.rawValue, "is_organizer": a.isOrganizer, "is_current_user": a.isCurrentUser]
                 }]
            }
            return (["events": events], Data())
        }

        server.handle("notify") { body, _ in
            let content = UNMutableNotificationContent()
            content.title = body["title"] as? String ?? "PersonalCoach"
            content.body = body["body"] as? String ?? ""
            try await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            return ([:], Data())
        }
    }
}
