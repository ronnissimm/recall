import Foundation

struct MeetingPrepResult {
    let meetings: [MeetingEntry]
    let snapshotAt: Date?
    let error: String?
}

enum MeetingPrepLoader {
    private struct Snapshot: Decodable {
        let source: String
        let snapshotAt: String
        let meetings: [Record]
    }

    private struct Record: Decodable {
        let eventId, title, start, status: String
        let ownerEmail: String?
        let isWork: Bool?
        let end, observedAt, pdfPath: String?
        let available, accessVerified: Bool?
        let attendees: [Person]?
    }

    private struct Person: Decodable {
        let name, email: String?
        let me: Bool?
    }

    static func load(config: Config, from start: Date, through end: Date) -> MeetingPrepResult? {
        let path = config.meetingPrepStatePath
        guard !path.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let file = regularFile(path),
              let data = try? Data(contentsOf: file),
              let snapshot = try? decoder.decode(Snapshot.self, from: data),
              snapshot.source == "meeting-prep", let snapshotAt = date(snapshot.snapshotAt) else {
            return MeetingPrepResult(meetings: [], snapshotAt: nil, error: "Cannot read the Meeting Prep snapshot. Check its path and JSON format.")
        }
        let owner = config.calendarOwnerEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !owner.isEmpty else {
            return MeetingPrepResult(meetings: [], snapshotAt: snapshotAt, error: "Set the calendar account email to use a meeting snapshot.")
        }
        var ids = Set<String>()
        var invalid = false
        let meetings = snapshot.meetings.compactMap { record -> MeetingEntry? in
            guard record.isWork == true,
                  record.ownerEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == owner
            else { return nil }
            let id = record.eventId.trimmingCharacters(in: .whitespacesAndNewlines)
            let finish = date(record.end)
            guard !id.isEmpty, let when = date(record.start),
                  record.end == nil || (finish.map { $0 >= when } == true),
                  ids.insert(id).inserted else {
                invalid = true
                return nil
            }
            guard start <= when, when < end else { return nil }
            let attendees = (record.attendees ?? []).compactMap { person -> MeetingEntry.Attendee? in
                let name = (person.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let email = (person.email ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !name.isEmpty || !email.isEmpty else { return nil }
                return .init(name: name, email: email, me: person.me == true || owner == email)
            }
            let pdf = record.available == true && record.accessVerified == true
                ? record.pdfPath.flatMap(briefPDF) : nil
            return MeetingEntry(id: "prep:\(id)", title: record.title, start: when, end: finish,
                                attendees: attendees, joinURL: nil, callFolder: nil, noteURL: nil, notes: nil,
                                briefInput: nil, isPersonal: false,
                                prep: .init(status: record.status, available: pdf != nil,
                                            accessVerified: record.accessVerified == true,
                                            pdfURL: pdf, observedAt: date(record.observedAt)))
        }
        guard !invalid else {
            return MeetingPrepResult(meetings: [], snapshotAt: snapshotAt, error: "Check the meeting dates and unique event IDs in the snapshot.")
        }
        return MeetingPrepResult(meetings: meetings.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start },
                                 snapshotAt: snapshotAt, error: nil)
    }

    private static func regularFile(_ path: String) -> URL? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isReadableKey]),
              info.isRegularFile == true, info.isSymbolicLink == false, info.isReadable == true else { return nil }
        return url
    }

    static func briefPDF(_ path: String) -> URL? {
        guard (path as NSString).pathExtension.lowercased() == "pdf",
              let file = regularFile(path), let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.read(upToCount: 5)) == Data("%PDF-".utf8) else { return nil }
        return file
    }

    private static func date(_ value: String?) -> Date? {
        guard let text = value else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: text) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: text)
    }
}
