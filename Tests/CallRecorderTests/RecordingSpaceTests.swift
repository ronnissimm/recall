import Foundation
import Testing
@testable import CallRecorder

struct RecordingSpaceTests {
    @Test func levels() {
        let s = RecordingSpace(warnMB: 5000, stopMB: 1000)
        #expect(s.level(6_000_000_000) == .normal)
        #expect(s.level(5_000_000_000) == .warning)
        #expect(s.level(1_000_000_001) == .warning)
        #expect(s.level(1_000_000_000) == .critical)
        #expect(s.level(nil) == .normal)   // unreadable: never a reason to stop a call
    }

    @Test func zeroStopNeverStops() {
        let s = RecordingSpace(warnMB: 100, stopMB: 0)
        #expect(s.level(0) == .warning)
        #expect(RecordingSpace(warnMB: 0, stopMB: 0).level(0) == .warning)   // at or below 0 MB: warned only
    }

    @Test func nonsenseSettingsAreClamped() {
        let s = RecordingSpace(warnMB: -5, stopMB: 2000)
        #expect(s.stopMB == 2000 && s.warnMB == 2000)
        #expect(RecordingSpace(warnMB: .max, stopMB: .max).level(0) == .critical)   // no overflow
    }

    @Test func freeBytesOfAFolderNotMadeYet() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("calls")
        #expect((RecordingSpace.freeBytes(at: missing) ?? -1) > 0)
    }

    @Test func spaceHeldCallWaitsForFileNow() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for m in [".recorded", ".space-hold"] { FileManager.default.createFile(atPath: dir.appendingPathComponent(m).path, contents: nil) }
        #expect(CallState.of(dir, autoProcess: true) == .manual)
        try FileManager.default.removeItem(at: dir.appendingPathComponent(".space-hold"))
        #expect(CallState.of(dir, autoProcess: true) == .filing)
    }
}
