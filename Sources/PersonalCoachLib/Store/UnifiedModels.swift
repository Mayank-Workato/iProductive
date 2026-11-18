import Foundation

public enum EventKind: String, Codable, CaseIterable {
    case meeting, dictation, slack, email, note
}

public enum MessageSource: String, Codable, CaseIterable {
    case slack, email
}

/// A thing that happened at a point in time: a meeting, a dictation, a thread.
public struct TimelineEvent: Equatable, Identifiable {
    public let id: UUID
    public var kind: EventKind
    public var sourceApp: String
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var duration: TimeInterval?
    public var folderPath: String?
    public var recordingFile: String?
    public var transcriptFile: String?
    public var summaryFile: String?
    public var processingState: ProcessingState?
    /// Stable id in the originating system, used to avoid duplicate imports.
    public var externalID: String?
    public var metadataJSON: String?

    public init(
        id: UUID = UUID(),
        kind: EventKind,
        sourceApp: String,
        title: String,
        startedAt: Date,
        endedAt: Date? = nil,
        duration: TimeInterval? = nil,
        folderPath: String? = nil,
        recordingFile: String? = nil,
        transcriptFile: String? = nil,
        summaryFile: String? = nil,
        processingState: ProcessingState? = nil,
        externalID: String? = nil,
        metadataJSON: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.sourceApp = sourceApp
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.duration = duration
        self.folderPath = folderPath
        self.recordingFile = recordingFile
        self.transcriptFile = transcriptFile
        self.summaryFile = summaryFile
        self.processingState = processingState
        self.externalID = externalID
        self.metadataJSON = metadataJSON
    }

    public init(meetingRecord record: MeetingRecord) {
        self.init(
            id: record.id,
            kind: .meeting,
            sourceApp: record.meetingApp,
            title: record.meetingTitle,
            startedAt: record.startDate,
            endedAt: record.endDate,
            duration: record.duration,
            folderPath: record.folderPath,
            recordingFile: record.recordingFileName,
            transcriptFile: record.transcriptFileName,
            summaryFile: record.summaryFileName,
            processingState: record.processingState
        )
    }
}

public struct Person: Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var email: String?
    public var slackID: String?
    public var isMe: Bool
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, email: String? = nil, slackID: String? = nil,
                isMe: Bool = false, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.email = email
        self.slackID = slackID
        self.isMe = isMe
        self.createdAt = createdAt
    }
}

/// One piece of transcript. Partial segments are revised in place until `isFinal`.
/// Named `StoredSegment` to stay distinct from the batch `TranscriptSegment`.
public struct StoredSegment: Equatable, Identifiable {
    public let id: UUID
    public var eventID: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var text: String
    /// "You", "Them", or a diarized label.
    public var speaker: String?
    public var personID: UUID?
    public var isFinal: Bool
    public var createdAt: Date

    public init(id: UUID = UUID(), eventID: UUID, startTime: TimeInterval, endTime: TimeInterval,
                text: String, speaker: String? = nil, personID: UUID? = nil,
                isFinal: Bool = true, createdAt: Date = Date()) {
        self.id = id
        self.eventID = eventID
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.speaker = speaker
        self.personID = personID
        self.isFinal = isFinal
        self.createdAt = createdAt
    }
}

public struct StoredMessage: Equatable, Identifiable {
    public let id: UUID
    public var eventID: UUID?
    public var source: MessageSource
    public var externalID: String
    public var threadID: String?
    public var senderPersonID: UUID?
    public var senderName: String?
    public var subject: String?
    public var body: String
    public var sentAt: Date
    public var metadataJSON: String?

    public init(id: UUID = UUID(), eventID: UUID? = nil, source: MessageSource, externalID: String,
                threadID: String? = nil, senderPersonID: UUID? = nil, senderName: String? = nil,
                subject: String? = nil, body: String, sentAt: Date, metadataJSON: String? = nil) {
        self.id = id
        self.eventID = eventID
        self.source = source
        self.externalID = externalID
        self.threadID = threadID
        self.senderPersonID = senderPersonID
        self.senderName = senderName
        self.subject = subject
        self.body = body
        self.sentAt = sentAt
        self.metadataJSON = metadataJSON
    }
}

public enum ActionItemStatus: String, Codable, CaseIterable {
    case open, done, dismissed
}

/// Who owes the work, from the user's point of view.
public enum ActionDirection: String, Codable, CaseIterable {
    case mine, theirs, unknown
}

public enum ActionSourceKind: String, Codable, CaseIterable {
    case event, message, manual
}

public struct ActionItem: Equatable, Identifiable {
    public let id: UUID
    public var text: String
    public var ownerPersonID: UUID?
    public var ownerName: String?
    public var direction: ActionDirection
    public var dueDate: Date?
    public var status: ActionItemStatus
    /// 0...1, set by the extractor. Human-created items use 1.
    public var confidence: Double
    public var sourceKind: ActionSourceKind
    public var sourceEventID: UUID?
    public var sourceMessageID: UUID?
    /// Seconds from the start of the source event, to jump to the moment it was said.
    public var sourceTimestamp: TimeInterval?
    /// Normalized key used to merge the same task seen in several places (Phase 7).
    public var dedupeKey: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), text: String, ownerPersonID: UUID? = nil, ownerName: String? = nil,
                direction: ActionDirection = .unknown, dueDate: Date? = nil,
                status: ActionItemStatus = .open, confidence: Double = 1.0,
                sourceKind: ActionSourceKind = .manual, sourceEventID: UUID? = nil,
                sourceMessageID: UUID? = nil, sourceTimestamp: TimeInterval? = nil,
                dedupeKey: String? = nil, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.text = text
        self.ownerPersonID = ownerPersonID
        self.ownerName = ownerName
        self.direction = direction
        self.dueDate = dueDate
        self.status = status
        self.confidence = confidence
        self.sourceKind = sourceKind
        self.sourceEventID = sourceEventID
        self.sourceMessageID = sourceMessageID
        self.sourceTimestamp = sourceTimestamp
        self.dedupeKey = dedupeKey
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct CoachingNote: Equatable, Identifiable {
    public let id: UUID
    public var eventID: UUID?
    public var category: String
    public var text: String
    public var metricJSON: String?
    public var createdAt: Date

    public init(id: UUID = UUID(), eventID: UUID? = nil, category: String, text: String,
                metricJSON: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.eventID = eventID
        self.category = category
        self.text = text
        self.metricJSON = metricJSON
        self.createdAt = createdAt
    }
}

public enum SearchHitKind: String, Equatable {
    case segment, message
}

public struct SearchHit: Equatable {
    public let kind: SearchHitKind
    public let id: UUID
    public let eventID: UUID?
    public let snippet: String
    public let timestamp: Date?
}
