import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var config = Config.load()
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let processor = Processor()
    let live = LiveTranscriber()
    let livePanel = LivePanel()
    /// This recording's live lines (LivePanel.swift): for the panel and the live feed. nil when neither runs.
    var liveLines: LiveSession?
    var timer: Timer?

    enum State { case idle, recording(DetectedCall?, Recorder, URL, Date) }
    /// Explain and Summarize hold their shortcuts only while a call is recorded.
    var state: State = .idle { didSet { applyShortcuts() } }
    var paused = false
    /// When a timed pause ends (nil: until resumed by hand).
    var pausedUntil: Date?
    var pendingCandidate: DetectedCall?
    var candidateSeen = 0
    /// Checks in a row, while a call is recorded, that an ask app (WhatsApp…) was in a call of its own.
    var interruptSeen = 0
    /// When (awake clock, one check before the first sighting) that ask app's call was first seen,
    /// and whether one check has already missed it (one miss is forgiven: calls blink out of the audio list).
    var interruptSince: TimeInterval?
    var interruptMissed = false
    /// A call recorded only after asking was missed for one check while it was being counted (askChecks).
    var candidateMissed = false
    var lastActive = Date()
    /// The same moment on the Mac's awake clock (stops during sleep, ignores clock changes), like the
    /// recording's own time: the wait before a quiet call counts as over is measured on it.
    var lastActiveUptime = ProcessInfo.processInfo.systemUptime
    /// Calls the owner stopped or skipped: ignored while they are still running. Kept in a file
    /// too (StoppedCalls), so a restart during such a call (an update, a crash) doesn't record it.
    var suppressedKeys: Set<String> = [] { didSet { if suppressedKeys != oldValue { saveStopped() } } }
    /// Of those, the calls held off only because their recording couldn't start or broke (a missing
    /// permission, a folder that can't be written): not retried every 2 s, but never saved, so the
    /// call is recorded once the cause is fixed and the app starts again (macOS restarts it when
    /// Screen Recording is allowed).
    var failedKeys: Set<String> = []
    /// Whether macOS lets the app record, as last looked (notePermissions): the icon and the status
    /// line say so while it doesn't.
    var screenAllowed = CGPreflightScreenCaptureAccess()
    var micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    /// A Quit by hand: the stopped calls are forgotten with it (see quit).
    var forgetStopped = false
    /// When that file was last written: again every minute while it holds a call (see tick).
    var stoppedSavedAt = Date.distantPast
    /// Checks in a row each suppressed call was missing (see `candidate`).
    var suppressedGone: [String: Int] = [:]
    /// Of those, the ask calls the owner chose Skip for: forgotten sooner once gone (see `candidate`),
    /// so a call dialled again right after is asked about.
    var skippedAsk: Set<String> = [] { didSet { if skippedAsk != oldValue { saveStopped() } } }
    /// The ask call (e.g. WhatsApp) that was already on when the owner chose "Record now": they
    /// chose to record it, so it doesn't stop that recording.
    var manualAskKey: String?
    /// Checks in a row that found that call gone: after a few it is over, and the next one counts.
    var manualAskGone = 0
    /// An askApps call we asked about and are waiting on (Record / Skip), and its popup.
    var askingCall: DetectedCall?
    var askPanel: PopupPanel?
    /// That call's sound, held in memory until the answer (recordAskedCallsFromStart; see syncHeld).
    var held: HeldCapture?
    /// The question that is up holds the call's sound: its popup said so (the capture was listening
    /// when it was asked). False once the popup closed unanswered: no answer throws it away.
    var askHolds = false
    var askedAt = Date.distantPast
    /// Checks in a row that didn't find the asked call: a call blinks out of the audio list for a
    /// moment (ringing turns into talking, a muted mic), and one miss must not take the question away.
    var askMissed = 0
    /// A check of the call being recorded is running off the main thread.
    var checking = false
    /// The recording's free-space check (RecordingSpace): when it last ran, one is running, and
    /// whether this recording has warned already.
    var spaceCheckedAt: TimeInterval = 0
    var checkingSpace = false
    var spaceWarned = false
    var processingName: String?
    var busy = false
    /// The app sharing the screen while the REC badge is hidden for it (ScreenShare), or nil.
    var badgeHiddenFor: String?
    /// When the first scan since then found no share: the badge is back only after a second one.
    var badgeShareGoneAt: Date?
    var detecting = false
    /// Meeting address found when the recording started (kept, so the stop doesn't re-ask the browser).
    var currentMeetingURL = ""
    /// The Contacts card of the person on a WhatsApp/FaceTime call, looked up once when it starts.
    var currentContact: [String: Any]?
    /// The people on the calendar event the call matched (meta.json's "invitees"), once known.
    var currentInvitees: [[String: String]] = []
    /// The domains of the owner's own addresses on that event (meta.json's "ownerDomains").
    var currentOwnerDomains: [String] = []
    /// That event's title, once known: the call's title in meta.json instead of a window title or an address.
    var currentEventTitle = ""
    /// That event's own key (MeetingJoin.key), once known: meta.json's "eventKey", so a rejoin of the
    /// same meeting is told from the next one (CallParts).
    var currentEventKey = ""
    /// That event's start with its meeting links (MeetingJoin.ids), and whether it has a link at all:
    /// meta.json's "eventIDs" and "eventLinked" (CallParts.Identity).
    var currentEventIDs: Set<String> = []
    var currentEventLinked = false
    /// When that event ends: past it, the event no longer tells a rejoin (the next recording finds
    /// none, or the next meeting's).
    var currentEventEnd: Date?
    /// When it starts, and the invitees who said no to it (LateGuest.swift).
    var currentEventStart: Date?
    var currentEventDeclined: Set<String> = []
    /// Whether this call's guests have joined (LateGuest.swift), when that was last looked at, and the
    /// meetings already settled: a guest came, or the card was shown (one card a meeting, rejoined or not).
    var lateGuest: LateGuestWatch?
    var lateGuestLook = Date.distantPast
    var lateGuestDone: Set<String> = []
    /// The calendar was looked at for this recording (startBrief): a rejoin is decided only then.
    var currentEventLooked = false
    /// The owner said this recording is not the same call as an earlier one ("Not the same call").
    var currentSeparate = false
    /// Status checks in a row that found the call quiet, and when (awake clock) the first of them
    /// came back: one slow check or one blip must not end a recording.
    var quietChecks = 0
    var quietSince: TimeInterval?
    /// Whether the owner went on to another meeting in the same browser (MeetingMove).
    var meetingMove = MeetingMove()
    /// The start of the call the owner went on to, in memory while the recording of the one before
    /// is closed: it goes at the front of the next recording, or is thrown away (dropNextHeld)
    /// when none starts by itself by `nextHeldUntil` (awake clock).
    var nextHeld: HeldCapture?
    var nextHeldUntil: TimeInterval = 0
    /// The meeting the owner went on to ("" when not told) and the one they left, for the next
    /// recording if it starts by `until` (awake clock): the window looked at then may be the one left.
    var movedTo: (url: String, left: Set<String>, until: TimeInterval)?
    /// The recording's meeting address was looked for (found or not): whether it is a rejoin is
    /// decided only then. By the calendar alone the next meeting can look like the one before.
    var currentAddressLooked = false
    /// The Zoom meetings the browsers had tabs of when a Zoom app call with no known address began
    /// (meta.json's "zoomTabs"): a tab of another meeting since the call before says this is that one.
    var currentZoomTabs: Set<String> = []
    /// The Zoom meeting last joined from the Join card, and when (takeJoined).
    var joinedZoom: (url: String, at: Date)?
    /// When short calls kept for a rejoin (.short) were last looked at (CallParts.sweepShort).
    var lastShortSweep = Date.distantPast
    /// The first part of this call when the owner left the meeting and came back to it (CallParts):
    /// meta.json's "continues", and the folder that holds `.continued` meanwhile. "" for a call of its own.
    var currentContinues = ""
    /// Which part of the call this recording is (2 for the first rejoin): on the REC badge.
    var currentPart = 1
    /// The call's calendar event was looked for before its meeting address was known (the browser
    /// answered late): looked for again once the address comes (repickEvent).
    var eventPickedWithoutLink = false
    /// macOS was asked for Screen Recording, Microphone, Notifications and Calendar (askPermissions).
    var permissionsAsked = false
    /// A fresh install's "Call Recorder is running" notice, waiting for notifications to be allowed.
    var helloPending = false
    /// When old screen videos were last looked for (deleteVideoAfterDays): at start, then once a day.
    var lastVideoSweep = Date.distantPast
    var sigterm: DispatchSourceSignal?
    /// When the Claude login was last opened (not more than once per hour by itself).
    var lastLoginOpened: Date?
    /// When unanswered "team or private?" questions were last checked for expiry.
    var lastAskSweep = Date.distantPast
    /// The "Where should this call go?" card of each call waiting for an answer (by folder path).
    var askCards: [String: PopupPanel] = [:]
    /// "Send this call?" cards (places that ask every time), and when one was last put up after a restart.
    var sendCards: [String: PopupPanel] = [:]
    var lastSendAsked: [String: Date] = [:]
    /// Counts the notices posted or taken back under each id: a later step (the Ready card closing
    /// unseen) posts its notice again only if nothing else has taken its place since.
    var noteSerials: [String: Int] = [:]
    /// Calls whose type is being changed now (refile.py run): a second click waits for the first.
    var refilesRunning: Set<String> = []
    /// Call folders whose follow-up draft is being opened (a Gmail draft can take a little while): one at a time.
    var followUpsOpening: Set<String> = []
    /// Live Explain / Summarize: how far back the next press listens, and the card a press right
    /// after the last one redoes.
    var lookbacks: [LiveAsk: Lookback] = [:]
    var liveCards: [LiveAsk: PopupPanel] = [:]
    /// When the settings file was last read for shortcuts (a changed shortcut works without opening the menu).
    var shortcutsReadAt: Date?
    /// The join card before calendar meetings (MeetingJoin.swift).
    let meetingJoin = MeetingJoin()
    /// The brief card for the call being recorded (Brief.swift), its helper while it works, and
    /// which run it is (a line from an older run is ignored).
    var briefPanel: PopupPanel?
    /// The brief written ahead (its BriefAhead key) that briefPanel shows, when it shows one outside a recording.
    var briefPanelAhead: String?
    var briefProcess: Process?
    var briefToken: UUID?
    /// Briefs written ahead of calendar meetings (Brief.swift), by event, and the one being written.
    var briefsAhead: [String: BriefAhead] = [:]
    var briefAheadProcess: Process?
    var briefAheadLook = Date.distantPast
    /// Meetings whose brief written ahead failed once and was started again (retryAhead), by key, with
    /// each meeting's end and ids (the same meeting under another key): one more try only, never a loop.
    var briefAheadRetried: [String: (end: Date, ids: Set<String>)] = [:]
    /// The next meeting with someone else on it, for Home and the menu (NextCall.swift), read every 30 s.
    var nextCallFound: NextCall?
    var nextCallLook = Date.distantPast
    var nextCallReading = false
    /// The brief opened by hand from Home or the menu (View brief): closed when the brief shows by itself.
    var nextBriefPanel: PopupPanel?
    /// Which brief written ahead nextBriefPanel shows (BriefAhead.key): the same one shown by itself
    /// then isn't covered (hideBriefDetails), since the owner opened it.
    var nextBriefKey: String?
    /// What each finished ahead brief came to (by its file), for the Next call card.
    var aheadStates: [String: NextCall.Brief] = [:]

    func applicationDidFinishLaunching(_ n: Notification) {
        // Which build, on which macOS, with which AI: the first things a bug report needs.
        let build = (try? String(contentsOf: Config.supportDir.appendingPathComponent("version"), encoding: .utf8))
            .map { String($0.prefix(12)).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "unknown"
        Log.write("CallRecorder starting (pid \(getpid()); build \(build); macOS \(ProcessInfo.processInfo.operatingSystemVersionString))")
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // Through the run loop, never from inside a main-queue block: terminate waits in a nested run
        // loop for the call to be saved, and that loop doesn't run main-queue work queued from inside one.
        term.setEventHandler { RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { NSApp.terminate(nil) } } }
        term.resume()
        sigterm = term
        // A call deleted while a card about it is up: nothing is left to answer.
        NotificationCenter.default.addObserver(forName: DeletionBridge.completed, object: nil, queue: .main) { [weak self] n in
            guard let dir = n.object as? URL else { return }
            MainActor.assumeIsolated { self?.dismissCards(ofDeleted: dir) }
        }
        // One copy only: "Quit & Reopen" after granting Screen Recording, or a double-click,
        // must not leave two recorders racing for the same call.
        // The LaunchAgent copy always wins; any other copy (relaunched by macOS or double-clicked)
        // quits, or is told to quit when the LaunchAgent copy starts.
        let me = getpid()
        let openRequest = Config.supportDir.appendingPathComponent("open-main-window")
        let fromLaunchd = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == Self.agentLabel
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me && !$0.isTerminated }
        if !others.isEmpty {
            if fromLaunchd {
                for o in others {
                    Log.write("stopping another CallRecorder copy (pid \(o.processIdentifier))")
                    if !o.terminate() { o.forceTerminate() }
                }
                // Give a copy that is recording time to save its call before forcing it.
                let pids = others.map(\.processIdentifier)
                for _ in 0..<60 where pids.contains(where: { kill($0, 0) == 0 }) { Thread.sleep(forTimeInterval: 0.5) }
                for o in others where kill(o.processIdentifier, 0) == 0 { o.forceTerminate() }
            } else {
                Log.write("another CallRecorder is already running; this copy quits")
                exit(0)
            }
        } else if !fromLaunchd && launchctlHasJob() {
            // Started by hand while the LaunchAgent is loaded but not running: let launchd own it.
            Log.write("started outside the LaunchAgent; handing over to it")
            if NSApp.activationPolicy() == .regular {
                try? Data().write(to: openRequest, options: .atomic)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["kickstart", "gui/\(getuid())/\(Self.agentLabel)"]
            if (try? p.run()) != nil {
                p.waitUntilExit()
                if p.terminationStatus == 0 { exit(0) }
            }
            Log.write("LaunchAgent not loaded; running this copy")
        }
        try? FileManager.default.createDirectory(at: config.recordingsURL, withIntermediateDirectories: true)
        // Audio copies a live Explain / Summarize left behind when the app last stopped mid-answer.
        try? FileManager.default.removeItem(at: Config.supportDir.appendingPathComponent("explain"))
        LiveSession.removeFeedFile()   // a call's lines left by a quit or crash during a recording
        UNUserNotificationCenter.current().delegate = self
        clearStaleRecordingNotices()
        clearNotification(Self.askNoteID)   // a question from before a restart is gone with it
        // A first run explains the permissions before macOS asks for them: its first step asks
        // (askPermissions). Every other start asks here, as macOS only ever asks once for each.
        let firstRun = !FileManager.default.fileExists(atPath: WelcomeWindow.shownMarker.path)
        if firstRun { meetingJoin.mayAsk = false } else { askPermissions() }
        processor.onChange = { [weak self] name in DispatchQueue.main.async { self?.processingName = name; self?.refreshIcon() } }
        processor.onDone = { [weak self] dir, ok in DispatchQueue.main.async { self?.finished(dir, ok) } }
        processor.onAsk = { [weak self] dir in DispatchQueue.main.async { self?.askWhere(dir) } }
        processor.onDelivery = { [weak self] dir, ok in DispatchQueue.main.async { self?.delivered(dir, ok) } }
        // A call deleted before it was filed: its "Call saved" or "couldn't be filed" notice goes with it.
        processor.onGone = { [weak self] dir in DispatchQueue.main.async { self?.clearNotification(AppController.noteID("filing", dir)) } }
        // A later part joined this call: an ask card for it (where to file) is asked again when it is filed anew.
        processor.onMerged = { [weak self] head in DispatchQueue.main.async { self?.askCards.removeValue(forKey: head.path)?.dismiss() } }
        recoverInterrupted()
        CallParts.tidy(root: config.recordingsURL)   // a first part waiting for a later part that is gone
        sweepShortIfDue()
        announceUpdate()
        // Started again (login, crash restart, update): forget an earlier Quit; keep a pause.
        try? FileManager.default.removeItem(at: Self.quitMarker)
        loadPause()
        loadStopped()
        processor.resumePending(root: config.recordingsURL, autoProcess: config.autoProcess)
        _ = Routing.current()   // where calls go, read once now so the first notice can say it
        refreshIcon()
        // .common: keep detecting (and reporting state to the updater) while a menu is open.
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        applyShortcuts()
        // Share one menu-bar icon with other small menu-bar apps on this Mac, if any run.
        MenuBarGroup.shared.join(id: Bundle.main.bundleIdentifier ?? "callrecorder", name: "Call Recorder", item: statusItem,
                                 status: { [weak self] in self?.groupStatus() ?? ("", "") },
                                 openMenu: { [weak self] in self?.showMenuAtPointer() })
        let explain = UNNotificationAction(identifier: "explain", title: "Explain what was just said", options: [])
        let summarize = UNNotificationAction(identifier: "summarize", title: "Summarize the last minute", options: [])
        let toTeam = UNNotificationAction(identifier: "share-shared", title: "File to team", options: [])
        let mine = UNNotificationAction(identifier: "share-private", title: "Keep private", options: [])
        let unshare = UNNotificationAction(identifier: "refile-private", title: "Make private", options: [])
        let share = UNNotificationAction(identifier: "refile-share", title: "Share with team…", options: [])
        let again = UNNotificationAction(identifier: "file-again", title: "Try again", options: [])
        let leaveOut = UNNotificationAction(identifier: "share-omit", title: "Leave them out and share", options: [])
        let asIs = UNNotificationAction(identifier: "share-shared", title: "Share as is", options: [])
        UNUserNotificationCenter.current().setNotificationCategories(
            [UNNotificationCategory(identifier: "recording", actions: [explain, summarize], intentIdentifiers: [], options: []),
             UNNotificationCategory(identifier: "share", actions: [toTeam, mine], intentIdentifiers: [], options: []),
             UNNotificationCategory(identifier: "send", actions: [], intentIdentifiers: [], options: []),
             UNNotificationCategory(identifier: "share-personal", actions: [leaveOut, asIs, mine], intentIdentifiers: [], options: []),
             UNNotificationCategory(identifier: "filed-private", actions: [share], intentIdentifiers: [], options: []),
             UNNotificationCategory(identifier: "failed", actions: [again], intentIdentifiers: [], options: []),
             UNNotificationCategory(identifier: "filed-team", actions: [unshare], intentIdentifiers: [], options: [])])
        // Calls that were waiting on an answer when the app last stopped.
        for d in askingCalls() { askWhere(d, remind: false) }
        // Once after install (or after the update that brought it): the welcome and setup check.
        WelcomeWindow.cleanLeftovers()
        let requested = FileManager.default.fileExists(atPath: openRequest.path)
        if requested { try? FileManager.default.removeItem(at: openRequest) }
        if firstRun {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.showWelcome() }
        } else if (!fromLaunchd || requested) && NSApp.activationPolicy() == .regular {
            self.showWelcome()
        }
        // Which AI writes the notes, settled once so it can't change by itself when the other one is
        // installed later. With both and no choice yet, the Settings page asks (AI.choiceNeeded).
        // Only one that is installed: a stale Claude Code path keeps Claude unsaved, and the Settings page
        // offers the switch.
        if AI.chosen == nil, !AI.choiceNeeded,
           (AI.provider == .claude && AI.claudeInstalled) || (AI.provider == .openai && AI.codexInstalled) {
            AI.choose(AI.provider)
        }
        // Nothing set up yet (a fresh install): Claude starts on the setup by itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.autoSetUpIfNew() }
    }

    @MainActor lazy var welcome = WelcomeWindow(actions: .init(
        setUp: { [weak self] in self?.setUpWithClaude() },
        setUpFor: { [weak self] id in self?.openSetUp(connecting: id) },
        signIn: { [weak self] in self?.openClaudeLogin(force: true) },
        chooseAI: { [weak self] p in self?.chooseAI(p) },
        openSettings: { [weak self] in self?.openConfig() },
        screenPrefs: { [weak self] in self?.openScreenPrefs() },
        micPrefs: { [weak self] in self?.openMicPrefs() },
        openFolder: { [weak self] in self?.openFolder() },
        openLog: { [weak self] in self?.openLog() },
        openReview: { [weak self] d in self?.openReview(d) },
        openFollowUp: { [weak self] d in self?.openFollowUp(d) },
        retry: { [weak self] d in self?.retry(dir: d) },
        decide: { [weak self] d, choice in self?.decide(d, choice) },
        refile: { [weak self] d, t, choice, done in self?.refile(d, t, choice, done: done) },
        fileAgain: { [weak self] d in self?.fileAgainAfterRedo(d) },
        checkUpdates: { [weak self] in self?.checkUpdates() },
        askPermissions: { [weak self] in self?.askPermissions() },
        askCalendar: { [weak self] in
            guard let self else { return }
            self.meetingJoin.askNow(self.config, force: true)
        },
        record: { [weak self] in self?.manualStart() },
        stop: { [weak self] in self?.manualStop() },
        resume: { [weak self] in self?.resumeAuto() },
        isFiling: { [weak self] d in self?.processor.holds(d) ?? false },
        isRefiling: { [weak self] d in self?.refilesRunning.contains(d.path) ?? false },
        now: { [weak self] in
            guard let self else { return .init() }
            var n = WelcomeWindow.Now(text: self.groupStatus().status, paused: self.paused)
            if case .recording(_, _, let dir, _) = self.state { n.recording = true; n.liveDir = dir }
            return n
        },
        config: { [weak self] in self?.config ?? Config() },
        settingsChanged: { [weak self] in
            self?.reloadShortcutsIfEdited()
            self?.showRecordingTime()
            self?.liveFeedSettingChanged()
        },
        nextCall: { [weak self] in self?.nextCall() },
        showNextBrief: { [weak self] in self?.showNextBrief() },
        setBriefContext: { [weak self] text, n in self?.setBriefContext(text, for: n) },
        joinNextCall: { [weak self] in self?.joinNextCall() }))
    @MainActor @objc func showWelcome() { welcome.show() }

    /// Asks macOS for what the app needs: Notifications, Screen Recording, the Microphone and (for
    /// the Join card and the brief) the calendars. Once per start; macOS itself shows each
    /// question only the first time. At launch, except on a first run: there the welcome window
    /// says what each is for first, and asks from its first step (or when it is left or closed).
    func askPermissions() {
        guard !permissionsAsked else { return }
        permissionsAsked = true
        let hello = helloPending
        helloPending = false
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] ok, _ in
            guard ok, hello else { return }
            DispatchQueue.main.async { self?.sayHello() }
        }
        requestPermissions()
        meetingJoin.askNow(config)
    }

    /// A fresh install: where the icon is, and that it works by itself.
    func sayHello() {
        notify("Call Recorder is running", "It records calls on its own. Its menu-bar icon is a phone with a sound wave; if the notch hides it, press \(config.shortcut("menu")?.label ?? "⌃⌥R") to open its menu.")
    }

    func requestPermissions() {
        if !CGPreflightScreenCaptureAccess() {
            Log.write("screen recording permission missing; requesting")
            CGRequestScreenCaptureAccess()
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in Log.write("microphone permission: \(ok)") }
        case .authorized: break
        default: Log.write("microphone permission denied")
        }
    }

    // MARK: detection loop
    func tick() {
        reloadShortcutsIfEdited()
        _ = Routing.current()   // read again by itself when the settings file changed
        checkReloggedIn()
        expireAsks()
        syncHeld()   // the switch turned off: dropped at once
        writeState()
        suggestTypesIfDue()
        checkUpcomingMeetings()
        deleteOldVideosIfDue()
        sweepShortIfDue()
        if nextHeld != nil, paused || ProcessInfo.processInfo.systemUptime > nextHeldUntil { dropNextHeld() }
        if !suppressedKeys.isEmpty, Date().timeIntervalSince(stoppedSavedAt) >= 60 { saveStopped() }
        notePermissions()
        if paused, let u = pausedUntil, Date() >= u { paused = false; pausedUntil = nil; savePause(); refreshIcon(); Log.write("auto-recording resumed") }
        guard !busy else { return }
        switch state {
        case .idle:
            // While paused, detection still runs as long as a stopped or skipped call is remembered:
            // only to forget it once it is over (see handleIdle), so a call of the same app on when
            // the pause ends is recorded.
            guard !paused || !suppressedKeys.isEmpty, !detecting else { return }
            // Detection may run AppleScript against the browser (slow, or waiting on the
            // first-run Automation prompt): keep it off the main thread.
            detecting = true
            let cfg = config, suppressed = suppressedKeys
            DispatchQueue.global(qos: .userInitiated).async {
                let found = CallDetector.calls(config: cfg, suppressed: suppressed)
                DispatchQueue.main.async { self.detecting = false; self.handleIdle(found) }
            }
        case .recording(let call, let rec, let dir, let started):
            if rec.failure != nil { streamFailed(); return }
            checkSpace(dir: dir, rec: rec)
            checkLateGuest(call: call, rec: rec, dir: dir, started: started)
            guard !checking else { return }
            checking = true
            let cfg = config, address = currentMeetingURL, suppressed = suppressedKeys
            let move = meetingMove, join = meetingJoin
            DispatchQueue.global(qos: .userInitiated).async {
                guard let call else {
                    // A manual recording stops only by hand, or when a call that must be asked about starts.
                    let ask = CallDetector.askAppInCall(CallDetector.audioProcesses(), config: cfg)
                    DispatchQueue.main.async { self.checking = false; self.handleManual(started, interruptedBy: ask) }
                    return
                }
                let st = CallDetector.status(of: call, meetingURL: address, suppressed: suppressed, move: move,
                                             onCalendar: { join.onCalendar($0, service: call.service) }, config: cfg)
                DispatchQueue.main.async { self.checking = false; self.handleRecording(call, started, st) }
            }
        }
    }

    /// A manual recording ("Record now") captures all sound and the mic: it stops when a call
    /// that is recorded only after asking starts (one already on when it began was the owner's choice).
    func handleManual(_ started: Date, interruptedBy ask: (key: String, name: String)?) {
        guard !busy, case .recording(nil, _, _, let s) = state, s == started else { return }
        if manualAskKey != nil && ask?.key != manualAskKey {
            manualAskGone += 1
            if manualAskGone >= 5 { manualAskKey = nil }   // ~10 s without it: that call is over
        } else {
            manualAskGone = 0
        }
        // Only once it has lasted a few checks, as for a recorded call (handleRecording): a ring or
        // a voice note takes the mic and speaker for a moment, and a manual recording never starts
        // again by itself.
        let other = ask.flatMap { $0.key != manualAskKey ? $0.name : nil }
        guard let cut = countInterrupt(seen: other != nil), let other else { return }
        Log.write("manual recording stopped: a \(other) call started")
        notify("Recording stopped", "A \(other) call started, and those are recorded only when you say so.")
        stopRecording(endNow: true, trimLast: cut)   // what the mic took of that call meanwhile is cut off
    }

    /// One check of a recording, with or without an ask app's call beside it: the next count, and
    /// whether the recording stops for it now (interruptChecks sightings in a row, one miss forgiven).
    static func interruptStep(seen: Bool, count: Int, missed: Bool) -> (count: Int, missed: Bool, stop: Bool) {
        if seen { return count + 1 >= interruptChecks ? (0, false, true) : (count + 1, false, false) }
        if count > 0, !missed { return (count, true, false) }   // one miss: still counting
        return (0, false, false)
    }

    /// Seconds to cut off the end of a recording stopped for an ask app's call: the time since it
    /// was first seen (awake clock). Checks of a browser call can each wait seconds on the browser,
    /// so the only cap is a wide one against a clock gone wrong.
    static func interruptTrim(_ since: TimeInterval) -> Double {
        since.isFinite ? max(0, min(since, 60)) : 0
    }

    /// Counts this check (interruptStep). When the recording must stop for that call now: the
    /// seconds of it the mic took while it was being counted, to cut off the files.
    func countInterrupt(seen: Bool) -> Double? {
        let up = ProcessInfo.processInfo.systemUptime
        if seen, interruptSeen == 0 { interruptSince = up - 4 }   // it began up to a check (and a slow check) before
        let step = Self.interruptStep(seen: seen, count: interruptSeen, missed: interruptMissed)
        let since = interruptSince.map { up - $0 } ?? 0
        interruptSeen = step.count
        interruptMissed = step.missed
        if step.count == 0 { interruptSince = nil }
        return step.stop ? Self.interruptTrim(since) : nil
    }

    /// One look at the call being recorded: still on, over, or pushed aside by a call that
    /// must be asked about first.
    func handleRecording(_ call: DetectedCall, _ started: Date, _ st: CallDetector.Status) {
        // The recording this check was for may have stopped (or been replaced) meanwhile.
        guard !busy, case .recording(let now, _, _, let s) = state, now == call, s == started else { return }
        // An ask app's call beside it: the mic would carry the owner's side of a call nobody agreed
        // to record. Only once it has lasted a few checks: WhatsApp takes the mic and speaker for a
        // moment for a voice note or a ring, and that used to end a meeting for good.
        if let cut = countInterrupt(seen: st.interruptedBy != nil), let other = st.interruptedBy {
            Log.write("recording of \(call.service) stopped: a \(other) call started")
            // Not suppressed: once the other call is over, a meeting still going is recorded again
            // by itself (as the same call, when it can be told again: CallParts). Not a call that is
            // itself asked about (a browser with a WhatsApp Web tab): that one is asked about again.
            notify("Recording stopped", "A \(other) call started, and those are recorded only when you say so."
                   + (call.ask ? "" : " If you're still in the \(call.service) call, recording picks it up again once the \(other) call ends."))
            // What the mic took of that call while it was being counted is cut off the files.
            stopRecording(endNow: true, trimLast: cut)
            return
        }
        // A meeting it can tell again: stopped soon after the owner leaves (a rejoin is the same call).
        // One it can't: the longer wait, so a drop doesn't cut it in two.
        let known = canBeToldAgain(call)
        let base = known ? config.stopGraceSeconds : max(config.stopGraceSeconds, config.unknownStopGraceSeconds)
        let grace = st.shortGrace ? min(config.askStopGraceSeconds, base) : base
        let up = ProcessInfo.processInfo.systemUptime
        // Another meeting in the same app: this recording ends where that one began (lastActive
        // stays there while it is being made sure of), and the other is recorded as its own call.
        if meetingMove.check(active: st.active, tabs: st.tabs, open: st.openTabs, helper: st.helper, now: up) {
            if case .recording(_, _, let d, _) = state { Log.call(d, "call ended: \(call.service) (the owner went on to another meeting, \(Int(Date().timeIntervalSince(started))) s total)") }
            // The other call was seen by these checks: one look more and it is recorded, from the
            // sound held since. What this recording took of it meanwhile is cut off.
            // The tail goes with the other call: it may be filed for other people.
            let next = nextHeld
            nextHeld = nil
            let tail = max(0, up - meetingMove.end(now: up))
            next?.keep(last: tail)   // nothing of this call in the next one's
            // (Only when it is sure: a drop with the next meeting's page in front may still be this call.)
            if st.tabs == .gone || st.tabs == .behindTalking, let own = CallParts.Identity.meeting(currentMeetingURL) {
                movedTo = (st.otherMeeting ?? "", meetingMove.rooms.union([own]), up + 60)
            }
            Log.write("moved on: tabs \(st.tabs), meeting process \(meetingMove.helper) -> \(st.helper)")
            stopRecording(endNow: true, trimLast: min(tail, 90)) {
                self.pendingCandidate = call; self.candidateSeen = 1
                self.nextHeld = next
                self.nextHeldUntil = ProcessInfo.processInfo.systemUptime + 15
            }
            return
        }
        if meetingMove.letGo || !meetingMove.unsure(now: up) { dropNextHeld() }
        // Maybe another call's sound: kept in memory from here, for the start of its own recording.
        else if st.active, nextHeld == nil, !paused {
            let h = HeldCapture(key: call.key), cfg = config
            nextHeld = h
            nextHeldUntil = .infinity
            Task { await h.start(pid: call.ownerPID, config: cfg) }
        }
        if st.active, meetingMove.count > 0 {
            CallDetector.forgetTabs()   // made sure of with a new answer, not the same one again
            quietChecks = 0
            quietSince = nil
            return
        }
        if st.active {
            lastActive = Date()
            lastActiveUptime = up
            quietChecks = 0
            quietSince = nil
            return
        }
        // Quiet: counted from the first check that found it so (a slow check isn't quiet time), and
        // only after two checks in a row (one blip of the mic isn't the owner leaving).
        quietChecks += 1
        if quietSince == nil { quietSince = up }
        // On the awake clock: a change of the Mac's clock (or a sleep) is not quiet in the call.
        // Another app in a call by now: the owner went on to that one, no drop to wait out.
        guard quietChecks >= 2, st.otherCall || up - (quietSince ?? up) > grace else { return }
        let ended = "call ended: \(call.service) (quiet for \(Int(up - lastActiveUptime)) s, \(Int(Date().timeIntervalSince(started))) s total)"
        if case .recording(_, _, let d, _) = state { Log.call(d, ended) } else { Log.write(ended) }
        // Said plainly, so the owner knows nothing is recorded now, and what a rejoin does (only
        // when the meeting can be known again, by its address or calendar event: else a rejoin is a
        // call of its own). Not for a call recorded only after asking, nor one too short to keep.
        let long = lastActive.timeIntervalSince(started) >= config.minimumCallSeconds
        if case .recording(_, _, let dir, _) = state, !call.ask, long || known || !currentContinues.isEmpty {
            notify("Recording stopped: the \(call.service) call ended for you",
                   known ? "Nothing more is recorded. If you rejoin soon, the rest is added to this call and filed with it as one."
                         : "Nothing more is recorded.",
                   id: Self.noteID("left", dir))
        }
        stopRecording()
    }

    /// For the auto-updater: it installs a new version only while this says "idle" and is fresh.
    var lastStateWrite = Date.distantPast
    func writeState(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastStateWrite) >= 4 else { return }
        lastStateWrite = Date()
        var s = "idle"
        if case .recording = state { s = "recording" } else if busy || processingName != nil { s = "processing" }
        else if askingCall != nil { s = "asking" }   // no update (and restart) while a call waits on an answer
        else if pendingCandidate != nil { s = "starting" }   // a call was just seen: its recording starts in a moment
        let rec = (try? JSONSerialization.data(withJSONObject: [config.recordingsURL.path])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let json = "{\"state\":\"\(s)\",\"at\":\(Int(Date().timeIntervalSince1970)),\"recordings\":\(rec)}"
        try? json.write(to: Config.supportDir.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
    }

    /// Tell the owner once when an automatic update installed a new version.
    func announceUpdate() {
        let fm = FileManager.default
        // A fresh install has nothing to catch up on: every note it came with counts as shown,
        // also when it has no version file (built from a checkout).
        // (Any welcome marker: an older version's first run counts, its owner is updating.)
        let welcomed = ((try? fm.contentsOfDirectory(atPath: Config.supportDir.path)) ?? [])
            .contains { $0.hasPrefix("welcome-") && $0.hasSuffix("-shown") }
        if WhatsNew.isFresh(seen: WhatsNew.seen(), firstRunDone: welcomed) {
            WhatsNew.markSeen(WhatsNew.load().map(\.id))
        }
        let v = Config.supportDir.appendingPathComponent("version"), seen = Config.supportDir.appendingPathComponent("version.seen")
        guard let now = try? String(contentsOf: v, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !now.isEmpty else { return }
        let before = (try? String(contentsOf: seen, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        try? now.write(to: seen, atomically: true, encoding: .utf8)
        guard let before else {
            // A fresh install: the welcome says it all, so the notes it came with count as shown.
            WhatsNew.markSeen(WhatsNew.load().map(\.id))
            // Said once notifications are allowed (on a first run that is asked a little later).
            if permissionsAsked { sayHello() } else { helloPending = true }
            return
        }
        guard before != now, fm.fileExists(atPath: Config.supportDir.appendingPathComponent("src/.git").path) else { return }
        Log.write("updated to \(now)")
        let fresh = WhatsNew.unseen(WhatsNew.load(), seen: WhatsNew.seen())
        guard !fresh.isEmpty else {
            let subject = now.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            notify("Call Recorder updated", subject.isEmpty ? "A new version was installed." : "New: \(subject)")
            return
        }
        notify("Call Recorder updated: what's new", WhatsNew.summary(fresh), action: "whatsnew")
        // Show the notes once, a moment after starting: not over the first run, not while a call is
        // recorded or filed, and not by switching the page of a window that is open (the
        // notification and the badge on "What's new" keep them).
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, FileManager.default.fileExists(atPath: WelcomeWindow.shownMarker.path),
                  !self.busy, self.processingName == nil, !self.welcome.isOpen else { return }
            if case .idle = self.state { self.welcome.show(activate: false, whatsNew: true) }
        }
    }

    /// What to do with what detection found while nothing is being recorded.
    func handleIdle(_ found: [DetectedCall]) {
        guard !busy, case .idle = state else { return }
        defer { syncHeld() }
        let pick = Self.candidate(found: found, suppressed: suppressedKeys, gone: suppressedGone, misses: Self.askMissesToEnd,
                                  skipped: skippedAsk)
        failedKeys.formIntersection(pick.suppressed)
        suppressedKeys = pick.suppressed
        suppressedGone = pick.gone
        skippedAsk.formIntersection(pick.suppressed)
        // Paused: only that. Nothing is about to start (the updater may go ahead).
        guard !paused else { pendingCandidate = nil; candidateSeen = 0; return }
        let c = pick.call
        if let a = askingCall, a.staleTab, let other = c, other.key != a.key {
            // A meeting tab that may be left over gives way to any other call (a native app's):
            // that one is the call going on, and is recorded as usual. Only once it is seen a second
            // time in a row, like any call that starts: an app taking the mic for a moment (a sound
            // test) doesn't take the question back.
            guard pendingCandidate?.key == other.key else { pendingCandidate = other; candidateSeen = 1; return }
            Log.write("\(a.service) tab: a \(other.service) call started; question taken back")
            dropAsk()
        } else if let a = askingCall {
            switch Self.askStep(seen: c?.key == a.key, missed: askMissed,
                                waited: Date().timeIntervalSince(askedAt), popupUp: askPanel != nil,
                                timeout: config.askTimeoutSeconds) {
            case .keep(let missed):
                askMissed = missed
                if missed > 0 { return }   // gone for a moment: wait before calling it over
            case .over:
                Log.write("\(a.service) call ended before an answer; not recorded")
                dropAsk()
            case .closePopup:
                // The popup doesn't cover the screen for the whole call, but the question stays in
                // the menu until the call ends: an answer that comes late still records the rest.
                Log.write("\(a.service) call: no answer in \(Int(config.askTimeoutSeconds)) s; asking in the menu until it ends")
                askHolds = false
                discardHeld()   // no answer: what was held goes (Record from the menu records from then on)
                askPanel?.dismiss()
                askPanel = nil
                notify("Not recording this \(a.service) call", "To record it, choose Record this \(a.service) call in the Call Recorder menu.",
                       action: "askmenu", id: Self.askNoteID, quiet: true)
                refreshIcon()
                return
            }
        }
        // A call asked about only after a while may blink out of the audio list once while counted.
        if c == nil, pendingCandidate?.ask == true, candidateSeen > 0, candidateSeen < Self.askChecks, !candidateMissed { candidateMissed = true; return }
        candidateMissed = false
        guard let c else { pendingCandidate = nil; candidateSeen = 0; return }
        if pendingCandidate?.key == c.key { candidateSeen += 1 } else { pendingCandidate = c; candidateSeen = 1 }
        // ~4 s of steady mic use; a call recorded only after asking ~16 s: WhatsApp opens the mic and
        // speaker for a few seconds for a voice note or a ring, and those aren't calls to ask about.
        guard candidateSeen >= (c.ask ? Self.askChecks : 2) else { return }
        // While a question is up, nothing starts by itself, even if the asked call now looks like
        // one that needn't be asked about (its WhatsApp Web tab closed, the tab list failed once).
        if c.ask || c.staleTab || askingCall != nil {
            // Recorded only if the owner says so: ask once per call, then wait for the answer.
            guard askingCall == nil else { return }
            dropNextHeld()   // held to be recorded by itself, not for a call that asks
            askingCall = c
            askedAt = Date()
            askMissed = 0
            // Promised in the popup only when it is really listening (its start can fail).
            askHolds = held?.key == c.key && held?.listening == true
            if !askHolds { discardHeld() }
            Log.write("call detected: \(c.service) (asks first) [\(CallDetector.describe())]")
            let why = !c.isBrowser ? "Call Recorder asks before recording \(c.service) calls."
                : c.staleTab
                ? "The browser is using the microphone and has a \(c.service) tab open, but it may be left over from an earlier meeting, so Call Recorder asks first."
                : "WhatsApp Web is open in the same browser, so Call Recorder asks first."
            askPanel = Self.showRecordAsk(service: c.service, detail: Self.askDetail(why, holding: askHolds)) { [weak self] yes in
                self?.answerAsk(record: yes)
            }
            refreshIcon()
            return
        }
        Log.write("call detected: \(c.service) '\(c.title)' [\(CallDetector.describe())]")
        let first = nextHeld?.key == c.key && nextHeld?.listening == true ? nextHeld : nil
        if first != nil { nextHeld = nil }
        startRecording(c, held: first)
    }

    /// Which detected call to act on, given the calls the owner stopped or skipped (`suppressed`).
    /// Those stay suppressed while they are on; another call may start beside them, but never
    /// beside one that is recorded only after asking. Once one is over it is forgotten.
    /// `gone` counts the checks in a row each suppressed call was missing; it is forgotten only
    /// after `misses` of them (a call blinks out of the audio list for a moment). One the owner
    /// skipped when asked (`skipped`) after `skipMisses` at most: a call dialled again a few seconds
    /// later is a new call, and is asked about.
    static let skipMisses = 2
    static func candidate(found: [DetectedCall], suppressed: Set<String>, gone: [String: Int] = [:],
                          misses: Int = 1, skipped: Set<String> = []) -> (call: DetectedCall?, suppressed: Set<String>, gone: [String: Int]) {
        // An ask call hides every other call from detection while it is on: a stopped call may
        // still be going behind it, so nothing is forgotten until the ask call is over too.
        if let a = found.first(where: { $0.ask }) {
            var g = gone
            g[a.key] = nil
            return (suppressed.contains(a.key) ? nil : a, suppressed, g)
        }
        var keep = Set<String>(), g: [String: Int] = [:]
        for k in suppressed {
            if found.contains(where: { $0.key == k }) { keep.insert(k); continue }
            let n = gone[k, default: 0] + 1
            if n < (skipped.contains(k) ? min(misses, skipMisses) : misses) { keep.insert(k); g[k] = n }
        }
        // A meeting tab that may be left over comes after any other call (two browsers come in no
        // set order): the other one is the call going on.
        let next = found.first(where: { !keep.contains($0.key) && !$0.staleTab }) ?? found.first(where: { !keep.contains($0.key) })
        return (next, keep, g)
    }

    enum AskStep: Equatable {
        /// Still waiting on the answer; `missed` checks in a row didn't find the call.
        case keep(missed: Int)
        /// The call is over: take the question back.
        case over
        /// No answer in time: close the popup, keep the question in the menu.
        case closePopup
    }

    /// The "Not recording this call" notice, taken back once the question is answered or over.
    static let askNoteID = "ask"

    /// Checks in a row (2 s apart) without the asked call before it counts as over.
    static let askMissesToEnd = 3

    /// Checks in a row (2 s apart) an ask app's call is seen before the owner is asked about it.
    static let askChecks = 8

    /// Checks in a row (2 s apart) an ask app's call is seen beside a recorded call before that
    /// recording stops for it (~8 s).
    static let interruptChecks = 4

    /// What to do with a question that is up, at one detection check.
    static func askStep(seen: Bool, missed: Int, waited: TimeInterval, popupUp: Bool, timeout: Double) -> AskStep {
        if !seen {
            return missed + 1 >= askMissesToEnd ? .over : .keep(missed: missed + 1)
        }
        if popupUp && waited > timeout { return .closePopup }
        return .keep(missed: 0)
    }

    /// The popup's promise, kept true: with the sound held (recordAskedCallsFromStart) something is
    /// heard before Record, so it says what happens to it.
    static func askDetail(_ why: String, holding: Bool) -> String {
        why + (holding ? " Nothing is saved unless you choose Record; what was said so far is kept in memory and added if you do, and thrown away if you skip or don't answer."
                       : " Nothing is recorded unless you choose Record.")
    }

    /// The call whose sound is held in memory now, or nil: with the setting on and not paused, the
    /// call being asked about while its question holds it (`askHolds`: the popup said so and it
    /// hasn't closed unanswered), or one that will be asked about once it has been seen long enough
    /// (`counting`: still being counted, not yet asked about), so Record covers it from the start.
    /// Not one already asked about and answered or over (no longer counting, no question up), and
    /// nothing else while a question is up.
    static func callToHold(on: Bool, paused: Bool, asking: DetectedCall?, askHolds: Bool,
                           pending: DetectedCall?, counting: Bool) -> DetectedCall? {
        guard on, !paused else { return nil }
        if let a = asking { return askHolds ? a : nil }
        if let p = pending, p.ask || p.staleTab, counting { return p }
        return nil
    }

    /// Starts or drops the held sound to match callToHold. Only while idle: on Record the capture
    /// is handed to the recording (answerAsk) before anything here can see it gone.
    func syncHeld() {
        guard !busy, case .idle = state else { return }
        // Read from the file only while there is a call to hold, so the switch takes effect at once.
        let on = (askingCall != nil || pendingCandidate != nil) && Config.peek().recordAskedCallsFromStart
        let counting = pendingCandidate.map { candidateSeen < ($0.ask ? Self.askChecks : 2) } ?? false
        let want = Self.callToHold(on: on, paused: paused, asking: askingCall, askHolds: askHolds,
                                   pending: pendingCandidate, counting: counting)
        if let h = held, h.key != want?.key { discardHeld() }
        guard held == nil, let w = want else { return }
        let h = HeldCapture(key: w.key)
        held = h
        Log.write("\(w.service) call: holding its sound in memory until you answer (nothing is saved)")
        let cfg = config
        Task { await h.start(pid: w.ownerPID, config: cfg) }
    }

    /// The start of the next call isn't needed (the owner didn't go on to one, or it isn't recorded by itself).
    func dropNextHeld() {
        guard let h = nextHeld else { return }
        nextHeld = nil
        h.discard()
    }

    /// Throws the held sound away (zeroed) at once: Skip, no answer, the call over, Pause, Quit, the switch off.
    func discardHeld() {
        guard let h = held else { return }
        held = nil
        Log.write("discarded \(Int(h.discard())) s heard before an answer")
    }

    /// The owner's answer to "Record this … call?" (from the popup or the menu).
    func answerAsk(record: Bool) {
        guard let a = askingCall else { return }
        // Record: the held sound goes to the recording (dropAsk throws away anything else).
        let keep = record && held?.key == a.key ? held : nil
        if keep != nil { held = nil }
        dropAsk()
        guard case .idle = state, !busy, !paused else {
            if let keep { Log.write("discarded \(Int(keep.discard())) s heard before an answer") }
            return
        }
        guard record else {
            Log.write("\(a.service) call: owner chose Skip")
            failedKeys.remove(a.key)
            suppressedKeys.insert(a.key)   // not asked again until this call is over
            skippedAsk.insert(a.key)
            refreshIcon()
            return
        }
        // The answer may come long after the question: record only if that call is still on.
        busy = true
        let cfg = config
        DispatchQueue.global(qos: .userInitiated).async {
            // The same call, still on. An ask call is recorded as one whatever it looks like now
            // (so it ends soon after it goes quiet, and the next one is asked about again). A meeting
            // tab that may have been left over is a meeting once the owner says so: the usual wait.
            // Looked for a few times, 2 s apart: the click may land on a moment the call blinked out.
            var still: DetectedCall?
            for i in 0..<Self.askMissesToEnd {
                if i > 0 { Thread.sleep(forTimeInterval: 2) }
                still = CallDetector.calls(config: cfg).first { $0.key == a.key }.map { c -> DetectedCall in
                    var c = c
                    if a.ask { c.ask = true }
                    c.staleTab = false
                    return c
                }
                if still != nil { break }
            }
            DispatchQueue.main.async {
                self.busy = false
                guard let still else {
                    if let keep { Log.write("discarded \(Int(keep.discard())) s heard before an answer") }
                    Log.write("\(a.service) call: owner chose Record, but the call had ended; not recorded")
                    self.notify("Not recorded", "The \(a.service) call had already ended.")
                    self.refreshIcon()
                    return
                }
                Log.write("\(a.service) call: owner chose Record")
                self.startRecording(still, held: keep)
            }
        }
    }
    /// The "Record this WhatsApp call?" card: Record or Skip, no × and no countdown. It stays until it
    /// is answered or the controller takes it back (the call ended, no answer for a while: `dismiss`,
    /// which sends no answer).
    static func showRecordAsk(service: String, detail: String, answer: @escaping (Bool) -> Void) -> PopupPanel {
        var c = CardContent(kind: .record)
        c.title = "\(service) call"
        c.body = detail
        c.actions = [CardAction(title: "Record") { answer(true) }, CardAction(title: "Skip") { answer(false) }]
        let p = PopupPanel.show(c, countdown: nil, working: false, closable: false)
        NSSound(named: "Tink")?.play()
        return p
    }

    /// Take the question back (answered, call over, paused).
    func dropAsk() {
        if askingCall != nil { clearNotification(Self.askNoteID) }
        discardHeld()
        askHolds = false
        askingCall = nil
        askMissed = 0
        askPanel?.dismiss()
        askPanel = nil
        refreshIcon()
    }
    @objc func askRecord() { answerAsk(record: true) }
    @objc func askSkip() { answerAsk(record: false) }

    /// "2026-12-13_1430_Google-Meet", in the Mac's time zone. Always Gregorian dates, Latin digits and a
    /// 24-hour clock, whatever the Mac's calendar and language: calls are sorted and dated by this name.
    static func folderName(_ service: String, _ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd_HHmm"
        let safe = service.replacingOccurrences(of: "[^A-Za-z0-9]+", with: "-", options: .regularExpression)
        return "\(f.string(from: date))_\(safe)"
    }

    /// `held`: the call's sound from before Record (answerAsk): the recording starts when it was
    /// first heard, and it goes at the front of the tracks.
    func startRecording(_ call: DetectedCall?, held: HeldCapture? = nil) {
        askPermissions()   // a first run that hasn't reached its permissions step yet: a call won't wait for it
        // Sound still held for a call that turned out to need no question (the one handed in here,
        // if any, was taken out by answerAsk): thrown away now, not kept through the recording.
        discardHeld()
        dropNextHeld()
        // Too little room left to record: a call cut off by a full drive is lost whole.
        let space = RecordingSpace(config), free = RecordingSpace.freeBytes(at: config.recordingsURL)
        spaceWarned = false
        spaceCheckedAt = ProcessInfo.processInfo.systemUptime
        switch space.level(free) {
        case .critical:
            Log.error("not recording: \(free.map { $0 / 1_000_000 } ?? 0) MB free on the recordings drive (lowSpaceStopMB \(space.stopMB))")
            notify("Not recording: the drive is full", "Less than \(space.stopMB) MB is free where calls are saved. Free up space, then record again.")
            if let k = call?.key { holdOffFailed(k) }
            if let held { Log.write("discarded \(Int(held.discard())) s heard before an answer") }
            return
        case .warning:
            warnLowSpace(space, free)
        case .normal: break
        }
        let now = held?.since ?? Date()
        var dir = config.recordingsURL.appendingPathComponent(Self.folderName(call?.service ?? "Manual", now))
        var i = 2
        while FileManager.default.fileExists(atPath: dir.path) {
            dir = config.recordingsURL.appendingPathComponent(Self.folderName(call?.service ?? "Manual", now) + "-\(i)"); i += 1
        }
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            Log.error("could not create \(dir.path): \(error)")
            notify("Call Recorder could not record", "The recordings folder can't be written: \(error.localizedDescription)")
            if let k = call?.key { holdOffFailed(k) }
            if let held { Log.write("discarded \(Int(held.discard())) s heard before an answer") }
            return
        }
        // The line that ties the detection above to every later line tagged with this folder.
        Log.call(dir, "recording \(call.map { "\($0.service) call" } ?? "by hand")")
        let rec = Recorder(dir: dir, config: config)
        rec.onStreamError = { [weak self] _ in DispatchQueue.main.async { self?.streamFailed() } }
        busy = true
        lastActive = Date()
        lastActiveUptime = ProcessInfo.processInfo.systemUptime
        interruptSeen = 0
        interruptSince = nil
        interruptMissed = false
        Task { @MainActor in
            do {
                var meeting: Recorder.Meeting? = nil
                if let c = call, c.isBrowser {
                    // Detected by window title: that title is the window. By tab URL: ask the
                    // browser which window holds that tab, where it is and whether it is in front.
                    let t = c.title, pid = c.ownerPID, cfg = self.config
                    if t.hasPrefix("http") {
                        let w = await Task.detached { CallDetector.meetingWindow(holding: t, pid: pid, config: cfg) }.value
                        meeting = Recorder.Meeting(name: w?.name ?? "", url: t, bounds: w?.bounds, front: w?.front)
                    } else {
                        meeting = Recorder.Meeting(name: t)
                    }
                }
                self.currentMeetingURL = ""
                self.currentContact = nil
                self.currentInvitees = []
                self.currentOwnerDomains = []
                self.currentEventTitle = ""
                self.currentEventKey = ""
                self.currentEventIDs = []
                self.currentEventLinked = false
                self.currentEventEnd = nil
                self.currentEventStart = nil
                self.currentEventDeclined = []
                self.dropLateGuest()
                self.currentEventLooked = false
                self.currentSeparate = false
                self.quietChecks = 0
                self.quietSince = nil
                self.meetingMove = MeetingMove()
                self.currentAddressLooked = call == nil
                self.currentZoomTabs = []
                self.currentContinues = ""
                self.currentPart = 1
                self.eventPickedWithoutLink = false
                // Before capture starts: a folder with sound in it always has a meta.json, so a
                // recording cut off by a crash or a quit is recovered at the next start.
                self.writeMeta(dir: dir, call: call, started: now, ended: nil, offsets: [:])
                try await rec.start(preferPID: call?.ownerPID ?? 0, meeting: meeting, held: held)
                self.noteMicPermission()
                if let c = call, !c.isBrowser, c.ask || c.key.hasPrefix("com.apple.FaceTime") {
                    let title = c.title
                    Task.detached {
                        let who = Self.contactInfo(title)
                        await MainActor.run {
                            guard who != nil, case .recording(_, let r, _, _) = self.state, r === rec else { return }
                            self.currentContact = who
                            self.rewriteMeta(for: rec)   // kept if the app stops before the call does
                        }
                    }
                }
                if let c = call {
                    // After capture has started: this may ask the browser (and, the very first
                    // time, wait on the macOS Automation prompt). Needed only for meta.json, which
                    // is written again once it is known.
                    let cfg = self.config
                    // The Zoom app doesn't say which meeting it is in: the one just joined from the Join card.
                    let moved = c.isBrowser ? self.movedTo.flatMap { ProcessInfo.processInfo.systemUptime < $0.until ? $0 : nil } : nil
                    self.movedTo = nil
                    let joined = c.key.hasPrefix("us.zoom") ? self.takeJoined() : ""
                    Task.detached {
                        let found = c.isBrowser ? Self.meetingURL(c, cfg) : joined
                        // Not the meeting just left, whose tab may be in front for a moment.
                        let left = moved.map { m in CallParts.Identity.meeting(found).map { m.left.contains($0) } ?? found.isEmpty } ?? false
                        let u = left ? moved?.url ?? "" : found
                        let zoomTabs = c.key.hasPrefix("us.zoom") && u.isEmpty ? CallDetector.zoomTabs(cfg) : []
                        await MainActor.run {
                            guard case .recording(_, let r, _, _) = self.state, r === rec else { return }
                            self.currentAddressLooked = true
                            if left, u.isEmpty { self.currentSeparate = true }   // another call, not known which
                            self.currentZoomTabs = zoomTabs
                            if !zoomTabs.isEmpty { self.rewriteMeta(for: rec) }
                            if !u.isEmpty {
                                self.currentMeetingURL = u
                                self.rewriteMeta(for: rec)
                            }
                            // The event is looked for again with the address first, when it was picked
                            // without: that pick may be the meeting before's.
                            if !u.isEmpty, self.eventPickedWithoutLink { self.repickEvent(meetingURL: u, service: c.service, rec: rec) }
                            else { self.linkEarlierPart(rec) }   // the same meeting rejoined: one call
                        }
                    }
                }
                self.state = .recording(call, rec, dir, now)
                if self.config.liveTranscription { self.live.start(dir: dir) }
                self.startLiveFeedIfOn(recorder: rec, dir: dir)
                self.startBrief(dir: dir, rec: rec, call: call)
                self.writeMeta(dir: dir, call: call, started: now, ended: nil, offsets: [:])
                self.notify(call.map { "● Recording this \($0.service) call" } ?? "● Recording",
                            (call == nil ? "Started manually" : self.currentCallTitle(call)) + self.liveHint(" · "),
                            category: "recording", id: Self.noteID("recording", dir))
            } catch {
                Log.callError(dir, "could not start recording: \(error)")
                self.notify("Call Recorder could not record", "\(error.localizedDescription). Check Screen Recording and Microphone permissions.")
                try? FileManager.default.removeItem(at: dir)
                // Not yet handed to the recording (it failed before): thrown away.
                let thrown = held?.discard() ?? 0
                if thrown > 0 { Log.write("discarded \(Int(thrown)) s heard before an answer") }
                if let k = call?.key { self.holdOffFailed(k) }  // don't retry every 2 s for the same call
            }
            self.busy = false
            self.pendingCandidate = nil; self.candidateSeen = 0
            self.refreshIcon()
        }
    }

    /// `endNow`: the call is cut off now (quit, failure, another call), not over since it went quiet.
    /// Seconds kept after the moment a call went quiet (detection looks every ~2 s).
    static let trimMargin: Double = 4
    /// Seconds to cut off the end of an auto-stopped recording: the quiet wait (on the awake clock,
    /// so never the call itself) minus the margin, and never more than the longest wait plus 10 s.
    nonisolated static func tailToTrim(quiet: Double, grace: Double) -> Double {
        guard quiet.isFinite else { return 0 }
        return max(0, min(quiet, grace + 10) - trimMargin)
    }

    /// About once a minute (and at start), off the main thread: short calls kept for a rejoin that
    /// didn't come are deleted (CallParts.sweepShort).
    func sweepShortIfDue() {
        guard Date().timeIntervalSince(lastShortSweep) >= 60 else { return }
        lastShortSweep = Date()
        let root = config.recordingsURL
        DispatchQueue.global(qos: .utility).async {
            let gone = CallParts.sweepShort(root: root)
            if !gone.isEmpty { Log.write("deleted \(gone.count) short call(s) that weren't rejoined: \(gone.joined(separator: ", "))") }
        }
    }

    /// Every 30 s while recording, off the main thread: warns once when space gets low, and stops
    /// the recording early (saved whole, not filed: lowSpace) before the drive is full.
    func checkSpace(dir: URL, rec: Recorder) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !checkingSpace, now - spaceCheckedAt >= 30 else { return }
        checkingSpace = true
        spaceCheckedAt = now
        let space = RecordingSpace(config)
        DispatchQueue.global(qos: .utility).async {
            let free = RecordingSpace.freeBytes(at: dir)
            DispatchQueue.main.async {
                self.checkingSpace = false
                // Still this recording, not stopping already.
                guard !self.busy, case .recording(_, let current, _, _) = self.state, current === rec else { return }
                switch space.level(free) {
                case .critical:
                    Log.callError(dir, "stopping: \(free.map { $0 / 1_000_000 } ?? 0) MB free on the recordings drive (lowSpaceStopMB \(space.stopMB))")
                    self.stopRecording(endNow: true, lowSpace: true)
                case .warning: self.warnLowSpace(space, free)
                case .normal: break
                }
            }
        }
    }

    private func warnLowSpace(_ space: RecordingSpace, _ free: Int64?) {
        guard !spaceWarned else { return }
        spaceWarned = true
        let gb = String(format: "%.1f", Double(free ?? 0) / 1e9)
        Log.write("recordings drive low on space: \(gb) GB free")
        notify("Low on space for recordings", space.stopMB > 0
               ? "\(gb) GB free. Recording stops early, and is saved, if less than \(space.stopMB) MB is left."
               : "\(gb) GB free where calls are saved.")
    }

    /// `lowSpace`: stopped because the drive is nearly full (checkSpace): kept whatever its length,
    /// and not filed by itself (.space-hold) until File now, since filing needs room too.
    func stopRecording(manual: Bool = false, endNow: Bool = false, trimLast: Double = 0, lowSpace: Bool = false, then done: (() -> Void)? = nil) {
        guard !busy, case .recording(let call, let rec, let dir, let started) = state else { done?(); return }
        busy = true
        refreshIcon()   // the REC badge, red icon and timer go now, not once the files are saved
        if manual, let k = call?.key { failedKeys.remove(k); suppressedKeys.insert(k) }
        let stopUptime = ProcessInfo.processInfo.systemUptime
        let auto = call != nil && !manual && !endNow
        // "Recording…" is over: with the Alerts style it would stay on screen after the call.
        clearNotification(Self.noteID("recording", dir))
        dropNextHeld()
        dropLateGuest()   // its email says "I'm on the call"
        // The live transcription stops before the files are finished and trimmed; what it did is kept.
        endLive()
        live.stop()
        stopBrief()
        Task { @MainActor in
            let offsets = await rec.stop()
            // Auto-stops fire after the grace period; the call really ended when the app went quiet.
            let ended = call == nil || manual || endNow ? max(started, Date().addingTimeInterval(-trimLast)) : max(started, self.lastActive)
            // What was recorded during that wait (often the room talking about the call) is cut
            // off the files, keeping a few seconds so the last words aren't clipped.
            // Measured on the awake clock: a sleep or a clock change during the wait must not cut
            // the call itself, and never more than the longest wait plus a little.
            // (trimLast: what another call put on the mic before this one stopped for it.)
            let tail = auto ? Self.tailToTrim(quiet: stopUptime - self.lastActiveUptime,
                                              grace: max(self.config.stopGraceSeconds, self.config.unknownStopGraceSeconds)) : trimLast
            if tail > 1 {
                let cut = await TailTrim.trim(dir: dir, seconds: tail, offsets: offsets)
                Log.call(dir, "cut the last \(Int(tail)) s after the call from \(cut.joined(separator: ", "))")
            }
            self.state = .idle
            self.busy = false
            self.writeMeta(dir: dir, call: call, started: started, ended: ended, offsets: offsets)
            let dur = ended.timeIntervalSince(started)
            let stats = rec.audioStats
            // A later part of a call (the owner rejoined it) is kept however short: it goes with the first part.
            let head = self.currentContinues
            let silent = stats.mic == 0 && stats.system == 0
            // A short call whose meeting is known (not one recorded only after asking): kept a while
            // (.short), not filed, so a rejoin soon after adds to it; else deleted (CallParts.sweepShort).
            let keepShort = call.map { !$0.ask && self.canBeToldAgain($0) } == true && !silent
            let short = !lowSpace && dur < self.config.minimumCallSeconds && call != nil && head.isEmpty
            if short && keepShort {
                Log.call(dir, "call too short (\(Int(dur)) s) to file by itself; kept a while in case it is rejoined")
                FileManager.default.createFile(atPath: dir.appendingPathComponent(".recorded").path, contents: nil)
                FileManager.default.createFile(atPath: dir.appendingPathComponent(".short").path, contents: nil)
            } else if short {
                Log.call(dir, "call too short (\(Int(dur)) s); discarding it")
                try? FileManager.default.removeItem(at: dir)
            } else if silent {
                Log.callError(dir, "no audio captured (mic and system both silent); keeping the folder but not filing it")
                FileManager.default.createFile(atPath: dir.appendingPathComponent(".skipped").path, contents: nil)
                // The first part waited for this one: it is filed without it.
                if !head.isEmpty { self.releaseHead(head, part: dir.lastPathComponent) }
                self.notify("Call recorded without audio", "Check the Microphone permission for Call Recorder.", id: Self.noteID("filing", dir))
            } else {
                // Before .recorded: never seen recorded without the hold that keeps it from filing.
                if lowSpace { FileManager.default.createFile(atPath: dir.appendingPathComponent(".space-hold").path, contents: nil) }
                FileManager.default.createFile(atPath: dir.appendingPathComponent(".recorded").path, contents: nil)
                if lowSpace {
                    // The call goes on: not recorded again until it ends (a new part would stop at once too).
                    if let k = call?.key { self.holdOffFailed(k) }
                    self.notify("Recording stopped: the drive is nearly full", "The call so far (\(Int(dur / 60)) min) is saved. Free up space, then choose File now on Home to file it.",
                                id: Self.noteID("filing", dir))
                    self.refreshIcon()
                    done?()
                    return
                }
                if self.config.autoProcess { self.processor.enqueue(dir) }
                // Filed by itself: the Ready card says so when it is done (the menu bar shows "Filing…"
                // meanwhile). A notification only when the call will wait, saying why.
                let routing = Routing.now(self.config)
                if !self.config.autoProcess || routing.nowhere {
                    // Said here already: the "A call is waiting" notice after it doesn't say it again.
                    // Only when this notice says "nowhere to file": with filing off it says "File now
                    // files it", so a File now that then finds nowhere to file must still say so.
                    if self.config.autoProcess && routing.nowhere { FileManager.default.createFile(atPath: dir.appendingPathComponent(".needs-setup-told").path, contents: nil) }
                    self.notify("Call saved (\(Int(dur / 60)) min)",
                                RoutingSummary.savedNote(autoProcess: self.config.autoProcess, routing: routing),
                                id: Self.noteID("filing", dir))
                }
            }
            self.refreshIcon()
            done?()
        }
    }

    /// Quit, logout, `launchctl bootout` (SIGTERM) or another copy taking over: finish the
    /// recording's files first so the call is not lost.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quit from the Dock icon's menu (Show in Dock): the owner quit, as with Quit in the menu bar
        // (quit()). Only the Dock's own quit event: one with a reason is a logout or restart, and
        // the LaunchAgent copy quitting another copy (terminate()) sends one too.
        if let e = NSAppleEventManager.shared().currentAppleEvent,
           e.eventClass == 0x61657674 /* kCoreEventClass 'aevt' */, e.eventID == 0x71756974 /* kAEQuitApplication 'quit' */,
           e.attributeDescriptor(forKeyword: 0x77687921 /* kAEQuitReason 'why?' */) == nil,
           let pid = e.attributeDescriptor(forKeyword: 0x73706964 /* keySenderPIDAttr 'spid' */)?.int32Value,
           NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock",
           !FileManager.default.fileExists(atPath: Self.quitMarker.path) {
            FileManager.default.createFile(atPath: Self.quitMarker.path, contents: nil)
            forgetStopped = true
            saveStopped()
        }
        guard case .recording = state else { return .terminateNow }
        Log.write("quitting while recording: saving the call first")
        // Timers in the common modes, not the main queue: they fire in the run loop terminate waits
        // in, whatever called it (see the SIGTERM handler).
        if busy {
            // A stop is already saving the files: reply once it is done.
            let wait = Timer(timeInterval: 0.3, repeats: true) { [weak self] t in
                if let self, case .recording = self.state { return }
                t.invalidate()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            RunLoop.main.add(wait, forMode: .common)
        } else {
            stopRecording(endNow: true) { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        let fallback = Timer(timeInterval: 25, repeats: false) { _ in NSApp.reply(toApplicationShouldTerminate: true) }
        RunLoop.main.add(fallback, forMode: .common)
        return .terminateLater
    }

    func applicationWillTerminate(_ n: Notification) {
        liveLines?.end()
        LiveSession.removeFeedFile()
        dropNextHeld()
        discardHeld()
        stopBriefHelpers()
        // A live Explain / Summarize helper runs in a process group of its own: stop it with the app.
        for card in liveCards.values { card.process?.terminate() }
    }

    /// A recording started without the Microphone permission (turned off in System Settings, or
    /// never given): every call would be filed with only the other side. Said once, until it is
    /// allowed again; Home and the setup check show it as long as it lasts.
    func noteMicPermission() {
        let key = "micMissingTold"
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { UserDefaults.standard.removeObject(forKey: key); return }
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        Log.write("recording without the Microphone permission: told the owner")
        notify("Your side of calls isn't recorded",
               "Call Recorder isn't allowed to use the microphone, so calls are recorded with only the other side. Allow it in Settings.",
               action: "settings")
    }

    /// The recording can't go on (the stream stopped, or a file can't be written): save what there is.
    func streamFailed() {
        guard !busy, case .recording(let call, let rec, let dir, _) = state else { return }
        if rec.stoppedByOwner {
            // Stopped from macOS's own screen-recording control: the same as Stop recording.
            Log.call(dir, "recording stopped from macOS's screen-recording control: stopped by hand")
            stopRecording(manual: true)
            return
        }
        let why = rec.failure ?? "the recording stopped by itself"
        Log.callError(dir, "recording failed: \(why)")
        notify("Recording stopped early", "\(why). What was recorded until now is kept.")
        // Not started again while this call goes on: a cause that stays (a full disk) would
        // start, fail and notify again every few seconds.
        if let k = call?.key { holdOffFailed(k) }
        stopRecording(endNow: true)
    }

    /// The LaunchAgent's label (install.sh), also the start of its updater's ("….updater").
    static let agentLabel = "org.callrecorder.app"

    func launchctlHasJob() -> Bool {
        FileManager.default.fileExists(atPath: NSHomeDirectory() + "/Library/LaunchAgents/\(Self.agentLabel).plist")
    }
}

/// The calls the owner stopped or skipped, kept in a file while they go on: "Stop recording" must
/// hold when the app starts again during that call (an update, a crash, launchd), or the call
/// would be recorded again without a word. The app writes the file on every change and again
/// every minute; a start reads it only when it was written in the last few minutes, so a call of
/// the same app on at the next login isn't taken for the stopped one. A call is dropped from it,
/// as before, once detection finds it gone (AppController.candidate). Quit from the menu removes it.
enum StoppedCalls {
    static let file = Config.supportDir.appendingPathComponent("stopped-calls.json")
    /// How old the file may be at a start: a restart takes seconds, the app rewrites it every minute.
    static let fresh: TimeInterval = 10 * 60

    static func encode(keys: Set<String>, skipped: Set<String>, at: Date) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["at": Int(at.timeIntervalSince1970), "keys": keys.sorted(),
                                                     "skipped": skipped.intersection(keys).sorted()] as [String: Any])
    }

    /// What a file written by `encode` holds, when it is fresh at `now`; nothing otherwise (old,
    /// from the future, or not ours). Keys are app ids: short plain text only.
    static func decode(_ data: Data, now: Date) -> (keys: Set<String>, skipped: Set<String>) {
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let at = (j["at"] as? NSNumber)?.doubleValue else { return ([], []) }
        let age = now.timeIntervalSince1970 - at
        guard age >= -60, age <= fresh else { return ([], []) }
        func names(_ v: Any?) -> Set<String> {
            Set((v as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty && $0.count <= 200 }.prefix(20))
        }
        let keys = names(j["keys"])
        return (keys, names(j["skipped"]).intersection(keys))
    }

    /// What is saved of the calls being held off: those the owner stopped or skipped. One whose
    /// recording failed to start (Screen Recording not allowed yet) must be tried again by the
    /// app's next start, not taken for a call the owner stopped.
    static func byOwner(_ suppressed: Set<String>, failed: Set<String>) -> Set<String> {
        suppressed.subtracting(failed)
    }

    static func save(keys: Set<String>, skipped: Set<String>, at: Date = Date(), to url: URL = file) {
        guard !keys.isEmpty, let d = encode(keys: keys, skipped: skipped, at: at) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        PrivateFile.write(d, to: url)
    }

    static func load(from url: URL = file, now: Date = Date()) -> (keys: Set<String>, skipped: Set<String>) {
        guard let d = try? Data(contentsOf: url) else { return ([], []) }
        return decode(d, now: now)
    }
}

extension AppController {
    func saveStopped() {
        stoppedSavedAt = Date()
        // After a Quit by hand nothing is kept: the next start is the owner's, and a call of the
        // same app on by then is another call.
        StoppedCalls.save(keys: forgetStopped ? [] : StoppedCalls.byOwner(suppressedKeys, failed: failedKeys), skipped: skippedAsk)
    }

    /// A call whose recording couldn't start, or broke: held off while it goes on, in memory only.
    func holdOffFailed(_ key: String) {
        failedKeys.insert(key)   // first: suppressedKeys saves when it changes
        suppressedKeys.insert(key)
    }

    /// At start: the calls stopped or skipped just before the app stopped are still held off.
    /// Detection forgets each once it is over (it runs for this even while paused).
    func loadStopped() {
        let kept = StoppedCalls.load()
        guard !kept.keys.isEmpty else { saveStopped(); return }   // (an old file goes)
        suppressedKeys = kept.keys
        skippedAsk = kept.skipped
        Log.write("still not recording \(kept.keys.count) call(s) stopped or skipped before the restart, until they end")
    }
}
