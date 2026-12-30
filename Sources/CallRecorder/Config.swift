import Foundation

/// Settings live in ~/Library/Application Support/CallRecorder/config.json.
/// The file holds only what differs from these defaults (a first launch without one writes a
/// short file: the owner's name and the shortcuts); edits apply the next time the menu opens
/// (pipeline settings apply to the next call filed).
struct Config: Codable {
    /// Whose Mac this is; names the mic speaker and the "Filed by" line. Defaults to the
    /// first word of the macOS account's full name (install.sh --owner sets it explicitly).
    var ownerName = NSFullUserName().split(separator: " ").first.map(String.init) ?? NSUserName()
    /// Where call folders go.
    var recordingsDir = "~/CallRecordings"

    // --- Filing and coaching (read by the pipeline; see docs/GUIDE.md → Settings reference) ---
    /// The shared Notion database calls are filed into (its page URL; install.sh asks for it).
    /// Everyone who files into the same database is a team: a call several of them are on is filed once.
    var notionCallsURL = ""
    /// Optional: its data source ("collection://…"). Found from the URL when empty.
    var notionCallsDatabase = ""
    /// Your own private Notion database, for calls that are not for the team (only you can see it).
    var privateNotionURL = ""
    var privateNotionDatabase = ""
    /// Where each call type goes: "shared" (the team database), "private" (your private database),
    /// "local" (stays on this Mac: summary and feedback in the call folder only) or "ask" (a
    /// notification after the call asks; no answer in a day means private). Types not listed use
    /// sharingDefault. Personal calls stay on this Mac unless `personalCalls` says otherwise (never
    /// sharingDefault, never "ask"). A place that is not set up falls back
    /// to the more private one.
    /// A list sends a type to several places: at most one Notion place plus any `destinations`.
    var sharing: [String: Place] = ["sales": "shared", "investor": "private", "partner": "private", "internal": "shared", "other_business": "private"]
    var sharingDefault: Place = "private"
    /// Where personal calls go, set only by the owner (Settings → Call types → Personal); nil keeps
    /// them on this Mac, never filed. The pipeline reads it (build_prompt.routing).
    var personalCalls: Place? = nil
    /// Places outside Notion, by name, that `sharing` can send a call type to: a folder of Markdown
    /// notes (Obsidian and the like), Apple Notes or a webhook. The pipeline delivers them (pipeline/deliver.py);
    /// the app only needs to know that some are set.
    var destinations: [String: Destination] = [:]
    /// More Notion databases a call type can go to, by name (name → link), e.g. "board": a database
    /// shared only with the board. Use the name in `sharing`. Whoever the database is shared with in
    /// Notion sees those calls. (A Notion link straight in `sharing` works too.)
    var notionDatabases: [String: String] = [:]
    /// A few sentences about you and your calls, for Claude's summaries, coaching and live
    /// explanations, e.g. "We sell X to Y; most calls are discovery and demo calls with Z".
    var aboutUs = ""
    /// Optional read-only lookup tools (full MCP tool names, e.g. a CRM's search) the filing session
    /// may use for background on the guest. Notion tools can't be added here.
    var extraTools: [String] = []
    /// Optional: LinkedIn's Connections.csv from your own data export (LinkedIn: Settings, Data
    /// privacy, Get a copy of your data, Connections), or the unzipped export folder. Claude finds
    /// each guest's role and company in it when they are one of your connections.
    var linkedinConnections = ""
    /// Let Claude web-search each guest's name and company for their role and background. Every
    /// query is checked: only the attendees' names, companies and email domains may go in it.
    var webLookup = true
    /// The brief may open each guest's LinkedIn profile in the owner's signed-in Chrome (Claude in
    /// Chrome) and read it: one profile a guest, nothing else (pipeline/linkedin_guard.py). Off by default.
    var briefLinkedIn = false
    /// How Claude classifies a call (name → what it means). Personal calls are never filed.
    var callTypes: [String: String] = [
        "sales": "sales, discovery, demo or customer call with a prospect, customer or user",
        "investor": "call with an investor or fundraising contact",
        "partner": "call with a partner, vendor, advisor or recruiter",
        "internal": "call among teammates only",
        "other_business": "any other work call",
    ]
    /// Call types that get the full coaching feedback (what went well, delivery, body language, score).
    var feedbackCallTypes: [String] = ["sales"]
    /// The heading of that feedback on the Notion page.
    var feedbackHeading = "Call feedback"
    /// Native apps that count as a call while they hold the microphone.
    /// Key: bundle-id prefix, value: display name. A settings file's own `callApps` replaces this
    /// list, except that the apps added since (callAppsAddedLater) are added to it unless it names
    /// them; "" (or null) takes one out (see mergedApps).
    var callApps: [String: String] = [
        "us.zoom": "Zoom",  // us.zoom.xos and its CptHost helper
        "com.microsoft.teams": "Microsoft Teams",  // matches teams and teams2
        "com.cisco.webex": "Webex",
        "Cisco-Systems.Spark": "Webex",
        "com.tinyspeck.slackmacgap": "Slack huddle",
        "com.hnc.Discord": "Discord",
    ]
    /// Apps that are calls, but recorded only after asking: a popup "Record this WhatsApp
    /// call?" with Record / Skip. Wins over callApps and ignoredApps, so any app can be moved here.
    var askApps: [String: String] = [
        "net.whatsapp.WhatsApp": "WhatsApp",
        "desktop.WhatsApp": "WhatsApp",
        "com.apple.FaceTime": "FaceTime",
    ]
    /// Native call apps whose call has a window of its own: case-insensitive pieces of that window's
    /// title, by bundle-id prefix. Then only the call window is filmed, not the app's other windows
    /// (WhatsApp's chat list, Zoom's home window); nothing while that window is hidden or minimised.
    /// Apps not listed here are filmed whole (only their own windows, never other apps).
    var callWindowTitles: [String: [String]] = [
        "net.whatsapp.WhatsApp": ["voice call", "video call", "audio call", "שיחה קולית", "שיחת וידאו", "שיחת קול"],
        "desktop.WhatsApp": ["voice call", "video call", "audio call", "שיחה קולית", "שיחת וידאו", "שיחת קול"],
        "us.zoom": ["Zoom Meeting", "Zoom Webinar"],
    ]
    /// Call apps never recorded (none by default; FaceTime asks, like WhatsApp). Move them into
    /// callApps (or askApps) to record them.
    var ignoredApps: [String: String] = [:]
    /// What gets recorded, per app, as switched in Settings → Recording: an app's name as those lists
    /// show it (a callApps, askApps or ignoredApps value), or "Browser meetings", to "record", "ask"
    /// or "off". It moves the app between callApps (record), askApps (ask) and ignoredApps (off):
    /// see withAppModes, applied whenever the settings are read. An app it doesn't name stays where
    /// its list has it, so WhatsApp and FaceTime ask until switched.
    var appModes: [String: String] = [:]
    static let browserMeetingsName = "Browser meetings"
    /// Apps that also hold the mic for a voice note (bundle-id prefixes): a call only while they
    /// play sound too (CallDetector).
    static let voiceNoteApps = ["net.whatsapp.WhatsApp", "desktop.WhatsApp"]
    static let appModeValues: Set<String> = ["record", "ask", "off"]

    /// The lists with appModes applied. An unknown mode is ignored.
    func withAppModes() -> Config {
        var c = self
        let all = callApps.map { ($0.key, $0.value) } + askApps.map { ($0.key, $0.value) } + ignoredApps.map { ($0.key, $0.value) }
        for (id, name) in all {
            guard let m = appModes[name], Self.appModeValues.contains(m) else { continue }
            c.callApps[id] = nil; c.askApps[id] = nil; c.ignoredApps[id] = nil
            switch m {
            case "record": c.callApps[id] = name
            case "ask": c.askApps[id] = name
            default: c.ignoredApps[id] = name
            }
        }
        return c
    }

    /// Browser meetings: "record" (default), "ask" (asked like WhatsApp) or "off" (never recorded).
    var browserMode: String {
        let m = appModes[Self.browserMeetingsName] ?? "record"
        return Self.appModeValues.contains(m) ? m : "record"
    }

    /// Browsers: a call only when the browser holds the mic AND one of its
    /// window titles matches a meeting pattern below.
    var browsers: [String: String] = [
        "com.google.Chrome": "Chrome",
        "com.apple.Safari": "Safari",
        "com.apple.WebKit": "Safari",
        "company.thebrowser": "Arc",
        "com.brave.Browser": "Brave",
        "com.microsoft.edgemac": "Edge",
        "org.mozilla.firefox": "Firefox",
        "com.openai.atlas": "Atlas",
    ]
    /// Case-insensitive substrings of a browser window title, mapped to the service name.
    /// In the settings file this replaces the whole list; to add to it, use extraMeetingTitles.
    var browserMeetingTitles: [String: String] = [
        "meet.google.com": "Google Meet",
        "Meet - ": "Google Meet",
        "Meet – ": "Google Meet",
        "Google Meet": "Google Meet",
        "Zoom Meeting": "Zoom (web)",
        "app.zoom.us": "Zoom (web)",
        "Microsoft Teams": "Teams (web)",
        "teams.live.com": "Teams (web)",
        "Whereby": "Whereby",
        "Jitsi": "Jitsi",
        "Riverside": "Riverside",
        "StreamYard": "StreamYard",
    ]
    /// More of those, added to browserMeetingTitles (so the built-in ones, and any added by an
    /// update, stay): title piece → service name.
    var extraMeetingTitles: [String: String] = [:]
    /// Every title piece that says a browser window shows a meeting: browserMeetingTitles and
    /// extraMeetingTitles together (an extra one wins over a built-in of the same name).
    var meetingTitles: [String: String] {
        browserMeetingTitles.merging(extraMeetingTitles) { _, extra in extra }.filter { !$0.key.isEmpty }
    }
    /// Fallback when no window title matches (the meeting tab isn't the visible tab):
    /// ask the browser for its open tab URLs (macOS asks once to let Call Recorder
    /// control the browser). Regex on the URL, mapped to the service name.
    var browserMeetingURLs: [String: String] = [
        // Anchored to the address's host, so a link to a meeting inside another page doesn't count.
        "^https://meet\\.google\\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}": "Google Meet",
        "^https://([\\w-]+\\.)?zoom\\.us/(wc|j)/": "Zoom (web)",
        "^https://teams\\.(microsoft|live)\\.com/.*(meetup-join|/meet|light-meetings)": "Teams (web)",
        "^https://([\\w-]+\\.)?whereby\\.com/[\\w-]+": "Whereby",
        "^https://meet\\.jit\\.si/[\\w-]+": "Jitsi",
    ]
    /// A browser with one of these open (WhatsApp Web) may be using the mic for it: a meeting in
    /// that browser is then recorded only after asking. Regex on tab addresses; substrings of
    /// window titles.
    var browserAskURLs: [String] = ["^https://web\\.whatsapp\\.com"]
    var browserAskTitles: [String] = ["WhatsApp"]
    /// Language of the calls for transcription: "auto" (detected per speaker, also for calls that
    /// switch between, say, Hebrew and English) or a Whisper code such as "he" or "en" to force it.
    var callLanguage = "auto"
    /// Language of summaries, feedback and live explanations: a language name such as "English" or
    /// "Hebrew", or "match" for the language the call was in.
    var outputLanguage = "English"
    /// Optional: another MLX Whisper model (Hugging Face name), e.g. one tuned for a language. "" = default.
    var whisperModel = ""
    /// Model for live "Explain that" and "Summarize" answers (speed matters; sonnet answers in ~4 s).
    var explainModel: String = "sonnet"
    /// Keyboard shortcuts: "explain" (what was just said), "summarize" (the last minute) and "menu"
    /// (this app's menu at the pointer). Written like "ctrl+E", "ctrl+opt+R", "cmd+shift+1", "⌃E" or
    /// "F5"; "" turns one off. Explain and Summarize hold their keys only while a call is recorded,
    /// so the rest of the time ⌃E and ⌃S do what they always do. A name left out keeps its default.
    var shortcuts: [String: String] = ["explain": "ctrl+E", "summarize": "ctrl+S", "menu": "ctrl+opt+R"]
    /// When a call's notes and review are ready, a card in the top-right corner offers to open
    /// them, and closes itself after this many seconds (0: no card, only the notification).
    var readyPopupSeconds: Int = 60
    /// The follow-up email after a call (pipeline/followup.py): where its draft opens. "auto" (the
    /// default email app, Gmail or Outlook on the web going by followUpAccount, or WhatsApp for a
    /// contact with only a phone number), "mail", "outlook", "default", "gmail", "outlookWeb", "copy"
    /// (clipboard), or "off" (no drafts). A draft is only ever opened: the owner sends it.
    var followUpOpenIn = "auto"
    /// Shortly before a calendar meeting with a Meet, Zoom, Teams, Webex or Whereby link, a card in the
    /// top-right corner offers Join (opens the meeting). Reads the calendars in macOS Calendar.
    var joinPopup = true
    /// How many minutes before the meeting starts the join card shows.
    var joinPopupMinutesBefore: Int = 1
    /// The join card closes itself after this many seconds (paused while the pointer is on it).
    var joinPopupSeconds: Int = 180
    /// Calendars that aren't in macOS Calendar, for the join card: their secret iCal (ICS) addresses
    /// (Google: the calendar's settings → "Secret address in iCal format"; Outlook: Settings →
    /// Calendar → Shared calendars → Publish, "Can view all details", the ICS link). Each is a secret:
    /// it reads the whole calendar. Read every 10 minutes, only by this Mac; but kept in this file,
    /// which the Set up with Claude and Connect sessions read.
    var calendarLinks: [String] = []
    /// When the Mac's Calendar has no meetings with a link (or no access), the Join card and the brief
    /// read Google Calendar through the owner's claude.ai Google Calendar connector: about every
    /// 15 minutes near a meeting, every 90 otherwise, not while the owner is away (pipeline/gcal.py,
    /// a short Haiku session that can only list events; the next 12 hours of events go to Claude). False: never.
    var calendarConnector = true
    /// When a call starts recording, a card in the top-right corner briefs you on who it is with: what
    /// their company does, why the meeting was set, last time, what is open, what to raise (pipeline/brief.py). Its
    /// sources (earlier calls on this Mac, the calendar, web search, briefNotion, briefEmail, briefTools, briefCommand) are read
    /// by the pipeline from this file.
    var brief = true
    /// The brief card closes itself after this many seconds (paused while the pointer is on it).
    var briefSeconds: Int = 240
    /// The brief for a macOS Calendar meeting is written this many minutes before it starts, so it
    /// shows the moment its recording starts instead of a minute later (0: only when the call starts).
    /// Ten minutes leaves room for the lookups and the web search, which run one after the other.
    var briefAheadMinutes: Int = 10
    /// A brief, written ahead, for a calendar meeting with no video link too (in person, a phone call),
    /// shown at its start. Off (the default): only meetings with a video link (MeetingLink; and calls
    /// recorded) get one.
    var briefNoLink = false
    /// Keep automatic brief cards folded until the owner asks to see the details.
    var hideBriefDetails = false
    /// A meeting with someone from outside on the invite that none of them has joined, some minutes in:
    /// a card offers to email them, asking whether they are still joining or would rather reschedule
    /// (LateGuest.swift, pipeline/late_guest.py). Nothing goes out without a click.
    var lateGuest = true
    /// Minutes after the meeting's start before the card comes.
    var lateGuestMinutes: Int = 5
    /// "noneJoined": only while no guest is on the call, one of several is enough. "anyMissing": also for
    /// those still missing once another guest is there (told by the names on the meeting's screen).
    var lateGuestFor = "noneJoined"
    /// The card closes itself after this many seconds (paused while the pointer is on it).
    var lateGuestSeconds: Int = 300
    /// The card's button sends the email through the Gmail connector. Off, or without one: it opens a draft.
    var lateGuestSend = true
    /// The email's subject and text ("": late_guest.py's own), with {names}, {meeting} and {owner} filled in.
    var lateGuestSubject = ""
    var lateGuestMessage = ""
    /// How long the call app may go quiet (mic released) before the recording stops: long enough for
    /// a blip (AirPods connecting, a mic switch, a reconnect), short enough that leaving a call ends
    /// its recording at once. A rejoin of the same meeting is added to the same call (CallParts), so
    /// a longer drop doesn't split it either. (It was 45 s before calls could be recorded in parts.)
    var stopGraceSeconds: Double = 8
    /// The same, for a call whose meeting can't be known again (no Meet/Zoom link it can be told by,
    /// no calendar event with a link: a Slack huddle, FaceTime, a Zoom app call with no event): a
    /// rejoin of it would be a call of its own, so a drop must not split it.
    var unknownStopGraceSeconds: Double = 45
    /// The same, for calls recorded after asking (WhatsApp): short, so the next call is asked about again.
    var askStopGraceSeconds: Double = 10
    /// The "Record this call?" popup closes by itself after this long without an answer (not recorded).
    var askTimeoutSeconds: Double = 60
    /// Calls recorded only after asking (WhatsApp, a meeting tab that may be left over): from when
    /// the call is first noticed (before the question; a ring or a voice note too, until it turns
    /// out not to be a call) until the answer, its sound (mic and the app's audio) is held in
    /// memory, never on disk, at most the last 5 minutes (HeldAudio). Record writes it at the front
    /// of the tracks, so the recording covers the call from its start (the screen video only from
    /// Record); Skip, no answer (the popup closing), the call ending, Pause or Quit throw it away.
    /// Off: recorded only from Record.
    var recordAskedCallsFromStart = false
    /// Calls shorter than this are deleted instead of processed (accidental mic use).
    var minimumCallSeconds: Double = 60
    /// Free space on the recordings drive, in MB (RecordingSpace): below lowSpaceWarnMB a recording
    /// warns once; below lowSpaceStopMB it doesn't start, or stops early and is saved whole but not
    /// filed (filing needs room too) until File now. 0: never stopped for space.
    var lowSpaceWarnMB: Int = 5000
    var lowSpaceStopMB: Int = 1000
    /// Screen video settings.
    var recordScreen = true
    /// Capture only the call app's windows and audio (not the whole desktop and every app's sound).
    /// Off: record the whole display the call is on and all system audio.
    var recordOnlyCallApp = true
    var videoFPS: Int = 5
    var maxVideoWidth: Int = 1920
    /// While recording: a small red "REC" timer in the top-right corner (RecordingBadge), besides the menu-bar icon.
    var recordingBadge = true
    /// Transcribe while the call is recorded (in the background, gently), so filing starts sooner.
    var liveTranscription = true
    /// Live feed (LiveSession, live_assist.py --feed): while recording, each line said goes to a file
    /// on this Mac (live/feed.jsonl) and to liveFeedCommand, the owner's own program, if set. Never sent anywhere.
    var liveFeed = false
    var liveFeedCommand = ""
    /// Run transcription + Claude automatically after each call.
    var autoProcess = true
    /// Delete screen.mp4 this many days after the call was filed (0 = keep forever).
    var deleteVideoAfterDays: Int = 0

    static var supportDir: URL {
        let u = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CallRecorder")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var fileURL: URL { supportDir.appendingPathComponent("config.json") }

    /// The shortcut for "explain", "summarize" or "menu" (nil: turned off or not a shortcut).
    /// One of the Mac's own shortcuts (⌘C, ⌘Q, ⌘⇧4…) would take that key from every app: the
    /// default is used instead.
    func shortcut(_ name: String) -> Shortcut? {
        let text = shortcuts[name] ?? Config().shortcuts[name] ?? ""
        guard let s = Shortcut(text) else {
            if !["", "off", "none"].contains(text.lowercased()) {
                Log.once("shortcuts.\(name): \"\(text)\" isn't a shortcut; it is off")
            }
            return nil
        }
        guard s.isMacStandard else { return s }
        let fallback = Config().shortcuts[name].flatMap { Shortcut($0) }
        Log.once("shortcuts.\(name): \"\(text)\" is one of the Mac's own shortcuts (copy, paste, quit…); "
                 + "using \(fallback?.label ?? "none") instead (add ctrl or opt to it)")
        return fallback
    }

    var recordingsURL: URL {
        URL(fileURLWithPath: (recordingsDir as NSString).expandingTildeInPath)
    }

    /// Why config.json could not be used as written ("" when it was fine). Shown in the menu.
    static var problem = ""
    static var lastGoodURL: URL { supportDir.appendingPathComponent("config.last-good.json") }

    /// Settings, merged over the defaults one key at a time: a key with the wrong kind of value is
    /// ignored (and named in the menu) instead of throwing away the whole file. A file that isn't
    /// JSON at all (a typo while editing), or can't be read, is left as it is and the last version
    /// that worked is used. Only a file that doesn't exist is written: a short one (the owner's
    /// name and the shortcuts, the things people edit first). Every other setting stays a default
    /// in memory, so the file never pins a default (sample call types, the list of call apps)
    /// that a later version changes.
    static func load(from fileURL: URL = Config.fileURL, lastGood lastGoodURL: URL = Config.lastGoodURL) -> Config {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            problem = ""
            let c = Config()
            let first: [String: Any] = ["ownerName": c.ownerName, "shortcuts": c.shortcuts]
            if let d = try? JSONSerialization.data(withJSONObject: first, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                withLock(beside: fileURL) { () -> Void in
                    // Made meanwhile by another writer (cfg.py, a setup): theirs stays.
                    if !FileManager.default.fileExists(atPath: fileURL.path) { PrivateFile.write(d, to: fileURL) }   // whole or not at all
                }
            }
            return c
        }
        func lastGood() -> Config {
            if let d = try? Data(contentsOf: lastGoodURL),
               let u = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { return merged(u).0 }
            return Config()
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            // It is there but couldn't be read this time: never write over it.
            problem = "Settings file can't be read; using the last good settings"
            Log.once("config.json can't be read; left as it is, using the last good copy")
            return lastGood()
        }
        guard let user = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            problem = "Settings file has an error (not valid JSON); using the last good settings"
            Log.once("config.json is not valid JSON; using the last good copy")
            return lastGood()
        }
        let (c, bad) = merged(user)
        problem = bad.isEmpty ? "" : "Settings file: ignored \(bad.sorted().joined(separator: ", ")) (wrong kind of value)"
        if bad.isEmpty, user["shortcuts"] == nil {
            // Settings from before shortcuts could be changed: add them, so the file shows what to edit.
            // Under the lock, and to the file as it is then: a change another writer made since the
            // read above (cfg.py, Config.set) is kept, not written over with the older content.
            let wrote = withLock(beside: fileURL) { () -> Bool in
                guard let now = try? Data(contentsOf: fileURL),
                      var u = (try? JSONSerialization.jsonObject(with: now)) as? [String: Any], u["shortcuts"] == nil else { return false }
                u["shortcuts"] = c.shortcuts
                guard let d = try? JSONSerialization.data(withJSONObject: u, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                      PrivateFile.write(d, to: fileURL) else { return false }
                PrivateFile.write(d, to: lastGoodURL)
                return true
            }
            if wrote { return c }
        }
        // Only this user may read it: it holds the same secrets as config.json (calendar links, webhooks).
        if bad.isEmpty { PrivateFile.write(data, to: lastGoodURL) }
        else { Log.once("config.json: ignoring \(bad.sorted())") }
        return c
    }

    /// Change one setting in the settings file, keeping everything else in it as it is (the Settings
    /// page's switches). Refused when the file isn't JSON (a half-done edit), or is there but can't
    /// be read this time: nothing is lost then.
    @discardableResult
    static func set(_ key: String, _ value: Any, in fileURL: URL = Config.fileURL) -> Bool {
        setMany([key: value], in: fileURL)
    }

    /// Save a model, its server and assignments as one settings change.
    @discardableResult
    static func setMany(_ values: [String: Any], in fileURL: URL = Config.fileURL) -> Bool {
        return withLock(beside: fileURL) { () -> Bool in
            var user: [String: Any] = [:]
            if FileManager.default.fileExists(atPath: fileURL.path) {
                guard let data = try? Data(contentsOf: fileURL) else {
                    Log.write("settings: not changing \(values.keys.sorted()): config.json can't be read")
                    return false
                }
                guard let u = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    Log.write("settings: not changing \(values.keys.sorted()): config.json is not valid JSON")
                    return false
                }
                user = u
            }
            for (key, value) in values { user[key] = value }
            guard let d = try? JSONSerialization.data(withJSONObject: user, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                  PrivateFile.write(d, to: fileURL) else { return false }
            // The key only: a value can be a secret (calendarLinks).
            Log.write("settings: \(values.keys.sorted()) changed")
            return true
        }
    }

    /// Runs `body` holding config.lock beside the settings file (a flock), so that two changes made
    /// at the same moment (here and in the pipeline's cfg.py) don't lose one. Waits at most a second
    /// for it (on the main thread): past that, or without the lock file, `body` runs anyway.
    static func withLock<T>(beside fileURL: URL, _ body: () -> T) -> T {
        let fd = open(fileURL.deletingLastPathComponent().appendingPathComponent("config.lock").path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return body() }
        defer { close(fd) }   // closing it lets go of the lock
        for _ in 0..<20 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
            usleep(50_000)
        }
        return body()
    }

    /// The settings file as it is now, merged over the defaults like load(), without writing
    /// anything: for the window, which reads it every few seconds while a setup may be editing it.
    /// A file that is half-edited reads as the last good copy, like load().
    static func peek() -> Config {
        peekKeys().map { merged($0).0 } ?? Config()
    }

    /// The settings file's own keys as they are now, without the defaults: the last good copy's
    /// while the file is half-edited, like peek(); nil when neither can be read. For keys the
    /// Config struct doesn't hold (aiProvider, claudePath: AI.swift).
    static func peekKeys(file: URL = Config.fileURL, lastGood: URL = Config.lastGoodURL) -> [String: Any]? {
        for u in [file, lastGood] {
            if let data = try? Data(contentsOf: u), let user = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                return user
            }
        }
        return nil
    }

    /// Early versions wrote every default into the settings file. The wait after leaving a call was
    /// 45 s then; left in the file, it kept those Macs on it (and calls right after one another in
    /// one recording) after the default became 8 s. A 45 beside `unknownStopGraceSeconds`, which
    /// came with the 8 s, is the owner's own choice.
    static func isOldStopGrace(_ user: [String: Any]) -> Bool {
        (user["stopGraceSeconds"] as? NSNumber)?.doubleValue == 45 && user["unknownStopGraceSeconds"] == nil
    }

    private static func merged(_ user: [String: Any]) -> (Config, [String]) {
        var base = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Config()))) as? [String: Any] ?? [:]
        var bad: [String] = []
        for (k, v) in user where base[k] != nil {
            if k == "stopGraceSeconds", isOldStopGrace(user) { continue }
            if k == "callApps" {
                // Merged over the built-in list, not instead of it.
                if let apps = mergedApps(v, over: base[k]) { base[k] = apps } else { bad.append(k) }
                continue
            }
            var trial = base; trial[k] = v
            if let d = try? JSONSerialization.data(withJSONObject: trial), (try? JSONDecoder().decode(Config.self, from: d)) != nil {
                base = trial
            } else { bad.append(k) }
        }
        let c = (try? JSONSerialization.data(withJSONObject: base)).flatMap { try? JSONDecoder().decode(Config.self, from: $0) } ?? Config()
        return (c.withAppModes(), bad)
    }

    /// Built-in call apps added after earlier versions wrote the whole list into config.json. Only
    /// these are added to a settings file's own `callApps`: an app someone deleted from their list
    /// on purpose is never switched back on by an update.
    static let callAppsAddedLater: Set<String> = ["us.zoom"]

    /// The settings file's `callApps`, plus the built-in apps added since (`callAppsAddedLater`)
    /// that it doesn't name; "" or null takes one out. nil when it isn't an object of text → text.
    static func mergedApps(_ user: Any, over defaults: Any?) -> [String: String]? {
        guard let user = user as? [String: Any] else { return nil }
        var out = (defaults as? [String: String] ?? [:]).filter { callAppsAddedLater.contains($0.key) }
        for (id, name) in user {
            if name is NSNull { out[id] = nil; continue }
            guard let name = name as? String else { return nil }
            out[id] = name.isEmpty ? nil : name
        }
        return out
    }
}

/// One place in `sharing`: a name or a Notion link, or a list of them.
enum Place: Codable, Equatable, ExpressibleByStringLiteral {
    case one(String)
    case many([String])
    init(stringLiteral v: String) { self = .one(v) }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .one(s) } else { self = .many(try c.decode([String].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .one(let s): try c.encode(s)
        case .many(let l): try c.encode(l)
        }
    }
}

/// A destination outside Notion (settings: destinations). Only its type matters to the app; the
/// pipeline reads the rest (path, url, include…).
struct Destination: Codable, Equatable {
    var type: String
}
