import Foundation

/// What a call cost in AI tokens: the lines pipeline/usage.py (and the brief written ahead) keep
/// in the call's usage.jsonl, added up the same way usage.py's summary does. A call filed before
/// that file existed shows its analysis and filing sessions from their output files.
struct CallUsage: Equatable {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
    /// Dollars, for the runs that said (Claude Code's estimate at API prices); nil when none did.
    var cost: Double?
    /// Some run gave no cost (Codex never does).
    var costUnknown = false
    /// (step, tokens, dollars or nil) in the order they first ran.
    var steps: [(step: String, tokens: Int, cost: Double?)] = []

    var tokens: Int { input + output + cacheRead + cacheWrite }

    static let file = "usage.jsonl"
    static let stepNames = ["analysis", "filing", "refile", "brief", "explain", "summarize", "follow-up", "redo"]
    private static let maxRead = 1 << 20

    static func == (a: CallUsage, b: CallUsage) -> Bool {
        a.input == b.input && a.output == b.output && a.cacheRead == b.cacheRead && a.cacheWrite == b.cacheWrite
            && a.cost == b.cost && a.costUnknown == b.costUnknown && a.steps.map(\.step) == b.steps.map(\.step)
            && a.steps.map(\.tokens) == b.steps.map(\.tokens)
    }

    private static func int(_ v: Any?) -> Int {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return 0 }
        let d = n.doubleValue
        return d.isFinite && d > 0 ? Int(min(d, 1e12)) : 0   // with usage.py's cap: no sum can overflow
    }

    private static func dollars(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite && d >= 0 && d < 1e6 ? d : nil
    }

    private static func data(_ f: URL) -> Data? {
        guard let v = try? f.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey]),
              v.isSymbolicLink != true, (v.fileSize ?? 0) <= maxRead else { return nil }
        return try? Data(contentsOf: f)
    }

    private static func lines(_ f: URL) -> [[String: Any]] {
        guard let d = data(f) else { return [] }
        let text = String(decoding: d, as: UTF8.self)   // a bad byte spoils one line, not the file
        return text.split(separator: "\n").compactMap { l in
            guard let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any],
                  let s = o["step"] as? String, stepNames.contains(s) else { return nil }
            return o
        }
    }

    /// A Claude Code (or codex-claude) final JSON result, as one line: modelUsage, else usage.
    private static func fromResult(_ j: [String: Any], step: String) -> [String: Any]? {
        var e: [String: Any] = ["step": step]
        var i = 0, o = 0, r = 0, w = 0
        if let mu = j["modelUsage"] as? [String: Any] {
            for case let m as [String: Any] in mu.values {
                i += int(m["inputTokens"]); o += int(m["outputTokens"])
                r += int(m["cacheReadInputTokens"]); w += int(m["cacheCreationInputTokens"])
            }
        }
        if i + o + r + w == 0, let u = j["usage"] as? [String: Any] {
            i = int(u["input_tokens"]); o = int(u["output_tokens"])
            r = int(u["cache_read_input_tokens"]); w = int(u["cache_creation_input_tokens"])
        }
        guard i + o + r + w > 0 else { return nil }
        e["input"] = i; e["output"] = o; e["cache_read"] = r; e["cache_write"] = w
        if let c = dollars(j["total_cost_usd"]) { e["cost"] = c }
        return e
    }

    /// A call filed before usage.jsonl: its sessions' last outputs.
    private static func old(_ d: URL) -> [[String: Any]] {
        [("analysis_output.json", "analysis"), ("claude_output.json", "filing")].compactMap { name, step in
            guard let data = data(d.appendingPathComponent(name)),
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  j["type"] as? String == "result" else { return nil }
            return fromResult(j, step: step)
        }
    }

    /// The call's count, its parts' included; nil when no run said how many tokens it used.
    static func load(_ d: URL, meta: [String: Any]) -> CallUsage? {
        var all = lines(d.appendingPathComponent(file))
        // A session that ran before usage.jsonl: from its output file (usage.py's entries()).
        let ran = Set(all.compactMap { $0["step"] as? String })
        all += old(d).filter { !ran.contains($0["step"] as? String ?? "") }
        let root = d.deletingLastPathComponent()
        var seen: Set<String> = [d.lastPathComponent]
        for case let p as String in (meta["parts"] as? [Any]) ?? [] where !p.isEmpty && !p.contains("/") && p != "." && p != ".." {
            guard seen.insert(p).inserted else { continue }
            all += lines(root.appendingPathComponent(p).appendingPathComponent(file))
        }
        var u = CallUsage()
        for e in all {
            let t = (int(e["input"]), int(e["output"]), int(e["cache_read"]), int(e["cache_write"]))
            u.input += t.0; u.output += t.1; u.cacheRead += t.2; u.cacheWrite += t.3
            let step = e["step"] as? String ?? "", c = dollars(e["cost"])
            if let c { u.cost = (u.cost ?? 0) + c } else { u.costUnknown = true }
            let n = t.0 + t.1 + t.2 + t.3
            if let k = u.steps.firstIndex(where: { $0.step == step }) {
                u.steps[k].tokens += n
                if let c { u.steps[k].cost = (u.steps[k].cost ?? 0) + c }
            } else {
                u.steps.append((step, n, c))
            }
        }
        return u.tokens > 0 ? u : nil
    }

    /// Briefs written ahead whose tokens were counted already (main thread): one call each.
    private static var briefsCounted = Set<String>()

    /// A brief written ahead (brief.py --ready, `file`) is shown for this call: the tokens it used count for it.
    static func addBrief(_ ahead: [String: Any], from file: URL, to d: URL) {
        guard briefsCounted.insert(file.path).inserted else { return }
        let now = Int(Date().timeIntervalSince1970)
        var text = ""
        for case let e as [String: Any] in (ahead["usage"] as? [Any]) ?? [] {
            var l: [String: Any] = ["at": now, "step": "brief", "ai": (e["ai"] as? String) == "openai" ? "openai" : "claude"]
            for k in ["input", "output", "cache_read", "cache_write"] { l[k] = int(e[k]) }
            if let c = dollars(e["cost"]) { l["cost"] = c }
            if let data = try? JSONSerialization.data(withJSONObject: l, options: [.sortedKeys]),
               let s = String(data: data, encoding: .utf8) { text += s + "\n" }
        }
        guard !text.isEmpty else { return }
        let f = d.appendingPathComponent(Self.file)
        // O_NOFOLLOW: never through a link at that name.
        let fd = Darwin.open(f.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try? h.write(contentsOf: Data(text.utf8))
    }

    /// "1.2M tokens". No dollars: the runs use the owner's own sign-in, and an API price would read as a bill.
    var label: String {
        var s = "\(Self.short(tokens)) tokens"
        return s
    }

    /// The tooltip: what each step used, and how the count is made.
    var help: String {
        let names = ["analysis": "Notes and analysis", "filing": "Filing", "refile": "Type changes", "brief": "Brief",
                     "explain": "Explain that", "summarize": "Summarize", "follow-up": "Gmail follow-up draft",
                     "redo": "Redo with another AI"]
        var rows = steps.map { s in
            "\(names[s.step] ?? s.step): \(Self.short(s.tokens))"
        }
        rows.append("In \(Self.short(input + cacheRead + cacheWrite)) (\(Self.short(cacheRead)) read from cache), out \(Self.short(output))")
        rows.append("Counted against your own AI account, not billed separately")
        return rows.joined(separator: "\n")
    }

    static func short(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 10_000 { return "\(n / 1000)k" }
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000) }
        return "\(n)"
    }

}
