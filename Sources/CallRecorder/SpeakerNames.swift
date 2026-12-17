import SwiftUI

/// Fix speaker names (Recent calls): the owner's own name for each voice of a call, where the
/// filing named one wrongly or couldn't name it ("Other side", "Speaker 2"). Saved in the call
/// folder (pipeline/util.py SPEAKER_FIXES), over speakers.json: the transcript, the review page and
/// the notes a later delivery or filing again writes use them. A page or note already made keeps
/// the names it was made with.
struct SpeakerNames {
    static let fileName = ".speaker-names.json"

    struct Voice: Identifiable, Equatable {
        /// The voice's label in transcript.json ("Other side", "Speaker 2", or a voice print's name).
        let id: String
        /// What the filing named it (speakers.json), or "" when it didn't.
        let filed: String
        /// Its first few lines, to tell who it is.
        let sample: [String]
        /// The name in the field: the owner's fix, else the filed name, else "".
        var name: String
        /// How many turns of the transcript are this voice's: a voice that says little is easy to
        /// tell from one that runs the call.
        var turns = 0
    }

    private struct Turn: Decodable { let speaker: String; let text: String }
    private struct Transcript: Decodable { let turns: [Turn] }

    /// The call's voices in the order they first speak. nil when it has no readable transcript.json.
    static func load(_ dir: URL) -> [Voice]? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("transcript.json")),
              let turns = try? JSONDecoder().decode(Transcript.self, from: data).turns else { return nil }
        let filed = strings(dir.appendingPathComponent("speakers.json"))
        let fixes = strings(dir.appendingPathComponent(fileName))
        var order: [String] = []
        var counts: [String: Int] = [:]
        var samples: [String: [String]] = [:]
        for t in turns where !t.speaker.isEmpty {
            if samples[t.speaker] == nil { order.append(t.speaker) }
            let line = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { counts[t.speaker, default: 0] += 1 }   // only turns that say something
            if !line.isEmpty, samples[t.speaker, default: []].count < 2 {
                samples[t.speaker, default: []].append(line.count > 140 ? String(line.prefix(140)) + "…" : line)
            } else if samples[t.speaker] == nil {
                samples[t.speaker] = []
            }
        }
        return order.map { label in
            let f = clean(filed[label] ?? "")
            let given = fixes[label].map(clean)
            // A fix equal to its label means "no name" (the field shows empty).
            let name = given.map { $0 == label ? "" : $0 } ?? (f == label ? "" : f)
            return Voice(id: label, filed: f == label ? "" : f, sample: samples[label] ?? [], name: name,
                         turns: counts[label, default: 0])
        }
    }

    /// "1 turn", "12 turns": beside each voice's label.
    static func turnsText(_ n: Int) -> String { n == 1 ? "1 turn" : "\(n) turns" }

    /// The fixes to save: only the voices whose name differs from what the filing gave. An empty
    /// field for a voice the filing named means "no name" (its label is shown).
    static func fixes(_ voices: [Voice]) -> [String: String] {
        var out: [String: String] = [:]
        for v in voices {
            let name = clean(v.name)
            if name == v.filed { continue }
            out[v.id] = name.isEmpty ? v.id : name
        }
        return out
    }

    /// One line of plain text, at most 80 characters (as the pipeline reads it).
    static func clean(_ s: String) -> String {
        // Control characters only (as the pipeline: never ZWNJ or a direction mark, which names in some scripts need).
        let flat = s.unicodeScalars.map { $0.properties.generalCategory == .control || "*`[]<>|".unicodeScalars.contains($0) ? " " : String($0) }.joined()
        return String(flat.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
    }

    private static func strings(_ file: URL) -> [String: String] {
        if (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { return [:] }
        guard let data = try? Data(contentsOf: file),
              let v = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return v.compactMapValues { $0 as? String }
    }

    /// Saves the fixes, then writes them into transcript.md (deliver.py name-transcript) and rebuilds
    /// the review page when there is one. Off the main thread; true when all of it went through.
    static func save(_ voices: [Voice], in dir: URL) -> Bool {
        // Being filed meanwhile (a rejoined part joining it): a session may be reading transcript.md.
        guard !FileManager.default.fileExists(atPath: dir.appendingPathComponent(".lock").path) else { return false }   // process.sh's
        let file = dir.appendingPathComponent(fileName)
        let fixes = fixes(voices)
        if fixes.isEmpty {
            try? FileManager.default.removeItem(at: file)   // none left (also a link in its place)
        } else {
            guard let data = try? JSONSerialization.data(withJSONObject: fixes, options: [.prettyPrinted, .sortedKeys]),
                  PrivateFile.write(data, to: file) else { return false }
        }
        Log.call(dir, "speaker names fixed by the owner (\(fixes.count))")
        var ok = Pipeline.run(script: "deliver.py", args: ["name-transcript", dir.path], timeout: 60)?.ok == true
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("review.html").path) {
            ok = Pipeline.run(script: "review.py", args: [dir.path], timeout: 300)?.ok == true && ok
        }
        return ok
    }
}

struct SpeakerNamesSheet: View {
    let dir: URL
    @Environment(\.dismiss) private var dismiss
    @State private var voices: [SpeakerNames.Voice]?
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fix speaker names").font(.title2.bold())
            Note("Type who each voice is. Leave a field empty to keep the voice's label. The transcript and review page change now, and filing the call again uses them. A note or Notion page already made keeps its names until then.")
            if let voices {
                if voices.isEmpty {
                    Text("This call's transcript has no voices.").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(voices.indices, id: \.self) { i in
                                HStack(alignment: .top, spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                                            Text(verbatim: voices[i].id).font(.headline).lineLimit(1)
                                            Text(SpeakerNames.turnsText(voices[i].turns))
                                                .font(.callout).foregroundStyle(.secondary).fixedSize()
                                        }
                                        ForEach(voices[i].sample, id: \.self) { line in
                                            Text(verbatim: "“\(line)”").font(.callout).foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    TextField(voices[i].id, text: Binding(
                                        get: { self.voices?[i].name ?? "" },
                                        set: { self.voices?[i].name = $0 }))
                                        .frame(width: 220)
                                        .accessibilityLabel("Name for \(voices[i].id)")
                                }
                            }
                        }.padding(.vertical, 4)
                    }
                }
            } else {
                Text("This call has no transcript to name yet.").foregroundStyle(.secondary)
            }
            if failed { Text("Couldn't save every change (the call may be being filed now). Try again in a minute.").foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") {
                    guard let voices else { return }
                    saving = true
                    failed = false
                    let d = dir
                    DispatchQueue.global(qos: .userInitiated).async {
                        let ok = SpeakerNames.save(voices, in: d)
                        DispatchQueue.main.async {
                            saving = false
                            if ok { dismiss() } else { failed = true }
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || voices?.isEmpty != false)
            }
        }
        .padding(20).frame(width: 600, height: 480)
        .task {
            let d = dir
            voices = await Task.detached { SpeakerNames.load(d) }.value
        }
    }
}
