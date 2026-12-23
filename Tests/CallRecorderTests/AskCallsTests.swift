import Testing
import Foundation
@testable import CallRecorder

/// Ask about your calls: which of the listed calls go along, and how the helper's answer is read.
@Suite struct AskCallsTests {
    private func entry(_ name: String, _ state: CallState = .filed, type: String = "discovery") -> CallSearch.Entry {
        CallSearch.Entry(call: CallItem(id: URL(fileURLWithPath: "/calls/\(name)"), title: name.uppercased(), app: "Zoom",
                                        state: state, callType: type, place: "", hasReview: true))
    }

    @Test func onlyCallsWithNotesThatAreNotPersonal() {
        let scope = AskScope([entry("a"), entry("b", .kept), entry("c", .duplicate), entry("d", .filing), entry("e", .asking),
                              entry("f", type: "Personal"), entry("g", .notFiled, type: "empty"), entry("h", type: "")])
        #expect(scope.calls.map(\.title) == ["A", "B", "C", "H"])
    }

    @MainActor @Test func theAnswerNamesItsCalls() throws {
        let calls = AskScope([entry("a"), entry("b")]).calls
        let out = Data(#"{"ok":true,"answer":"SSO [1].","sources":[{"n":1,"call":"b"},{"n":2,"call":"../x"}],"read":2,"of":9,"listed":5,"tokens":0}"#.utf8)
        let turn = try AskModel.turn("What?", out, calls).get()
        #expect(turn.answer == "SSO [1]." && turn.sources == [.init(n: 1, call: calls[1])])
        #expect(turn.footnote == "Read the notes of 2 of 9 calls, chosen from the 5 closest to your question")
        // Sent with the next question.
        let input = try #require(AskModel.input("And?", calls, [turn]))
        let j = try #require(try JSONSerialization.jsonObject(with: input) as? [String: Any])
        #expect(j["calls"] as? [String] == ["a", "b"] && (j["history"] as? [[String: String]])?.first?["question"] == "What?")
        for (bad, why) in [(#"{"ok":false,"answer":"Claude Code is signed out."}"#, "Claude Code is signed out."), ("x", "No answer this time. Try again.")] {
            guard case .failure(let e) = AskModel.turn("What?", Data(bad.utf8), calls) else { Issue.record("an answer from \(bad)"); continue }
            #expect(e.text == why)
        }
    }
}
