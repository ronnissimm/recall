import AppKit
import SwiftUI

/// The app's window: Home (what it's doing now and the recent calls) and Settings (how calls are
/// filed, connections, live keys, the check that everything works). The first time, it opens on a
/// one-page first run instead. Opened from the menu, by opening the app again, and once after install.
@MainActor
final class WelcomeWindow: NSObject, NSWindowDelegate {
    /// What the app is doing, for Home's status card.
    struct Now: Equatable {
        var text = ""
        var recording = false
        var paused = false
        /// The folder being recorded into, so only that call shows as "Recording".
        var liveDir: URL? = nil
    }
    struct Actions {
        var setUp: () -> Void
        /// Set up with Claude about one integration (its id in pipeline/integrations.py, or "other").
        var setUpFor: (String) -> Void
        var signIn: () -> Void
        /// The owner picked the AI that writes the notes (Claude Code or Codex).
        var chooseAI: (AI.Provider) -> Void
        var openSettings: () -> Void
        var screenPrefs: () -> Void
        var micPrefs: () -> Void
        var openFolder: () -> Void
        var openLog: () -> Void
        var openReview: (URL) -> Void
        /// Open the call's follow-up email draft (never sends it).
        var openFollowUp: (URL) -> Void
        var retry: (URL) -> Void
        /// "shared" or "private", for a call that asks where it goes.
        var decide: (URL, String) -> Void
        /// Change a call's type (and so where it is filed): pipeline/refile.py run. The answer comes
        /// back on the main thread: done (true) and a line to show.
        var refile: (URL, String, String?, @escaping (Bool, String) -> Void) -> Void
        /// Redo with another AI kept the new notes (redo.py keep reset the folder): file it again now.
        var fileAgain: (URL) -> Void
        var checkUpdates: () -> Void
        /// Ask macOS for Screen Recording, the Microphone, Notifications and the calendars (once).
        var askPermissions: () -> Void
        /// Ask macOS for the calendars now (Settings → Your calendar → Allow…), whatever is switched on.
        var askCalendar: () -> Void
        var record: () -> Void
        var stop: () -> Void
        var resume: () -> Void
        /// The call is queued or being filed right now (from any thread).
        var isFiling: (URL) -> Bool
        /// The call's type or place is being changed right now, wherever that was started (Home,
        /// the Ready card, a notice). Main thread only.
        var isRefiling: (URL) -> Bool
        var now: () -> Now
        /// The settings the app is running with (never Config.load() here: that can rewrite the file).
        var config: () -> Config
        /// A switch here changed the settings file: read it now and show it (the REC badge mid-call).
        var settingsChanged: () -> Void
        /// The next meeting with someone else on it (NextCall.swift), its brief, and Join.
        var nextCall: () -> NextCall?
        var showNextBrief: () -> Void
        /// What the owner adds for that meeting's brief (BriefContext).
        var setBriefContext: (String, NextCall) -> Void
        var joinNextCall: () -> Void
    }
    /// Written when the first run is finished ("Done"): the window then
    /// opens on Home. Closing the window before that doesn't write it, so the first run is back at
    /// the next start.
    static let shownMarker = Config.supportDir.appendingPathComponent("welcome-v3-shown")

    let model: MainModel
    private var window: NSWindow?
    private var timer: Timer?

    /// A voice sample left by an older version (which asked for one here) or a quit mid-recording:
    /// never kept. The owner's voice print is now made by itself from their calls (speakers.py).
    static func cleanLeftovers() {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(atPath: Config.supportDir.path)) ?? [] where f.hasPrefix("voice-sample") {
            try? fm.removeItem(at: Config.supportDir.appendingPathComponent(f))
        }
    }

    /// Open, counting a window that has stepped aside for a menu at the pointer.
    var isOpen: Bool { window?.isVisible == true || steppedAside }
    private var steppedAside = false

    /// Whether the window should leave the screen while a menu opens at the pointer: only when it is
    /// open behind another app (activating ours would bring it forward). When ours is already in
    /// front the user is looking at it, and a minimized one doesn't come up anyway. Only on this
    /// Space and not full screen: putting it back would move it to this Space or leave an empty one.
    nonisolated static func shouldStepAside(visible: Bool, miniaturized: Bool, appActive: Bool,
                                            onThisSpace: Bool = true, fullScreen: Bool = false) -> Bool {
        visible && !miniaturized && !appActive && onThisSpace && !fullScreen
    }

    /// Takes the window off the screen for a menu at the pointer; true when it did.
    func stepAside(appActive: Bool) -> Bool {
        guard let w = window, Self.shouldStepAside(visible: w.isVisible, miniaturized: w.isMiniaturized, appActive: appActive,
                                                   onThisSpace: w.isOnActiveSpace, fullScreen: w.styleMask.contains(.fullScreen))
        else { return false }
        w.orderOut(nil)
        steppedAside = true
        Log.write("menu at pointer: window kept behind other apps")
        return true
    }

    /// Times the window was asked for in front, so a menu at the pointer can tell that its item did.
    private(set) var timesShown = 0

    /// After a menu at the pointer: whether the app used before gets the keyboard back.
    nonisolated static func givesKeyboardBack(toOther: Bool, ourAppInFront: Bool, windowShown: Bool) -> Bool {
        toOther && ourAppInFront && !windowShown
    }

    /// After that menu: back behind the other apps' windows, unless a menu item showed it meanwhile.
    func stepBack() {
        steppedAside = false
        guard let w = window, !w.isVisible else { return }
        w.orderBack(nil)
    }

    init(actions: Actions) {
        model = MainModel(actions: actions)
        super.init()
        model.finishFirstRun = { [weak self] in self?.finishFirstRun() }
    }

    /// activate false: in front, but without taking the keyboard from what the user is doing
    /// (the notes after an update), and without starting the setup check.
    /// whatsNew: open "What's new" over Home (not in the first run, which is shown instead).
    /// section: the part of Settings to open on (with page .settings).
    /// suggest: open Suggest a feature or Report a bug over the window (the menu bar's items).
    func show(page: MainModel.Page? = nil, section: SettingsSection? = nil, activate: Bool = true, whatsNew: Bool = false, suggest: SuggestKind? = nil) {
        model.firstRun = !FileManager.default.fileExists(atPath: Self.shownMarker.path)
        if let page { model.page = page }
        if let section { model.settingsSection = section }
        if whatsNew && !model.firstRun { model.page = .home }
        model.refresh()
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 580),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "Call Recorder"
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentMinSize = NSSize(width: 680, height: 480)
            let host = NSHostingController(rootView: MainView(model: model))
            host.sizingOptions = []
            w.contentViewController = host
            w.setContentSize(NSSize(width: 780, height: 580))
            w.center()
            window = w
        }
        if activate {
            timesShown += 1
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFrontRegardless()
        }
        // While it's open and visible: the status, the calls and the permissions stay current.
        timer?.invalidate()
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.occlusionState.contains(.visible) == true else { return }
                self.model.refresh()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // Once the window is on screen: a sheet asked for before its window exists may not show.
        // Not over the change-type card: the notes wait (the Settings badge keeps them) until next time.
        if whatsNew && !model.firstRun && model.refileAsk == nil && !model.suggestOpen { DispatchQueue.main.async { self.model.whatsNewOpen = true } }
        if let suggest { DispatchQueue.main.async { self.model.openSuggest(suggest) } }
        // The full check (Claude, Notion, databases) takes a while: on the first run, the first time
        // the window opens after a launch, and when it is older than ten minutes. "Check again" any time.
        if activate && (model.firstRun || model.page == .settings || model.checkIsStale) { runCheck() }
    }

    /// The setup check (pipeline/doctor.py and the Mac's permissions), when the window is open.
    func runCheck() {
        guard isOpen else { return }
        model.runCheck()
    }

    private func finishFirstRun() {
        try? Data().write(to: Self.shownMarker)
        model.firstRun = false
        // Nowhere to file calls yet: Settings, where that is chosen; otherwise Home.
        model.page = model.setup.done ? .home : .settings
        if !model.setup.done { model.settingsSection = .after }
        if model.page == .settings && model.checkIsStale && !model.checking { model.runCheck() }
        model.actions.askPermissions()   // skipped before the permissions step asked: it can't record without them
    }

    func windowWillClose(_ n: Notification) {
        // Closed before the end of the first run: not marked as shown, so it opens again at the
        // next start (only Done ends it). The app still has to be able to record.
        if model.firstRun { model.actions.askPermissions() }
        timer?.invalidate(); timer = nil
        model.cancelCheck()
    }
}
