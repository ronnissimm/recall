import Testing
import Foundation
@testable import CallRecorder

/// What gets recorded by itself, what is asked about first, and what is left alone.
/// Each test builds the "world" the detector sees: audio processes, window titles, browser tabs.
@Suite struct DetectionTests {
    let config = Config()
    let whatsapp = "net.whatsapp.WhatsApp", zoom = "us.zoom.xos", chrome = "com.google.Chrome"
    let pids: [String: pid_t] = ["net.whatsapp.WhatsApp": 10, "us.zoom.xos": 20, "com.google.Chrome": 30]

    func world(_ procs: [(String, Bool, Bool)], titles: [(String, String)] = [], tabs: [String] = [],
               fronts: [String]? = nil) -> CallDetector.World {
        CallDetector.World(
            procs: procs.map { AudioProcess(pid: pids[$0.0] ?? 99, bundleID: $0.0, input: $0.1, output: $0.2) },
            titles: titles.map { (pids[$0.0] ?? 99, $0.0, $0.1) },
            appPID: { prefix, holder in
                CallDetector.ownerApp(prefix: prefix, holder: holder, apps: pids.map { (bundle: $0.key, pid: $0.value) },
                                      parent: { _ in 0 })
            },
            tabs: { $0 == 30 ? tabs : [] },
            frontTabs: { $0 == 30 ? fronts : nil })
    }

    @Test func zoomHoldingTheMicIsRecorded() {
        let c = CallDetector.calls(config: config, in: world([(zoom, true, true)]))
        #expect(c.map(\.service) == ["Zoom"])
        #expect(c.first?.ask == false)
    }

    @Test func whatsappCallIsAskedAbout() {
        let c = CallDetector.calls(config: config, in: world([(whatsapp, true, true)]))
        #expect(c.count == 1)
        #expect(c.first?.ask == true)
    }

    /// Settings → Recording → What gets recorded (appModes), by the app's name.
    func modes(_ m: [String: String]) -> Config { var c = Config(); c.appModes = m; return c.withAppModes() }

    @Test func appModesMoveAppsBetweenLists() {
        let c = modes(["Zoom": "off", "FaceTime": "record", "WhatsApp": "off", "Webex": "ask", "Nope": "record", "Discord": "bogus"])
        #expect(c.ignoredApps["us.zoom"] == "Zoom" && c.callApps["us.zoom"] == nil)
        #expect(c.callApps["com.apple.FaceTime"] == "FaceTime" && c.askApps["com.apple.FaceTime"] == nil)
        #expect(c.askApps["net.whatsapp.WhatsApp"] == nil && c.askApps["com.apple.FaceTime"] == nil
                && c.ignoredApps["net.whatsapp.WhatsApp"] == "WhatsApp")
        #expect(c.askApps["com.cisco.webex"] == "Webex" && c.askApps["Cisco-Systems.Spark"] == "Webex")
        #expect(c.callApps["com.hnc.Discord"] == "Discord")   // an unknown mode changes nothing
        #expect(Config().withAppModes().callApps == Config().callApps)   // nothing named: as built in
    }

    @Test func zoomSwitchedOffOrToAskFirst() {
        #expect(CallDetector.calls(config: modes(["Zoom": "off"]), in: world([(zoom, true, true)])).isEmpty)
        let c = CallDetector.calls(config: modes(["Zoom": "ask"]), in: world([(zoom, true, true)]))
        #expect(c.count == 1 && c.first?.ask == true)
    }

    @Test func whatsappOnRecordStillIgnoresVoiceNotes() {
        let rec = modes(["WhatsApp": "record"])
        #expect(CallDetector.calls(config: rec, in: world([(whatsapp, true, false)])).isEmpty)
        let c = CallDetector.calls(config: rec, in: world([(whatsapp, true, true)]))
        #expect(c.count == 1 && c.first?.ask == false)
        #expect(CallDetector.calls(config: modes(["WhatsApp": "off"]), in: world([(whatsapp, true, true)])).isEmpty)
    }

    @Test func browserMeetingsOffOrAskFirst() {
        let w = world([(chrome, true, true)], titles: [(chrome, "Meet - abc-defg-hij")])
        #expect(CallDetector.calls(config: config, in: w).first?.ask == false)
        #expect(CallDetector.calls(config: modes([Config.browserMeetingsName: "off"]), in: w).isEmpty)
        #expect(CallDetector.calls(config: modes([Config.browserMeetingsName: "ask"]), in: w).first?.ask == true)
    }

    @Test func whatsappVoiceNoteIsNotACall() {
        #expect(CallDetector.calls(config: config, in: world([(whatsapp, true, false)])).isEmpty)
        #expect(CallDetector.calls(config: config, in: world([(whatsapp, false, true)])).isEmpty)
    }

    @Test func whatsappCallComesFirstAndAlone() {
        // Zoom is listed first by CoreAudio, and still nothing but the question is offered.
        let c = CallDetector.calls(config: config, in: world([(zoom, true, true), (whatsapp, true, true)]))
        #expect(c.count == 1)
        #expect(c.first?.key == whatsapp)
        #expect(c.first?.ask == true)
    }

    @Test func faceTimeIsAskedAbout() {
        let c = CallDetector.calls(config: config, in: world([("com.apple.FaceTime", true, false)]))   // the mic alone is a FaceTime call
        #expect(c.count == 1 && c.first?.ask == true && c.first?.service == "FaceTime")
    }

    @Test func browserNeedsAMeeting() {
        #expect(CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Inbox – Mail")])).isEmpty)
        let byTitle = CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Meet – abc-defg-hij")]))
        #expect(byTitle.first?.service == "Google Meet")
        #expect(byTitle.first?.ask == false)
        let byTab = CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Docs")],
                                                               tabs: ["https://meet.google.com/abc-defg-hij"]))
        #expect(byTab.first?.service == "Google Meet")
        // Only an open tab's address, not in front of any window: it may be a meeting that ended with
        // its tab left open, and the mic in use for something else in the browser. Asked about, never
        // recorded by itself; but not as an ask app (see staleTabHidesNoOtherCall).
        #expect(byTab.first?.staleTab == true)
        #expect(byTab.first?.ask == false)
        // The browser can't say which tabs are in front: the same.
        #expect(CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Docs")],
                                                             tabs: ["https://meet.google.com/abc-defg-hij"], fronts: nil)).first?.staleTab == true)
        // That tab is in front of its window (one the browser names in its own words): recorded by itself.
        let inFront = CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Docs")],
                                                                 tabs: ["https://docs.example.com/d/1", "https://meet.google.com/abc-defg-hij?authuser=0"],
                                                                 fronts: ["https://docs.example.com/d/1", "https://meet.google.com/abc-defg-hij?authuser=0"]))
        #expect(inFront.first?.service == "Google Meet")
        #expect(inFront.first?.staleTab == false)
        #expect(inFront.first?.ask == false)
        // In front of no window (another tab is): asked about.
        #expect(CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Docs")],
                                                             tabs: ["https://docs.example.com/d/1", "https://meet.google.com/abc-defg-hij"],
                                                             fronts: ["https://docs.example.com/d/1"])).first?.staleTab == true)
        // An older meeting tab (a launcher tab Zoom leaves behind) comes first, the live one is in
        // front: the live one is the call, recorded by itself.
        let live = "https://us02web.zoom.us/wc/456/join"
        let newer = CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Weekly sync")],
                                                                 tabs: ["https://zoom.us/j/123#success", live], fronts: [live]))
        #expect(newer.first?.title == live)
        #expect(newer.first?.staleTab == false)
    }

    // An older meeting tab left open ("You left the meeting") must never give the next call its
    // address: that address is what the call's calendar event and a rejoin are told by, and the
    // next meeting was filed as part 2 of the one before.
    @Test func aCallFoundByItsWindowTitleTakesOnlyItsOwnTabsAddress() {
        typealias Win = CallDetector.TabWindow
        let pats = config.browserMeetingURLs
        let old = "https://meet.google.com/aaa-aaaa-aaa?authuser=0", mine = "https://meet.google.com/bbb-bbbb-bbb?authuser=0"
        func win(_ name: String, _ tabs: [String], front: String?) -> Win { Win(name: name, bounds: .zero, tabs: tabs, front: front) }
        func url(_ title: String, _ wins: [Win], service: String = "Google Meet") -> String {
            CallDetector.callTabURL(title: title, service: service, patterns: pats, in: wins)
        }
        // The old tab comes first in the browser's order; the call's tab is in front of its window.
        #expect(url("Meet - Investor call", [win("Meet - Investor call", [old, mine], front: mine)]) == mine)
        // The old tab in a window of its own.
        #expect(url("Meet - Investor call", [win("Meet", [old], front: old), win("Meet - Investor call 🔊", [mine], front: mine)]) == mine)
        // The system's title with the browser's name after the tab's.
        #expect(url("Meet - Investor call - Google Chrome", [win("Meet", [old], front: old), win("Meet - Investor call", [mine], front: mine)]) == mine)
        // Can't be told: unknown, never the old tab.
        #expect(url("Meet - Investor call", [win("Meet - Investor call", [old, mine], front: nil)]) == "")   // the browser doesn't say
        #expect(url("Meet - Investor call", [win("Docs", [old, "https://docs.example.com/d/1"], front: "https://docs.example.com/d/1")]) == "")
        #expect(url("Meet - Investor call", [win("Meet - Investor call", [old, "https://example.com/meet"], front: "https://example.com/meet")]) == "")
        #expect(url("Meet - Investor call", []) == "" && url("", [win("", [old], front: old)]) == "")
        // Another service's tab in front of that window is not this call's address.
        #expect(url("Microsoft Teams meeting", [win("Microsoft Teams meeting", [old], front: old)], service: "Teams (web)") == "")
        // Two windows with that title in two meetings: unknown. In the same meeting: that one.
        #expect(url("Meet - Sync", [win("Meet - Sync", [old], front: old), win("Meet - Sync", [mine], front: mine)]) == "")
        #expect(url("Meet - Sync", [win("Meet - Sync", [mine], front: mine),
                                    win("Meet - Sync", [mine], front: "https://meet.google.com/bbb-bbbb-bbb")]) == mine)
    }

    @Test func aTabGuessedAmongSeveralMeetingTabsIsMarked() {
        let a = "https://meet.google.com/aaa-aaaa-aaa", b = "https://meet.google.com/bbb-bbbb-bbb"
        // Two meeting tabs, none in front: the first is taken (and asked about), but it is a guess.
        let guess = CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Docs")], tabs: [a, b],
                                                                 fronts: ["https://docs.example.com/d/1"])).first
        #expect(guess?.staleTab == true && guess?.tabGuessed == true)
        // Its address is not the call's: no calendar event and no earlier recording is matched by it.
        #expect(guess.map { AppController.meetingURL($0, config) } == "")
        // One of them in front: that one, no guess.
        let front = CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Docs")], tabs: [a, b], fronts: [b])).first
        #expect(front?.title == b && front?.tabGuessed == false)
        #expect(front.map { AppController.meetingURL($0, config) } == b)
        // The only meeting tab (twice, with and without what follows the address): not a guess.
        let one = CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Docs")],
                                                               tabs: [a, a + "?authuser=0"], fronts: nil)).first
        #expect(one?.staleTab == true && one?.tabGuessed == false)
    }

    // "Stop recording" holds when the app starts again during the call (an update, a crash): the
    // stopped and skipped calls are kept in a file, read back only while it is fresh.
    @Test func stoppedCallsSurviveARestart() throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let data = try #require(StoppedCalls.encode(keys: [chrome, whatsapp], skipped: [whatsapp, "gone"], at: t))
        let back = StoppedCalls.decode(data, now: t.addingTimeInterval(30))
        #expect(back.keys == [chrome, whatsapp] && back.skipped == [whatsapp])
        // The restarted app still holds the call off, and forgets it once it is over, as before.
        let call = DetectedCall(key: chrome, service: "Google Meet", title: "Meet - abc-defg-hij", ownerPID: 30, isBrowser: true)
        #expect(AppController.candidate(found: [call], suppressed: back.keys).call == nil)
        #expect(AppController.candidate(found: [], suppressed: back.keys).suppressed.isEmpty)
        // Written long ago (the Mac was off, the app was quit): another day's call isn't the stopped one.
        #expect(StoppedCalls.decode(data, now: t.addingTimeInterval(StoppedCalls.fresh + 1)).keys.isEmpty)
        #expect(StoppedCalls.decode(data, now: t.addingTimeInterval(-3600)).keys.isEmpty)
        #expect(StoppedCalls.decode(Data("[1]".utf8), now: t).keys.isEmpty && StoppedCalls.decode(Data(), now: t).keys.isEmpty)
        #expect(StoppedCalls.decode(Data(#"{"at":1800000000,"keys":[1,"","a"],"skipped":"x"}"#.utf8), now: t).keys == ["a"])
        // On disk: kept while a call is held off, gone with the last one.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        StoppedCalls.save(keys: [chrome], skipped: [], at: t, to: file)
        #expect(StoppedCalls.load(from: file, now: t.addingTimeInterval(5)).keys == [chrome])
        StoppedCalls.save(keys: [], skipped: [], at: t, to: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(StoppedCalls.load(from: file, now: t).keys.isEmpty)
    }

    // A call whose recording couldn't start (Screen Recording not allowed yet) is held off in memory
    // only: the app's next start, with the permission given, records it.
    @Test func aCallThatFailedToStartIsNotSavedAsStopped() throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(StoppedCalls.byOwner([chrome, whatsapp], failed: [chrome]) == [whatsapp])
        #expect(StoppedCalls.byOwner([chrome], failed: []) == [chrome])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        // Only a failed start: no file, so nothing is held off after the restart.
        StoppedCalls.save(keys: StoppedCalls.byOwner([chrome], failed: [chrome]), skipped: [], at: t, to: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // Beside a call the owner stopped: only that one is kept.
        StoppedCalls.save(keys: StoppedCalls.byOwner([chrome, whatsapp], failed: [chrome]), skipped: [], at: t, to: file)
        let back = StoppedCalls.load(from: file, now: t.addingTimeInterval(5))
        #expect(back.keys == [whatsapp])
        let call = DetectedCall(key: chrome, service: "Google Meet", title: "Meet - abc-defg-hij", ownerPID: 30, isBrowser: true)
        #expect(AppController.candidate(found: [call], suppressed: back.keys).call == call)
    }

    @Test func stoppedBrowserCallIsNotAskedForItsFrontTabs() {
        // Asking the browser walks all its windows and tabs: not for a call the owner stopped or skipped.
        var asked = false
        var w = world([(chrome, true, false)], titles: [(chrome, "Docs")], tabs: ["https://meet.google.com/abc-defg-hij"],
                      fronts: ["https://meet.google.com/abc-defg-hij"])
        let fronts = w.frontTabs
        w.frontTabs = { asked = true; return fronts($0) }
        #expect(CallDetector.calls(config: config, suppressed: [chrome], in: w).first?.staleTab == true)
        #expect(!asked)
        #expect(CallDetector.calls(config: config, in: w).first?.staleTab == false)
        #expect(asked)
    }

    @Test func frontTabIsMatchedWithoutWhatComesAfterTheAddress() {
        #expect(CallDetector.isFront("https://meet.google.com/abc-defg-hij", in: ["https://meet.google.com/abc-defg-hij?authuser=1"]))
        #expect(CallDetector.isFront("https://meet.google.com/abc-defg-hij#x", in: ["https://meet.google.com/abc-defg-hij"]))
        #expect(!CallDetector.isFront("https://meet.google.com/abc-defg-hij", in: ["https://meet.google.com/"]))
        #expect(!CallDetector.isFront("https://meet.google.com/abc-defg-hij", in: nil))
        #expect(!CallDetector.isFront("Meet – abc-defg-hij", in: ["Meet – abc-defg-hij"]))   // a title, not an address
    }

    @Test func browserPlayingSoundOnlyIsNotACall() {
        #expect(CallDetector.calls(config: config, in: world([(chrome, false, true)], titles: [(chrome, "Meet – abc-defg-hij")])).isEmpty)
    }

    @Test func meetingBesideWhatsAppWebIsAskedAbout() {
        let c = CallDetector.calls(config: config, in: world([(chrome, true, false)], titles: [(chrome, "Docs")],
                                                           tabs: ["https://meet.google.com/abc-defg-hij", "https://web.whatsapp.com/"]))
        #expect(c.first?.ask == true)
        #expect(c.first?.staleTab == true)
        // WhatsApp Web alone, with the mic in use: nothing to record.
        #expect(CallDetector.calls(config: config, in: world([(chrome, true, false)], tabs: ["https://web.whatsapp.com/"])).isEmpty)
    }

    // MARK: while recording

    func call(_ key: String, ask: Bool = false, browser: Bool = false, staleTab: Bool = false) -> DetectedCall {
        DetectedCall(key: key, service: key, title: "", ownerPID: pids[key] ?? 0, isBrowser: browser, ask: ask, staleTab: staleTab)
    }

    @Test func zoomStaysActiveOnCallAudioAlone() {
        let st = CallDetector.status(of: call(zoom), config: config, in: world([(zoom, false, true)]))
        #expect(st.active)
        #expect(!st.shortGrace)
        #expect(st.interruptedBy == nil)
    }

    @Test func askedCallNeedsTheMicAndEndsQuickly() {
        // WhatsApp playing a voice message after the call is not the call going on.
        let st = CallDetector.status(of: call(whatsapp, ask: true), config: config, in: world([(whatsapp, false, true)]))
        #expect(!st.active)
        #expect(st.shortGrace)
        #expect(CallDetector.status(of: call(whatsapp, ask: true), config: config, in: world([(whatsapp, true, true)])).active)
    }

    @Test func whatsappCallInterruptsAnotherRecording() {
        let st = CallDetector.status(of: call(zoom), config: config, in: world([(zoom, true, true), (whatsapp, true, true)]))
        #expect(st.interruptedBy == "WhatsApp")
        // Its own recording is not interrupted by itself.
        #expect(CallDetector.status(of: call(whatsapp, ask: true), config: config, in: world([(whatsapp, true, true)])).interruptedBy == nil)
        // A voice note does not interrupt.
        #expect(CallDetector.status(of: call(zoom), config: config, in: world([(zoom, true, true), (whatsapp, true, false)])).interruptedBy == nil)
    }

    @Test func browserRecordingEndsQuicklyOnceWhatsAppWebIsOpen() {
        let st = CallDetector.status(of: call(chrome, browser: true), config: config,
                                     in: world([(chrome, true, false)], tabs: ["https://web.whatsapp.com/"]))
        #expect(st.active)
        #expect(st.shortGrace)
        #expect(!CallDetector.status(of: call(chrome, browser: true), config: config, in: world([(chrome, false, true)])).active)
    }

    @Test func agreedStaleTabCallGetsTheUsualWait() {
        // Once the owner chose Record, a meeting found by its tab's address is a meeting: the long wait.
        let st = CallDetector.status(of: call(chrome, browser: true, staleTab: true), config: config,
                                     in: world([(chrome, false, false)], tabs: ["https://meet.google.com/abc-defg-hij"]))
        #expect(!st.active)
        #expect(!st.shortGrace)
    }

    // MARK: after Stop or Skip

    @Test func staleTabHidesNoOtherCall() {
        // A left-over Meet tab and the browser holding the mic; a Zoom call starts: Zoom is the call.
        let z = call(zoom), meet = call(chrome, browser: true, staleTab: true)
        #expect(AppController.candidate(found: [z, meet], suppressed: []).call == z)
        // Also once the owner chose Skip for the browser.
        #expect(AppController.candidate(found: [z, meet], suppressed: [chrome]).call == z)
        // Two browsers come in no set order: the other one is the call, also when listed second.
        let edge = call("com.microsoft.edgemac", browser: true)
        #expect(AppController.candidate(found: [meet, edge], suppressed: []).call == edge)
        // Only the left-over tab: it is still the one to ask about.
        #expect(AppController.candidate(found: [meet], suppressed: []).call == meet)
        // Detection lists the native app first.
        let found = CallDetector.calls(config: config, in: world([(chrome, true, false), (zoom, true, true)], titles: [(chrome, "Docs")],
                                                                 tabs: ["https://meet.google.com/abc-defg-hij"]))
        #expect(found.map(\.service) == ["Zoom", "Google Meet"])
        #expect(found.last?.staleTab == true)
    }

    @Test func stoppedCallStaysStoppedUntilItEnds() {
        let z = call(zoom), meet = call(chrome, browser: true)
        #expect(AppController.candidate(found: [z], suppressed: [zoom]).call == nil)
        #expect(AppController.candidate(found: [z], suppressed: [zoom]).suppressed == [zoom])
        // Another call beside it is still picked up.
        #expect(AppController.candidate(found: [z, meet], suppressed: [zoom]).call == meet)
        // Once it is over it is forgotten, and the next one counts again.
        #expect(AppController.candidate(found: [], suppressed: [zoom]).suppressed.isEmpty)
        #expect(AppController.candidate(found: [meet], suppressed: [zoom]).call == meet)
    }

    @Test func stoppedCallStaysStoppedWhileAWhatsAppCallHidesIt() {
        // Zoom stopped by hand, still on; a WhatsApp call starts, so detection shows only WhatsApp.
        let z = call(zoom), w = call(whatsapp, ask: true)
        let during = AppController.candidate(found: [w], suppressed: [zoom])
        #expect(during.call == w)
        #expect(during.suppressed == [zoom])
        // WhatsApp ends, Zoom is still on: still stopped.
        #expect(AppController.candidate(found: [z], suppressed: during.suppressed).call == nil)
    }

    @Test func skippedWhatsAppCallBlocksEverythingUntilItEnds() {
        let w = call(whatsapp, ask: true)
        let pick = AppController.candidate(found: [w], suppressed: [whatsapp])
        #expect(pick.call == nil)
        #expect(pick.suppressed == [whatsapp])
    }

    @Test func skippingAWhatsAppCallKeepsAnEarlierStopInForce() {
        // Zoom stopped by hand; a WhatsApp call starts and is skipped; WhatsApp ends, Zoom goes on.
        let z = call(zoom), w = call(whatsapp, ask: true)
        var s = AppController.candidate(found: [w], suppressed: [zoom]).suppressed
        s.insert(whatsapp)   // Skip
        s = AppController.candidate(found: [w], suppressed: s).suppressed
        #expect(AppController.candidate(found: [z], suppressed: s).call == nil)
        #expect(AppController.candidate(found: [z], suppressed: s).suppressed == [zoom])
    }

    // MARK: the "Record this WhatsApp call?" question

    @Test func aMomentaryGapDoesNotTakeTheQuestionAway() {
        // Ringing turns into talking, or the mic is muted for a moment: one or two checks miss it.
        var st = AppController.askStep(seen: false, missed: 0, waited: 5, popupUp: true, timeout: 60)
        #expect(st == .keep(missed: 1))
        st = AppController.askStep(seen: false, missed: 1, waited: 7, popupUp: true, timeout: 60)
        #expect(st == .keep(missed: 2))
        // Back again: the count starts over.
        #expect(AppController.askStep(seen: true, missed: 2, waited: 9, popupUp: true, timeout: 60) == .keep(missed: 0))
    }

    @Test func theQuestionEndsWhenTheCallIsReallyOver() {
        #expect(AppController.askStep(seen: false, missed: AppController.askMissesToEnd - 1, waited: 20,
                                      popupUp: true, timeout: 60) == .over)
        // Also after the popup closed: the question in the menu goes with the call.
        #expect(AppController.askStep(seen: false, missed: AppController.askMissesToEnd - 1, waited: 600,
                                      popupUp: false, timeout: 60) == .over)
    }

    @Test func aSkippedCallStaysSkippedThroughAMomentaryGap() {
        let w = call(whatsapp, ask: true), n = AppController.askMissesToEnd
        var pick = AppController.candidate(found: [], suppressed: [whatsapp], misses: n)
        #expect(pick.suppressed == [whatsapp])
        // Back after the blink: still skipped, not asked again.
        pick = AppController.candidate(found: [w], suppressed: pick.suppressed, gone: pick.gone, misses: n)
        #expect(pick.call == nil)
        #expect(pick.gone.isEmpty)
        // Really over: forgotten after enough checks in a row.
        var s = pick.suppressed, g = pick.gone
        for _ in 0..<n { let p = AppController.candidate(found: [], suppressed: s, gone: g, misses: n); s = p.suppressed; g = p.gone }
        #expect(s.isEmpty)
    }

    @Test func aCallDialledAgainAfterSkipIsAskedAbout() {
        let w = call(whatsapp, ask: true), n = AppController.askMissesToEnd
        // One miss: still the skipped call. Two: over, so the redial is a new call.
        var pick = AppController.candidate(found: [], suppressed: [whatsapp], misses: n, skipped: [whatsapp])
        #expect(pick.suppressed == [whatsapp])
        pick = AppController.candidate(found: [], suppressed: pick.suppressed, gone: pick.gone, misses: n, skipped: [whatsapp])
        #expect(pick.suppressed.isEmpty)
        #expect(AppController.candidate(found: [w], suppressed: pick.suppressed, gone: pick.gone, misses: n, skipped: [whatsapp]).call == w)
        // A call the owner stopped (not skipped) keeps the longer wait.
        pick = AppController.candidate(found: [], suppressed: [zoom], misses: n, skipped: [whatsapp])
        pick = AppController.candidate(found: [], suppressed: pick.suppressed, gone: pick.gone, misses: n, skipped: [whatsapp])
        #expect(pick.suppressed == [zoom])
    }

    @Test func noAnswerClosesThePopupButKeepsTheQuestion() {
        #expect(AppController.askStep(seen: true, missed: 0, waited: 61, popupUp: true, timeout: 60) == .closePopup)
        // Once closed it stays closed, and the call can still be recorded from the menu.
        #expect(AppController.askStep(seen: true, missed: 0, waited: 300, popupUp: false, timeout: 60) == .keep(missed: 0))
        #expect(AppController.askStep(seen: true, missed: 0, waited: 30, popupUp: true, timeout: 60) == .keep(missed: 0))
    }

    // MARK: asked-about calls held from their start (recordAskedCallsFromStart)

    @Test func askedCallsAreHeldOnlyWhenTheSwitchIsOn() {
        let w = call(whatsapp, ask: true)
        #expect(!Config().recordAskedCallsFromStart)   // off unless the owner turns it on
        #expect(AppController.callToHold(on: false, paused: false, asking: w, askHolds: true, pending: w, counting: true) == nil)
        #expect(AppController.callToHold(on: true, paused: false, asking: w, askHolds: true, pending: w, counting: false) == w)
        // From when it is first noticed, before the question (counted ~16 s), so Record covers its start.
        #expect(AppController.callToHold(on: true, paused: false, asking: nil, askHolds: false, pending: w, counting: true) == w)
        // A meeting tab that may be left over is asked about too.
        let tab = call(chrome, browser: true, staleTab: true)
        #expect(AppController.callToHold(on: true, paused: false, asking: nil, askHolds: false, pending: tab, counting: true) == tab)
        // Paused: nothing.
        #expect(AppController.callToHold(on: true, paused: true, asking: w, askHolds: true, pending: w, counting: true) == nil)
    }

    @Test func callsRecordedWithoutAskingOrAlreadyAnsweredAreNotHeld() {
        // Zoom records by itself: nothing to hold.
        #expect(AppController.callToHold(on: true, paused: false, asking: nil, askHolds: false, pending: call(zoom), counting: true) == nil)
        // Skipped or over: the question is gone and the call was counted already, so it isn't held again.
        #expect(AppController.callToHold(on: true, paused: false, asking: nil, askHolds: false, pending: call(whatsapp, ask: true), counting: false) == nil)
        #expect(AppController.callToHold(on: true, paused: false, asking: nil, askHolds: false, pending: nil, counting: false) == nil)
    }

    @Test func noAnswerThrowsTheHeldSoundAway() {
        let w = call(whatsapp, ask: true)
        // The popup closed unanswered (askHolds false): the question stays in the menu, the sound goes,
        // also through the pending call it still is, and nothing else is held while it is up.
        #expect(AppController.callToHold(on: true, paused: false, asking: w, askHolds: false, pending: w, counting: true) == nil)
        #expect(AppController.callToHold(on: true, paused: false, asking: w, askHolds: false,
                                         pending: call(chrome, browser: true, staleTab: true), counting: true) == nil)
    }

    @Test func theQuestionSaysWhatIsHeld() {
        let off = AppController.askDetail("Why.", holding: false), on = AppController.askDetail("Why.", holding: true)
        #expect(off.contains("Nothing is recorded unless you choose Record."))
        // Held: no longer "nothing is recorded"; says it is in memory, added on Record and thrown away on Skip.
        #expect(!on.contains("Nothing is recorded"))
        #expect(on.contains("Nothing is saved unless you choose Record"))
        #expect(on.contains("kept in memory") && on.contains("thrown away if you skip or don't answer"))
    }

    // Several running apps share a browser's prefix: a Chrome web app opened before Chrome, Chrome
    // Canary. The call's app is the one the mic's process belongs to, else Chrome itself.
    @Test func theCallsAppIsNotJustTheFirstWithItsPrefix() {
        let apps: [(bundle: String, pid: pid_t)] = [("com.google.Chrome.app.abcdef", 40), ("com.google.Chrome.canary", 41),
                                                    ("com.google.Chrome", 30)]
        // The mic is held by a Chrome helper (pid 77) that Chrome (30) or Canary (41) started.
        #expect(CallDetector.ownerApp(prefix: chrome, holder: 77, apps: apps, parent: { $0 == 77 ? 30 : 1 }) == 30)
        #expect(CallDetector.ownerApp(prefix: chrome, holder: 77, apps: apps, parent: { $0 == 77 ? 41 : 1 }) == 41)
        // Not known (a helper started by launchd): the app whose id is the prefix itself.
        #expect(CallDetector.ownerApp(prefix: chrome, holder: 77, apps: apps, parent: { _ in 1 }) == 30)
        #expect(CallDetector.ownerApp(prefix: chrome, holder: 0, apps: apps, parent: { _ in 0 }) == 30)
        // No exact one: the shortest id.
        #expect(CallDetector.ownerApp(prefix: "com.microsoft.teams", holder: 0,
                                      apps: [("com.microsoft.teams2.helper", 5), ("com.microsoft.teams2", 6)], parent: { _ in 0 }) == 6)
        #expect(CallDetector.ownerApp(prefix: zoom, holder: 0, apps: apps, parent: { _ in 0 }) == 0)
        // A loop in the parents can't hang it.
        #expect(CallDetector.ownerApp(prefix: chrome, holder: 77, apps: apps, parent: { _ in 77 }) == 30)
    }

    // A tab's address goes into an AppleScript string: it must not be able to end it.
    @Test func textInAScriptStaysText() {
        #expect(CallDetector.scriptText("https://meet.google.com/abc-defg-hij") == "https://meet.google.com/abc-defg-hij")
        #expect(CallDetector.scriptText("a\"b") == "a\\\"b")
        #expect(CallDetector.scriptText("a\\") == "a\\\\")                       // a backslash can't eat the closing quote
        #expect(CallDetector.scriptText("a\\\" & (do shell script \"x\") & \"") == "a\\\\\\\" & (do shell script \\\"x\\\") & \\\"")
        #expect(CallDetector.scriptText("a\nb\rc") == "abc")
    }
}
