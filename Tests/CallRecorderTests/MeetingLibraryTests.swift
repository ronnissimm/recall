import Foundation
import Testing
@testable import CallRecorder

@Suite struct MeetingLibraryTests {
    private let start = ISO8601DateFormatter().date(from: "2026-12-14T14:30:00Z")!
    private let link = "https://meet.google.com/abc-defg-hij"

    private func event(_ key: String, title: String = "Northstar pilot", url: String? = nil,
                       guests: [[String: Any]] = []) -> MeetingJoin.Soon {
        MeetingJoin.Soon(key: key, end: start.addingTimeInterval(3600),
                         input: ["event": title, "meetingURL": url ?? "", "attendees": guests],
                         start: start, linked: url != nil)
    }

    private func call(_ id: String, title: String = "Northstar pilot", url: String? = nil,
                      email: String = "maya@example.org", personal: Bool = false) -> MeetingEntry {
        MeetingEntry(id: id, title: title, start: start.addingTimeInterval(90),
                     end: start.addingTimeInterval(2500),
                     attendees: [.init(name: "Maya", email: email, me: false)],
                     joinURL: url.flatMap(URL.init(string:)),
                     callFolder: URL(fileURLWithPath: "/tmp/\(id)"), noteURL: nil, notes: nil,
                     briefInput: nil, isPersonal: personal)
    }

    @Test func upcomingKeepsCalendarIdentityAndBriefInput() {
        let raw = event("event-14", url: link,
                        guests: [["name": "Owner", "email": "owner@example.org", "me": true],
                                 ["name": "Maya", "email": "MAYA@example.org", "me": false]])
        let got = MeetingLibrary.upcoming(from: [raw])
        #expect(got.count == 1)
        #expect(got[0].id == "event-14")
        #expect(got[0].title == "Northstar pilot")
        #expect(got[0].attendees == [.init(name: "Owner", email: "owner@example.org", me: true),
                                     .init(name: "Maya", email: "maya@example.org", me: false)])
        #expect(got[0].joinURL?.absoluteString == link)
        #expect(got[0].briefInput?["event"] as? String == "Northstar pilot")
        #expect(!got[0].isPersonal)
    }

    @Test func recordedReadsOriginalFolderAndNotes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("2026-12-14-1430", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let meta: [String: Any] = ["startedAt": "2026-12-14T14:31:30Z", "endedAt": "2026-12-14T15:12:00Z",
                                   "title": "Northstar pilot", "eventTitle": "Northstar pilot", "ownerName": "Owner",
                                   "meetingURL": link,
                                   "invitees": [["name": "Maya", "email": "MAYA@example.org"]]]
        let notes: [String: Any] = ["subjects": [["title": "Timing", "detail": "February is possible", "t": 734]],
                                    "actions": [["text": "Send plan", "owner": "Owner", "due": "Friday", "t": 1628]],
                                    "followups": [["text": "Confirm decision date", "t": NSNull()]]]
        try JSONSerialization.data(withJSONObject: meta).write(to: folder.appendingPathComponent("meta.json"))
        try JSONSerialization.data(withJSONObject: notes).write(to: folder.appendingPathComponent("notes.json"))
        try "# Northstar pilot\n\n## Summary\nScope agreed. Timing remains open.\n\n## Action items\nSend plan.\n"
            .write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)

        let got = MeetingLibrary.recorded(in: root, from: start.addingTimeInterval(-60),
                                          through: start.addingTimeInterval(86400))
        #expect(got.count == 1)
        #expect(got[0].callFolder?.standardizedFileURL == folder.standardizedFileURL)
        #expect(got[0].title == "Northstar pilot")
        #expect(got[0].attendees == [.init(name: "Owner", email: "", me: true),
                                     .init(name: "Maya", email: "maya@example.org", me: false)])
        #expect(got[0].notes?.summary == "Scope agreed. Timing remains open.")
        #expect(got[0].notes?.subjects == [.init(title: "Timing", detail: "February is possible", seconds: 734)])
        #expect(got[0].notes?.actions == [.init(text: "Send plan", owner: "Owner", due: "Friday", seconds: 1628)])
        #expect(got[0].notes?.followups == [.init(title: "Confirm decision date", detail: "", seconds: nil)])
        #expect(!got[0].isPersonal)
        try JSONSerialization.data(withJSONObject: ["call_type": "personal"])
            .write(to: folder.appendingPathComponent("call.json"))
        #expect(MeetingLibrary.recorded(in: root, from: start.addingTimeInterval(-60),
                                        through: start.addingTimeInterval(86400)).first?.isPersonal == true)
        try "personal\n".write(to: folder.appendingPathComponent(".call-type"), atomically: true, encoding: .utf8)
        #expect(MeetingLibrary.recorded(in: root, from: start.addingTimeInterval(-60),
                                        through: start.addingTimeInterval(86400)).first?.isPersonal == true)
        #expect(MeetingLibrary.recorded(in: root, from: start.addingTimeInterval(86400),
                                        through: start.addingTimeInterval(172800)).isEmpty)
    }

    @Test func reconcileNeedsUniqueEvidenceBeyondTitle() {
        let guest = [["name": "Maya", "email": "maya@example.org", "me": false]]
        let exact = MeetingLibrary.upcoming(from: [event("exact", url: link, guests: guest)])
        let recorded = call("one", url: link)
        let merged = MeetingLibrary.reconcile(upcoming: exact, recorded: [recorded])
        #expect(merged.count == 1)
        #expect(merged[0].id == "exact")
        #expect(merged[0].callFolder == recorded.callFolder)
        #expect(MeetingLibrary.reconcile(upcoming: exact, recorded: [call("private", url: link, personal: true)]).count == 2)

        let sameTitle = MeetingLibrary.upcoming(from: [event("other-link", url: "https://zoom.us/j/123456789", guests: guest)])
        #expect(MeetingLibrary.reconcile(upcoming: sameTitle, recorded: [recorded]).count == 2)

        let ambiguous = MeetingLibrary.upcoming(from: [event("a", url: link, guests: guest),
                                                      event("b", url: link, guests: guest)])
        let unresolved = MeetingLibrary.reconcile(upcoming: ambiguous, recorded: [recorded])
        #expect(unresolved.count == 3)
        #expect(unresolved.filter { $0.callFolder != nil }.count == 1)

        let noLink = MeetingLibrary.upcoming(from: [event("phone", guests: guest)])
        #expect(MeetingLibrary.reconcile(upcoming: noLink, recorded: [call("phone-call")]).count == 1)
        #expect(MeetingLibrary.reconcile(upcoming: noLink, recorded: [call("stranger", email: "other@example.org")]).count == 2)
        let group = guest + [["name": "Guest", "email": "other@example.org"]]
        for url: String? in [nil, link] {
            let larger = MeetingLibrary.upcoming(from: [event("group", url: url, guests: group)])
            #expect(MeetingLibrary.reconcile(upcoming: larger, recorded: [call("one", url: url)]).count == 2)
        }
        let unknown = MeetingLibrary.upcoming(from: [event("unknown", guests: guest + [["name": "Guest"]])])
        #expect(MeetingLibrary.reconcile(upcoming: unknown, recorded: [call("one")]).count == 2)
    }

    @Test @MainActor func sourceChangeInvalidatesSelectionAndPendingResult() async {
        let model = WorkspaceModel()
        model.selectPerson(PersonIdentity(name: "Guest", email: "guest@example.org"), command: [])
        #expect(model.loadingPerson)
        NotificationCenter.default.post(name: .personSourcesChanged, object: nil)
        #expect(model.selectedPerson == nil)
        #expect(!model.loadingPerson)
        await Task.yield()
        #expect(model.personContext == nil)
    }

    @Test func prepSnapshotFiltersDatesAndPreservesVerifiedBrief() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = root.appendingPathComponent("snapshot.json")
        let pdf = root.appendingPathComponent("brief.pdf")
        try Data("%PDF-1.4".utf8).write(to: pdf)
        var config = Config()
        config.calendarOwnerEmail = "owner@example.org"
        let end = start.addingTimeInterval(3600)
        #expect(MeetingPrepLoader.load(config: config, from: start, through: end) == nil)
        config.meetingPrepStatePath = snapshot.path
        func load() throws -> MeetingPrepResult {
            try #require(MeetingPrepLoader.load(config: config, from: start, through: end))
        }
        var meeting: [String: Any] = [
            "owner_email": "OWNER@example.org", "is_work": true,
            "event_id": "one", "title": "Northstar pilot", "start": "2026-12-14T14:30:00Z",
            "end": "2026-12-14T15:30:00Z", "observed_at": "2026-12-14T14:00:00.500Z",
            "attendees": [["email": "OWNER@example.org"], ["email": " Maya@example.org "]],
            "status": "ready", "available": true, "access_verified": true,
            "pdf_path": pdf.path
        ]
        func write(_ meetings: [[String: Any]]) throws {
            let json: [String: Any] = ["source": "meeting-prep", "snapshot_at": "2026-12-14T14:00:00Z", "meetings": meetings]
            try JSONSerialization.data(withJSONObject: json).write(to: snapshot)
        }
        var early = meeting, late = meeting
        early["event_id"] = "early"
        early["start"] = "2026-12-14T14:29:59Z"
        late["event_id"] = "late"
        late["start"] = "2026-12-14T15:30:00Z"
        var foreign = meeting, personal = meeting, unclassified = meeting, unowned = meeting
        foreign["owner_email"] = "other@example.org"
        personal["is_work"] = false
        unclassified["is_work"] = nil
        unowned["owner_email"] = nil
        try write([meeting, early, late, foreign, personal, unclassified, unowned])
        let result = try load()
        #expect(result.error == nil)
        #expect(result.snapshotAt == start.addingTimeInterval(-1800))
        #expect(result.meetings.map(\.id) == ["prep:one"])
        let entry = try #require(result.meetings.first)
        #expect(entry.attendees.first?.me == true)
        #expect(entry.prep?.observedAt == start.addingTimeInterval(-1799.5))
        let merged = MeetingLibrary.reconcile(upcoming: result.meetings, recorded: [call("one")])
        #expect(merged.count == 1)
        #expect(merged.first?.prep?.pdfURL?.path == pdf.path)
        #expect(merged.first?.callFolder != nil)

        config.calendarOwnerEmail = ""
        #expect(try load().meetings.isEmpty)
        #expect(try load().error != nil)
        config.calendarOwnerEmail = "owner@example.org"

        meeting["access_verified"] = false
        try write([meeting])
        #expect(try load().meetings.first?.prep?.pdfURL == nil)
        meeting["access_verified"] = 1
        try write([meeting])
        #expect(try load().error != nil)
        meeting["access_verified"] = true
        try write([meeting, meeting])
        #expect(try load().error != nil)
        meeting["start"] = "invalid"
        try write([meeting])
        #expect(try load().error != nil)

        let symlink = root.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: pdf)
        #expect(MeetingPrepLoader.briefPDF(symlink.path) == nil)
        try Data("invalid".utf8).write(to: pdf)
        #expect(MeetingPrepLoader.briefPDF(pdf.path) == nil)
        #expect(MeetingPrepLoader.briefPDF(snapshot.path) == nil)
        #expect(MeetingPrepLoader.briefPDF("brief.pdf") == nil)
        #expect(MeetingPrepLoader.briefPDF(root.appendingPathComponent("missing.pdf").path) == nil)
    }
}
