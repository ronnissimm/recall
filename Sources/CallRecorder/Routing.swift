import Foundation

/// Where calls go, in one plain sentence, as `pipeline/calltypes.py summary` prints it:
/// {"line": "Filed to your team database, investor calls to your private one; partner calls ask
/// first.", "nowhere": false, "notion": true}. The pipeline knows the routing rules (the same ones
/// the filing uses); the app only says what it is told, in the "Call saved" notice, the Settings
/// page's "Filed to" line, the setup check's last line and the menu.
struct RoutingSummary: Codable, Equatable {
    /// One sentence on where calls go. Shown only.
    var line: String
    /// There is nowhere to file calls yet: they wait.
    var nowhere: Bool
    /// Some calls go to Notion.
    var notion: Bool

    static func parse(_ data: Data) -> RoutingSummary? {
        guard var s = try? JSONDecoder().decode(RoutingSummary.self, from: data) else { return nil }
        // One line, kept short: it goes into a notification and a menu.
        let one = s.line.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        s.line = one.count > 240 ? String(one.prefix(239)) + "…" : one
        return s.line.isEmpty && !s.nowhere ? nil : s
    }

    /// What the settings alone say, for when the helper can't be asked (no pipeline yet, an older
    /// one): which places are set, not which call types go where.
    static func fallback(_ c: Config) -> RoutingSummary {
        let notion = !c.notionCallsURL.isEmpty || !c.notionCallsDatabase.isEmpty || !c.privateNotionURL.isEmpty
            || !c.privateNotionDatabase.isEmpty || !c.notionDatabases.isEmpty
        let others = c.destinations.keys.sorted()
        if !notion && others.isEmpty { return RoutingSummary(line: "", nowhere: true, notion: false) }
        let places = (notion ? ["Notion"] : []) + others
        return RoutingSummary(line: "Filed to \(places.joined(separator: ", ")) by your rules.", nowhere: false, notion: notion)
    }

    /// The "Call saved" notification's text: what happens to the call now.
    static func savedNote(autoProcess: Bool, routing: RoutingSummary) -> String {
        if !autoProcess {
            return "Saved. Filing is off, so it waits: File now on Home files it."
        }
        if routing.nowhere {
            return "Transcribing on this Mac. Nowhere to file calls yet: it waits until you choose a place in Settings."
        }
        return "Transcribing on this Mac first. " + routing.line
    }

    /// The setup check's last line when nothing is wrong: what the next call will really do.
    static func allSet(autoProcess: Bool, paused: Bool, routing: RoutingSummary) -> String {
        if routing.nowhere {
            return "Everything works, but there is nowhere to file calls yet: they are recorded and wait until you choose a place."
        }
        if !autoProcess {
            return "All set, but filing is off: calls are recorded and wait until you file them from Recent calls."
        }
        if paused {
            return "All set, but auto-recording is paused: resume it, or use Record now. " + routing.line
        }
        return "All set. Your next call is recorded by itself. " + routing.line
    }
}

/// The summary for the settings as they are now: read with the helper off the calling thread,
/// kept, and read again when the settings file changes (its date or size), like the Call types card.
enum Routing {
    private static let lock = NSLock()
    private static var stampRead = ""
    private static var value: RoutingSummary?
    private static var triedAt = Date.distantPast
    private static var loading = false

    /// The settings file's date and size: what was read is good until they change.
    static func configStamp() -> String {
        let a = try? FileManager.default.attributesOfItem(atPath: Config.fileURL.path)
        let changed = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (a?[.size] as? NSNumber)?.intValue ?? 0
        return "\(changed) \(size)"
    }

    /// What the helper said about the settings as they are now; nil when it hasn't been read yet,
    /// or couldn't be. Never waits: a read that is due starts in the background (and one that
    /// failed is tried again after 10 minutes).
    static func current() -> RoutingSummary? {
        if ExternalAccess.localModelConfigured() {
            return RoutingSummary(line: "Notes are processed locally with \(AI.name).", nowhere: false, notion: false)
        }
        let stamp = configStamp()
        let (v, due) = lock.withLock { () -> (RoutingSummary?, Bool) in
            let same = stamp == stampRead
            let due = !loading && (!same || (value == nil && Date().timeIntervalSince(triedAt) > 600))
            if due { loading = true }
            return (same ? value : nil, due)
        }
        if due {
            DispatchQueue.global(qos: .utility).async {
                let at = Routing.configStamp()
                let read = Routing.run()
                Routing.lock.withLock {
                    Routing.stampRead = at
                    Routing.value = read
                    Routing.triedAt = Date()
                    Routing.loading = false
                }
            }
        }
        return v
    }

    /// The helper's summary, or what the settings alone say.
    static func now(_ config: Config) -> RoutingSummary { current() ?? RoutingSummary.fallback(config) }

    /// Blocking (a fraction of a second, offline): `calltypes.py summary`.
    private static func run() -> RoutingSummary? {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: Pipeline.python), fm.fileExists(atPath: Pipeline.script("calltypes.py")) else { return nil }
        guard let r = Pipeline.run(script: "calltypes.py", args: ["summary"], timeout: 30), r.ok else { return nil }
        return RoutingSummary.parse(r.out)
    }
}

/// A call's title as it is shown and filed: never a bare address, and never a meeting code or
/// room number (those say nothing about the call). The post-call analysis names the call after the
/// people on it ("Dana Levi (Acme) — pricing"); this is the name until then.
enum CallTitle {
    /// The Meet room code in an address or a title ("abc-defg-hij"), if it has one.
    static func meetCode(_ s: String) -> String? {
        guard let r = s.range(of: #"(?<![A-Za-z-])[a-z]{3}-[a-z]{4}-[a-z]{3}(?![A-Za-z-])"#, options: .regularExpression) else { return nil }
        return String(s[r])
    }

    /// Without addresses, and without the separators left hanging where one was.
    static func clean(_ title: String) -> String {
        let noLinks = title.replacingOccurrences(of: #"(https?://|www\.)\S+"#, with: " ", options: [.regularExpression, .caseInsensitive])
        let one = noLinks.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let trimmed = one.trimmingCharacters(in: CharacterSet(charactersIn: " -–—·|:,"))
        return String(trimmed.prefix(200))
    }

    /// Words a call window's title is made of that only name the app or say "a meeting".
    static let generic: Set<String> = [
        "meet", "google meet", "zoom", "zoom workplace", "zoom webinar", "microsoft teams", "teams",
        "meeting", "meetings", "call", "video call", "audio call", "webex", "cisco webex", "whereby", "jitsi", "jitsi meet",
        "facetime", "whatsapp", "slack", "huddle", "slack huddle", "discord", "skype", "riverside", "streamyard",
        "around", "tuple", "pop", "chime", "amazon chime", "gather", "livestorm", "meeting id", "personal meeting room",
        "manual recording",
        // The call app's own windows (Zoom's "Login", its home screen): not the call's name.
        "login", "log in", "sign in", "home", "zoom cloud meetings",
    ]
    /// A browser's own name in a window title: it and what follows (the profile's name) say nothing.
    static let browsers: Set<String> = [
        "google chrome", "chrome", "chromium", "safari", "arc", "brave", "brave browser", "firefox", "microsoft edge",
        "edge", "opera", "vivaldi", "orion", "dia",
    ]
    /// What a browser adds to a tab's title about the tab, not the page.
    static let tabStates: Set<String> = [
        "audio playing", "camera recording", "microphone recording", "camera and microphone recording",
        "camera or microphone recording", "recording", "sharing your screen", "sharing screen", "screen sharing",
        "muted", "high memory usage",
    ]

    /// What a title says about the call once addresses, meeting codes, room numbers and the app's
    /// own name are taken out: "Meet - Weekly sync" → "Weekly sync", "Meet - abc-defg-hij" → "",
    /// "Dana Levi | Microsoft Teams" → "Dana Levi". "" when nothing is left. A calendar event's
    /// title (`isEvent`) loses only addresses, a Meet code and the call app's name: the rest is what its owner wrote.
    static func meaningful(_ title: String, service: String = "", isEvent: Bool = false) -> String {
        let base = service.replacingOccurrences(of: " (web)", with: "").trimmingCharacters(in: .whitespaces).lowercased()
        // A bare Meet code ("two-year-old" has the same shape) only counts on a Meet call.
        let meet = base.contains("meet") || title.range(of: #"(?i)\bmeet\b"#, options: .regularExpression) != nil
        var t = String(title.prefix(1000))
            .replacingOccurrences(of: #"(https?://|www\.)\S+"#, with: " ", options: [.regularExpression, .caseInsensitive])
        var ids: [String] = [
            #"\b[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\b"#,                        // uuids
            #"(?i)\b(meeting|webinar|room|conference|participant)\s*(id(?![A-Za-z])\s*[:#]?\s*(\d[\d \-]*\d|\d)?|(code|number|no\.?)\s*[:#]?\s*\d([\d \-]*\d)?)"#,
            #"(?<![\d:./-])\+?\d(?:[ .\-]?\d){8,}(?![\d:]|\s?[aApP][mM]\b)"#,                                    // Zoom ids, phone numbers (not dates)
            #"\b(?=(?:[A-Za-z]*\d){2})(?=[A-Za-z0-9]*[A-Za-z])[A-Za-z0-9]{12,}\b"#,               // random tokens
        ]
        if isEvent { ids = [] }   // what the owner typed stays (an order number, a phone number…)
        if meet { ids.insert(#"(?<![A-Za-z-])[a-z]{3}-[a-z]{4}-[a-z]{3}(?![A-Za-z-])"#, at: 0) }
        for p in ids { t = t.replacingOccurrences(of: p, with: " ", options: .regularExpression) }
        t = t.replacingOccurrences(of: #"[(\[]\s*[)\]]"#, with: " ", options: .regularExpression)   // emptied brackets
        let own: Set<String> = [service.lowercased(), base, base + " meeting", base + " call"]
        let skip = isEvent ? own : generic.union(tabStates).union(own)
        let norm = { (s: String) in
            s.trimmingCharacters(in: CharacterSet(charactersIn: " -–—·|:,()[]#")).lowercased()
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        }
        let says = { (n: String) -> Bool in
            if skip.contains(n) { return false }
            for end in [" meeting", " call"] where n.hasSuffix(end) && skip.contains(String(n.dropLast(end.count))) { return false }
            return true
        }
        var parts: [String] = []
        let segments = t.components(separatedBy: CharacterSet(charactersIn: "|·"))
            .flatMap { $0.components(separatedBy: " - ") }
            .flatMap { $0.components(separatedBy: " – ") }
            .flatMap { $0.components(separatedBy: " — ") }
        for seg in segments {
            let p = seg.trimmingCharacters(in: CharacterSet(charactersIn: " -–—·|:,#"))
            let n = norm(p)
            if !isEvent, browsers.contains(n) { break }   // "… - Google Chrome - Work": the rest is the profile
            if !n.isEmpty, says(n), p.rangeOfCharacter(from: isEvent ? .alphanumerics : .letters) != nil { parts.append(p) }
        }
        return clean(parts.joined(separator: " - "))
    }

    /// "Call with Dana Levi", "Call with Dana Levi and Tom Cohen", "Call with Dana Levi, Tom Cohen
    /// and 2 others"; "" without a name.
    static func with(_ people: [String]) -> String {
        // A name, or a phone number; never an email address.
        func usable(_ s: String) -> Bool {
            guard !s.isEmpty, s.count <= 80, !s.contains("@") else { return false }
            if s.rangeOfCharacter(from: .letters) != nil { return true }
            return s.filter(\.isNumber).count >= 7
        }
        var seen = Set<String>()
        let names = people.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(usable)
            .filter { seen.insert($0.lowercased()).inserted }
        switch names.count {
        case 0: return ""
        case 1: return "Call with \(names[0])"
        case 2: return "Call with \(names[0]) and \(names[1])"
        case 3: return "Call with \(names[0]), \(names[1]) and \(names[2])"
        default: return "Call with \(names[0]), \(names[1]) and \(names.count - 2) others"
        }
    }

    /// The calendar event's title when it is known; else what the window's title says about the
    /// call; else who it is with (the invite's or the Contacts card's names); else the app:
    /// "Google Meet call", "Zoom call". "" only when nothing at all is known (a recording started
    /// by hand). Never an address, a meeting code or a room number.
    static func plain(service: String, title: String, event: String = "", people: [String] = []) -> String {
        let e = meaningful(event, service: service, isEvent: true)
        if !e.isEmpty { return e }
        let t = meaningful(title, service: service)
        if !t.isEmpty { return t }
        let w = with(people)
        if !w.isEmpty { return w }
        let base = service.replacingOccurrences(of: " (web)", with: "").trimmingCharacters(in: .whitespaces)
        guard !base.isEmpty, base != "Manual recording" else { return "" }
        let last = base.lowercased().split(separator: " ").last.map(String.init) ?? ""
        return ["meeting", "huddle", "call"].contains(last) ? base : base + " call"
    }

    /// The people meta.json names before the analysis: the Contacts card (or the caller's number)
    /// and the invite's people.
    static func people(in meta: [String: Any]) -> [String] {
        var out: [String] = []
        if let c = meta["contact"] as? [String: Any] {
            // The card's name; a caller who isn't in Contacts is their number.
            if let n = c["name"] as? String, !n.isEmpty { out.append(n) } else if let p = (c["phones"] as? [String])?.first { out.append(p) }
        }
        for p in (meta["invitees"] as? [[String: Any]]) ?? [] { if let n = p["name"] as? String { out.append(n) } }
        return out
    }

    /// A call's name from its meta.json alone, for a call the analysis hasn't named (yet). Also
    /// tidies a title an older version wrote ("Google Meet (abc-defg-hij)" → "Google Meet call").
    static func fromMeta(_ meta: [String: Any]) -> String {
        let app = (meta["app"] as? String) ?? "", title = (meta["title"] as? String) ?? ""
        // Written by this version (it keeps the window's title apart): already tidied, as it is.
        if meta["windowTitle"] != nil, !title.trimmingCharacters(in: .whitespaces).isEmpty { return String(title.prefix(200)) }
        return plain(service: app == "Manual recording" ? "" : app, title: title, people: people(in: meta))
    }

    /// A recorded call's name, the same on Home, in the menu and in notices: the analysis's title
    /// (result.json; model text, shown only and kept short), else the guest it named, else the
    /// name it had while recorded (meta.json). "" when none says anything.
    static func ofCall(meta: [String: Any], result: [String: Any]) -> String {
        func given(_ k: String, _ max: Int) -> String? {
            guard let t = result[k] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return String(t.prefix(max))
        }
        return given("title", 120) ?? given("guest", 80) ?? fromMeta(meta)
    }
}
