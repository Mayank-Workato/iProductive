import SwiftUI

/// Displays recording history in the menu bar popover
public struct RecordingHistoryView: View {
    public let records: [MeetingRecord]
    public var onOpen: ((MeetingRecord) -> Void)?
    public var onDelete: ((MeetingRecord) -> Void)?

    public init(
        records: [MeetingRecord],
        onOpen: ((MeetingRecord) -> Void)? = nil,
        onDelete: ((MeetingRecord) -> Void)? = nil
    ) {
        self.records = records
        self.onOpen = onOpen
        self.onDelete = onDelete
    }

    public var body: some View {
        if records.isEmpty {
            Text("No recordings yet")
                .foregroundColor(.secondary)
                .font(.caption)
        } else {
            ForEach(records.prefix(5)) { record in
                RecordingHistoryRow(
                    record: record,
                    onOpen: { onOpen?(record) },
                    onDelete: { onDelete?(record) }
                )
            }
        }
    }
}

/// A single row in the recording history
public struct RecordingHistoryRow: View {
    public let record: MeetingRecord
    public var onOpen: (() -> Void)?
    public var onDelete: (() -> Void)?

    public init(record: MeetingRecord, onOpen: (() -> Void)? = nil, onDelete: (() -> Void)? = nil) {
        self.record = record
        self.onOpen = onOpen
        self.onDelete = onDelete
    }

    public var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.meetingTitle)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(record.formattedDate)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    if let duration = record.formattedDuration {
                        Text("(\(duration))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    statusBadge
                }
            }

            Spacer()

            Button(action: { onOpen?() }) {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
    }

    public var statusBadge: some View {
        Group {
            switch record.processingState {
            case .recorded:
                Image(systemName: "circle.fill")
                    .foregroundColor(.gray)
                    .font(.system(size: 6))
            case .transcribing, .summarizing:
                Image(systemName: "circle.fill")
                    .foregroundColor(.orange)
                    .font(.system(size: 6))
            case .transcribed:
                Image(systemName: "circle.fill")
                    .foregroundColor(.blue)
                    .font(.system(size: 6))
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.system(size: 8))
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundColor(.red)
                    .font(.system(size: 8))
            }
        }
    }
}
