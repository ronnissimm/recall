import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

/// Claude Code's sign-in: warn before it ends, open the login, notice when it is back; and the
/// "Set up with Claude" conversation, and the setup Claude does by itself after install.
enum AutoSetUp {
    static var running = false
    static var process: Process?
}

/// The weekly look at recent calls for call types worth adding (suggest only: the owner adds them).
enum TypeSuggest {
    static var running = false
    /// The first try comes 10 minutes after launch (an app relaunched by an update still gets one).
    static var lastTry = Date().addingTimeInterval(-6 * 3600 + 600)
    static let every: TimeInterval = 7 * 86400
}

extension AppController {
    /// Claude Code prints when this Mac's sign-in will end; unattended filing stops after that.
    func checkSignInWarning() {
        guard ExternalAccess.approved() else { return }
        let f = Config.supportDir.appendingPathComponent("claude-signin-warning.txt")
        guard let w = try? String(contentsOf: f, encoding: .utf8), !w.isEmpty else { return }
        let key = "lastSignInWarning", today = ISO8601DateFormatter().string(from: Date()).prefix(10)
        if UserDefaults.standard.string(forKey: key) == String(today) { return }
        UserDefaults.standard.set(String(today), forKey: key)
        notify("\(AI.cli) sign-in ends soon", "Click to sign in again now, or calls stop being filed. (\(w.trimmingCharacters(in: .whitespacesAndNewlines)))", action: "login")
    }

    @objc func setUpWithClaude() { openSetUp(connecting: nil) }

    /// `about`: an integration id from pipeline/integrations.py (its Connect button), or "other":
    /// the conversation starts on connecting that one thing.
    func openSetUp(connecting about: String?) {
        guard ExternalAccess.approved() else { return }
        // The owner is setting up by hand: stop the background run (it changes nothing when stopped).
        if let p = AutoSetUp.process, p.isRunning { Log.write("auto setup stopped: the owner opened Set up with Claude"); p.terminate() }
        let support = Config.supportDir
        let script = Config.setupScript
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let f = support.appendingPathComponent("setup-with-claude.command")
        do {
            let connect = about.flatMap { Integration.validID($0) ? " --connect \(q($0))" : nil } ?? ""
            try "#!/bin/zsh -l\nexec /bin/bash \(q(script.path))\(connect)\n".write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.path)
            NSWorkspace.shared.open(f)
        } catch { Log.write("could not open setup: \(error)") }
    }

    /// Once after a fresh install: Claude fills in by itself what it can find out (who the owner is,
    /// their kinds of calls, coaching, languages) in the background, so the owner only has to
    /// confirm. It never chooses where calls are filed (the script keeps only those few keys from its
    /// edit). Fresh means no welcome window was ever closed and the settings are still the defaults;
    /// an `auto-pending` marker then lets a run that couldn't finish (Claude Code not signed in yet,
    /// offline) be tried again at the next launch. Someone who updates is never set up unasked.
    func autoSetUpIfNew() {
        guard ExternalAccess.approved() else { return }
        let c = Config.load()   // as the file is now (set up by hand since launch, say)
        guard c.aboutUs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              c.notionCallsURL.isEmpty, c.privateNotionURL.isEmpty, c.destinations.isEmpty, !AutoSetUp.running else { return }
        let fm = FileManager.default
        let support = Config.supportDir
        let work = support.appendingPathComponent("setup")
        guard !fm.fileExists(atPath: work.appendingPathComponent("auto-done").path) else { return }
        let pending = work.appendingPathComponent("auto-pending")
        let welcomeSeen = ((try? fm.contentsOfDirectory(atPath: support.path)) ?? [])
            .contains { $0.hasPrefix("welcome-") && $0.hasSuffix("-shown") }
        guard fm.fileExists(atPath: pending.path) || (!welcomeSeen && c.callTypes == Config().callTypes) else { return }
        // Marked before anything else can stop it, so a Mac without Claude Code yet still gets it
        // once Claude Code is there (next launch, or right after signing in).
        try? fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        fm.createFile(atPath: pending.path, contents: nil)
        // Both Claude Code and Codex are here and the owner hasn't picked one: the first run asks
        // first, and choosing starts this (the marker above keeps it owed until then).
        guard !AI.choiceNeeded else { return }
        guard fm.isExecutableFile(atPath: Self.claudePath()) else { return }
        let src = Config.setupScript
        guard fm.fileExists(atPath: src.path) else { Log.write("auto setup: setup-with-claude.sh not found"); return }
        let logURL = work.appendingPathComponent("auto.log")
        fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        guard let log = try? FileHandle(forWritingTo: logURL) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // A login shell, like Terminal: Claude Code finds its PATH and sign-in the same way.
        p.arguments = ["-l", "-c", "exec /bin/bash \"$0\" --auto", src.path]
        p.standardOutput = log; p.standardError = log
        p.terminationHandler = { [weak self] proc in
            try? log.close()
            let status = proc.terminationStatus
            Task { @MainActor in self?.autoSetUpFinished(status, summary: work.appendingPathComponent("auto-summary.txt")) }
        }
        guard ExternalAccess.approved() else { try? log.close(); return }
        do { try p.run() } catch { Log.write("auto setup could not start: \(error)"); return }
        AutoSetUp.running = true
        AutoSetUp.process = p
        Log.write("\(AI.name) is setting things up in the background")
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { if p.isRunning { Log.write("auto setup took too long; stopped"); p.terminate() } }
    }

    @MainActor private func autoSetUpFinished(_ status: Int32, summary: URL) {
        AutoSetUp.running = false
        AutoSetUp.process = nil
        guard status == 0 else { Log.write("auto setup did not finish (exit \(status)); see setup/auto.log"); return }
        config = Config.load()
        let text = ((try? String(contentsOf: summary, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        Log.write("auto setup done")
        notify("\(AI.name) set up Call Recorder",
               (text.isEmpty ? "Your call types and languages are filled in." : String(text.prefix(220)))
                   + " Click to check it and choose where calls are filed.", action: "setup")
        welcome.runCheck()   // the setup check, if its window is open
    }

    /// About once a week, while nothing records or files: Claude looks at the calls filed lately and
    /// may suggest a new call type. Only after setup has run; nothing changes until the owner clicks Add.
    func suggestTypesIfDue() {
        guard ExternalAccess.approved() else { return }
        guard !TypeSuggest.running, !AutoSetUp.running, Date().timeIntervalSince(TypeSuggest.lastTry) > 6 * 3600 else { return }
        guard case .idle = state, processingName == nil, !busy else { return }
        TypeSuggest.lastTry = Date()
        guard SetupState.now(config).done else { return }
        if let checked = TypeSuggestion.read().checked, Date().timeIntervalSince(checked) < TypeSuggest.every { return }
        let py = URL(fileURLWithPath: Pipeline.python)
        let script = URL(fileURLWithPath: Pipeline.script("suggest_types.py"))
        guard FileManager.default.isExecutableFile(atPath: py.path), FileManager.default.fileExists(atPath: script.path),
              FileManager.default.isExecutableFile(atPath: Self.claudePath()) else { return }
        let p = Pipeline.process("suggest_types.py")
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            Task { @MainActor in self?.typeSuggestionsFinished(status) }
        }
        guard ExternalAccess.approved() else { return }
        do { try p.run() } catch { Log.write("type suggestions could not start: \(error)"); return }
        TypeSuggest.running = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { if p.isRunning { p.terminate() } }
    }

    @MainActor private func typeSuggestionsFinished(_ status: Int32) {
        TypeSuggest.running = false
        guard status == 0 else { Log.write("type suggestions did not finish (exit \(status)); tried again later"); return }
        let found = TypeSuggestion.read().suggestions
        // Each suggestion is announced once; the Settings page keeps showing it until Add or Dismiss.
        let key = "typeSuggestionsAnnounced"
        let told = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        let new = found.filter { !told.contains($0.name) }
        Log.write("type suggestions: " + found.map { $0.name }.joined(separator: ", "))
        guard let first = new.first else { return }
        UserDefaults.standard.set(Array(Array(told.union(new.map { $0.name })).suffix(100)), forKey: key)
        let name = SetupState.label(first.name)
        notify("\(AI.name) suggests a new call type",
               "“\(name)”: \(first.count) of your recent calls" + (new.count > 1 ? ", and \(new.count - 1) more" : "")
                   + ". Click to add or dismiss it.", action: "types")
    }

    // MARK: Claude sign-in
    /// Calls whose last filing attempt failed because Claude Code is signed out (as Home shows them).
    /// Run each time the menu opens: only a folder with .auth-error (one look each) is read whole.
    func signedOutCalls() -> [URL] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: config.recordingsURL, includingPropertiesForKeys: nil)) ?? []
        return dirs.filter { fm.fileExists(atPath: $0.appendingPathComponent(".auth-error").path) }
            .filter { CallState.of($0) == .signedOut }
    }

    /// Opens Terminal running `claude auth login` (the browser sign-in page follows from there).
    /// When it succeeds the script drops a marker that tick() picks up to file the waiting calls.
    @objc func signInClicked() { openClaudeLogin(force: true) }
    func openClaudeLogin(force: Bool) {
        guard ExternalAccess.approved() else { return }
        // Opened by itself at most once every 6 hours; a click skips the interval.
        if !force, let t = lastLoginOpened, Date().timeIntervalSince(t) < 6 * 3600 { return }
        lastLoginOpened = Date()
        let support = Config.supportDir
        let claude = Self.claudePath()
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let script = """
        #!/bin/zsh -l
        clear
        echo "Call Recorder: sign in to \(AI.cli) so your calls keep being filed."
        echo "A browser page opens to sign in with your \(AI.account) account."
        echo
        if \(q(claude)) auth login; then
          touch \(q(support.appendingPathComponent("claude-relogged-in").path))
          echo
          echo "Signed in. Call Recorder now files any calls that were waiting. You can close this window."
        else
          echo
          echo "Sign-in did not finish. Try again from the Call Recorder menu (Sign in…)."
        fi
        """
        let f = support.appendingPathComponent("claude-login.command")
        do {
            try script.write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.path)
            Log.write("opening \(AI.cli) sign-in in Terminal")
            NSWorkspace.shared.open(f)
        } catch {
            Log.write("could not open the sign-in: \(error)")
        }
    }

    /// The "claude" the pipeline runs: Claude Code (config.json `claudePath`, written by install.sh), or
    /// pipeline/codex-claude when the owner uses OpenAI's Codex (AI.swift).
    static func claudePath() -> String { AI.runPath() }

    /// The owner picked Claude Code or Codex (the first run asks when both are installed). The calls
    /// waiting on a sign-in try again with the new one, the check runs again (it is about the AI now
    /// in use), and a fresh install's background setup starts if it was waiting for this choice.
    func chooseAI(_ p: AI.Provider) {
        guard AI.choose(p) else { Log.write("could not save the AI choice"); return }
        Log.write("AI: \(p.rawValue)")
        config = Config.load()
        try? FileManager.default.removeItem(at: Config.supportDir.appendingPathComponent("claude-signin-warning.txt"))
        for d in ExternalAccess.approved() ? signedOutCalls() : [] {
            try? FileManager.default.removeItem(at: d.appendingPathComponent(".auth-error"))
            for n in 1...Processor.maxAttempts { try? FileManager.default.removeItem(at: d.appendingPathComponent(".failed-\(n)")) }
            processor.enqueue(d)
        }
        Task { @MainActor [weak self] in self?.welcome.runCheck() }
        autoSetUpIfNew()
    }

    /// After a successful sign-in: forget the warnings and file the calls that were waiting.
    func checkReloggedIn() {
        guard ExternalAccess.approved() else { return }
        let fm = FileManager.default
        let marker = Config.supportDir.appendingPathComponent("claude-relogged-in")
        guard fm.fileExists(atPath: marker.path) else { return }
        try? fm.removeItem(at: marker)
        try? fm.removeItem(at: Config.supportDir.appendingPathComponent("claude-signin-warning.txt"))
        let calls = signedOutCalls()
        Log.write("signed in again; filing \(calls.count) waiting call(s)")
        for d in calls {
            try? fm.removeItem(at: d.appendingPathComponent(".auth-error"))
            for n in 1...Processor.maxAttempts { try? fm.removeItem(at: d.appendingPathComponent(".failed-\(n)")) }
            processor.enqueue(d)
        }
        if !calls.isEmpty { notify("Signed in to \(AI.cli)", "Filing \(calls.count) waiting call(s) now.") }
        autoSetUpIfNew()   // a fresh install whose setup waited on the sign-in
    }
}
