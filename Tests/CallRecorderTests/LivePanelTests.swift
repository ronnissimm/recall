import Foundation
import Testing
@testable import CallRecorder

@Suite struct LivePanelTests {
    private static func idle() -> LiveFeed { LiveFeed { _ in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        return p
    } }

    @Test @MainActor func ordersBySpeechTimeAndClearsOnClose() {
        let session = LiveSession(mic: AudioRing(seconds: 1), system: AudioRing(seconds: 1), call: "c", feed: Self.idle())
        defer { session.end() }
        func send(_ json: String) { session.receive(Data(json.utf8)) }
        let first = #"{"kind":"turn","id":1,"track":"mic","start":7.5,"text":"Question"}"#
        send(first)
        #expect(session.turns.isEmpty)   // not running yet
        session.setViewing(true)
        send(first)
        send(#"{"kind":"turn","id":2,"track":"system","start":4.0,"text":"Claim"}"#)
        send(first)
        send(#"{"kind":"turn","id":3,"track":"other","start":5.0,"text":"Bad track"}"#)
        #expect(session.turns.count == 2)
        #expect(session.turns.first?.time == "00:04")
        #expect(session.turns.last?.text == "Question")
        send(#"{"kind":"gap"}"#)
        #expect(session.gaps == 1)
        session.setViewing(false)
        #expect(session.turns.isEmpty && session.gaps == 0)
        send(first)
        #expect(session.turns.isEmpty)
    }

    @Test @MainActor func feedKeepsWorkingWithoutThePanel() {
        var args: [[String]] = []
        let feed = LiveFeed { a in
            args.append(a)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep")
            p.arguments = ["30"]
            return p
        }
        let session = LiveSession(mic: AudioRing(seconds: 1), system: AudioRing(seconds: 1), call: "2026-12-17_1000-meet", feed: feed)
        defer { session.end() }
        session.setFeeding(true)
        #expect(session.feeding && session.everFed)
        // The worker is made off the main thread; give it a moment, then check what it was started with.
        let deadline = Date().addingTimeInterval(5)
        while args.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        #expect(args.first == ["--feed", "2026-12-17_1000-meet"])
        session.setViewing(true)
        session.setViewing(false)
        #expect(session.feeding)
        session.setFeeding(false)
        #expect(!session.feeding && session.everFed)
    }
}
