import Testing
import Foundation
@testable import CallRecorder

/// The Settings page shows "done" once calls have somewhere to go, and says what is set.
@Suite struct SetupStateTests {
    @Test func defaultsAreNotSetUp() {
        #expect(!SetupState(Config()).done)
    }

    // Describing the calls doesn't choose a place for them.
    @Test func aboutOrCallTypesAloneAreNotDone() {
        var c = Config()
        c.aboutUs = "We sell a product to small teams."
        #expect(!SetupState(c).done && SetupState(c).described)
        var d = Config()
        d.callTypes["hiring"] = "an interview with a candidate"
        #expect(!SetupState(d).done && SetupState(d).described)
    }

    @Test func somewhereToFileIsDone() {
        var c = Config()
        c.notionCallsURL = "https://www.notion.so/example"
        #expect(SetupState(c).done)
        var d = Config()
        d.destinations = ["vault": Destination(type: "folder")]
        #expect(SetupState(d).done)
    }

    // The pipeline's summary knows the routing rules: it wins over what the settings look like.
    @Test func theRoutingSummaryDecides() {
        var c = Config()
        c.notionCallsURL = "https://www.notion.so/example"
        var s = SetupState(c)
        s.nowhere = true
        #expect(!s.done)
        #expect(s.lines.first { $0.0 == "Filed to" }?.1.hasPrefix("not chosen yet") == true)
        var t = SetupState(Config())
        t.nowhere = false
        t.routing = "Kept on this Mac only."
        #expect(t.done)
        #expect(t.lines.first { $0.0 == "Filed to" }?.1 == "Kept on this Mac only.")
    }

    @Test func summarySaysWhereCallsGo() {
        var c = Config()
        c.aboutUs = "We sell a product to small teams."
        let waiting = SetupState(c).lines.first { $0.0 == "Filed to" }?.1 ?? ""
        #expect(waiting.hasPrefix("not chosen yet"))
        c.notionCallsURL = "https://www.notion.so/example"
        let s = SetupState(c)
        #expect(s.lines.first { $0.0 == "Filed to" }?.1 == "team database")
        #expect(s.lines.first { $0.0 == "Call types" }?.1.contains("other business") == true)
        #expect(s.lines.first { $0.0 == "Coaching on" }?.1 == "sales")
    }
}
