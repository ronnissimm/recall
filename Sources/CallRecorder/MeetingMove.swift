import Foundation

/// Tells that the owner went from the call being recorded straight into another one. The call app
/// (one browser, for two Meet calls) may let go of the microphone for only a moment then, or be
/// replaced by another app: the wait for a quiet call to be over would run the two together.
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
        /// None of the browser's tabs is in it any more, and one is in another meeting.
        case gone
    }

    /// Seconds after the microphone came back in which another meeting's tab in front means that
    /// one took it. Later, the owner may only be looking at the next meeting's page.
    static let afterQuiet: TimeInterval = 10
    /// Checks in a row (about 2 s apart) that must agree. The browser's answers are kept for a few
    /// seconds, so after the first one it must be asked anew (CallDetector.forgetTabs).
    static let checks = 2

    /// The meeting's own tab was seen during this recording: only then does its absence say
    /// anything (the browser's list of tabs may be a few seconds old when the recording starts).
    private(set) var seen = false
    /// When (awake clock) the call last went from quiet to active again.
    private(set) var backAt: TimeInterval?
    private(set) var count = 0
    private var wasQuiet = false

    /// `meeting`: what the recorded call's address names (CallParts.Identity.meeting).
    /// `fronts` asks the browser (slow): only when another meeting's tab is open.
    static func tabs(of meeting: String?, open: [String], fronts: () -> [String]?) -> Tabs {
        guard let meeting else { return .unknown }
        let all = open.compactMap { CallParts.Identity.meeting($0) }
        let other = all.contains { $0 != meeting }
        guard all.contains(meeting) else { return other ? .gone : .unknown }
        guard other, let f = fronts()?.compactMap({ CallParts.Identity.meeting($0) }) else { return .open }
        return !f.contains(meeting) && f.contains { $0 != meeting } ? .behind : .open
    }

    /// Whether what is in front matters at this check: only just after the microphone was let go
    /// (asking means walking every window of the browser).
    func needsFront(now: TimeInterval) -> Bool {
        wasQuiet || count > 0 || backAt.map { now - $0 <= Self.afterQuiet } ?? false
    }

    /// One check of the recording. True: the owner is in another meeting now. While `count` isn't 0
    /// the sound may already be the other meeting's.
    mutating func check(active: Bool, tabs: Tabs, now: TimeInterval) -> Bool {
        if tabs == .open || tabs == .behind { seen = true }
        guard active else {   // quiet: the usual wait decides
            wasQuiet = true
            count = 0
            return false
        }
        if wasQuiet { backAt = now; wasQuiet = false }
        let recent = backAt.map { now - $0 <= Self.afterQuiet } ?? false
        // Its tab open and the microphone held all along: the owner is still in it, whatever is in front.
        let moved = (tabs == .gone && seen) || (tabs == .behind && (recent || count > 0))
        count = moved ? count + 1 : 0
        return count >= Self.checks
    }
}
