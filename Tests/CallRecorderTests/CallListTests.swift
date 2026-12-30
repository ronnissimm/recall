import Testing
import Foundation
@testable import CallRecorder

/// The window's recent calls: each call's state read from the marker files the pipeline leaves.
@Suite struct CallListTests {
    @Test func callStatesFromMarkers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("calls-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String, _ files: [String: String]) throws -> URL {
            let d = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try "{\"app\":\"Zoom\",\"startedAt\":\"2026-12-07T10:00:00Z\",\"durationSeconds\":600}".write(to: d.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
            for (f, c) in files { try c.write(to: d.appendingPathComponent(f), atomically: true, encoding: .utf8) }
            return d
        }
        let live = try make("2026-12-07 10-00 Zoom", [:])
        _ = try make("2026-12-06 10-00 Zoom", [:])
        _ = try make("2026-12-05 10-00 Zoom", [".recorded": "", ".filed": "", ".no-place": "", "result.json": "{\"local\":true}"])
        _ = try make("2026-12-04 10-00 Zoom", [".recorded": "", ".failed-1": ""])
        _ = try make("2026-12-03 10-00 Zoom", [".recorded": "", ".failed-1": "", ".failed-2": "", ".failed-3": ""])
        _ = try make("2026-12-02 10-00 Zoom", [".recorded": "", ".filed": "", "result.json": "{\"duplicate\":true,\"filed\":true}"])
        _ = try make("2026-12-01 10-00 Zoom", [".recorded": "", ".filed": "",
                                                "result.json": "{\"filed\":true,\"destination\":\"shared\",\"title\":\"Sync\",\"notion_url\":\"javascript:alert(1)\"}"])
        _ = try make("2026-11-30 10-00 Zoom", [".recorded": "", ".waiting-2": ""])
        _ = try make("2026-11-29 10-00 Zoom", [".recorded": "", ".auth-error": ""])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("not a call"), withIntermediateDirectories: true)
        let items = CallItem.load(root: root, live: live)
        #expect(items.map(\.state) == [.recording, .interrupted, .kept, .retrying, .failed, .duplicate, .filed, .waitingOther, .signedOut])
        #expect(items[6].place == "Team" && items[6].title == "Sync" && items[6].notion == nil)
        #expect(CallItem.load(root: root, live: nil, limit: 3).count == 3)
        // Kept only for want of a place: the ones filed again once one is chosen.
        #expect(Processor.waitingForPlace(root: root).map(\.lastPathComponent) == ["2026-12-05 10-00 Zoom"])
    }

    // A link in the recordings folder to a call folder somewhere else isn't one of its calls.
    @Test func linkedCallFoldersAreNotListed() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("linked-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("calls")
        for d in [root.appendingPathComponent("2026-12-01 10-00 Zoom"), base.appendingPathComponent("elsewhere")] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            try "{}".write(to: d.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent("2026-12-02 10-00 Zoom"),
                                  withDestinationURL: base.appendingPathComponent("elsewhere"))
        #expect(CallItem.load(root: root, live: nil).map(\.id.lastPathComponent) == ["2026-12-01 10-00 Zoom"])
        // The recordings folder itself may be a link (kept on another drive): its calls are listed.
        try fm.createSymbolicLink(at: base.appendingPathComponent("moved"), withDestinationURL: root)
        #expect(CallItem.load(root: base.appendingPathComponent("moved"), live: nil).count == 1)
    }

    // Home, the menu and the notices name a call the same way.
    @Test func menuAndHomeNameACallTheSameWay() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("names-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String, _ result: String?) throws -> URL {
            let d = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try "{\"app\":\"Zoom\",\"title\":\"Weekly sync\",\"windowTitle\":\"Zoom Meeting\"}"
                .write(to: d.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
            if let result { try result.write(to: d.appendingPathComponent("result.json"), atomically: true, encoding: .utf8) }
            return d
        }
        let named = try make("a", "{\"title\":\"Dana Levi (Acme) — pricing\"}")
        let guest = try make("b", "{\"title\":\"  \",\"guest\":\"Dana Levi\"}")
        let recorded = try make("c", nil)
        for (d, want) in [(named, "Dana Levi (Acme) — pricing"), (guest, "Dana Levi"), (recorded, "Weekly sync")] {
            #expect(CallItem.item(d).title == want)
            #expect(AppController.callName(d) == want)
        }
        #expect(CallTitle.ofCall(meta: [:], result: [:]) == "")
    }

    // The menu reads the same state as Home (CallState): a call between automatic tries is
    // retrying in both, failed only once the last try failed too.
    @Test func menuAndHomeReadTheSameState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("states-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String, _ files: [String]) throws -> URL {
            let d = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try "{\"app\":\"Zoom\"}".write(to: d.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
            for f in files { try "".write(to: d.appendingPathComponent(f), atomically: true, encoding: .utf8) }
            return d
        }
        let retrying = try make("a", [".recorded", ".failed-1"])
        let failed = try make("b", [".recorded", ".failed-1", ".failed-2", ".failed-3"])
        let signedOut = try make("c", [".recorded", ".failed-1", ".auth-error"])
        let waiting = try make("e", [".recorded"])
        for d in [retrying, failed, signedOut, waiting] {
            #expect(CallState.of(d) == CallItem.item(d).state, "\(d.lastPathComponent)")
        }
        #expect(CallState.of(retrying) == .retrying && AppController.menuTag(.retrying) == "↻")
        #expect(CallState.of(failed) == .failed && AppController.menuTag(.failed) == "✗")
        #expect(CallState.of(signedOut) == .signedOut && AppController.menuTag(.signedOut) == "⚠︎")
        // Filing off: a recorded call waits for the owner, unless it is being filed now.
        #expect(CallState.of(waiting) == .filing)
        #expect(CallState.of(waiting, autoProcess: false) == .manual)
        #expect(CallState.of(waiting, autoProcess: false, filing: { _ in true }) == .filing)
        #expect(CallMarkers(failed).failures == 3 && CallMarkers(waiting).failures == 0)
    }

    // deleteVideoAfterDays: only the screen video, only of calls filed long enough ago.
    @Test func oldVideosAreDeletedAndNothingElse() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("videos-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let now = Date()
        func make(_ name: String, filedDaysAgo: Double?) throws -> URL {
            let d = root.appendingPathComponent(name)
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            for f in ["screen.mp4", "screen-2.mp4", "mic.m4a", "system.m4a", "meta.json", "transcript.md"] {
                try "x".write(to: d.appendingPathComponent(f), atomically: true, encoding: .utf8)
            }
            if let days = filedDaysAgo {
                let marker = d.appendingPathComponent(".filed")
                try "".write(to: marker, atomically: true, encoding: .utf8)
                try fm.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86400)], ofItemAtPath: marker.path)
            }
            return d
        }
        let old = try make("2026-11-01_1000_Zoom", filedDaysAgo: 31)
        let recent = try make("2026-12-01_1000_Zoom", filedDaysAgo: 5)
        let unfiled = try make("2026-10-01_1000_Zoom", filedDaysAgo: nil)
        let held = try make("2026-11-02_1000_Zoom", filedDaysAgo: 31)
        let has = { (d: URL, f: String) in fm.fileExists(atPath: d.appendingPathComponent(f).path) }

        // 0 (or less): keep forever.
        #expect(AppController.deleteOldVideos(root: root, days: 0, now: now) { _ in false }.isEmpty)
        #expect(has(old, "screen.mp4"))

        let done = AppController.deleteOldVideos(root: root, days: 30, now: now) { $0.lastPathComponent == held.lastPathComponent }
        #expect(done == [old.lastPathComponent])
        #expect(!has(old, "screen.mp4") && !has(old, "screen-2.mp4"))
        for f in ["mic.m4a", "system.m4a", "meta.json", "transcript.md", ".filed"] { #expect(has(old, f), "\(f)") }
        for d in [recent, unfiled, held] { #expect(has(d, "screen.mp4"), "\(d.lastPathComponent)") }

        #expect(AppController.isScreenVideo("screen.mp4") && AppController.isScreenVideo("screen.part2.mp4"))
        #expect(!AppController.isScreenVideo("mic.m4a") && !AppController.isScreenVideo("screenshot.mp4") && !AppController.isScreenVideo("screen.mp4.json"))
    }

    @Test func folderNamesUseGregorianDatesAndLatinDigits() {
        let at = Date(timeIntervalSince1970: 1_797_172_200)   // 2026-12-13 14:30 UTC
        let utc = TimeZone(identifier: "UTC")!
        #expect(AppController.folderName("Google Meet", at, timeZone: utc) == "2026-12-13_1430_Google-Meet")
        #expect(AppController.folderName("Manual", at, timeZone: TimeZone(identifier: "Asia/Jerusalem")!) == "2026-12-13_1630_Manual")
        #expect(AppController.folderName("Zoom / Teams", at, timeZone: utc) == "2026-12-13_1430_Zoom-Teams")
    }
}
