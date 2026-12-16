import Foundation
import Testing
@testable import CallRecorder

struct AppleNotesOptionsTests {
    @Test func onlyChangeRequestedDestinationAndKeepOtherSettings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("config.json")
        let json = """
        {"sharing":{"internal":"work"},"destinations":{
          "work":{"type":"apple-notes","folder":"Calls","account":"iCloud","rollingNotes":{"peopleNotes":true}},
          "other":{"type":"apple-notes","include":[]},
          "crm":{"type":"webhook","url":"https://example.org/hook"}}}
        """
        try Data(json.utf8).write(to: file)
        let destinations = AppleNotesOptions.load(from: file)
        #expect(destinations.map(\.id) == ["other", "work"])
        let work = try #require(destinations.last)
        #expect(work.include == ["summary", "feedback", "screens"])
        #expect(work.set("transcript", enabled: true, in: file))
        #expect(!work.set("screens", enabled: false, in: file))
        let current = try #require(AppleNotesOptions.load(from: file).last)
        #expect(current.set("screens", enabled: false, in: file))
        #expect(AppleNotesOptions.load(from: file).last?.include == ["summary", "feedback", "transcript"])
        let data = try Data(contentsOf: file)
        var actual = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var all = try #require(actual["destinations"] as? [String: [String: Any]])
        all["work"]?["include"] = nil
        actual["destinations"] = all
        let original = try JSONSerialization.jsonObject(with: Data(json.utf8))
        #expect((actual as NSDictionary).isEqual(original))
        try Data(json.replacingOccurrences(of: "Calls", with: "Shared").utf8).write(to: file)
        #expect(!work.set("transcript", enabled: true, in: file))
        try Data("{".utf8).write(to: file)
        #expect(!current.set("transcript", enabled: false, in: file))
        #expect(try Data(contentsOf: file) == Data("{".utf8))
    }
}
