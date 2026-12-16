import AppKit
import EventKit

/// The "join" card: shortly before a calendar meeting that has a Meet, Zoom, Teams, Webex or Whereby
/// link, a card in the top-right corner offers Join, which opens the meeting in one click. It closes
/// itself after joinPopupSeconds (paused while the pointer is on it). Reads the calendars in macOS
/// Calendar, and any calendar whose secret iCal address is in `calendarLinks` (for work calendars
/// that aren't in macOS Calendar); never writes. Turned on and off by `joinPopup` (a switch in Settings).
final class MeetingJoin {
    private let store = EKEventStore()
    /// Google Calendar through the owner's connector, when the Mac's Calendar can't give the meetings.
    let connector = ConnectorCalendar()
    private let queue = DispatchQueue(label: "meeting-join", qos: .utility)
    private var lastLook = Date.distantPast
    private var looking = false
    private var asked = false
    /// False on a first run until its permissions step: macOS isn't asked for the calendars before
    /// the welcome window has said what they are for (AppController.askPermissions).
    var mayAsk = true
    /// Calendar access as last seen: a store made before access was given reads no calendars until reset.
    private var hadAccess = false
    private var soonReset = false
    /// Meetings already shown (start + meeting address), so each gets one card even when it is in
    /// two calendars. Forgotten once long past.
    private var shown: [String: Date] = [:]

    /// What was read from each calendar link (main thread).
    private struct Feed {
        var occurrences: [ICS.Occurrence] = []
        var readAt: Date?
        var tried = Date.distantPast
        var reading = false
    }
    private var feeds: [String: Feed] = [:]
    private var feedTasks: [UUID: URLSessionTask] = [:]
    /// For the Settings page: each link's label and how its last read went (main thread).
    static var feedStatus: [String: (ok: Bool?, detail: String)] = [:]

    /// How often the calendars are looked at, and how often a calendar link is read again.
    static let every: TimeInterval = 20
    static let feedEvery: TimeInterval = 600
    static let feedRetry: TimeInterval = 120

    /// How many of macOS Calendar's meetings in the last and next 7 days have a meeting link, as last
    /// counted (main thread; nil until counted, or without calendar access). None at all, with accounts
    /// in Calendar, usually means the owner's meetings are in a calendar the Mac doesn't have (a Google
    /// account never added to Internet Accounts): the Join card then has nothing to show, and says so.
    static var macMeetingsWithLink: Int?
    /// The Mac's CalDAV calendar accounts and their calendars' names, lower case (Google's is usually the
    /// account's address), read with the count: nil until then. The Google Calendar connector isn't
    /// read through Claude when its account is one of these (ConnectorCalendar.sameAsMac).
    static var macAccounts: Set<String>?
    private var countedAt = Date.distantPast
    /// A meeting that started up to this long ago still gets its card (the Mac was asleep, or the app
    /// just started).
    static let lateBy: TimeInterval = 120

    /// Called from the app's 2-second loop, on the main thread.
    func tick(_ config: Config, recordingURL: String, recording: Bool = false, show: @escaping (Upcoming) -> Void) {
        if !ExternalAccess.approved() {
            for task in feedTasks.values { task.cancel() }
            feedTasks.removeAll()
            feeds.removeAll()
            Self.feedStatus.removeAll()
        }
        let joinOn = config.joinPopup && config.joinPopupSeconds > 0
        // The brief (Brief.swift) reads the calendar too, when a call starts: access is asked for
        // here, while no call is recorded, never in the middle of one.
        guard joinOn || config.brief, !looking,
              Date().timeIntervalSince(lastLook) >= Self.every else { return }
        lastLook = Date()
        if joinOn && ExternalAccess.approved() { readFeeds(config.calendarLinks) }
        var useMac = false
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: useMac = joinOn
        case .notDetermined:
            if !asked, !recording, mayAsk {
                asked = true
                Log.write("calendar: asking for access (join card, brief)")
                store.requestFullAccessToEvents { ok, _ in Log.write("calendar access: \(ok)") }
            }
        default:
            Log.once("calendar: no access to macOS Calendar, so no join card from it and no attendees for the brief (System Settings → Privacy & Security → Calendars)")
        }
        guard joinOn else {
            // Only the brief is on: access was all it needed here, and the count (for reading Google
            // Calendar through the connector when the Mac's Calendar has no meetings).
            if config.brief, EKEventStore.authorizationStatus(for: .event) == .fullAccess { countOnly(ownerEmail: config.calendarOwnerEmail) } else { forgetCount() }
            return
        }
        let reset = useMac && !hadAccess
        hadAccess = useMac
        if !useMac || reset { forgetCount() }
        let fromLinks = ExternalAccess.approved() ? feeds.values.flatMap(\.occurrences) : []
        let fromConnector = ExternalAccess.approved() ? ConnectorCalendar.load(expectedAccount: config.calendarOwnerEmail) : []
        guard useMac || !fromLinks.isEmpty || !fromConnector.isEmpty else { return }
        looking = true
        let lead = TimeInterval(max(0, config.joinPopupMinutesBefore)) * 60
        // While nothing was found, count again on every look (an account just added shows up within
        // seconds); once there are meetings, every 10 minutes is enough.
        let recount = useMac && Self.shouldCount(last: Self.macMeetingsWithLink, since: Date().timeIntervalSince(countedAt))
        queue.async { [weak self] in
            guard let self else { return }
            if reset { self.store.reset() }
            let now = Date()
            let found = (useMac ? self.upcoming(now: now, lead: lead, ownerEmail: config.calendarOwnerEmail) : []) + Self.due(fromLinks, now: now, lead: lead)
                + ConnectorCalendar.due(fromConnector, now: now, lead: lead)
            // Every 10 minutes: whether macOS Calendar has any meeting with a link at all.
            let count: Int? = recount ? self.meetingsWithLink(now: now, ownerEmail: config.calendarOwnerEmail) : nil
            let accounts = recount ? self.accountNames(ownerEmail: config.calendarOwnerEmail) : nil
            DispatchQueue.main.async {
                self.looking = false
                if let count, self.hadAccess {
                    self.countedAt = now
                    Self.macMeetingsWithLink = count
                    Self.macAccounts = accounts
                    if Self.nothingToShow(macMeetings: count, links: Self.linksState()), !ConnectorCalendar.inUse {
                        Log.once("join card: macOS Calendar has no meetings with a Meet, Zoom or Teams link in the last or next 7 days, and no calendar link could be read: no card can show. If your meetings are in Google Calendar or Outlook, add that account in System Settings → Internet Accounts, or add its secret calendar link")
                    }
                }
                self.shown = self.shown.filter { now.timeIntervalSince($0.value) < 6 * 3600 }
                guard ExternalAccess.approved() || (fromLinks.isEmpty && fromConnector.isEmpty) else { return }
                for m in found where !m.keys.contains(where: { self.shown[$0] != nil }) {
                    for k in m.keys { self.shown[k] = m.start }
                    // Already in that meeting (its address is the call being recorded): no card.
                    if m.link.isSame(as: recordingURL) { continue }
                    Log.write("join card: \(m.service) meeting at \(m.start)")
                    show(m)
                }
            }
        }
    }

    /// Ask for the calendars now, if the Join card or the brief wants them and macOS was never
    /// asked: the first run's permissions step. Main thread, like tick.
    func askNow(_ config: Config) {
        mayAsk = true
        guard (config.joinPopup && config.joinPopupSeconds > 0) || config.brief, !asked,
              EKEventStore.authorizationStatus(for: .event) == .notDetermined else { return }
        asked = true
        Log.write("calendar: asking for access (join card, brief)")
        store.requestFullAccessToEvents { ok, _ in Log.write("calendar access: \(ok)") }
    }

    struct Upcoming {
        let key: String
        /// One per meeting link the event has: the same meeting in macOS Calendar and a calendar link
        /// may name its links in another order, and any one in common is the same meeting.
        let keys: [String]
        let title: String
        let start: Date
        let service: String
        let link: MeetingLink

        init(title: String, start: Date, link: MeetingLink, others: [MeetingLink] = []) {
            // Calendar text comes from whoever sent the invite: shown only, and kept short.
            let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
            self.title = t.count > 80 ? String(t.prefix(80)) + "…" : t
            self.start = start
            self.link = link
            service = link.service
            let when = Int(start.timeIntervalSince1970)
            key = "\(when)|\(link.address)"
            keys = [key] + others.filter { $0 != link }.map { "\(when)|\($0.address)" }
        }
    }

    /// macOS Calendar's meetings with a link that start within `lead` from now, or started at most lateBy ago.
    private func upcoming(now: Date, lead: TimeInterval, ownerEmail: String) -> [Upcoming] {
        let calendars = selectedCalendars(ownerEmail)
        if calendars?.isEmpty == true { return [] }
        let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-Self.lateBy - 3600),
                                            end: now.addingTimeInterval(lead + 60), calendars: calendars)
        return store.events(matching: pred).compactMap { e in
            guard !e.isAllDay, e.status != .canceled, let start = e.startDate,
                  Self.isDue(start: start, now: now, lead: lead),
                  Self.wanted(organiser: e.organizer?.isCurrentUser == true,
                              status: e.attendees?.first(where: { $0.isCurrentUser })?.participantStatus) else { return nil }
            let links = MeetingLink.all(in: [e.url?.absoluteString, e.location, e.notes])
            guard let link = links.first else { return nil }
            return Upcoming(title: e.title ?? "", start: start, link: link, others: links)
        }
    }

    /// How many meetings in macOS Calendar from 7 days ago to 7 days ahead have a meeting link (on this queue).
    private func meetingsWithLink(now: Date, ownerEmail: String) -> Int {
        let calendars = selectedCalendars(ownerEmail)
        if calendars?.isEmpty == true { return 0 }
        let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-7 * 86400),
                                            end: now.addingTimeInterval(7 * 86400), calendars: calendars)
        return store.events(matching: pred).filter { e in
            !e.isAllDay && e.status != .canceled && MeetingLink.find(in: [e.url?.absoluteString, e.location, e.notes]) != nil
        }.count
    }

    /// The brief alone: count the Mac's meetings with a link when due, nothing else.
    private func countOnly(ownerEmail: String) {
        let reset = !hadAccess
        hadAccess = true
        guard Self.shouldCount(last: Self.macMeetingsWithLink, since: Date().timeIntervalSince(countedAt)) else { return }
        looking = true
        queue.async { [weak self] in
            guard let self else { return }
            if reset { self.store.reset() }
            let now = Date()
            let count = self.meetingsWithLink(now: now, ownerEmail: ownerEmail)
            let accounts = self.accountNames(ownerEmail: ownerEmail)
            DispatchQueue.main.async {
                self.looking = false
                self.countedAt = now
                Self.macMeetingsWithLink = count
                Self.macAccounts = accounts
            }
        }
    }

    private func forgetCount() {
        Self.macMeetingsWithLink = nil
        Self.macAccounts = nil
        countedAt = .distantPast
    }

    /// The Mac's CalDAV calendar accounts and their calendars' names, lower case (on this queue). A
    /// Google account in Internet Accounts is CalDAV; an Exchange account (or On My Mac, birthdays, a
    /// subscribed calendar) titled with the same address isn't the same Google calendar.
    private func accountNames(ownerEmail: String) -> Set<String> {
        Self.accountNames((selectedCalendars(ownerEmail) ?? store.calendars(for: .event)).flatMap { c -> [String] in
            // A calendar can be without a source (its account was just removed).
            guard let source = c.source, source.sourceType == .calDAV else { return [] }
            return [source.title, c.title]
        })
    }

    private func selectedCalendars(_ ownerEmail: String) -> [EKCalendar]? {
        let email = ownerEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Without an owner filter, preserve existing CLI users’ calendar selection.
        guard !email.isEmpty else { return ExternalAccess.approved() ? nil : [] }
        return store.calendars(for: .event).filter {
            Self.matchesCalendar(title: $0.title, source: $0.source?.title ?? "", ownerEmail: email)
        }
    }

    static func matchesCalendar(title: String, source: String, ownerEmail: String) -> Bool {
        let email = ownerEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !email.isEmpty else { return false }
        return [title, source].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == email }
    }

    static func accountNames(_ names: [String]) -> Set<String> {
        Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }

    /// Start and meeting address of each meeting with a link in macOS Calendar from `start` to `end`,
    /// as ConnectorCalendar.covered compares them; nil without calendar access. Blocking (EventKit):
    /// off the main thread.
    func macMeetingKeys(from start: Date, to end: Date, ownerEmail: String = "") -> Set<String>? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        return queue.sync { () -> Set<String> in
            let calendars = selectedCalendars(ownerEmail)
            if calendars?.isEmpty == true { return [] }
            let pred = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
            var keys = Set<String>()
            for e in store.events(matching: pred) {
                guard !e.isAllDay, e.status != .canceled, let s = e.startDate else { continue }
                keys.formUnion(Self.ids(start: s, texts: [e.url?.absoluteString, e.location, e.notes]))
            }
            return keys
        }
    }

    /// What says two calendars hold the same meeting: its start with the address of each meeting link
    /// in it (a meeting can carry several). The Join card, the brief and ConnectorCalendar.covered all
    /// go by these.
    static func ids(start: Date, texts: [String?]) -> Set<String> {
        Set(MeetingLink.all(in: texts).map { "\(Int(start.timeIntervalSince1970))|\($0.address)" })
    }

    /// Count again now: never counted, nothing found last time, or 10 minutes since.
    static func shouldCount(last: Int?, since: TimeInterval) -> Bool {
        (last ?? 0) == 0 || since >= feedEvery
    }

    /// The calendar links as the Join card last saw them (main thread): none set up or none readable,
    /// one still being read, or at least one read fine.
    enum Links { case none, reading, read }
    static func linksState(_ status: [String: (ok: Bool?, detail: String)] = feedStatus) -> Links {
        if status.values.contains(where: { $0.ok == true }) { return .read }
        if status.values.contains(where: { $0.ok == nil }) { return .reading }
        return .none
    }

    /// The Join card can't show anything: no meeting with a link in macOS Calendar this fortnight and
    /// no calendar link read (one still being read: not known yet). A Mac with only an empty iCloud
    /// calendar looked set up but never showed a card.
    static func nothingToShow(macMeetings: Int?, links: Links) -> Bool {
        macMeetings == 0 && links == .none
    }

    /// The Settings page's Calendars line when macOS Calendar has accounts (`accounts`): which ones it
    /// reads, and whether they hold any meetings with a link (`meetings`, nil when not counted yet).
    /// `connector`: Google Calendar is read through the connector, so the Join card and brief have it;
    /// `connectorMeetings`: how many meetings with a link that read holds. Fine only with at least one:
    /// a read with none may be the wrong Google account, or a day without meetings.
    static func calendarsLine(accounts: [String], meetings: Int?, links: Links, connector: Bool = false,
                              connectorMeetings: Int = 0) -> (ok: Bool?, detail: String) {
        let names = accounts.prefix(4).joined(separator: ", ") + (accounts.count > 4 ? " and \(accounts.count - 4) more" : "")
        if connector, nothingToShow(macMeetings: meetings, links: links) {
            let how = "about every 15 minutes near a meeting, less often otherwise, not while you're away"
            if connectorMeetings > 0 {
                return (true, "Reads Google Calendar through your connector, \(how). For meetings added at the last minute, "
                    + "add Google to the Mac's Calendar: System Settings → Internet Accounts")
            }
            return (nil, "No meeting with a link in the next 12 hours in Google Calendar, read through your connector (\(how)). "
                + "If that is wrong, add Google to the Mac's Calendar: System Settings → Internet Accounts")
        }
        if nothingToShow(macMeetings: meetings, links: links) {
            // What is wrong first (the line is cut short where it is narrow), then what to do about it.
            return (nil, "No meeting with a link in the last or next 7 days, so the Join card has nothing to show (reads \(names)). "
                + "If your meetings are in Google Calendar or Outlook, add that account: System Settings → Internet Accounts")
        }
        // Both in use: the Mac's Calendar has meetings, and Google Calendar is another calendar.
        let also = connector ? " Also reads Google Calendar through your connector." : ""
        return (true, "Reads \(names).\(also) More accounts (Google, Outlook): System Settings → Internet Accounts")
    }

    /// Whether a meeting gets a card, by the owner's answer to its invite: one the owner organises,
    /// or said yes or maybe to. Never an invite left unanswered (anyone can send one) or declined.
    /// `status` nil: the owner isn't on the invite's list (an event of their own with no guests, a
    /// shared calendar), so there is no answer to go by, and the card shows.
    static func wanted(organiser: Bool, status: EKParticipantStatus?) -> Bool {
        if organiser { return true }
        guard let status else { return true }
        // Only an invite never answered or declined is left out: some accounts say "unknown" for yes.
        return status != .pending && status != .declined
    }

    /// The same, from what the calendar links said. A link only says the owner's answer when the
    /// calendar is named by the owner's address (Google): then declined and unanswered invites get
    /// no card; otherwise the answer can't be known, and the card shows.
    static func due(_ occurrences: [ICS.Occurrence], now: Date, lead: TimeInterval) -> [Upcoming] {
        occurrences.compactMap { o in
            guard !o.declined, !o.unanswered, isDue(start: o.start, now: now, lead: lead) else { return nil }
            let links = MeetingLink.all(in: o.texts)
            guard let link = links.first else { return nil }
            return Upcoming(title: o.title, start: o.start, link: link, others: links)
        }
    }

    /// Who the meeting going on now is with, for the brief: the calendar event that overlaps now (from
    /// 15 minutes before its start to its end), one the owner may have this call in (mayBeTheCall: never
    /// declined; and, unless it carries the call's own link, never a stranger's unanswered invite).
    /// With the call's address (`meetingURL`), only an event with that link, the nearest when several have it.
    /// When the call's address isn't known (a native app), only an event whose link is on the same
    /// service as the call (`service`, such as "Zoom"), or that has no meeting link at all, can be the
    /// call, the one that started closest to now: never another meeting's event. Also the earlier meetings with the same guests (last 180
    /// days, newest first; left out with `history` false). Calendar access only as already given: never asks. Blocking (EventKit):
    /// call it off the main thread.
    /// Without it in macOS Calendar, the same from Google Calendar read through the connector (no history).
    /// An event with the call's link, or one on the call's service, from either calendar comes before
    /// an event with no link at all.
    func eventNow(meetingURL: String, service: String, history wantHistory: Bool = true,
                  ownerEmail: String = "", at now: Date = Date()) -> EventNow? {
        Self.pick(mac: macEventNow(meetingURL: meetingURL, service: service, history: wantHistory, ownerEmail: ownerEmail, at: now),
                  connector: ExternalAccess.approved() ? ConnectorCalendar.now(ConnectorCalendar.load(now: now, expectedAccount: ownerEmail), meetingURL: meetingURL, service: service, at: now) : nil)
    }

    /// The Mac's Calendar first, unless its event has no meeting link and the connector's has.
    static func pick(mac: EventNow?, connector: EventNow?) -> EventNow? {
        guard let mac else { return connector }
        if !mac.linked, let connector, connector.linked { return connector }
        return mac
    }

    private func macEventNow(meetingURL: String, service: String, history wantHistory: Bool,
                             ownerEmail: String, at now: Date) -> EventNow? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let mates = Self.teammateEmails()
        return queue.sync { () -> EventNow? in
            store.reset()   // access may have been given after this store was made: it would read nothing
            let calendars = selectedCalendars(ownerEmail)
            if calendars?.isEmpty == true { return nil }
            let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-12 * 3600),
                                                end: now.addingTimeInterval(15 * 60), calendars: calendars)
            let events = store.events(matching: pred).filter { e in
                guard !e.isAllDay, e.status != .canceled, let s = e.startDate, let end = e.endDate else { return false }
                return s.addingTimeInterval(-15 * 60) <= now && end > now
            }
            func link(_ e: EKEvent) -> MeetingLink? { MeetingLink.find(in: [e.url?.absoluteString, e.location, e.notes]) }
            // The same rule as for the connector's events (callEvent).
            let pick = Self.callEvent(events, meetingURL: meetingURL, service: service, at: now,
                                      start: { $0.startDate ?? now },
                                      texts: { [$0.url?.absoluteString, $0.location, $0.notes] },
                                      may: { e, byLink in
                                          Self.mayBeTheCall(organizer: e.organizer?.isCurrentUser == true, status: Self.ownStatus(e),
                                                            from: Self.organizerAddress(e), teammates: mates, byLink: byLink)
                                      },
                                      unanswered: { Self.isUnanswered(organizer: $0.organizer?.isCurrentUser == true, status: Self.ownStatus($0)) },
                                      withOthers: { e in Self.people(e).contains { ($0["me"] as? Bool) != true } })
            guard let e = pick else { return nil }
            let people = Self.people(e)
            let texts = [e.url?.absoluteString, e.location, e.notes]
            return EventNow(key: Self.key(e), end: e.endDate ?? now, title: e.title ?? "", attendees: people,
                            history: wantHistory ? history(with: people, before: e.startDate ?? now, ownerEmail: ownerEmail) : [],
                            linked: link(e) != nil, ids: Self.ids(start: e.startDate ?? now, texts: texts),
                            invite: Self.inviteText([e.notes]))
        }
    }

    /// Which of the events going on now (`events`) is the call: one rule for the Mac's Calendar and
    /// for Google Calendar read through the connector. Every meeting link of an event counts (an
    /// invite can carry Google's own Meet link and a Zoom link pasted in). The one that starts
    /// closest to now among:
    /// 1. with the call's address (`meetingURL`), the events that carry it (a Zoom meeting joined in
    ///    the browser is the same meeting as the invite's Zoom link: isSameMeeting): any answer but
    ///    no will do (`may` with byLink true);
    /// 2. else (no event carries it, or a native app's call has no address) the events with a link on
    ///    the call's service (`service`, such as "Zoom"), by the stricter rule (byLink false); never by
    ///    a link that provably names another meeting than the call's address (isOtherMeeting). One the
    ///    owner answered comes before one left unanswered (`unanswered`); and an unanswered one isn't the
    ///    call when another meeting with people (`withOthers`), not declined, starts at about the same
    ///    time: the owner may as well be in that one (a company event's link, and a small meeting
    ///    without one). No event is better than the wrong people;
    /// 3. else, only for a call with no address on a service meetings aren't sent links for (WhatsApp,
    ///    FaceTime, a phone, a manual recording), an event with no meeting link: such a call may be it.
    ///    Never for a Zoom, Teams or Meet call: a lunch with no link isn't that call.
    static func callEvent<E>(_ events: [E], meetingURL: String, service: String, at now: Date,
                             start: (E) -> Date, texts: (E) -> [String?], may: (E, Bool) -> Bool,
                             unanswered: (E) -> Bool, withOthers: (E) -> Bool) -> E? {
        let withLinks = events.map { (event: $0, links: MeetingLink.all(in: texts($0))) }
        if !meetingURL.isEmpty,
           let e = nearest(withLinks.filter { c in c.links.contains { l in l.isSameMeeting(as: meetingURL) } && may(c.event, true) },
                           to: now, start: start) {
            return e
        }
        let svc = service.lowercased()
        // A link on the service that provably names another meeting (another Meet room, another Zoom
        // number) doesn't count: the owner is in a different meeting from that event's.
        if !svc.isEmpty {
            func fits(_ c: (event: E, links: [MeetingLink])) -> Bool {
                c.links.contains { l in svc.contains(l.serviceWord) && !l.isOtherMeeting(than: meetingURL) } && may(c.event, false)
            }
            let fitting = withLinks.filter(fits)
            if let e = nearest(fitting.filter { !unanswered($0.event) }, to: now, start: start) { return e }
            if let e = nearest(fitting, to: now, start: start) {
                // `may` with byLink true: any answer but no.
                let rival = withLinks.contains { c in
                    !fits(c) && withOthers(c.event) && may(c.event, true) && abs(start(c.event).timeIntervalSince(start(e))) <= 15 * 60
                }
                return rival ? nil : e
            }
        }
        guard meetingURL.isEmpty, !MeetingLink.isLinkService(service) else { return nil }
        return nearest(withLinks.filter { c in c.links.isEmpty && may(c.event, false) }, to: now, start: start)
    }

    /// The one of `es` that starts closest to `now`.
    private static func nearest<E>(_ es: [(event: E, links: [MeetingLink])], to now: Date, start: (E) -> Date) -> E? {
        es.min { abs(start($0.event).timeIntervalSince(now)) < abs(start($1.event).timeIntervalSince(now)) }?.event
    }

    /// The same event in eventNow and soon: one occurrence of a repeating event is its own.
    static func key(_ e: EKEvent) -> String {
        "\(e.calendarItemIdentifier)|\(Int(e.startDate?.timeIntervalSince1970 ?? 0))"
    }

    /// macOS Calendar meetings with someone else on the invite that start within `ahead` from now or
    /// started at most 10 minutes ago, organised or accepted (or maybe) by you, or sent by a teammate
    /// and not answered yet, and not in `done`: for the brief written ahead. One with no meeting link
    /// (in person, a phone call) too: its brief is shown when it starts, recorded or not. `startedToo` false: only meetings that haven't started yet.
    /// Calendar access only as already given. Blocking (EventKit): call it off the main thread.
    /// And the same from Google Calendar read through the connector (only read when the Mac's Calendar
    /// doesn't have that calendar), without a meeting the Mac's Calendar has too.
    /// `done` holds the keys of the meetings that have a brief, and their `ids`: a meeting briefed from
    /// one calendar isn't briefed again from the other.
    /// `history` can be skipped for the Next call card.
    func soon(ahead: TimeInterval, skipping done: Set<String> = [], startedToo: Bool = true,
              ownerEmail: String = "", at now: Date = Date(), history wantHistory: Bool = true) -> [Soon] {
        let mac = macSoon(ahead: ahead, skipping: done, startedToo: startedToo, ownerEmail: ownerEmail, at: now, history: wantHistory)
        let more = ExternalAccess.approved() ? ConnectorCalendar.soon(ConnectorCalendar.load(now: now, expectedAccount: ownerEmail), ahead: ahead, skipping: done, startedToo: startedToo, at: now) : []
        return Self.merge(mac, more, skipping: done)
    }

    /// `mac` and those of `more` that aren't the same meeting (same start, a meeting link in common)
    /// as one in `mac`, without any whose start and link are in `done`.
    static func merge(_ mac: [Soon], _ more: [Soon], skipping done: Set<String> = []) -> [Soon] {
        let have = mac.reduce(into: Set<String>()) { $0.formUnion($1.ids) }
        return (mac + more.filter { $0.ids.isDisjoint(with: have) }).filter { $0.ids.isDisjoint(with: done) }.sorted { $0.end < $1.end }
    }

    private func macSoon(ahead: TimeInterval, skipping done: Set<String>, startedToo: Bool,
                         ownerEmail: String, at now: Date, history wantHistory: Bool) -> [Soon] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        let mates = Self.teammateEmails()
        return queue.sync { () -> [Soon] in
            if !soonReset { store.reset(); soonReset = true }   // made before access was given: it would read nothing
            let calendars = selectedCalendars(ownerEmail)
            if calendars?.isEmpty == true { return [] }
            let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-10 * 60),
                                                end: now.addingTimeInterval(ahead), calendars: calendars)
            return store.events(matching: pred).compactMap { e -> Soon? in
                guard !e.isAllDay, e.status != .canceled, let s = e.startDate, let end = e.endDate,
                      s <= now.addingTimeInterval(ahead), s >= now.addingTimeInterval(startedToo ? -10 * 60 : 0), end > now,
                      !done.contains(Self.key(e)) else { return nil }
                // Only a meeting you organise or said yes or maybe to: never an unanswered invite
                // (anyone can send one), unless a teammate sent it.
                guard Self.mayBrief(organizer: e.organizer?.isCurrentUser == true, status: Self.ownStatus(e),
                                    from: Self.organizerAddress(e), teammates: mates) else { return nil }
                let link = MeetingLink.find(in: [e.url?.absoluteString, e.location, e.notes])
                let people = Self.people(e)
                guard people.contains(where: { ($0["me"] as? Bool) != true }) else { return nil }
                return Soon(key: Self.key(e), end: end,
                            input: ["title": "", "meetingURL": link?.url.absoluteString ?? "", "callDir": "",
                                    "event": String((e.title ?? "").prefix(200)), "attendees": people,
                                    "history": wantHistory ? history(with: people, before: s, ownerEmail: ownerEmail) : [], "invite": Self.inviteText([e.notes])],
                            ids: Self.ids(start: s, texts: [e.url?.absoluteString, e.location, e.notes]),
                            start: s, linked: link != nil)
            }.sorted { $0.end < $1.end }
        }
    }

    struct Soon {
        let key: String
        let end: Date
        /// brief.py's input, as startBrief would write it for this event.
        let input: [String: Any]
        /// Its start with each of its meeting links' addresses (`ids(start:texts:)`).
        var ids: Set<String> = []
        var start: Date? = nil
        /// It has a meeting link. One without (in person, a phone call) has its brief shown when it
        /// starts, even if it isn't recorded.
        var linked = true
    }

    /// Whether a meeting may have a brief written ahead: you organise it or said yes or maybe, or it
    /// is still unanswered and a teammate (the `teammates` setting) sent it.
    static func mayBrief(organizer: Bool, status: EKParticipantStatus?, from: String, teammates: Set<String>) -> Bool {
        if organizer || status == .accepted || status == .tentative { return true }
        return (status == .pending || status == .unknown) && !from.isEmpty && teammates.contains(from.lowercased())
    }

    /// Whether an event may be the call going on now, whose guests become the call's `invitees` (the
    /// pipeline trusts them for web searches and follow-up recipients). Never one declined.
    /// `byLink`: the event carries the call's own meeting link, which a stranger can't know, so any
    /// answer but no will do (some accounts say "unknown" for yes, as in `wanted`).
    /// Otherwise (matched only by service, or no link at all): by mayBrief's rule, or the owner isn't
    /// on the invite's list (`status` nil); never an invite left unanswered that no teammate sent
    /// (anyone can send one).
    static func mayBeTheCall(organizer: Bool, status: EKParticipantStatus?, from: String, teammates: Set<String>,
                             byLink: Bool = false) -> Bool {
        if byLink { return status != .declined }
        return status == nil || mayBrief(organizer: organizer, status: status, from: from, teammates: teammates)
    }

    /// An invite the owner was sent and hasn't answered.
    static func isUnanswered(organizer: Bool, status: EKParticipantStatus?) -> Bool {
        !organizer && (status == .pending || status == .unknown)
    }

    /// The owner's own answer to an event's invite; nil when the owner isn't on its list.
    static func ownStatus(_ e: EKEvent) -> EKParticipantStatus? {
        e.attendees?.first(where: { $0.isCurrentUser })?.participantStatus
    }

    /// The organiser's address, lowercased, "" when not known. Read through KVC, as in `people`.
    static func organizerAddress(_ e: EKEvent) -> String {
        let from = (((e.organizer as NSObject?)?.value(forKey: "URL") as? URL)?.absoluteString ?? "")
            .replacingOccurrences(of: "mailto:", with: "", options: [.caseInsensitive, .anchored]).lowercased()
        return from.removingPercentEncoding ?? from
    }

    /// The teammates' addresses from the `teammates` setting (names are left out: an invite's sender
    /// is known by address).
    static func teammateEmails(_ file: URL = Config.fileURL) -> Set<String> {
        guard let d = try? Data(contentsOf: file), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let list = j["teammates"] as? [Any] else { return [] }
        return Set(list.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { $0.contains("@") && !$0.contains(where: \.isWhitespace) })
    }

    struct EventNow {
        let key: String
        let end: Date
        let title: String
        let attendees: [[String: Any]]
        let history: [[String: Any]]
        /// It has a meeting link (the call's own, or one on the call's service).
        var linked = false
        var ids: Set<String> = []
        /// The invite's description (whoever sent it wrote it): data for the brief.
        var invite = ""
    }

    /// An invite's description for the brief, clipped: whoever sent the invite wrote it.
    static func inviteText(_ texts: [String?]) -> String {
        let t = texts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !($0.lowercased().hasPrefix("http") && !$0.contains(where: \.isWhitespace)) }
        return String(t.joined(separator: "\n").prefix(1500))
    }

    /// Earlier meetings (last 180 days) with any of these guests: title, date and which of them.
    private func history(with people: [[String: Any]], before: Date, ownerEmail: String) -> [[String: Any]] {
        let guests = Set(people.filter { ($0["me"] as? Bool) != true }.compactMap { ($0["email"] as? String)?.lowercased() }.filter { !$0.isEmpty })
        guard !guests.isEmpty else { return [] }
        let calendars = selectedCalendars(ownerEmail)
        if calendars?.isEmpty == true { return [] }
        let pred = store.predicateForEvents(withStart: before.addingTimeInterval(-180 * 86400), end: before.addingTimeInterval(-60), calendars: calendars)
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")
        var out: [[String: Any]] = []
        for e in store.events(matching: pred).sorted(by: { ($0.startDate ?? .distantPast) > ($1.startDate ?? .distantPast) }) where !e.isAllDay && e.status != .canceled {
            let with = Self.people(e).compactMap { ($0["email"] as? String)?.lowercased() }.filter { guests.contains($0) }
            guard !with.isEmpty, let start = e.startDate else { continue }
            out.append(["title": String((e.title ?? "").prefix(100)), "date": day.string(from: start), "with": with])
            if out.count >= 40 { break }
        }
        return out
    }

    /// The invite's people: name, email (from the mailto: address) and whether it is the owner.
    static func people(_ e: EKEvent) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var seen = Set<String>()
        for p in (e.attendees ?? []) + [e.organizer].compactMap({ $0 }) {
            guard p.participantType != .room, p.participantType != .resource else { continue }
            // Read through KVC: EventKit can hand back no address for an attendee, although the
            // property says it never does, and reading it directly would then crash the app.
            let url = (p as NSObject).value(forKey: "URL") as? URL
            let mail = url?.scheme?.lowercased() == "mailto"
                ? (url.map { String($0.absoluteString.dropFirst("mailto:".count)) }?.removingPercentEncoding ?? "") : ""
            let name = (p.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = mail.isEmpty ? name.lowercased() : mail.lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            out.append(["name": String(name.prefix(80)), "email": String(mail.prefix(120)), "me": p.isCurrentUser])
            if out.count >= 20 { break }
        }
        return out
    }

    /// The invite's people as meta.json keeps them ("invitees", read by the pipeline): name and
    /// lowercased email, without the owner and without anyone whose address isn't known.
    static func invitees(_ people: [[String: Any]]) -> [[String: String]] {
        people.compactMap { p -> [String: String]? in
            guard (p["me"] as? Bool) != true,
                  let email = (p["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  email.contains("@") else { return nil }
            return ["name": p["name"] as? String ?? "", "email": email]
        }
    }

    /// Due from `lead` before the start until lateBy after it.
    static func isDue(start: Date, now: Date, lead: TimeInterval) -> Bool {
        let until = start.timeIntervalSince(now)
        return until <= lead && until >= -lateBy
    }

    // MARK: calendar links

    /// Read each link again every 10 minutes (2 after a failure); forget links taken out of the settings.
    private func readFeeds(_ links: [String]) {
        let wanted = Set(links.filter { CalendarLink.url($0) != nil })
        for k in feeds.keys where !wanted.contains(k) { feeds[k] = nil }
        Self.feedStatus = Self.feedStatus.filter { s in wanted.contains { CalendarLink.label($0) == s.key } }
        for link in links where CalendarLink.url(link) == nil {
            Self.feedStatus[CalendarLink.label(link)] = (false, "not an https or webcal address")
        }
        let now = Date()
        for link in wanted {
            var f = feeds[link] ?? Feed()
            guard !f.reading, now.timeIntervalSince(f.readAt ?? .distantPast) >= Self.feedEvery,
                  now.timeIntervalSince(f.tried) >= Self.feedRetry, let url = CalendarLink.url(link) else { continue }
            f.reading = true
            f.tried = now
            feeds[link] = f
            if Self.feedStatus[CalendarLink.label(link)] == nil { Self.feedStatus[CalendarLink.label(link)] = (nil, "reading…") }
            fetch(url) { [weak self] result in
                guard let self, var f = self.feeds[link] else { return }   // taken out meanwhile
                f.reading = false
                let label = CalendarLink.label(link)
                switch result {
                case .success(let occ):
                    f.occurrences = occ
                    f.readAt = Date()
                    let withLink = occ.filter { MeetingLink.find(in: $0.texts) != nil }.count
                    Self.feedStatus[label] = (true, "read: \(withLink) meeting\(withLink == 1 ? "" : "s") with a link in the next day")
                case .failure(let why):
                    // Keep what the last read said: it covers the next day.
                    Self.feedStatus[label] = (false, why.text)
                    Log.write("join card: couldn't read calendar link \(label): \(why.text)")
                }
                self.feeds[link] = f
            }
        }
    }

    struct FeedError: Error { let text: String }

    /// GET the link (no cookies, https only, also when redirected) and work out the next day's meetings.
    private func fetch(_ url: URL, done: @escaping (Result<[ICS.Occurrence], FeedError>) -> Void) {
        guard ExternalAccess.approved() else {
            done(.failure(FeedError(text: "external calendar access is off")))
            return
        }
        let conf = URLSessionConfiguration.ephemeral
        let id = UUID()
        conf.timeoutIntervalForRequest = 30
        conf.timeoutIntervalForResource = 60
        let loader = FeedLoader { data, response, error, tooBig in
            let result: Result<[ICS.Occurrence], FeedError>
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if tooBig {
                result = .failure(FeedError(text: "the calendar is too big to read (over \(FeedLoader.cap / 1_000_000) MB)"))
            } else if let error {
                result = .failure(FeedError(text: "couldn't reach it (\((error as NSError).localizedDescription))"))
            } else if status != 200 {
                result = .failure(FeedError(text: status == 401 || status == 403 || status == 404
                    ? "the calendar refused it (HTTP \(status)): the link may have been reset or turned off"
                    : "the calendar answered HTTP \(status)"))
            } else if let text = ICS.text(data), text.contains("BEGIN:VCALENDAR") {
                let now = Date()
                result = .success(ICS.occurrences(text, from: now.addingTimeInterval(-3600), to: now.addingTimeInterval(26 * 3600)))
            } else {
                result = .failure(FeedError(text: "that isn't a calendar: use the iCal (ICS) address"))
            }
            DispatchQueue.main.async {
                self.feedTasks[id] = nil
                done(result)
            }
        }
        let session = URLSession(configuration: conf, delegate: loader, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.setValue("text/calendar", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: req)
        guard ExternalAccess.approved() else {
            session.invalidateAndCancel()
            done(.failure(FeedError(text: "external calendar access is off")))
            return
        }
        feedTasks[id] = task
        task.resume()
    }

    /// Reads one answer: https only (also when redirected), and given up as soon as it is bigger
    /// than `cap`, by what the server says it sends or by what has come so far. The session calls
    /// it on its own queue, one call at a time.
    private final class FeedLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        static let cap = 30_000_000
        private var data = Data()
        private var tooBig = false
        private let done: (Data, URLResponse?, Error?, Bool) -> Void

        /// `done`: what came, the answer's head, an error, and whether it was given up as too big.
        init(done: @escaping (Data, URLResponse?, Error?, Bool) -> Void) { self.done = done }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(ExternalAccess.approved() && request.url?.scheme?.lowercased() == "https" ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if response.expectedContentLength > Int64(Self.cap) {
                tooBig = true
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !tooBig else { return }
            self.data.append(data)
            if self.data.count > Self.cap {
                tooBig = true
                self.data = Data()
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            session.finishTasksAndInvalidate()
            done(data, task.response, error, tooBig)
        }
    }
}

/// A meeting address found in an invite's URL, location or notes. Invites are written by whoever
/// sent them, so only https links on the known meeting services' own hosts are taken: never another
/// scheme or site.
struct MeetingLink: Equatable {
    let url: URL
    let service: String

    /// The part of the address that names the meeting (the Meet code, the Zoom number).
    var code: String {
        let parts = url.path.split(separator: "/")
        return parts.last.map(String.init) ?? url.absoluteString
    }

    /// Whether `address` (the meeting the browser is in while it is recorded) is this meeting: the
    /// same host and path, without the query.
    func isSame(as address: String) -> Bool {
        guard let o = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), let h = o.host?.lowercased() else { return false }
        func norm(_ p: String) -> String { p.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        return h == url.host?.lowercased() && norm(o.path) == norm(url.path) && !norm(url.path).isEmpty
    }

    /// The same meeting as `address`: the same link (isSame), or, on Zoom, the same meeting number
    /// (the browser's web client is at …/wc/<number>/join or …/wc/join/<number>, the invite at …/j/<number>).
    func isSameMeeting(as address: String) -> Bool {
        if isSame(as: address) { return true }
        guard let o = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), let h = o.host?.lowercased(),
              let mine = url.host?.lowercased(), Self.isZoom(h), Self.isZoom(mine),
              let a = Self.zoomNumber(o.path), let b = Self.zoomNumber(url.path) else { return false }
        return a == b
    }

    /// Provably not the meeting at `address`: both name it the same way and the names differ (two Meet
    /// room codes, or two Zoom meeting numbers). False when they can't be compared (Teams in a browser,
    /// a Meet /lookup/ nickname, a Zoom /my/ personal link): that address may still be this meeting.
    func isOtherMeeting(than address: String) -> Bool {
        guard let o = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), let h = o.host?.lowercased(),
              let mine = url.host?.lowercased() else { return false }
        if h == "meet.google.com", mine == "meet.google.com" {
            func room(_ p: String) -> String? {
                let r = p.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return r.range(of: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#, options: .regularExpression) != nil ? r : nil
            }
            guard let a = room(o.path), let b = room(url.path) else { return false }
            return a != b
        }
        guard Self.isZoom(h), Self.isZoom(mine), let a = Self.zoomNumber(o.path), let b = Self.zoomNumber(url.path) else { return false }
        return a != b
    }

    /// The meeting number in a Zoom path: /j/<n>, /w/<n>, /s/<n>, /wc/<n>/…, /wc/join/<n>.
    static func zoomNumber(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        var n: String?
        if ["j", "w", "s"].contains(parts[0]) { n = parts[1] }
        else if parts[0] == "wc" { n = parts[1] == "join" ? (parts.count > 2 ? parts[2] : nil) : parts[1] }
        guard let n, n.count >= 9, n.count <= 13, n.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return n
    }

    /// The service's last word, lowercased ("meet", "zoom", "teams"): what a call's service name
    /// ("Google Meet", "Zoom (web)") is matched by.
    var serviceWord: String { service.lowercased().split(separator: " ").last.map(String.init) ?? "-" }

    /// The services meeting links are found for (parse).
    static let services = ["Google Meet", "Zoom", "Teams", "Webex", "Whereby"]

    /// A call on one of those services ("Zoom", "Teams (web)"): its meetings are sent with a link.
    static func isLinkService(_ service: String) -> Bool {
        let s = service.lowercased()
        return !s.isEmpty && services.contains { s.contains($0.lowercased().split(separator: " ").last.map(String.init) ?? "-") }
    }

    private static let candidate = try! NSRegularExpression(pattern: #"https://[^\s<>"'()\[\]{}]+"#, options: [.caseInsensitive])

    /// The first meeting link in these texts, in order.
    static func find(in texts: [String?]) -> MeetingLink? { all(in: texts, first: true).first }

    /// Every meeting link in these texts, in order, each once.
    static func all(in texts: [String?], first: Bool = false) -> [MeetingLink] {
        var out: [MeetingLink] = []
        for raw in texts.compactMap({ $0 }) {
            // Invite notes are often HTML: "&amp;pwd=" is "&pwd=".
            var text = raw
            for (e, c) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
                text = text.replacingOccurrences(of: e, with: c)
            }
            let ns = text as NSString
            for m in candidate.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                var s = ns.substring(with: m.range)
                while let last = s.last, ".,;:!?*".contains(last) { s.removeLast() }
                if let l = parse(s), !out.contains(l) {
                    out.append(l)
                    if first { return out }
                }
            }
        }
        return out
    }

    /// host + path: the meeting, whatever the query says.
    var address: String { (url.host?.lowercased() ?? "") + url.path.lowercased() }

    /// Whereby's own pages, which look like room addresses.
    private static let wherebyPages: Set<String> = ["information", "pricing", "login", "signup", "user", "org", "blog", "about",
                                                    "contact", "terms", "privacy", "download", "help", "embed", "developers"]

    /// The host of an https address, when it is a plain one: letters, digits, dots and hyphens
    /// only, as written in the address itself (so no user name, no port, nothing percent-encoded
    /// or in another script that could read as a known host), and the same host URL reads.
    static func plainHost(_ s: String) -> String? {
        guard s.count > 8, s.prefix(8).lowercased() == "https://" else { return nil }
        let host = String(s.dropFirst(8).prefix { !"/?#".contains($0) }).lowercased()
        guard host.range(of: "^[a-z0-9.-]+$", options: .regularExpression) != nil,
              !host.hasPrefix("."), !host.hasPrefix("-"),
              let u = URL(string: s), u.host?.lowercased() == host else { return nil }
        return host
    }

    static func isZoom(_ host: String) -> Bool {
        ["zoom.us", "zoomgov.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// A meeting link on one of the services, by its path as written (still percent-encoded, as the
    /// browser reads it), matched whole: only the shapes meetings use, so Join never opens another page
    /// on the service's site (a sign-in or consent page).
    static func parse(_ s: String) -> MeetingLink? {
        guard let u = URL(string: s), u.scheme?.lowercased() == "https", u.user == nil, u.password == nil,
              u.port == nil, let host = plainHost(s),
              let path = URLComponents(url: u, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              plainPath(path) else { return nil }
        func under(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        func shaped(_ pattern: String) -> Bool { path.range(of: pattern, options: .regularExpression) != nil }
        if host == "meet.google.com", shaped(#"^/[a-z]{3}-[a-z]{4}-[a-z]{3}$"#) {
            return MeetingLink(url: u, service: "Google Meet")
        }
        if isZoom(host), shaped(#"^/(j|w|s)/\d+/?$"#) || shaped(#"^/my/[\w.-]+/?$"#)
            || shaped(#"^/wc/(join/)?\d+(/join|/start)?/?$"#) {
            return MeetingLink(url: u, service: "Zoom")
        }
        if host == "teams.microsoft.com" || host == "teams.live.com",
           shaped(#"^/l/meetup-join/[^/]+/[^/]+/?$"#) || shaped(#"^/meet/[\w-]+/?$"#) {
            return MeetingLink(url: u, service: "Teams")
        }
        if under("webex.com"), shaped(#"^/(meet|join)/[\w.-]+/?$"#) || shaped(#"^/[\w.-]+/j\.php$"#)
            || shaped(#"^/wbxmjs/joinservice/[\w./-]+$"#) {
            return MeetingLink(url: u, service: "Webex")
        }
        if under("whereby.com"), shaped(#"^/[\w-]+/?$"#),
           !wherebyPages.contains(path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))) {
            return MeetingLink(url: u, service: "Whereby")
        }
        return nil
    }

    /// A path with no `.` or `..` segment (written plainly or percent-encoded: the browser removes
    /// both, and the link would lead elsewhere), no empty segment but a closing slash, and no
    /// backslash or encoded slash.
    static func plainPath(_ path: String) -> Bool {
        let p = path.lowercased()
        guard p.hasPrefix("/"), !p.contains("\\"), !p.contains("%5c"), !p.contains("%2f") else { return false }
        let segments = p.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        for (i, seg) in segments.enumerated() {
            let plain = seg.replacingOccurrences(of: "%2e", with: ".")
            if plain == "." || plain == ".." { return false }
            if seg.isEmpty && i != segments.count - 1 { return false }
        }
        return true
    }

    /// What Join opens: Zoom's own app when it is installed (straight into the meeting, without the
    /// browser's "open Zoom?" page), otherwise the link itself in the default browser.
    var opening: URL {
        if service == "Zoom", let app = zoomApp, NSWorkspace.shared.urlForApplication(toOpen: app) != nil { return app }
        return url
    }

    /// zoommtg://<host>/join?action=join&confno=<number>&pwd=<passcode>, for a /j/<number> link.
    /// Only with a host that is checked again here as a plain Zoom host: it goes into another address.
    var zoomApp: URL? {
        let parts = url.path.split(separator: "/")
        guard parts.count == 2, parts[0] == "j", !parts[1].isEmpty, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let host = Self.plainHost(url.absoluteString), Self.isZoom(host) else { return nil }
        var c = URLComponents()
        c.scheme = "zoommtg"
        c.host = host
        c.path = "/join"
        var q = [URLQueryItem(name: "action", value: "join"), URLQueryItem(name: "confno", value: String(parts[1]))]
        if let pwd = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "pwd" })?.value {
            q.append(URLQueryItem(name: "pwd", value: pwd))
        }
        c.queryItems = q
        return c.url
    }
}

extension AppController {
    /// Once in the 2-second loop: a join card for a meeting about to start.
    func checkUpcomingMeetings() {
        var recordingURL = "", recording = false
        if case .recording = state { recordingURL = currentMeetingURL; recording = true }
        meetingJoin.tick(config, recordingURL: recordingURL, recording: recording) { [weak self] m in self?.showJoin(m) }
        // Seconds since the owner last touched the keyboard or pointer: nothing is read while they are away.
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        let join = meetingJoin
        let ownerEmail = config.calendarOwnerEmail
        join.connector.refresh(config, macMeetings: MeetingJoin.macMeetingsWithLink, macAccounts: MeetingJoin.macAccounts,
                               claude: Self.claudePath(), mayStart: join.mayAsk,
                               away: ConnectorCalendar.away(idle: idle, recording: recording)) { events, now in
            // Whether the read's meetings are all in the Mac's Calendar: then it isn't read again for
            // a day. Without access to the Mac's Calendar it can't be told.
            guard let keys = join.macMeetingKeys(from: now.addingTimeInterval(-3600),
                                                  to: now.addingTimeInterval(13 * 3600), ownerEmail: ownerEmail) else { return nil }
            return ConnectorCalendar.covered(events, macKeys: keys, now: now)
        }
        prepareBriefs()
        refreshNextCall()
    }

    func showJoin(_ m: MeetingJoin.Upcoming) {
        let secs = config.joinPopupSeconds
        guard secs > 0 else { return }
        // The card stays a few minutes: the start time, not "in 1 min", so it never goes stale.
        let tf = DateFormatter(); tf.timeStyle = .short; tf.dateStyle = .none
        let started = m.start <= Date()
        let link = m.link, ids = Set(m.keys)
        var c = CardContent(kind: .join)
        c.eyebrow = started ? "Meeting started" : "Meeting starting"
        c.title = m.title.isEmpty ? "\(m.service) meeting" : String(m.title.prefix(200))
        c.subtitle = "\(m.service) · \(started ? "started" : "starts") at \(tf.string(from: m.start))"
        c.actions = [CardAction(title: "Join \(m.service)") { [weak self] in
            Log.write("join card: joining \(link.service) meeting")
            _ = NSWorkspace.shared.open(link.opening)
            // Its brief now, when it is written: the call's sound may not start for a while.
            self?.showBriefAtJoin(ids: ids)
        }]
        PopupPanel.show(c, countdown: secs)
        // No sound in the middle of a call being recorded: it would end up in the recording.
        if case .idle = state { NSSound(named: "Tink")?.play() }
    }
}
