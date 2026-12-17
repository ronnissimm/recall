import Foundation
import Testing
@testable import CallRecorder

struct RedoSheetTests {
    @Test func modelNames() {
        for m in ["", "opus", "gpt-5.2", "qwen3:32b", "org/model@v1"] { #expect(RedoSheet.validModel(m)) }
        for m in ["--help", "one two", "a\nb", "x;rm", String(repeating: "a", count: 101)] { #expect(!RedoSheet.validModel(m)) }
    }

    @Test func readsOnlyPlainFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appendingPathComponent("summary.md")
        try Data("Notes".utf8).write(to: real)
        #expect(RedoSheet.read(real) == "Notes")
        let link = folder.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(RedoSheet.read(link) == nil)
        #expect(RedoSheet.read(folder) == nil)
        #expect(RedoSheet.read(folder.appendingPathComponent("missing.md")) == nil)
    }

    @Test func stopReachesARunThatStartsAfterIt() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        let run = RedoSheet.Run()
        run.stop()   // Stop before the app heard the run start
        try p.run()
        run.started(p)
        p.waitUntilExit()
        #expect(p.terminationReason == .uncaughtSignal)
    }
}
