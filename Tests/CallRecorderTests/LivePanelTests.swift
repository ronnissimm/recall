import Foundation
import Testing
@testable import CallRecorder

@Suite struct LivePanelTests {
    @Test @MainActor func ordersBySpeechTimeAndDiscardsLateMessages() {
        let session = LiveSession(mic: AudioRing(seconds: 1), system: AudioRing(seconds: 1))
        func send(_ json: String) { session.receive(Data(json.utf8)) }
        let first = #"{"kind":"turn","id":1,"track":"mic","start":7.5,"text":"Question"}"#
        send(first)
        send(#"{"kind":"turn","id":2,"track":"system","start":4.0,"text":"Claim"}"#)
        send(first)
        send(#"{"kind":"decision","id":1,"action":"clarify"}"#)
        #expect(session.turns.map(\.id) == [2, 1])
        #expect(session.turns.last?.action == "clarify")
        #expect(session.turns.first?.time == "00:04")
        send(#"{"kind":"gap"}"#)
        send(#"{"kind":"missed"}"#)
        #expect(session.gaps == 1 && session.missed == 1)
        send(#"{"kind":"unavailable"}"#)
        #expect(!session.stopped)
        session.stop()
        send(first)
        #expect(session.turns.isEmpty)
        #expect(session.gaps == 0 && session.missed == 0)
    }
}
