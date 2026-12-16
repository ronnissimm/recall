import SwiftUI
import UniformTypeIdentifiers

struct CRMUpdate: Equatable, Identifiable {
    let id: URL
    let startedAt: String
    let callType: String
    let summary: String
    let destination: String

    private struct ResultRow: Decodable {
        let filed: Bool
        let duplicate, local: Bool?
        let call_type, one_line, destination: String
    }

    private struct Metadata: Decodable { let startedAt: String }

    static func read(_ folder: URL, config: Config) -> CRMUpdate? {
        let fm = FileManager.default
        let root = config.recordingsURL.standardizedFileURL
        guard folder.isFileURL, folder.standardizedFileURL.deletingLastPathComponent().path == root.path,
              folder.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().appendingPathComponent(folder.lastPathComponent).path,
              let files = try? fm.contentsOfDirectory(atPath: folder.path),
              Set(files).isDisjoint(with: [".asking", ".skipped", ".continued", ".merged", ".short", ".lock", ".deliver-pending"])
        else { return nil }
        func regular(_ name: String) -> URL? {
            let file = folder.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.referenceCount] as? NSNumber)?.intValue == 1 else { return nil }
            return file
        }
        let decoder = JSONDecoder()
        guard regular(".recorded") != nil, regular(".filed") != nil,
              let result = regular("result.json"), let meta = regular("meta.json"),
              let row = try? decoder.decode(ResultRow.self, from: Data(contentsOf: result)),
              row.filed, row.duplicate != true, row.local != true,
              !["", "personal", "empty"].contains(row.call_type), config.callTypes[row.call_type] != nil,
              !["", "local", "ask"].contains(row.destination),
              let info = try? decoder.decode(Metadata.self, from: Data(contentsOf: meta)),
              ISO8601DateFormatter().date(from: info.startedAt) != nil else { return nil }
        if files.contains(".call-type") {
            guard let file = regular(".call-type"), let value = try? String(contentsOf: file, encoding: .utf8),
                  value.trimmingCharacters(in: .whitespacesAndNewlines) == row.call_type else { return nil }
        }
        return CRMUpdate(id: folder, startedAt: info.startedAt, callType: row.call_type,
                         summary: row.one_line, destination: row.destination)
    }

    func preview(reference: String, note: String, includeStart: Bool, includeType: Bool) -> Data? {
        let ref = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty, !text.isEmpty else { return nil }
        var fields = ["reference": ref, "note": text]
        if includeStart { fields["startedAt"] = startedAt }
        if includeType { fields["callType"] = callType }
        return try? JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
    }

    enum Failure: Error { case changed, destination }

    func save(_ data: Data, to file: URL, config: Config) throws {
        guard Self.read(id, config: config) == self else { throw Failure.changed }
        guard file.isFileURL, file.pathExtension.lowercased() == "json",
              let path = realpath(file.deletingLastPathComponent().path, nil) else { throw Failure.destination }
        defer { free(path) }
        let parent = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let root = config.recordingsURL.resolvingSymlinksInPath()
        var relation = FileManager.URLRelationship.other
        try FileManager.default.getRelationship(&relation, ofDirectoryAt: root, toItemAt: parent)
        let values = try parent.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey])
        guard relation == .other, values.volumeIsLocal == true, values.isUbiquitousItem != true
        else { throw Failure.destination }

        // Publish only complete files. A watching inbox may import a JSON file immediately.
        let directory = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.destination }
        defer { close(directory) }
        let temp = ".\(UUID().uuidString).tmp"
        let fd = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.destination }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlinkat(directory, temp, 0) }
        try writer.write(contentsOf: data)
        try writer.synchronize()
        try writer.close()
        guard renameatx_np(directory, temp, directory, file.lastPathComponent, UInt32(RENAME_EXCL)) == 0
        else { throw Failure.destination }
    }
}

struct CRMUpdateSheet: View {
    let update: CRMUpdate
    @ObservedObject var model: MainModel
    @Environment(\.dismiss) private var dismiss
    @State private var reference = ""
    @State private var note = ""
    @State private var includeStart = false
    @State private var includeType = false
    @State private var error = ""

    var body: some View {
        let preview = update.preview(reference: reference, note: note, includeStart: includeStart, includeType: includeType)
        VStack(alignment: .leading, spacing: 10) {
            Text("Review CRM update").font(.title2.bold())
            Text(verbatim: "Filed to \(update.destination) · \(update.startedAt) · \(update.callType)")
            Text("Choose a trusted local inbox. Other apps may sync or import this file immediately. Check the note for sensitive details.")
            TextField("CRM record reference", text: $reference)
            Button("Use call summary") { note = update.summary }.disabled(!note.isEmpty)
            TextEditor(text: $note).frame(height: 85).accessibilityLabel("Note")
            Toggle("Include start time", isOn: $includeStart)
            Toggle("Include call type", isOn: $includeType)
            Text("JSON to save").bold()
            ScrollView {
                Text(verbatim: preview.map { String(decoding: $0, as: UTF8.self) } ?? "Enter a reference and note to preview.")
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 120)
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save JSON…") { if let preview { save(preview) } }.disabled(preview == nil)
            }
        }.padding(20).frame(width: 520)
    }

    private func save(_ preview: Data) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "update-\(UUID().uuidString).json"
        panel.message = "Choose a new file in your local CRM inbox. Existing files are protected."
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            guard !model.actions.isFiling(update.id), !model.refiling.contains(update.id),
                  !model.refilingElsewhere.contains(update.id) else { throw CRMUpdate.Failure.changed }
            try update.save(preview, to: file, config: model.actions.config())
            dismiss()
        } catch CRMUpdate.Failure.changed {
            error = "The call changed. Close this sheet and review the call again."
        } catch {
            self.error = "Couldn’t save. Choose a new filename in a writable local folder outside your recordings."
        }
    }
}
