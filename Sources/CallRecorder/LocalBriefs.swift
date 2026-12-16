import Darwin
import Foundation
import PDFKit

struct LocalBriefs: Identifiable {
    struct Entry: Identifiable, Equatable {
        let id: String
        let title: String
        let start: Date?
        let file: URL
    }

    private struct Snapshot: Decodable {
        let source, snapshotAt: String
        let meetings: [Record]
    }

    private struct Record: Decodable {
        let eventId, title, start, status: String
        let end, pdfPath: String?
        let available, accessVerified: Bool?
    }

    let id: URL
    let snapshotAt: Date?
    let entries: [Entry]

    init?(_ selection: URL) {
        guard selection.isFileURL, selection.host(percentEncoded: false)?.isEmpty != false,
              let info = try? selection.resourceValues(forKeys: [.volumeIsLocalKey, .isDirectoryKey]),
              info.volumeIsLocal == true else { return nil }
        id = selection
        if info.isDirectory == true {
            guard Self.checkedFile(selection, directory: true) != nil,
                  let files = try? FileManager.default.contentsOfDirectory(at: selection,
                        includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
            snapshotAt = nil
            entries = files.compactMap { file -> Entry? in
                guard file.pathExtension.lowercased() == "pdf", Self.isRegular(file) else { return nil }
                return Entry(id: file.path, title: file.deletingPathExtension().lastPathComponent,
                             start: nil, file: file)
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            return
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard selection.pathExtension.lowercased() == "json", let data = Self.read(selection),
              let snapshot = try? decoder.decode(Snapshot.self, from: data),
              snapshot.source == "meeting-prep", let date = Self.date(snapshot.snapshotAt) else { return nil }
        snapshotAt = date
        let root = selection.deletingLastPathComponent().path + "/"
        var seen = Set<String>()
        var rows: [Entry] = []
        for record in snapshot.meetings {
            let key = record.eventId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, seen.insert(key).inserted, let start = Self.date(record.start) else { return nil }
            if let end = record.end {
                guard let finish = Self.date(end), finish >= start else { return nil }
            }
            guard record.available == true, record.accessVerified == true,
                  let path = record.pdfPath, path.hasPrefix(root), !path.contains("\0"),
                  !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
                  (path as NSString).pathExtension.lowercased() == "pdf" else { continue }
            let file = URL(fileURLWithPath: path, isDirectory: false)
            guard file.path == path, Self.isRegular(file) else { continue }
            rows.append(Entry(id: key, title: record.title, start: start, file: file))
        }
        entries = rows.sorted { ($0.start ?? .distantPast, $0.id) < ($1.start ?? .distantPast, $1.id) }
    }

    func document(for entry: Entry) -> PDFDocument? {
        guard LocalBriefs(id)?.entries.contains(entry) == true,
              let data = Self.read(entry.file), data.starts(with: "%PDF-".utf8),
              let document = PDFDocument(data: data), !document.isLocked,
              document.pageCount > 0 else { return nil }
        return document
    }

    private static func date(_ text: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: text) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: text)
    }

    private static func isRegular(_ url: URL) -> Bool {
        checkedFile(url) != nil
    }

    private static func read(_ file: URL) -> Data? {
        guard let handle = checkedFile(file) else { return nil }
        return try? handle.readToEnd()
    }

    // Validate the opened descriptor so a link swap cannot redirect the read.
    private static func checkedFile(_ file: URL, directory: Bool = false) -> FileHandle? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || info.st_nlink == 1, fstatfs(fd, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        return handle
    }
}
