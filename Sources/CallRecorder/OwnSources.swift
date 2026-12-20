import AppKit
import SwiftUI

/// Under "Other sources" (Before a call): add your own context to the brief without a conversation.
/// A tool server of your own (an MCP server: a CRM's, a contacts or messages archive, your notes)
/// is added to the AI you use (pipeline/sources.py add), and its read-only tools then show above
/// with their switch like any connector's. Your own program (briefCommand) is picked, tested and
/// removed here.
struct OwnSourcesView: View {
    @ObservedObject var list: IntegrationsModel
    @State private var name = ""
    @State private var byURL = false
    @State private var target = ""
    @State private var envText = ""
    @State private var working = false
    @State private var note = ""
    @State private var noteOK = true
    @State private var servers: [Added] = []
    @State private var program = ""
    @State private var testNote = ""

    struct Added: Identifiable, Equatable, Decodable {
        var id: String { name }
        let name: String
        let how: String
        let target: String
    }

    var body: some View {
        DisclosureGroup("Add your own source") {
            VStack(alignment: .leading, spacing: 10) {
                Note("A tool server (MCP) your CRM, notes app or archive offers, or a program of your own. The brief only reads from them, and only you see what it finds.")
                // A tool server.
                Text("A tool server").font(.caption.bold()).foregroundStyle(.secondary)
                ForEach(servers) { s in
                    HStack(spacing: 8) {
                        Text(verbatim: s.name).font(.callout)
                        Text(verbatim: s.target).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 6)
                        Button("Remove") { remove(s.name) }.controlSize(.small).disabled(working)
                    }
                }
                HStack(spacing: 8) {
                    TextField("Name, like crm", text: $name).frame(width: 140)
                    Picker("", selection: $byURL) {
                        Text("Command").tag(false)
                        Text("Web address").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                TextField(byURL ? "https://example.com/mcp" : "npx -y @example/crm-mcp", text: $target)
                if !byURL {
                    TextField("Keys it needs, one KEY=value per line (optional)", text: $envText, axis: .vertical)
                        .lineLimit(1...4)
                }
                HStack {
                    Button(working ? "Adding…" : "Add") { add() }
                        .controlSize(.small)
                        .disabled(working || name.trimmingCharacters(in: .whitespaces).isEmpty || target.trimmingCharacters(in: .whitespaces).isEmpty)
                    if !note.isEmpty {
                        Text(verbatim: note).font(.caption).foregroundStyle(noteOK ? Color.secondary : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Divider()
                // Your own program.
                Text("Your own program").font(.caption.bold()).foregroundStyle(.secondary)
                Note("It gets the meeting (title, guests' names and emails) as JSON on its input and prints what the brief should know. For a home-grown CRM, a notes folder or a database.")
                HStack(spacing: 8) {
                    Text(verbatim: program.isEmpty ? "None" : (program as NSString).abbreviatingWithTildeInPath)
                        .font(.callout).foregroundStyle(program.isEmpty ? .secondary : .primary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button("Choose…") { choose() }.controlSize(.small).disabled(working)
                    if !program.isEmpty {
                        Button("Test") { test() }.controlSize(.small).disabled(working)
                        Button("Remove") { setProgram("") }.controlSize(.small).disabled(working)
                    }
                }
                if !testNote.isEmpty {
                    Text(verbatim: testNote).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 4)
        }
        .font(.callout).padding(.leading, 24)
        .onAppear(perform: load)
    }

    private func load() {
        program = Self.programPath(Config.peekKeys()?["briefCommand"])
        DispatchQueue.global(qos: .utility).async {
            let r = Pipeline.run(script: "sources.py", args: ["list"], timeout: 30)
            let rows = (r?.ok == true ? try? JSONDecoder().decode([Added].self, from: r!.out) : nil) ?? []
            DispatchQueue.main.async { servers = rows }
        }
    }

    /// briefCommand as the path of its program ("" when none): a string, or a list's first item.
    static func programPath(_ v: Any?) -> String {
        if let s = v as? String { return s.trimmingCharacters(in: .whitespaces) }
        if let l = v as? [String], let first = l.first { return first }
        return ""
    }

    /// The lines of the keys box that look like KEY=value.
    static func envLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func add() {
        let n = name.trimmingCharacters(in: .whitespaces), t = target.trimmingCharacters(in: .whitespaces)
        var args = ["add", n] + (byURL ? ["--url", t] : ["--command", t])
        // Keys go on the script's input, never on its command line (any program on the Mac can read
        // that while it runs, and it runs for as long as the new server's tools are looked for).
        let keys = byURL ? [] : Self.envLines(envText)
        if !keys.isEmpty { args.append("--env-stdin") }
        working = true
        note = "Adding \(n) and looking at its tools…"
        noteOK = true
        DispatchQueue.global(qos: .userInitiated).async {
            let pipe = Pipe()
            signal(SIGPIPE, SIG_IGN)   // a script gone before it read: the write fails instead of ending the app
            let r = Pipeline.run(script: "sources.py", args: args, timeout: 300, stdin: pipe.fileHandleForReading) { _ in
                // (a few short lines: far under the pipe's buffer, so this never waits on the script)
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.write(contentsOf: Data((keys.joined(separator: "\n") + "\n").utf8))
                try? pipe.fileHandleForWriting.close()
            }
            let j = r.flatMap { try? JSONSerialization.jsonObject(with: $0.out) as? [String: Any] }
            DispatchQueue.main.async {
                working = false
                let ok = j?["ok"] as? Bool == true
                note = j?["message"] as? String ?? "Couldn't add it: reinstall with scripts/install.sh"
                noteOK = ok
                if ok {
                    Log.write("brief: source \(n) added (\(byURL ? "address" : "command"))")
                    name = ""; target = ""; envText = ""
                    load()
                    list.refresh(force: true)
                }
            }
        }
    }

    private func remove(_ n: String) {
        working = true
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "sources.py", args: ["remove", n], timeout: 120)
            let j = r.flatMap { try? JSONSerialization.jsonObject(with: $0.out) as? [String: Any] }
            DispatchQueue.main.async {
                working = false
                note = j?["message"] as? String ?? "Couldn't remove it."
                noteOK = j?["ok"] as? Bool == true
                if noteOK { Log.write("brief: source \(n) removed") }
                load()
                list.refresh(force: true)
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the program the brief runs before each meeting (it must be executable)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            testNote = "That file can't run as a program. Make it executable (chmod +x) and choose it again."
            return
        }
        if setProgram(url.path) { test() }
    }

    @discardableResult
    private func setProgram(_ path: String) -> Bool {
        guard Config.set("briefCommand", path) else { testNote = "Couldn't save it: check the settings file."; return false }
        Log.write(path.isEmpty ? "brief: own program removed" : "brief: own program set")
        program = path
        testNote = ""
        list.refresh(force: true)
        return true
    }

    private func test() {
        working = true
        testNote = "Running it with a made-up meeting…"
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "sources.py", args: ["test-command"], timeout: 150)
            let j = r.flatMap { try? JSONSerialization.jsonObject(with: $0.out) as? [String: Any] }
            DispatchQueue.main.async {
                working = false
                guard let j else { testNote = "Couldn't run the test: reinstall with scripts/install.sh"; return }
                let secs = (j["seconds"] as? NSNumber)?.doubleValue ?? 0
                if j["ok"] as? Bool == true {
                    let out = (j["output"] as? String ?? "").split(separator: "\n").prefix(6).joined(separator: "\n")
                    testNote = "Works (\(String(format: "%.1f", secs)) s). It said:\n" + out
                } else {
                    testNote = j["error"] as? String ?? "It didn't work."
                }
            }
        }
    }
}
