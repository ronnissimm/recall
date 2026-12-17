import SwiftUI

/// Redo with another AI (Home → Recent calls → a call's … menu): the call's notes (summary,
/// coaching, action items, follow-up draft) written again by another AI or model, beside the ones
/// it has. Keep this version files the call again from the start with them (pipeline/redo.py keep):
/// its Notion page from before goes to the Notion trash and the call gets a new page. Nothing is
/// sent until the owner has seen, and may cut, the transcript that goes. Based on Julian Levy's
/// "Review a task with Codex" (recall #35).
struct RedoSheet: View {
    enum Stage: Equatable {
        case loading, refused(String), editing, reviewing, running, compare, keeping, failed(String)
    }

    let folder: URL
    /// The new notes were kept: the app files the call again (AppController.fileAgainAfterRedo).
    let onKept: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.appearsActive) private var active
    @State private var covered = false
    @State private var stage = Stage.loading
    @State private var choices: [String] = []
    @State private var current = ""
    @State private var which = ""
    @State private var model = ""
    @State private var original = ""
    @State private var draft = ""
    @State private var newDir: URL?
    @State private var part = Part.summary
    @State private var confirmKeep = false
    @State private var notice = ""
    /// The run going now: Stop reaches its process even before the app hears it started, and a
    /// stopped run's late answer never touches a newer one.
    @State private var running: Run?

    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var stopped = false
        func started(_ p: Process) {
            lock.lock(); process = p; let stop = stopped; lock.unlock()
            if stop { p.terminate() }
        }
        func stop() {
            lock.lock(); stopped = true; let p = process; lock.unlock()
            p?.terminate()
        }
    }

    enum Part: String, CaseIterable { case summary = "Summary", coaching = "Coaching", followUp = "Follow-up" }

    static let names = ["claude": "Claude", "openai": "OpenAI (Codex)", "local": "Your local model"]
    private var whichName: String { Self.names[which] ?? which }
    private var modelName: String { model.isEmpty ? whichName : "\(whichName), \(model)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Redo with another AI").font(.title2.bold())
                Spacer()
                Button(stage == .running ? "Stop" : "Close") { close() }
                    .keyboardShortcut(.cancelAction)
            }
            Text("Writes this call's notes again (summary, coaching, action items and the follow-up draft) with the AI you choose, without changing anything until you keep them.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if covered || !active {
                // Hidden while another app is in front: this window may be on a shared screen.
                VStack(spacing: 12) {
                    Label("Hidden while you're in another app", systemImage: "eye.slash")
                    Button("Show") { covered = false }.disabled(!active)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
            }
        }
        .padding(22)
        .frame(width: 720, height: 560)
        .onChange(of: active) { _, isActive in if !isActive { covered = true } }
        .onAppear(perform: load)
        .onDisappear {
            running?.stop()
            running = nil
            if stage != .keeping { Self.discard(folder) }
            draft = ""
            original = ""
        }
        .alert("Keep the new notes?", isPresented: $confirmKeep) {
            Button("Cancel", role: .cancel) {}
            Button("Keep and file again") { keep() }
        } message: {
            Text("The call is filed again from the start with these notes. If it has a Notion page, that page goes to the Notion trash (you can restore it there for 30 days) and the call gets a new one, so links to the old page stop working. Folders, Apple Notes and webhooks get the new version.")
        }
    }

    @ViewBuilder private var content: some View {
        switch stage {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .refused(let why):
            Text(why.prefix(1).uppercased() + why.dropFirst() + ".")
            Spacer()
        case .editing:
            HStack {
                Picker("AI", selection: $which) {
                    ForEach(choices, id: \.self) { Text((Self.names[$0] ?? $0) + ($0 == current ? " (what your calls use)" : "")).tag($0) }
                }
                .frame(maxWidth: 300)
                TextField(which == "claude" ? "Model (blank: Claude's default), e.g. opus" : "Model (blank: the default)", text: $model)
                    .frame(maxWidth: 300)
            }
            Text("The transcript that is sent. Cut any lines you don't want to share; the new notes are made only from what is left.")
                .font(.headline)
            TextEditor(text: $draft)
                .autocorrectionDisabled()
                .font(.body.monospaced())
                .accessibilityLabel("Transcript to send")
                .border(.separator)
            HStack {
                if draft != original { Button("Put back the whole transcript") { draft = original } }
                Spacer()
                Button("Review what is sent") { stage = .reviewing }
                    .disabled(which.isEmpty || !Self.validModel(model) || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .reviewing:
            Text("Sent to \(modelName)").font(.headline)
            Text((draft == original
                  ? "The whole transcript, the call's audio statistics, screen stills"
                  : "The transcript below (with your cuts), the call's audio statistics and screen stills (none from the lines you cut)")
                 + ", the invite (who was invited, and their Contacts card for a phone call), any LinkedIn matches and earlier-call notes, with the app's usual instructions for notes: those hold your name, what you wrote about your company, your voice-print notes and the addresses of your Notion databases. Nothing goes to Notion, your calendar or the web.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            plainText(draft)
            HStack {
                Button("Redo with \(whichName)", action: run).buttonStyle(.borderedProminent)
                Spacer()
                Button("Back") { stage = .editing }
            }
        case .running:
            ProgressView("Writing new notes with \(modelName)… This can take a few minutes.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .compare:
            Picker("", selection: $part) { ForEach(Part.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden()
            HStack(alignment: .top, spacing: 12) {
                column("Now", text(folder, part))
                column("New, by \(modelName)", newDir.map { text($0.appendingPathComponent("analysis"), part) } ?? "")
            }
            if !notice.isEmpty { Text(notice).foregroundStyle(.orange) }
            HStack {
                Button("Keep the new notes…") { notice = ""; confirmKeep = true }.buttonStyle(.borderedProminent)
                Spacer()
                Button("Try another AI") { Self.discard(folder); newDir = nil; stage = .editing }
            }
        case .keeping:
            ProgressView("Keeping the new notes…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let why):
            Text(why).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Back") { stage = .editing }
        }
    }

    private func column(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            plainText(body.isEmpty ? "(none)" : body)
        }
        .frame(maxWidth: .infinity)
    }

    private func plainText(_ text: String) -> some View {
        ScrollView {
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .border(.separator)
    }

    /// What a part of the notes says, in a folder (the call's own, or the redo's analysis/).
    private func text(_ dir: URL, _ part: Part) -> String {
        switch part {
        case .summary: return Self.read(dir.appendingPathComponent("summary.md")) ?? ""
        case .coaching: return Self.read(dir.appendingPathComponent("feedback.md")) ?? ""
        case .followUp:
            guard let data = Self.read(dir.appendingPathComponent("followup.json")).map({ Data($0.utf8) }),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
            return [o["subject"] as? String, o["body"] as? String].compactMap { $0 }.joined(separator: "\n\n")
        }
    }

    static func validModel(_ m: String) -> Bool {
        m.isEmpty || m.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._:\/@-]{0,99}/#) != nil
    }

    /// A plain file of the call's, never through a link (Julian's reader).
    static func read(_ url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 20_000_000,
              let data = try? file.readToEnd() else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func discard(_ folder: URL) {
        DispatchQueue.global(qos: .utility).async { _ = Pipeline.run(script: "redo.py", args: ["discard", folder.path], timeout: 30) }
    }

    private func load() {
        let dir = folder
        DispatchQueue.global(qos: .userInitiated).async {
            let check = Pipeline.run(script: "redo.py", args: ["check", dir.path], timeout: 30)
            let list = Pipeline.run(script: "redo.py", args: ["choices"], timeout: 30)
            let transcript = Self.read(dir.appendingPathComponent("transcript.md")) ?? ""
            DispatchQueue.main.async {
                guard let check else { stage = .refused("couldn't run the recorder's pipeline: reinstall with scripts/install.sh"); return }
                guard check.ok else { stage = .refused(check.lastLine()); return }
                let o = (list.flatMap { try? JSONSerialization.jsonObject(with: $0.out) as? [String: Any] }) ?? [:]
                choices = ["claude", "openai", "local"].filter { o[$0] as? Bool == true }
                current = o["current"] as? String ?? ""
                // Another AI than the calls' own first: that is what a second opinion is for. Not
                // for an owner whose calls stay on this Mac: their own local model (another model
                // of it), so nothing leaves the Mac unless they choose a cloud one.
                which = current == "local" && choices.contains("local") ? "local"
                    : choices.first { $0 != current } ?? choices.first ?? ""
                guard !choices.isEmpty else { stage = .refused("no AI is set up on this Mac"); return }
                guard !transcript.isEmpty else { stage = .refused("this call's transcript couldn't be read"); return }
                original = transcript
                draft = transcript
                stage = .editing
            }
        }
    }

    private func run() {
        guard stage == .reviewing, active, !covered else { return }
        stage = .running
        let run = Run()
        running = run
        let dir = folder, args = ["run", folder.path, which] + (model.isEmpty ? [] : [model])
        // The whole transcript: nothing on stdin, so the session reads it as the first filing did
        // (with its voice labels). A cut one: exactly what is left.
        let input: Data? = draft == original ? nil : Data(draft.utf8)
        Log.call(dir, "redoing its notes with \(which)\(model.isEmpty ? "" : " (\(model))")\(input == nil ? "" : ", transcript cut")")
        DispatchQueue.global(qos: .userInitiated).async {
            let pipe = Pipe()
            if let input {
                DispatchQueue.global().async {
                    try? pipe.fileHandleForWriting.write(contentsOf: input)
                    try? pipe.fileHandleForWriting.close()
                }
            } else {
                try? pipe.fileHandleForWriting.close()
            }
            let r = Pipeline.run(script: "redo.py", args: args, timeout: 2800, stdin: pipe.fileHandleForReading,
                                 started: { p in run.started(p) })
            DispatchQueue.main.async {
                guard running === run, stage == .running else { return }   // stopped meanwhile
                running = nil
                let last = r?.lastLine(400) ?? ""
                if let r, r.ok, last.hasPrefix("/") {
                    newDir = URL(fileURLWithPath: last)
                    part = .summary
                    stage = .compare
                    Log.call(dir, "new notes ready to compare")
                } else {
                    let why = last.hasPrefix("failed: ") || last.hasPrefix("refused: ") ? String(last.split(separator: " ", maxSplits: 1).last ?? "") : last
                    Log.call(dir, "redoing its notes didn't finish: \(why)")
                    stage = .failed("Couldn't redo the notes: " + (why.isEmpty ? "see pipeline.log in the call's folder" : why))
                }
            }
        }
    }

    private func keep() {
        stage = .keeping
        let dir = folder, which = which
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "redo.py", args: ["keep", dir.path, which], timeout: 120)
            DispatchQueue.main.async {
                if let r, r.status == 30 {
                    onKept(dir)
                    dismiss()
                } else if let r, r.status == 15 {
                    // Being filed right now: the new notes are still here to keep in a moment.
                    notice = "The call is being filed right now. Try Keep again in a minute."
                    stage = .compare
                } else if let r, r.status == 1 {
                    stage = .failed("Couldn't keep them: " + r.lastLine() + ". Nothing was changed.")
                } else {
                    stage = .failed("Couldn't keep them: " + (r?.lastLine() ?? "the recorder's pipeline didn't run")
                                    + ". The call may be half changed: see pipeline.log in its folder.")
                }
            }
        }
    }

    private func close() {
        if let run = running { run.stop(); running = nil; stage = .editing; return }
        dismiss()
    }
}
