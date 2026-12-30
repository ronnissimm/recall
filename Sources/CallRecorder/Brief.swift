import AppKit
import EventKit

/// What the owner added for one meeting's brief (Home → Next call → Add context…): "they just raised
/// a round", "ask about the pilot". Kept in memory only, for that one occurrence and for the AI it was
/// written for, until shortly after the meeting starts or the app quits. Main thread only.
final class BriefContext: ObservableObject {
    static let shared = BriefContext()

    struct Item {
        let key: String
        let ids: Set<String>
        let start: Date
        var reader: String
        var text: String
        /// What the last brief started for this meeting was given; nil: none started yet.
        var given: String?
    }
    @Published private(set) var items: [Item] = []

    /// How long after the start it is kept: a brief written when the recording starts still uses it.
    static let keptAfterStart: TimeInterval = 15 * 60

    /// By the event's key (it holds the start), or by its start and link: the same meeting in the
    /// other calendar.
    private func index(_ key: String, _ ids: Set<String>) -> Int? {
        items.firstIndex { $0.key == key } ?? items.firstIndex { !$0.ids.isDisjoint(with: ids) }
    }

    /// The text for this meeting; "" when there is none, or it was written for another AI (`reader`,
    /// AI.reader): the owner chose who reads it.
    func text(key: String, ids: Set<String>, reader: String) -> String {
        guard let i = index(key, ids), items[i].reader == reader else { return "" }
        return items[i].text
    }

    /// Saves the text ("" takes it away). True when a brief already started for this meeting didn't
    /// have it, so it has to be written again.
    @discardableResult
    func save(_ text: String, for call: NextCall, reader: String, briefStarted: Bool) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = index(call.key, call.ids) {
            items[i].text = clean
            items[i].reader = reader
            if clean.isEmpty, (items[i].given ?? "").isEmpty { items.remove(at: i); return false }
        } else {
            guard !clean.isEmpty else { return false }
            items.append(Item(key: call.key, ids: call.ids, start: call.start, reader: reader, text: clean,
                              given: briefStarted ? "" : nil))
        }
        return isOutdated(key: call.key, ids: call.ids, reader: reader)
    }

    /// A brief for this meeting was started with what text(key:ids:reader:) gives now.
    func started(key: String, ids: Set<String>, reader: String) {
        guard let i = index(key, ids) else { return }
        items[i].given = text(key: key, ids: ids, reader: reader)
        if items[i].text.isEmpty { items.remove(at: i) }   // taken away, and the brief has it no more
    }

    /// The last brief started for this meeting was given another text than there is now.
    func isOutdated(key: String, ids: Set<String>, reader: String) -> Bool {
        guard let i = index(key, ids), let given = items[i].given else { return false }
        return given != text(key: key, ids: ids, reader: reader)
    }

    func expire(at now: Date) {
        if items.contains(where: { $0.start.addingTimeInterval(Self.keptAfterStart) <= now }) {
            items.removeAll { $0.start.addingTimeInterval(Self.keptAfterStart) <= now }
        }
    }
}

/// The brief: when a call starts recording, a card in the top-right corner says who it is with,
/// what their company does, why the meeting was set, what was said last time, what is still open on
/// both sides and what to raise, in short sections. The app finds
/// who the call is with (the calendar event going on now, or the Contacts card of a WhatsApp call);
/// pipeline/brief.py gathers the rest from the owner's sources and asks Claude. Turned on and off
/// by `brief` (the Settings page has a switch).
extension AppController {
    /// Seconds after the start before the brief is gathered: the meeting's address and the Contacts
    /// card are found just after recording starts.
    static let briefDelay: TimeInterval = 6

    /// Called once a recording has started. Also with the brief turned off: the calendar event the
    /// call matches is looked up either way, for its title and people in meta.json (noteEvent).
    func startBrief(dir: URL, rec: Recorder, call: DetectedCall?) {
        let briefOn = config.brief && config.briefSeconds > 0
        let title = call?.title ?? "", service = call?.service ?? ""
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.briefDelay) { [weak self] in
            guard let self, case .recording(_, let r, let d, let started) = self.state, r === rec, d == dir else { return }
            let url = self.currentMeetingURL, contact = self.currentContact, join = self.meetingJoin
            let root = self.config.recordingsURL
            // Not told from the calendar alone while the browser is still being asked (linkEarlierPart).
            let addressLooked = self.currentAddressLooked, zoomTabs = self.currentZoomTabs
            // Looked for without the meeting's address: once it comes, looked for again (repickEvent).
            self.eventPickedWithoutLink = url.isEmpty && contact == nil && call?.isBrowser == true
            DispatchQueue.global(qos: .userInitiated).async {
                // A call with a Contacts card (WhatsApp, FaceTime) is with that person: a calendar
                // event going on at the same time is something else. EventKit: off the main thread.
                let event = contact == nil ? join.eventNow(meetingURL: url, service: service, history: briefOn) : nil
                var input: [String: Any] = ["title": String(title.prefix(200)), "meetingURL": url, "callDir": dir.path,
                                            "event": String((event?.title ?? "").prefix(200)),
                                            "attendees": event?.attendees ?? [], "history": event?.history ?? [],
                                            "invite": event?.invite ?? ""]
                if let contact { input["contact"] = contact }
                let payload = input, key = event?.key
                // The owner rejoined a meeting whose brief they had already seen: not shown again.
                let me = CallParts.Identity(meetingURL: url, eventKey: event?.key ?? "", eventIDs: event?.ids ?? [],
                                            eventLinked: event?.linked ?? false, app: call?.key ?? "", title: title, zoomTabs: zoomTabs)
                let rejoined = call?.ask != true && !me.isEmpty && addressLooked
                    && CallParts.head(for: me, started: started, current: dir.lastPathComponent, among: CallParts.earlier(in: root)) != nil
                DispatchQueue.main.async {
                    guard case .recording(_, let r2, _, _) = self.state, r2 === rec else { return }
                    // The calendar has been looked at: whether this is a rejoin can be told now.
                    self.currentEventLooked = true
                    // Not when the address came meanwhile: the event is looked for again with it (repickEvent).
                    if let event, !(url.isEmpty && !self.currentMeetingURL.isEmpty) {
                        self.noteEvent(title: event.title, people: event.attendees, rec: rec, key: event.key,
                                       ids: event.ids, linked: event.linked, end: event.end, start: event.start)
                    }
                    self.linkEarlierPart(rec)   // the same meeting rejoined: one call
                    guard briefOn else { return }
                    if rejoined { Log.write("brief: the owner rejoined this meeting; not shown again"); return }
                    var payload = payload
                    // What the owner added on Home, for when the brief is written now.
                    if let event {
                        let added = BriefContext.shared.text(key: event.key, ids: event.ids, reader: AI.reader)
                        if !added.isEmpty { payload["context"] = added }
                    }
                    // Written ahead (briefAheadMinutes): shown now, or as soon as it is done.
                    // (The same meeting may have been written from the other calendar: by its start and link.)
                    let written = event.flatMap { e in self.briefsAhead[e.key] ?? self.briefsAhead.values.first { !$0.ids.isDisjoint(with: e.ids) } }
                    if let written {
                        // Shown before the recording started (Join pressed, or at the meeting's start)
                        // and still on screen: left as it is, and kept for this call.
                        let onScreen = written.shown && self.briefPanel?.isShown == true && self.briefPanelAhead == written.key
                        self.briefsAhead[written.key]?.shown = true   // recorded: not shown again when it ends
                        // Shown before the recording started: kept for this call, not shown again
                        // (left on screen if it still is; closed by hand or timed out: the owner saw it).
                        if written.shown, !written.unseen || onScreen, let t = Self.aheadText(written) {
                            if !onScreen, self.briefPanelAhead == written.key { self.briefPanelAhead = nil }
                            Self.keepBrief(t.text, title: t.title, for: dir)
                            if let j = Self.readAhead(written.file) { CallUsage.addBrief(j, from: written.file, to: dir) }
                            Log.call(dir, "brief: written ahead, shown before the recording started; kept for it")
                            return
                        }
                        // Its context changed too late for it to be written again before the start.
                        let outdated = written.done && BriefContext.shared.isOutdated(key: written.key, ids: written.ids, reader: AI.reader)
                        if !outdated, self.showAhead(written, payload: payload, dir: dir, rec: rec) { return }
                    }
                    // Written now: never again ahead for the same meeting.
                    if let key, let event, written == nil {
                        self.briefsAhead[key] = BriefAhead(key: key, file: Config.supportDir.appendingPathComponent("brief/ahead/none"),
                                                           end: event.end, done: true, ids: event.ids)
                    }
                    self.runBrief(payload, dir: dir, rec: rec)
                }
            }
        }
    }

    /// The meeting's address came after the call's calendar event was looked for: look again with
    /// it (by its link first, MeetingJoin.callEvent). For meta.json only (the brief is under way).
    /// Another event replaces the first pick; no event at all takes back what the first pick gave
    /// (an event picked without the address may be another meeting's).
    func repickEvent(meetingURL: String, service: String, rec: Recorder) {
        eventPickedWithoutLink = false
        let join = meetingJoin
        DispatchQueue.global(qos: .userInitiated).async {
            let event = join.eventNow(meetingURL: meetingURL, service: service, history: false)
            DispatchQueue.main.async {
                guard case .recording(_, let r, _, _) = self.state, r === rec else { return }
                if let event {
                    Log.write("calendar: the call's event found again with its address")
                    self.noteEvent(title: event.title, people: event.attendees, rec: rec, replace: true, key: event.key,
                                   ids: event.ids, linked: event.linked, end: event.end, start: event.start)
                    self.linkEarlierPart(rec)   // the same event as before: noteEvent didn't
                } else if !self.currentInvitees.isEmpty || !self.currentEventTitle.isEmpty || !self.currentEventKey.isEmpty {
                    Log.write("calendar: with its address, the call matches no event: its guests and title are taken back")
                    self.currentInvitees = []
                    self.currentOwnerDomains = []
                    self.currentEventTitle = ""
                    self.currentEventKey = ""
                    self.currentEventIDs = []
                    self.currentEventLinked = false
                    self.currentEventEnd = nil
                    self.currentEventStart = nil
                    self.currentEventDeclined = []
                    self.rewriteMeta(for: rec)
                    self.linkEarlierPart(rec)
                } else {
                    self.linkEarlierPart(rec)   // by its address alone
                }
            }
        }
    }

    /// Runs pipeline/brief.py and shows its answer. Its first line says whether there is a brief at
    /// all ("skip") or that one is coming; the card shows "Preparing…" until the second line.
    private func runBrief(_ input: [String: Any], dir: URL, rec: Recorder) {
        guard case .recording(_, let r, _, _) = state, r === rec else { return }
        let fm = FileManager.default
        let work = Config.supportDir.appendingPathComponent("brief")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let inURL = work.appendingPathComponent("\(UUID().uuidString).json")
        // Recording: brief.py opens no Chrome tab (briefLinkedIn), which would show in a screen share.
        var input = input
        input["recording"] = true
        guard let data = try? JSONSerialization.data(withJSONObject: input),
              PrivateFile.write(data, to: inURL) else { Log.error("brief: could not write its input"); return }

        let p = Pipeline.process("brief.py", [inURL.path, Self.claudePath()])
        let out = Pipe()
        p.standardOutput = out
        let errors = Self.briefLogHandle()
        p.standardError = errors ?? FileHandle.nullDevice
        let token = UUID()
        let buffer = LineBuffer()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; return }
            for line in buffer.add(chunk) {
                guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                DispatchQueue.main.async { self?.briefLine(j, dir: dir, token: token) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            try? FileManager.default.removeItem(at: inURL)
            try? errors?.close()
            // Its last line may still be on its way through the pipe: give it a moment first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let self, self.briefToken == token else { return }
                self.briefProcess = nil
                // Stopped without an answer (it failed): don't leave "Preparing…" on screen.
                if let panel = self.briefPanel, panel.isShown, panel.isWorking {
                    panel.update(Self.briefCard(title: "Brief", text: "Couldn't write the brief this time; see the log.", problem: true), countdown: 8)
                }
                if proc.terminationStatus != 0 { Log.error("brief: brief.py exited \(proc.terminationStatus) (its steps and error: brief.log)") }
            }
        }
        do {
            try p.run()
            briefProcess?.terminate()
            briefProcess = p
            briefToken = token
            Log.call(dir, "brief: gathering (its steps: brief[\(p.processIdentifier)] in brief.log)")
        } catch {
            Log.error("brief: could not start: \(error)")
            out.fileHandleForReading.readabilityHandler = nil
            try? errors?.close()
            try? fm.removeItem(at: inURL)
        }
    }

    private func briefLine(_ j: [String: Any], dir: URL, token: UUID) {
        guard briefToken == token else { return }
        if j["skip"] as? Bool == true { Log.write("brief: skipped: no one to brief on, or a personal meeting (brief.log says which)"); return }
        let title = (j["title"] as? String).map { String($0.prefix(80)) } ?? "Brief"
        // The same brief opened by hand (View brief) closes: one card for it. Covered all the same
        // when hideBriefDetails is on (it may be another meeting's): Show details is one click.
        nextBriefPanel?.dismiss(); nextBriefPanel = nil
        let hide = config.hideBriefDetails
        if j["preparing"] as? Bool == true {
            briefPanel?.dismiss()
            let panel = PopupPanel.show(Self.automaticBriefCard(title: title, hideDetails: hide), countdown: nil)
            panel.hideFromScreenSharing()
            panel.process = briefProcess   // Close while it is working stops the helper too
            briefPanel = panel
            briefPanelAhead = nil
            return
        }
        guard let answer = j["answer"] as? String else { return }
        briefPanel?.process = nil
        // An error ("Claude took too long…") is shown briefly and not kept.
        guard j["ok"] as? Bool != false else {
            if let panel = briefPanel, panel.isShown {
                let card = Self.automaticBriefCard(title: title, text: answer, problem: true, hideDetails: hide)
                panel.update(card, countdown: 15)
            }
            Log.warn("brief: not written: \(answer)")
            return
        }
        let sources = (j["sources"] as? [String]) ?? []
        let text = answer + (sources.isEmpty ? "" : "\nChecked: " + sources.joined(separator: ", "))
        if let panel = briefPanel, panel.isShown {
            let card = Self.automaticBriefCard(title: title, text: answer, sources: sources, hideDetails: hide)
            panel.update(card, countdown: config.briefSeconds)
        }
        Self.keepBrief(text, title: title, for: dir)
    }

    /// Shows a brief written ahead for this meeting. Done: shown at once. Still being written: a
    /// "Preparing…" card until it is (at most 220 seconds, 280 with the LinkedIn lookup: a little over brief.py's whole budget). False when there is nothing to show (it
    /// failed or was never written), and the brief is written now instead.
    private func showAhead(_ ahead: BriefAhead, payload: [String: Any], dir: URL, rec: Recorder) -> Bool {
        guard case .recording(_, let r, let d, _) = state, r === rec, d == dir else { return true }   // the call ended first
        if ahead.done {
            guard let j = Self.readAhead(ahead.file) else { return false }
            CallUsage.addBrief(j, from: ahead.file, to: dir)   // its tokens count for this call
            let token = UUID()
            briefToken = token
            Log.call(dir, "brief: written ahead")
            if j["skip"] as? Bool == true { briefLine(j, dir: dir, token: token); return true }
            briefLine(["title": j["title"] ?? "Brief", "preparing": true], dir: dir, token: token)
            briefLine(j, dir: dir, token: token)
            return true
        }
        guard briefAheadProcess != nil else { return false }
        let token = UUID()
        briefToken = token
        briefLine(["title": "Brief", "preparing": true], dir: dir, token: token)
        // The longer wait is for the LinkedIn read, which only Claude Code does (brief.py).
        // A second try (retryAhead) is waited on 90 s at most: if it fails too, the call's own brief
        // is written then rather than after the whole budget.
        let until = Date().addingTimeInterval(briefAheadRetried[ahead.key] != nil ? 90
                                              : config.briefLinkedIn && !AI.isOpenAI ? 280 : 220)
        func wait() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.briefToken == token else { return }
                guard case .recording(_, let r, _, _) = self.state, r === rec, self.briefPanel?.isShown == true else {
                    // The call ended, or the card was closed: nothing more for this call.
                    if let panel = self.briefPanel, panel.isShown, panel.isWorking { panel.dismiss() }
                    self.briefToken = nil
                    return
                }
                let now = self.briefsAhead[ahead.key]
                if now?.done == true || self.briefAheadProcess == nil || Date() > until {
                    if let now, now.done, let j = Self.readAhead(now.file) {
                        CallUsage.addBrief(j, from: now.file, to: dir)
                        if j["skip"] as? Bool == true { self.briefPanel?.dismiss(); self.briefLine(j, dir: dir, token: token) }
                        else { self.briefLine(j, dir: dir, token: token) }
                    } else {
                        self.runBrief(payload, dir: dir, rec: rec)
                    }
                    return
                }
                wait()
            }
        }
        wait()
        return true
    }

    /// A brief written ahead, when it is one worth showing: skipped (no one to brief on) or a brief.
    /// An error ("Claude took too long…") is not: the brief is written again when the call starts.
    static func readAhead(_ f: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: f), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        if j["skip"] as? Bool == true { return j }
        return j["ok"] as? Bool == true && j["answer"] is String ? j : nil
    }

    /// Once in the 2-second loop (every 30 s at most): writes the brief for the next macOS Calendar
    /// meeting with someone else on the invite that starts within `briefAheadMinutes`, one at a time,
    /// so it is ready when that meeting's recording starts. What it writes stays in the support
    /// folder (brief/ahead) and is shown when Join is pressed, when the meeting's recording starts or
    /// at its start (showUnrecorded); it is deleted once the meeting is over.
    func prepareBriefs() {
        BriefContext.shared.expire(at: Date())
        showUnrecorded()
        guard Date().timeIntervalSince(briefAheadLook) >= 30 else { return }
        briefAheadLook = Date()
        let now = Date(), fm = FileManager.default
        for (k, a) in briefsAhead where a.end.addingTimeInterval(600) < now {
            try? fm.removeItem(at: a.file)
            briefsAhead[k] = nil
        }
        briefAheadRetried = briefAheadRetried.filter { $0.value.end.addingTimeInterval(600) >= now }
        // Left from before a restart (or the brief turned off since): ahead briefs for meetings that
        // are over, and inputs of helpers that never finished. Done even with the brief off.
        func sweep(_ dir: URL, olderThan age: TimeInterval) {
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where f.pathExtension == "json" && !briefsAhead.values.contains(where: { $0.file == f })
                && ((try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) < now.addingTimeInterval(-age) {
                try? fm.removeItem(at: f)
            }
        }
        let work = Config.supportDir.appendingPathComponent("brief")
        sweep(work.appendingPathComponent("ahead"), olderThan: 6 * 3600)
        sweep(work, olderThan: 3600)
        // LinkedIn profile text the brief kept (briefLinkedIn): 7 days at most, and gone once the switch is off.
        let linkedIn = work.appendingPathComponent("linkedin")
        if !config.briefLinkedIn {
            try? fm.removeItem(at: linkedIn)
        } else {
            for f in (try? fm.contentsOfDirectory(at: linkedIn, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where ((try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < now.addingTimeInterval(-7 * 86400) {
                try? fm.removeItem(at: f)
            }
        }
        let minutes = config.briefAheadMinutes
        guard config.brief, config.briefSeconds > 0, minutes > 0, briefAheadProcess == nil,
              EKEventStore.authorizationStatus(for: .event) == .fullAccess || ConnectorCalendar.hasCache else { return }
        // While a call is recorded, only the next meeting: the one going on now may be this call.
        var recording = false
        if case .recording = state { recording = true }
        // By key, and by start and link: the same meeting in the other calendar has another key.
        let done = briefsAhead.values.reduce(into: Set(briefsAhead.keys)) { $0.formUnion($1.ids) }, join = meetingJoin
        let noLink = config.briefNoLink   // off: none for a meeting in person or by phone
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let next = join.soon(ahead: TimeInterval(min(minutes, 30)) * 60, skipping: done, startedToo: !recording)
                .first(where: { $0.linked || noLink }) else { return }
            DispatchQueue.main.async { self?.writeAhead(next) }
        }
    }

    /// A brief written ahead is shown when its meeting starts, recorded or not: a meeting with no link
    /// (in person, a phone call) a minute before its start, one with a link at its start (a waiting
    /// room, a dial-in or a call joined on another device holds its recording back, sometimes for
    /// good). Not while a call is being recorded, and once only: not when it was shown already (Join
    /// pressed, or the call's recording started first). Not kept (there is no call folder yet).
    func showUnrecorded(at now: Date = Date()) {
        guard config.brief, config.briefSeconds > 0 else { return }
        if case .recording = state { return }
        if let panel = briefPanel, panel.isShown { return }
        // One with no link written before briefNoLink was turned off: not shown either.
        guard let hit = briefsAhead.first(where: { Self.dueAtStart($0.value, now: now) && ($0.value.linked || config.briefNoLink) }) else { return }
        briefsAhead[hit.key]?.shown = true
        guard showWritten(hit.value) else { return }
        Log.write(hit.value.linked ? "brief: written ahead, shown at the meeting's start (not recording yet)"
                                   : "brief: written ahead for a meeting with no link, shown at its start")
    }

    /// Whether a brief written ahead is due on screen by itself now (showUnrecorded): done, not shown
    /// yet, and its meeting starting (a minute ahead for one with no link) or started at most 10
    /// minutes ago, and not over.
    static func dueAtStart(_ a: BriefAhead, now: Date) -> Bool {
        guard a.done, !a.shown, now < a.end, let s = a.start else { return false }
        return s.addingTimeInterval(a.linked ? 0 : -60) <= now && now < s.addingTimeInterval(600)
    }

    /// Join pressed (the Join card or Next call): the meeting's brief written ahead, when it is done, is
    /// shown now rather than once the call's sound starts. `ids`: the meeting's start with each of its
    /// links' addresses (MeetingJoin.Upcoming.keys, NextCall.ids). Not while a call is being recorded
    /// (that call's own brief may be on screen); not again once shown.
    func showBriefAtJoin(ids: Set<String>) {
        guard config.brief, config.briefSeconds > 0, !ids.isEmpty else { return }
        if case .recording = state { return }
        guard let hit = briefsAhead.first(where: { !$0.value.ids.isDisjoint(with: ids) }), hit.value.done, !hit.value.shown else { return }
        if let p = briefPanel, p.isShown { return }
        if let p = nextBriefPanel, p.isShown { briefsAhead[hit.key]?.shown = true; return }   // opened by hand already
        guard showWritten(hit.value) else { return }
        briefsAhead[hit.key]?.shown = true
        Log.write("brief: written ahead, shown when Join was pressed")
    }

    /// A finished brief written ahead, as its card shows it and keepBrief keeps it; nil when there
    /// is nothing to show (no one to brief on, or it couldn't be written).
    static func aheadText(_ a: BriefAhead) -> (title: String, answer: String, sources: [String], text: String)? {
        guard let j = readAhead(a.file), j["skip"] as? Bool != true, let answer = j["answer"] as? String else { return nil }
        let title = (j["title"] as? String).map { String($0.prefix(80)) } ?? "Brief"
        let sources = (j["sources"] as? [String]) ?? []
        return (title, answer, sources, answer + (sources.isEmpty ? "" : "\nChecked: " + sources.joined(separator: ", ")))
    }

    /// Shows a finished brief written ahead in the brief card (left out of screen sharing), outside a
    /// recording. False when there is nothing to show.
    @discardableResult
    func showWritten(_ a: BriefAhead) -> Bool {
        guard let t = Self.aheadText(a) else { return false }
        // This same brief open by hand already (View brief): shown with its details, as the owner asked.
        let hide = config.hideBriefDetails && !(nextBriefPanel?.isShown == true && nextBriefKey == a.key)
        nextBriefPanel?.dismiss(); nextBriefPanel = nil
        briefPanel?.dismiss()
        let key = a.key
        briefsAhead[key]?.unseen = false
        let card = Self.automaticBriefCard(title: t.title, text: t.answer, sources: t.sources, hideDetails: hide)
        let panel = PopupPanel.show(card, countdown: config.briefSeconds,
                                    onUnseen: { [weak self] in self?.briefsAhead[key]?.unseen = true })
        panel.hideFromScreenSharing()
        briefPanel = panel
        briefPanelAhead = a.key
        return true
    }

    private func writeAhead(_ m: MeetingJoin.Soon) {
        guard briefAheadProcess == nil, briefsAhead[m.key] == nil,
              !briefsAhead.values.contains(where: { !$0.ids.isDisjoint(with: m.ids) }) else { return }
        let fm = FileManager.default
        let work = Config.supportDir.appendingPathComponent("brief")
        let ahead = work.appendingPathComponent("ahead")
        try? fm.createDirectory(at: ahead, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let id = UUID().uuidString
        let inURL = work.appendingPathComponent("\(id).json"), out = ahead.appendingPathComponent("\(id).json")
        var input = m.input
        let reader = AI.reader
        let added = BriefContext.shared.text(key: m.key, ids: m.ids, reader: reader)
        if !added.isEmpty { input["context"] = added }
        if case .recording = state { input["recording"] = true }   // no Chrome tab during a call
        guard let data = try? JSONSerialization.data(withJSONObject: input),
              PrivateFile.write(data, to: inURL) else { return }
        let p = Pipeline.process("brief.py", [inURL.path, Self.claudePath(), "--ready", out.path])
        let errors = Self.briefLogHandle()
        p.standardError = errors ?? FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let key = m.key
        p.terminationHandler = { [weak self] proc in
            try? FileManager.default.removeItem(at: inURL)
            try? errors?.close()
            DispatchQueue.main.async {
                guard let self else { return }
                if self.briefAheadProcess === proc { self.briefAheadProcess = nil }
                self.briefsAhead[key]?.done = true
                if proc.terminationStatus != 0 { Log.error("brief ahead: brief.py exited \(proc.terminationStatus) (its steps and error: brief.log)") }
                // The owner added or changed its context meanwhile: written again with it.
                if let a = self.briefsAhead[key], proc.terminationReason == .exit, !a.shown, let start = a.start, Date() < start,
                   BriefContext.shared.isOutdated(key: key, ids: a.ids, reader: AI.reader) {
                    self.writeAheadAgain(key)
                    Log.write("brief ahead: its context changed; writing it again")
                    return
                }
                // Not written (brief.py failed, Claude took too long or didn't answer): written once
                // more at the next look (30 s), so it is still ready for Join and the meeting's start
                // rather than only once the recording starts.
                // Not when it was stopped (the app quitting).
                if let a = self.briefsAhead[key], proc.terminationReason == .exit,
                   Self.retryAhead(usable: proc.terminationStatus == 0 && Self.readAhead(a.file) != nil,
                                   triedAgain: self.briefAheadRetried[key] != nil
                                       || self.briefAheadRetried.values.contains { !$0.ids.isDisjoint(with: a.ids) },
                                   shown: a.shown, start: a.start, now: Date()) {
                    self.briefAheadRetried[key] = (a.end, a.ids)
                    self.writeAheadAgain(key)
                    Log.warn("brief ahead: not written; trying once more")
                }
            }
        }
        do {
            try p.run()
            BriefContext.shared.started(key: m.key, ids: m.ids, reader: reader)
            briefAheadProcess = p
            briefsAhead[key] = BriefAhead(key: key, file: out, end: m.end, ids: m.ids, start: m.start, linked: m.linked)
            Log.write("brief ahead: writing for a meeting that ends \(m.end) (its steps: brief[\(p.processIdentifier)] in brief.log)")
        } catch {
            Log.error("brief ahead: could not start: \(error)")
            try? errors?.close()
            try? fm.removeItem(at: inURL)
        }
    }

    /// The brief written ahead for this meeting goes, and is written again at the next look (now).
    func writeAheadAgain(_ key: String) {
        guard let a = briefsAhead[key] else { return }
        try? FileManager.default.removeItem(at: a.file)
        briefsAhead[key] = nil
        briefAheadLook = .distantPast
    }

    /// Whether a brief written ahead that came out with nothing to show is written once more: not
    /// after a second try, not once its card was shown (a recording took it over), and only before
    /// the meeting starts (once it has, the recording's own brief is the next try).
    static func retryAhead(usable: Bool, triedAgain: Bool, shown: Bool, start: Date?, now: Date) -> Bool {
        guard let start, !usable, !triedAgain, !shown else { return false }
        return now < start
    }

    /// The app is quitting: stop both helpers (they would go on alone and leave their files behind).
    func stopBriefHelpers() {
        briefProcess?.terminate()
        briefAheadProcess?.terminate()
        meetingJoin.connector.stop()
    }

    /// Stops a brief still being written (the call ended first) and closes its card if it is
    /// still waiting. A finished brief stays on screen until its countdown ends.
    func stopBrief() {
        briefProcess?.terminate()
        briefProcess = nil
        briefToken = nil
        if let panel = briefPanel, panel.isShown, panel.isWorking { panel.dismiss() }
    }

    /// brief.log opened for appending (O_APPEND): two briefs running at once (one ahead, one at
    /// recording start) add their lines instead of writing over each other's.
    static func briefLogHandle() -> FileHandle? {
        let fd = Darwin.open(briefErrorLog.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        return fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
    }

    static var briefErrorLog: URL {
        // Next to app.log: brief.py's steps (who was found, which sources ran, how each AI run ended,
        // never what they found) and a failed run's Python error. Two of 500 KB at most.
        let u = Log.url.deletingLastPathComponent().appendingPathComponent("brief.log")
        Log.rotate(u, limit: 500_000)
        if !FileManager.default.fileExists(atPath: u.path) { FileManager.default.createFile(atPath: u.path, contents: nil) }
        return u
    }

    /// Keeps each brief in the support folder (briefs/<call folder>.md), outside the call folder: it
    /// may hold what the owner's own sources say about the guest. Only pipeline/prep.py reads it, to
    /// put it on the call's page cut to what that page's readers may see (briefInNotes). The newest
    /// 200 are kept.
    static func keepBrief(_ text: String, title: String, for dir: URL) {
        let fm = FileManager.default
        let briefs = Config.supportDir.appendingPathComponent("briefs")
        try? fm.createDirectory(at: briefs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let f = briefs.appendingPathComponent(dir.lastPathComponent + ".md")
        PrivateFile.write(Data("# \(title)\n\n\(text)\n".utf8), to: f)
        if let all = try? fm.contentsOfDirectory(atPath: briefs.path).filter({ $0.hasSuffix(".md") }).sorted(), all.count > 200 {
            for n in all.prefix(all.count - 200) { try? fm.removeItem(at: briefs.appendingPathComponent(n)) }
        }
    }
}

/// A brief written ahead of a calendar meeting (prepareBriefs): its file, once `done`.
struct BriefAhead {
    let key: String
    let file: URL
    let end: Date
    var done = false
    /// The meeting's start with each of its links' addresses (MeetingJoin.ids): the same meeting in
    /// the other calendar.
    var ids: Set<String> = []
    var start: Date? = nil
    /// The meeting has a link. One without is shown at its start (showUnrecorded), once (`shown`).
    var linked = true
    var shown = false
    /// Shown before the recording started, but its card closed by itself untouched (no one was there):
    /// shown again when the recording starts.
    var unseen = false
}

/// Whole lines out of a pipe read in chunks (only ever touched from the pipe's handler).
final class LineBuffer: @unchecked Sendable {
    private var data = Data()
    func add(_ chunk: Data) -> [Data] {
        data.append(chunk)
        var lines: [Data] = []
        while let nl = data.firstIndex(of: 0x0A) {
            lines.append(Data(data[data.startIndex..<nl]))
            data.removeSubrange(data.startIndex...nl)
        }
        return lines
    }
}

extension AppController {
    nonisolated static func automaticBriefCard(title: String, text: String? = nil, sources: [String] = [],
                                               problem: Bool = false, hideDetails: Bool) -> CardContent {
        guard let text else {
            return briefCard(title: hideDetails ? "" : title, text: "Preparing your brief…")
        }
        guard hideDetails else { return briefCard(title: title, text: text, sources: sources, problem: problem) }
        // An error has nothing private but the guest's name in its title: said at once, without it.
        if problem { return briefCard(title: "Brief", text: text, problem: true) }
        var cover = CardContent(kind: .brief)
        cover.eyebrow = "Brief"
        cover.title = "Your brief is ready"
        cover.reveal = { briefCard(title: title, text: text, sources: sources) }
        return cover
    }

    /// The brief's card: its first line, then its sections ("## About", "## To raise") as small
    /// headings, its lines ("Last time (12 Nov): …") with the labels in bold, its points as bullets, and
    /// where else Claude could have looked in small print. `problem`: an error said in its place.
    nonisolated static func briefCard(title: String, text: String, sources: [String] = [], problem: Bool = false) -> CardContent {
        var c = CardContent(kind: problem ? .problem : .brief)
        c.eyebrow = "Brief"
        c.title = title
        c.body = text
        c.labelled = !problem
        // Shown whole, never cut: the model aims at about 220 words (280 for several guests) and
        // brief.py drops its least important lines past 300/340. On a screen too short for it the
        // body scrolls inside the card.
        c.scrolls = !problem
        if problem { c.bodyLines = 36 }   // an error isn't the brief: cut rather than too tall
        c.footer = sources.isEmpty ? "" : "Checked: " + sources.joined(separator: ", ")
        return c
    }
}

extension PopupPanel {
    /// Asks macOS to leave this card out of screen sharing and screenshots (every card is made
    /// that way: PopupPanel.init). Not every sharing app honours it, so the card can still show
    /// up when you share your whole screen.
    func hideFromScreenSharing() { sharingType = .none }
}
