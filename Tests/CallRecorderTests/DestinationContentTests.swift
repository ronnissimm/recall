import Testing
import Foundation
@testable import CallRecorder

/// Settings → After a call → What each place gets: the switches read and write
/// destinations.<name>.include the way pipeline/deliver.py reads it.
@Suite struct DestinationContentTests {
    private func file(_ json: String) throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("callrec-dest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = d.appendingPathComponent("config.json")
        try Data(json.utf8).write(to: f)
        return f
    }

    private func read(_ f: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: f)) as? [String: Any])
    }

    @Test func defaultsFollowTheType() {
        let dests: [String: [String: Any]] = [
            "vault": ["type": "folder", "path": "~/v"],
            "hook": ["type": "webhook", "url": "https://x.example"],
            "notes": ["type": "apple-notes", "include": ["summary", "transcript"]],
            "odd": ["type": "ftp"],
            "bad": ["type": "folder", "path": "~/b", "include": ["audio"]],
            "nopath": ["type": "folder"],
            "private": ["type": "folder", "path": "~/p"],
            "crm": ["type": "webhook", "url": "https://y.example"],
            "has space": ["type": "folder", "path": "~/s"]]
        let all = DestinationContent.all(in: ["destinations": dests, "notionDatabases": ["crm": "https://notion.so/x"]])
        #expect(all.map(\.id) == ["hook", "notes", "vault"])
        #expect(all[0].include == ["summary", "feedback"])
        #expect(all[1].include == ["summary", "transcript"])
        #expect(all[2].include == ["summary", "feedback", "screens"])
    }

    @Test func aSwitchChangesOnlyThatDestination() throws {
        let f = try file(#"{"ownerName": "Dana", "destinations": {"vault": {"type": "folder", "path": "~/v"}, "hook": {"type": "webhook", "url": "https://x.example"}}}"#)
        defer { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) }
        let vault = try #require(DestinationContent.all(in: try read(f)).first { $0.id == "vault" })
        #expect(vault.set("transcript", true, in: f))
        let j = try read(f)
        let d = try #require(j["destinations"] as? [String: [String: Any]])
        #expect(d["vault"]?["include"] as? [String] == ["summary", "feedback", "transcript", "screens"])
        #expect(d["vault"]?["path"] as? String == "~/v")
        #expect(d["hook"]?["include"] == nil)
        #expect(j["ownerName"] as? String == "Dana")
    }

    @Test func aStaleSwitchIsRefused() throws {
        let f = try file(#"{"destinations": {"vault": {"type": "folder", "path": "~/v", "include": ["summary"]}}}"#)
        defer { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) }
        let seen = try #require(DestinationContent.all(in: try read(f)).first)
        // Changed in the file since the window read it: the switch must not write over it.
        try Data(#"{"destinations": {"vault": {"type": "webhook", "url": "https://x.example", "include": ["summary"]}}}"#.utf8).write(to: f)
        #expect(!seen.set("transcript", true, in: f))
        // Same type and include, another address: refused too.
        try Data(#"{"destinations": {"vault": {"type": "folder", "path": "~/elsewhere", "include": ["summary"]}}}"#.utf8).write(to: f)
        #expect(!seen.set("transcript", true, in: f))
        #expect(!seen.set("audio", true, in: f))
        let d = try #require(try read(f)["destinations"] as? [String: [String: Any]])
        #expect(d["vault"]?["include"] as? [String] == ["summary"])
    }

    // deliver.py's INCLUDE, DEFAULT_INCLUDE and WEBHOOK_INCLUDE say the same as the app.
    @Test func partsMatchThePipeline() throws {
        guard let py = try? ParityTests.source("pipeline/deliver.py") else { return }
        func tuple(_ name: String) -> [String] {
            let g = ParityTests.groups("\\n\(name) = \\(([^)]*)\\)", in: py).first?.first ?? ""
            return ParityTests.groups("\"([a-z-]+)\"", in: g).map { $0[0] }
        }
        #expect(tuple("INCLUDE") == DestinationContent.parts)
        #expect(tuple("DEFAULT_INCLUDE") == DestinationContent.defaults)
        #expect(tuple("WEBHOOK_INCLUDE") == DestinationContent.webhookDefaults)
        #expect(tuple("TYPES") == DestinationContent.types)
        if let bp = try? ParityTests.source("pipeline/build_prompt.py") {
            let g = ParityTests.groups("\nPLACES = \\(([^)]*)\\)", in: bp).first?.first ?? ""
            #expect(ParityTests.groups("\"([a-z-]+)\"", in: g).map { $0[0] } == DestinationContent.places)
        }
    }

    @Test func whenAndOthersReadAreSaved() throws {
        let f = try file(#"{"destinations": {"crm": {"type": "webhook", "url": "https://x.example"}}}"#)
        defer { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) }
        var d = try #require(DestinationContent.all(in: try read(f)).first)
        #expect(!d.asks && !d.othersRead)
        #expect(d.update("when", "ask", in: f))
        d = try #require(DestinationContent.all(in: try read(f)).first)
        #expect(d.asks && d.update("shared", true, in: f))
        d = try #require(DestinationContent.all(in: try read(f)).first)
        #expect(d.othersRead && !d.update("url", "https://evil.example", in: f))
        #expect(DestinationContent.all(in: ["destinations": ["x": ["type": "folder", "path": "/a", "when": "never"] as [String: Any]]]).isEmpty)
    }
}
