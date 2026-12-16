import Foundation
import Testing
@testable import CallRecorder

@Suite struct RecordingSpaceTests {
    @Test func decimalThresholdsIncludeTheBoundary() {
        let space = RecordingSpace(warningMB: 25, reserveMB: 10)
        #expect(space.level(availableBytes: 0) == .critical)
        #expect(space.level(availableBytes: 10_000_000) == .critical)
        #expect(space.level(availableBytes: 10_000_001) == .warning)
        #expect(space.level(availableBytes: 25_000_000) == .warning)
        #expect(space.level(availableBytes: 25_000_001) == .normal)
        #expect(space.level(availableBytes: nil) == .unknown)
        #expect(space.level(availableBytes: -1) == .unknown)
    }

    @Test func malformedThresholdsCannotDisableOrOverflowTheReserve() {
        for bad in [0, -1, Int.min, Int.max] {
            let space = RecordingSpace(warningMB: bad, reserveMB: bad)
            #expect(space.reserveMB == Config().recordingReserveMB)
            #expect(space.warningMB == Config().recordingWarningMB)
            #expect(space.level(availableBytes: Int64.max) == .normal)
        }
        let reversed = RecordingSpace(warningMB: 50, reserveMB: 7000)
        #expect(reversed.warningMB > reversed.reserveMB)
        #expect(reversed.reserveMB == 7000)
    }

    @Test func fluctuatingReadingsNeverSuppressACriticalStop() {
        var monitor = RecordingSpace.Monitor()
        #expect(monitor.notice(for: .unknown) == .unknown)
        #expect(monitor.notice(for: .warning) == .warning)
        #expect(monitor.notice(for: .normal) == nil)
        #expect(monitor.notice(for: .warning) == nil)
        #expect(monitor.notice(for: .unknown) == nil)
        #expect(monitor.notice(for: .critical) == .critical)
    }

    @Test func lowSpaceHoldSurvivesRelaunchUntilManualProcessing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent(".recorded"))
        try Data().write(to: folder.appendingPathComponent(".space-hold"))
        #expect(CallMarkers(folder).requiresManualStart(autoProcess: true))
        #expect(CallState.of(folder) == .manual)
        #expect(CallState.of(folder, filing: { _ in true }) == .filing)
        #expect(CallMarkers(folder).releaseSpaceHold())
        #expect(!CallMarkers(folder).has(".space-hold"))
        #expect(CallMarkers(folder).requiresManualStart(autoProcess: false))
        #expect(!CallMarkers(folder).requiresManualStart(autoProcess: true))
        try Data().write(to: folder.appendingPathComponent(".filed"))
        #expect(CallState.of(folder).isFiled)
    }

    @Test func probeUsesTheRequestedFolder() {
        let folder = FileManager.default.temporaryDirectory
        #expect(RecordingSpace.availableBytes(at: folder) != nil)
        #expect(RecordingSpace.availableBytes(at: folder.appendingPathComponent(UUID().uuidString)) == nil)
    }
}
