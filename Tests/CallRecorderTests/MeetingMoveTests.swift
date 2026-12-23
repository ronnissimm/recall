import Testing
import Foundation
@testable import CallRecorder

/// The owner leaves one call and joins another at once: two calls, not one long recording.
@Suite struct MeetingMoveTests {
    let a = "https://meet.google.com/abc-defg-hij?authuser=0", b = "https://meet.google.com/xyz-abcd-efg"
    let chrome = "com.google.Chrome", zoom = "us.zoom.xos"

    func tabs(_ open: [String], fronts: [String]?) -> MeetingMove.Tabs {
        MeetingMove.tabs(of: ["meet:abc-defg-hij"], open: open) { fronts }
    }

    @Test func whatTheTabsSay() {
        #expect(tabs([a], fronts: [a]) == .open)
        #expect(tabs([a, b], fronts: [a]) == .open)
        #expect(tabs([a, b], fronts: ["https://docs.google.com/x"]) == .open)
        #expect(tabs([a, b], fronts: nil) == .open)          // the browser doesn't say what is in front
        #expect(tabs([a, b], fronts: [a, b]) == .open)       // two windows
        #expect(tabs([a, b], fronts: [b]) == .behind)
        #expect(tabs([b], fronts: [b]) == .gone)
        #expect(tabs([], fronts: nil) == .unknown)           // no answer: never "gone"
        #expect(tabs(["https://docs.google.com/x"], fronts: nil) == .unknown)
        #expect(MeetingMove.tabs(of: [], open: [b]) { [b] } == .unknown)
    }

    // The same tab went on to the next meeting: the microphone may never look free.
    @Test func theMeetingsTabGoneForAnother() {
        var m = MeetingMove()
        let r1 = m.check(active: true, tabs: .open, now: 0)
        #expect(!r1)
        let r2 = m.check(active: true, tabs: .gone, now: 2)
        #expect(!r2)
        #expect(m.count == 1)
        let r3 = m.check(active: true, tabs: .gone, now: 4)
        #expect(r3)
        // Never seen yet: the list of tabs is from before this meeting's was opened.
        var early = MeetingMove()
        for t in 0..<5 {
            let r = early.check(active: true, tabs: .gone, now: Double(t))
            #expect(!r)
        }
    }

    // The first meeting's tab stays ("You left the meeting"), the next one is in front.
    @Test func anotherMeetingInFrontAfterTheMicWasLetGo() {
        var m = MeetingMove()
        let r4 = m.check(active: true, tabs: .open, now: 0)
        #expect(!r4)
        for t in [2.0, 4] {
            let r5 = m.check(active: false, tabs: .unknown, now: t)
            #expect(!r5)
        }
        #expect(!m.unsure(now: 4))
        // Its page comes to the front a little after its sound: from the start the sound may be its own.
        let r6 = m.check(active: true, tabs: .open, now: 6)
        #expect(!r6 && m.unsure(now: 6))
        let r7 = m.check(active: true, tabs: .behind, now: 12)
        #expect(!r7)
        let r12 = m.check(active: true, tabs: .behind, now: 14)
        #expect(r12)
        #expect(m.end(now: 14) == 0)   // all of it since the mic was let go is the other call's
    }

    // One quiet check is a blip (AirPods), also with the next meeting's page in front.
    @Test func aBlipIsNotMoving() {
        var m = MeetingMove()
        _ = m.check(active: true, tabs: .open, now: 0)
        _ = m.check(active: false, tabs: .unknown, now: 2)
        for t in [4.0, 6, 8] {
            let r = m.check(active: true, tabs: .behind, now: t)
            #expect(!r && !m.unsure(now: t))
        }
        // With no quiet before, the call ends at the last check that found it.
        _ = m.check(active: true, tabs: .gone, now: 10)
        let r = m.check(active: true, tabs: .gone, now: 12)
        #expect(r && m.end(now: 12) == 8)
    }

    // A real drop of this call a while before the move doesn't take what was said since off it.
    @Test func theCutGoesBackOnlyToTheMove() {
        var m = MeetingMove()
        _ = m.check(active: true, tabs: .open, now: 0)
        for t in [2.0, 4] { _ = m.check(active: false, tabs: .unknown, now: t) }
        for t in stride(from: 6.0, through: 40, by: 2) { _ = m.check(active: true, tabs: .open, now: t) }
        _ = m.check(active: true, tabs: .gone, now: 42)
        let r = m.check(active: true, tabs: .gone, now: 44)
        #expect(r && m.end(now: 44) == 40)
    }

    @Test func whichMeetingTheOwnerWentTo() {
        let own: Set<String> = ["meet:abc-defg-hij"], c = "https://meet.google.com/ccc-cccc-ccc"
        #expect(MeetingMove.other(than: own, open: [a, b], fronts: [b]) == b)
        #expect(MeetingMove.other(than: own, open: [a, b, c], fronts: [c]) == c)
        #expect(MeetingMove.other(than: own, open: [b], fronts: nil) == b)
        #expect(MeetingMove.other(than: own, open: [b, c], fronts: nil) == nil)
        #expect(MeetingMove.other(than: own, open: [a], fronts: [a]) == nil)
        let meet = DetectedCall(key: chrome, service: "Google Meet", title: "Meet - Weekly sync", ownerPID: 30, isBrowser: true)
        let w = world([(chrome, true, true)], titles: [(chrome, "Meet - Design review 🔊")], open: [a, b, c], fronts: [b])
        #expect(CallDetector.status(of: meet, meetingURL: a, config: Config(), in: w).otherMeeting == b)
    }

    // Still in the meeting: looking at the next one's page doesn't end it.
    @Test func lookingAtTheNextMeetingIsNotMoving() {
        var m = MeetingMove()
        for t in 0..<10 {
            let r = m.check(active: true, tabs: .behind, now: Double(t * 2))
            #expect(!r)
        }
        // A blip of the microphone long before doesn't make it so, nor one with the meeting in front.
        _ = m.check(active: false, tabs: .unknown, now: 19)
        _ = m.check(active: false, tabs: .unknown, now: 20)
        let r8 = m.check(active: true, tabs: .open, now: 22)
        #expect(!r8)
        let r9 = m.check(active: true, tabs: .open, now: 60)
        #expect(!r9)
        let r10 = m.check(active: true, tabs: .behind, now: 62)
        #expect(!r10)
        let r11 = m.check(active: true, tabs: .behind, now: 64)
        #expect(!r11)
        #expect(m.count == 0)
    }

    // The browser is asked what is in front only when that can matter.
    @Test func frontIsAskedForOnlyJustAfterQuiet() {
        var m = MeetingMove()
        _ = m.check(active: true, tabs: .open, now: 0)
        #expect(!m.needsFront(now: 2))
        _ = m.check(active: false, tabs: .unknown, now: 2)
        _ = m.check(active: false, tabs: .unknown, now: 3)
        #expect(m.needsFront(now: 4))
        _ = m.check(active: true, tabs: .open, now: 4)
        #expect(m.needsFront(now: 6) && !m.needsFront(now: 20))
        let meet = DetectedCall(key: chrome, service: "Google Meet", title: "Meet - Weekly sync", ownerPID: 30, isBrowser: true)
        let w = world([(chrome, true, true)], open: [a, b], fronts: [b])
        #expect(CallDetector.status(of: meet, meetingURL: a, move: m, now: 6, config: Config(), in: w).tabs == .behind)
        #expect(CallDetector.status(of: meet, meetingURL: a, move: m, now: 20, config: Config(), in: w).tabs == .open)
    }

    // The next meeting's waiting page was opened during the first: the browser never lets go of the
    // microphone. Its tab in front playing sound says the owner is in it now.
    @Test func theNextMeetingPlayingSoundInFront() {
        let meet = DetectedCall(key: chrome, service: "Google Meet", title: "Meet - Weekly sync 🔊", ownerPID: 30, isBrowser: true)
        func tabs(_ title: String, fronts: [String]) -> MeetingMove.Tabs {
            CallDetector.status(of: meet, meetingURL: a, now: 100, config: Config(),
                                in: world([(chrome, true, true)], titles: [(chrome, title)], open: [a, b], fronts: fronts)).tabs
        }
        #expect(tabs("Meet - Design review 🔊", fronts: [b]) == .behindTalking)
        #expect(tabs("Meet - Design review", fronts: [b]) == .open)       // its waiting page: silent
        #expect(tabs("Some video 🔊", fronts: [b]) == .open)              // no meeting's window
        #expect(tabs("Meet - Weekly sync 🔊", fronts: [a]) == .open)      // the call itself
        #expect(tabs("Meet - Renamed 🔊", fronts: [a]) == .open)
        var m = MeetingMove()
        let r1 = m.check(active: true, tabs: .behindTalking, now: 0)
        let r2 = m.check(active: true, tabs: .behindTalking, now: 2)
        #expect(!r1 && r2)
    }

    // A Meet breakout room has its own code in the same tab, and is on no calendar: the same call.
    @Test func aBreakoutRoomIsTheSameCall() {
        let docs = "https://docs.google.com/x"
        func tabs(own: Set<String> = ["meet:abc-defg-hij"], open: [String], before: [String], onCalendar: Bool = false) -> MeetingMove.Tabs {
            MeetingMove.tabs(of: own, open: open, before: before, onCalendar: { _ in onCalendar }) { nil }
        }
        #expect(tabs(open: [docs, b], before: [docs, a]) == .breakout("meet:xyz-abcd-efg"))
        #expect(tabs(open: [docs, b], before: [docs, a], onCalendar: true) == .gone)   // the next meeting, in the same tab
        #expect(tabs(open: [b], before: [b, a]) == .gone)            // its tab closed, another meeting's was there
        #expect(tabs(open: [docs, b], before: []) == .gone)
        #expect(tabs(open: ["https://zoom.us/wc/1234567890/start"], before: [a]) == .gone)
        var m = MeetingMove()
        _ = m.check(active: true, tabs: .open, open: [docs, a], now: 0)
        for t in 1..<4 {
            let r = m.check(active: true, tabs: .breakout("meet:xyz-abcd-efg"), open: [docs, b], now: Double(t * 2))
            #expect(!r)
        }
        #expect(m.rooms == ["meet:xyz-abcd-efg"])
        // Known from then on, there and back.
        #expect(tabs(own: m.rooms.union(["meet:abc-defg-hij"]), open: [docs, b], before: [docs, b]) == .open)
        #expect(tabs(own: m.rooms.union(["meet:abc-defg-hij"]), open: [docs, a], before: [docs, b]) == .open)
    }

    // The Zoom app runs a new process of its own for each meeting.
    @Test func zoomsNextMeetingIsAnotherCall() {
        var m = MeetingMove()
        func at(_ t: Double, active: Bool = true, _ pid: pid_t) -> Bool { m.check(active: active, tabs: .unknown, helper: pid, now: t) }
        let same = [at(0, 0), at(2, 500), at(4, active: false, 500), at(5, active: false, 500), at(6, 500), at(8, 500)]
        #expect(same == [false, false, false, false, false, false])
        let next = [at(10, active: false, 0), at(11, active: false, 0), at(12, 0), at(14, 900), at(16, 900)]
        #expect(next == [false, false, false, false, true])
        #expect(m.end(now: 16) == 8)
        // One that comes and goes during the call (a screen share's) says nothing after a drop.
        var s = MeetingMove()
        var said: [Bool] = []
        for (t, active, pid) in [(0.0, true, 500), (2, true, 0), (4, false, 0), (6, false, 0), (8, true, 0), (10, true, 900), (12, true, 900)] as [(Double, Bool, pid_t)] {
            said.append(s.check(active: active, tabs: .unknown, helper: pid, now: t))
        }
        #expect(!said.contains(true))
        // Started again with the sound never gone: the app's own doing.
        var n = MeetingMove()
        let own = [n.check(active: true, tabs: .unknown, helper: 500, now: 0), n.check(active: true, tabs: .unknown, helper: 900, now: 2),
                   n.check(active: true, tabs: .unknown, helper: 900, now: 4)]
        #expect(own == [false, false, false])
        #expect(CallDetector.helperPID("no such process here") == 0)
    }

    func world(_ procs: [(String, Bool, Bool)], titles: [(String, String)] = [], open: [String] = [], fronts: [String]? = nil) -> CallDetector.World {
        let pids: [String: pid_t] = [chrome: 30, zoom: 10]
        return CallDetector.World(
            procs: procs.map { AudioProcess(pid: pids[$0.0] ?? 99, bundleID: $0.0, input: $0.1, output: $0.2) },
            titles: titles.map { (pids[$0.0] ?? 99, $0.0, $0.1) },
            appPID: { prefix, _ in pids.first { $0.key.hasPrefix(prefix) }?.value ?? 0 },
            tabs: { $0 == 30 ? open : [] }, frontTabs: { $0 == 30 ? fronts : nil })
    }

    @Test func statusSeesTheMove() {
        let meet = DetectedCall(key: chrome, service: "Google Meet", title: "Meet - Weekly sync", ownerPID: 30, isBrowser: true)
        let w = world([(chrome, true, true)], open: [b], fronts: [b])
        #expect(CallDetector.status(of: meet, meetingURL: a, config: Config(), in: w).tabs == .gone)
        #expect(CallDetector.status(of: meet, config: Config(), in: w).tabs == .unknown)   // address not known
    }

    @Test func statusSeesACallInAnotherApp() {
        let z = DetectedCall(key: zoom, service: "Zoom", title: "Zoom Meeting", ownerPID: 10, isBrowser: false)
        let inMeet = world([(chrome, true, true)], titles: [(chrome, "Meet - Weekly sync")])
        #expect(CallDetector.status(of: z, config: Config(), in: inMeet).otherCall)
        // Not one the owner stopped, nor the browser's mic without a meeting, nor silence.
        #expect(!CallDetector.status(of: z, suppressed: [chrome], config: Config(), in: inMeet).otherCall)
        #expect(!CallDetector.status(of: z, config: Config(), in: world([(chrome, true, true)])).otherCall)
        #expect(!CallDetector.status(of: z, config: Config(), in: world([])).otherCall)
        // Zoom itself still in its call: nothing else is looked at.
        let both = world([(zoom, true, true), (chrome, true, true)], titles: [(chrome, "Meet - Weekly sync")])
        #expect(!CallDetector.status(of: z, config: Config(), in: both).otherCall)
    }
}
