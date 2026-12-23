import Testing
import Foundation
@testable import CallRecorder

/// Home's Next call card, Settings' four parts, the words for transcription and What it has learned.
@Suite struct MainUITests {
    private func soon(_ key: String, start: Date, title: String = "Pricing", link: String = "https://meet.google.com/abc-defg-hij",
                      people: [[String: Any]] = [["name": "Me", "email": "me@x.com", "me": true],
                                                 ["name": "Dana Levi", "email": "dana@fund.com", "me": false]]) -> MeetingJoin.Soon {
        MeetingJoin.Soon(key: key, end: start.addingTimeInterval(1800),
                         input: ["event": title, "meetingURL": link, "attendees": people],
                         ids: ["\(start.timeIntervalSince1970) x"], start: start, linked: !link.isEmpty)
    }

    @MainActor @Test func briefContextStaysWithItsMeetingUntilABriefHasIt() throws {
        let store = BriefContext()
        let start = Date().addingTimeInterval(600)
        let meeting = soon("event", start: start), later = soon("event2", start: start.addingTimeInterval(86400))
        let card = try #require(NextCall.first([meeting]))
        func text(_ m: MeetingJoin.Soon, _ reader: String = "Claude") -> String { store.text(key: m.key, ids: m.ids, reader: reader) }
        func outdated(_ reader: String = "Claude") -> Bool { store.isOutdated(key: meeting.key, ids: meeting.ids, reader: reader) }
        // No brief started yet: nothing to write again.
        #expect(!store.save("  Renewal  ", for: card, reader: "Claude", briefStarted: false))
        #expect(text(meeting) == "Renewal" && text(later) == "")
        // The same meeting read from the other calendar; another AI than the one it was written for.
        #expect(store.text(key: "gcal|x", ids: meeting.ids, reader: "Claude") == "Renewal")
        #expect(text(meeting, "OpenAI (Codex)") == "")
        // Started with it, and still there for a second try after a failure.
        store.started(key: meeting.key, ids: meeting.ids, reader: "Claude")
        #expect(!outdated() && text(meeting) == "Renewal")
        // Changed, then taken away: each needs the brief written again, once.
        #expect(store.save("Pilot", for: card, reader: "Claude", briefStarted: true))
        store.started(key: meeting.key, ids: meeting.ids, reader: "Claude")
        #expect(!outdated())
        #expect(!store.save("Pilot ", for: card, reader: "Claude", briefStarted: true))
        #expect(store.save("", for: card, reader: "Claude", briefStarted: true))
        store.started(key: meeting.key, ids: meeting.ids, reader: "Claude")
        #expect(store.items.isEmpty && !outdated())
        // Added once a brief was started without any.
        #expect(store.save("Late news", for: card, reader: "Claude", briefStarted: true))
        // Another AI chosen since: the brief is started without it, and not over and over.
        store.started(key: meeting.key, ids: meeting.ids, reader: "OpenAI (Codex)")
        #expect(!outdated("OpenAI (Codex)"))
        // Kept a little after the start, for a brief written when the recording starts.
        store.expire(at: start)
        #expect(text(meeting) == "Late news")
        store.expire(at: start.addingTimeInterval(BriefContext.keptAfterStart))
        #expect(store.items.isEmpty)
    }

    @Test func theNextCallIsTheFirstByStartWithItsLinkAndPeople() {
        let now = Date()
        let list = [soon("late", start: now.addingTimeInterval(7200), title: "Later"),
                    soon("early", start: now.addingTimeInterval(600))]
        let n = NextCall.first(list)
        #expect(n?.key == "early" && n?.title == "Pricing")
        #expect(n?.service == "Google Meet" && n?.opening?.host == "meet.google.com")
        #expect(n?.people == ["Dana Levi"])   // never the owner
        #expect(NextCall.first([]) == nil)
    }

    @Test func aLinkFromSomewhereElseIsNotJoined() {
        let n = NextCall.first([soon("k", start: Date().addingTimeInterval(60), link: "https://evil.example/meet")])
        #expect(n?.opening == nil && n?.service == "")
    }

    @Test func whoAndWhen() {
        let names: [[String: Any]] = [["name": "", "email": "a@x.com"], ["name": "Bo"], ["name": "Cy"], ["name": "Di"], ["email": ""]]
        #expect(NextCall.names(names) == ["a@x.com", "Bo", "Cy", "Di"])
        func call(_ people: [String], start: Date = Date().addingTimeInterval(3600)) -> NextCall {
            NextCall(key: "k", title: "", start: start, end: start.addingTimeInterval(60), people: people, opening: nil, service: "", ids: [])
        }
        #expect(call(["Bo"]).who == "Bo")
        #expect(call(["Bo", "Cy"]).who == "Bo and Cy")
        #expect(call(["Bo", "Cy", "Di"]).who == "Bo, Cy and Di")
        #expect(call(["Bo", "Cy", "Di", "Ed"]).who == "Bo, Cy and 2 more")
        let now = Date()
        #expect(call([], start: now.addingTimeInterval(25 * 60 - 1)).until(now: now) == "in 25 min")
        #expect(call([], start: now.addingTimeInterval(130 * 60)).until(now: now) == "in 2 h 10 min")
        #expect(call([], start: now.addingTimeInterval(120 * 60)).until(now: now) == "in 2 h")
        #expect(call([], start: now.addingTimeInterval(-60)).until(now: now) == "")
        #expect(call([], start: now.addingTimeInterval(-60)).when(now: now).hasPrefix("Started "))
    }

    @Test func briefLines() {
        var n = NextCall(key: "k", title: "", start: Date(), end: Date(), people: [], opening: nil, service: "", ids: [])
        #expect(n.briefLine == "")
        n.brief = .later(10); #expect(n.briefLine == "Brief written 10 min before")
        n.brief = .later(0); #expect(n.briefLine == "Brief when the call starts")
        n.brief = .ready; #expect(n.briefLine == "Brief ready")
    }

    @Test func everyRowHasItsPartOfSettings() {
        func item(_ id: String, _ group: String) -> Integration {
            Integration(json: Data(#"{"id": "\#(id)", "group": "\#(group)", "name": "x", "state": "on"}"#.utf8))!
        }
        #expect(SettingsSection.of(item("ai", "Your AI")) == .ai)
        #expect(SettingsSection.of(item("webhook", "Where calls go")) == .after)
        #expect(SettingsSection.of(item("follow-up", "Around the call")) == .after)
        #expect(SettingsSection.of(item("join-card", "Around the call")) == .before)
        #expect(SettingsSection.of(item("brief-more", "x")) == .before)
        // One a later version adds: by its group.
        #expect(SettingsSection.of(item("google-docs", "Where calls go")) == .after)
        #expect(SettingsSection.of(item("crm-x", "What Claude checks about guests")) == .before)
    }

    @Test func wordsAreSplitTrimmedAndNotRepeated() {
        #expect(MainModel.vocabularyWords(" Acme, Kubernetes\nacme ;  , Dana Levi") == ["Acme", "Kubernetes", "Dana Levi"])
        #expect(MainModel.vocabularyWords(String(repeating: "x", count: 61) + ", ok") == ["ok"])
        #expect(MainModel.vocabularyWords("") == [])
    }

    @Test func learnedIsReadAndJunkIgnored() {
        let out = #"{"ownerVoice": "auto", "voices": [{"name": "Dana Levi", "from": "calls"}, {"name": "Sam", "from": "teammate"}, {"name": ""}, {"from": "x"}], "typeHints": {"people": 3, "companies": 1, "calls": 4}, "emailStyle": {"learned": true, "people": 2}, "rememberEarlierCalls": false}"#
        let l = Learned.parse(Data(out.utf8))
        #expect(l?.ownerVoice == "auto")
        #expect(l?.voices.map(\.name) == ["Dana Levi", "Sam"] && l?.voices[1].from == "teammate")
        #expect(l?.hintPeople == 3 && l?.hintCompanies == 1 && l?.hintCalls == 4)
        #expect(l?.emailStyle == true && l?.emailPeople == 2)
        #expect(Learned.parse(Data(#"{"ownerVoice": "evil"}"#.utf8))?.ownerVoice == "")
        #expect(Learned.parse(Data("not json".utf8)) == nil)
    }

    @Test func learnedListsVoicesHeardOnceAndWhereTheOwnersPrintGoes() {
        let out = #"{"ownerVoice": "", "ownerVoiceHeard": 1, "ownerVoiceShared": true, "voices": [{"name": "Sam Park", "from": "heard"}, {"name": "Dana Levi", "from": "odd"}]}"#
        let l = Learned.parse(Data(out.utf8))
        #expect(l?.ownerHeard == 1 && l?.ownerShared == true)
        #expect(l?.voices.map(\.from) == ["heard", "calls"])
        #expect(l?.voicesLine == "Your voice is being learned from your calls (no print made yet). 1 person from your calls, 1 heard on one call so far. So the transcript says who spoke.")
        #expect(Learned().voicesLine == "No one else's yet. So the transcript says who spoke.")
        #expect(Learned.parse(Data(#"{"ownerVoiceHeard": "x", "ownerVoiceShared": 1}"#.utf8))?.ownerHeard == 0)
        // Never "only on this Mac": the owner's print is the part that can leave it.
        for shared in [true, false] {
            let text = Learned.whereKept(ownerShared: shared)
            #expect(!text.contains("only on this Mac") && text.contains("team") && text.contains("shareVoicePrint"))
        }
        #expect(Learned.ownerForgotten(wasShared: true).contains("still carry it"))
        #expect(!Learned.ownerForgotten(wasShared: false).contains("still carry it"))
    }

    @Test func ownWordsLongerThanADraftUsesAreSaidOnSave() {
        #expect(MainModel.ownStyleSaved("Short and warm.") == "Saved.")
        #expect(MainModel.ownStyleSaved(String(repeating: "x", count: 601)).contains("first 600 characters"))
    }

    // A brief written ahead shows by itself at its meeting's start when the call isn't recorded yet
    // (a waiting room, a dial-in): one with a link at its start, one without a minute before; once.
    @Test func aBriefWrittenAheadIsDueAtItsMeetingsStart() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func ahead(linked: Bool, done: Bool = true, shown: Bool = false) -> BriefAhead {
            BriefAhead(key: "k", file: URL(fileURLWithPath: "/nonexistent"), end: start.addingTimeInterval(1800), done: done,
                       ids: ["x"], start: start, linked: linked, shown: shown)
        }
        #expect(!AppController.dueAtStart(ahead(linked: true), now: start.addingTimeInterval(-30)))
        #expect(AppController.dueAtStart(ahead(linked: true), now: start))
        #expect(AppController.dueAtStart(ahead(linked: true), now: start.addingTimeInterval(599)))
        #expect(!AppController.dueAtStart(ahead(linked: true), now: start.addingTimeInterval(600)))
        #expect(AppController.dueAtStart(ahead(linked: false), now: start.addingTimeInterval(-30)))
        #expect(!AppController.dueAtStart(ahead(linked: true, shown: true), now: start))
        #expect(!AppController.dueAtStart(ahead(linked: true, done: false), now: start))
        // Written when a call started (no start of its own): never by itself.
        let none = BriefAhead(key: "n", file: URL(fileURLWithPath: "/nonexistent"), end: start.addingTimeInterval(1800), done: true)
        #expect(!AppController.dueAtStart(none, now: start))
    }

    // A brief written ahead that failed (brief.py crashed, Claude took too long) is written once more,
    // so Join and the meeting's start still have it; never a third time, nor once shown or over.
    @Test func aFailedBriefWrittenAheadIsTriedOnceMore() {
        let start = Date(timeIntervalSince1970: 1_800_000_000), before = start.addingTimeInterval(-600)
        #expect(AppController.retryAhead(usable: false, triedAgain: false, shown: false, start: start, now: before))
        #expect(!AppController.retryAhead(usable: true, triedAgain: false, shown: false, start: start, now: before))
        #expect(!AppController.retryAhead(usable: false, triedAgain: true, shown: false, start: start, now: before))
        #expect(!AppController.retryAhead(usable: false, triedAgain: false, shown: true, start: start, now: before))
        #expect(!AppController.retryAhead(usable: false, triedAgain: false, shown: false, start: start, now: start))
        #expect(!AppController.retryAhead(usable: false, triedAgain: false, shown: false, start: nil, now: before))
    }

    @Test func aBriefWrittenAheadReadsAsItsCardShowsIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ahead-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.json")
        func ahead() -> BriefAhead { BriefAhead(key: "k", file: f, end: Date(), done: true) }
        try Data(#"{"ok": true, "title": "Brief · Dana Levi", "answer": "Met in May.", "sources": ["Notion"]}"#.utf8).write(to: f)
        let t = try #require(AppController.aheadText(ahead()))
        #expect(t.title == "Brief · Dana Levi" && t.answer == "Met in May." && t.text == "Met in May.\nChecked: Notion")
        try Data(#"{"skip": true}"#.utf8).write(to: f)
        #expect(AppController.aheadText(ahead()) == nil)
        try Data(#"{"ok": false, "answer": "Claude took too long"}"#.utf8).write(to: f)
        #expect(AppController.aheadText(ahead()) == nil)
    }

    // WhatsApp taking the mic and speaker for a few seconds (a voice note, a ring) is neither asked
    // about nor allowed to end a recorded meeting.
    @Test func anAskAppMustLastBeforeItCounts() {
        #expect(AppController.askChecks * 2 >= 15)
        #expect(AppController.interruptChecks >= 3 && AppController.interruptChecks < AppController.askChecks)
    }

    // The same rule for a recorded call and for "Record now": the ask app's call must be seen
    // interruptChecks times in a row (one miss forgiven) before the recording stops for it.
    @Test func aBlipBesideARecordingDoesNotStopIt() {
        func run(_ sightings: [Bool]) -> Bool {
            var count = 0, missed = false
            for seen in sightings {
                let s = AppController.interruptStep(seen: seen, count: count, missed: missed)
                if s.stop { return true }
                count = s.count; missed = s.missed
            }
            return false
        }
        let n = AppController.interruptChecks
        // A ring or a voice note: one or two checks long, then gone.
        #expect(!run([false, true, false, false, false]))
        #expect(!run([true, true, false, false, true, true, false, false]))
        // A real call: seen n times in a row, or with one miss in between.
        #expect(!run(Array(repeating: true, count: n - 1)))
        #expect(run(Array(repeating: true, count: n)))
        #expect(run([true, false] + Array(repeating: true, count: n - 1)))
        // Two misses in a row start the count again.
        #expect(!run([true, true, false, false] + Array(repeating: true, count: n - 1)))
        // What is cut off the end: the whole time it was counted, also when the checks were slow.
        #expect(AppController.interruptTrim(8) == 8 && AppController.interruptTrim(25) == 25)
        #expect(AppController.interruptTrim(100_000) == 60 && AppController.interruptTrim(-5) == 0 && AppController.interruptTrim(.nan) == 0)
    }

    // Without Screen Recording nothing is recorded: the status line and the tooltip say so, and how
    // to fix it, instead of "Watching for calls".
    @Test func aMissingPermissionIsSaidWhereItIsAlwaysSeen() throws {
        #expect(AppController.permissionProblem(screen: true, mic: true) == nil)
        let screen = try #require(AppController.permissionProblem(screen: false, mic: false))
        #expect(screen.status.contains("Not recording calls") && screen.status.contains("Screen Recording"))
        #expect(screen.tip.contains("aren't recorded") && screen.tip.contains("Allow Screen Recording…"))
        let mic = try #require(AppController.permissionProblem(screen: true, mic: false))
        #expect(mic.status.contains("your side") && mic.status.contains("Microphone") && mic.tip.contains("Allow Microphone…"))
        #expect(!screen.status.contains("Watching") && !mic.status.contains("Watching"))
    }
}
