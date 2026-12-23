import Testing
import Foundation
@testable import CallRecorder

/// A call the owner left and rejoined: which earlier recording, if any, this one continues.
@Suite struct CallPartsTests {
    typealias ID = CallParts.Identity
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let meet = "https://meet.google.com/abc-defg-hij?authuser=0"
    let app = "com.google.Chrome"

    func ev(_ key: String, url: String = "", ids: Set<String> = [], app: String = "com.google.Chrome") -> ID {
        ID(meetingURL: url, eventKey: key, eventIDs: ids, eventLinked: !key.isEmpty, app: app)
    }

    func earlier(_ name: String, start: Double, end: Double?, url: String = "", event: String = "", continues: String = "",
                 skipped: Bool = false) -> CallParts.Earlier {
        CallParts.Earlier(name: name, started: t0.addingTimeInterval(start), ended: end.map { t0.addingTimeInterval($0) },
                          identity: ev(event, url: url), continues: continues, skipped: skipped)
    }

    @Test func meetingsAreKnownByTheirCodeOrNumber() {
        #expect(ID.meeting(meet) == "meet:abc-defg-hij")
        #expect(ID.meeting("https://Meet.Google.com/abc-defg-hij/#x") == "meet:abc-defg-hij")
        #expect(ID.meeting("https://us02web.zoom.us/j/1234567890?pwd=abc") == ID.meeting("https://acme.zoom.us/wc/1234567890/join"))
        #expect(ID.meeting("https://zoom.us/wc/join/1234567890") == "zoom:1234567890")
        // Can't be compared: never a meeting by its link alone.
        #expect(ID.meeting("https://teams.microsoft.com/v2/?meetingjoin=true#/l/meetup-join/19:meeting_x") == nil)
        #expect(ID.meeting("https://meet.google.com/lookup/team") == nil)
        #expect(ID.meeting("javascript:alert(1)") == nil && ID.meeting("") == nil && ID.meeting("Meet - abc") == nil)
        // An event with no meeting link (a block of time) is no identity.
        #expect(ID(eventKey: "e1", eventLinked: false, app: app).isEmpty)
        #expect(!ev("e1").isEmpty)
    }

    @Test func sameMeeting() {
        let a = ev("e1", url: meet)
        #expect(a.same(as: ev("e1", url: meet), gap: 5 * 3600))   // the same meeting and event: any gap
        #expect(a.same(as: ev("e1"), gap: 10 * 60))                // the event alone, the same app: a short gap
        #expect(!a.same(as: ev("e1"), gap: 3600))
        #expect(!ev("e1", app: "us.zoom.xos").same(as: ev("e1"), gap: 60))   // another app
        #expect(!a.same(as: ev("e2", url: meet), gap: 60))           // one link, two meetings
        #expect(!a.same(as: ev("e1", url: "https://meet.google.com/xyz-abcd-efg"), gap: 60))
        // The same event from the other calendar: by its start and link.
        #expect(ev("mac|1", url: meet, ids: ["s|m"]).same(as: ev("gcal|1", url: meet, ids: ["s|m"]), gap: 3600))
        // The same link, no event to tell two meetings apart: only a short gap.
        let link = ID(meetingURL: meet, app: app)
        #expect(link.same(as: ID(meetingURL: meet, app: app), gap: 5 * 60))
        #expect(link.same(as: ev("e1", url: meet), gap: 19 * 60))
        #expect(!link.same(as: ID(meetingURL: meet, app: app), gap: 2 * 3600))
        // Teams: its links can't be compared, so only its event can tell.
        let teams = "https://teams.microsoft.com/v2/"
        #expect(!ID(meetingURL: teams, app: app).same(as: ID(meetingURL: teams, app: app), gap: 60))
        #expect(!ID().same(as: ID(), gap: 0))
    }

    // The meeting before's event is still on (it ended early) and the next call has no event of its
    // own: matched to that event by its service alone, it isn't a rejoin when its window names another meeting.
    @Test func anotherMeetingsWindowIsNotARejoinOfTheEventStillOn() {
        func id(_ title: String, url: String = "") -> ID { var i = ev("e1", url: url); i.title = title; return i }
        #expect(!id("Meet - Design review").same(as: id("Meet – Weekly sync 🔊", url: meet), gap: 30))
        #expect(id("Meet - Weekly sync").same(as: id("Meet – Weekly sync 🔊", url: meet), gap: 30))
        #expect(id("Meet - Weekly sync - Google Chrome").same(as: id("Meet – Weekly sync", url: meet), gap: 30))
        // A code tells nothing (the title goes from the code to the name), nor another service's title.
        #expect(id("Meet - abc-defg-hij").same(as: id("Meet - Weekly sync"), gap: 30))
        #expect(id("Zoom Meeting").same(as: id("Zoom Meeting"), gap: 30))
        // The same address: the same meeting, whatever its title says.
        #expect(id("Meet - New name", url: meet).same(as: id("Meet - Weekly sync", url: meet), gap: 30))
    }

    // Two Zoom app calls, no address: a tab of another Zoom meeting opened since says it is that one.
    @Test func aNewZoomLinkIsNotARejoinOfTheEventStillOn() {
        func id(_ tabs: Set<String>) -> ID {
            ID(eventKey: "e1", eventIDs: ["1800000000|acme.zoom.us/j/1234567890"], eventLinked: true, app: "us.zoom.xos", zoomTabs: tabs)
        }
        let first = id(["zoom:1112223334"])
        #expect(first.eventMeetings == ["zoom:1234567890"])
        #expect(id(["zoom:1112223334"]).same(as: first, gap: 30))                      // the old tab
        #expect(id(["zoom:1112223334", "zoom:1234567890"]).same(as: first, gap: 30))   // the event's own link again
        #expect(id([]).same(as: first, gap: 30))
        #expect(!id(["zoom:1112223334", "zoom:9998887776"]).same(as: first, gap: 30))
        #expect(MeetingJoin.has(first.eventIDs, "https://us02web.zoom.us/wc/1234567890/join"))
        #expect(!MeetingJoin.has(first.eventIDs, "https://meet.google.com/abc-defg-hij"))
    }

    @Test func headIsTheFirstPartOfTheLatestRecordingOfTheMeeting() {
        let me = ev("e1", url: meet)
        let a = earlier("2027-01-15_0800_Google-Meet", start: 0, end: 1800, url: meet, event: "e1")
        let b = earlier("2027-01-15_0831_Google-Meet", start: 1860, end: 2400, url: meet, event: "e1", continues: a.name)
        let now = t0.addingTimeInterval(2500)
        #expect(CallParts.head(for: me, started: now, current: "2027-01-15_0841_Google-Meet", among: [a]) == a.name)
        // A third part joins the first part, not the second, and is part 3.
        #expect(CallParts.head(for: me, started: now, current: "2027-01-15_0841_Google-Meet", among: [a, b]) == a.name)
        #expect(CallParts.partNumber(head: a.name, me: "2027-01-15_0841_Google-Meet", among: [a, b]) == 3)
        #expect(CallParts.partNumber(head: a.name, me: b.name, among: [a, b]) == 2)
        // Not itself, not one still being recorded, not one with no sound, not a different meeting, not too long ago.
        #expect(CallParts.head(for: me, started: now, current: a.name, among: [a]) == nil)
        #expect(CallParts.head(for: me, started: now, current: "x", among: [earlier(a.name, start: 0, end: nil, url: meet, event: "e1")]) == nil)
        #expect(CallParts.head(for: me, started: now, current: "x", among: [earlier(a.name, start: 0, end: 1800, url: meet, event: "e1", skipped: true)]) == nil)
        #expect(CallParts.head(for: me, started: now, current: "x", among: [earlier(a.name, start: 0, end: 1800, event: "e2")]) == nil)
        #expect(CallParts.head(for: me, started: t0.addingTimeInterval(13 * 3600), current: "x", among: [a]) == nil)
        #expect(CallParts.head(for: ID(), started: now, current: "x", among: [a]) == nil)
        // Never for a manual recording (no app).
        #expect(CallParts.head(for: ev("e1", url: meet, app: ""), started: now, current: "x", among: [a]) == nil)
        // A name read from a file that isn't a call folder's is never followed.
        let bad = earlier("2027-01-15_0831_Google-Meet", start: 1860, end: 2400, url: meet, event: "e1", continues: "../elsewhere")
        #expect(CallParts.head(for: me, started: now, current: "x", among: [bad]) == nil)
    }

    // The same link, and the earlier recording's calendar event had run its time: the next meeting
    // in that room (a standing link, a personal room), not a rejoin.
    @Test func theSameLinkAfterTheEarlierMeetingsEventIsOverIsAnotherCall() {
        let name = "2027-01-15_0800_Google-Meet", me = ID(meetingURL: meet, app: app)
        func a(end: Double, eventEnd: Double?, event: String = "e1") -> CallParts.Earlier {
            var e = earlier(name, start: 0, end: end, url: meet, event: event)
            e.eventEnd = eventEnd.map { t0.addingTimeInterval($0) }
            return e
        }
        func head(_ me: ID, at s: Double, _ e: CallParts.Earlier) -> String? {
            CallParts.head(for: me, started: t0.addingTimeInterval(s), current: "x", among: [e])
        }
        // Left two minutes before its event's end, a call on the link right after the end: its own.
        #expect(head(me, at: 1810, a(end: 1680, eventEnd: 1800)) == nil)
        // A rejoin while the event is still on is found by the event itself (the usual case),
        // and by the link alone when the calendar couldn't be read this time.
        #expect(head(ev("e1", url: meet), at: 1700, a(end: 1680, eventEnd: 1800)) == name)
        #expect(head(me, at: 1700, a(end: 1680, eventEnd: 1800)) == name)
        // The meeting ran past its event's end and the owner dropped and came back: still one call.
        #expect(head(me, at: 1960, a(end: 1900, eventEnd: 1800)) == name)
        // No event on the earlier recording, or its end not known (an older meta.json): as before.
        #expect(head(me, at: 1810, a(end: 1680, eventEnd: nil)) == name)
        #expect(head(me, at: 1810, a(end: 1680, eventEnd: 1800, event: "")) == name)
        // Two different events on one link were never one call.
        #expect(head(ev("e2", url: meet), at: 1810, a(end: 1680, eventEnd: 1800)) == nil)
    }

    @Test func folderNames() {
        #expect(CallParts.isFolderName(AppController.folderName("Google Meet", t0)))
        #expect(CallParts.isFolderName("2026-12-14_1000_Zoom-2"))
        #expect(!CallParts.isFolderName("../2026-12-14_1000_Zoom") && !CallParts.isFolderName("2026-12-14_1000_Zoom/x") && !CallParts.isFolderName(""))
    }

    @Test func foldersOnDiskAndTheirMarks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let now = Date()
        func make(_ name: String, _ meta: [String: Any], _ marks: [String]) throws -> URL {
            let d = root.appendingPathComponent(name)
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: meta).write(to: d.appendingPathComponent("meta.json"))
            for m in marks { fm.createFile(atPath: d.appendingPathComponent(m).path, contents: nil) }
            return d
        }
        let iso = ISO8601DateFormatter()
        let head = AppController.folderName("Google Meet", now.addingTimeInterval(-1200))
        let part = AppController.folderName("Google Meet", now)
        _ = try make(head, ["startedAt": iso.string(from: now.addingTimeInterval(-1200)), "endedAt": iso.string(from: now.addingTimeInterval(-60)),
                            "meetingURL": meet, "eventKey": "e1", "eventLinked": true, "detectedBundle": app,
                            "eventEnd": iso.string(from: now.addingTimeInterval(600))], [".recorded", ".filed"])
        // Never a first part: a call recorded only after asking.
        _ = try make(AppController.folderName("WhatsApp", now.addingTimeInterval(-900)),
                     ["startedAt": iso.string(from: now.addingTimeInterval(-900)), "endedAt": iso.string(from: now.addingTimeInterval(-30)),
                      "meetingURL": meet, "detectedBundle": app, "askFirst": true], [".recorded"])
        _ = try make(AppController.folderName("Zoom", now.addingTimeInterval(-600)) , ["startedAt": iso.string(from: now)], [".skipped"])
        let found = CallParts.earlier(in: root, now: now)
        #expect(found.count == 3)
        #expect(found.first { $0.name == head }?.eventEnd == iso.date(from: iso.string(from: now.addingTimeInterval(600))))
        #expect(CallParts.head(for: ev("e1", url: meet), started: now, current: part, among: found) == head)

        // The first part waits while the part records (.continued), and shows it.
        let p = try make(part, ["startedAt": iso.string(from: now), "continues": head], [])
        CallParts.mark(head: head, part: part, root: root, on: true)
        #expect(CallState.of(root.appendingPathComponent(head)) == .waitingPart)
        // Once the part has ended, the first part shows as any call does until the part joins it.
        fm.createFile(atPath: p.appendingPathComponent(".recorded").path, contents: nil)
        #expect(CallState.of(root.appendingPathComponent(head)) != .waitingPart)
        #expect(CallState.of(root.appendingPathComponent(head), live: p) == .waitingPart)
        // Taken back only by the part it names.
        CallParts.mark(head: head, part: "2026-01-01_0000_Zoom", root: root, on: false)
        #expect(fm.fileExists(atPath: root.appendingPathComponent(head).appendingPathComponent(".continued").path))
        // Tidied at start when the part is gone.
        try fm.removeItem(at: p)
        CallParts.tidy(root: root)
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(head).appendingPathComponent(".continued").path))
        #expect(CallState.of(root.appendingPathComponent(head)) == .filed || CallState.of(root.appendingPathComponent(head)) == .notFiled)

        // A part that joined is shown as its call: no row of its own.
        let joined = try make(AppController.folderName("Google Meet", now.addingTimeInterval(60)), ["startedAt": iso.string(from: now)], [".recorded", ".merged"])
        #expect(!CallItem.load(root: root, live: nil).contains { $0.id.lastPathComponent == joined.lastPathComponent })

        // A short call kept for a rejoin: no row, and deleted once no rejoin came.
        let short = try make(AppController.folderName("Zoom", now.addingTimeInterval(120)), ["startedAt": iso.string(from: now)], [".recorded", ".short"])
        #expect(!CallItem.load(root: root, live: nil).contains { $0.id.lastPathComponent == short.lastPathComponent })
        #expect(CallParts.sweepShort(root: root, now: now).isEmpty)
        #expect(CallParts.sweepShort(root: root, now: now.addingTimeInterval(CallParts.shortKept + 60)) == [short.lastPathComponent])
        #expect(!fm.fileExists(atPath: short.path))
        // One that was filed by hand meanwhile, got a part, or is being filed right now is a call
        // like any other: never deleted for having been short.
        let later = now.addingTimeInterval(CallParts.shortKept + 60)
        for (i, mark) in [".filed", ".parts.json", ".lock", ".continued"].enumerated() {
            let kept = try make(AppController.folderName("Zoom", now.addingTimeInterval(Double(180 + 60 * i))),
                                ["startedAt": iso.string(from: now)], [".recorded", ".short"])
            if mark == ".lock" { try fm.createDirectory(at: kept.appendingPathComponent(mark), withIntermediateDirectories: false) }
            else { fm.createFile(atPath: kept.appendingPathComponent(mark).path, contents: nil) }
            #expect(!CallParts.sweepShort(root: root, now: later).contains(kept.lastPathComponent), "\(mark)")
            #expect(fm.fileExists(atPath: kept.path), "\(mark)")
            try fm.removeItem(at: kept)
        }
    }

    @Test func aCallInPartsSaysSo() {
        var c = CallItem(id: URL(fileURLWithPath: "/x"), title: "Weekly", started: nil, seconds: 3000, app: "Google Meet", state: .filed,
                         callType: "", place: "", notion: nil, note: nil, hasReview: false)
        #expect(!c.subtitle.contains("parts"))
        c.parts = 2
        #expect(c.subtitle.contains("2 parts"))
    }
}
