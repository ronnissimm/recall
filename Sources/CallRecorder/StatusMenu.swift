import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

/// The menu-bar icon and its menu, and what the menu items do.
extension AppController {
    // MARK: menu bar
    /// What to say, where it is always seen, while macOS doesn't let the app record: the status line
    /// (menu, shared icon, Home) and the icon's tooltip. nil when it may record both sides.
    /// Without Screen Recording nothing is recorded; without the Microphone, only the other side.
    static func permissionProblem(screen: Bool, mic: Bool) -> (status: String, tip: String)? {
        if !screen {
            return ("⚠︎ Not recording calls: allow Screen Recording",
                    "Call Recorder: calls aren't recorded until Screen Recording is allowed. Open this menu and choose Allow Screen Recording…")
        }
        if !mic {
            return ("⚠︎ Not recording your side of calls: allow the Microphone",
                    "Call Recorder: your side of calls isn't recorded until the Microphone is allowed. Open this menu and choose Allow Microphone…")
        }
        return nil
    }

    var permissionProblem: (status: String, tip: String)? {
        Self.permissionProblem(screen: screenAllowed, mic: micAllowed)
    }

    /// Every check: a permission given or taken away shows on the icon and the status line at once.
    func notePermissions() {
        let screen = CGPreflightScreenCaptureAccess()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        guard screen != screenAllowed || mic != micAllowed else { return }
        screenAllowed = screen
        micAllowed = mic
        refreshIcon()
    }

    /// One line for the shared menu-bar icon; the alert (recording time) keeps a red icon on screen.
    func groupStatus() -> (status: String, alert: String) {
        switch state {
        case .recording(_, _, _, let started):
            if busy { return ("Saving the call…", "") }   // stopped: the files are being finished
            return ("● Recording \(elapsed(started))", "REC " + elapsed(started))
        case .idle:
            if let a = askingCall { return ("? Record this \(a.service) call?", "") }
            let asks = askingCalls().count
            if asks > 0 { return ("? \(asks) call\(asks == 1 ? "" : "s"): file to team or keep private", "") }
            if !paused, let p = permissionProblem { return (p.status, "") }
            if processingName != nil { return ("Filing a call…", "") }
            return (paused ? "Auto-recording paused" : "Watching for calls", "")
        }
    }

    func refreshIcon() {
        writeState(force: true)   // every state change reaches the updater at once
        MainActor.assumeIsolated { MenuBarGroup.shared.changed() }
        guard let b = statusItem.button else { return }
        let symbol: String
        var tint: NSColor? = nil
        switch state {
        case .recording where busy: symbol = "waveform.badge.magnifyingglass"   // stopped, saving the files
        case .recording: symbol = "record.circle.fill"; tint = .systemRed
        case .idle where paused: symbol = "pause.circle"
        case .idle where permissionProblem != nil: symbol = "exclamationmark.triangle"   // calls aren't recorded
        case .idle where processingName != nil: symbol = "waveform.badge.magnifyingglass"
        default: symbol = "phone.and.waveform"
        }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Call Recorder")
        switch state {
        case .recording where busy: b.toolTip = "Call Recorder: saving the call"
        case .recording: b.toolTip = "Call Recorder: recording" + (liveHint().isEmpty ? "" : " (\(liveHint()))")
        case .idle:
            if paused { b.toolTip = "Call Recorder: auto-recording paused" }
            else if let p = permissionProblem { b.toolTip = p.tip }
            else if processingName != nil { b.toolTip = "Call Recorder: filing a call" }
            else { b.toolTip = "Call Recorder: watching for calls" + (config.shortcut("menu").map { " (\($0.label) opens this menu)" } ?? "") }
        }
        if let tint, let img {
            let cfg = NSImage.SymbolConfiguration(paletteColors: [tint])
            b.image = img.withSymbolConfiguration(cfg)
            b.image?.isTemplate = false
        } else {
            b.image = img
            b.image?.isTemplate = true
        }
        showRecordingTime()
        if statusItem.menu == nil {
            let m = NSMenu()
            m.delegate = self
            statusItem.menu = m
        }
    }

    /// While recording: "REC 12:34" in red beside the icon and on the corner badge (unless the
    /// settings turn the badge off); otherwise neither. Called every second by main.swift's timer.
    func showRecordingTime() {
        // Stopped and saving the files (busy): the call is no longer recorded, so the badge goes.
        guard case .recording(_, _, _, let started) = state, !busy else {
            statusItem.button?.title = ""
            badgeHiddenFor = nil
            badgeShareGoneAt = nil
            MainActor.assumeIsolated { RecordingBadge.hide() }
            return
        }
        // A rejoined meeting: the same call, its next part (CallParts).
        let text = "REC " + elapsed(started) + (currentPart > 1 ? " · part \(currentPart)" : "")
        let size = NSFont.menuBarFont(ofSize: 0).pointSize
        statusItem.button?.attributedTitle = NSAttributedString(string: " " + text, attributes: [
            .foregroundColor: NSColor.systemRed,
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold),
        ])
        // Switched off: gone, and nothing more to say about a share.
        guard config.recordingBadge else {
            badgeHiddenFor = nil
            badgeShareGoneAt = nil
            MainActor.assumeIsolated { RecordingBadge.hide() }
            return
        }
        // Hidden while the screen is shared, so it can't show in the share even where the sharing app
        // ignores macOS's request to leave it out; back when the share ends. One scan that misses the
        // share doesn't bring it back: a second one must, at least half a second later (this runs
        // every second, and now and then twice in a row).
        if let s = ScreenShare.app() {
            if s != badgeHiddenFor { Log.write("REC badge: hidden while \(s) shares the screen") }
            badgeHiddenFor = s
            badgeShareGoneAt = nil
        } else if badgeHiddenFor != nil {
            if let gone = badgeShareGoneAt {
                if Date().timeIntervalSince(gone) >= 0.5 {
                    Log.write("REC badge: screen share ended, shown again")
                    badgeHiddenFor = nil
                    badgeShareGoneAt = nil
                }
            } else {
                badgeShareGoneAt = Date()
            }
        }
        let shared = badgeHiddenFor != nil
        MainActor.assumeIsolated {
            if shared {
                RecordingBadge.conceal()   // kept, so it comes back where it was dragged
            } else {
                RecordingBadge.show(text, onClick: { [weak self] in self?.showMenuAtPointer() })
            }
        }
    }

    func elapsed(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    func menuNeedsUpdate(_ m: NSMenu) { fill(m) }

    /// ⌃⌥R: the same menu at the pointer, for when the menu bar is too crowded and the notch hides the icon.
    /// Opened through the run loop: called from a main-queue block (a notification, the shared icon),
    /// the menu would hold up all main-queue work (detection results, saving a call) until it closed.
    func showMenuAtPointer() {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in MainActor.assumeIsolated { self?.popUpMenuAtPointer() } }
    }
    private func popUpMenuAtPointer() {
        // The run loop also runs this inside an open menu's own loop (this one, the icon's or the
        // shared icon's): a second press (or a second "show" from the shared icon) mustn't open
        // another menu over it.
        guard !MainActor.assumeIsolated({ MenuBarGroup.shared.menuOpen }) else { return }
        let m = NSMenu()
        fill(m)
        let before = NSWorkspace.shared.frontmostApplication
        // Counted as an open menu, so a reopen that the activation may bring doesn't show the window.
        MainActor.assumeIsolated { MenuBarGroup.shared.menuOpened(m) }
        // Activating the app brings its open windows forward, so the main window, left open behind
        // other apps, would come up with the menu. It steps aside while the menu is open.
        let shown = MainActor.assumeIsolated { welcome.timesShown }
        let aside = MainActor.assumeIsolated { welcome.stepAside(appActive: NSApp.isActive) }
        NSApp.activate(ignoringOtherApps: true)   // so the arrow keys and Return work in it
        m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)   // returns when the menu closes
        MainActor.assumeIsolated { MenuBarGroup.shared.menuClosed(m) }
        if aside { MainActor.assumeIsolated { welcome.stepBack() } }
        // Give the keyboard back to the call (Zoom, the browser) unless a menu item opened something:
        // another app, or our own window, which would go straight behind the other app's again.
        // Queued, so an item that shows the window from the main queue (Change type…) has done it by now.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let b = before else { return }
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if WelcomeWindow.givesKeyboardBack(toOther: b.processIdentifier != getpid(), ourAppInFront: front == getpid(),
                                                   windowShown: self.welcome.timesShown != shown) { b.activate() }
            }
        }
    }
    func menuWillOpen(_ m: NSMenu) { MainActor.assumeIsolated { MenuBarGroup.shared.menuOpened(m) } }
    func menuDidClose(_ m: NSMenu) { MainActor.assumeIsolated { MenuBarGroup.shared.menuClosed(m) } }

    /// Opening the app again from Finder or Spotlight: its window (not the menu too).
    /// Newer macOS also sends this "reopen" when the menu-bar icon is clicked, so a reopen that
    /// comes with one of our menus opening, or with the pointer on our icon, is that click: the
    /// menu alone answers it. The menu can open a moment after the reopen arrives, so the window
    /// waits that moment before it shows.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let at = ProcessInfo.processInfo.systemUptime
        let click = MainActor.assumeIsolated { MenuBarGroup.shared.reopenIsMenuClick(at: at) }
        let facts = MainActor.assumeIsolated { MenuBarGroup.shared.reopenFacts(at: at) }
        Log.write("reopen (windows visible: \(flag)): \(facts)")
        if click { Log.write("reopen: a menu-bar click, no window"); return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if MenuBarGroup.shared.reopenIsMenuClick(at: at) { Log.write("reopen: a menu-bar click, no window"); return }
                self.showWelcome()
            }
        }
        return false
    }

    func fill(_ m: NSMenu) {
        m.removeAllItems()
        config = Config.load()   // settings edits take effect without a reload item
        applyShortcuts()
        let tf = DateFormatter(); tf.timeStyle = .short; tf.dateStyle = .none
        let status: String
        switch state {
        case .recording where busy: status = "Saving the call…"
        case .recording(let c, _, _, let started): status = "● Recording \(c?.service ?? "(started by hand)") · \(elapsed(started))"
        case .idle:
            if paused { status = pausedUntil.map { "Auto-recording paused until \(tf.string(from: $0))" } ?? "Auto-recording paused" }
            else { status = permissionProblem?.status ?? "Watching for calls" }
        }
        m.addItem(withTitle: status, action: nil, keyEquivalent: "")
        // Where calls go, as the pipeline works it out (or, until it has said, as the settings say).
        let routing = Routing.now(config)
        if let p = processingName { m.addItem(withTitle: routing.notion ? "Filing \(p) to Notion…" : "Filing \(p)…", action: nil, keyEquivalent: "") }
        // Problems that stop it working, each with the one click that fixes it.
        if !CGPreflightScreenCaptureAccess() { m.addItem(item("⚠︎ Allow Screen Recording…", #selector(openScreenPrefs))) }
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized { m.addItem(item("⚠︎ Allow Microphone…", #selector(openMicPrefs))) }
        if signedOutCalls().count > 0 {
            m.addItem(item("⚠︎ \(AI.cli) is signed out: Sign in…", #selector(signInClicked)))
        } else if FileManager.default.fileExists(atPath: Config.supportDir.appendingPathComponent("claude-signin-warning.txt").path) {
            m.addItem(item("⚠︎ \(AI.cli) sign-in ends soon: Sign in again…", #selector(signInClicked)))
        }
        let asks = askingCalls()
        if !asks.isEmpty {
            m.addItem(.separator())
            for d in asks.prefix(5) {
                let a = askInfo(d)
                let it = NSMenuItem(title: "? File to the team: \(a.title)", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                if !a.line.isEmpty { let l = NSMenuItem(title: a.line, action: nil, keyEquivalent: ""); l.isEnabled = false; sub.addItem(l) }
                let personal = PersonalRemarks.list(d)
                let choices = personal.isEmpty ? [("File to team", "shared"), ("Keep private", "private")]
                    : [("Leave the personal remarks out and share", "omit"), ("Share as is", "shared"), ("Keep private", "private")]
                for (t, c) in choices {
                    let x = item(t, #selector(shareChosen(_:))); x.representedObject = (d, c); sub.addItem(x)
                }
                it.submenu = sub
                m.addItem(it)
            }
        }
        let fm = FileManager.default
        let sends = ((try? fm.contentsOfDirectory(at: config.recordingsURL, includingPropertiesForKeys: nil)) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent(".send-ask.json").path) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        if !sends.isEmpty {
            m.addItem(.separator())
            for d in sends.prefix(5) {
                let x = item("? Send this call: \(Self.callName(d))…", #selector(sendAskClicked(_:)))
                x.representedObject = d
                m.addItem(x)
            }
        }
        if !Config.problem.isEmpty { m.addItem(item("⚠︎ " + Config.problem + "…", #selector(openConfig))) }
        if routing.nowhere {
            m.addItem(item("⚠︎ Nowhere to file calls yet: they wait. Set up with \(AI.name)…", #selector(setUpWithClaude)))
        } else if !config.autoProcess {
            m.addItem(item("⚠︎ Filing is off: calls wait. Edit settings…", #selector(openConfig)))
        }
        m.addItem(.separator())
        // The next meeting with someone else on it: Join and its brief (NextCall.swift).
        if let next = nextCallMenu() { m.addItem(next) }
        if case .recording = state, busy {
            // Stopped, the files are being finished: nothing to explain, stop or start meanwhile.
        } else if case .recording = state {
            if currentPart > 1 {
                // Said in words: this recording is the rest of a call recorded before, not a new one.
                let l = NSMenuItem(title: "You rejoined: part \(currentPart) of the same call, filed with it as one", action: nil, keyEquivalent: "")
                l.isEnabled = false
                m.addItem(l)
                // Taken for the same meeting by mistake (one link used for two meetings): a call of its own.
                m.addItem(item("Not the same call: file this one by itself", #selector(notTheSameCall)))
            }
            m.addItem(item("Live transcript…", #selector(openLivePanel)))
            // The live feed (Settings → Recording): paused or resumed for this call only.
            if config.liveFeed || liveFeedOn {
                m.addItem(item(liveFeedOn ? "Pause the live feed for this call" : "Resume the live feed", #selector(toggleLiveFeed)))
            }
            let ex = item("Explain what was just said", #selector(explainClicked))
            config.shortcut("explain")?.apply(to: ex)
            m.addItem(ex)
            let su = item("Summarize the last minute (again: 2, 4… min)", #selector(summarizeClicked))
            config.shortcut("summarize")?.apply(to: su)
            m.addItem(su)
            m.addItem(item("Stop recording", #selector(manualStop)))
        } else {
            if let a = askingCall {
                m.addItem(item("● Record this \(a.service) call", #selector(askRecord)))
                m.addItem(item("Skip this \(a.service) call", #selector(askSkip)))
                m.addItem(.separator())
            }
            m.addItem(item("Record now", #selector(manualStart)))
            if paused {
                m.addItem(item("Resume auto-recording", #selector(resumeAuto)))
            } else {
                let pause = NSMenuItem(title: "Pause auto-recording", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for (t, secs) in [("For 1 hour", 3600.0), ("For 3 hours", 3 * 3600.0), ("Until tomorrow 8:00", -1.0), ("Until I resume", 0.0)] {
                    let it = item(t, #selector(pauseFor(_:))); it.representedObject = secs; sub.addItem(it)
                }
                pause.submenu = sub
                m.addItem(pause)
            }
        }
        m.addItem(.separator())
        m.addItem(recentMenu())
        m.addItem(.separator())
        // Everything else (settings, shortcuts, updates, the log) is in the window.
        m.addItem(item("Suggest a feature…", #selector(showSuggest)))
        m.addItem(item("Report a bug…", #selector(showReportBug)))
        let open = item("Open Call Recorder…", #selector(showWelcome))
        open.keyEquivalent = ","
        m.addItem(open)
        let q = item("Quit Call Recorder", #selector(quit))
        q.toolTip = "It starts again at login."
        m.addItem(q)
    }

    func recentMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Recent calls", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(at: config.recordingsURL, includingPropertiesForKeys: nil)) ?? [])
            // A later part of a call the owner rejoined (.merged) is that call: no line of its own.
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("meta.json").path)
                && !fm.fileExists(atPath: $0.appendingPathComponent(".merged").path)
                && !fm.fileExists(atPath: $0.appendingPathComponent(".short").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(10)
        for d in dirs {
            let has = { (n: String) in fm.fileExists(atPath: d.appendingPathComponent(n).path) }
            // The same state Home shows (CallState): retrying until the last try failed too.
            let state = CallState.of(d, autoProcess: config.autoProcess, filing: { self.processor.holds($0) })
            let title = Self.callName(d)
            let it = NSMenuItem(title: "\(Self.menuTag(state)) \(title)", action: nil, keyEquivalent: "")
            let calls = NSMenu()
            if let why = Self.menuWhy(state) {
                let l = NSMenuItem(title: why, action: nil, keyEquivalent: ""); l.isEnabled = false; calls.addItem(l)
            }
            if state.isFiled {
                let notion = (try? JSONSerialization.jsonObject(with: Data(contentsOf: d.appendingPathComponent("result.json"))) as? [String: Any])
                    .flatMap { $0["notion_url"] as? String }.flatMap(Self.notionURL)
                let note = Self.noteLink(d)
                if notion != nil || note == nil {
                    let n = item("Open in Notion", #selector(openCall(_:))); n.representedObject = d; calls.addItem(n)
                }
                if note != nil {
                    let n = item("Open note", #selector(openNote(_:))); n.representedObject = d; calls.addItem(n)
                }
            }
            // Its follow-up email draft, as on Home and the Ready card: opened only on this click.
            if state.isFiled && config.followUpOpenIn != "off" && has("followup.json") {
                let f = item("Open follow-up email draft", #selector(openFollowUpClicked(_:))); f.representedObject = d; calls.addItem(f)
            }
            if has("transcript.json") || has("screen.mp4") {
                let w = item("Watch with transcript", #selector(watchCall(_:))); w.representedObject = d; calls.addItem(w)
            }
            let f = item("Open folder", #selector(openCallFolder(_:))); f.representedObject = d; calls.addItem(f)
            switch state {
            case .failed:
                let r = item("Try filing again", #selector(retry(_:))); r.representedObject = d; calls.addItem(r)
            case .retrying where !processor.holds(d):
                // Between tries (not while one runs): now, instead of at the next try by itself.
                let r = item("Try filing again", #selector(retry(_:))); r.representedObject = d; calls.addItem(r)
            case .manual:
                // Filing is off: nothing files it by itself.
                let r = item("File this call now", #selector(retry(_:))); r.representedObject = d; calls.addItem(r)
            case .signedOut:
                calls.addItem(item("Sign in…", #selector(signInClicked)))
            case .waitingSetup:
                calls.addItem(item("Choose where calls go…", #selector(showSettings)))
            default:
                break
            }
            it.submenu = calls
            sub.addItem(it)
        }
        if dirs.isEmpty { sub.addItem(withTitle: "No calls yet", action: nil, keyEquivalent: "") }
        sub.addItem(.separator())
        sub.addItem(item("Open recordings folder", #selector(openFolder)))
        parent.submenu = sub
        return parent
    }

    /// The mark before a call in Recent calls.
    nonisolated static func menuTag(_ state: CallState) -> String {
        switch state {
        case .filed, .duplicate, .kept, .notFiled: return "✓"
        case .asking: return "?"
        case .failed: return "✗"
        case .retrying: return "↻"
        case .signedOut, .waitingSetup: return "⚠︎"
        case .skipped: return "–"
        case .filing, .manual, .waitingOther: return "…"
        case .recording, .interrupted, .waitingPart: return "●"
        }
    }

    /// Why a call waits, as the first line of its submenu (as Home's badge says it); nil for the rest.
    nonisolated static func menuWhy(_ state: CallState) -> String? {
        switch state {
        case .signedOut: return "\(AI.cli) is signed out: filed by itself once you sign in"
        case .waitingSetup: return "Nowhere to file calls yet: filed by itself once there is"
        case .retrying: return "Filing failed; it tries again by itself"
        case .waitingPart: return "You rejoined: filed with the rest as one call when it ends"
        default: return nil
        }
    }

    @objc func openFollowUpClicked(_ s: NSMenuItem) {
        if let d = s.representedObject as? URL { openFollowUp(d) }
    }

    func item(_ t: String, _ a: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: a, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc func manualStart() {
        guard !busy, case .idle = state else { return }
        // Calls stopped or skipped earlier stay that way after this recording.
        dropAsk()
        manualAskKey = CallDetector.askAppInCall(CallDetector.audioProcesses(), config: config)?.key
        manualAskGone = 0
        // Recording an ask call by hand overrides an earlier Skip (or timeout) for it.
        if let k = manualAskKey { suppressedKeys.remove(k); skippedAsk.remove(k) }
        startRecording(nil)
    }
    @objc func manualStop() {
        guard !busy else { return }
        stopRecording(manual: true)
    }
    @objc func pauseFor(_ s: NSMenuItem) {
        let secs = s.representedObject as? Double ?? 0
        paused = true
        if secs > 0 { pausedUntil = Date().addingTimeInterval(secs) }
        else if secs < 0 {
            let cal = Calendar.current
            pausedUntil = cal.date(byAdding: .hour, value: 8, to: cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!)
        } else { pausedUntil = nil }
        savePause()
        // A call seen a moment ago doesn't start now, so it isn't "starting" (that would hold off updates).
        pendingCandidate = nil; candidateSeen = 0
        Log.write("auto-recording paused" + (pausedUntil.map { " until \($0)" } ?? ""))
        if let a = askingCall { Log.write("\(a.service) call: paused before an answer; not recorded"); dropAsk() }
        dropNextHeld()
        discardHeld()   // also a call not asked about yet
        refreshIcon()
    }
    @objc func resumeAuto() { paused = false; pausedUntil = nil; savePause(); Log.write("auto-recording resumed"); refreshIcon() }

    /// A pause survives restarts (an update restarts the app); Quit is remembered until the next start
    /// so the updater doesn't bring back an app its owner turned off.
    static let pauseFile = Config.supportDir.appendingPathComponent("pause.json")
    static let quitMarker = Config.supportDir.appendingPathComponent("user-quit")
    func savePause() {
        if paused {
            try? "{\"until\":\(Int(pausedUntil?.timeIntervalSince1970 ?? 0))}".write(to: Self.pauseFile, atomically: true, encoding: .utf8)
        } else { try? FileManager.default.removeItem(at: Self.pauseFile) }
    }
    func loadPause() {
        guard let d = try? Data(contentsOf: Self.pauseFile),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        let until = (j["until"] as? NSNumber)?.doubleValue ?? 0
        if until > 0 && until <= Date().timeIntervalSince1970 { savePause(); return }
        paused = true
        pausedUntil = until > 0 ? Date(timeIntervalSince1970: until) : nil
        Log.write("auto-recording still paused" + (pausedUntil.map { " until \($0)" } ?? ""))
    }
    @objc func checkUpdates() {
        // Lets this one run look for a new version also when automatic updates are off (the updater
        // uses the marker up: callrec_should_check in scripts/updater-lib.sh).
        let dir = Config.supportDir.appendingPathComponent("updater")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("check-now").path, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "gui/\(getuid())/\(Self.agentLabel).updater"]
        try? p.run()
        notify("Checking for updates", "If there is a new version it installs while no call is recording or filing, and Call Recorder restarts.")
    }
    /// The window's Settings page, where a place to file calls is chosen.
    @MainActor @objc func showSuggest() { welcome.show(suggest: .idea) }
    @MainActor @objc func showReportBug() { welcome.show(suggest: .bug) }
    @MainActor @objc func showSettings() { welcome.show(page: .settings, section: .after) }
    @objc func openFolder() { NSWorkspace.shared.open(config.recordingsURL) }
    @objc func openLog() { NSWorkspace.shared.open(Log.url) }
    @objc func openConfig() { _ = Config.load(); NSWorkspace.shared.open(Config.fileURL) }
    @objc func quit() {
        FileManager.default.createFile(atPath: Self.quitMarker.path, contents: nil)
        // Calls stopped or skipped are forgotten with a Quit by hand (not with an update's restart):
        // a call of the same app on when the app is opened again is another call.
        forgetStopped = true
        saveStopped()
        // Through the run loop: terminate waits for the call to be saved, which needs the main queue running.
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
    }
    @objc func openScreenPrefs() {
        CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
    @objc func openMicPrefs() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }
    @objc func openCall(_ s: NSMenuItem) {
        guard let d = s.representedObject as? URL else { return }
        if let r = try? JSONSerialization.jsonObject(with: Data(contentsOf: d.appendingPathComponent("result.json"))) as? [String: Any],
           let u = r["notion_url"] as? String, let url = Self.notionURL(u) {
            NSWorkspace.shared.open(url); return
        }
        NSWorkspace.shared.open(d)
    }
    @objc func openNote(_ s: NSMenuItem) {
        guard let d = s.representedObject as? URL else { return }
        NSWorkspace.shared.open(Self.noteLink(d) ?? d)
    }
    @objc func openCallFolder(_ s: NSMenuItem) {
        if let d = s.representedObject as? URL { NSWorkspace.shared.open(d) }
    }
    /// The call's video and both audio tracks in step, with the transcript and coaching beside it
    /// (pipeline/review.py writes review.html into the call folder; nothing leaves the Mac).
    @objc func watchCall(_ s: NSMenuItem) {
        if let d = s.representedObject as? URL { openReview(d) }
    }
    /// Builds the call's review page (a snapshot of the folder) and opens it; `show: false` only
    /// rebuilds it, so a page already open in the browser shows the Notion link once reloaded.
    func openReview(_ d: URL, show: Bool = true) {
        // Its stderr is read while it runs (Pipeline.run), so a long one never fills the pipe.
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "review.py", args: [d.path], timeout: 300)
            DispatchQueue.main.async {
                if let r, !r.ok { Log.write("review page failed: \(String(r.errText.suffix(2000)))") }
                guard show else { return }
                NSWorkspace.shared.open(r?.ok == true ? d.appendingPathComponent("review.html") : d)
            }
        }
    }
    @objc func retry(_ s: NSMenuItem) {
        if let d = s.representedObject as? URL { retry(dir: d) }
    }
    func retry(dir d: URL) {
        // File now: the owner made room. Also for the later part a first part waits for (the hold
        // is on that one): filing the first part files it first.
        try? FileManager.default.removeItem(at: d.appendingPathComponent(".space-hold"))
        if let part = CallParts.waitingFor(d) {
            try? FileManager.default.removeItem(at: d.deletingLastPathComponent().appendingPathComponent(part).appendingPathComponent(".space-hold"))
        }
        for n in 1...Processor.maxAttempts { try? FileManager.default.removeItem(at: d.appendingPathComponent(".failed-\(n)")) }
        for n in 1...Processor.maxWaits { try? FileManager.default.removeItem(at: d.appendingPathComponent(".waiting-\(n)")) }
        processor.enqueue(d)
    }
}
