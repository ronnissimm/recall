import CryptoKit
import SwiftUI

struct ParticipantNames {
    struct Turn: Decodable {
        let start, end: Double
        let speaker, text: String

        // Same bytes as review.py. Reordering the transcript must never move an edit to another line.
        var fingerprint: String {
            var data = Data()
            for number in [start, end] {
                withUnsafeBytes(of: number.bitPattern.bigEndian) { data.append(contentsOf: $0) }
            }
            withUnsafeBytes(of: UInt64(speaker.utf8.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: speaker.utf8)
            data.append(contentsOf: text.utf8)
            return digest(data)
        }
    }

    private static func digest(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private struct Transcript: Decodable { let turns: [Turn] }
    private struct Overrides: Codable {
        var version = 1
        var speakers = [String: String]()
        var individual = [String: String]()
    }

    let turns: [Turn]
    let labels: [String]
    let keys: [String]
    let ambiguous: Set<String>
    let generated: [String: String]
    var speakers: [String: String]
    var individual: [String: String]
    private let groupKeys: [String: String]
    private let dir: URL
    private let transcript: Data
    private let original: Data?

    private static func readOverrides(_ dir: URL) throws -> Data? {
        let path = dir.appendingPathComponent("participant-names.json").path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
        return try file.readToEnd() ?? Data()
    }

    static func load(_ dir: URL) throws -> ParticipantNames {
        let decoder = JSONDecoder()
        let transcript = try Data(contentsOf: dir.appendingPathComponent("transcript.json"))
        let turns = try decoder.decode(Transcript.self, from: transcript).turns
        let keys = turns.map(\.fingerprint)
        let groups = Dictionary(grouping: turns.indices, by: { turns[$0].speaker })
        let groupKeys = groups.mapValues { indices in digest(Data(indices.map { keys[$0] }.sorted().joined().utf8)) }
        let duplicates = Dictionary(grouping: keys, by: { $0 }).filter { $0.value.count > 1 }
        let generated = (try? decoder.decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("speakers.json")))) ?? [:]
        let original = try readOverrides(dir)
        let edits = try original.map { try decoder.decode(Overrides.self, from: $0) } ?? Overrides()
        guard edits.version == 1 else { throw CocoaError(.fileReadUnknown) }
        return ParticipantNames(turns: turns, labels: groups.keys.sorted(), keys: keys,
                                ambiguous: Set(duplicates.keys), generated: generated,
                                speakers: groupKeys.compactMapValues { edits.speakers[$0] },
                                individual: edits.individual, groupKeys: groupKeys, dir: dir,
                                transcript: transcript, original: original)
    }

    func defaultName(_ label: String) -> String {
        for value in [speakers[label], generated[label]] {
            if let name = value?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        }
        return label
    }

    func name(for turn: Turn) -> String {
        let key = turn.fingerprint
        if !ambiguous.contains(key), let name = individual[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty { return name }
        return defaultName(turn.speaker)
    }

    func save() throws {
        guard try Data(contentsOf: dir.appendingPathComponent("transcript.json")) == transcript,
              try Self.readOverrides(dir) == original else {
            throw NSError(domain: "ParticipantNames", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The transcript or saved names changed. Reopen the editor before saving."
            ])
        }
        var edits = Overrides()
        for (label, key) in groupKeys {
            if let name = speakers[label]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                edits.speakers[key] = name
            }
        }
        for key in keys where !ambiguous.contains(key) {
            if let name = individual[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                edits.individual[key] = name
            }
        }
        let data = try JSONEncoder().encode(edits)
        guard PrivateFile.write(data, to: dir.appendingPathComponent("participant-names.json")) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

struct ParticipantNamesSheet: View {
    let dir: URL
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var names: ParticipantNames?
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Name participants").font(.title2.bold())
            Text("Set a name for each speaker. If several people share a label, enter their names on individual lines. Clear a field to restore its default.")
            if let binding = Binding($names) {
                ParticipantEditor(names: binding)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Text("Changes apply to this call’s local review.").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save and open review") {
                    guard let names else { return }
                    do {
                        try names.save()
                        dismiss()
                        onSave()
                    } catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(names?.turns.isEmpty != false)
            }
        }
        .padding(20).frame(width: 720, height: 560)
        .onAppear {
            do {
                names = try ParticipantNames.load(dir)
                if names?.turns.isEmpty == true { error = "This transcript has no lines to name." }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct ParticipantEditor: View {
    @Binding var names: ParticipantNames

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                Text("Speaker defaults").font(.headline)
                ForEach(names.labels, id: \.self) { label in
                    HStack {
                        Text(verbatim: label)
                        Spacer()
                        TextField(names.generated[label] ?? label, text: Binding(
                            get: { names.speakers[label] ?? "" }, set: { names.speakers[label] = $0 }))
                            .frame(width: 210)
                    }
                }
                Divider()
                Text("Individual lines").font(.headline)
                ForEach(names.turns.indices, id: \.self) { index in
                    let turn = names.turns[index]
                    let key = names.keys[index]
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(turn.start.formatted(.number.precision(.fractionLength(1)))) s · \(turn.speaker)")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: turn.text).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if names.ambiguous.contains(key) {
                            Text("Identical lines share the speaker default.").font(.caption).frame(width: 210)
                        } else {
                            TextField(names.defaultName(turn.speaker), text: Binding(
                                get: { names.individual[key] ?? "" }, set: { names.individual[key] = $0 }))
                                .frame(width: 210)
                        }
                    }
                }
            }.padding(4)
        }
    }
}
