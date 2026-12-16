import Foundation
import Testing
@testable import CallRecorder

@Suite struct WorkstreamsTests {
    private func entry(_ title: String, type: String = "research") -> WorkCall {
        WorkCall(title: title, start: Date(), callFolder: URL(fileURLWithPath: "/tmp/fixture"), notes: nil, workType: type)
    }

    @Test func phrasesOverrideBroadTypesAndManualLinksSurviveChanges() {
        var board = Workstreams.initial()
        #expect(board.areas.count == 7)
        let call = entry("KYC and AI compute", type: "event")
        let matched = board.assignments(for: call)
        #expect(Set(board.streams.filter { matched.contains($0.id) }.map(\.name)) == ["AI infrastructure", "Investor onboarding"])
        #expect(board.assignments(for: entry("notKYC")).isEmpty)
        board.links[call.workKey] = [board.streams[0].id]
        board.areas[0].name = "Relationships"
        board.streams[0].area = board.areas[1].id
        board.streams[0].name = "New name"
        #expect(board.assignments(for: call) == [board.streams[0].id])
        board.links[call.workKey] = []
        #expect(WorkIndex(board, [call]).unassigned.count == 1)
    }

    @Test func archivePreservesHistoryWithoutFreezingOtherRules() throws {
        var board = Workstreams.initial()
        let call = entry("KYC and AI compute")
        let i = try #require(board.streams.firstIndex { $0.name == "Investor onboarding" })
        board.streams[i].archived = true
        board.streams[i].archivedCalls.insert(call.workKey)
        board.streams[0].phrases = ["kyc"]
        #expect(board.assignments(for: call).count == 3)
        board.streams[0].phrases = []
        #expect(board.assignments(for: call).count == 2)
        let target = board.streams[0].id
        board.streams[0].disabledTypes = ["lp_pipeline"]
        board.merge(board.streams[i].id, into: target)
        #expect(board.assignments(for: call).count == 2)
        #expect(board.streams[0].types == ["lp_pipeline"])
        #expect(board.streams[0].disabledTypes == ["lp_pipeline"])
        #expect(board.links.isEmpty)
    }

    @Test func mergesAndActionStatePersistWithoutCallText() throws {
        var board = Workstreams.initial()
        let call = entry("Sensitive fixture")
        let action = WorkCall.Action(text: "Draft confidential memo", owner: "Me", due: "Friday", seconds: 30)
        let target = board.streams[1].id
        board.links[call.workKey] = [board.streams[0].id, target]
        board.completed.insert(call.actionKey(action))
        board.merge(board.streams[0].id, into: target)
        #expect(board.assignments(for: call) == [target])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try board.save(url)
        board.areas.reverse()
        try board.save(url)
        #expect(try Workstreams.read(url) == board)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains(call.title) && !text.contains(action.text) && !text.contains("/tmp/fixture"))
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        try Data("invalid".utf8).write(to: url)
        #expect(throws: (any Error).self) { try Workstreams.read(url) }
    }

    @Test func onlyCompletedWorkEntersHome() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("sample")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func put(_ file: String, _ contents: String) throws {
            try Data(contents.utf8).write(to: folder.appendingPathComponent(file))
        }
        func count() -> Int {
            let meetings = WorkCall.recorded(in: root)
            return WorkIndex(.initial(), meetings).calls.count
        }
        try put("meta.json", #"{"startedAt":"2026-12-14T12:00:00Z"}"#)
        try put("result.json", #"{"local":true,"call_type":"research","title":"KYC"}"#)
        #expect(count() == 0)
        try put(".filed", "")
        #expect(count() == 1)
        try put(".call-type", "Personal")
        #expect(count() == 0)
        try put(".call-type", "research")
        try put("meta.json", #"{"startedAt":"2026-12-14T12:00:00Z","personal":true}"#)
        #expect(count() == 0)
    }
}
