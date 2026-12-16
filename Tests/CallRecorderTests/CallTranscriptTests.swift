import AppKit
import Testing
@testable import CallRecorder

struct CallTranscriptTests {
    private func withCall(_ run: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        try run(folder)
    }

    @Test func fullTranscriptAndUnsafeFiles() throws {
        try withCall { folder in
            let file = folder.appendingPathComponent("transcript.md")
            let other = folder.appendingPathComponent("other.md")
            #expect(!CallTranscript.available(in: folder))
            try Data(" \n".utf8).write(to: file)
            #expect(CallTranscript(folder, screenshots: false) == nil)
            let text = String(repeating: "Speaker: £20\n", count: 10_000) + "End\n"
            try Data(text.utf8).write(to: file)
            #expect(CallTranscript(folder, screenshots: false)?.text == text)
            let fm = FileManager.default
            try fm.moveItem(at: file, to: other)
            try fm.createSymbolicLink(at: file, withDestinationURL: other)
            #expect(!CallTranscript.available(in: folder))
            try fm.removeItem(at: file)
            try fm.linkItem(at: other, to: file)
            #expect(CallTranscript(folder, screenshots: false) == nil)
        }
    }

    @Test func onlySelectedScreenshotsInCallOrder() throws {
        try withCall { folder in
            func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
            let fm = FileManager.default
            try Data("Hello".utf8).write(to: file("transcript.md"))
            for directory in ["frames", "keyframes", "analysis"] {
                try fm.createDirectory(at: file(directory), withIntermediateDirectories: false)
            }
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
            let extra = Data("hidden payload".utf8)
            try (jpeg + extra).write(to: file("keyframes/1-01-00.jpg"))
            try jpeg.write(to: file("frames/00-02.jpg"))
            try jpeg.write(to: file("frames/00-03.jpg"))
            try fm.createSymbolicLink(at: file("frames/00-04.jpg"), withDestinationURL: file("frames/00-03.jpg"))
            try extra.write(to: file("frames/00-05.jpg"))
            try jpeg.write(to: file("00-06.jpg"))
            let manifest = """
            {"frames":[{"frame":"1-01-00.jpg","caption":"chart"},{"frame":"00-02.jpg"},
                       {"frame":"00-02.jpg"},{"frame":"../00-06.jpg"},{"frame":"00-04.jpg"},{"frame":"00-05.jpg"}]}
            """
            try Data(manifest.utf8).write(to: file("analysis/keyframes.json"))
            let transcript = try #require(CallTranscript(folder, screenshots: true))
            #expect(transcript.slides.map(\.time) == [2, 3660])
            let last = try #require(transcript.slides.last)
            #expect(last.caption == "1:01:00  chart")
            #expect(last.jpeg.range(of: extra) == nil)
            #expect(CallTranscript(folder, screenshots: false)?.slides.isEmpty == true)
            try Data("[]".utf8).write(to: file("keyframes.json"))
            #expect(CallTranscript(folder, screenshots: true)?.slides.isEmpty == true)
        }
    }
}
