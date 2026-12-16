import Foundation
import EventKit

/// The owner's Google Calendar read through their Google Calendar connector (claude.ai's, or Codex's)
/// (pipeline/gcal.py), for the Join card and the brief when the Mac's Calendar app can't give them
/// the meetings: no calendar access, or no account in it with any meeting with a link (a Google
/// account never added to Internet Accounts). Read about every 15 minutes near a meeting, every 90
/// otherwise, never while the owner is away from the Mac, and only once the Mac's Calendar has been
/// unable for 10 minutes (`calendarConnector` turns it off), into Support/calendar-connector.json.
/// Never writes to the calendar.
///
/// Not read when the Mac's Calendar already has the same calendar: the account the connector reads
/// (the owner's address in an invite) is one of the Mac's calendar accounts (looked at again once a
/// week), or every meeting with a link in the last read is also in the Mac's Calendar (checked again
/// with one read once a day; after 6 hours when only one meeting said so). When the Mac's Calendar
/// has meetings of its own and a read had no meeting with a link to compare, it is read again only
/// after a day (a week when the read showed no account either).
final class ConnectorCalendar {
    struct Event: Equatable {
        let title: String
        let start: Date
        let end: Date
        /// Where a meeting link may be: the conference link, location, description.
        let texts: [String]
        let organizer: Bool
        /// The organizer's address (lowercased), "" when not known.
        var from = ""
        /// The owner's own answer: accepted, declined, tentative, needsAction, or "" (not on the list).
        let response: String
        let attendees: [[String: String]]
        let attendeeIsMe: [Bool]

        /// The invite's people as eventNow and the brief take them.
        var people: [[String: Any]] {
            zip(attendees, attendeeIsMe).map { ["name": $0["name"] ?? "", "email": $0["email"] ?? "", "me": $1] }
        }
        var status: EKParticipantStatus? {
            switch response {
            case "accepted": return .accepted
            case "declined": return .declined
            case "tentative": return .tentative
            case "needsAction": return .pending
            default: return nil
            }
        }
        var key: String { "gcal|\(Int(start.timeIntervalSince1970))|\(title)" }
    }

    static var file: URL { Config.supportDir.appendingPathComponent("calendar-connector.json") }
    /// What was learned about the connector's calendar, kept when the read itself is deleted: its
    /// account and whether the Mac's Calendar had its meetings ({"account", "accountAt", "covered",
    /// "coveredAt", "coveredBy"}). Deleted when `calendarConnector` is off.
    static var sameFile: URL { Config.supportDir.appendingPathComponent("calendar-connector-same.json") }
    /// How long "the Mac's Calendar had every meeting of the last read" holds before one read checks again.
    static let recheck: TimeInterval = 86400
    /// How often it is read, how long after a failed read it is tried again, and how old a read may be
    /// and still be used (the reads cover 12 hours ahead).
    static let every: TimeInterval = 900
    /// With no meeting with a link in the next 2 hours, less often.
    static let quiet: TimeInterval = 5400
    static let stale: TimeInterval = 3 * 3600
    /// A read that hangs is stopped after this long.
    static let watchdog: TimeInterval = 150
    /// The Mac's Calendar must have been unable to give the meetings for this long before a read
    /// starts (a network blip isn't worth a Claude session), and able again for this long before the
    /// last read is deleted.
    static let settle: TimeInterval = 600
    /// No key, click or pointer move for this long, and no call recorded: the owner is away, and
    /// nothing is read until they are back.
    static let awayAfter: TimeInterval = 600

    /// For the Setup page: whether the last read worked (main thread). nil: never tried.
    static var lastResult: (ok: Bool, at: Date, detail: String)?
    private var process: Process?
    private var lastTry: Date?
    /// Failed reads in a row: each one doubles the wait (30 minutes up to 6 hours).
    private var failures = 0
    private var stopping = false
    /// Since when the read has been needed, and since when it hasn't (main thread).
    private var neededSince: Date?
    private var unneededSince: Date?

    /// The events from the file's JSON, or nil when it isn't one gcal.py wrote. Text is clipped:
    /// whoever sent the invite wrote it.
    static func parse(_ data: Data) -> (fetched: Date, events: [Event])? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fetched = (j["fetched"] as? NSNumber)?.doubleValue, let list = j["events"] as? [[String: Any]] else { return nil }
        let events = list.prefix(200).compactMap { e -> Event? in
            guard let s = (e["start"] as? NSNumber)?.doubleValue, let en = (e["end"] as? NSNumber)?.doubleValue, en > s else { return nil }
            let people = ((e["attendees"] as? [[String: Any]]) ?? []).prefix(20)
            return Event(title: String(((e["title"] as? String) ?? "").prefix(200)),
                         start: Date(timeIntervalSince1970: s), end: Date(timeIntervalSince1970: en),
                         texts: ((e["texts"] as? [Any]) ?? []).compactMap { ($0 as? String).map { String($0.prefix(4000)) } }.prefix(8).map { $0 },
                         organizer: e["organizer"] as? Bool == true,
                         from: String((((e["from"] as? String) ?? "").lowercased()).prefix(120)),
                         response: (e["response"] as? String) ?? "",
                         attendees: people.map { ["name": String((($0["name"] as? String) ?? "").prefix(80)),
                                                  "email": String((($0["email"] as? String) ?? "").prefix(120))] },
                         attendeeIsMe: people.map { $0["me"] as? Bool == true })
        }
        return (Date(timeIntervalSince1970: fetched), events)
    }

    /// The owner's address on the connector's calendar in a read (gcal.py), lower case; "" when unknown.
    static func account(_ data: Data) -> String {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let a = j["account"] as? String else { return "" }
        return String(a.prefix(200)).lowercased()
    }

    /// What is known about whether the Mac's Calendar has the connector's calendar.
    struct Same: Equatable {
        var account = ""
        /// When a read last tried to find the account out (it may have failed, or shown none).
        var accountAt: Date?
        /// Whether every meeting with a link in a read was in the Mac's Calendar too, how many such
        /// meetings said so, and when that was last checked (a read with no such meeting keeps the
        /// earlier answer, and counts as a check).
        var covered: Bool?
        var coveredAt: Date?
        var coveredBy = 0
    }

    /// Kept in memory (main thread), read from the file once and written only when it changes.
    private static var same: Same?

    static func loadSame() -> Same {
        if let s = same { return s }
        let s = parseSame(try? Data(contentsOf: sameFile))
        same = s
        return s
    }

    static func parseSame(_ data: Data?) -> Same {
        guard let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return Same() }
        func date(_ k: String) -> Date? { (j[k] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } }
        return Same(account: String(((j["account"] as? String) ?? "").prefix(200)).lowercased(), accountAt: date("accountAt"),
                    covered: j["covered"] as? Bool, coveredAt: date("coveredAt"),
                    coveredBy: max(0, (j["coveredBy"] as? NSNumber)?.intValue ?? 0))
    }

    static func saveSame(_ s: Same) {
        guard s != loadSame() else { return }
        same = s
        var j: [String: Any] = ["account": s.account]
        if let a = s.accountAt { j["accountAt"] = a.timeIntervalSince1970 }
        if let c = s.covered, let at = s.coveredAt {
            j["covered"] = c
            j["coveredAt"] = at.timeIntervalSince1970
            j["coveredBy"] = s.coveredBy
        }
        guard let d = try? JSONSerialization.data(withJSONObject: j) else { return }
        PrivateFile.write(d, to: sameFile)
    }

    /// Turned off: what was learned is deleted with the read (main thread).
    private static func forgetSame() {
        if same == Same() { return }   // nothing kept, and the file was looked for already
        same = Same()
        if FileManager.default.fileExists(atPath: sameFile.path) { try? FileManager.default.removeItem(at: sameFile) }
    }

    /// A matching account is looked at again after this long (the connector may be on another account now).
    static let accountRecheck: TimeInterval = 7 * 86400
    /// "Every meeting was in the Mac's Calendar" from one meeting only holds this long, not a day.
    static let recheckOne: TimeInterval = 6 * 3600

    /// Whether the Mac's Calendar has the calendar the connector reads: true when the connector's
    /// account, seen in the last week, is one of the Mac's calendar accounts (`macAccounts`: their
    /// names and calendar names, lower case; nil until read), or the last read's meetings with a link
    /// were all in the Mac's Calendar less than a day ago (6 hours when there was only one); false
    /// when it is known not to be (or never read: one read finds out); nil when it can't be told (then
    /// the Mac's own meeting count decides, as before): no read has had a meeting with a link to
    /// compare, for a day when its account is known (and not one of the Mac's), a week when not.
    static func sameAsMac(_ s: Same, macAccounts: Set<String>?, now: Date) -> Bool? {
        guard let mac = macAccounts else { return nil }
        if !s.account.isEmpty, mac.contains(s.account), let at = s.accountAt, now.timeIntervalSince(at) < accountRecheck { return true }
        if let c = s.covered, let at = s.coveredAt, now >= at,
           now.timeIntervalSince(at) < (c && s.coveredBy < 2 ? recheckOne : recheck) { return c }
        if s.covered != nil { return false }   // an answer too old to go by: one read checks again
        // No read has had a meeting with a link to compare. Never tried, or not since `unknownFor`:
        // one read finds out. Until then the Mac's own meetings decide, so a quiet calendar on an
        // account the Mac doesn't name isn't read every 90 minutes for good.
        guard let at = s.accountAt, now.timeIntervalSince(at) < unknownFor(s) else { return false }
        return nil
    }

    /// How long a read that couldn't say whether the calendars are the same counts as the try: a
    /// day when it showed an account (one the Mac doesn't name), a week when it showed none.
    static func unknownFor(_ s: Same) -> TimeInterval {
        s.covered == nil && !s.account.isEmpty ? recheck : accountRecheck
    }

    /// Whether every meeting with a link in `events` (not over yet) is also in the Mac's Calendar
    /// (`macKeys`: start and meeting address, as MeetingJoin.macMeetingKeys gives them), and how many
    /// such meetings there are; nil when the read has none, so it can't be told.
    static func covered(_ events: [Event], macKeys: Set<String>, now: Date) -> (all: Bool, meetings: Int)? {
        let linked = events.filter { $0.end > now }.map { MeetingJoin.ids(start: $0.start, texts: $0.texts) }.filter { !$0.isEmpty }
        guard !linked.isEmpty else { return nil }
        return (linked.allSatisfy { !$0.isDisjoint(with: macKeys) }, linked.count)
    }

    /// `s` after a read that worked: its account (`account`, "" when no invite showed it) and what
    /// comparing its meetings with the Mac's Calendar said (`compared`, from `covered`). A read with
    /// no meeting with a link can't say: the earlier answer is kept and counts as checked now, so a
    /// day without meetings doesn't leave the calendar read every time.
    static func learned(_ s: Same, account: String, compared: (all: Bool, meetings: Int)?, now: Date) -> Same {
        var s = s
        if !account.isEmpty { s.account = account }
        s.accountAt = now
        if let compared {
            s.covered = compared.all
            s.coveredBy = compared.meetings
            s.coveredAt = now
        } else if s.covered != nil {
            s.coveredAt = now
        }
        return s
    }

    /// `s` after a read that failed: it still counts as the try to find out, when there was none or
    /// the last is over a week old (so a connector that doesn't work isn't tried over and over on a
    /// Mac whose own Calendar has the meetings); tried again in a week (a day when the account is
    /// known and no read has had a meeting to compare: `unknownFor`). Meetings that were all in the
    /// Mac's Calendar at the last read that worked still count as checked now.
    static func tried(_ s: Same, now: Date) -> Same {
        var s = s
        // Its meetings were all in the Mac's Calendar when it last worked: that holds until it works again.
        if s.covered == true { s.coveredAt = now }
        if let at = s.accountAt, now >= at, now.timeIntervalSince(at) < unknownFor(s) { return s }
        s.accountAt = now
        return s
    }

    /// The file as last parsed, by its modification date and size: the app's loop asks every 2
    /// seconds, and only a new read is parsed again (any thread).
    private static let cacheLock = NSLock()
    private static var cached: (modified: Date, size: Int, fetched: Date, account: String, events: [Event], withLink: Int)?
    private static var cachedBad: (modified: Date, size: Int)?

    static func read() -> (fetched: Date, account: String, events: [Event])? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let modified = attrs?[.modificationDate] as? Date else {
            cached = nil
            cachedBad = nil
            return nil
        }
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        if let c = cached, c.modified == modified, c.size == size { return (c.fetched, c.account, c.events) }
        if let b = cachedBad, b.modified == modified, b.size == size { return nil }
        guard let data = try? Data(contentsOf: file), let got = parse(data) else {
            cached = nil
            cachedBad = (modified, size)
            return nil
        }
        let owner = account(data)
        cached = (modified, size, got.fetched, owner, got.events, got.events.filter { MeetingLink.find(in: $0.texts) != nil }.count)
        cachedBad = nil
        return (got.fetched, owner, got.events)
    }

    /// The last read's events, if it is recent enough to use (any thread).
    static func load(now: Date = Date(), expectedAccount: String = "") -> [Event] {
        guard ExternalAccess.approved(), let got = read(), usable(fetched: got.fetched, now: now),
              expectedAccount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || accountMatches(got.account, expected: expectedAccount) else { return [] }
        return got.events
    }

    static func accountMatches(_ actual: String, expected: String) -> Bool {
        let wanted = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !wanted.isEmpty && actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted
    }

    /// A read is used for 3 hours, and never one dated in the future.
    static func usable(fetched: Date, now: Date) -> Bool {
        now.timeIntervalSince(fetched) < stale && fetched <= now.addingTimeInterval(60)
    }

    /// Whether to read the calendar through the connector: on, the connector
    /// not known to be missing, no calendar link working, and the Mac's Calendar unable to give the
    /// meetings: no access; or, with access, not the same calendar (`same`, sameAsMac); or, when that
    /// can't be told, no meeting with a link in it this fortnight.
    static func needed(on: Bool, connector: Bool?, macAccess: Bool, macMeetings: Int?, links: MeetingJoin.Links,
                       same: Bool? = nil) -> Bool {
        guard on && connector != false && links == .none else { return false }
        if !macAccess { return true }
        if let same { return !same }
        return macMeetings == 0
    }

    /// Whether the last setup check saw the Google Calendar connector (setup/connectors.json): nil when unknown.
    static func connectorConnected() -> Bool? {
        let f = Config.supportDir.appendingPathComponent("setup/connectors.json")
        return connectorConnected(try? Data(contentsOf: f))
    }

    /// From the setup check's file: nil when unknown (no file, another AI's, over a week old); false
    /// when it listed the owner's connectors and Google Calendar wasn't among them. With Codex the
    /// file names its Google Calendar server "claude.ai Google Calendar" too (codex_shim.py).
    static func connectorConnected(_ data: Data?, now: Date = Date(), provider: String = AI.provider.rawValue) -> Bool? {
        guard let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (j["provider"] as? String ?? "claude") == provider, let servers = j["servers"] as? [String: Any],
              let at = (j["checked"] as? NSNumber)?.doubleValue, now.timeIntervalSince1970 - at <= 7 * 86400 else { return nil }
        if let on = servers["claude.ai Google Calendar"] as? Bool { return on }
        // Codex leaves out a server whose state it couldn't tell (codex_shim.mcp_list): unknown.
        if provider == "openai" { return nil }
        return servers.keys.contains { $0.hasPrefix("claude.ai ") } ? false : nil
    }

    /// How long to wait after the last read: 15 minutes with a meeting coming up in the next 2 hours,
    /// 90 otherwise; after failures, 30 minutes doubling up to 6 hours.
    static func wait(failures: Int, events: [Event], now: Date) -> TimeInterval {
        if failures > 0 { return min(6 * 3600, 1800 * pow(2, Double(min(failures - 1, 4)))) }
        let soon = events.contains { $0.start > now && $0.start < now.addingTimeInterval(2 * 3600) && MeetingLink.find(in: $0.texts) != nil }
        return soon ? every : quiet
    }

    /// The last read's time, from the file (a restart doesn't read again at once).
    static func fetchedAt() -> Date? { read()?.fetched }

    /// A read recent enough to use is there.
    static var hasCache: Bool { fetchedAt().map { usable(fetched: $0, now: Date()) } ?? false }

    /// Google Calendar is being read through the connector: the last read worked, or, before the
    /// first one since the app started, the read kept from before is still good (main thread).
    static var inUse: Bool { isInUse(lastOK: lastResult?.ok, hasCache: hasCache) }
    static func isInUse(lastOK: Bool?, hasCache: Bool) -> Bool { lastOK ?? hasCache }

    /// How many meetings with a link the read in use holds (main thread).
    static var meetingsWithLink: Int {
        guard let got = read(), usable(fetched: got.fetched, now: Date()) else { return 0 }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cached?.withLink ?? 0
    }

    /// Whether the owner is away: no input for `awayAfter`, and no call being recorded (in a long
    /// call nobody touches the keyboard).
    static func away(idle: TimeInterval, recording: Bool) -> Bool { !recording && idle >= awayAfter }

    /// Whether `since` (when a state began) is at least `settle` ago.
    static func settled(since: Date?, now: Date) -> Bool {
        since.map { now.timeIntervalSince($0) >= settle } ?? false
    }

    /// Not needed any more (turned off, Codex, the Mac's Calendar has the meetings now): the read is
    /// deleted, so nothing uses it, and invite text doesn't stay on the Mac.
    private func forget() {
        if FileManager.default.fileExists(atPath: Self.file.path) { try? FileManager.default.removeItem(at: Self.file) }
        Self.lastResult = nil
        failures = 0
        lastTry = nil
        neededSince = nil
        unneededSince = nil
    }

    /// Main thread, from the app's loop: start a read when one is due.
    /// `mayStart`: false on a first run until its permissions step has said what the calendar is for.
    /// `macAccounts`: the Mac's calendar accounts and calendar names (MeetingJoin.macAccounts).
    /// `away`: the owner isn't at the Mac (`away(idle:recording:)`), so nothing is read until they are.
    /// `compare`: after a read, whether its meetings are all in the Mac's Calendar (off the main thread).
    func refresh(_ config: Config, macMeetings: Int?, macAccounts: Set<String>? = nil, claude: String, mayStart: Bool = true,
                 away: Bool = false, compare: (([Event], Date) -> (all: Bool, meetings: Int)?)? = nil) {
        guard ExternalAccess.approved() else { stop(); forget(); return }
        guard process == nil else { return }
        let now = Date()
        let macAccess = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        let want = (config.joinPopup && config.joinPopupSeconds > 0) || (config.brief && config.briefSeconds > 0)
        guard want, config.calendarConnector else {
            forget()   // turned off: the read is deleted at once, and what was learned from it
            Self.forgetSame()
            return
        }
        let same = macAccess ? Self.sameAsMac(Self.loadSame(), macAccounts: macAccounts, now: now) : nil
        guard Self.needed(on: true, connector: nil,
                          macAccess: macAccess, macMeetings: macMeetings, links: MeetingJoin.linksState(), same: same) else {
            if same == true {
                Log.once("calendar: the Mac's Calendar has the same Google Calendar as the connector, so it isn't read through \(AI.name)")
            }
            // The Mac's Calendar or a calendar link has the meetings, or isn't counted yet: the read is
            // deleted only once that has held for 10 minutes, not on one good look.
            neededSince = nil
            if unneededSince == nil { unneededSince = now }
            if Self.settled(since: unneededSince, now: now) { forget() }
            return
        }
        unneededSince = nil
        if neededSince == nil { neededSince = now }
        // Not on a blip: only once the Mac's Calendar has been unable for 10 minutes.
        guard mayStart, !away, Self.settled(since: neededSince, now: now) else { return }
        // The Mac's Calendar has meetings of its own: this read only finds out whether the connector's
        // calendar is another one.
        let checking = macAccess && (macMeetings ?? 0) > 0
        if lastTry == nil { lastTry = Self.fetchedAt() ?? .distantPast }
        // The shortest wait first: the events are looked through only when a read may be due.
        guard now.timeIntervalSince(lastTry ?? .distantPast) >= Self.every else { return }
        guard now.timeIntervalSince(lastTry ?? .distantPast) >= Self.wait(failures: failures,
            events: Self.load(now: now, expectedAccount: config.calendarOwnerEmail), now: now) else { return }
        lastTry = now
        // Only now (at most every 15 minutes): the setup check's file says the connector is missing.
        // (forget() also starts the 10 minutes again.)
        if Self.connectorConnected() == false {
            Log.once("calendar: the Google Calendar connector isn't connected, so the Join card and brief can't read Google Calendar without the Mac's Calendar app")
            forget()
            lastTry = now
            return
        }
        let p = Pipeline.process("gcal.py", [claude, Self.file.path])
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            let why = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? ""
            DispatchQueue.main.async {
                guard let self, self.process === proc else { return }
                self.process = nil
                if self.stopping { self.stopping = false; return }   // the app is quitting: not a failure
                let ok = proc.terminationStatus == 0
                if ok { self.learn(compare: compare) } else { Self.saveSame(Self.tried(Self.loadSame(), now: Date())) }
                let was = Self.lastResult?.ok
                self.failures = ok ? 0 : self.failures + 1
                let reason = why.isEmpty ? "took too long" : String(why.prefix(160))
                Self.lastResult = (ok, Date(), ok ? "read" : reason)
                if ok != was {
                    Log.write(!ok ? "calendar: couldn't read Google Calendar through the connector: \(reason)"
                              : checking ? "calendar: checking whether Google Calendar is the same as the Mac's (one read through the connector)"
                              : "calendar: reading Google Calendar through the connector (the Mac's Calendar can't give the meetings)")
                }
            }
        }
        guard ExternalAccess.approved() else { return }
        do {
            try p.run()
            process = p
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.watchdog) { [weak self] in
                if let self, self.process === p, p.isRunning { p.terminate() }
            }
        } catch {
            failures += 1
            Self.lastResult = (false, now, "could not start")
            Log.once("calendar: couldn't start the Google Calendar read: \(error)")
        }
    }

    /// After a read: remember its account and whether its meetings are all in the Mac's Calendar.
    private func learn(compare: (([Event], Date) -> (all: Bool, meetings: Int)?)?) {
        guard let got = Self.read() else { return }
        let now = Date()
        DispatchQueue.global(qos: .utility).async {
            let compared = compare?(got.events, now)
            DispatchQueue.main.async {
                let s = Self.learned(Self.loadSame(), account: got.account, compared: compared, now: now)
                Self.saveSame(s)
                if compared?.all == true {
                    Log.write("calendar: every meeting the connector read is in the Mac's Calendar too: not reading it through \(AI.name) (checked again in \(s.coveredBy < 2 ? "6 hours" : "a day"))")
                }
            }
        }
    }

    func stop() {
        if let p = process, p.isRunning { stopping = true; p.terminate() }
    }

    // MARK: what the Join card and the brief take from it

    /// Meetings with a link that start within `lead` from now, or started at most lateBy ago, that the
    /// owner organises or didn't decline or leave unanswered (MeetingJoin.wanted).
    static func due(_ events: [Event], now: Date, lead: TimeInterval) -> [MeetingJoin.Upcoming] {
        events.compactMap { e in
            guard MeetingJoin.isDue(start: e.start, now: now, lead: lead),
                  MeetingJoin.wanted(organiser: e.organizer, status: e.status) else { return nil }
            let links = MeetingLink.all(in: e.texts)
            guard let link = links.first else { return nil }
            return MeetingJoin.Upcoming(title: e.title, start: e.start, link: link, others: links)
        }
    }

    /// The meeting going on now, by the same rule as MeetingJoin.eventNow (MeetingJoin.callEvent): from
    /// 15 minutes before its start to its end, not declined, and not an unanswered invite no teammate
    /// sent unless it carries the call's own link (MeetingJoin.mayBeTheCall).
    static func now(_ events: [Event], meetingURL: String, service: String, at now: Date,
                    teammates: Set<String> = MeetingJoin.teammateEmails()) -> MeetingJoin.EventNow? {
        let on = events.filter { $0.start.addingTimeInterval(-15 * 60) <= now && $0.end > now }
        guard let e = MeetingJoin.callEvent(on, meetingURL: meetingURL, service: service, at: now,
                                            start: { $0.start }, texts: { ev in ev.texts.map { t -> String? in t } },
                                            may: { ev, byLink in
                                                MeetingJoin.mayBeTheCall(organizer: ev.organizer, status: ev.status, from: ev.from,
                                                                         teammates: teammates, byLink: byLink)
                                            },
                                            unanswered: { MeetingJoin.isUnanswered(organizer: $0.organizer, status: $0.status) },
                                            withOthers: { $0.attendeeIsMe.contains(false) })
        else { return nil }
        return MeetingJoin.EventNow(key: e.key, end: e.end, title: e.title, attendees: e.people, history: [],
                                    linked: MeetingLink.find(in: e.texts) != nil, ids: MeetingJoin.ids(start: e.start, texts: e.texts),
                                    invite: MeetingJoin.inviteText(e.texts))
    }

    /// Meetings for the brief written ahead, by the same rules as MeetingJoin.soon.
    static func soon(_ events: [Event], ahead: TimeInterval, skipping done: Set<String>, startedToo: Bool, at now: Date,
                     teammates: Set<String> = MeetingJoin.teammateEmails()) -> [MeetingJoin.Soon] {
        events.compactMap { e -> MeetingJoin.Soon? in
            guard e.start <= now.addingTimeInterval(ahead), e.start >= now.addingTimeInterval(startedToo ? -10 * 60 : 0),
                  e.end > now, !done.contains(e.key),
                  MeetingJoin.mayBrief(organizer: e.organizer, status: e.status, from: e.from, teammates: teammates),
                  e.attendeeIsMe.contains(false) else { return nil }
            let link = MeetingLink.find(in: e.texts)
            return MeetingJoin.Soon(key: e.key, end: e.end,
                                    input: ["title": "", "meetingURL": link?.url.absoluteString ?? "", "callDir": "",
                                            "event": String(e.title.prefix(200)), "attendees": e.people, "history": [] as [Any],
                                            "invite": MeetingJoin.inviteText(e.texts)],
                                    ids: MeetingJoin.ids(start: e.start, texts: e.texts), start: e.start, linked: link != nil)
        }.sorted { $0.end < $1.end }
    }
}
