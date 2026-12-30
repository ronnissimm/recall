import Testing
import Foundation
import CoreGraphics
@testable import CallRecorder

/// A browser call is filmed by the one window that holds its meeting tab. Which window that is
/// must never be a guess: several windows can share a title ("New Tab"), and the wrong one may
/// show anything. When it can't be told for sure, nothing is filmed.
@Suite struct MeetingWindowTests {
    typealias Win = Recorder.WindowInfo
    typealias Tabs = CallDetector.TabWindow
    let a = CGRect(x: 0, y: 25, width: 1440, height: 875)
    let b = CGRect(x: 200, y: 120, width: 1200, height: 800)
    let meet = "https://meet.google.com/abc-defg-hij"
    let urlPatterns = Array(Config().browserMeetingURLs.keys)

    // The case from the live test: the meeting tab sat behind a "New Tab", and another window was
    // a "New Tab" too. The first window with that title was filmed for the whole call.
    @Test func twoWindowsWithTheSameTitleAreToldApartByTheirPlace() {
        let wins = [Win(id: 1, title: "New Tab", frame: a), Win(id: 2, title: "New Tab", frame: b)]
        #expect(Recorder.pickWindow(name: "New Tab", bounds: b, titleIsMeeting: false, among: wins) == 2)
        #expect(Recorder.pickWindow(name: "New Tab", bounds: a, titleIsMeeting: false, among: wins) == 1)
        // A point or two off (the browser rounds): still that window.
        #expect(Recorder.pickWindow(name: "New Tab", bounds: b.offsetBy(dx: 1, dy: -2), titleIsMeeting: false, among: wins) == 2)
    }

    @Test func neverAGuessBetweenWindowsThatLookTheSame() {
        let wins = [Win(id: 1, title: "New Tab", frame: a), Win(id: 2, title: "New Tab", frame: b)]
        // No place given: the title alone can't tell them apart.
        #expect(Recorder.pickWindow(name: "New Tab", bounds: nil, titleIsMeeting: false, among: wins) == nil)
        // A place where no window is (it moved since), and the title fits two.
        #expect(Recorder.pickWindow(name: "New Tab", bounds: a.offsetBy(dx: 500, dy: 300), titleIsMeeting: false, among: wins) == nil)
        // Two windows stacked exactly on each other with the same title.
        let stacked = [Win(id: 1, title: "New Tab", frame: a), Win(id: 2, title: "New Tab", frame: a)]
        #expect(Recorder.pickWindow(name: "New Tab", bounds: a, titleIsMeeting: false, among: stacked) == nil)
        // Nothing known at all (the browser didn't answer).
        #expect(Recorder.pickWindow(name: "", bounds: nil, titleIsMeeting: false, among: wins) == nil)
        #expect(Recorder.pickWindow(name: "New Tab", bounds: a, titleIsMeeting: false, among: []) == nil)
    }

    @Test func stackedWindowsAreToldApartByTitle() {
        let stacked = [Win(id: 1, title: "Inbox - Gmail", frame: a), Win(id: 2, title: "New Tab", frame: a)]
        #expect(Recorder.pickWindow(name: "New Tab", bounds: a, titleIsMeeting: false, among: stacked) == 2)
    }

    @Test func aWindowThatMovedIsFoundByItsTitleWhenOnlyOneHasIt() {
        let wins = [Win(id: 1, title: "Inbox - Gmail", frame: a), Win(id: 2, title: "Quarterly plan - Docs", frame: b)]
        #expect(Recorder.pickWindow(name: "Quarterly plan - Docs", bounds: b.offsetBy(dx: 300, dy: 40), titleIsMeeting: false, among: wins) == 2)
        // The browser gave no place: the same.
        #expect(Recorder.pickWindow(name: "Quarterly plan - Docs", bounds: .zero, titleIsMeeting: false, among: wins) == 2)
        // A title no window has: none.
        #expect(Recorder.pickWindow(name: "Something else", bounds: b.offsetBy(dx: 300, dy: 40), titleIsMeeting: false, among: wins) == nil)
    }

    // Detected by its window title (the meeting tab was in front): that title is the window.
    @Test func byAMeetingTitle() {
        let wins = [Win(id: 1, title: "Inbox - Gmail", frame: a), Win(id: 2, title: "Meet - abc-defg-hij 🔊", frame: b)]
        #expect(Recorder.pickWindow(name: "Meet - abc-defg-hij", bounds: nil, titleIsMeeting: true, among: wins) == 2)   // the sound badge came since
        // Two windows with the meeting's own title both show the meeting: the bigger one.
        let twice = [Win(id: 1, title: "Meet - abc-defg-hij", frame: a), Win(id: 2, title: "Meet - abc-defg-hij", frame: b)]
        #expect(Recorder.pickWindow(name: "Meet - abc-defg-hij", bounds: nil, titleIsMeeting: true, among: twice) == 1)
        #expect(Recorder.pickWindow(name: "Meet - abc-defg-hij", bounds: nil, titleIsMeeting: false, among: twice) == nil)
    }

    @Test func sameFrameAllowsOnlyAFewPoints() {
        #expect(Recorder.sameFrame(a, a.offsetBy(dx: 3, dy: 3)))
        #expect(!Recorder.sameFrame(a, a.offsetBy(dx: 4, dy: 0)))
        #expect(!Recorder.sameFrame(a, a.insetBy(dx: 10, dy: 0)))
    }

    // Which window holds the meeting tab, from what the browser says about its windows.
    @Test func theWindowThatHoldsTheMeetingTab() {
        let wins = [
            Tabs(name: "New Tab", bounds: a, tabs: ["chrome://newtab/"], front: "chrome://newtab/"),
            Tabs(name: "New Tab", bounds: b, tabs: ["chrome://newtab/", meet + "?authuser=0"], front: "chrome://newtab/"),
        ]
        let found = CallDetector.meetingTab(url: meet, urlPatterns: urlPatterns, in: wins)
        #expect(found == CallDetector.MeetingTab(name: "New Tab", bounds: b, front: false))   // behind another tab
        var inFront = wins
        inFront[1].front = meet + "?authuser=0"
        inFront[1].name = "Meet - abc-defg-hij"
        #expect(CallDetector.meetingTab(url: meet + "?pli=1", urlPatterns: urlPatterns, in: inFront)?.front == true)
        // A browser that doesn't say which tab is in front: not known.
        var silent = wins
        silent[0].front = nil; silent[1].front = nil
        let unknown = CallDetector.meetingTab(url: meet, urlPatterns: urlPatterns, in: silent)
        #expect(unknown?.bounds == b && unknown?.front == nil)
    }

    @Test func noWindowOrSeveralIsNotAnAnswer() {
        let other = Tabs(name: "Inbox", bounds: a, tabs: ["https://mail.google.com/"], front: "https://mail.google.com/")
        #expect(CallDetector.meetingTab(url: meet, urlPatterns: urlPatterns, in: [other]) == nil)
        #expect(CallDetector.meetingTab(url: meet, urlPatterns: urlPatterns, in: []) == nil)
        #expect(CallDetector.meetingTab(url: "Meet - abc-defg-hij", urlPatterns: urlPatterns, in: [other]) == nil)   // not an address
        // The same meeting open in two windows: the one where it is in front, if only one.
        let one = Tabs(name: "Meet", bounds: a, tabs: [meet], front: meet)
        let two = Tabs(name: "Docs", bounds: b, tabs: ["https://docs.google.com/", meet], front: "https://docs.google.com/")
        #expect(CallDetector.meetingTab(url: meet, urlPatterns: urlPatterns, in: [two, one])?.bounds == a)
        var both = two
        both.front = meet
        #expect(CallDetector.meetingTab(url: meet, urlPatterns: urlPatterns, in: [one, both]) == nil)
        var neither = one
        neither.front = "chrome://newtab/"
        #expect(CallDetector.meetingTab(url: meet, urlPatterns: urlPatterns, in: [neither, two]) == nil)
    }

    // The tab went on to another address of the same service: the one tab that is a meeting's.
    @Test func aTabThatMovedOnIsFoundByItsService() {
        let zoom = "https://app.zoom.us/wc/123456789/start"
        let now = Tabs(name: "Zoom", bounds: b, tabs: ["https://app.zoom.us/wc/123456789/join"], front: "https://app.zoom.us/wc/123456789/join")
        let other = Tabs(name: "Inbox", bounds: a, tabs: ["https://mail.google.com/"], front: "https://mail.google.com/")
        #expect(CallDetector.meetingTab(url: zoom, urlPatterns: urlPatterns, in: [other, now]) == CallDetector.MeetingTab(name: "Zoom", bounds: b, front: true))
        // Two such tabs: can't tell which one is the call.
        let second = Tabs(name: "Zoom", bounds: a, tabs: ["https://app.zoom.us/wc/987654321/join"], front: nil)
        #expect(CallDetector.meetingTab(url: zoom, urlPatterns: urlPatterns, in: [second, now]) == nil)
        // Another service's meeting isn't this call.
        let meetOnly = Tabs(name: "Meet", bounds: a, tabs: [meet], front: meet)
        #expect(CallDetector.meetingTab(url: zoom, urlPatterns: urlPatterns, in: [meetOnly]) == nil)
    }
}

/// Titles, notices and the heard text: what is shown and filed in place of raw addresses and labels.
@Suite struct CallTextTests {
    @Test func aTitleIsNeverABareAddressNorAMeetingCode() {
        #expect(CallTitle.plain(service: "Google Meet", title: "https://meet.google.com/abc-defg-hij") == "Google Meet call")
        #expect(CallTitle.plain(service: "Google Meet", title: "https://meet.google.com/abc-defg-hij?authuser=0") == "Google Meet call")
        #expect(CallTitle.plain(service: "Google Meet", title: "Meet - abc-defg-hij") == "Google Meet call")
        #expect(CallTitle.plain(service: "Zoom (web)", title: "https://app.zoom.us/wc/123456789/join") == "Zoom call")
        #expect(CallTitle.plain(service: "Zoom", title: "Zoom Meeting ID: 123 4567 8901") == "Zoom call")
        #expect(CallTitle.plain(service: "Teams (web)", title: "https://teams.microsoft.com/l/meetup-join/x") == "Teams call")
        #expect(CallTitle.plain(service: "Whereby", title: "https://whereby.com/some-room") == "Whereby call")
        #expect(CallTitle.plain(service: "Slack huddle", title: "") == "Slack huddle")
    }

    @Test func theCalendarEventTitleWins() {
        #expect(CallTitle.plain(service: "Google Meet", title: "https://meet.google.com/abc-defg-hij", event: "Weekly sync") == "Weekly sync")
        #expect(CallTitle.plain(service: "Zoom", title: "Zoom Meeting", event: " Kickoff ") == "Kickoff")
        // An event title that is only a link says nothing.
        #expect(CallTitle.plain(service: "Google Meet", title: "Meet - Pricing review", event: "https://meet.google.com/abc-defg-hij") == "Pricing review")
    }

    @Test func aWindowTitleKeepsWhatItSaysAboutTheCall() {
        #expect(CallTitle.plain(service: "Google Meet", title: "Meet - Weekly sync") == "Weekly sync")
        #expect(CallTitle.plain(service: "Microsoft Teams", title: "Dana Levi | Microsoft Teams") == "Dana Levi")
        #expect(CallTitle.plain(service: "WhatsApp", title: "Dana Levi") == "Dana Levi")
        #expect(CallTitle.plain(service: "Zoom", title: "Q4-2026 planning - Zoom") == "Q4-2026 planning")
        #expect(CallTitle.plain(service: "Zoom", title: "Zoom Meeting") == "Zoom call")
        #expect(CallTitle.clean("Sync - https://meet.google.com/abc-defg-hij") == "Sync")
        #expect(CallTitle.clean("Call www.example.com/x with the team") == "Call with the team")
    }

    @Test func withoutATitleTheCallIsNamedAfterItsPeople() {
        #expect(CallTitle.plain(service: "Google Meet", title: "Meet - abc-defg-hij", people: ["Dana Levi"]) == "Call with Dana Levi")
        #expect(CallTitle.plain(service: "Zoom", title: "Zoom Meeting", people: ["Dana Levi", "Tom Cohen"]) == "Call with Dana Levi and Tom Cohen")
        #expect(CallTitle.plain(service: "Zoom", title: "", people: ["A B", "C D", "a b", "E F", "G H"]) == "Call with A B, C D and 2 others")
        #expect(CallTitle.plain(service: "WhatsApp", title: "+972 50 123 4567", people: ["+972 50 123 4567"]) == "Call with +972 50 123 4567")
        #expect(CallTitle.plain(service: "Zoom", title: "", people: ["", "x@y.com"]) == "Zoom call")
    }

    @Test func browserAdditionsSayNothing() {
        let t = "Meet - abc-defg-hij - Camera and microphone recording - Google Chrome - Alex (Work)"
        #expect(CallTitle.plain(service: "Google Meet", title: t) == "Google Meet call")
        #expect(CallTitle.plain(service: "Google Meet", title: "Weekly sync - Audio playing - Google Chrome") == "Weekly sync")
    }

    @Test func ordinaryWordsNumbersAndDatesStay() {
        #expect(CallTitle.meaningful("Planning 2026-12-09 10:00", service: "Zoom") == "Planning 2026-12-09 10:00")
        #expect(CallTitle.meaningful("Standup 09.12.2026 14:30", service: "Zoom") == "Standup 09.12.2026 14:30")
        #expect(CallTitle.meaningful("The two-year-old plan", service: "Zoom") == "The two-year-old plan")
        #expect(CallTitle.meaningful("Q4_2026_planning", service: "Zoom") == "Q4_2026_planning")
        #expect(CallTitle.meaningful("Room 3f2a9c1e-7b4d-4e8a-9f1c-2d3e4f5a6b7c", service: "Zoom") == "Room")
        #expect(CallTitle.plain(service: "Zoom", title: "Zoom Meeting ID: 123 456 78") == "Zoom call")
        #expect(CallTitle.meaningful("Planning 2026-12-09 3pm", service: "Zoom") == "Planning 2026-12-09 3pm")
        #expect(CallTitle.meaningful("Meeting code review", service: "Zoom") == "Meeting code review")
        #expect(CallTitle.plain(service: "Zoom", title: "", event: "1:1") == "1:1")
        #expect(CallTitle.plain(service: "Zoom", title: "", event: "Order 1234567890 review") == "Order 1234567890 review")
        #expect(CallTitle.plain(service: "Google Meet", title: "", event: "Arc - design review") == "Arc - design review")
    }

    @Test func anOlderMetaTitleIsTidied() {
        #expect(CallTitle.fromMeta(["app": "Google Meet", "title": "Google Meet (abc-defg-hij)"]) == "Google Meet call")
        #expect(CallTitle.fromMeta(["app": "Google Meet", "title": "Google Meet (abc-defg-hij)",
                                    "invitees": [["name": "Dana Levi", "email": "d@x.com"]]]) == "Call with Dana Levi")
        #expect(CallTitle.fromMeta(["app": "WhatsApp", "title": "Dana Levi"]) == "Dana Levi")
        #expect(CallTitle.fromMeta(["app": "Teams (web)", "title": "Teams meeting"]) == "Teams call")
        // A name this version wrote is kept as it is (re-tidying it must not cut the number off).
        let named = CallTitle.plain(service: "WhatsApp", title: "+972 50 123 4567", people: ["+972 50 123 4567"])
        #expect(CallTitle.fromMeta(["app": "WhatsApp", "title": named, "windowTitle": "+972 50 123 4567"]) == named)
        #expect(CallTitle.fromMeta(["app": "Google Meet", "title": "Arc - design review", "windowTitle": "Meet - abc-defg-hij"]) == "Arc - design review")
        #expect(CallTitle.fromMeta(["app": "Manual recording", "title": ""]) == "")
        // A recording started by hand, with nothing known.
        #expect(CallTitle.plain(service: "", title: "") == "")
    }

    @Test func theHeardTextHasNoSpeakerLabels() {
        #expect(AppController.plainHeard("Them: the rates for contractors, Them: and whether that changes", owner: "Dana")
                == "the rates for contractors, and whether that changes")
        #expect(AppController.plainHeard("Dana: so what about it? Them: it depends.", owner: "Dana") == "so what about it? it depends.")
        #expect(AppController.plainHeard("Ask them: is it ready", owner: "") == "Ask them: is it ready")
        #expect(AppController.plainHeard("", owner: "Dana") == "")
    }

    @Test func theSettingsAloneSayWhichPlacesAreSet() {
        // A folder-only setup is never told "filing to Notion".
        var c = Config()
        c.destinations = ["vault": Destination(type: "folder")]
        let folder = RoutingSummary.fallback(c)
        #expect(!folder.notion && !folder.nowhere && folder.line == "Filed to vault by your rules.")
        #expect(RoutingSummary.fallback(Config()).nowhere)
    }

    @Test func allSetSaysWhatTheNextCallDoes() {
        let team = RoutingSummary(line: "Filed to your team database.", nowhere: false, notion: true)
        #expect(RoutingSummary.allSet(autoProcess: true, paused: false, routing: team) == "All set. Your next call is recorded by itself. Filed to your team database.")
        #expect(RoutingSummary.allSet(autoProcess: false, paused: false, routing: team).contains("filing is off"))
        #expect(RoutingSummary.allSet(autoProcess: true, paused: true, routing: team).contains("paused"))
        #expect(RoutingSummary.allSet(autoProcess: true, paused: false, routing: RoutingSummary(line: "", nowhere: true, notion: false)).contains("kept on this Mac until you choose"))
    }

    @Test func theSummaryIsReadFromTheHelper() {
        let s = RoutingSummary.parse(Data(#"{"line": "Filed to your team database,\n investor calls to your private one.", "nowhere": false, "notion": true}"#.utf8))
        #expect(s?.line == "Filed to your team database,  investor calls to your private one." && s?.notion == true)
        #expect(RoutingSummary.parse(Data(#"{"line": "", "nowhere": true, "notion": false}"#.utf8))?.nowhere == true)
        #expect(RoutingSummary.parse(Data("Traceback".utf8)) == nil)
        #expect(RoutingSummary.parse(Data(#"{"line": "", "nowhere": false, "notion": false}"#.utf8)) == nil)   // says nothing
    }
}
