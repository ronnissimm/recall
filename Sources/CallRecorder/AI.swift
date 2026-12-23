import Foundation

/// Which AI writes the notes: Claude Code (Anthropic) or Codex (OpenAI), set by `aiProvider` in
/// config.json. With none set, whichever one is installed (Claude Code when both are; the first run
/// then asks, see `choiceNeeded`). The same rule as pipeline/ai.py.
///
/// With OpenAI, everything that runs "claude" runs pipeline/codex-claude instead, which takes the
/// same arguments and keeps the same limits (pipeline/codex_shim.py). Messages use `name` and `cli`.
enum AI {
    enum Provider: String { case claude, openai }

    private static let lock = NSLock()
    private static var cache: (at: Date, value: [String: Any])?
    /// The settings file's keys (read again at most every two seconds: views ask often). Any thread.
    /// Read as the rest of the app reads them (Config.peekKeys): a half-edited file reads as the
    /// last good copy, as it does for the pipeline (ai.py reads through cfg.load()).
    private static func settings() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        if let c = cache, Date().timeIntervalSince(c.at) < 2 { return c.value }
        let j = Config.peekKeys() ?? [:]
        cache = (Date(), j)
        return j
    }

    private static func forget() { lock.lock(); cache = nil; lock.unlock() }

    /// The owner's choice, or nil when they haven't made one.
    static var chosen: Provider? { (settings()["aiProvider"] as? String).flatMap(Provider.init(rawValue:)) }

    static var provider: Provider {
        if let c = chosen { return c }
        // Set up with Claude Code before (its path saved, even if gone stale): still Claude, so calls
        // never move to another company's AI without the owner choosing it. The same rule as ai.py.
        if claudeCodePath() != nil || !((settings()["claudePath"] as? String) ?? "").isEmpty { return .claude }
        return codexPath() != nil ? .openai : .claude
    }

    static var isOpenAI: Bool { provider == .openai }
    /// What messages call it: "Claude" or "Codex".
    static var name: String { isOpenAI ? "Codex" : "Claude" }
    /// Who reads what is sent, for a line that says so: "Claude", "OpenAI (Codex)" or "your local model"
    /// (`localModel`, run through Codex).
    static var reader: String {
        guard isOpenAI else { return "Claude" }
        let local = (settings()["localModel"] as? String) ?? ""
        return local.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "OpenAI (Codex)" : "your local model"
    }
    /// The program: "Claude Code" or "Codex".
    static var cli: String { isOpenAI ? "Codex" : "Claude Code" }
    /// Where its account is: "claude.ai" or "ChatGPT".
    static var account: String { isOpenAI ? "ChatGPT (or OpenAI API key)" : "claude.ai" }

    static func label(_ p: Provider) -> String { p == .claude ? "Claude Code (Anthropic)" : "Codex (OpenAI)" }

    static var claudeInstalled: Bool { claudeCodePath() != nil }
    static var codexInstalled: Bool { codexPath() != nil }
    /// Both are on this Mac and the owner hasn't said which to use: the first run asks.
    static var choiceNeeded: Bool { chosen == nil && claudeInstalled && codexInstalled }

    static func claudeCodePath() -> String? {
        let fm = FileManager.default
        if let p = settings()["claudePath"] as? String, !p.isEmpty, fm.isExecutableFile(atPath: p) { return p }
        let home = fm.homeDirectoryForCurrentUser.path
        for p in ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            where fm.isExecutableFile(atPath: p) { return p }
        return nil
    }

    static func codexPath() -> String? {
        let fm = FileManager.default
        if let p = settings()["codexPath"] as? String, !p.isEmpty, fm.isExecutableFile(atPath: p) { return p }
        let home = fm.homeDirectoryForCurrentUser.path
        for p in ["\(home)/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex", "\(home)/.npm-global/bin/codex",
                  "\(home)/.volta/bin/codex", "\(home)/.bun/bin/codex"]
            where fm.isExecutableFile(atPath: p) { return p }
        return nil
    }

    /// The stand-in for `claude` that runs Codex (installed with the pipeline).
    static var shimPath: String { Config.supportDir.appendingPathComponent("pipeline/codex-claude").path }

    /// The "claude" the pipeline runs: Claude Code, or codex-claude for OpenAI.
    static func runPath() -> String {
        if isOpenAI { return shimPath }
        return claudeCodePath() ?? "claude"
    }

    /// Saves the owner's choice.
    @discardableResult
    static func choose(_ p: Provider) -> Bool {
        forget()
        defer { forget() }
        var ok = Config.set("aiProvider", p.rawValue)
        if p == .openai, let c = codexPath() { ok = Config.set("codexPath", c) && ok }
        if p == .claude, let c = claudeCodePath() { ok = Config.set("claudePath", c) && ok }
        return ok
    }
}
