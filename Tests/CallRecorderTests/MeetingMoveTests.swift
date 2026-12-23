import Testing
import Foundation
@testable import CallRecorder

/// The owner leaves one call and joins another at once: two calls, not one long recording.
@Suite struct MeetingMoveTests {
    let a = "https://meet.google.com/abc-defg-hij?authuser=0", b = "https://meet.google.com/xyz-abcd-efg"
    let chrome = "com.google.Chrome", zoom = "us.zoom.xos"

    func tabs(_ open: [String], fronts: [String]?) -> MeetingMove.Tabs {
        MeetingMove.tabs(of: CallParts.Identity.meeting(a), open: open) { fronts }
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
        #expect(MeetingMove.tabs(of: nil, open: [b]) { [b] } == .unknown)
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
        let r5 = m.check(active: false, tabs: .unknown, now: 2)
        #expect(!r5)
        let r6 = m.check(active: true, tabs: .behind, now: 4)
        #expect(!r6)
        let r7 = m.check(active: true, tabs: .behind, now: 6)
        #expect(r7)
    }

    // Still in the meeting: looking at the next one's page doesn't end it.
    @Test func lookingAtTheNextMeetingIsNotMoving() {
        var m = MeetingMove()
        for t in 0..<10 {
            let r = m.check(active: true, tabs: .behind, now: Double(t * 2))
            #expect(!r)
        }
        // A blip of the microphone long before doesn't make it so, nor one with the meeting in front.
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
        #expect(m.needsFront(now: 4))
        _ = m.check(active: true, tabs: .open, now: 4)
        #expect(m.needsFront(now: 6) && !m.needsFront(now: 20))
        let meet = DetectedCall(key: chrome, service: "Google Meet", title: "Meet - Weekly sync", ownerPID: 30, isBrowser: true)
        let w = world([(chrome, true, true)], open: [a, b], fronts: [b])
        #expect(CallDetector.status(of: meet, meetingURL: a, askFront: true, config: Config(), in: w).tabs == .behind)
        #expect(CallDetector.status(of: meet, meetingURL: a, askFront: false, config: Config(), in: w).tabs == .open)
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
