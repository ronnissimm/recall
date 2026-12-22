import AppKit
import SwiftUI

/// Suggest a feature and Report a bug (Settings → AI and updates, and the menu bar): the owner's
/// idea or problem in plain words, written up by their own AI if they like (pipeline/feedback.py
/// write: an idea with no tools; a bug after a look at copies of this Mac's logs, with names and
/// titles taken out, for what really went wrong), then opened on GitHub's new-issue page, filled in, for them to post; or
/// built (an idea) or found in this Mac's logs and fixed (a bug) by their own AI as a pull request
/// (scripts/build-feature.sh, in Terminal). Nothing is posted from here: GitHub's page, or the
/// script's typed yes, is where the owner sends it.
enum SuggestKind: String { case idea, bug }

@MainActor
final class SuggestModel: ObservableObject {
    @Published var kind = SuggestKind.idea
    @Published var idea = ""
    @Published var title = ""
    @Published var details = ""
    @Published var writing = false
    @Published var note = ""
    /// Where ideas go (feedback.py repo): "owner/name", and its issues and Ideas pages.
    @Published var repo = ""
    @Published var ideasURL: URL?
    private var writer: Process?

    var canSend: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !repo.isEmpty && !writing }

    /// Reads where ideas go, off the main thread.
    func load() {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "feedback.py", args: ["repo"], timeout: 20)
            let j = r?.ok == true ? (try? JSONSerialization.jsonObject(with: r!.out)) as? [String: String] : nil
            DispatchQueue.main.async {
                self.repo = Self.validRepo(j?["repo"]) ?? ""
                self.ideasURL = j?["ideas"].flatMap(Self.githubURL)
                if self.repo.isEmpty { self.note = "Couldn't tell which GitHub repo Call Recorder comes from: set feedbackRepo in the settings file." }
            }
        }
    }

    nonisolated static func validRepo(_ s: String?) -> String? {
        guard let s, s.range(of: #"^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$"#, options: .regularExpression) != nil,
              !s.contains("..") else { return nil }
        return s
    }

    /// Only github.com addresses are opened from here.
    nonisolated static func githubURL(_ s: String) -> URL? {
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)), u.scheme == "https", u.host == "github.com" else { return nil }
        return u
    }

    /// The owner's AI turns the idea into a title and a clear request; the owner edits both after.
    func writeUp() {
        let text = String(idea.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        guard !text.isEmpty, !writing else { return }
        let kind = self.kind
        writing = true
        note = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Self.run(["write", kind.rawValue], input: Data(text.utf8), timeout: kind == .bug ? 540 : 150) { p in
                DispatchQueue.main.async { self.writer = p }
            }
            let j = r?.ok == true ? (try? JSONSerialization.jsonObject(with: r!.out)) as? [String: String] : nil
            DispatchQueue.main.async {
                self.writer = nil
                self.writing = false
                if let t = j?["title"], let b = j?["body"] {
                    self.title = t; self.details = b
                    self.note = j?["note"] ?? (kind == .bug ? "\(AI.name) looked in this Mac's logs for the cause. Read it over and change anything before you send it: it is posted publicly."
                                                            : "Read it over and change anything before you send it.")
                } else {
                    self.note = j?["error"] ?? "\(AI.name) couldn't write it up. Write a title and details yourself."
                }
            }
        }
    }

    func cancel() { writer?.terminate() }

    /// GitHub's new-issue page, filled in (feedback.py link adds the version, takes personal bits
    /// out). The owner posts it there.
    func openOnGitHub() {
        guard canSend, let data = payload() else { return }
        note = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Self.run(["link"], input: data, timeout: 20)
            let j = r?.ok == true ? (try? JSONSerialization.jsonObject(with: r!.out)) as? [String: Any] : nil
            let url = (j?["url"] as? String).flatMap(Self.githubURL)
            let cut = j?["cut"] as? Bool == true
            let whole = j?["body"] as? String ?? ""
            DispatchQueue.main.async {
                if let url {
                    if cut {   // the body with personal bits taken out, as on the page
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(whole, forType: .string)
                    }
                    NSWorkspace.shared.open(url)
                    self.note = cut ? "Opened on GitHub. The details were too long for the page, so they are on your clipboard: paste them in, then press Submit."
                                    : "Opened on GitHub: check it and press Submit there."
                    Log.write("suggest: opened a new \(self.kind.rawValue) on GitHub")
                } else {
                    self.note = "Couldn't make the GitHub page" + (r.map { $0.errText.isEmpty ? "." : ": " + String($0.errText.prefix(160)) } ?? ".")
                }
            }
        }
    }

    /// Build it myself: Terminal runs scripts/build-feature.sh with the idea. The owner's own AI
    /// builds and reviews it there, and nothing is sent before they type yes.
    func buildIt() {
        guard canSend, let data = payload() else { return }
        let support = Config.supportDir
        let dir = support.appendingPathComponent("ideas")
        let installed = support.appendingPathComponent("scripts/build-feature.sh")
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../scripts/build-feature.sh").standardized
        let script = FileManager.default.fileExists(atPath: installed.path) ? installed : here
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let stamp = Int(Date().timeIntervalSince1970)
            let idea = dir.appendingPathComponent("idea-\(stamp).json")
            guard PrivateFile.write(data, to: idea) else { throw CocoaError(.fileWriteUnknown) }
            let f = support.appendingPathComponent("build-feature.command")
            try "#!/bin/zsh -l\nexec /bin/bash \(q(script.path)) \(q(idea.path))\n".write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.path)
            NSWorkspace.shared.open(f)
            note = "Terminal is open: \(AI.name) \(kind == .bug ? "looks for the bug and fixes it" : "builds it") there, and you decide at the end whether it is sent."
            Log.write("suggest: \(kind == .bug ? "fix" : "build") it myself started")
        } catch {
            note = "Couldn't start it: \(error.localizedDescription)"
            Log.write("suggest: could not start build-feature: \(error)")
        }
    }

    /// feedback.py with `input` on its stdin. Blocking: never on the main thread. The read end is
    /// closed here once the script has it, so a script that dies early can't leave the write hanging.
    nonisolated private static func run(_ args: [String], input: Data, timeout: TimeInterval,
                                        started: ((Process) -> Void)? = nil) -> Pipeline.Result? {
        let pipe = Pipe()
        signal(SIGPIPE, SIG_IGN)   // a script gone before it read: the write fails instead of ending the app
        return Pipeline.run(script: "feedback.py", args: args, timeout: timeout, stdin: pipe.fileHandleForReading) { p in
            started?(p)
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.write(contentsOf: input)
            try? pipe.fileHandleForWriting.close()
        }
    }

    private func payload() -> Data? {
        try? JSONSerialization.data(withJSONObject: ["kind": kind.rawValue, "title": String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)),
                                                     "body": String(details.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8000))])
    }
}

/// The sheet over the main window.
struct SuggestSheet: View {
    @ObservedObject var model: MainModel
    @StateObject private var s = SuggestModel()
    @State private var showBuild = false
    private var bug: Bool { s.kind == .bug }

    private var buildNote: String {
        let what: String = bug
            ? "It reads copies of this Mac's logs, finds the cause, fixes it with a test, and reviews its own change for bugs. \(AI.name) reads the logs the way it reads your prompts; they are never posted to GitHub, and the copies are deleted after."
            : "It writes the code, runs the tests and reviews its own change for bugs."
        let box: String = AI.isOpenAI ? "It works in a sandbox with no network, so it can't send anything, and without your connectors."
                                       : "It works in a sandbox that keeps it away from your recordings, settings and other files, and without your connectors."
        let logs: String = bug ? " (and any line copied from your logs)" : ""
        return "Terminal opens with \(AI.cli) in a fresh copy of the project. \(what) \(box) You see the whole change before anything leaves your Mac, a check points out anything personal in it\(logs), and only your typed yes opens a draft pull request from your GitHub account. Needs git and GitHub's gh tool, signed in."
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("", selection: $s.kind) {
                        Text("Suggest a feature").tag(SuggestKind.idea)
                        Text("Report a bug").tag(SuggestKind.bug)
                    }
                    .pickerStyle(.segmented).labelsHidden().disabled(s.writing)
                    Note(bug ? "Bug reports are posted publicly on GitHub. Leave out names, meeting titles and anything private."
                             : "Ideas are posted publicly on GitHub, where others can vote on them. Leave out names, companies and anything private.")
                    Text(bug ? "What went wrong, and when?" : "What should it do?").font(.headline)
                    TextEditor(text: $s.idea)
                        .font(.body).frame(minHeight: 70, maxHeight: 110)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                    HStack(spacing: 8) {
                        Button(s.writing ? (bug ? "Reading the logs…" : "Writing…") : "Write it up with \(AI.name)") { s.writeUp() }
                            .disabled(s.writing || s.idea.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if s.writing {
                            ProgressView().controlSize(.small)
                            Button("Stop") { s.cancel() }
                        }
                        Spacer()
                        if let u = s.ideasURL, !bug { Link("See others' ideas", destination: u).font(.callout) }
                    }
                    if bug {
                        Note("\(AI.name) looks in copies of this Mac's logs for the cause, which takes a few minutes. Names and titles found in your latest calls are taken out first, it gets no recording or transcript, and the copies are deleted after.")
                    }
                    Divider()
                    Text("Title").font(.headline)
                    TextField(bug ? "The brief doesn't show for calls from a shared calendar" : "Show the next call's agenda on the Join card",
                              text: $s.title).textFieldStyle(.roundedBorder)
                    Text("Details").font(.headline)
                    TextEditor(text: $s.details)
                        .font(.body).frame(minHeight: 110)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                    if !s.note.isEmpty { Note(s.note) }
                    if showBuild {
                        Card {
                            Text(bug ? "Fix it myself" : "Build it myself").font(.headline)
                            Note(buildNote)
                            HStack {
                                Button(bug ? "Open Terminal and fix it" : "Open Terminal and build it") { s.buildIt() }.disabled(!s.canSend)
                                Button("Not now") { showBuild = false }
                            }
                        }
                    }
                }
                .padding(24)
            }
            Divider()
            HStack {
                Button(bug ? "Fix it myself…" : "Build it myself…") { showBuild = true }.disabled(!s.canSend || showBuild)
                Spacer()
                Button("Close") { model.suggestOpen = false }.keyboardShortcut(.cancelAction)
                Button("Open on GitHub") { s.openOnGitHub() }.keyboardShortcut(.defaultAction).disabled(!s.canSend)
            }
            .padding(12)
        }
        .frame(width: 560, height: 620)
        .onAppear { s.kind = model.suggestKind; s.load() }
        .onDisappear { s.cancel() }
    }
}
