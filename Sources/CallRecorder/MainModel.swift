import AppKit
import Combine
import AVFoundation
import EventKit
import SwiftUI
import UserNotifications

@MainActor
final class MainModel: ObservableObject {
    enum Page: Hashable { case home, calls, settings }
    struct Suggestion: Hashable { let title: String; let url: String }
    struct Check: Identifiable, Equatable {
        let id: String
        var title: String
        var ok: Bool?
        var detail: String
        var fix: String
        var suggest: [Suggestion] = []
        /// A note about something the owner may leave as it is (no Notion): not "couldn't be checked".
        var optional = false
    }
    /// What refresh() reads off the main thread.
    private struct Snapshot {
        var calls: [CallItem]
        var version: String
        var canUpdate: Bool
        var setup: SetupState
        var suggestions: [TypeSuggestion]
        var followUpOpenIn: String
        /// How the owner writes email (pipeline/email_style.py: Support/email-style.json), and whether they wrote it.
        var emailStyle: String
        var emailStyleMailbox: String
        var emailStylePeople: Int
        var emailStyleOn: Bool
        var emailStyleLast: String
        var emailStyleCanLearn: Bool
        var ownStyle: String
        var webLookup: Bool
        var briefLinkedIn: Bool
        var briefNoLink: Bool
        var hideBriefDetails: Bool
        var recordingBadge: Bool
        var recordAskedCallsFromStart: Bool
        /// Names and words for transcription (transcriptionHints, vocabulary), and whether the notes
        /// use earlier calls (rememberEarlierCalls): switches in Settings.
        var transcriptionHints: Bool
        var vocabulary: [String]
        var rememberEarlierCalls: Bool
        /// The brief seen before a call goes on its filed page (briefInNotes): a switch in Settings.
        var briefInNotes: Bool
        /// The talk before the guest joined is left out (trimBeforeGuest): a switch in Settings.
        var trimBeforeGuest: Bool
        /// Key screenshots (slides, demos, charts) kept with the notes (keyFrames): a switch in Settings.
        var keyFrames: Bool
        /// New versions install by themselves (autoUpdate, default on): a switch in Settings → AI and updates.
        var autoUpdate: Bool
        /// The settings file's date and size: the "Call types" card is read again when they change.
        var configStamp: String
        var notes: [WhatsNewEntry]
        var unseenNotes: Set<String>
        /// When the read began: a snapshot from before a change says nothing about what came of it.
        var began = Date()
    }

    @Published var page: Page = .home
    /// The part of Settings shown (Before a call, After a call, Recording, AI and updates).
    @Published var settingsSection: SettingsSection = .before
    @Published var firstRun = false
    /// "What's new", shown over the window (once after an update, and from Settings).
    @Published var whatsNewOpen = false
    /// Suggest a feature (Suggest.swift), over the window.
    @Published var suggestOpen = false
    /// What the sheet opens on: an idea, or a bug.
    var suggestKind = SuggestKind.idea
    @Published var now = WelcomeWindow.Now()
    /// The next meeting with someone else on it, for Home's "Next call" card.
    @Published var nextCall: NextCall?
    @Published var calls: [CallItem] = []
    @Published var folder = URL(fileURLWithPath: NSHomeDirectory())
    @Published var keys: [String: Shortcut?] = [:]
    @Published var checks: [Check] = []
    @Published var checkNote = ""
    @Published var checking = false
    /// The last full check ran to its end (doctor.py said it was done): "Everything works" only then.
    @Published var checkComplete = false
    @Published var saving = false
    @Published var typeNote = ""
    @Published var autoApps: [String] = []
    /// What gets recorded, one row per call app and browser meetings, with its mode: "record", "ask"
    /// or "off" (`appModes`, Settings → Recording).
    struct RecordApp: Hashable { let name: String; let mode: String }
    @Published var recordApps: [RecordApp] = []
    private var recordAppsSetAt = Date.distantPast
    @Published var version = ""
    @Published var canUpdate = false
    /// Read from the settings file, not the app's copy: a setup in Terminal changes the file.
    @Published var setup = SetupState()
    /// New call types Claude suggests from recent calls (Add / Dismiss on the Settings page).
    @Published var suggestions: [TypeSuggestion] = []
    /// Where follow-up drafts open (followUpOpenIn), read from the settings file like `setup`.
    @Published var followUpOpenIn = "auto"
    @Published var followUpNote = ""
    /// How the owner writes email, learned from their sent mail or written by them (Settings → Follow-up).
    /// What was learned from the sent mail (email_style.py), the mailbox it came from, how many
    /// people's addresses are kept with it, and the last learning's result line.
    @Published var emailStyle = ""
    @Published var emailStyleMailbox = ""
    @Published var emailStylePeople = 0
    @Published var emailStyleLast = ""
    /// Learning can run: Email history (briefEmail) on.
    @Published var emailStyleCanLearn = false
    /// The owner's own words for their follow-ups (followUpStyle): they win over what was learned.
    @Published var ownStyle = ""
    private var ownStyleSetAt = Date.distantPast
    /// followUpLearnStyle: learning it from sent mail (and using it) is on.
    @Published var emailStyleOn = true
    @Published var emailStyleNote = ""
    @Published private(set) var savingStyle = false
    private var emailStyleOnSetAt = Date.distantPast
    /// The call types and where each goes (`calltypes.py show`), for the Settings page's "Call types" card.
    @Published var callTypes: CallTypesInfo?
    /// Changes whenever the settings file does (its time and size): views that read it again.
    @Published private(set) var configStamp = ""
    /// Changing a recent call's type: the card that says what it will do (refile.py plan), and the
    /// calls being changed now.
    @Published var refileAsk: RefileAsk?
    @Published var refiling: Set<URL> = []
    /// Calls the All calls page shows beyond Home's newest: watched for a change being made from
    /// elsewhere (refilingElsewhere), as Home's are. Not published: the page sets it.
    var watchedCalls: Set<URL> = []
    /// Sent after each refresh has read the recordings folder: the All calls page reads its rows again.
    let refreshed = PassthroughSubject<Void, Never>()
    /// Calls being changed now from somewhere else (the Ready card's Make private, a notice).
    @Published var refilingElsewhere: Set<URL> = []
    @Published var refileNote: [URL: String] = [:]
    /// For each note: when it was set, and the call's type and state as first read after that.
    /// The note goes once either changes (filed again, changed again): it is no longer about this.
    private var refileNoteMark: [URL: (at: Date, was: String?)] = [:]
    @Published var callTypeNote = ""
    /// The card's "Add a call type" row; cleared once the type is added.
    @Published var newTypeName = ""
    @Published var newTypeDescription = ""
    private var typesLoading = false
    private var typesAgain = false
    private var typesStamp = ""
    /// The "What's new" notes (WhatsNew.swift), the ones not shown yet, and the ones marked New on the page now.
    @Published var notes: [WhatsNewEntry] = []
    @Published var unseenNotes: Set<String> = []
    @Published var highlightedNotes: Set<String> = []
    /// Marked shown here: a refresh that read the list just before doesn't bring them back.
    private var notesShown: Set<String> = []
    /// The join card before calendar meetings (`joinPopup`), and how long it stays.
    @Published var joinPopup = true
    @Published var joinPopupSeconds = Config().joinPopupSeconds
    /// Calendar links (secret iCal addresses) the Join card reads, and the paste box's message.
    @Published var calendarLinks: [String] = []
    /// The ways the meetings can be read and how each stands (CalendarCard).
    @Published var calendarSetup = CalendarSetup()
    @Published var linkStatus: [String: String] = [:]
    @Published var linkNote = ""
    /// Why a switch in Settings didn't take, by its row ("join-card", "brief", "web-lookup").
    @Published var switchNote: [String: String] = [:]
    static let couldNotSave = "Couldn't save it: the settings file has an error."
    private var linksSetAt = Date.distantPast
    /// When the switch was last changed here: the app's copy of the settings catches up a moment later.
    private var joinPopupSetAt = Date.distantPast
    /// The brief card when a call starts (`brief`; a `briefSeconds` of 0 also turns it off).
    @Published var brief = true
    @Published var briefSeconds = Config().briefSeconds
    private var briefSetAt = Date.distantPast
    /// Web lookup of guests (`webLookup`): read from the settings file, like `setup`.
    @Published var webLookup = true
    private var webLookupSetAt = Date.distantPast
    /// The brief's LinkedIn profile read (`briefLinkedIn`), the same way.
    @Published var briefLinkedIn = false
    private var briefLinkedInSetAt = Date.distantPast
    /// Briefs for meetings with no video link (`briefNoLink`), the same way.
    @Published var briefNoLink = false
    private var briefNoLinkSetAt = Date.distantPast
    /// Automatic brief cards say only that the brief is ready until Show details (`hideBriefDetails`).
    @Published var hideBriefDetails = false
    private var hideBriefDetailsSetAt = Date.distantPast
    /// The corner REC badge while recording (`recordingBadge`): its switch is in Settings → Recording.
    @Published var recordingBadge = true
    private var recordingBadgeSetAt = Date.distantPast
    /// A call asked about first is held in memory until the answer (`recordAskedCallsFromStart`): Settings → Recording.
    @Published var recordAskedCallsFromStart = false
    private var recordAskedCallsFromStartSetAt = Date.distantPast
    /// Transcription is given the call's people's names and the owner's own words (vocabulary).
    @Published var transcriptionHints = true
    private var transcriptionHintsSetAt = Date.distantPast
    @Published var vocabulary: [String] = []
    private var vocabularySetAt = Date.distantPast
    /// The notes and coaching use what earlier calls with the same people said.
    @Published var rememberEarlierCalls = true
    private var rememberEarlierCallsSetAt = Date.distantPast
    /// The brief seen before a call goes on its filed page (`briefInNotes`): Settings → After a call.
    @Published var briefInNotes = true
    private var briefInNotesSetAt = Date.distantPast
    /// The talk before the guest joined is left out of the transcript and notes (`trimBeforeGuest`):
    /// Settings → After a call.
    @Published var trimBeforeGuest = true
    private var trimBeforeGuestSetAt = Date.distantPast
    /// Key screenshots with the notes (`keyFrames`): Settings → Recording.
    @Published var keyFrames = true
    private var keyFramesSetAt = Date.distantPast
    /// Automatic updates (`autoUpdate`, read by scripts/auto-update.sh): Settings → AI and updates.
    @Published var autoUpdate = true
    private var autoUpdateSetAt = Date.distantPast
    /// What it has learned on this Mac (pipeline/learned.py show), for Settings → AI and updates.
    @Published var learned: Learned?
    @Published var learnedNote = ""
    @Published private(set) var forgetting = false
    /// For the Calendars row: which calendar accounts the Join card reads (Google, Outlook, iCloud…).
    private lazy var eventStore = EKEventStore()
    private var accountsReadAt = Date.distantPast
    private var accounts: [String] = []

    let actions: WelcomeWindow.Actions
    /// What is connected and what isn't (pipeline/integrations.py), for the connections in Settings.
    let integrations = IntegrationsModel()
    var finishFirstRun: () -> Void = {}
    private var process: Process?
    private var buffer = Data()
    private var sawDone = false
    private var rerun = false
    private var cancelled = false
    private var loading = false
    /// The ids this run of the check reported: rows from the last run stay until it ends.
    private var seen: Set<String> = []
    private var lastCheck: Date?

    init(actions: WelcomeWindow.Actions) { self.actions = actions }

    var checkIsStale: Bool { lastCheck.map { Date().timeIntervalSince($0) > 600 } ?? true }

    func refresh() {
        let n = actions.now()
        if n != now { now = n }
        let next = actions.nextCall()
        if next != nextCall { nextCall = next }
        let c = actions.config()
        let root = c.recordingsURL
        if root != folder { folder = root }
        let k: [String: Shortcut?] = ["explain": c.shortcut("explain"), "summarize": c.shortcut("summarize"), "menu": c.shortcut("menu")]
        if k.mapValues({ $0?.label }) != keys.mapValues({ $0?.label }) { keys = k }
        let auto = Array(Set(c.callApps.values)).sorted()
        if auto != autoApps { autoApps = auto }
        var modes: [String: String] = [:]
        for n in c.ignoredApps.values { modes[n] = "off" }
        for n in c.askApps.values { modes[n] = "ask" }
        for n in c.callApps.values { modes[n] = "record" }   // (one name in two lists: recording wins, as detection does)
        let apps = modes.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { RecordApp(name: $0, mode: modes[$0]!) }
            + [RecordApp(name: Config.browserMeetingsName, mode: c.browserMode)]
        if Date().timeIntervalSince(recordAppsSetAt) > 6, apps != recordApps { recordApps = apps }
        if Date().timeIntervalSince(joinPopupSetAt) > 6, c.joinPopup != joinPopup { joinPopup = c.joinPopup }
        if Date().timeIntervalSince(joinPopupSetAt) > 6, c.joinPopupSeconds != joinPopupSeconds { joinPopupSeconds = c.joinPopupSeconds }
        if Date().timeIntervalSince(linksSetAt) > 6, c.calendarLinks != calendarLinks { calendarLinks = c.calendarLinks }
        let st = MeetingJoin.feedStatus.mapValues { $0.detail }
        if st != linkStatus { linkStatus = st }
        if Date().timeIntervalSince(briefSetAt) > 6, c.brief != brief { brief = c.brief }
        if Date().timeIntervalSince(briefSetAt) > 6, c.briefSeconds != briefSeconds { briefSeconds = c.briefSeconds }
        refreshPermissions()
        integrations.refresh()
        // The recordings folder is read off the main thread, which also runs detection.
        guard !loading else { return }
        loading = true
        let live = n.liveDir
        let isFiling = actions.isFiling
        DispatchQueue.global(qos: .utility).async {
            let snap = Self.read(root: root, live: live, filing: isFiling)
            DispatchQueue.main.async { self.apply(snap) }
        }
    }

    private nonisolated static func read(root: URL, live: URL?, filing: (URL) -> Bool) -> Snapshot {
        let began = Date()
        let peek = Config.peek()
        let calls = CallItem.load(root: root, live: live, autoProcess: peek.autoProcess, filing: filing)
        let support = Config.supportDir
        var version = ""
        if let v = try? String(contentsOf: support.appendingPathComponent("version"), encoding: .utf8) {
            let when = ((try? FileManager.default.attributesOfItem(atPath: support.appendingPathComponent("version").path))?[.modificationDate] as? Date)
                .map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .none) } ?? ""
            version = "Version \(v.prefix(7))" + (when.isEmpty ? "" : ", installed \(when)")
        }
        let canUpdate = FileManager.default.fileExists(atPath: support.appendingPathComponent("src/.git").path)
        // Where calls really go, as the pipeline works it out (nil until it has been read).
        var setup = SetupState(peek)
        if let r = Routing.current() { setup.nowhere = r.nowhere; setup.routing = r.line }
        let notes = WhatsNew.load()
        var style = "", styleBox = "", stylePeople = 0
        if let d = try? Data(contentsOf: support.appendingPathComponent("email-style.json")),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            style = String((j["card"] as? String ?? "").prefix(1200))
            styleBox = String((j["mailbox"] as? String ?? "").prefix(120))
            stylePeople = (j["people"] as? [String: Any])?.count ?? 0
        }
        let styleLast = ((try? String(contentsOf: support.appendingPathComponent("email-style.last"), encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
        let keys = Config.peekKeys() ?? [:]
        let styleOn = (keys["followUpLearnStyle"] as? Bool) != false
        let canLearn = (keys["briefEmail"] as? Bool) == true
        let own = String((keys["followUpStyle"] as? String ?? "").prefix(2000))
        let hints = (keys["transcriptionHints"] as? Bool) != false
        let words = ((keys["vocabulary"] as? [Any]) ?? []).compactMap { $0 as? String }
        let earlier = (keys["rememberEarlierCalls"] as? Bool) != false
        let briefNotes = (keys["briefInNotes"] as? Bool) != false
        let trim = (keys["trimBeforeGuest"] as? Bool) != false
        let shots = (keys["keyFrames"] as? Bool) != false
        let autoUpdate = (keys["autoUpdate"] as? Bool) != false
        let attrs = try? FileManager.default.attributesOfItem(atPath: Config.fileURL.path)
        let changed = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        return Snapshot(calls: calls, version: version, canUpdate: canUpdate, setup: setup,
                        suggestions: TypeSuggestion.read().suggestions, followUpOpenIn: peek.followUpOpenIn,
                        emailStyle: style, emailStyleMailbox: styleBox, emailStylePeople: stylePeople, emailStyleOn: styleOn,
                        emailStyleLast: String(styleLast), emailStyleCanLearn: canLearn, ownStyle: own,
                        webLookup: peek.webLookup, briefLinkedIn: peek.briefLinkedIn, briefNoLink: peek.briefNoLink, hideBriefDetails: peek.hideBriefDetails, recordingBadge: peek.recordingBadge,
                        recordAskedCallsFromStart: peek.recordAskedCallsFromStart,
                        transcriptionHints: hints, vocabulary: Array(words), rememberEarlierCalls: earlier, briefInNotes: briefNotes, trimBeforeGuest: trim, keyFrames: shots, autoUpdate: autoUpdate,
                        configStamp: "\(changed) \(size)",
                        notes: notes, unseenNotes: Set(WhatsNew.unseen(notes, seen: WhatsNew.seen()).map(\.id)),
                        began: began)
    }

    private func apply(_ s: Snapshot) {
        loading = false
        for c in s.calls {
            guard refileNote[c.id] != nil, let mark = refileNoteMark[c.id], s.began > mark.at else { continue }
            let nowIs = "\(c.callType)|\(c.state)"
            if let was = mark.was {
                if was != nowIs { refileNote[c.id] = nil; refileNoteMark[c.id] = nil }
            } else {
                refileNoteMark[c.id] = (at: mark.at, was: nowIs)
            }
        }
        let elsewhere = Set(s.calls.map(\.id)).union(watchedCalls).filter { actions.isRefiling($0) && !refiling.contains($0) }
        if elsewhere != refilingElsewhere { refilingElsewhere = elsewhere }
        refreshed.send()
        if s.calls != calls { calls = s.calls }
        if s.version != version { version = s.version }
        if s.canUpdate != canUpdate { canUpdate = s.canUpdate }
        if s.setup != setup { setup = s.setup }
        if s.followUpOpenIn != followUpOpenIn && !saving { followUpOpenIn = s.followUpOpenIn }
        if !savingStyle, s.emailStyle != emailStyle || s.emailStyleMailbox != emailStyleMailbox || s.emailStylePeople != emailStylePeople {
            emailStyle = s.emailStyle; emailStyleMailbox = s.emailStyleMailbox; emailStylePeople = s.emailStylePeople
        }
        if s.emailStyleLast != emailStyleLast { emailStyleLast = s.emailStyleLast }
        if s.emailStyleCanLearn != emailStyleCanLearn { emailStyleCanLearn = s.emailStyleCanLearn }
        if Date().timeIntervalSince(ownStyleSetAt) > 6, s.ownStyle != ownStyle { ownStyle = s.ownStyle }
        if Date().timeIntervalSince(emailStyleOnSetAt) > 6, s.emailStyleOn != emailStyleOn { emailStyleOn = s.emailStyleOn }
        if Date().timeIntervalSince(webLookupSetAt) > 6, s.webLookup != webLookup { webLookup = s.webLookup }
        if Date().timeIntervalSince(briefLinkedInSetAt) > 6, s.briefLinkedIn != briefLinkedIn { briefLinkedIn = s.briefLinkedIn }
        if Date().timeIntervalSince(briefNoLinkSetAt) > 6, s.briefNoLink != briefNoLink { briefNoLink = s.briefNoLink }
        if Date().timeIntervalSince(hideBriefDetailsSetAt) > 6, s.hideBriefDetails != hideBriefDetails { hideBriefDetails = s.hideBriefDetails }
        if Date().timeIntervalSince(recordingBadgeSetAt) > 6, s.recordingBadge != recordingBadge { recordingBadge = s.recordingBadge }
        if Date().timeIntervalSince(recordAskedCallsFromStartSetAt) > 6, s.recordAskedCallsFromStart != recordAskedCallsFromStart {
            recordAskedCallsFromStart = s.recordAskedCallsFromStart
        }
        if Date().timeIntervalSince(transcriptionHintsSetAt) > 6, s.transcriptionHints != transcriptionHints { transcriptionHints = s.transcriptionHints }
        if Date().timeIntervalSince(vocabularySetAt) > 6, s.vocabulary != vocabulary { vocabulary = s.vocabulary }
        if Date().timeIntervalSince(rememberEarlierCallsSetAt) > 6, s.rememberEarlierCalls != rememberEarlierCalls { rememberEarlierCalls = s.rememberEarlierCalls }
        if Date().timeIntervalSince(briefInNotesSetAt) > 6, s.briefInNotes != briefInNotes { briefInNotes = s.briefInNotes }
        if Date().timeIntervalSince(trimBeforeGuestSetAt) > 6, s.trimBeforeGuest != trimBeforeGuest { trimBeforeGuest = s.trimBeforeGuest }
        if Date().timeIntervalSince(keyFramesSetAt) > 6, s.keyFrames != keyFrames { keyFrames = s.keyFrames }
        if Date().timeIntervalSince(autoUpdateSetAt) > 6, s.autoUpdate != autoUpdate { autoUpdate = s.autoUpdate }
        // The settings file changed (here, or a setup in Terminal): read the call types again.
        if s.configStamp != typesStamp { typesStamp = s.configStamp; configStamp = s.configStamp; loadCallTypes() }
        // One that is a type already (added by hand, or while Claude was still looking) isn't offered.
        let offered = s.suggestions.filter { !s.setup.callTypes.contains($0.name) }
        if offered != suggestions { suggestions = offered }
        if s.notes != notes { notes = s.notes }
        let unseen = s.unseenNotes.subtracting(notesShown)
        if unseen != unseenNotes { unseenNotes = unseen }
        // Open on "What's new" before the first read finished: mark them now that they are known.
        if whatsNewOpen && !firstRun && !unseen.isEmpty { openedWhatsNew() }
    }

    /// The "What's new" sheet is showing: the new notes stay marked New while it does, and count as shown.
    func openedWhatsNew() {
        let fresh = WhatsNew.unseen(notes, seen: WhatsNew.seen()).map(\.id)
        highlightedNotes.formUnion(fresh)
        notesShown.formUnion(fresh)
        if !unseenNotes.isEmpty { unseenNotes = [] }
        if !fresh.isEmpty { WhatsNew.markSeen(fresh) }
    }

    var problems: [Check] { checks.filter { $0.ok != true } }
    var hasFailures: Bool { checks.contains { $0.ok == false } }

    // MARK: the setup check

    /// What only the app can see, the Mac's permissions: cheap, so read again every few seconds
    /// while the window is open (a permission granted in System Settings shows up by itself).
    func refreshPermissions() {
        let screen = CGPreflightScreenCaptureAccess()
        put("screen", "Screen & System Audio Recording", screen,
            screen ? "allowed" : "needed to record the call (after allowing it, macOS may ask to reopen Call Recorder)", screen ? "" : "screen")
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        put("mic", "Microphone", mic, mic ? "allowed" : "not allowed: calls are recorded with only the other side's voice", mic ? "" : "mic")
        if (joinPopup && joinPopupSeconds > 0) || (brief && briefSeconds > 0) {
            let cal = EKEventStore.authorizationStatus(for: .event)
            var ok: Bool? = cal == .fullAccess ? true : cal == .notDetermined ? nil : false
            var detail = ok == nil ? "not asked yet: needed for the Join card and for who the brief is about (asked by itself)"
                : "needed for the Join card and for who the brief is about (or turn them off in Settings)"
            var fix = ok == false ? "calendar" : ""
            if ok == true {
                readCalendarAccounts()
                if accounts.isEmpty {
                    ok = nil
                    detail = "no calendar accounts on this Mac: add Google or Outlook in Internet Accounts for the Join card and the brief"
                    fix = "accounts"
                } else {
                    // Accounts alone aren't enough: an iCloud calendar with no meetings in it looked
                    // fine here while the owner's Google meetings never reached the Join card.
                    // A read that just found the Mac's Calendar has the same calendar (or couldn't
                    // tell, on a Mac with meetings of its own) is the last one: not "also reads".
                    let same = ConnectorCalendar.sameAsMac(ConnectorCalendar.loadSame(), macAccounts: MeetingJoin.macAccounts, now: Date())
                    let reading = ConnectorCalendar.inUse
                        && ConnectorCalendar.needed(on: true, connector: nil, macAccess: true,
                                                    macMeetings: MeetingJoin.macMeetingsWithLink, links: .none, same: same)
                    (ok, detail) = MeetingJoin.calendarsLine(accounts: accounts,
                                                             meetings: joinPopup && joinPopupSeconds > 0 ? MeetingJoin.macMeetingsWithLink : nil,
                                                             links: MeetingJoin.linksState(),
                                                             connector: reading,
                                                             connectorMeetings: ConnectorCalendar.meetingsWithLink)
                    fix = "accounts"
                }
            }
            // Calendar links read fine: macOS Calendar is then only an extra, not a problem.
            let links = MeetingJoin.feedStatus
            if cal != .fullAccess, links.values.contains(where: { $0.ok == true }) {
                ok = nil
                detail = (cal == .notDetermined ? "not asked yet" : "not allowed") + ": the Join card reads your calendar links only"
            } else if cal != .fullAccess, ConnectorCalendar.inUse {
                ok = nil
                detail = (cal == .notDetermined ? "not asked yet" : "not allowed") + ": the Join card and brief read Google Calendar through your connector"
            }
            if ok == nil, accounts.isEmpty, links.values.contains(where: { $0.ok == true }) { detail = "no accounts here: the Join card reads your calendar links" }
            put("calendar", "Calendars", ok, detail, fix)
            if links.isEmpty {
                checks.removeAll { $0.id == "calendar-links" }
            } else {
                let lok: Bool? = links.values.contains { $0.ok == false } ? false : links.values.allSatisfy { $0.ok == true } ? true : nil
                put("calendar-links", "Calendar links", lok,
                    links.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.detail)" }.joined(separator: "; "), "")
            }
        } else {
            checks.removeAll { $0.id == "calendar" || $0.id == "calendar-links" }
        }
        refreshCalendarSetup()
        if !checks.contains(where: { $0.id == "notifications" }) { put("notifications", "Notifications", nil, "checking…", "") }
        UNUserNotificationCenter.current().getNotificationSettings { st in
            let ok = st.authorizationStatus == .authorized || st.authorizationStatus == .provisional
            // Banners go away after a few seconds, too fast to read; alerts stay until closed.
            let banners = ok && st.alertStyle == .banner
            DispatchQueue.main.async {
                if banners {
                    // Allowed, so green: Alerts is only a tip (banners are easy to miss).
                    self.put("notifications", "Notifications", true,
                             "allowed, as banners that go away after a few seconds: choose Alerts to keep them until you close them", "alerts")
                } else {
                    self.put("notifications", "Notifications", ok ? true : nil,
                             ok ? "allowed" : "off: you won't see when a call is filed or asks where to go", ok ? "" : "notifications")
                }
            }
        }
    }

    /// Which accounts macOS Calendar has (Google and Outlook are added in Internet Accounts). Read
    /// once a minute, with calendar access only: the window refreshes every few seconds.
    private func readCalendarAccounts() {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess,
              Date().timeIntervalSince(accountsReadAt) > 60 else { return }
        accountsReadAt = Date()
        eventStore.refreshSourcesIfNecessary()
        accounts = Array(Set(eventStore.calendars(for: .event)
            .compactMap { c -> String? in
                // A calendar can be without a source (its account was just removed).
                guard let s = c.source, s.sourceType != .local, s.sourceType != .birthdays,
                      s.sourceType != .subscribed else { return nil }
                return s.title
            })).sorted()
    }

    /// Settings → Before a call → Your calendar (CalendarCard): each way of reading the meetings and
    /// how it stands. The connector's own state comes from the integrations list, in the view.
    private func refreshCalendarSetup() {
        var s = CalendarSetup()
        let config = actions.config()
        let cal = EKEventStore.authorizationStatus(for: .event)
        switch cal {
        case .notDetermined: s.mac = .notAsked
        case .fullAccess:
            readCalendarAccounts()
            s.accounts = accounts
            // Counted only while the Join card is on (nil): then accounts alone say it reads.
            s.mac = accounts.isEmpty ? .noAccounts : MeetingJoin.macMeetingsWithLink == 0 ? .noMeetings : .reading
        default: s.mac = .denied
        }
        // As ConnectorCalendar decides it: only while it is on and no calendar link is read, and the
        // Mac's Calendar doesn't already have the same meetings.
        let links = MeetingJoin.linksState()
        s.connectorAllowed = config.calendarConnector && links == .none
        let same = cal == .fullAccess
            ? ConnectorCalendar.sameAsMac(ConnectorCalendar.loadSame(), macAccounts: MeetingJoin.macAccounts, now: Date()) : nil
        s.connectorFeeds = ConnectorCalendar.inUse
            && ConnectorCalendar.needed(on: config.calendarConnector, connector: nil, macAccess: cal == .fullAccess,
                                        macMeetings: MeetingJoin.macMeetingsWithLink, links: links, same: same)
        // The links are read only while the Join card is on.
        s.joinOn = config.joinPopup && config.joinPopupSeconds > 0
        s.count(links: calendarLinks, status: MeetingJoin.feedStatus)
        if s != calendarSetup { calendarSetup = s }
    }

    func runCheck() {
        guard process == nil else { rerun = true; return }
        rerun = false; cancelled = false; sawDone = false
        accountsReadAt = .distantPast   // an account just added shows at once
        seen = ["screen", "mic", "notifications", "calendar", "calendar-links"]
        lastCheck = Date()
        refreshPermissions()
        // The rest is pipeline/doctor.py: settings, Whisper, Claude, connectors, databases.
        let p = Pipeline.process("doctor.py")
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        buffer = Data()
        do {
            try p.run()
        } catch {
            put("doctor", "Setup check", false, "couldn't run: reinstall with scripts/install.sh", "")
            seen.insert("doctor")
            drop()
            checkNote = ""
            return
        }
        process = p
        checking = true
        checkNote = "Checking \(AI.cli), Notion and your databases (about a minute)…"
        // One reader thread: every line is handed to the main queue before "finished", in order.
        let h = out.fileHandleForReading
        Thread.detachNewThread {
            while true {
                let d = h.availableData
                if d.isEmpty { break }
                DispatchQueue.main.async { self.read(d) }
            }
            p.waitUntilExit()
            let status = p.terminationStatus
            DispatchQueue.main.async { self.finished(status) }
        }
    }

    func cancelCheck() {
        if process != nil { cancelled = true; rerun = false; process?.terminate(); lastCheck = nil }
        checkNote = ""
    }

    private func read(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !cancelled, let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = j["id"] as? String else { continue }
            if id == "_done" { sawDone = true; continue }
            guard let title = j["title"] as? String else { continue }
            var found: [Suggestion] = []
            for x in (j["suggest"] as? [[String: Any]]) ?? [] {
                if let t = x["title"] as? String, let u = x["url"] as? String, u.hasPrefix("https://") {
                    found.append(Suggestion(title: String(t.prefix(80)), url: u))
                }
            }
            seen.insert(id)
            put(id, title, j["ok"] as? Bool, j["detail"] as? String ?? "", j["fix"] as? String ?? "", suggest: found, optional: j["optional"] as? Bool ?? false)
        }
    }

    /// Rows the last run reported and this one didn't (a fixed database, a removed setting) go.
    private func drop() { checks.removeAll { !seen.contains($0.id) } }

    private func finished(_ status: Int32) {
        process = nil
        checking = false
        if cancelled { checkNote = ""; if rerun { runCheck() }; return }
        if sawDone && status == 0 { drop() }
        checkComplete = sawDone && status == 0
        let failed = checks.contains { $0.ok == false }
        // A grey dot on these means "couldn't tell", which isn't "all set".
        let unsure = checks.contains { $0.ok == nil && !$0.optional && ($0.id == "claude" || $0.id == "filing" || $0.id == "notion" || $0.id == "databases" || $0.id.hasPrefix("db:")) }
        if failed {
            checkNote = "Fix what's marked in red, then check again."
        } else if !sawDone || status != 0 {
            checkNote = "The check stopped before the end: check again."
        } else if unsure {
            checkNote = "Some things couldn't be checked this time (grey): check again in a minute."
        } else {
            // What the next call will really do: filing may be off, recording paused, some types
            // may ask first or stay on this Mac.
            let c = actions.config()
            checkNote = RoutingSummary.allSet(autoProcess: c.autoProcess, paused: actions.now().paused, routing: Routing.now(c))
        }
        Log.write("setup check finished: \(checkNote)")
        integrations.refresh(force: true)   // the check just saw which connectors are connected
        if rerun { runCheck() }
    }

    private func put(_ id: String, _ title: String, _ ok: Bool?, _ detail: String, _ fix: String, suggest: [Suggestion] = [], optional: Bool = false) {
        let c = Check(id: id, title: title, ok: ok, detail: detail, fix: fix, suggest: suggest, optional: optional)
        if let i = checks.firstIndex(where: { $0.id == id }) {
            if checks[i] != c { checks[i] = c }
        } else { checks.append(c) }
    }

    /// The button that fixes a check, by the name doctor.py gives it.
    func fixAction(_ fix: String, check: String = "") -> (title: String, run: () -> Void)? {
        switch fix {
        case "setup": return ("Set up with \(AI.name)…", actions.setUp)
        case "signin": return ("Sign in…", actions.signIn)
        case "connectors":
            // Codex's servers are added by Set up with Codex (its Connect flow), not on claude.ai.
            if AI.isOpenAI {
                let item = check == "gcal" ? "google-calendar" : "notion"
                return ("Connect…", { [actions] in actions.setUpFor(item) })
            }
            return ("Open connectors…", { NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/connectors")!) })
        case "settings": return ("Open settings…", actions.openSettings)
        case "screen": return ("Allow…", actions.screenPrefs)
        case "mic": return ("Allow…", actions.micPrefs)
        case "accounts": return ("Internet Accounts…", {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")!)
        })
        case "calendar": return ("Allow…", {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
        })
        case "notifications": return ("Allow…", {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
        })
        case "alerts": return ("Choose Alerts…", {
            // Call Recorder's own page, where the style is "Banners" or "Alerts".
            let id = Bundle.main.bundleIdentifier.map { "?id=" + $0 } ?? ""
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension" + id)!)
        })
        default: return nil
        }
    }

    /// Add or dismiss a suggested call type (`suggest_types.py add|dismiss`), then read the files again.
    func typeSuggestion(_ verb: String, _ t: TypeSuggestion) {
        guard !saving else { return }
        saving = true
        DispatchQueue.global(qos: .userInitiated).async {
            guard let r = Pipeline.run(script: "suggest_types.py", args: [verb, t.name], timeout: 60, mergeErrors: true) else {
                DispatchQueue.main.async { self.saving = false; self.typeNote = "Couldn't save it: reinstall with scripts/install.sh" }
                return
            }
            let text = r.text, ok = r.ok
            DispatchQueue.main.async {
                self.saving = false
                if ok {
                    Log.write("setup: call type \(t.name) \(verb == "add" ? "added" : "dismissed")")
                    self.typeNote = verb == "add" ? "Added “\(SetupState.label(t.name))”. Pick where these calls go in the list above." : ""
                    if verb == "add" { self.loadCallTypes() }
                } else {
                    self.typeNote = "Couldn't save it: " + (text.split(separator: "\n").last.map { String($0.prefix(200)) } ?? "unknown error")
                }
                self.refresh()
            }
        }
    }

    /// The call types and where each really goes, read with `calltypes.py show` off the main thread.
    func loadCallTypes() {
        guard !typesLoading else { typesAgain = true; return }
        guard FileManager.default.isExecutableFile(atPath: Pipeline.python) else { return }
        typesLoading = true
        typesAgain = false
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "calltypes.py", args: ["show"], timeout: 60)
            let info = r?.ok == true ? r.flatMap { CallTypesInfo.parse($0.out) } : nil
            DispatchQueue.main.async {
                self.typesLoading = false
                if let info, info != self.callTypes { self.callTypes = info }
                if self.typesAgain { self.loadCallTypes() }
            }
        }
    }

    /// One change on the "Call types" card: `calltypes.py set-place|set-default|set-coaching|describe|add|remove`,
    /// which checks the settings file before it writes. Then the card is read again.
    func changeCallTypes(_ args: [String], done: String = "") {
        guard !saving else { return }
        saving = true
        let adding = args.first == "add"
        let what = args.prefix(2).joined(separator: " ")
        DispatchQueue.global(qos: .userInitiated).async {
            guard let r = Pipeline.run(script: "calltypes.py", args: args, timeout: 60, mergeErrors: true) else {
                DispatchQueue.main.async { self.saving = false; self.callTypeNote = "Couldn't save it: reinstall with scripts/install.sh" }
                return
            }
            let text = r.text, ok = r.ok
            DispatchQueue.main.async {
                self.saving = false
                if ok {
                    Log.write("setup: call types: \(what)")
                    // What the pipeline says came of it ("note: …"), when it says; else the caller's words.
                    let said = text.split(separator: "\n").first(where: { $0.hasPrefix("note: ") }).map { String($0.dropFirst("note: ".count).prefix(400)) }
                    self.callTypeNote = said.flatMap { $0.isEmpty ? nil : $0 } ?? done
                    if adding { self.newTypeName = ""; self.newTypeDescription = "" }
                } else {
                    var why = text.split(separator: "\n").last.map { String($0.prefix(200)) } ?? "unknown error"
                    if why.hasPrefix("not saved: ") { why = String(why.dropFirst("not saved: ".count)) }
                    self.callTypeNote = "Couldn't save it: " + why
                }
                self.loadCallTypes()
                self.refresh()
            }
        }
    }

    /// Forget what was learned from the sent mail (`email_style.py reset`): learned again later
    /// while learning is on.
    func forgetEmailStyle() {
        guard !savingStyle else { return }
        savingStyle = true
        emailStyleNote = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = Pipeline.run(script: "email_style.py", args: ["reset"], timeout: 30)?.ok == true
            DispatchQueue.main.async {
                self.savingStyle = false
                self.emailStyleNote = !ok ? "Couldn't forget it: reinstall with scripts/install.sh"
                    : (self.emailStyleOn && self.emailStyleCanLearn ? "Forgotten. It is learned again from your sent mail after a later call." : "Forgotten.")
                Log.write("settings: email style forgotten\(ok ? "" : " (failed)")")
                self.refresh()
                if self.learned != nil { self.loadLearned() }
            }
        }
    }

    /// How much of the owner's own words reaches a draft (build_prompt.py: as_data(followUpStyle, 600)).
    /// What Save says: a longer text is kept whole, but only its start is used, so that is said.
    nonisolated static func ownStyleSaved(_ text: String) -> String {
        text.unicodeScalars.count > 600
            ? "Saved. Only the first 600 characters are used in a draft: shorten it so nothing is lost." : "Saved."
    }

    /// The owner's own words for their follow-ups (followUpStyle), kept as typed; empty removes them.
    func setOwnStyle(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Config.set("followUpStyle", t) else { emailStyleNote = Self.couldNotSave; return }
        ownStyleSetAt = Date()
        ownStyle = t
        emailStyleNote = t.isEmpty ? "Your own words are removed." : Self.ownStyleSaved(t)
        Log.write("settings: follow-up style \(t.isEmpty ? "removed" : "saved")")
    }

    /// Learning the email style from sent mail (followUpLearnStyle): its switch under Follow-up email.
    func setEmailStyleOn(_ on: Bool) {
        guard Config.set("followUpLearnStyle", on) else { emailStyleNote = Self.couldNotSave; return }
        emailStyleOnSetAt = Date()
        emailStyleOn = on
        emailStyleNote = ""
    }

    /// Where follow-up drafts open (the Settings page): saved with `followup.py set`, which checks the file.
    func setFollowUp(_ where_: String) {
        guard !saving, where_ != followUpOpenIn else { return }
        let before = followUpOpenIn
        saving = true
        followUpOpenIn = where_
        DispatchQueue.global(qos: .userInitiated).async {
            guard let r = Pipeline.run(script: "followup.py", args: ["set", where_], timeout: 60, mergeErrors: true) else {
                DispatchQueue.main.async {
                    self.saving = false; self.followUpOpenIn = before
                    self.followUpNote = "Couldn't save it: reinstall with scripts/install.sh"
                }
                return
            }
            let text = r.text, ok = r.ok
            DispatchQueue.main.async {
                self.saving = false
                if ok {
                    Log.write("settings: follow-up drafts open in \(where_)")
                    self.followUpNote = ""
                } else {
                    self.followUpOpenIn = before
                    self.followUpNote = "Couldn't save it: " + (text.split(separator: "\n").last.map { String($0.prefix(200)) } ?? "unknown error")
                }
                self.refresh()
                self.integrations.refresh(force: true)
            }
        }
    }

    /// The Settings page's switch: written into the settings file, which the app reads again by itself.
    func setJoinPopup(_ on: Bool) {
        guard Config.set("joinPopup", on) else { switchNote["join-card"] = Self.couldNotSave; return }
        switchNote["join-card"] = nil
        // Turned on while its time on screen is 0 (which also turns it off): back to the default.
        let seconds = Config().joinPopupSeconds
        if on && joinPopupSeconds == 0, Config.set("joinPopupSeconds", seconds) { joinPopupSeconds = seconds }
        joinPopupSetAt = Date()
        joinPopup = on
        refreshPermissions()
        integrations.refresh(force: true)
    }

    /// The paste box: a calendar's secret iCal address, kept in the settings file (on this Mac only).
    func addCalendarLink(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CalendarLink.url(t) != nil else {
            linkNote = "That isn't a calendar address: it starts with https:// or webcal:// (Google: “Secret address in iCal format”; Outlook: the ICS link)."
            return false
        }
        guard !calendarLinks.contains(t) else { linkNote = "That calendar is already there."; return false }
        let links = calendarLinks + [t]
        guard Config.set("calendarLinks", links) else { linkNote = "Couldn't save it: the settings file has an error."; return false }
        calendarLinks = links
        linksSetAt = Date()
        linkNote = "Added. It is read within a minute; its status shows below."
        return true
    }

    func removeCalendarLink(_ link: String) {
        let links = calendarLinks.filter { $0 != link }
        guard Config.set("calendarLinks", links) else { linkNote = "Couldn't save it: the settings file has an error."; return }
        calendarLinks = links
        linksSetAt = Date()
        linkNote = ""
    }

    /// The REC badge: its switch in Settings. The app is told to read the file
    /// now, so the badge shows or hides at once mid-call rather than at its next check of the file.
    /// One app's line in What gets recorded: record, ask first or off (`appModes`, by its name).
    func setAppMode(_ name: String, _ mode: String) {
        guard Config.appModeValues.contains(mode) else { return }
        var modes = (Config.peekKeys()?["appModes"] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
        modes[name] = mode
        guard Config.set("appModes", modes) else { switchNote["app-modes"] = Self.couldNotSave; return }
        switchNote["app-modes"] = nil
        recordAppsSetAt = Date()
        recordApps = recordApps.map { $0.name == name ? RecordApp(name: name, mode: mode) : $0 }
        actions.settingsChanged()
    }

    func setRecordingBadge(_ on: Bool) {
        guard Config.set("recordingBadge", on) else { switchNote["recording-badge"] = Self.couldNotSave; return }
        switchNote["recording-badge"] = nil
        recordingBadgeSetAt = Date()
        recordingBadge = on
        actions.settingsChanged()
    }

    /// Open Settings, on one of its parts.
    func openSettings(_ section: SettingsSection? = nil) {
        if let section { settingsSection = section }
        page = .settings
    }

    /// Calls asked about first, recorded from their start (held in memory until the answer): Settings → Recording.
    func setRecordAskedCallsFromStart(_ on: Bool) {
        guard Config.set("recordAskedCallsFromStart", on) else { switchNote["asked-from-start"] = Self.couldNotSave; return }
        switchNote["asked-from-start"] = nil
        recordAskedCallsFromStartSetAt = Date()
        recordAskedCallsFromStart = on
    }

    /// Names on the call and the owner's words for transcription: Settings → Recording.
    func setTranscriptionHints(_ on: Bool) {
        guard Config.set("transcriptionHints", on) else { switchNote["transcription-hints"] = Self.couldNotSave; return }
        switchNote["transcription-hints"] = nil
        transcriptionHintsSetAt = Date()
        transcriptionHints = on
    }

    /// The owner's own words for transcription (vocabulary), from a comma- or line-separated list:
    /// each trimmed, at most 60 characters, no repeats (an empty list leaves only the people's names).
    @discardableResult
    func setVocabulary(_ text: String) -> Bool {
        let words = Self.vocabularyWords(text)
        guard Config.set("vocabulary", words) else { switchNote["vocabulary"] = Self.couldNotSave; return false }
        let parts = text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let long = parts.filter { $0.count > 60 }.count
        let unique = Set(parts.filter { $0.count <= 60 }.map { $0.lowercased() }).count
        var left: [String] = []
        if long > 0 { left.append("\(long) over 60 characters") }
        if unique > 200 { left.append("\(unique - 200) past the first 200") }
        // Transcription gets about 160 characters of them, after the call's people (pipeline/vocab.py).
        var note = left.isEmpty ? "" : "Left out: " + left.joined(separator: ", ") + "."
        if words.reduce(0, { $0 + $1.count + 2 }) > 160 {
            note += (note.isEmpty ? "" : " ") + "Only the first words fit: transcription is given about 160 characters of them."
        }
        switchNote["vocabulary"] = note.isEmpty ? nil : note
        vocabularySetAt = Date()
        vocabulary = words
        return true
    }

    nonisolated static func vocabularyWords(_ text: String) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for part in text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" }) {
            let w = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !w.isEmpty, w.count <= 60, seen.insert(w.lowercased()).inserted else { continue }
            out.append(w)
            if out.count >= 200 { break }
        }
        return out
    }

    /// Automatic updates: its switch in Settings. Read by scripts/auto-update.sh at each run; off, only
    /// Check now looks for a new version.
    func setAutoUpdate(_ on: Bool) {
        guard Config.set("autoUpdate", on) else { switchNote["auto-update"] = Self.couldNotSave; return }
        switchNote["auto-update"] = nil
        autoUpdateSetAt = Date()
        autoUpdate = on
    }

    /// Key screenshots with the notes: its switch in Settings. Read by the pipeline at filing time.
    func setKeyFrames(_ on: Bool) {
        guard Config.set("keyFrames", on) else { switchNote["key-frames"] = Self.couldNotSave; return }
        switchNote["key-frames"] = nil
        keyFramesSetAt = Date()
        keyFrames = on
    }

    /// Notes and coaching that use earlier calls with the same people: Settings → After a call.
    func setRememberEarlierCalls(_ on: Bool) {
        guard Config.set("rememberEarlierCalls", on) else { switchNote["remember-earlier"] = Self.couldNotSave; return }
        switchNote["remember-earlier"] = nil
        rememberEarlierCallsSetAt = Date()
        rememberEarlierCalls = on
    }

    /// Hide details in automatic briefs: its switch in Settings → Before a call. Cards read the
    /// config each time they show, so the next one follows it.
    func setHideBriefDetails(_ on: Bool) {
        guard Config.set("hideBriefDetails", on) else { switchNote["hide-brief-details"] = Self.couldNotSave; return }
        switchNote["hide-brief-details"] = nil
        hideBriefDetailsSetAt = Date()
        hideBriefDetails = on
        actions.settingsChanged()
    }

    func setBriefInNotes(_ on: Bool) {
        guard Config.set("briefInNotes", on) else { switchNote["brief-in-notes"] = Self.couldNotSave; return }
        switchNote["brief-in-notes"] = nil
        briefInNotesSetAt = Date()
        briefInNotes = on
    }

    func setTrimBeforeGuest(_ on: Bool) {
        guard Config.set("trimBeforeGuest", on) else { switchNote["trim-before-guest"] = Self.couldNotSave; return }
        switchNote["trim-before-guest"] = nil
        trimBeforeGuestSetAt = Date()
        trimBeforeGuest = on
    }

    /// What it has learned (learned.py show), read off the main thread.
    func loadLearned() {
        guard FileManager.default.isExecutableFile(atPath: Pipeline.python) else {
            learnedNote = "Couldn't read it: reinstall with scripts/install.sh"
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "learned.py", args: ["show"], timeout: 30)
            let info = r?.ok == true ? r.flatMap { Learned.parse($0.out) } : nil
            DispatchQueue.main.async {
                if let info {
                    if info != self.learned { self.learned = info }
                    if self.learnedNote.hasPrefix("Couldn't read") { self.learnedNote = "" }
                }
                else if self.learned == nil { self.learnedNote = "Couldn't read it: reinstall with scripts/install.sh" }
            }
        }
    }

    /// Forget one part of what was learned: learned.py forget-voice NAME, forget-owner-voice or forget-type-hints.
    func forgetLearned(_ args: [String], done: String) {
        guard !forgetting else { return }
        forgetting = true
        learnedNote = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "learned.py", args: args, timeout: 30, mergeErrors: true)
            let ok = r?.ok == true
            let why = r.map { $0.text.split(separator: "\n").last.map { String($0.prefix(200)) } ?? "" } ?? ""
            DispatchQueue.main.async {
                self.forgetting = false
                self.learnedNote = ok ? done : "Couldn't forget it" + (why.isEmpty ? "." : ": " + why)
                Log.write("settings: learned \(args.first ?? "")\(ok ? "" : " (failed)")")
                self.loadLearned()
            }
        }
    }

    /// Web lookup of guests: its switch in Settings → Before a call.
    func setWebLookup(_ on: Bool) {
        guard Config.set("webLookup", on) else { switchNote["web-lookup"] = Self.couldNotSave; return }
        switchNote["web-lookup"] = nil
        webLookupSetAt = Date()
        webLookup = on
        integrations.refresh(force: true)
    }

    /// The brief's LinkedIn profile read: its switch in Settings → Before a call.
    func setBriefLinkedIn(_ on: Bool) {
        guard Config.set("briefLinkedIn", on) else { switchNote["brief-linkedin"] = Self.couldNotSave; return }
        switchNote["brief-linkedin"] = nil
        briefLinkedInSetAt = Date()
        briefLinkedIn = on
        integrations.refresh(force: true)
    }

    /// Briefs for meetings with no video link: its switch in Settings → Before a call.
    func setBriefNoLink(_ on: Bool) {
        guard Config.set("briefNoLink", on) else { switchNote["brief-no-link"] = Self.couldNotSave; return }
        switchNote["brief-no-link"] = nil
        briefNoLinkSetAt = Date()
        briefNoLink = on
        integrations.refresh(force: true)
    }

    func setBrief(_ on: Bool) {
        guard Config.set("brief", on) else { switchNote["brief"] = Self.couldNotSave; return }
        switchNote["brief"] = nil
        // Turned on while its time on screen is 0 (which also turns it off): back to the default.
        let seconds = Config().briefSeconds
        if on && briefSeconds == 0, Config.set("briefSeconds", seconds) { briefSeconds = seconds }
        briefSetAt = Date()
        brief = on
        refreshPermissions()
        integrations.refresh(force: true)
    }

    /// Claude's suggestion for where calls go: saved with `cfg.py set-notion`, then checked again.
    func use(_ s: Suggestion) {
        guard !saving else { return }
        checkNote = "Saving…"
        saving = true
        // Run and wait off the main thread, so the window never hangs on it.
        DispatchQueue.global(qos: .userInitiated).async {
            guard let r = Pipeline.run(script: "cfg.py", args: ["set-notion", s.url], timeout: 60, mergeErrors: true) else {
                DispatchQueue.main.async { self.saving = false; self.checkNote = "Couldn't save it: reinstall with scripts/install.sh" }
                return
            }
            let text = r.text, ok = r.ok
            DispatchQueue.main.async {
                self.saving = false
                if ok {
                    Log.write("setup: calls go to \(s.title)")
                    self.runCheck()
                } else {
                    self.checkNote = "Couldn't save it: " + (text.split(separator: "\n").last.map { String($0.prefix(200)) } ?? "unknown error")
                }
            }
        }
    }

    // MARK: changing a call's type

    /// The types a call can be changed to: every call type, and "personal" (kept out of Notion).
    /// Until `calltypes.py show` has been read (or when it couldn't be), the settings file's own types.
    var typeChoices: [String] { (callTypes?.types.map(\.name) ?? setup.callTypes).filter { $0 != "personal" } + ["personal"] }

    /// Suggest a feature: its sheet, one sheet at a time (not over a change-type card; over What's
    /// new, that closes first and this opens on the next turn, as with pickType).
    func openSuggest(_ kind: SuggestKind = .idea) {
        guard refileAsk == nil, !firstRun, !suggestOpen else { return }
        suggestKind = kind
        if whatsNewOpen {
            whatsNewOpen = false
            DispatchQueue.main.async { self.suggestOpen = true }
            return
        }
        suggestOpen = true
    }

    /// Change type… for one call: the card on Home opens on that call with its type choices.
    func pickType(_ call: CallItem) {
        // One sheet at a time. With "What's new" (or Suggest a feature) open, its sheet closes first
        // and this one is shown on the next turn of the main queue: SwiftUI drops a sheet presented
        // in the same update that dismisses another.
        if whatsNewOpen || suggestOpen {
            whatsNewOpen = false
            suggestOpen = false
            DispatchQueue.main.async { self.refileAsk = RefileAsk(call: call, type: "") }
            return
        }
        refileAsk = RefileAsk(call: call, type: "")
    }

    /// Show the card for changing `call` to `type`, and work out what that does (refile.py plan:
    /// nothing changes until the owner confirms).
    func askRefile(_ call: CallItem, _ type: String, choice: String? = nil) {
        let overWhatsNew = whatsNewOpen || suggestOpen
        whatsNewOpen = false   // one sheet at a time
        suggestOpen = false
        var ask = RefileAsk(call: call, type: type, choice: choice)
        if let open = refileAsk, open.call.id == call.id, open.type.isEmpty {
            // Picked on the type list for this call: the same card goes on to the plan (no flicker).
            ask = RefileAsk(id: open.id, call: call, type: type, choice: choice)
        } else if let open = refileAsk, open.call.id == call.id, open.type == type {
            // The same card, answered (Team or Private): keep it up, with the new plan.
            ask = open
            ask.choice = choice
            ask.plan = nil
        }
        // "What's new" was open: its sheet closes first, this one shows on the next turn of the
        // main queue (SwiftUI drops a sheet presented in the update that dismisses another). The
        // plan below comes back later than that, through the main queue too.
        if overWhatsNew { DispatchQueue.main.async { self.refileAsk = ask } } else { refileAsk = ask }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "refile.py", args: ["plan", call.id.path, type] + (choice.map { [$0] } ?? []), timeout: 120)
            let plan = r.flatMap { try? JSONDecoder().decode(RefilePlan.self, from: $0.out) }
                ?? RefilePlan.failed(r != nil ? "Couldn't work out what this changes." : "Couldn't run the recorder's pipeline: reinstall with scripts/install.sh.")
            DispatchQueue.main.async {
                guard self.refileAsk?.id == ask.id else { return }
                self.refileAsk?.plan = plan
            }
        }
    }

    /// The owner confirmed the card: do it.
    func confirmRefile() {
        guard let a = refileAsk, let plan = a.plan, plan.ok, !plan.needsChoice else { refileAsk = nil; return }
        refileAsk = nil
        let dir = a.call.id
        guard !refiling.contains(dir) else { return }
        refiling.insert(dir)
        refileNote[dir] = nil
        refileNoteMark[dir] = nil
        actions.refile(dir, a.type, a.choice) { [weak self] ok, line in
            guard let self else { return }
            self.refiling.remove(dir)
            if !ok {
                let at = Date()
                self.refileNote[dir] = line
                self.refileNoteMark[dir] = (at: at, was: nil)
                // Not kept on Home for good: after 10 minutes it goes (unless a newer note took its place).
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 600 * 1_000_000_000)
                    guard let self, self.refileNoteMark[dir]?.at == at else { return }
                    self.refileNote[dir] = nil
                    self.refileNoteMark[dir] = nil
                }
            }
            self.refresh()
        }
    }
}
