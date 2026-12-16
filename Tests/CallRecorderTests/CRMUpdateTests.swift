import Foundation
import Testing
@testable import CallRecorder

@Suite struct CRMUpdateTests {
    private let fm = FileManager.default
    private let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("Calls") }
    private var folder: URL { root.appendingPathComponent("Example") }
    private var output: URL { base.appendingPathComponent("update.json") }
    private var config: Config {
        var config = Config()
        config.recordingsDir = root.path
        return config
    }

    private func prepare() throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in [".recorded", ".filed"] { try Data().write(to: folder.appendingPathComponent(name)) }
        try Data(#"{"startedAt":"2026-01-01T12:00:00Z","invitees":[{"email":"excluded"}]}"#.utf8)
            .write(to: folder.appendingPathComponent("meta.json"))
        try result()
    }

    private func result(_ overrides: [String: Any] = [:]) throws {
        let fields: [String: Any] = ["filed": true, "destination": "private", "one_line": "Sensitive draft",
                                     "call_type": "sales", "guest": "excluded"]
        try JSONSerialization.data(withJSONObject: fields.merging(overrides) { _, new in new })
            .write(to: folder.appendingPathComponent("result.json"))
    }

    @Test func exactPreviewAndExclusiveSave() throws {
        defer { try? fm.removeItem(at: base) }
        try prepare()
        let update = try #require(CRMUpdate.read(folder, config: config))
        #expect(update.preview(reference: " ", note: "text", includeStart: true, includeType: false) == nil)
        #expect(update.preview(reference: "123", note: "\n", includeStart: true, includeType: false) == nil)
        for start in [false, true] {
            for type in [false, true] {
                let data = try #require(update.preview(reference: "123", note: "edited", includeStart: start, includeType: type))
                var expected = ["reference": "123", "note": "edited"]
                if start { expected["startedAt"] = "2026-01-01T12:00:00Z" }
                if type { expected["callType"] = "sales" }
                #expect(try JSONDecoder().decode([String: String].self, from: data) == expected)
            }
        }
        let data = try #require(update.preview(reference: "123", note: "edited", includeStart: true, includeType: true))
        try update.save(data, to: output, config: config)
        #expect(throws: CRMUpdate.Failure.destination) { try update.save(Data(), to: output, config: config) }
        #expect(try Data(contentsOf: output) == data)
        #expect(try fm.attributesOfItem(atPath: output.path)[.posixPermissions] as? Int == 0o600)
        #expect(throws: CRMUpdate.Failure.destination) {
            try update.save(data, to: folder.appendingPathComponent("update.json"), config: config)
        }
        #expect(try fm.contentsOfDirectory(atPath: base.path).count == 2)
    }

    @Test func rejectsChangedOrIneligibleCalls() throws {
        defer { try? fm.removeItem(at: base) }
        try prepare()
        let update = try #require(CRMUpdate.read(folder, config: config))
        try result(["one_line": "Changed"])
        #expect(throws: CRMUpdate.Failure.changed) { try update.save(Data(), to: output, config: config) }
        #expect(!fm.fileExists(atPath: output.path))
        for change: [String: Any] in [["call_type": "personal"], ["call_type": "empty"], ["call_type": "unknown"],
                                      ["local": true], ["duplicate": true], ["filed": false], ["destination": "ask"]] {
            try result(change)
            #expect(CRMUpdate.read(folder, config: config) == nil)
        }
        try result()
        let alias = root.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
        #expect(CRMUpdate.read(alias, config: config) == nil)
        try Data("personal".utf8).write(to: folder.appendingPathComponent(".call-type"))
        #expect(CRMUpdate.read(folder, config: config) == nil)
        try Data("sales".utf8).write(to: folder.appendingPathComponent(".call-type"))
        #expect(CRMUpdate.read(folder, config: config) != nil)
        try Data().write(to: folder.appendingPathComponent(".asking"))
        #expect(CRMUpdate.read(folder, config: config) == nil)
    }
}
