import Foundation
import Testing
@testable import CallRecorder

@Test func participantCorrectionSurvivesReloadAndRejectsStaleEdits() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("transcript.json")
    try Data(#"{"turns":[{"start":1,"end":2,"speaker":"A","text":"Hello"},{"start":3,"end":4,"speaker":"A","text":"Hi"}]}"#.utf8).write(to: file)
    var names = try ParticipantNames.load(dir)
    names.speakers["A"] = "Host"
    names.individual[names.keys[1]] = "Guest"
    try names.save()
    let saved = try ParticipantNames.load(dir)
    #expect(saved.name(for: saved.turns[0]) == "Host")
    #expect(saved.name(for: saved.turns[1]) == "Guest")
    try Data("{}".utf8).write(to: file)
    #expect(throws: (any Error).self) { try saved.save() }
}
