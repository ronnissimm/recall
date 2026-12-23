import Foundation

/// What became of a call so far, as the marker files in its folder say (.recorded, .filed,
/// .asking, .auth-error, .failed-N…). Home, the menu, the sign-in and the start-up resume all
/// read it here, so they say the same thing about a call.
enum CallState: Equatable {
    case recording, interrupted, filing, waitingSetup, signedOut, waitingOther, retrying
    /// The owner rejoined this meeting: the rest of the call is being recorded now (.continued), and
    /// the call is filed with it as one once it ends (CallParts, merge_parts.py).
    case waitingPart
    /// Recorded, and nothing files it by itself (autoProcess is off).
    case manual
    case filed, duplicate, kept, notFiled, asking, failed, skipped

    /// It has .filed: filed, filed by another Mac, kept on this Mac, or nothing to file.
    var isFiled: Bool { [.filed, .duplicate, .kept, .notFiled].contains(self) }

    /// The state of the call in `dir`. `live`: the folder being recorded into now. `autoProcess`
    /// off: a recorded call that isn't being filed now (`filing`) waits for the owner (`manual`).
    static func of(_ dir: URL, live: URL? = nil, autoProcess: Bool = true, filing: (URL) -> Bool = { _ in false }) -> CallState {
        let marks = CallMarkers(dir)
        // result.json counts only once the call is filed.
        let result = marks.has(".filed") ? CallMarkers.json(dir.appendingPathComponent("result.json")) : [:]
        return of(marks, result: result, live: live, autoProcess: autoProcess, filing: filing)
    }

    /// The same, from markers already read and the call's result.json.
    static func of(_ marks: CallMarkers, result: [String: Any], live: URL?, autoProcess: Bool = true,
                   filing: (URL) -> Bool = { _ in false }) -> CallState {
        let has = marks.has
        let failures = marks.failures
        // Before .filed: a call filed already is filed again with its new part.
        if has(".continued") && has(".recorded") && CallParts.partRecording(head: marks.dir, live: live) { return .waitingPart }
        if has(".filed") {
            return result["duplicate"] as? Bool == true ? .duplicate
                : result["filed"] as? Bool == true ? .filed
                : result["local"] as? Bool == true ? .kept : .notFiled
        }
        if has(".asking") { return .asking }
        if has(".auth-error") { return .signedOut }
        if has(".needs-setup") { return .waitingSetup }
        // Retrying until the last try failed too (Processor.maxAttempts).
        if failures >= Processor.maxAttempts { return .failed }
        if has(".skipped") { return .skipped }
        if has(".recorded") {
            if failures > 0 { return .retrying }
            if marks.waits > 0 { return .waitingOther }
            // Stopped for want of space (.space-hold, on it or on the later part it waits for):
            // waits for File now, like with filing off.
            let held = has(".space-hold") || (has(".continued") && CallParts.waitingFor(marks.dir).map {
                FileManager.default.fileExists(atPath: marks.dir.deletingLastPathComponent().appendingPathComponent($0).appendingPathComponent(".space-hold").path)
            } == true)
            return (!autoProcess || held) && !filing(marks.dir) ? .manual : .filing
        }
        return live.map { $0.standardizedFileURL.path == marks.dir.standardizedFileURL.path } == true ? .recording : .interrupted
    }
}

/// The files in a call's folder, listed once: the markers the pipeline and the app leave there
/// (.recorded, .filed, .failed-N, .waiting-N…) and what it has (transcript.json, screen.mp4…).
struct CallMarkers {
    let dir: URL
    private let names: Set<String>

    init(_ dir: URL) {
        self.dir = dir
        names = Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
    }

    func has(_ name: String) -> Bool { names.contains(name) }

    /// Failed tries at filing it so far (.failed-1 to .failed-3).
    var failures: Int { (1...Processor.maxAttempts).filter { has(".failed-\($0)") }.count }

    /// Looks so far at a call another Mac is still filing (.waiting-1 to .waiting-12).
    var waits: Int { (1...Processor.maxWaits).filter { has(".waiting-\($0)") }.count }

    /// A JSON object file of the call's (meta.json, result.json…); empty when it isn't one.
    static func json(_ file: URL) -> [String: Any] {
        (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
}

/// One recorded call, as its folder says: meta.json (when, how long, which app), result.json (its
/// title, type, where it went) and the marker files the pipeline leaves (.filed, .asking, .failed-N…).
struct CallItem: Identifiable, Equatable {
    let id: URL
    var title: String
    var started: Date?
    var seconds: Int?
    var app: String
    var state: CallState
    var callType: String
    var place: String
    var notion: URL?
    /// The note a folder, Apple Notes or webhook destination made (AppController.noteLink).
    var note: URL?
    var hasReview: Bool
    /// Claude wrote a follow-up email draft for it (followup.json).
    var hasFollowUp = false
    /// Whose Mac filed it, when another Mac did (model text: shown only).
    var filedBy = ""
    /// Notion pages that failed tries made and left (.pages-left.json), once the call is filed or
    /// given up on: not the call's own page. Shown on Home with Open and Dismiss.
    var leftPages: [URL] = []
    /// How many of those the session that filed the call made (an extra page, "filed": true in the
    /// note), not a failed try.
    var leftExtra = 0
    /// Recorded in this many parts (the owner left the meeting and rejoined it): 1 for most calls.
    var parts = 1
    /// The AI tokens every run made for it used (usage.jsonl), nil when none said.
    var usage: CallUsage?

    static let shown = 10

    /// The newest calls in the recordings folder (folder names start with the date and time). Only
    /// the newest few are opened, so a folder with years of calls costs no more than a new one.
    /// `autoProcess` off: a recorded call that isn't being filed now (`filing`) waits for the owner.
    static func load(root: URL, live: URL?, limit: Int = shown, autoProcess: Bool = true,
                     filing: (URL) -> Bool = { _ in false }) -> [CallItem] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted(by: >)
        let dirs = names.lazy.map { root.appendingPathComponent($0, isDirectory: true) }
            .filter { isCallFolder($0) }
            .prefix(limit)
        return Array(dirs).map { d in
            item(d, live: live, autoProcess: autoProcess, filing: filing)
        }
    }

    /// Whether `d` is a call to list. Not a link to a folder somewhere else (its calls aren't in this
    /// folder), not a later part of a call the owner rejoined (.merged: shown as that call), and not a
    /// short call kept only in case it is rejoined (.short: not a call yet), unless `short`.
    static func isCallFolder(_ d: URL, short: Bool = false) -> Bool {
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: d.path))?[.type] as? FileAttributeType == .typeDirectory else { return false }
        func has(_ n: String) -> Bool { fm.fileExists(atPath: d.appendingPathComponent(n).path) }
        return has("meta.json") && !has(".merged") && (short || !has(".short"))
    }

    private static let iso = ISO8601DateFormatter()
    private static let when: DateFormatter = {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEdMMMjmm"); return f
    }()

    /// `autoProcess` and `filing`: as for load().
    static func item(_ d: URL, live: URL? = nil, autoProcess: Bool = true, filing: (URL) -> Bool = { _ in false }) -> CallItem {
        let marks = CallMarkers(d)
        let has = marks.has
        func json(_ n: String) -> [String: Any] { CallMarkers.json(d.appendingPathComponent(n)) }
        let meta = json("meta.json"), result = json("result.json")
        let state = CallState.of(marks, result: result, live: live, autoProcess: autoProcess, filing: filing)
        let started = (meta["startedAt"] as? String).flatMap { iso.date(from: $0) }
        let app = (meta["app"] as? String) ?? ""
        // The same name the menu and the notices use (CallTitle.ofCall).
        var title = CallTitle.ofCall(meta: meta, result: result)
        if title.isEmpty { title = "Call" }
        let place: String
        switch result["destination"] as? String {
        case "shared"?: place = "Team"
        case "private"?: place = "Private"
        case let s?: place = String(s.prefix(40))
        case nil: place = Self.sentTo(d)
        }
        // Waiting for Team or Private: the type it was given is in ask.json (as refile.py reads it).
        let typed = (state == .asking ? json("ask.json")["call_type"] : result["call_type"]) as? String
        var c = CallItem(id: d, title: title, started: started, seconds: meta["durationSeconds"] as? Int, app: app, state: state,
                        callType: String((typed ?? "").prefix(30)), place: place,
                        notion: (result["notion_url"] as? String).flatMap(AppController.notionURL),
                        note: AppController.noteLink(d),
                        hasReview: has("transcript.json") || has("screen.mp4") || has("transcript.md"),
                        hasFollowUp: has("followup.json"),
                        filedBy: String(((result["filed_by"] as? String) ?? "").prefix(40)))
        c.parts = 1 + ((meta["parts"] as? [Any])?.count ?? 0)
        c.usage = CallUsage.load(d, meta: meta)
        // While it is still being tried, a later try may yet file the call on such a page: not shown.
        // (Once filed, the pipeline has taken the call's own page off the list.)
        if has(".filed") || state == .failed { (c.leftPages, c.leftExtra) = leftPages(d) }
        return c
    }

    /// The pages .pages-left.json names (pipeline/session_settings.py), as Notion links: ids only,
    /// a few at most, oldest first (Open opens the newest). `extra`: how many of them the session
    /// that filed the call made ("filed": true; notes written by older versions don't have it).
    static func leftPages(_ d: URL) -> (pages: [URL], extra: Int) {
        guard let data = try? Data(contentsOf: d.appendingPathComponent(".pages-left.json")),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pages = o["pages"] as? [[String: Any]] else { return ([], 0) }
        var urls: [URL] = []
        var extra = 0
        for p in pages.suffix(5) {
            guard let id = p["id"] as? String, id.range(of: #"^[0-9a-f]{32}$"#, options: .regularExpression) != nil,
                  let u = URL(string: "https://www.notion.so/\(id)") else { continue }
            urls.append(u)
            if p["filed"] as? Bool == true { extra += 1 }
        }
        return (urls, extra)
    }

    /// The destinations a call kept out of Notion was sent to ("vault, crm"), or "".
    static func sentTo(_ d: URL) -> String {
        String(AppController.delivered(d).filter { $0.ok }.map { $0.name }.joined(separator: ", ").prefix(40))
    }

    /// "Mon 7 Dec, 14:00 · 32 min · Zoom"
    var subtitle: String {
        var parts: [String] = []
        if let started { parts.append(Self.when.string(from: started)) }
        if let seconds, seconds > 0 { parts.append(seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min") }
        if !app.isEmpty { parts.append(app) }
        if self.parts > 1 { parts.append("\(self.parts) parts (you rejoined)") }
        return parts.joined(separator: " · ")
    }
}
