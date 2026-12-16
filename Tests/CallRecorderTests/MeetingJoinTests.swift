import Testing
import Foundation
import EventKit
@testable import CallRecorder

/// The Join card: which invite links it opens (only the meeting services' own https hosts), and when.
@Suite struct MeetingJoinTests {
    @Test func findsTheMeetingLinkInAnInvite() {
        let notes = """
        Join with Google Meet: https://meet.google.com/abc-defg-hij
        Or dial: +1 555-0100 PIN: 123456#
        """
        let l = MeetingLink.find(in: [nil, "Room 4", notes])
        #expect(l?.service == "Google Meet")
        #expect(l?.url.absoluteString == "https://meet.google.com/abc-defg-hij")
        #expect(l?.code == "abc-defg-hij")
    }

    @Test func knowsTheServices() {
        #expect(MeetingLink.parse("https://us02web.zoom.us/j/85512345678?pwd=AbC123")?.service == "Zoom")
        #expect(MeetingLink.parse("https://zoom.us/my/someroom")?.service == "Zoom")
        #expect(MeetingLink.parse("https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0")?.service == "Teams")
        #expect(MeetingLink.parse("https://teams.microsoft.com/meet/123456789?p=abc")?.service == "Teams")
        #expect(MeetingLink.parse("https://teams.live.com/meet/9876543210")?.service == "Teams")
        #expect(MeetingLink.parse("https://example.webex.com/meet/someone")?.service == "Webex")
        #expect(MeetingLink.parse("https://whereby.com/team-room")?.service == "Whereby")
        #expect(MeetingLink.parse("https://zoom.us/w/85512345678?tk=abc")?.service == "Zoom")
        #expect(MeetingLink.parse("https://us02web.zoom.us/wc/join/85512345678")?.service == "Zoom")
        #expect(MeetingLink.parse("https://us02web.zoom.us/j/85512345678/")?.service == "Zoom")
        #expect(MeetingLink.parse("https://example.webex.com/example/j.php?MTID=m123")?.service == "Webex")
    }

    @Test func refusesOtherSitesAndSchemes() {
        for bad in ["http://meet.google.com/abc-defg-hij",           // not https
                    "https://meet.google.com.evil.example/abc-defg-hij",
                    "https://evilzoom.us/j/123",
                    "https://zoom.us.evil.example/j/123",
                    "https://user@meet.google.com/abc-defg-hij",
                    "https://meet.google.com:8443/abc-defg-hij",
                    "https://meet.google.com/landing",               // not a meeting
                    "https://zoom.us/pricing",
                    "https://teams.microsoft.com/v2/",
                    "https://www.webex.com/pricing.html",
                    "https://whereby.com/information",
                    "https://teams.microsoft.com/l/meeting-notes/x",
                    "javascript:alert(1)",
                    "file:///etc/passwd",
                    // Another page on the service's site, behind a meeting-like start: the browser
                    // removes the dot segments.
                    "https://zoom.us/j/../oauth/authorize?response_type=code&client_id=x",
                    "https://zoom.us/j/1/../../signin",
                    "https://zoom.us/j/%2e%2e/oauth/authorize",
                    "https://zoom.us/j/123/extra",
                    "https://zoom.us/my/..",
                    "https://zoom.us//j/123",
                    "https://teams.microsoft.com/meet/x/../../l/consent",
                    "https://teams.microsoft.com/l/meetup-join/%2E%2E/x",
                    "https://teams.microsoft.com/l/meetup-join/a%2fb/0/x",
                    "https://example.webex.com/meet/x/../../account",
                    "https://example.webex.com/wbxmjs/joinservice/../../account"] {
            #expect(MeetingLink.parse(bad) == nil, "\(bad)")
        }
        #expect(MeetingLink.find(in: ["See https://example.com/doc and nothing else"]) == nil)
    }

    // The host as written must be a plain one: nothing encoded, no port, no other script.
    @Test func takesOnlyPlainHosts() {
        #expect(MeetingLink.plainHost("https://us02web.zoom.us/j/1") == "us02web.zoom.us")
        #expect(MeetingLink.plainHost("HTTPS://Zoom.US/j/1") == "zoom.us")
        for bad in ["https://zoom.us%2Fevil.example/j/123",
                    "https://zoom.us%00.evil.example/j/123",
                    "https://%7Aoom.us/j/123",
                    "https://zoom.us:443/j/123",
                    "https://zoom.us:8443/j/123",
                    "https://evil.example@zoom.us/j/123",
                    "https://evil.example\\@zoom.us/j/123",
                    "https://zοom.us/j/123",                        // a Greek omicron
                    "https://[::1]/j/123",
                    "https:///j/123",
                    "http://zoom.us/j/123"] {
            #expect(MeetingLink.plainHost(bad) == nil, "\(bad)")
            #expect(MeetingLink.parse(bad) == nil, "\(bad)")
        }
    }

    @Test func cardOnlyForMeetingsYouSaidYesTo() {
        #expect(MeetingJoin.wanted(organiser: false, status: .accepted))
        #expect(MeetingJoin.wanted(organiser: false, status: .tentative))
        #expect(MeetingJoin.wanted(organiser: true, status: .pending))    // your own meeting
        #expect(MeetingJoin.wanted(organiser: false, status: nil))        // no guests, or you aren't on the list
        #expect(!MeetingJoin.wanted(organiser: false, status: .pending))  // an invite never answered
        #expect(!MeetingJoin.wanted(organiser: false, status: .declined))
        #expect(MeetingJoin.wanted(organiser: false, status: .unknown))
    }

    // meta.json's "invitees", read by the pipeline: name and lowercased email, without the owner.
    @Test func inviteesForTheCallFolder() {
        let people: [[String: Any]] = [["name": "Owner", "email": "Owner@Example.com", "me": true],
                                       ["name": "Guest One", "email": "Guest.One@Example.ORG", "me": false],
                                       ["name": "No Address", "email": "", "me": false],
                                       ["name": "", "email": "second@example.org", "me": false]]
        #expect(MeetingJoin.invitees(people) == [["name": "Guest One", "email": "guest.one@example.org"],
                                                 ["name": "", "email": "second@example.org"]])
    }

    @Test func trimsPunctuationAroundTheLink() {
        let l = MeetingLink.find(in: ["Link: <https://meet.google.com/abc-defg-hij>.", "(https://zoom.us/j/123)"])
        #expect(l?.url.absoluteString == "https://meet.google.com/abc-defg-hij")
        #expect(MeetingLink.find(in: ["join here: https://zoom.us/j/123456."])?.url.absoluteString == "https://zoom.us/j/123456")
    }

    @Test func readsHTMLNotes() {
        let l = MeetingLink.find(in: [#"<a href="https://us02web.zoom.us/j/85512345678?from=addon&amp;pwd=AbC123">Join</a>"#])
        #expect(l?.zoomApp?.absoluteString == "zoommtg://us02web.zoom.us/join?action=join&confno=85512345678&pwd=AbC123")
    }

    @Test func knowsTheMeetingBeingRecorded() {
        let teams = MeetingLink.parse("https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0?context=x")
        #expect(teams?.isSame(as: "https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0") == true)
        let meet = MeetingLink.parse("https://meet.google.com/abc-defg-hij")
        #expect(meet?.isSame(as: "https://meet.google.com/abc-defg-hij?authuser=0") == true)
        #expect(meet?.isSame(as: "https://meet.google.com/xyz-defg-hij") == false)
        #expect(meet?.isSame(as: "") == false)
    }

    @Test func zoomOpensInItsApp() {
        let l = MeetingLink.parse("https://us02web.zoom.us/j/85512345678?pwd=AbC123")
        #expect(l?.zoomApp?.absoluteString == "zoommtg://us02web.zoom.us/join?action=join&confno=85512345678&pwd=AbC123")
        #expect(MeetingLink.parse("https://zoom.us/my/someroom")?.zoomApp == nil)   // opened as the link itself
        // Built by hand around the check (a host that isn't Zoom's): never into the app's address.
        #expect(MeetingLink(url: URL(string: "https://evil.example/j/123")!, service: "Zoom").zoomApp == nil)
    }

    @Test func dueFromALittleBeforeUntilALittleAfter() {
        let now = Date()
        #expect(MeetingJoin.isDue(start: now.addingTimeInterval(50), now: now, lead: 60))
        #expect(MeetingJoin.isDue(start: now.addingTimeInterval(-60), now: now, lead: 60))
        #expect(!MeetingJoin.isDue(start: now.addingTimeInterval(120), now: now, lead: 60))
        #expect(!MeetingJoin.isDue(start: now.addingTimeInterval(-MeetingJoin.lateBy - 1), now: now, lead: 60))
    }

    @Test func defaultsAreOnWithATimeout() {
        let c = Config()
        #expect(c.joinPopup)
        #expect(c.joinPopupMinutesBefore == 1)
        #expect(c.joinPopupSeconds == 180)
    }
}

/// A Mac whose Calendar has only accounts with no meetings in them (the owner's Google account never
/// added): the Join card can't show anything, and Settings says so instead of a green line.
@Suite struct JoinCardSourceTests {
    @Test func noMeetingsAndNoLinksIsNothingToShow() {
        #expect(MeetingJoin.nothingToShow(macMeetings: 0, links: .none))
        #expect(!MeetingJoin.nothingToShow(macMeetings: 0, links: .read))
        #expect(!MeetingJoin.nothingToShow(macMeetings: 0, links: .reading))   // not known yet: no false alarm
        #expect(!MeetingJoin.nothingToShow(macMeetings: 3, links: .none))
        #expect(!MeetingJoin.nothingToShow(macMeetings: nil, links: .none))     // not counted yet
    }

    @Test func linksStateFromTheirLastRead() {
        #expect(MeetingJoin.linksState([:]) == .none)
        #expect(MeetingJoin.linksState(["a": (false, "refused")]) == .none)
        #expect(MeetingJoin.linksState(["a": (nil, "reading…"), "b": (false, "refused")]) == .reading)
        #expect(MeetingJoin.linksState(["a": (nil, "reading…"), "b": (true, "read: 2")]) == .read)
    }

    @Test func countsAgainSoonWhileNothingWasFound() {
        #expect(MeetingJoin.shouldCount(last: nil, since: 0))
        #expect(MeetingJoin.shouldCount(last: 0, since: 20))      // an account just added shows up at the next look
        #expect(!MeetingJoin.shouldCount(last: 5, since: 20))
        #expect(MeetingJoin.shouldCount(last: 5, since: MeetingJoin.feedEvery))
    }

    @Test func calendarsLineWarnsWhenTheAccountsHaveNoMeetings() {
        let empty = MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: 0, links: .none)
        #expect(empty.ok == nil)
        #expect(empty.detail.hasPrefix("No meeting with a link in the last or next 7 days"))
        #expect(empty.detail.contains("reads iCloud"))
        #expect(empty.detail.contains("Internet Accounts"))

        let fine = MeetingJoin.calendarsLine(accounts: ["Google", "iCloud"], meetings: 12, links: .none)
        #expect(fine.ok == true)
        #expect(fine.detail.hasPrefix("Reads Google, iCloud."))

        #expect(MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: 0, links: .read).ok == true)
        #expect(MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: 0, links: .reading).ok == true)
        #expect(MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: nil, links: .none).ok == true)
        let many = MeetingJoin.calendarsLine(accounts: ["a", "b", "c", "d", "e", "f"], meetings: 1, links: .none)
        #expect(many.detail.hasPrefix("Reads a, b, c, d and 2 more."))
    }
}

/// Google Calendar read through the owner's connector (ConnectorCalendar): the Join card and the brief
/// when the Mac's Calendar doesn't have the meetings.
@Suite struct ConnectorCalendarTests {
    static let t0 = Date(timeIntervalSince1970: 1_796_818_500)   // the meeting's start

    static func file(_ events: [[String: Any]], fetched: Double = 1_796_818_000) -> Data {
        try! JSONSerialization.data(withJSONObject: ["fetched": fetched, "events": events])
    }
    static let meeting: [String: Any] = [
        "title": "Ideation", "start": 1_796_818_500, "end": 1_796_821_200,
        "texts": ["https://meet.google.com/abc-defg-hij"], "organizer": true, "response": "accepted",
        "attendees": [["name": "", "email": "owner@example.com", "me": true],
                      ["name": "Guest One", "email": "guest@example.org", "me": false],
                      ["name": "Guest Two", "email": "two@example.org", "me": false]]]

    static func events(_ list: [[String: Any]]) -> [ConnectorCalendar.Event] {
        ConnectorCalendar.parse(file(list))!.events
    }

    @Test func parsesWhatGcalWrites() {
        let e = Self.events([Self.meeting, ["title": "bad", "start": 5, "end": 4]])
        #expect(e.count == 1)
        #expect(e[0].organizer && e[0].status == .accepted)
        #expect(e[0].people.count == 3 && (e[0].people[0]["me"] as? Bool) == true)
        #expect(ConnectorCalendar.parse(Data("{}".utf8)) == nil)
    }

    @Test func joinCardForTheOrganiserWhateverTheGuestsAnswered() {
        let e = Self.events([Self.meeting])
        #expect(ConnectorCalendar.due(e, now: Self.t0.addingTimeInterval(-50), lead: 60).count == 1)
        #expect(ConnectorCalendar.due(e, now: Self.t0.addingTimeInterval(-600), lead: 60).isEmpty)   // too early
        var declined = Self.meeting; declined["organizer"] = false; declined["response"] = "declined"
        var unanswered = Self.meeting; unanswered["organizer"] = false; unanswered["response"] = "needsAction"
        var noLink = Self.meeting; noLink["texts"] = ["Room 4"]
        #expect(ConnectorCalendar.due(Self.events([declined, unanswered, noLink]), now: Self.t0, lead: 60).isEmpty)
    }

    @Test func briefFindsTheMeetingGoingOnNow() {
        let e = Self.events([Self.meeting])
        let now = Self.t0.addingTimeInterval(90)
        let byLink = ConnectorCalendar.now(e, meetingURL: "https://meet.google.com/abc-defg-hij", service: "Google Meet", at: now)
        #expect(byLink?.title == "Ideation" && byLink?.attendees.count == 3)
        // Another Meet room than the invite's: provably another meeting, so not this event.
        #expect(ConnectorCalendar.now(e, meetingURL: "https://meet.google.com/zzz-zzzz-zzz", service: "Google Meet", at: now) == nil)
        // A Meet address that can't be compared with the invite's (a /lookup/ nickname): the service's
        // rule (the owner's own accepted Meet going on now), as for a native app's call.
        #expect(ConnectorCalendar.now(e, meetingURL: "https://meet.google.com/lookup/teamsync", service: "Google Meet", at: now)?.title == "Ideation")
        #expect(ConnectorCalendar.now(e, meetingURL: "https://zoom.us/j/123456789", service: "Zoom (web)", at: now) == nil)
        #expect(ConnectorCalendar.now(e, meetingURL: "", service: "Google Meet", at: now) != nil)
        #expect(ConnectorCalendar.now(e, meetingURL: "", service: "Zoom", at: now) == nil)            // another service's meeting
        #expect(ConnectorCalendar.now(e, meetingURL: "", service: "", at: Self.t0.addingTimeInterval(-3600)) == nil)   // not yet
    }

    // A company-wide invite with a Zoom link, sent by a teammate and never answered, at the same time as
    // a small meeting with no link: the Zoom call can't be told to be either, so it is neither.
    @Test func anUnansweredInviteIsNotTheCallWhenAnotherMeetingIsOn() {
        let now = Self.t0.addingTimeInterval(60), mates: Set<String> = ["host@example.com"]
        func pick(_ list: [[String: Any]], url: String = "") -> String? {
            ConnectorCalendar.now(Self.events(list), meetingURL: url, service: "Zoom", at: now, teammates: mates)?.title
        }
        var big = Self.meeting
        big["title"] = "Company event"; big["texts"] = ["https://zoom.us/j/81234567890"]
        big["organizer"] = false; big["from"] = "host@example.com"; big["response"] = "needsAction"
        var small = Self.meeting
        small["title"] = "Small meeting"; small["texts"] = ["Room 4"]; small["organizer"] = false; small["response"] = "needsAction"
        #expect(pick([big]) == "Company event")   // alone, as before
        #expect(pick([big, small]) == nil)
        var yes = small; yes["response"] = "accepted"
        #expect(pick([big, yes]) == nil)
        var no = small; no["response"] = "declined"
        #expect(pick([big, no]) == "Company event")
        var block = small; block["response"] = ""; block["attendees"] = [] as [Any]
        #expect(pick([big, block]) == "Company event")   // lunch, focus time: nobody else
        var before = small; before["start"] = 1_796_818_500 - 3600
        #expect(pick([big, before]) == "Company event")   // one that started long before, still on the calendar
        // Answered, or with the call's own address: it is the call whatever else is on.
        var answered = big; answered["response"] = "accepted"
        #expect(pick([answered, small]) == "Company event")
        #expect(pick([big, small], url: "https://zoom.us/j/81234567890") == "Company event")
        // Two with a link on the service: the one the owner said yes to, though the other starts closer to now.
        var mine = answered; mine["title"] = "Accepted"; mine["start"] = 1_796_818_500 - 600; mine["texts"] = ["https://zoom.us/j/89999999999"]
        #expect(pick([big, mine]) == "Accepted")
    }

    // The owner's accepted "Weekly team sync" is going on, but the owner is on another meeting of the
    // same service (a customer's own link): that event's title and guests aren't the call's. Only an
    // address that can't be compared with the invite's (Teams in a browser, Zoom /my/) may still be it.
    @Test func anotherMeetingOnTheSameServiceIsNotTheEvent() {
        let now = Self.t0.addingTimeInterval(300)
        var sync = Self.meeting; sync["title"] = "Weekly team sync"
        #expect(ConnectorCalendar.now(Self.events([sync]), meetingURL: "https://meet.google.com/qrs-tuvw-xyz",
                                      service: "Google Meet", at: now) == nil)
        #expect(ConnectorCalendar.now(Self.events([sync]), meetingURL: "https://meet.google.com/abc-defg-hij",
                                      service: "Google Meet", at: now)?.title == "Weekly team sync")
        var zoom = sync; zoom["texts"] = ["https://us02web.zoom.us/j/81234567890?pwd=abc"]
        #expect(ConnectorCalendar.now(Self.events([zoom]), meetingURL: "https://app.zoom.us/wc/89999999999/join",
                                      service: "Zoom (web)", at: now) == nil)
        #expect(ConnectorCalendar.now(Self.events([zoom]), meetingURL: "https://app.zoom.us/wc/81234567890/join",
                                      service: "Zoom (web)", at: now)?.title == "Weekly team sync")
        #expect(ConnectorCalendar.now(Self.events([zoom]), meetingURL: "https://zoom.us/my/dana.levi",
                                      service: "Zoom (web)", at: now)?.title == "Weekly team sync")
        var teams = sync; teams["texts"] = ["https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0"]
        #expect(ConnectorCalendar.now(Self.events([teams]), meetingURL: "https://teams.microsoft.com/v2/",
                                      service: "Teams (web)", at: now)?.title == "Weekly team sync")
        // The rule itself.
        let meet = MeetingLink.parse("https://meet.google.com/abc-defg-hij")!
        #expect(meet.isOtherMeeting(than: "https://meet.google.com/qrs-tuvw-xyz"))
        #expect(!meet.isOtherMeeting(than: "https://meet.google.com/ABC-DEFG-HIJ?authuser=1"))
        #expect(!meet.isOtherMeeting(than: "https://meet.google.com/lookup/teamsync"))
        #expect(!meet.isOtherMeeting(than: ""))
    }

    // An invite left unanswered is never the call's event when matched only by service or with no
    // link (its guests would become the call's invitees): anyone can send one. Unless a teammate sent
    // it. One that carries the call's own link is the call, unless declined: a stranger can't know it.
    @Test func theCallIsNeverAStrangersUnansweredInvite() {
        let now = Self.t0.addingTimeInterval(90)
        var pending = Self.meeting; pending["organizer"] = false; pending["response"] = "needsAction"; pending["from"] = "x@example.net"
        var noLink = pending; noLink["texts"] = [String]()
        for e in [pending, noLink] {
            #expect(ConnectorCalendar.now(Self.events([e]), meetingURL: "", service: "Google Meet", at: now, teammates: []) == nil)
            #expect(ConnectorCalendar.now(Self.events([e]), meetingURL: "", service: "", at: now, teammates: []) == nil)
        }
        #expect(ConnectorCalendar.now(Self.events([pending]), meetingURL: "https://meet.google.com/abc-defg-hij",
                                      service: "Google Meet", at: now, teammates: [])?.title == "Ideation")
        #expect(ConnectorCalendar.now(Self.events([pending]), meetingURL: "https://meet.google.com/zzz-zzzz-zzz",
                                      service: "Google Meet", at: now, teammates: []) == nil)
        #expect(ConnectorCalendar.now(Self.events([pending]), meetingURL: "", service: "Google Meet", at: now,
                                      teammates: ["x@example.net"])?.title == "Ideation")
        var declined = Self.meeting; declined["organizer"] = false; declined["response"] = "declined"
        #expect(ConnectorCalendar.now(Self.events([declined]), meetingURL: "", service: "Google Meet", at: now, teammates: []) == nil)
        #expect(ConnectorCalendar.now(Self.events([declined]), meetingURL: "https://meet.google.com/abc-defg-hij",
                                      service: "Google Meet", at: now, teammates: []) == nil)
        var accepted = pending; accepted["response"] = "accepted"
        #expect(ConnectorCalendar.now(Self.events([accepted]), meetingURL: "", service: "Google Meet", at: now, teammates: []) != nil)
        var notOnList = pending; notOnList["response"] = ""
        #expect(ConnectorCalendar.now(Self.events([notOnList]), meetingURL: "", service: "Google Meet", at: now, teammates: []) != nil)
        // The rule the Mac's Calendar goes by too.
        #expect(!MeetingJoin.mayBeTheCall(organizer: false, status: .pending, from: "x@example.net", teammates: []))
        #expect(!MeetingJoin.mayBeTheCall(organizer: false, status: .unknown, from: "x@example.net", teammates: []))
        #expect(!MeetingJoin.mayBeTheCall(organizer: false, status: .declined, from: "x@example.net", teammates: ["x@example.net"]))
        #expect(MeetingJoin.mayBeTheCall(organizer: false, status: .pending, from: "x@example.net", teammates: ["x@example.net"]))
        #expect(MeetingJoin.mayBeTheCall(organizer: true, status: .pending, from: "", teammates: []))
        #expect(MeetingJoin.mayBeTheCall(organizer: false, status: .tentative, from: "", teammates: []))
        #expect(MeetingJoin.mayBeTheCall(organizer: false, status: nil, from: "", teammates: []))
        // With the call's own link: any answer but no (some accounts say "unknown" for yes).
        #expect(MeetingJoin.mayBeTheCall(organizer: false, status: .unknown, from: "x@example.net", teammates: [], byLink: true))
        #expect(MeetingJoin.mayBeTheCall(organizer: false, status: .pending, from: "x@example.net", teammates: [], byLink: true))
        #expect(MeetingJoin.mayBeTheCall(organizer: false, status: nil, from: "", teammates: [], byLink: true))
        #expect(!MeetingJoin.mayBeTheCall(organizer: false, status: .declined, from: "", teammates: [], byLink: true))
    }

    @Test func briefWrittenAheadOnlyForMeetingsWithOthers() {
        let e = Self.events([Self.meeting])
        let soon = ConnectorCalendar.soon(e, ahead: 180, skipping: [], startedToo: true, at: Self.t0.addingTimeInterval(-120))
        #expect(soon.count == 1 && (soon[0].input["event"] as? String) == "Ideation")
        #expect(ConnectorCalendar.soon(e, ahead: 180, skipping: [soon[0].key], startedToo: true, at: Self.t0.addingTimeInterval(-120)).isEmpty)
        var alone = Self.meeting; alone["attendees"] = [["name": "", "email": "owner@example.com", "me": true]]
        #expect(ConnectorCalendar.soon(Self.events([alone]), ahead: 180, skipping: [], startedToo: true, at: Self.t0.addingTimeInterval(-120)).isEmpty)
    }

    @Test func briefWrittenAheadForNoLinkMeetingsAndTeammatesInvites() {
        let at = Self.t0.addingTimeInterval(-120)
        var noLink = Self.meeting; noLink["texts"] = ["Cafe on Rothschild"]
        let s = ConnectorCalendar.soon(Self.events([noLink]), ahead: 180, skipping: [], startedToo: true, at: at, teammates: [])
        #expect(s.count == 1 && !s[0].linked && s[0].start == Self.t0 && (s[0].input["meetingURL"] as? String) == "")
        #expect(ConnectorCalendar.soon(Self.events([Self.meeting]), ahead: 180, skipping: [], startedToo: true, at: at, teammates: [])[0].linked)
        // Unanswered: only when a teammate sent it.
        var pending = Self.meeting; pending["organizer"] = false; pending["response"] = "needsAction"; pending["from"] = "Mate@Example.com"
        #expect(ConnectorCalendar.soon(Self.events([pending]), ahead: 180, skipping: [], startedToo: true, at: at, teammates: ["mate@example.com"]).count == 1)
        #expect(ConnectorCalendar.soon(Self.events([pending]), ahead: 180, skipping: [], startedToo: true, at: at, teammates: ["other@example.com"]).isEmpty)
        var declined = pending; declined["response"] = "declined"
        #expect(ConnectorCalendar.soon(Self.events([declined]), ahead: 180, skipping: [], startedToo: true, at: at, teammates: ["mate@example.com"]).isEmpty)
        #expect(!MeetingJoin.mayBrief(organizer: false, status: .pending, from: "", teammates: [""]))
    }

    @Test func teammateAddressesFromTheSetting() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: f) }
        try JSONSerialization.data(withJSONObject: ["teammates": ["Noa Bar", " Noa@Example.com ", 3, "a b@c.com"]]).write(to: f)
        #expect(MeetingJoin.teammateEmails(f) == ["noa@example.com"])
        #expect(MeetingJoin.teammateEmails(f.appendingPathExtension("missing")).isEmpty)
    }

    @Test func readOnlyWhenTheMacCantGiveTheMeetings() {
        #expect(ConnectorCalendar.needed(on: true, connector: true, macAccess: true, macMeetings: 0, links: .none))
        #expect(ConnectorCalendar.needed(on: true, connector: nil, macAccess: false, macMeetings: nil, links: .none))
        #expect(!ConnectorCalendar.needed(on: true, connector: true, macAccess: true, macMeetings: 4, links: .none))
        #expect(!ConnectorCalendar.needed(on: true, connector: true, macAccess: true, macMeetings: nil, links: .none))
        #expect(!ConnectorCalendar.needed(on: true, connector: true, macAccess: true, macMeetings: 0, links: .read))
        #expect(!ConnectorCalendar.needed(on: true, connector: false, macAccess: true, macMeetings: 0, links: .none))
        #expect(!ConnectorCalendar.needed(on: false, connector: true, macAccess: true, macMeetings: 0, links: .none))
    }

    @Test func notReadThroughClaudeWhenTheMacHasTheSameCalendar() {
        // The Mac's Calendar has meetings, but not this calendar: read it.
        #expect(ConnectorCalendar.needed(on: true, connector: true, macAccess: true, macMeetings: 4, links: .none, same: false))
        // The same calendar is in the Mac's Calendar, even with no meetings in it this fortnight: don't.
        #expect(!ConnectorCalendar.needed(on: true, connector: true, macAccess: true, macMeetings: 0, links: .none, same: true))
        // Can't tell: as before, the Mac's own meetings decide.
        #expect(ConnectorCalendar.needed(on: true, connector: true, macAccess: true, macMeetings: 0, links: .none, same: nil))
        #expect(!ConnectorCalendar.needed(on: true, connector: true, macAccess: true, macMeetings: 4, links: .none, same: nil))
        // No access to the Mac's Calendar, or turned off: as before.
        #expect(ConnectorCalendar.needed(on: true, connector: true, macAccess: false, macMeetings: nil, links: .none, same: true))
        #expect(!ConnectorCalendar.needed(on: false, connector: true, macAccess: true, macMeetings: 0, links: .none, same: false))
    }

    @Test func sameCalendarByAccountOrByItsMeetings() {
        let now = Self.t0
        let mac = MeetingJoin.accountNames(["Owner@Example.com ", "Personal", "iCloud", ""])
        #expect(mac == ["owner@example.com", "personal", "icloud"])
        var s = ConnectorCalendar.Same(account: "owner@example.com", accountAt: now.addingTimeInterval(-60))
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: mac, now: now) == true)
        // An account the Mac doesn't name, and no read had a meeting to compare: the Mac's own
        // meetings decide for a day (a quiet calendar isn't read every 90 minutes for good), then
        // one read checks again.
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: ["icloud"], now: now) == nil)
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: ["icloud"], now: now.addingTimeInterval(23 * 3600)) == nil)
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: ["icloud"], now: now.addingTimeInterval(90000)) == false)
        let quietAgain = ConnectorCalendar.learned(s, account: "", compared: nil, now: now.addingTimeInterval(90000))
        #expect(ConnectorCalendar.sameAsMac(quietAgain, macAccounts: ["icloud"], now: now.addingTimeInterval(90060)) == nil)
        // A failed read a day on counts as that day's try too.
        let failedAgain = ConnectorCalendar.tried(s, now: now.addingTimeInterval(90000))
        #expect(ConnectorCalendar.sameAsMac(failedAgain, macAccounts: ["icloud"], now: now.addingTimeInterval(90060)) == nil)
        // Its meetings known not to be in the Mac's Calendar: read, as before.
        var differs = s; differs.covered = false; differs.coveredBy = 2; differs.coveredAt = now
        #expect(ConnectorCalendar.sameAsMac(differs, macAccounts: ["icloud"], now: now.addingTimeInterval(60)) == false)
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: nil, now: now) == nil)   // not counted yet
        // Account not named in the Mac's Calendar (renamed), but the meetings were all there today.
        s.covered = true; s.coveredBy = 3; s.coveredAt = now.addingTimeInterval(-3600)
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: ["icloud"], now: now) == true)
        s.coveredAt = now.addingTimeInterval(-7 * 3600)
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: ["icloud"], now: now) == true)
        s.coveredBy = 1   // only one meeting said so: checked again after 6 hours, not a day
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: ["icloud"], now: now) == false)
        s.coveredAt = now.addingTimeInterval(-3600)
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: ["icloud"], now: now) == true)
        s.coveredBy = 3; s.coveredAt = now.addingTimeInterval(-2 * 86400)   // a day later: one read checks again
        #expect(ConnectorCalendar.sameAsMac(s, macAccounts: ["icloud"], now: now) == false)
        // A matching account is looked at again after a week (the connector may be on another one now).
        let stale = ConnectorCalendar.Same(account: "owner@example.com", accountAt: now.addingTimeInterval(-8 * 86400))
        #expect(ConnectorCalendar.sameAsMac(stale, macAccounts: mac, now: now) == false)
        // Never read: one read finds out. Read, nothing learned: the count decides, for a week.
        #expect(ConnectorCalendar.sameAsMac(ConnectorCalendar.Same(), macAccounts: ["icloud"], now: now) == false)
        let tried = ConnectorCalendar.Same(account: "", accountAt: now.addingTimeInterval(-86400))
        #expect(ConnectorCalendar.sameAsMac(tried, macAccounts: ["icloud"], now: now) == nil)
        let old = ConnectorCalendar.Same(account: "", accountAt: now.addingTimeInterval(-8 * 86400))
        #expect(ConnectorCalendar.sameAsMac(old, macAccounts: ["icloud"], now: now) == false)
    }

    @Test func coveredWhenEveryMeetingIsInTheMacsCalendar() {
        let e = Self.events([Self.meeting])
        let link = MeetingLink.find(in: e[0].texts)!
        let key = "\(Int(Self.t0.timeIntervalSince1970))|\(link.address)"
        #expect(key == MeetingJoin.ids(start: Self.t0, texts: e[0].texts).first)
        let one = ConnectorCalendar.covered(e, macKeys: [key], now: Self.t0)
        #expect(one?.all == true && one?.meetings == 1)
        #expect(ConnectorCalendar.covered(e, macKeys: ["1|other"], now: Self.t0)?.all == false)
        var noLink = Self.meeting; noLink["texts"] = ["Room 4"]
        #expect(ConnectorCalendar.covered(Self.events([noLink]), macKeys: [], now: Self.t0) == nil)
        #expect(ConnectorCalendar.covered(e, macKeys: [], now: Self.t0.addingTimeInterval(86400)) == nil)   // over
        // Two meetings, one of them only in the connector's calendar: not covered. The Mac's event may
        // carry the link second among several.
        var other = Self.meeting; other["start"] = 1_796_825_700; other["end"] = 1_796_827_500
        other["texts"] = ["https://zoom.us/j/123456789", "https://meet.google.com/xyz-abcd-efg"]
        let two = Self.events([Self.meeting, other])
        #expect(ConnectorCalendar.covered(two, macKeys: [key], now: Self.t0)?.all == false)
        let both = ConnectorCalendar.covered(two, macKeys: [key, "1796825700|meet.google.com/xyz-abcd-efg"], now: Self.t0)
        #expect(both?.all == true && both?.meetings == 2)
    }

    @Test func aReadWithNoMeetingKeepsTheEarlierAnswer() {
        let now = Self.t0, mac: Set<String> = ["icloud"]
        // Yesterday every meeting was in the Mac's Calendar; a day on, one read checks again.
        let before = ConnectorCalendar.Same(account: "other@example.com", accountAt: now.addingTimeInterval(-90000),
                                            covered: true, coveredAt: now.addingTimeInterval(-90000), coveredBy: 3)
        #expect(ConnectorCalendar.sameAsMac(before, macAccounts: mac, now: now) == false)
        // That read has no meeting with a link (a day off): still the same calendar, for another day,
        // not read again every time.
        let quiet = ConnectorCalendar.learned(before, account: "", compared: nil, now: now)
        #expect(quiet.covered == true && quiet.coveredBy == 3 && quiet.coveredAt == now && quiet.account == "other@example.com")
        #expect(ConnectorCalendar.sameAsMac(quiet, macAccounts: mac, now: now.addingTimeInterval(3600)) == true)
        #expect(ConnectorCalendar.sameAsMac(quiet, macAccounts: mac, now: now.addingTimeInterval(90000)) == false)
        // "Not the same" is kept too, and nothing is made up when there was no answer yet.
        var differs = before; differs.covered = false
        #expect(ConnectorCalendar.learned(differs, account: "", compared: nil, now: now).covered == false)
        let first = ConnectorCalendar.learned(ConnectorCalendar.Same(), account: "", compared: nil, now: now)
        #expect(first.covered == nil && first.coveredAt == nil && first.accountAt == now)
        // A read with meetings replaces the answer.
        let found = ConnectorCalendar.learned(before, account: "Owner@Example.com".lowercased(), compared: (all: false, meetings: 2), now: now)
        #expect(found.covered == false && found.coveredBy == 2 && found.coveredAt == now && found.account == "owner@example.com")
        let single = ConnectorCalendar.learned(ConnectorCalendar.Same(), account: "", compared: (all: true, meetings: 1), now: now)
        #expect(ConnectorCalendar.sameAsMac(single, macAccounts: mac, now: now.addingTimeInterval(5 * 3600)) == true)
        #expect(ConnectorCalendar.sameAsMac(single, macAccounts: mac, now: now.addingTimeInterval(7 * 3600)) == false)
    }

    @Test func aFailedReadCountsAsTheTryForAWeek() {
        let now = Self.t0, mac: Set<String> = ["icloud"]
        // Never tried: the failed read is the try, and the Mac's own meetings decide for a week.
        let first = ConnectorCalendar.tried(ConnectorCalendar.Same(), now: now)
        #expect(first.accountAt == now)
        #expect(ConnectorCalendar.sameAsMac(first, macAccounts: mac, now: now.addingTimeInterval(3600)) == nil)
        // A week on it is tried again; failing again counts again (not every time from then on).
        let later = now.addingTimeInterval(8 * 86400)
        #expect(ConnectorCalendar.sameAsMac(first, macAccounts: mac, now: later) == false)
        let again = ConnectorCalendar.tried(first, now: later)
        #expect(again.accountAt == later)
        #expect(ConnectorCalendar.sameAsMac(again, macAccounts: mac, now: later.addingTimeInterval(3600)) == nil)
        // Within the week the first try's time stays.
        #expect(ConnectorCalendar.tried(first, now: now.addingTimeInterval(86400)) == first)
        // A matching account whose weekly look failed stays the same calendar.
        let matched = ConnectorCalendar.Same(account: "owner@example.com", accountAt: now)
        #expect(ConnectorCalendar.sameAsMac(ConnectorCalendar.tried(matched, now: later), macAccounts: ["owner@example.com"], now: later) == true)
        // Meetings that were all in the Mac's Calendar: a failed recheck doesn't start reading every time.
        let covered = ConnectorCalendar.Same(account: "", accountAt: now, covered: true, coveredAt: now, coveredBy: 2)
        let day = now.addingTimeInterval(90000)
        #expect(ConnectorCalendar.sameAsMac(covered, macAccounts: mac, now: day) == false)
        #expect(ConnectorCalendar.sameAsMac(ConnectorCalendar.tried(covered, now: day), macAccounts: mac, now: day) == true)
    }

    @Test func whatWasLearnedIsReadBackFromItsFile() {
        let j: [String: Any] = ["account": "Owner@Example.com", "accountAt": 1_796_818_000, "covered": true,
                                "coveredAt": 1_796_818_100, "coveredBy": 2]
        let s = ConnectorCalendar.parseSame(try! JSONSerialization.data(withJSONObject: j))
        #expect(s == ConnectorCalendar.Same(account: "owner@example.com", accountAt: Date(timeIntervalSince1970: 1_796_818_000),
                                            covered: true, coveredAt: Date(timeIntervalSince1970: 1_796_818_100), coveredBy: 2))
        #expect(ConnectorCalendar.parseSame(nil) == ConnectorCalendar.Same())
        #expect(ConnectorCalendar.parseSame(Data("[]".utf8)) == ConnectorCalendar.Same())
    }

    @Test func theCallsEventPrefersOneWithALink() {
        func event(_ key: String, linked: Bool) -> MeetingJoin.EventNow {
            MeetingJoin.EventNow(key: key, end: Self.t0, title: key, attendees: [], history: [], linked: linked)
        }
        #expect(MeetingJoin.pick(mac: event("mac", linked: true), connector: event("gcal", linked: true))?.key == "mac")
        #expect(MeetingJoin.pick(mac: event("mac", linked: false), connector: event("gcal", linked: true))?.key == "gcal")
        #expect(MeetingJoin.pick(mac: event("mac", linked: false), connector: event("gcal", linked: false))?.key == "mac")
        #expect(MeetingJoin.pick(mac: nil, connector: event("gcal", linked: false))?.key == "gcal")
        #expect(MeetingJoin.pick(mac: event("mac", linked: false), connector: nil)?.key == "mac")
        #expect(MeetingJoin.pick(mac: nil, connector: nil) == nil)
        // In the connector's read: the meeting on the call's service, not a block with no link that starts nearer.
        var block = Self.meeting; block["title"] = "Focus"; block["texts"] = [String](); block["start"] = 1_796_818_800
        let now = Self.t0.addingTimeInterval(600)
        let got = ConnectorCalendar.now(Self.events([block, Self.meeting]), meetingURL: "", service: "Google Meet", at: now)
        #expect(got?.title == "Ideation" && got?.linked == true && got?.ids.count == 1)
        let phone = ConnectorCalendar.now(Self.events([block, Self.meeting]), meetingURL: "", service: "", at: now)
        #expect(phone?.title == "Focus" && phone?.linked == false)
    }

    // An invite with Google's own Meet link and a Zoom link pasted in: the call is that event
    // whichever of the two it is on, also when Zoom's address is the browser's web client.
    @Test func everyLinkOfAnInviteCounts() {
        var both = Self.meeting
        both["texts"] = ["https://meet.google.com/abc-defg-hij", "Join on Zoom: https://us02web.zoom.us/j/81234567890?pwd=x"]
        both["organizer"] = false; both["response"] = "needsAction"; both["from"] = "x@example.net"   // by its link only
        let e = Self.events([both])
        let now = Self.t0.addingTimeInterval(90)
        for (url, service) in [("https://meet.google.com/abc-defg-hij", "Google Meet"), ("https://us02web.zoom.us/j/81234567890", "Zoom (web)"),
                               ("https://app.zoom.us/wc/81234567890/join?fromPWA=1", "Zoom (web)"),
                               ("https://app.zoom.us/wc/join/81234567890", "Zoom (web)")] {
            #expect(ConnectorCalendar.now(e, meetingURL: url, service: service, at: now, teammates: [])?.title == "Ideation", "\(url)")
        }
        // A native Zoom call (no address) on an accepted invite whose first link is Meet's.
        var accepted = both; accepted["response"] = "accepted"
        #expect(ConnectorCalendar.now(Self.events([accepted]), meetingURL: "", service: "Zoom", at: now, teammates: [])?.title == "Ideation")
        // Another Zoom meeting: not this one.
        #expect(ConnectorCalendar.now(e, meetingURL: "https://app.zoom.us/wc/89999999999/join", service: "Zoom (web)", at: now, teammates: []) == nil)
        #expect(MeetingLink.zoomNumber("/wc/81234567890/join") == "81234567890")
        #expect(MeetingLink.zoomNumber("/wc/join/81234567890") == "81234567890")
        #expect(MeetingLink.zoomNumber("/j/81234567890") == "81234567890")
        #expect(MeetingLink.zoomNumber("/my/dana") == nil)
        // Not on another host.
        #expect(MeetingLink.parse("https://us02web.zoom.us/j/81234567890")?.isSameMeeting(as: "https://example.com/j/81234567890") == false)
    }

    // An event with no meeting link is a native call's only when the call is on a service meetings
    // aren't sent links for (WhatsApp, a phone call), and never once the call's address is known.
    @Test func aLunchWithNoLinkIsNotAZoomCall() {
        var lunch = Self.meeting; lunch["title"] = "Lunch with Dana"; lunch["texts"] = ["Cafe on the corner"]
        let e = Self.events([lunch])
        let now = Self.t0.addingTimeInterval(90)
        #expect(ConnectorCalendar.now(e, meetingURL: "", service: "WhatsApp", at: now)?.title == "Lunch with Dana")
        #expect(ConnectorCalendar.now(e, meetingURL: "", service: "", at: now)?.title == "Lunch with Dana")
        #expect(ConnectorCalendar.now(e, meetingURL: "", service: "Zoom", at: now) == nil)
        #expect(ConnectorCalendar.now(e, meetingURL: "", service: "Teams (web)", at: now) == nil)
        #expect(ConnectorCalendar.now(e, meetingURL: "https://meet.google.com/abc-defg-hij", service: "Google Meet", at: now) == nil)
        #expect(MeetingLink.isLinkService("Google Meet") && MeetingLink.isLinkService("Zoom (web)") && !MeetingLink.isLinkService("Slack huddle"))
    }

    @Test func briefAheadTakesBothWithoutTheSameMeetingTwice() {
        func soon(_ key: String, _ texts: [String], end: TimeInterval = 2700, start: TimeInterval = 0) -> MeetingJoin.Soon {
            MeetingJoin.Soon(key: key, end: Self.t0.addingTimeInterval(end), input: ["meetingURL": texts[0]],
                             ids: MeetingJoin.ids(start: Self.t0.addingTimeInterval(start), texts: texts))
        }
        let meet = "https://meet.google.com/abc-defg-hij"
        // The same meeting: same start and a link in common, though the Mac's event lists a Zoom link
        // first, has another query and another end.
        let mac = soon("mac", ["https://zoom.us/j/123456789", meet + "?authuser=1"], end: 3600)
        let merged = MeetingJoin.merge([mac], [soon("gcal|1", [meet]), soon("gcal|2", ["https://zoom.us/j/987654321"])])
        #expect(merged.map(\.key) == ["gcal|2", "mac"])
        // The same link at another time (a recurring room) is another meeting.
        #expect(MeetingJoin.merge([mac], [soon("gcal|3", [meet], start: 7200)]).count == 2)
        // Briefed from the connector's read already: not again from the Mac's Calendar, whose key differs.
        let done = MeetingJoin.ids(start: Self.t0, texts: [meet]).union(["gcal|1"])
        #expect(MeetingJoin.merge([mac], [soon("gcal|2", ["https://zoom.us/j/987654321"])], skipping: done).map(\.key) == ["gcal|2"])
        // The connector's own soon() gives the ids.
        let fromRead = ConnectorCalendar.soon(Self.events([Self.meeting]), ahead: 180, skipping: [], startedToo: true, at: Self.t0.addingTimeInterval(-120))
        #expect(fromRead.first?.ids == MeetingJoin.ids(start: Self.t0, texts: [meet]))
    }

    @Test func setupLineSaysTheConnectorCoversIt() {
        let l = MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: 0, links: .none, connector: true, connectorMeetings: 2)
        #expect(l.ok == true && l.detail.hasPrefix("Reads Google Calendar through your connector"))
        #expect(l.detail.contains("not while you're away"))
        // A read with no meeting with a link in it isn't shown as fine.
        let none = MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: 0, links: .none, connector: true, connectorMeetings: 0)
        #expect(none.ok == nil && none.detail.contains("through your connector"))
        #expect(MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: 0, links: .none, connector: false).ok == nil)
        // Both in use: the Mac's Calendar has meetings, and Google Calendar is another calendar.
        let both = MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: 3, links: .none, connector: true, connectorMeetings: 2)
        #expect(both.ok == true && both.detail.hasPrefix("Reads iCloud. Also reads Google Calendar through your connector."))
        #expect(!MeetingJoin.calendarsLine(accounts: ["iCloud"], meetings: 3, links: .none).detail.contains("connector"))
    }

    @Test func connectorKnownMissingOnlyFromAFreshCheck() {
        let now = Date(timeIntervalSince1970: 1_796_818_500)
        func data(_ servers: [String: Bool], checked: Double = 1_796_818_000, provider: String = "claude") -> Data {
            try! JSONSerialization.data(withJSONObject: ["checked": checked, "servers": servers, "provider": provider])
        }
        #expect(ConnectorCalendar.connectorConnected(data(["claude.ai Google Calendar": true]), now: now) == true)
        #expect(ConnectorCalendar.connectorConnected(data(["claude.ai Google Calendar": false]), now: now) == false)
        #expect(ConnectorCalendar.connectorConnected(data(["claude.ai Notion": true]), now: now) == false)   // listed, not there
        #expect(ConnectorCalendar.connectorConnected(data([:]), now: now) == nil)
        #expect(ConnectorCalendar.connectorConnected(data(["claude.ai Notion": true], checked: 1_790_000_000), now: now) == nil)   // stale
        #expect(ConnectorCalendar.connectorConnected(data(["claude.ai Google Calendar": true], provider: "openai"), now: now, provider: "claude") == nil)
        #expect(ConnectorCalendar.connectorConnected(data(["claude.ai Google Calendar": true], provider: "openai"), now: now, provider: "openai") == true)
        #expect(ConnectorCalendar.connectorConnected(data(["claude.ai Google Calendar": true]), now: now, provider: "openai") == nil)
        #expect(ConnectorCalendar.connectorConnected(data(["claude.ai Notion": true], provider: "openai"), now: now, provider: "openai") == nil)   // left out: unknown
        #expect(ConnectorCalendar.connectorConnected(nil, now: now) == nil)
    }

    @Test func notReadWhileAwayOrOnABlip() {
        #expect(ConnectorCalendar.away(idle: ConnectorCalendar.awayAfter, recording: false))
        #expect(!ConnectorCalendar.away(idle: 30, recording: false))
        #expect(!ConnectorCalendar.away(idle: 3600, recording: true))   // a long call: nobody types
        let now = Self.t0
        #expect(!ConnectorCalendar.settled(since: nil, now: now))
        #expect(!ConnectorCalendar.settled(since: now.addingTimeInterval(-120), now: now))
        #expect(ConnectorCalendar.settled(since: now.addingTimeInterval(-ConnectorCalendar.settle), now: now))
    }

    @Test func aReadKeptFromBeforeARestartCountsAsInUse() {
        #expect(ConnectorCalendar.isInUse(lastOK: nil, hasCache: true))
        #expect(!ConnectorCalendar.isInUse(lastOK: nil, hasCache: false))
        #expect(ConnectorCalendar.isInUse(lastOK: true, hasCache: false))
        #expect(!ConnectorCalendar.isInUse(lastOK: false, hasCache: true))   // reads fail now: say so
        let now = Self.t0
        #expect(ConnectorCalendar.usable(fetched: now.addingTimeInterval(-3600), now: now))
        #expect(!ConnectorCalendar.usable(fetched: now.addingTimeInterval(-ConnectorCalendar.stale), now: now))
        #expect(!ConnectorCalendar.usable(fetched: now.addingTimeInterval(3600), now: now))
    }

    @Test func readsLessOftenWhenQuietOrFailing() {
        let now = Self.t0.addingTimeInterval(-3600)
        #expect(ConnectorCalendar.wait(failures: 0, events: Self.events([Self.meeting]), now: now) == ConnectorCalendar.every)
        #expect(ConnectorCalendar.wait(failures: 0, events: [], now: now) == ConnectorCalendar.quiet)
        #expect(ConnectorCalendar.every == 15 * 60 && ConnectorCalendar.quiet == 90 * 60)
        #expect(ConnectorCalendar.wait(failures: 1, events: [], now: now) == 1800)
        #expect(ConnectorCalendar.wait(failures: 2, events: [], now: now) == 3600)
        #expect(ConnectorCalendar.wait(failures: 9, events: [], now: now) == 6 * 3600)
    }

    @Test func inviteTextKeepsTheDescriptionNotTheBareLinkAndIsClipped() {
        #expect(MeetingJoin.inviteText(["https://meet.google.com/abc-defg-hij", nil, "  Wants to talk about SSO  "])
                == "Wants to talk about SSO")
        #expect(MeetingJoin.inviteText(["Room 4", "Join: https://meet.google.com/abc-defg-hij"])
                == "Room 4\nJoin: https://meet.google.com/abc-defg-hij")
        #expect(MeetingJoin.inviteText([String(repeating: "a", count: 3000)]).count == 1500)
        #expect(MeetingJoin.inviteText([]) == "")
    }

    @Test func selectedOwnerExcludesAnotherAccountAndConnectorCache() {
        let owner = "owner@example.org"
        #expect(MeetingJoin.matchesCalendar(title: "Owner", source: "Owner@Example.org", ownerEmail: owner))
        #expect(MeetingJoin.matchesCalendar(title: owner, source: "Google", ownerEmail: owner))
        #expect(!MeetingJoin.matchesCalendar(title: "Other", source: "other@example.org", ownerEmail: owner))
        #expect(ConnectorCalendar.accountMatches("OWNER@example.org", expected: owner))
        #expect(!ConnectorCalendar.accountMatches("other@example.org", expected: owner))
        #expect(!ConnectorCalendar.accountMatches("", expected: owner))
        #expect(!MeetingJoin.matchesCalendar(title: "Other", source: "other@example.org", ownerEmail: ""))
        #expect(!ConnectorCalendar.accountMatches("other@example.org", expected: ""))
    }
}
