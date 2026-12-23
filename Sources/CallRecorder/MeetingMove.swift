import Foundation

/// Tells that the owner went from the call being recorded straight into another one. The call app
/// (one browser, for two Meet calls) may let go of the microphone for only a moment then, not at
/// all, or be replaced by another app: the wait for a quiet call to be over would run the two
/// together.
struct MeetingMove {
    /// What the browser's tabs say about the meeting being recorded.
    enum Tabs: Equatable {
        /// Can't be told: a native app, a meeting with no code or number in its address, no answer
        /// from the browser.
        case unknown
        /// Its tab is open, and no other meeting's tab is in front.
        case open
        /// Its tab is open (it may say "You left the meeting"), but another meeting's is in front.
        case behind
        /// The same, and the tab in front is the one playing sound: the owner is in that meeting,
        /// not on its waiting page.
        case behindTalking
        /// None of the browser's tabs is in it any more, and one is in another meeting.
        case gone
        /// Its own tab went to a room that is on no calendar: a breakout room of the same call
        /// (Google Meet gives each its own code). The room, as Identity.meeting names it.
        case breakout(String)
    }

    /// Seconds after the microphone came back in which another meeting's tab in front means that
    /// one took it. Later, the owner may only be looking at the next meeting's page.
    static let afterQuiet: TimeInterval = 10
    /// The same for the call app's own process for a meeting being a new one (Zoom).
    static let helperAfterQuiet: TimeInterval = 60
    /// Checks in a row (about 2 s apart) that must agree. The browser's answers are kept for a few
    /// seconds, so after the first one it must be asked anew (CallDetector.forgetTabs).
    static let checks = 2

    /// The meeting's own tab was seen during this recording: only then does its absence say
    /// anything (the browser's list of tabs may be a few seconds old when the recording starts).
    private(set) var seen = false
    /// When (awake clock) the call last went from quiet to active again.
    private(set) var backAt: TimeInterval?
    private(set) var count = 0
    /// Breakout rooms of this call the owner was in: the same call as its main room.
    private(set) var rooms: Set<String> = []
    /// The browser's tabs at the last check that had them.
    private(set) var lastOpen: [String] = []
    /// The process the call app started for this meeting (0: none seen).
    private(set) var helper: pid_t = 0
    /// Quiet checks in a row; one alone is a blip (AirPods connecting, a mic switch).
    private var quiet = 0
    /// When (awake clock) the call was last surely this one, and the same just before it last went quiet.
    private var lastOwn: TimeInterval?
    private var beforeQuiet: TimeInterval?
    /// The move being made sure of began when the microphone was let go, not at the check that saw it.
    private var fromQuiet = false

    /// `own`: what the recorded call's address names (CallParts.Identity.meeting), with its
    /// breakout rooms. `before`: the tabs at the check before. `fronts` asks the browser (slow):
    /// only when another meeting's tab is open. `talking`: a window of the browser shows another
    /// meeting playing sound (CallDetector.otherTalking). `onCalendar`: whether a calendar event
    /// going on now has that address (slow: only when a tab went from one meeting to another).
    static func tabs(of own: Set<String>, open: [String], before: [String] = [], talking: Bool = false,
                     onCalendar: (String) -> Bool = { _ in false }, fronts: () -> [String]?) -> Tabs {
        guard !own.isEmpty else { return .unknown }
        let all = open.compactMap { CallParts.Identity.meeting($0) }
        guard all.contains(where: { own.contains($0) }) else {
            guard all.contains(where: { !own.contains($0) }) else { return .unknown }
            if let url = swapped(own, open: open, before: before), let room = CallParts.Identity.meeting(url),
               room.hasPrefix("meet:"), !onCalendar(url) { return .breakout(room) }
            return .gone
        }
        guard all.contains(where: { !own.contains($0) }), let f = fronts()?.compactMap({ CallParts.Identity.meeting($0) }),
              !f.contains(where: { own.contains($0) }), !f.isEmpty else { return .open }
        return talking ? .behindTalking : .behind
    }

    /// The address the meeting's own tab went to, when that is all that changed among the
    /// browser's tabs since the check before: one of the meeting's went, one other meeting's came.
    static func swapped(_ own: Set<String>, open: [String], before: [String]) -> String? {
        guard open.count == before.count else { return nil }
        var came = open.map(CallDetector.tabBase), went: [String] = []
        for b in before.map(CallDetector.tabBase) {
            if let i = came.firstIndex(of: b) { came.remove(at: i) } else { went.append(b) }
        }
        guard came.count == 1, went.count == 1, let was = CallParts.Identity.meeting(went[0]), own.contains(was),
              let now = CallParts.Identity.meeting(came[0]), !own.contains(now) else { return nil }
        return came[0]
    }

    /// Whether what is in front matters at this check even with no other meeting heard: only just
    /// after the microphone was let go (asking means walking every window of the browser).
    func needsFront(now: TimeInterval) -> Bool {
        quiet > 0 || count > 0 || backAt.map { now - $0 <= Self.afterQuiet } ?? false
    }

    /// The sound may be another meeting's: one is being made sure of, or the microphone was let go
    /// just before (a new Zoom meeting's process can come a while after its sound).
    func unsure(now: TimeInterval) -> Bool {
        count > 0 || backAt.map { now - $0 <= (helper != 0 ? Self.helperAfterQuiet : Self.afterQuiet) } ?? false
    }

    /// The microphone was let go for real (not a blip): what is held since the time before is this
    /// call's own, and a next call starts after this.
    var letGo: Bool { quiet >= 2 }

    /// Where this call ended, once `check` said the owner moved on: before the microphone was let
    /// go, when that was just before, else at the last check that found this meeting.
    func end(now: TimeInterval) -> TimeInterval {
        (fromQuiet ? beforeQuiet : nil) ?? lastOwn ?? now
    }

    /// The other meeting the tabs name, when there is only one it can be: the one in front, else
    /// the only one open.
    static func other(than own: Set<String>, open: [String], fronts: [String]?) -> String? {
        for urls in [fronts ?? [], open] {
            let o = urls.filter { CallParts.Identity.meeting($0).map { !own.contains($0) } ?? false }
            if Set(o.compactMap { CallParts.Identity.meeting($0) }).count == 1 { return o.first }
        }
        return nil
    }

    /// One check of the recording. True: the owner is in another meeting now. While `count` isn't 0
    /// the sound may already be the other meeting's.
    /// `helper`: the call app's process for the meeting it is in (0: none, or not told).
    mutating func check(active: Bool, tabs: Tabs, open: [String] = [], helper now2: pid_t = 0, now: TimeInterval) -> Bool {
        if case .breakout(let room) = tabs { rooms.insert(room) }
        switch tabs {
        case .open, .behind, .behindTalking, .breakout: seen = true
        case .gone, .unknown: break
        }
        guard active else {   // quiet: the usual wait decides
            if quiet == 0, count == 0 { beforeQuiet = lastOwn }
            quiet += 1
            count = 0
            return false
        }
        if quiet >= 2 { backAt = now }
        quiet = 0
        func since(_ limit: TimeInterval) -> Bool { backAt.map { now - $0 <= limit } ?? false }
        // Its tab open and the microphone held all along, and nothing heard from another meeting:
        // the owner is still in it, whatever is in front.
        var moved = (tabs == .gone && seen) || tabs == .behindTalking || (tabs == .behind && (since(Self.afterQuiet) || count > 0))
        var window = Self.afterQuiet
        if helper != 0, now2 != 0, now2 != helper {
            // Another process for the meeting after the sound stopped: another meeting. Without
            // that, only the app's own doing.
            if since(Self.helperAfterQuiet) || count > 0 { moved = true; window = Self.helperAfterQuiet } else { helper = now2 }
        } else if helper == 0 || (now2 == 0 && !since(Self.helperAfterQuiet)) {
            // Gone while the call goes on: not one that lasts as long as the meeting (a screen
            // share's), so its next one says nothing.
            helper = now2
        }
        if moved, count == 0 { fromQuiet = since(window) }
        count = moved ? count + 1 : 0
        // The list from before the move is kept while it is being made sure of.
        if !moved { lastOwn = now; if !open.isEmpty { lastOpen = open } }
        return count >= Self.checks
    }
}
