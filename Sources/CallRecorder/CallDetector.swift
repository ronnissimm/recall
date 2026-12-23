import AppKit
import CoreAudio
import CoreGraphics

/// A process that CoreAudio reports as using audio right now.
struct AudioProcess {
    let pid: pid_t
    let bundleID: String
    let input: Bool
    let output: Bool
}

struct DetectedCall: Equatable {
    /// Stable key used to tell whether "the same call" is still going (bundle prefix).
    let key: String
    /// Human name: "Zoom", "Google Meet", ...
    let service: String
    /// Best window title we could see (meeting name), may be empty.
    let title: String
    /// pid of the app that owns the call windows (for picking the display).
    let ownerPID: pid_t
    let isBrowser: Bool
    /// From askApps: record only after the owner says so.
    var ask = false
    /// A browser call found only by a meeting tab's address that no window shows in front: it may
    /// be left over from an earlier meeting. Recorded only after the owner says so too, but not an
    /// ask app: it doesn't hide other calls, and once agreed to it ends after the usual wait.
    var staleTab = false
    /// Found by a tab's address with several meeting tabs open and none of them in front: which
    /// one the call is in is a guess. Its address never names the call (CallFolder.meetingURL):
    /// not its calendar event, not an earlier recording it would be joined to.
    var tabGuessed = false
}

/// Detects video calls without joining them: asks CoreAudio which processes hold
/// the microphone (macOS 14+ per-process audio objects), then maps those processes
/// to known call apps. Browsers count only when a window title looks like a meeting.
enum CallDetector {
    static func audioProcesses() -> [AudioProcess] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }

        let me = ProcessInfo.processInfo.processIdentifier
        var out: [AudioProcess] = []
        for id in ids {
            let pid: pid_t = prop(id, kAudioProcessPropertyPID, default: 0)
            if pid == me || pid == 0 { continue }
            let input: UInt32 = prop(id, kAudioProcessPropertyIsRunningInput, default: 0)
            let output: UInt32 = prop(id, kAudioProcessPropertyIsRunningOutput, default: 0)
            if input == 0 && output == 0 { continue }
            var bundle = stringProp(id, kAudioProcessPropertyBundleID) ?? ""
            if bundle.isEmpty {
                bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            }
            out.append(AudioProcess(pid: pid, bundleID: bundle, input: input != 0, output: output != 0))
        }
        return out
    }

    private static func prop<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, default d: T) -> T {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var v = d
        var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0) }
        return st == noErr ? v : d
    }

    private static func stringProp(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var cf: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &cf)
        guard st == noErr, let s = cf?.takeRetainedValue() else { return nil }
        return s as String
    }

    /// Titles of on-screen and off-screen windows, grouped by owning app pid.
    /// Window names need the Screen Recording permission; without it they are empty.
    static func windowTitles() -> [(pid: pid_t, owner: String, title: String)] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var out: [(pid_t, String, String)] = []
        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let name = w[kCGWindowName as String] as? String, !name.isEmpty else { continue }
            out.append((pid, w[kCGWindowOwnerName as String] as? String ?? "", name))
        }
        return out
    }

    static func match(_ bundle: String, in table: [String: String]) -> (String, String)? {
        // longest prefix wins
        table.filter { bundle.hasPrefix($0.key) }.max { $0.key.count < $1.key.count }.map { ($0.key, $0.value) }
    }

    /// The ask app (WhatsApp, FaceTime…) that is in a call right now: it holds the mic, and for
    /// WhatsApp also plays audio (the mic alone is a voice note being recorded, not a call).
    static func askAppInCall(_ procs: [AudioProcess], config: Config) -> (key: String, name: String)? {
        var mic = Set<String>(), sound = Set<String>(), names: [String: String] = [:]
        for p in procs {
            guard let (key, name) = match(p.bundleID, in: config.askApps) else { continue }
            names[key] = name
            if p.input { mic.insert(key) }
            if p.output { sound.insert(key) }
        }
        // Sound too only for an app that records voice notes (WhatsApp); FaceTime's mic is a call.
        let voiceNotes = Set(names.keys.filter { k in Config.voiceNoteApps.contains { k.hasPrefix($0) || $0.hasPrefix(k) } })
        let inCall = mic.filter { !voiceNotes.contains($0) || sound.contains($0) }
        return inCall.sorted().first.map { ($0, names[$0] ?? $0) }
    }

    /// True when the browser has a tab from browserAskURLs open (WhatsApp Web): the browser's
    /// mic may then belong to that tab, so a browser call is recorded only after asking.
    static func askTabOpen(titles: [String], tabs: [String], config: Config) -> Bool {
        if titles.contains(where: { t in config.browserAskTitles.contains { t.localizedCaseInsensitiveContains($0) } }) { return true }
        return tabs.contains { url in
            config.browserAskURLs.contains { url.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
        }
    }

    /// What detection looks at: which processes use audio, the window titles, which app is
    /// behind a bundle id, and a browser's open tabs. The real one reads the system; tests
    /// build their own.
    struct World {
        var procs: [AudioProcess]
        var titles: [(pid: pid_t, owner: String, title: String)]
        /// pid of the running app whose bundle id starts with this prefix (0: none), given the pid
        /// of the process that holds the mic (0: not known), whose own app wins (see ownerApp).
        var appPID: (String, pid_t) -> pid_t
        /// Addresses of the tabs open in the browser with this pid (may ask the browser: slow).
        var tabs: (pid_t) -> [String]
        /// Addresses of the tabs in front of that browser's windows; nil when it can't be asked
        /// (may ask the browser: slow, so only when a call was found by a tab's address).
        var frontTabs: (pid_t) -> [String]? = { _ in nil }
        /// The process a native call app started for the meeting it is in, by the app's bundle-id
        /// prefix (0: none).
        var meetingHelper: (String) -> pid_t = { _ in 0 }

        static func now() -> World {
            World(procs: audioProcesses(), titles: windowTitles(),
                  appPID: { prefix, holder in
                      let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
                          .map { (bundle: $0.bundleIdentifier ?? "", pid: $0.processIdentifier) }
                      return ownerApp(prefix: prefix, holder: holder, apps: apps, parent: parentPID)
                  },
                  tabs: { pid in NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map(tabURLs) ?? [] },
                  frontTabs: { pid in frontTabURLs(pid: pid) },
                  meetingHelper: { key in meetingHelpers.first { key.hasPrefix($0.key) }.map { helperPID($0.value) } ?? 0 })
        }
    }

    /// The app behind a call, among the running apps whose bundle id starts with `prefix`. Several
    /// can: a browser's installed web apps (com.google.Chrome.app.<id>) and its other channels
    /// (com.google.Chrome.canary). First the app the process holding the mic belongs to (that
    /// process itself, or the app that started it: a browser's helper); then the app whose id is
    /// the prefix itself; then the shortest id. 0: none.
    static func ownerApp(prefix: String, holder: pid_t, apps: [(bundle: String, pid: pid_t)],
                         parent: (pid_t) -> pid_t) -> pid_t {
        let fits = apps.filter { $0.bundle.hasPrefix(prefix) }
        guard let shortest = fits.min(by: { $0.bundle.count < $1.bundle.count }) else { return 0 }
        var p = holder, hops = 0
        while p > 1, hops < 8 {
            if fits.contains(where: { $0.pid == p }) { return p }
            p = parent(p); hops += 1
        }
        return fits.first { $0.bundle == prefix }?.pid ?? shortest.pid
    }

    /// Processes an app runs only while it is in a meeting, a new one for each, by the app's
    /// bundle-id prefix: Zoom's CptHost.
    static let meetingHelpers = ["us.zoom": "CptHost"]

    /// The pid of the running process with this name (0: none, or more than one).
    static func helperPID(_ name: String) -> pid_t {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return 0 }
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 16)
        size = procs.count * stride
        guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return 0 }
        let found = procs.prefix(size / stride).filter { p in
            withUnsafeBytes(of: p.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == name
        }
        return found.count == 1 ? found[0].kp_proc.p_pid : 0
    }

    /// Whether one of the browser's windows (`titles`) shows a meeting playing sound that isn't the
    /// one titled `own`: the browser marks the window whose front tab plays sound ("Meet - Weekly
    /// sync 🔊"). A meeting's waiting page is silent.
    static func otherTalking(titles: [String], own: String, patterns: [String: String]) -> Bool {
        titles.contains { t in
            guard t.range(of: "[\u{1F508}\u{1F509}\u{1F50A}]", options: .regularExpression) != nil else { return false }
            return patterns.keys.contains { t.localizedCaseInsensitiveContains($0) } && plainTitle(t) != plainTitle(own)
        }
    }

    /// A window's title without the browser's mute/sound mark and the space around it.
    static func plainTitle(_ t: String) -> String {
        t.replacingOccurrences(of: "[\u{1F507}\u{1F508}\u{1F509}\u{1F50A}]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// The pid of the process that started this one (0: unknown).
    static func parentPID(_ pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    /// The call to act on now, if any: the first of `calls(config:)`.
    static func detect(config: Config) -> DetectedCall? { calls(config: config).first }

    /// Every call that seems to be happening now, most important first.
    /// An ask app in a call comes first and alone: while it holds the mic nothing else is
    /// recorded automatically, because the mic would carry the owner's side of that call.
    /// May ask the browser for its tabs (AppleScript): call it off the main thread.
    /// `suppressed`: calls the owner stopped or skipped. Whether their meeting tab is in front isn't
    /// asked (it changes nothing while they stay suppressed): they count as possibly left over.
    static func calls(config: Config, suppressed: Set<String> = [], in world: World = .now()) -> [DetectedCall] {
        let procs = world.procs, titles = world.titles
        func appPID(forBundlePrefix prefix: String, holder: pid_t) -> pid_t { world.appPID(prefix, holder) }

        // 1. Apps that are recorded only after asking.
        if let (key, name) = askAppInCall(procs, config: config) {
            let holder = procs.first { $0.input && match($0.bundleID, in: config.askApps)?.0 == key }?.pid ?? 0
            let owner = appPID(forBundlePrefix: key, holder: holder)
            let t = titles.first { $0.pid == owner }?.title ?? ""
            return [DetectedCall(key: key, service: name, title: t, ownerPID: owner, isBrowser: false, ask: true)]
        }
        var out: [DetectedCall] = []
        // 2. Native call apps holding the mic.
        for p in procs where p.input {
            if match(p.bundleID, in: config.askApps) != nil { continue }   // mic only: a voice note
            if config.ignoredApps.keys.contains(where: { p.bundleID.hasPrefix($0) }) { continue }
            // An app that also holds the mic for a voice note (WhatsApp): switched to Record, it is a
            // call only while it plays sound too, as askAppInCall has it.
            if let k = Config.voiceNoteApps.first(where: { p.bundleID.hasPrefix($0) }),
               !procs.contains(where: { $0.output && $0.bundleID.hasPrefix(k) }) { continue }
            if let (key, name) = match(p.bundleID, in: config.callApps), !out.contains(where: { $0.key == key }) {
                let owner = appPID(forBundlePrefix: key, holder: p.pid)
                let t = titles.first { $0.pid == owner }?.title ?? ""
                out.append(DetectedCall(key: key, service: name, title: t, ownerPID: owner, isBrowser: false))
            }
        }
        // 3. Browsers holding the mic with a meeting-looking window or tab (unless switched off).
        for p in procs where p.input && config.browserMode != "off" {
            guard let (key, _) = match(p.bundleID, in: config.browsers), !out.contains(where: { $0.key == key }) else { continue }
            let owner = appPID(forBundlePrefix: key == "com.apple.WebKit" ? "com.apple.Safari" : key, holder: p.pid)
            // No browser app behind it (e.g. a WebKit view in some other app): not a browser call,
            // and other apps' window titles must not be matched.
            guard owner != 0 else { continue }
            let ownerTitles = titles.filter { $0.pid == owner }.map(\.title)
            var found: (title: String, service: String)?
            search: for t in ownerTitles {
                for (pat, service) in config.meetingTitles where t.localizedCaseInsensitiveContains(pat) {
                    found = (t, service); break search
                }
            }
            // The meeting tab may not be the visible tab: look at all open tab URLs.
            let tabs = world.tabs(owner)
            var stale = false, guessed = false
            if found == nil {
                var meetingTabs: [(title: String, service: String)] = []
                for url in tabs {
                    for (pat, service) in config.browserMeetingURLs
                    where url.range(of: pat, options: [.regularExpression, .caseInsensitive]) != nil {
                        meetingTabs.append((url, service)); break
                    }
                }
                // Found only by an open tab's address, which a meeting tab keeps after the meeting ended
                // ("You left the meeting"): unless that tab is in front of its window, the mic may be in
                // use by anything else in that browser, so ask. A tab in front is the one taken, even
                // when an older meeting tab (a launcher tab Zoom leaves behind) comes before it.
                if let first = meetingTabs.first {
                    let fronts = suppressed.contains(key) ? nil : world.frontTabs(owner)
                    let inFront = meetingTabs.first { isFront($0.title, in: fronts) }
                    found = inFront ?? first
                    stale = inFront == nil
                    guessed = inFront == nil && Set(meetingTabs.map { tabBase($0.title) }).count > 1
                }
            }
            guard let found else { continue }
            let ask = config.browserMode == "ask" || askTabOpen(titles: ownerTitles, tabs: tabs, config: config)
            out.append(DetectedCall(key: key, service: found.service, title: found.title, ownerPID: owner, isBrowser: true,
                                    ask: ask, staleTab: stale, tabGuessed: guessed))
        }
        return out
    }

    /// A tab's address without what comes and goes after it (?authuser=…, #…).
    static func tabBase(_ url: String) -> String { String(url.prefix { $0 != "?" && $0 != "#" }) }

    /// The address of the tab a browser call found by its window title is in: the tab in front of
    /// the browser window with that title, when its address is a meeting's on the call's own
    /// service (`patterns`: address pattern → service). "" when that can't be told: no such window,
    /// a browser that doesn't say which tab is in front, or two such windows in different meetings.
    /// Never another meeting tab that happens to be open (one left over from the meeting before):
    /// the address is what the call is known by (its calendar event, a rejoin of the same meeting).
    static func callTabURL(title: String, service: String, patterns: [String: String], in windows: [TabWindow]) -> String {
        // Ignoring the mute/sound badge and the space around it, as Recorder.pickWindow does.
        let norm = plainTitle
        let n = norm(title)
        guard !n.isEmpty else { return "" }
        var named = windows.filter { norm($0.name) == n }
        if named.isEmpty {
            // The system's title for the window may add the browser's own name after the tab's
            // ("… - Google Chrome"): the window(s) whose tab title it starts with, the longest such.
            let starts = windows.filter { w in
                let m = norm(w.name)
                return !m.isEmpty && (n.hasPrefix(m + " - ") || n.hasPrefix(m + " – "))
            }
            let longest = starts.map { norm($0.name).count }.max()
            named = starts.filter { norm($0.name).count == longest }
        }
        let own = patterns.filter { $0.value == service }.keys
        let fronts = named.compactMap(\.front).filter { u in own.contains { isMatch(u, $0) } }
        guard let first = fronts.first, Set(fronts.map(tabBase)).count == 1 else { return "" }
        return first
    }

    /// Whether the tab at `url` is in front of one of the browser's windows (`fronts`, nil: can't
    /// be told), what comes after the address (?authuser=…, #…) aside.
    static func isFront(_ url: String, in fronts: [String]?) -> Bool {
        let base = tabBase(url)
        guard base.hasPrefix("http"), let fronts else { return false }
        return fronts.contains { $0.hasPrefix(base) }
    }

    private static var urlCache: [String: (Date, [String])] = [:]
    private static var frontCache: [pid_t: (Date, [String]?)] = [:]
    /// The next look asks the browser for its tabs again instead of using the last answer.
    /// (Kept as an old answer: it still stands in when the browser doesn't answer.)
    static func forgetTabs() {
        scriptQ.async {
            urlCache = urlCache.mapValues { (min($0.0, Date().addingTimeInterval(-61)), $0.1) }
            frontCache = [:]
        }
    }
    /// NSAppleScript is not thread-safe: every script runs on this one queue.
    private static let scriptQ = DispatchQueue(label: "callrecorder.applescript")

    static func runScript(_ src: String) -> (NSAppleEventDescriptor?, NSDictionary?) {
        scriptQ.sync {
            var err: NSDictionary?
            let d = NSAppleScript(source: src)?.executeAndReturnError(&err)
            return (err == nil ? d : nil, err)
        }
    }

    /// `s` as the inside of an AppleScript string ("…"): backslashes and quotes escaped, and no
    /// line breaks, so text from outside (a tab's address) can't end the string and run as script.
    static func scriptText(_ s: String) -> String {
        s.components(separatedBy: .newlines).joined()
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// URLs of every open tab, via AppleScript (Chromium browsers and Safari; not Firefox).
    /// Cached for 10 s. The first call makes macOS ask the owner to allow automation once.
    static func tabURLs(_ bundle: String) -> [String] {
        if let (t, urls) = scriptQ.sync(execute: { urlCache[bundle] }),
           Date().timeIntervalSince(t) < (urls.isEmpty ? 60 : 10) { return urls }
        guard !bundle.hasPrefix("org.mozilla") else { return [] }
        // At most 5 s, like browserWindows: a busy browser (or one showing a sheet) must not hold up
        // detection, the check of the call being recorded and its stop for the default 2 minutes.
        let src = """
        with timeout of 5 seconds
          tell application id "\(scriptText(bundle))" to get URL of every tab of every window
        end timeout
        """
        let (desc, err) = runScript(src)
        var urls: [String] = []
        if let d = desc, d.numberOfItems > 0 {
            for i in 1...d.numberOfItems {
                guard let w = d.atIndex(i) else { continue }
                if w.numberOfItems == 0, let s = w.stringValue { urls.append(s); continue }
                for j in 0..<w.numberOfItems { if let s = w.atIndex(j + 1)?.stringValue { urls.append(s) } }
            }
        } else if let err {
            Log.write("tab URLs from \(bundle) unavailable: \(err[NSAppleScript.errorMessage] ?? err)")
            // Keep the last list for a while: a passing error must not make an open WhatsApp Web
            // tab (or a meeting tab) look closed.
            if let (t, last) = scriptQ.sync(execute: { urlCache[bundle] }), !last.isEmpty, Date().timeIntervalSince(t) < 300 {
                return last
            }
        }
        scriptQ.sync { urlCache[bundle] = (Date(), urls) }
        return urls
    }

    /// The Zoom meetings (Identity.meeting) open as tabs in the running browsers this app may
    /// already ask: never the reason macOS asks the owner for that permission. Blocking.
    static func zoomTabs(_ config: Config) -> Set<String> {
        var out: Set<String> = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let b = app.bundleIdentifier, match(b, in: config.browsers) != nil, mayAsk(b) else { continue }
            out.formUnion(tabURLs(b).compactMap { CallParts.Identity.meeting($0) }.filter { $0.hasPrefix("zoom:") })
        }
        return out
    }

    /// Whether the owner has already let this app ask that one (Automation), without asking now.
    static func mayAsk(_ bundle: String) -> Bool {
        guard let target = NSAppleEventDescriptor(bundleIdentifier: bundle).aeDesc else { return false }
        return AEDeterminePermissionToAutomateTarget(target, typeWildCard, typeWildCard, false) == noErr
    }

    /// Addresses of the tabs in front of the browser's windows; nil when it couldn't be asked.
    /// Cached for 5 s: while a meeting tab is asked about, detection looks every 2 s, and each look
    /// walks every window and tab of the browser.
    static func frontTabURLs(pid: pid_t) -> [String]? {
        if let c = scriptQ.sync(execute: { frontCache[pid] }), Date().timeIntervalSince(c.0) < 5 { return c.1 }
        let fronts = browserWindows(pid: pid).map { $0.compactMap(\.front) }
        scriptQ.sync { frontCache[pid] = (Date(), fronts) }
        return fronts
    }

    /// One of a browser's windows, as the browser itself describes it (AppleScript).
    struct TabWindow: Equatable {
        /// The window's name: the title of its front tab.
        var name: String
        /// Its place on the screen (points, from the top left of the main display, like the
        /// system's own window list); empty when the browser didn't give it.
        var bounds: CGRect
        /// The addresses of its tabs.
        var tabs: [String]
        /// The address of the tab in front; nil when this browser doesn't say which one is.
        var front: String?
    }

    /// The browser window that holds a call's meeting tab.
    struct MeetingTab: Equatable {
        var name: String
        var bounds: CGRect
        /// The meeting tab is the one in front of that window; nil when the browser doesn't say.
        var front: Bool?
    }

    /// Browsers that don't name their front tab the way the script asks (used on scriptQ only).
    private static var noFrontTab = Set<String>()

    /// Every window of the browser with its name, place, tab addresses and front tab (Chromium
    /// browsers and Safari; not Firefox). nil when the browser couldn't be asked. Blocking, at
    /// most about 5 seconds: call it off the main thread.
    static func browserWindows(pid: pid_t) -> [TabWindow]? {
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
              !bundle.hasPrefix("org.mozilla") else { return nil }
        let term = bundle.hasPrefix("com.apple.Safari") ? "current tab" : "active tab"
        func script(front: Bool) -> String {
            let frontLine = front ? "set frontURL to (URL of \(term) of w) as text" : ""
            return """
            with timeout of 5 seconds
              tell application id "\(scriptText(bundle))"
                set allWindows to {}
                repeat with w in windows
                  set winName to ""
                  set winBounds to {0, 0, 0, 0}
                  set tabURLs to {}
                  set frontURL to ""
                  try
                    set winName to (name of w) as text
                  end try
                  try
                    set winBounds to bounds of w
                  end try
                  try
                    set tabURLs to URL of every tab of w
                  end try
                  try
                    \(frontLine)
                  end try
                  set end of allWindows to {winName, winBounds, tabURLs, frontURL}
                end repeat
                return allWindows
              end tell
            end timeout
            """
        }
        let without = scriptQ.sync { noFrontTab.contains(bundle) }
        var withFront = !without
        var (desc, err) = runScript(script(front: withFront))
        // Only a script the browser can't read (no such word for its front tab) is asked again
        // without it, for good; a timeout, a refused permission or a busy browser is not.
        let passing: Set<Int> = [-1712, -1743, -600, -609, -128]
        if desc == nil, withFront, !passing.contains((err?[NSAppleScript.errorNumber] as? Int) ?? -1712) {
            // This browser has no such word for its front tab: ask without it, and from now on.
            (desc, err) = runScript(script(front: false))
            withFront = false
            if desc != nil { scriptQ.sync { _ = noFrontTab.insert(bundle) } }
        }
        guard let d = desc else {
            Log.once("meeting window lookup failed: \(err?[NSAppleScript.errorMessage] ?? "no answer")")
            return nil
        }
        var out: [TabWindow] = []
        guard d.numberOfItems > 0 else { return out }
        for i in 1...d.numberOfItems {
            guard let w = d.atIndex(i), w.numberOfItems >= 4 else { continue }
            var edges: [CGFloat] = [0, 0, 0, 0]
            if let b = w.atIndex(2), b.numberOfItems == 4 {
                for j in 0..<4 { edges[j] = CGFloat(b.atIndex(j + 1)?.int32Value ?? 0) }
            }
            var tabs: [String] = []
            if let u = w.atIndex(3) {
                if u.numberOfItems == 0 {
                    if let one = u.stringValue { tabs.append(one) }   // one address, not a list
                } else {
                    for j in 1...u.numberOfItems { if let t = u.atIndex(j)?.stringValue { tabs.append(t) } }
                }
            }
            out.append(TabWindow(name: w.atIndex(1)?.stringValue ?? "",
                                 bounds: CGRect(x: edges[0], y: edges[1], width: max(0, edges[2] - edges[0]), height: max(0, edges[3] - edges[1])),
                                 tabs: tabs, front: withFront ? (w.atIndex(4)?.stringValue ?? "") : nil))
        }
        return out
    }

    private static func isMatch(_ url: String, _ pattern: String) -> Bool {
        url.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Which of the browser's windows holds the meeting tab found at `url`. nil when it can't be
    /// told for sure: no window has it, or several could be it. Never a guess, because the window
    /// this names is the one that gets filmed.
    static func meetingTab(url: String, urlPatterns: [String], in windows: [TabWindow]) -> MeetingTab? {
        // Without what comes and goes after the address (?authuser=…, #…).
        let base = String(url.prefix { $0 != "?" && $0 != "#" })
        guard base.hasPrefix("http") else { return nil }
        let same: (String) -> Bool = { $0.hasPrefix(base) }
        var isTab = same
        var holding = windows.filter { $0.tabs.contains(where: same) }
        if holding.isEmpty {
            // The tab went on to another address of the same service (a lobby, then the room):
            // the one tab whose address is a meeting's by the pattern the call was found with.
            let pats = urlPatterns.filter { isMatch(url, $0) }
            let like: (String) -> Bool = { u in pats.contains { isMatch(u, $0) } }
            holding = windows.filter { $0.tabs.contains(where: like) }
            guard holding.count == 1, holding[0].tabs.filter(like).count == 1 else { return nil }
            isTab = like
        }
        if holding.count > 1 {
            // The same meeting open in two windows: the one where it is in front, if only one.
            holding = holding.filter { $0.front.map(isTab) == true }
        }
        guard holding.count == 1 else { return nil }
        let w = holding[0]
        return MeetingTab(name: w.name, bounds: w.bounds, front: w.front.map(isTab))
    }

    /// The window that holds the tab at `url`, asked of the browser. Blocking: off the main thread.
    static func meetingWindow(holding url: String, pid: pid_t, config: Config) -> MeetingTab? {
        guard let all = browserWindows(pid: pid) else { return nil }
        return meetingTab(url: url, urlPatterns: Array(config.browserMeetingURLs.keys), in: all)
    }

    /// What the detection loop needs to know about a call that is being recorded.
    struct Status {
        /// The app behind the call still looks like it is in the call.
        var active = false
        /// Stop soon after the call goes quiet (not after the long grace): the next sound from
        /// this app may be a different call that was never agreed to.
        var shortGrace = false
        /// An ask app (WhatsApp…) started a call while a different call is being recorded.
        var interruptedBy: String?
        /// The meeting being recorded, by the browser's tabs (MeetingMove).
        var tabs = MeetingMove.Tabs.unknown
        /// The browser's tabs that answer came from.
        var openTabs: [String] = []
        /// The address of the other meeting those tabs say the owner is in, when it can be told.
        var otherMeeting: String?
        /// The call app's process for the meeting it is in (World.meetingHelper).
        var helper: pid_t = 0
        /// The app behind the call is quiet and another app is in a call that is recorded by
        /// itself: the owner went on to that one, so the wait for a drop to pass isn't needed.
        var otherCall = false
    }

    /// May run AppleScript against the browser: call it off the main thread.
    /// `meetingURL`: the call's address, once known. `suppressed`: calls the owner stopped or
    /// skipped (never the call they went on to: it won't be recorded). `move`: what the
    /// checks before found. `onCalendar`: whether an event going on now has that address (slow).
    static func status(of call: DetectedCall, meetingURL: String = "", suppressed: Set<String> = [], move: MeetingMove = MeetingMove(),
                       now: TimeInterval = ProcessInfo.processInfo.systemUptime, onCalendar: (String) -> Bool = { _ in false },
                       config: Config, in world: World = .now()) -> Status {
        let procs = world.procs
        var st = Status(shortGrace: call.ask)
        if let (key, name) = askAppInCall(procs, config: config), key != call.key { st.interruptedBy = name }
        let k = call.key == "com.apple.WebKit" || call.key == "com.apple.Safari" ? "com.apple.WebKit" : call.key
        for p in procs {
            guard p.bundleID.hasPrefix(k) || (call.key == "com.apple.Safari" && p.bundleID.hasPrefix("com.apple.Safari"))
            else { continue }
            // Browsers and ask apps: only the mic counts (they play audio for many other reasons).
            // Other native call apps: mic or call audio.
            if p.input || (!call.isBrowser && !call.ask && p.output) { st.active = true }
        }
        if call.isBrowser && !st.shortGrace {
            let titles = world.titles.filter { $0.pid == call.ownerPID }.map(\.title)
            st.shortGrace = askTabOpen(titles: titles, tabs: world.tabs(call.ownerPID), config: config)
        }
        if st.active, call.isBrowser, let meeting = CallParts.Identity.meeting(meetingURL) {
            let titles = world.titles.filter { $0.pid == call.ownerPID }.map(\.title)
            let talking = otherTalking(titles: titles, own: call.title, patterns: config.meetingTitles)
            st.openTabs = world.tabs(call.ownerPID)
            let own = move.rooms.union([meeting])
            var fronts: [String]?
            st.tabs = MeetingMove.tabs(of: own, open: st.openTabs, before: move.lastOpen, talking: talking, onCalendar: onCalendar) {
                fronts = talking || move.needsFront(now: now) ? world.frontTabs(call.ownerPID) : nil
                return fronts
            }
            if [.gone, .behind, .behindTalking].contains(st.tabs) {
                st.otherMeeting = MeetingMove.other(than: own, open: st.openTabs, fronts: fronts)
            }
        }
        if st.active, !call.isBrowser { st.helper = world.meetingHelper(call.key) }
        if !st.active {
            // Not this app under another of its ids (Zoom's helper, Safari's web process).
            st.otherCall = calls(config: config, suppressed: suppressed, in: world).contains { c in
                !c.ask && !c.staleTab && !suppressed.contains(c.key) && c.ownerPID != call.ownerPID
                    && !c.key.hasPrefix(k) && !k.hasPrefix(c.key)
            }
        }
        return st
    }

    /// One line per audio-active process, for the diagnostics menu / log.
    static func describe() -> String {
        audioProcesses().map { "\($0.bundleID)(\($0.pid)) in=\($0.input) out=\($0.output)" }.joined(separator: "; ")
    }
}
