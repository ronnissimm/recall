import Foundation
import Testing
@testable import CallRecorder

struct RecentSubjectsTests {
    @Test func combinesHeadingsAndSkipsRestrictedOrUnsafeSources() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String, _ subject: String) throws -> CallItem {
            let dir = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent(".filed"))
            try Data("{}".utf8).write(to: dir.appendingPathComponent("meta.json"))
            try Data(#"{"call_type":"sales","filed":true}"#.utf8).write(to: dir.appendingPathComponent("result.json"))
            let row = ["title":subject,"detail":"Do not include"]
            try JSONSerialization.data(withJSONObject: ["subjects":[row,row]]).write(to: dir.appendingPathComponent("notes.json"))
            return CallItem(id: dir, title: name, started: nil, seconds: nil, app: "", state: .filed,
                            callType: "sales", place: "Team", notion: nil, note: nil, hasReview: true)
        }
        let a = try make("one", "Launch dates")
        let b = try make("two", "Launch dates!")
        let other = try make("three", "Supplier costs")
        let groups = RecentSubjects.groups([a,b,other])
        #expect(groups.map(\.title) == ["Launch dates","Supplier costs"])
        #expect(groups.first?.calls == [a,b])
        var pending = a
        pending.state = .asking
        var restricted = b
        restricted.place = "Private"
        #expect(RecentSubjects.groups([pending,restricted]).isEmpty)
        try Data(#"{"personal":true}"#.utf8).write(to: a.id.appendingPathComponent("meta.json"))
        try Data().write(to: b.id.appendingPathComponent(".personal-remarks.json"))
        let file = other.id.appendingPathComponent("notes.json")
        try FileManager.default.moveItem(at: file, to: other.id.appendingPathComponent("saved.json"))
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "saved.json")
        #expect(RecentSubjects.groups([a,b,other]).isEmpty)
    }
}
