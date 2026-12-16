import Testing
import Foundation
@testable import CallRecorder

/// Config.load writes a short file only when there is no settings file (the defaults stay in
/// memory); a file it can't use is never written over.
@Suite struct ConfigLoadTests {
    private func folder() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("callrec-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func missingFileGetsAShortFileAndTheDefaultsInMemory() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("config.json")
        let c = Config.load(from: file, lastGood: d.appendingPathComponent("last.json"))
        #expect(c.autoProcess == Config().autoProcess)
        #expect(c.callTypes == Config().callTypes)
        // Only the owner's name and the shortcuts: no sample call types or sharing rules, and no
        // list of apps that a later version would then never get to change.
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(Set((written ?? [:]).keys) == ["ownerName", "shortcuts"])
        // Read again, it is the same settings, and it isn't written a second time.
        let before = try Data(contentsOf: file)
        let again = Config.load(from: file, lastGood: d.appendingPathComponent("last.json"))
        #expect(again.callApps == Config().callApps && again.sharingDefault == Config().sharingDefault)
        let after = try Data(contentsOf: file)
        #expect(after == before)
    }

    // A file from before shortcuts gets them added, everything else in it kept as it is (written
    // under config.lock, to the file as it is then).
    @Test func shortcutsAreAddedToAnOlderFile() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("config.json")
        try Data(#"{"ownerName": "Dana Levi", "autoProcess": false}"#.utf8).write(to: file)
        let c = Config.load(from: file, lastGood: d.appendingPathComponent("last.json"))
        #expect(c.ownerName == "Dana Levi" && c.autoProcess == false)
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(Set(written.keys) == ["ownerName", "autoProcess", "shortcuts"])
        #expect(written["ownerName"] as? String == "Dana Levi")
        #expect(FileManager.default.fileExists(atPath: d.appendingPathComponent("config.lock").path))
    }

    @Test func relatedModelSettingsAreSavedTogether() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("config.json")
        try Data(#"{"ownerName":"Alex","openaiModel":"codex-choice","externalAccessApproved":false}"#.utf8).write(to: file)
        #expect(Config.setMany(["llmBackend": "openai", "openaiBaseUrl": "http://127.0.0.1:11434/v1",
                               "localModelID": "example", "directApiLocalOnly": true, "autoProcess": false], in: file))
        #expect(ExternalAccess.processingAllowed(in: file))
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(saved?["externalAccessApproved"] as? Bool == false)
        #expect(saved?["openaiModel"] as? String == "codex-choice")
        #expect(saved?["localModelID"] as? String == "example")
    }

    private func load(_ json: String) throws -> Config {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("config.json")
        try Data(json.utf8).write(to: file)
        return Config.load(from: file, lastGood: d.appendingPathComponent("last.json"))
    }

    // An old pinned list must not hide an app added since (the "us.zoom" prefix).
    @Test func callAppsAreMergedOverTheDefaults() throws {
        let c = try load(#"{"shortcuts": {}, "callApps": {"us.zoom.xos": "Zoom", "com.example.calls": "Example"}}"#)
        #expect(c.callApps["us.zoom"] == "Zoom")
        #expect(c.callApps["com.example.calls"] == "Example")
        #expect(c.callApps["com.hnc.Discord"] == nil)   // left out of an own list: stays out
    }

    @Test func aDefaultCallAppIsTurnedOffWithAnEmptyNameOrNull() throws {
        let c = try load(#"{"shortcuts": {}, "callApps": {"com.hnc.Discord": "", "com.tinyspeck.slackmacgap": null, "us.zoom": "Zoom calls"}}"#)
        #expect(c.callApps["com.hnc.Discord"] == nil)
        #expect(c.callApps["com.tinyspeck.slackmacgap"] == nil)
        #expect(c.callApps["us.zoom"] == "Zoom calls")
        #expect(c.callApps["com.microsoft.teams"] == nil)
        // Not an object of text: ignored and named, the defaults stay.
        let bad = try load(#"{"shortcuts": {}, "callApps": {"us.zoom": 3}}"#)
        #expect(bad.callApps == Config().callApps)
        #expect(Config.mergedApps(["us.zoom": 3], over: Config().callApps) == nil)
    }

    // extraMeetingTitles adds to the list; browserMeetingTitles still replaces it.
    @Test func meetingTitlesCanBeAddedToOrReplaced() throws {
        let added = try load(#"{"shortcuts": {}, "extraMeetingTitles": {"Around": "Around"}}"#)
        #expect(added.meetingTitles["Around"] == "Around")
        #expect(added.meetingTitles["Google Meet"] == "Google Meet")
        let replaced = try load(#"{"shortcuts": {}, "browserMeetingTitles": {"Only this": "Mine"}, "extraMeetingTitles": {"Around": "Around"}}"#)
        #expect(replaced.meetingTitles == ["Only this": "Mine", "Around": "Around"])
    }

    @Test func fileThatIsNotJSONIsKept() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("config.json"), last = d.appendingPathComponent("last.json")
        try Data("{\"autoProcess\": false,".utf8).write(to: file)
        try Data("{\"autoProcess\": false}".utf8).write(to: last)
        let c = Config.load(from: file, lastGood: last)
        #expect(c.autoProcess == false)   // from the last good copy
        let kept = try String(contentsOf: file, encoding: .utf8)
        #expect(kept == "{\"autoProcess\": false,")
    }

    @Test func fileThatCannotBeReadIsKept() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        // A folder where the file should be: it exists, and reading it fails.
        let file = d.appendingPathComponent("config.json"), last = d.appendingPathComponent("last.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        try Data("{\"autoProcess\": false}".utf8).write(to: last)
        let c = Config.load(from: file, lastGood: last)
        #expect(c.autoProcess == false)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir) && isDir.boolValue)
    }

    // The keys the Config struct doesn't hold (aiProvider: AI.swift) read like the rest: a
    // half-edited file reads as the last good copy, as the pipeline reads it (cfg.load()).
    @Test func ownKeysFallBackToTheLastGoodCopy() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("config.json"), last = d.appendingPathComponent("last.json")
        try Data(#"{"aiProvider": "openai"}"#.utf8).write(to: last)
        try Data(#"{"aiProvider": "claude"}"#.utf8).write(to: file)
        #expect(Config.peekKeys(file: file, lastGood: last)?["aiProvider"] as? String == "claude")
        try Data(#"{"aiProvider": "cla"#.utf8).write(to: file)   // half-edited
        #expect(Config.peekKeys(file: file, lastGood: last)?["aiProvider"] as? String == "openai")
        try FileManager.default.removeItem(at: last)
        #expect(Config.peekKeys(file: file, lastGood: last) == nil)
    }
}

/// The red REC badge in the corner: on unless the settings turn it off.
@Suite struct RecordingBadgeSettingTests {
    @Test func onByDefaultAndCanBeTurnedOff() throws {
        #expect(Config().recordingBadge)
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("callrec-badge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("config.json")
        try Data(#"{"ownerName": "Sam", "recordingBadge": false}"#.utf8).write(to: file)
        #expect(!Config.load(from: file, lastGood: d.appendingPathComponent("last.json")).recordingBadge)
    }
}
