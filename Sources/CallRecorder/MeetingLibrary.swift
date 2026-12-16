import Foundation

struct MeetingEntry: Identifiable {
    struct Attendee: Equatable {
        let name: String
        let email: String
        let me: Bool
    }

    struct TimedNote: Equatable {
        let title: String
        let detail: String
        let seconds: Int?
    }

    struct Action: Equatable {
        let text: String
        let owner: String
        let due: String
        let seconds: Int?
    }

    struct Notes: Equatable {
        let summary: String
        let subjects: [TimedNote]
        let actions: [Action]
        let followups: [TimedNote]
    }

    struct Prep {
        let status: String
        let available: Bool
        let accessVerified: Bool
        let pdfURL: URL?
        let observedAt: Date?
    }

    let id: String
    let title: String
    let start: Date
    let end: Date?
    let attendees: [Attendee]
    let joinURL: URL?
    let callFolder: URL?
    let noteURL: URL?
    let notes: Notes?
    let briefInput: [String: Any]?
    let isPersonal: Bool
    var prep: Prep? = nil
}

enum MeetingLibrary {
    static func upcoming(from events: [MeetingJoin.Soon]) -> [MeetingEntry] {
        events.compactMap { event in
            guard let start = event.start else { return nil }
            let input = event.input
            let title = (input["event"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = title.flatMap { $0.isEmpty ? nil : $0 } ?? "Meeting"
            let attendees = people(input["attendees"], owner: nil)
            let link = (input["meetingURL"] as? String).flatMap { MeetingLink.parse($0)?.url }
            return MeetingEntry(id: event.key, title: displayTitle,
                                start: start, end: event.end, attendees: attendees, joinURL: link,
                                callFolder: nil, noteURL: nil, notes: nil, briefInput: input, isPersonal: false)
        }.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
    }

    /// The range is half-open. Every result points to its original call folder.
    static func recorded(in root: URL, from: Date, through: Date, only: URL? = nil) -> [MeetingEntry] {
        guard from < through else { return [] }
        let fm = FileManager.default
        let folders = only.map { [$0] } ?? (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                   options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap { folder in
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let meta = json(folder.appendingPathComponent("meta.json")),
                  let start = date(meta["startedAt"]), start >= from, start < through else { return nil }
            let result = json(folder.appendingPathComponent("result.json")) ?? [:]
            let rawTitle = (result["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.flatMap { $0.isEmpty ? nil : $0 } ?? CallTitle.fromMeta(meta)
            let attendees = people(meta["invitees"], owner: meta["ownerName"] as? String)
                + contact(meta["contact"])
            let link = (meta["meetingURL"] as? String).flatMap { MeetingLink.parse($0)?.url }
            let override = (try? String(contentsOf: folder.appendingPathComponent(".call-type"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let call = json(folder.appendingPathComponent("call.json")) ?? [:]
            let asking = json(folder.appendingPathComponent("ask.json")) ?? [:]
            let isPersonal: Bool
            if let override, !override.isEmpty {
                isPersonal = override == "personal"
            } else {
                isPersonal = (result["call_type"] as? String) == "personal"
                    || (call["call_type"] as? String) == "personal"
                    || (asking["call_type"] as? String) == "personal"
                    || meta["personal"] as? Bool == true
            }
            return MeetingEntry(id: "call:\(folder.standardizedFileURL.path)",
                                title: title.isEmpty ? "Call" : title, start: start, end: date(meta["endedAt"]),
                                attendees: attendees, joinURL: link, callFolder: folder,
                                noteURL: AppController.noteLink(folder), notes: notes(in: folder),
                                briefInput: nil, isPersonal: isPersonal)
        }.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start > $1.start }
    }

    /// Attach a recording only when both sides have a unique match. A title alone is never identity.
    static func reconcile(upcoming: [MeetingEntry], recorded: [MeetingEntry]) -> [MeetingEntry] {
        let candidates = upcoming.map { event in
            recorded.indices.filter { matches(event: event, call: recorded[$0]) }
        }
        let owners = recorded.indices.map { call in
            candidates.indices.filter { candidates[$0].contains(call) }
        }
        var used = Set<Int>()
        let merged = upcoming.enumerated().map { index, event -> MeetingEntry in
            guard candidates[index].count == 1, let callIndex = candidates[index].first,
                  owners[callIndex].count == 1 else { return event }
            used.insert(callIndex)
            let call = recorded[callIndex]
            return MeetingEntry(id: event.id, title: event.title, start: event.start, end: event.end,
                                attendees: event.attendees, joinURL: event.joinURL,
                                callFolder: call.callFolder, noteURL: call.noteURL, notes: call.notes,
                                briefInput: event.briefInput, isPersonal: call.isPersonal, prep: event.prep)
        }
        return merged + recorded.enumerated().compactMap { used.contains($0.offset) ? nil : $0.element }
    }

    private static func matches(event: MeetingEntry, call: MeetingEntry) -> Bool {
        guard event.callFolder == nil, call.callFolder != nil, !call.isPersonal,
              call.start >= event.start.addingTimeInterval(-15 * 60),
              call.start <= (event.end ?? event.start).addingTimeInterval(10 * 60) else { return false }
        let guests = Set(event.attendees.filter { !$0.me }.map(\.email))
        let recordedGuests = Set(call.attendees.filter { !$0.me }.map(\.email))
        guard !guests.isEmpty, !guests.contains(""), guests == recordedGuests else { return false }
        if let a = event.joinURL, let b = call.joinURL {
            return MeetingLink.parse(a.absoluteString)?.isSame(as: b.absoluteString) == true
        }
        return event.joinURL == nil && call.joinURL == nil
    }

    private static func people(_ raw: Any?, owner: String?) -> [MeetingEntry.Attendee] {
        var out: [MeetingEntry.Attendee] = []
        if let owner, !owner.isEmpty { out.append(.init(name: owner, email: "", me: true)) }
        for value in raw as? [[String: Any]] ?? [] {
            let name = (value["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let email = (value["email"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty || !email.isEmpty else { continue }
            out.append(.init(name: name, email: email, me: value["me"] as? Bool == true))
        }
        return out
    }

    private static func contact(_ raw: Any?) -> [MeetingEntry.Attendee] {
        guard let value = raw as? [String: Any] else { return [] }
        let name = (value["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let email = ((value["emails"] as? [String])?.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.isEmpty && email.isEmpty ? [] : [.init(name: name, email: email, me: false)]
    }

    private static func notes(in folder: URL) -> MeetingEntry.Notes? {
        let raw = json(folder.appendingPathComponent("notes.json"))
        let markdown = (try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)) ?? ""
        guard raw != nil || !markdown.isEmpty else { return nil }
        func timed(_ value: Any?, title: String, detail: String) -> [MeetingEntry.TimedNote] {
            (value as? [[String: Any]] ?? []).map {
                .init(title: $0[title] as? String ?? "", detail: $0[detail] as? String ?? "", seconds: seconds($0["t"]))
            }
        }
        return .init(summary: summary(markdown),
                     subjects: timed(raw?["subjects"], title: "title", detail: "detail"),
                     actions: (raw?["actions"] as? [[String: Any]] ?? []).map {
                         .init(text: $0["text"] as? String ?? "", owner: $0["owner"] as? String ?? "",
                               due: $0["due"] as? String ?? "", seconds: seconds($0["t"]))
                     },
                     followups: timed(raw?["followups"], title: "text", detail: ""))
    }

    private static func summary(_ markdown: String) -> String {
        let lines = markdown.components(separatedBy: .newlines)
        if let first = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "## summary" }) {
            return lines.dropFirst(first + 1).prefix { !$0.hasPrefix("## ") }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return markdown.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func seconds(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber else { return nil }
        return number.intValue >= 0 ? number.intValue : nil
    }

    private static func json(_ file: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    private static func date(_ raw: Any?) -> Date? {
        guard let raw = raw as? String else { return nil }
        let parser = ISO8601DateFormatter()
        if let date = parser.date(from: raw) { return date }
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: raw)
    }
}
