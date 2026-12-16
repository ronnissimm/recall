import Foundation
import Testing
@testable import CallRecorder

struct SpeakerNamesTests {
    private func call(_ files: [String: String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
        return dir
    }

    @Test func voicesInOrderWithFiledNamesAndFixes() throws {
        let dir = try call([
            "transcript.json": #"{"turns":[{"start":1,"end":2,"speaker":"Alex","text":"hello"},{"start":3,"end":4,"speaker":"Other side","text":"  yes  "},{"start":5,"end":6,"speaker":"Speaker 2","text":"hi"},{"start":7,"end":8,"speaker":"Other side","text":"two"},{"start":9,"end":9.5,"speaker":"Other side","text":"three"}]}"#,
            "speakers.json": #"{"Other side":"Dana Cohen","Speaker 2":"Bo Lee"}"#,
            SpeakerNames.fileName: #"{"Speaker 2":"Speaker 2","x":3}"#,
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let voices = try #require(SpeakerNames.load(dir))
        #expect(voices.map(\.id) == ["Alex", "Other side", "Speaker 2"])
        #expect(voices[1].name == "Dana Cohen" && voices[1].sample == ["yes", "two"])
        #expect(voices[2].name == "" && voices[2].filed == "Bo Lee")   // the owner took the name away
        #expect(voices[0].name == "" && voices[0].filed == "")
    }

    @Test func onlyChangedNamesAreSaved() {
        var voices = [SpeakerNames.Voice(id: "Other side", filed: "Dana Cohen", sample: [], name: "Dana Cohen"),
                      SpeakerNames.Voice(id: "Speaker 2", filed: "Bo Lee", sample: [], name: ""),
                      SpeakerNames.Voice(id: "Alex", filed: "", sample: [], name: "  Alex \n Smith* ")]
        #expect(SpeakerNames.fixes(voices) == ["Speaker 2": "Speaker 2", "Alex": "Alex Smith"])
        voices[1].name = "Bo Lee"
        voices[2].name = ""
        #expect(SpeakerNames.fixes(voices).isEmpty)
    }

    @Test func previewCountsAllTurnsAndLeavesEarlierFixesOnDisk() throws {
        let dir = try call([
            "transcript.json": #"{"turns":[{"speaker":"B","text":"one"},{"speaker":"A","text":"two"},{"speaker":"B","text":"three"},{"speaker":"B","text":"four"},{"speaker":"C","text":"five"}]}"#,
            "speakers.json": #"{"B":"First","A":"Second"}"#,
            SpeakerNames.fileName: #"{"B":"Earlier","A":"A","C":"Unchanged"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try #require(SpeakerNames.load(dir))
        var edited = original
        edited[0].name = ""
        edited[1].name = "Second"
        edited[2].name = " Unchanged* "
        let changes = SpeakerNames.preview(from: original, to: edited)
        #expect(changes == [
            SpeakerNames.Change(id: "B", before: "Earlier", after: "B", turnCount: 3),
            SpeakerNames.Change(id: "A", before: "A", after: "Second", turnCount: 1)
        ])
        #expect(SpeakerNames.load(dir) == original)
    }

    @Test func previewUsesTheSameCleanNameAsSave() {
        let original = [SpeakerNames.Voice(id: "A", filed: "", sample: [], name: "", turnCount: 1)]
        var edited = original
        edited[0].name = "  *  "
        #expect(SpeakerNames.preview(from: original, to: edited).isEmpty)
        edited[0].name = "  Guest\n[Two] "
        let changes = SpeakerNames.preview(from: original, to: edited)
        #expect(changes.first?.before == "A")
        #expect(changes.first?.after == "Guest Two")
        #expect(changes.first?.after == SpeakerNames.fixes(edited)["A"])
    }

    @Test func noTranscriptNoVoices() throws {
        let dir = try call(["transcript.json": "not json"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(SpeakerNames.load(dir) == nil)
    }
}
