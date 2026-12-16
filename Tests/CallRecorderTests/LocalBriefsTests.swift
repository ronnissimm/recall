import Foundation
import PDFKit
import Testing
@testable import CallRecorder

struct LocalBriefsTests {
    private func withPDF(_ run: (URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        let path = try #require(realpath(fm.temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let pdf = root.appendingPathComponent("Brief.PDF")
        let document = PDFDocument()
        document.insert(PDFPage(), at: 0)
        document.insert(PDFPage(), at: 1)
        try #require(document.write(to: pdf))
        try run(root, pdf)
    }

    @Test func folderOnlyListsLocalFilesAndChecksContentsAgain() throws {
        try withPDF { root, pdf in
            let fm = FileManager.default
            try fm.createSymbolicLink(at: root.appendingPathComponent("link.pdf"), withDestinationURL: pdf)
            try Data().write(to: root.appendingPathComponent("ignore.txt"))
            let briefs = try #require(LocalBriefs(root))
            #expect(briefs.entries.map(\.title) == ["Brief"])
            let entry = try #require(briefs.entries.first)
            #expect(briefs.document(for: entry)?.pageCount == 2)
            try Data("renamed".utf8).write(to: pdf)
            #expect(briefs.document(for: entry) == nil)
            try fm.linkItem(at: pdf, to: root.appendingPathComponent("other.pdf"))
            #expect(LocalBriefs(root)?.entries.isEmpty == true)
        }
    }

    @Test func snapshotRevalidatesAccessAndConfinesPaths() throws {
        try withPDF { root, pdf in
            let file = root.appendingPathComponent("snapshot.json")
            let date = "2026-12-14T14:00:00Z"
            var row: [String: Any] = ["event_id": "one", "title": "Review", "start": date, "status": "ready",
                                      "access_verified": true, "available": true, "pdf_path": pdf.path]
            func write(duplicate: Bool = false) throws {
                let json: [String: Any] = ["source": "meeting-prep", "snapshot_at": date,
                                           "meetings": duplicate ? [row, row] : [row]]
                try JSONSerialization.data(withJSONObject: json).write(to: file)
            }
            try write()
            let briefs = try #require(LocalBriefs(file))
            let entry = try #require(briefs.entries.first)
            #expect(briefs.document(for: entry)?.pageCount == 2)
            try write(duplicate: true)
            #expect(LocalBriefs(file) == nil)
            for flag in ["access_verified", "available"] {
                row[flag] = false
                try write()
                #expect(briefs.document(for: entry) == nil)
                row[flag] = 1
                try write()
                #expect(LocalBriefs(file) == nil)
                row[flag] = true
            }
            let nested = root.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            let inner = nested.appendingPathComponent("snapshot.json")
            try write()
            try FileManager.default.copyItem(at: file, to: inner)
            #expect(LocalBriefs(inner)?.entries.isEmpty == true)
            for path in ["Brief.PDF", "https://example.org/Brief.PDF", nested.path + "/../Brief.PDF"] {
                row["pdf_path"] = path
                try write()
                #expect(LocalBriefs(file)?.entries.isEmpty == true)
            }
        }
    }
}
