import AppKit
import EventKit

/// The next meeting with someone else on the invite, for Home's "Next call" card and the menu:
/// when, who, its Join link, and whether its brief is written yet. Read from the same calendars as
/// the brief written ahead (MeetingJoin.soon: macOS Calendar and the calendar connector's copy,
/// not pasted calendar links), with the same rule on who it is with: a meeting you organise or said yes or maybe to,
/// never an invite left unanswered that no teammate sent.
struct NextCall: Equatable {
    enum Brief: Equatable {
        /// The brief is turned off.
        case off
        /// Written this many minutes before the start (0: when the call starts recording).
        case later(Int)
        case writing
        case ready
        /// Written, but there was no one to brief on (no one known, or only teammates), or it couldn't be written.
        case none
    }

    let key: String
    let title: String
    let start: Date
    let end: Date
    /// The other people on the invite, by name (or address when there is no name).
    let people: [String]
    /// What Join opens (MeetingLink.opening), and its service ("Zoom"); nil and "" without a link.
    let opening: URL?
    let service: String
    /// Its start with each of its links' addresses (MeetingJoin.ids): how a brief written ahead is
    /// found when the other calendar had the same meeting first.
    let ids: Set<String>
    var brief: Brief = .off
    /// It has a meeting link (MeetingJoin.Soon.linked): one without gets a brief only with briefNoLink on.
    var linked = true

    /// How far ahead the card looks.
    static let lookAhead: TimeInterval = 12 * 3600

    /// The first of `soon` by start, as a card shows it. nil when there is none.
    static func first(_ soon: [MeetingJoin.Soon]) -> NextCall? {
        let dated = soon.compactMap { s -> (MeetingJoin.Soon, Date)? in s.start.map { (s, $0) } }
        guard let first = dated.min(by: { $0.1 < $1.1 }) else { return nil }
        let (s, start) = first
        let title = ((s.input["event"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let link = (s.input["meetingURL"] as? String).flatMap(MeetingLink.parse)
        return NextCall(key: s.key, title: String(title.prefix(120)), start: start, end: s.end,
                        people: names((s.input["attendees"] as? [[String: Any]]) ?? []),
                        opening: link?.opening, service: link?.service ?? "", ids: s.ids, linked: s.linked)
    }

    /// The invite's other people: names, or the address for one without a name; never the owner.
    static func names(_ people: [[String: Any]]) -> [String] {
        people.compactMap { p -> String? in
            guard (p["me"] as? Bool) != true else { return nil }
            let name = ((p["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let mail = ((p["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let s = name.isEmpty ? mail : name
            return s.isEmpty ? nil : String(s.prefix(60))
        }
    }

    /// "Dana Levi, Sam Cohen and 3 more".
    var who: String {
        guard !people.isEmpty else { return "" }
        if people.count <= 3 { return people.count == 1 ? people[0] : people.dropLast().joined(separator: ", ") + " and " + people.last! }
        return people.prefix(2).joined(separator: ", ") + " and \(people.count - 2) more"
    }

    /// "10:30", "Tomorrow 9:00", or "Started 10:30".
    func when(now: Date = Date()) -> String {
        let tf = DateFormatter(); tf.timeStyle = .short; tf.dateStyle = .none
        let t = tf.string(from: start)
        if start <= now { return "Started \(t)" }
        if !Calendar.current.isDate(start, inSameDayAs: now) { return "Tomorrow \(t)" }
        return t
    }

    /// "in 25 min", "in 2 h 10 min", or "" once it has started.
    func until(now: Date = Date()) -> String {
        let m = Int((start.timeIntervalSince(now) / 60).rounded(.up))
        guard m > 0 else { return "" }
        if m < 60 { return "in \(m) min" }
        return m % 60 == 0 ? "in \(m / 60) h" : "in \(m / 60) h \(m % 60) min"
    }

    /// The brief's state as one short line; "" when it is off.
    var briefLine: String {
        switch brief {
        case .off: return ""
        case .later(let m): return m > 0 ? "Brief written \(m) min before" : "Brief when the call starts"
        case .writing: return "Writing the brief…"
        case .ready: return "Brief ready"
        case .none: return "No brief for this one"
        }
    }
}

extension AppController {
    /// Once in the 2-second loop (checkUpcomingMeetings), every 30 seconds at most: the next meeting
    /// read again off the main thread. Only while the Join card or the brief is on (the calendars
    /// are read for those) and a calendar can be read.
    func refreshNextCall() {
        guard Date().timeIntervalSince(nextCallLook) >= 30, !nextCallReading else { return }
        nextCallLook = Date()
        let wanted = (config.joinPopup && config.joinPopupSeconds > 0) || (config.brief && config.briefSeconds > 0)
        guard wanted, EKEventStore.authorizationStatus(for: .event) == .fullAccess || ConnectorCalendar.hasCache else {
            nextCallFound = nil
            return
        }
        // While a call is recorded, the meeting going on now may be this call: only the ones after it.
        var recording = false
        if case .recording = state { recording = true }
        nextCallReading = true
        let join = meetingJoin
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let next = NextCall.first(join.soon(ahead: NextCall.lookAhead, startedToo: !recording, history: false))
            DispatchQueue.main.async {
                self?.nextCallReading = false
                self?.nextCallFound = next
            }
        }
    }

    /// The next meeting as Home and the menu show it now: with its brief's state, and nil once it
    /// has been going on for 10 minutes (the next read finds the one after it).
    func nextCall(now: Date = Date()) -> NextCall? {
        guard var n = nextCallFound, n.end > now, n.start.addingTimeInterval(10 * 60) > now else { return nil }
        n.brief = briefState(n)
        return n
    }

    private func aheadBrief(_ n: NextCall) -> BriefAhead? {
        briefsAhead[n.key] ?? briefsAhead.values.first { !$0.ids.isDisjoint(with: n.ids) }
    }

    private func briefState(_ n: NextCall) -> NextCall.Brief {
        guard config.brief, config.briefSeconds > 0 else { return .off }
        // In person or by phone, with briefNoLink off: none written ahead, and none shown at its start.
        guard n.linked || config.briefNoLink else { return .off }
        // Written ahead at most 30 minutes before (prepareBriefs).
        guard let a = aheadBrief(n) else { return .later(min(config.briefAheadMinutes, 30)) }
        guard a.done else { return .writing }
        // Read once (the file doesn't change once done), not from disk at every refresh.
        let state: NextCall.Brief
        if let known = aheadStates[a.file.path] { state = known } else {
            if let j = Self.readAhead(a.file) { state = j["skip"] as? Bool == true ? .none : .ready }
            else { state = .later(0) }   // not written ahead: written when the call starts
            if aheadStates.count > 20 { aheadStates = [:] }
            aheadStates[a.file.path] = state
        }
        return state
    }

    /// Show the next meeting's brief, written ahead, in its card (left out of screen sharing). It is
    /// still shown by itself when the meeting starts, which closes this one first.
    func showNextBrief() {
        guard let n = nextCall(), let a = aheadBrief(n), a.done, let j = Self.readAhead(a.file),
              j["skip"] as? Bool != true, let answer = j["answer"] as? String else { return }
        // Open already, by hand or by itself: not a second card.
        if let p = nextBriefPanel, p.isShown { return }
        // The brief shown by itself for a meeting with no link that started (not a recorded call's).
        // Covered (hideBriefDetails): asking for it shows its details there.
        if let p = briefPanel, p.isShown, case .idle = state {
            if p.model.content.reveal != nil { p.model.onReveal() }
            return
        }
        let title = (j["title"] as? String).map { String($0.prefix(80)) } ?? "Brief"
        let sources = (j["sources"] as? [String]) ?? []
        let panel = PopupPanel.show(Self.briefCard(title: title, text: answer, sources: sources), countdown: config.briefSeconds)
        panel.hideFromScreenSharing()
        nextBriefPanel = panel
        nextBriefKey = a.key
        Log.write("brief: the next meeting's brief opened from Home or the menu")
    }

    /// Add context… on Home's Next call card: what the owner wrote for this meeting's brief ("" takes it
    /// away). One already written is written again with it; one being written, once it is done.
    func setBriefContext(_ text: String, for n: NextCall) {
        let ahead = aheadBrief(n)
        guard BriefContext.shared.save(text, for: n, reader: AI.reader, briefStarted: ahead != nil),
              let a = ahead, a.done, n.start > Date() else { return }   // started: the recording's own brief takes it
        if nextBriefKey == a.key { nextBriefPanel?.dismiss(); nextBriefPanel = nil }
        writeAheadAgain(a.key)
        Log.write("brief ahead: its context changed; writing it again")
    }

    /// Join the next meeting: its link, as the Join card opens it.
    func joinNextCall() {
        guard let n = nextCall(), let u = n.opening else { return }
        Log.write("next call: joining \(n.service) meeting")
        _ = NSWorkspace.shared.open(u)
        showBriefAtJoin(ids: n.ids)
    }

    @objc func joinNextClicked() { joinNextCall() }
    @objc func nextBriefClicked() { showNextBrief() }

    /// The menu's line for the next meeting, with Join and the brief in its submenu; nil when there is none.
    func nextCallMenu() -> NSMenuItem? {
        guard let n = nextCall() else { return nil }
        let name = n.title.isEmpty ? (n.who.isEmpty ? "Meeting" : n.who) : n.title
        let it = NSMenuItem(title: "Next: \(n.when()) · \(String(name.prefix(60)))", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        func line(_ s: String) { let l = NSMenuItem(title: s, action: nil, keyEquivalent: ""); l.isEnabled = false; sub.addItem(l) }
        if !n.who.isEmpty { line("With \(n.who)") }
        if n.opening != nil { sub.addItem(item("Join \(n.service)", #selector(joinNextClicked))) }
        if n.brief == .ready {
            sub.addItem(item("View brief", #selector(nextBriefClicked)))
        } else if !n.briefLine.isEmpty {
            line(n.briefLine)
        }
        if sub.items.isEmpty { line(n.until().isEmpty ? "Going on now" : "Starts \(n.until())") }
        it.submenu = sub
        return it
    }
}
