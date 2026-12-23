import Foundation

/// A call recorded in parts: the owner left a meeting and came back to it. The recording stops a
/// few seconds after the call app lets go of the microphone, so the room isn't recorded while the
/// owner is away and the call is filed at once. When they rejoin the same meeting, the new recording
/// "continues" the first one (meta.json), and the pipeline files them together on one page
/// (pipeline/merge_parts.py). While the new part is recorded, the first part holds `.continued`
/// (the new folder's name), so it isn't filed in the meantime without it.
enum CallParts {
    /// How far back an earlier part of the same meeting is looked for.
    static let lookBack: TimeInterval = 12 * 3600
    /// A rejoin known only by the meeting's link, or only by its calendar event: within this long
    /// after the earlier part ended. A link can be used for many meetings (a personal Zoom room, a
    /// team's standing Meet link), and a Zoom app call is matched to an event by its service alone:
    /// a later one is another call.
    static let sameLinkGap: TimeInterval = 20 * 60
    /// A call too short to file (under minimumCallSeconds) whose meeting is known is kept this long
    /// (`.short`): a rejoin then adds to it, so a drop early in a call doesn't lose its start.
    static let shortKept: TimeInterval = sameLinkGap + 60

    /// What the call is known by: its meeting (by the room code or meeting number in its address),
    /// the calendar event it matched, and the app it is in.
    struct Identity: Equatable {
        var meetingURL = ""
        var eventKey = ""
        /// The event's start with each of its meeting links (MeetingJoin.ids): the same meeting
        /// from the Mac's Calendar and from the connector shares one.
        var eventIDs: Set<String> = []
        /// The event has a meeting link. One without (a block of time, an in-person meeting) can
        /// be matched by any call at that time: never an identity.
        var eventLinked = false
        /// The call app (meta.json's "detectedBundle").
        var app = ""
        /// The title of the call's window when it was found (meta.json's "windowTitle").
        var title = ""
        /// A Zoom app call: the meetings the browsers had tabs of when it began (meta.json's "zoomTabs").
        var zoomTabs: Set<String> = []

        var meeting: String? { Self.meeting(meetingURL) }
        var hasEvent: Bool { eventLinked && !eventKey.isEmpty }
        var isEmpty: Bool { meeting == nil && !hasEvent }

        /// The meeting an address names, in a form two addresses of it share: a Meet room code
        /// ("meet:abc-defg-hij") or a Zoom meeting number ("zoom:123456789", whatever the subdomain,
        /// /j/ or the web client's /wc/…, zoomgov.com too; build_prompt.call_key reads it the same way). nil for anything else (Teams and other links carry
        /// their meeting in ways that can't be compared): never a link-only match.
        static func meeting(_ url: String) -> String? {
            guard let c = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let host = c.host?.lowercased() else { return nil }
            if host == "meet.google.com" {
                let room = c.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return room.range(of: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#, options: .regularExpression) != nil ? "meet:" + room : nil
            }
            if MeetingLink.isZoom(host), let n = MeetingLink.zoomNumber(c.path) { return "zoom:" + n }
            return nil
        }

        /// The meetings its event's links name.
        var eventMeetings: Set<String> {
            Set(eventIDs.compactMap { id in id.firstIndex(of: "|").flatMap { Self.meeting("https://" + id[id.index(after: $0)...]) } })
        }

        /// The meeting a Google Meet window's title names ("Meet - Weekly sync 🔊": "weekly sync"),
        /// or nil: another service, or only a room code (a title can go from the code to the name).
        static func meetName(_ title: String) -> String? {
            let t = CallDetector.plainTitle(title)
            guard let r = t.range(of: #"^\s*Meet\s*[-–]\s*"#, options: .regularExpression) else { return nil }
            let name = t[r.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            return name.isEmpty || name.range(of: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}"#, options: .regularExpression) != nil ? nil : name
        }

        /// The same calendar event: its key, or (from the other calendar) its start and a link.
        func sameEvent(_ o: Identity) -> Bool {
            hasEvent && o.hasEvent && (eventKey == o.eventKey || !eventIDs.isDisjoint(with: o.eventIDs))
        }

        /// The same meeting as an earlier recording that ended `gap` seconds before this one started.
        /// Two meetings, two events: never. The same meeting and the same event (going on now, as
        /// it was found for this recording): the same call at any gap. Only the same meeting, or
        /// only the same event in the same app: only after a short gap (sameLinkGap).
        func same(as o: Identity, gap: TimeInterval) -> Bool {
            let a = meeting, b = o.meeting
            if let a, let b, a != b { return false }
            if hasEvent && o.hasEvent && !sameEvent(o) { return false }
            let link = a != nil && a == b
            if link && sameEvent(o) { return true }
            if link { return gap <= CallParts.sameLinkGap }
            // Only the event says so, and it may have been picked by the call's service alone: not
            // when the two windows name two different meetings (the browser may add its own name after one).
            if let x = Self.meetName(title), let y = Self.meetName(o.title), !x.hasPrefix(y), !y.hasPrefix(x) { return false }
            // Nor when a tab of a Zoom meeting that isn't the event's was opened since: the link of the
            // call the owner went on to.
            if !zoomTabs.subtracting(o.zoomTabs).subtracting(eventMeetings).isEmpty { return false }
            return sameEvent(o) && !app.isEmpty && app == o.app && gap <= CallParts.sameLinkGap
        }

        /// The same meeting as `o` by its address alone: no calendar event the two share says so.
        func byLinkOnly(_ o: Identity) -> Bool {
            guard let a = meeting, a == o.meeting else { return false }
            return !sameEvent(o)
        }
    }

    /// An earlier recording, as its folder says.
    struct Earlier {
        var name: String
        var started: Date
        /// When it ended (meta.json's "endedAt"); nil while it is still being recorded.
        var ended: Date?
        var identity: Identity
        /// When its calendar event was to end (meta.json's "eventEnd"), if it had one.
        var eventEnd: Date? = nil
        /// The first part this one already joins (its meta.json's "continues"), if any.
        var continues: String
        /// Never a first part: nothing of it is filed (no sound, deleted for being too short, its
        /// join failed), or it was a manual recording or a call recorded only after asking.
        var skipped: Bool

        /// Its meeting had run its time before a recording started at `started`: it had a calendar
        /// event, it ended within that event's time, and the event was over by `started`. A call
        /// on the same link after that is the next meeting in that room (a personal Zoom room, a
        /// standing Meet link), not a rejoin, unless the calendar says it is the same event.
        /// One that ran past its event's end is still on for all the calendar knows: not this.
        func ranItsTime(before started: Date) -> Bool {
            guard identity.hasEvent, let eventEnd, let ended else { return false }
            return ended <= eventEnd && started >= eventEnd
        }
    }

    /// The first part of the call that a recording of `me`, started at `started`, continues: the
    /// latest earlier recording of the same meeting in the last 12 hours, or the first part that one
    /// itself continues. nil: a call of its own.
    static func head(for me: Identity, started: Date, current: String, among earlier: [Earlier]) -> String? {
        guard !me.isEmpty, !me.app.isEmpty else { return nil }
        // Not one still being recorded (no "endedAt": a crash leaves one like this until it is recovered).
        let fits = earlier.filter {
            guard let end = $0.ended else { return false }
            return $0.name != current && !$0.skipped && $0.started <= started
                && started.timeIntervalSince($0.started) <= lookBack && me.same(as: $0.identity, gap: started.timeIntervalSince(end))
                && !(me.byLinkOnly($0.identity) && $0.ranItsTime(before: started))
        }
        guard let last = fits.max(by: { $0.started < $1.started }) else { return nil }
        let head = last.continues.isEmpty ? last.name : last.continues
        return head == current || !isFolderName(head) ? nil : head
    }

    /// The part a recording `me` is of the call that `head` started: 2 for the first rejoin, then
    /// one more for each other recording that continues it (joined already or not yet).
    static func partNumber(head: String, me: String, among earlier: [Earlier]) -> Int {
        2 + earlier.filter { $0.continues == head && $0.name != me && $0.name != head && !$0.skipped }.count
    }

    /// A call folder's name as the app makes it (AppController.folderName), so one read from a file
    /// can't lead out of the recordings folder. merge_parts.py has the same rule (FOLDER).
    static func isFolderName(_ s: String) -> Bool {
        s.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}_[A-Za-z0-9-]{1,80}(-[0-9]{1,3})?$", options: .regularExpression) != nil
    }

    /// The identity meta.json gives a recording.
    static func identity(meta m: [String: Any]) -> Identity {
        Identity(meetingURL: m["meetingURL"] as? String ?? "", eventKey: m["eventKey"] as? String ?? "",
                 eventIDs: Set((m["eventIDs"] as? [Any] ?? []).compactMap { $0 as? String }),
                 eventLinked: m["eventLinked"] as? Bool ?? false, app: m["detectedBundle"] as? String ?? "",
                 title: m["windowTitle"] as? String ?? "",
                 zoomTabs: Set((m["zoomTabs"] as? [Any] ?? []).compactMap { $0 as? String }))
    }

    /// The earlier recordings in `root` that may be parts of the same call (started in the last 12 h,
    /// by their folder names first, so only those meta.json files are read). Blocking: off the main thread.
    static func earlier(in root: URL, now: Date = Date()) -> [Earlier] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd_HHmm"
        let iso = ISO8601DateFormatter()
        var out: [Earlier] = []
        for n in names where isFolderName(n) {
            // The name's time is the Mac's own at the start (a day either way covers a time-zone change).
            guard let t = f.date(from: String(n.prefix(15))), abs(now.timeIntervalSince(t)) <= lookBack + 86400 else { continue }
            let d = root.appendingPathComponent(n)
            let m = CallMarkers.json(d.appendingPathComponent("meta.json"))
            guard let s = (m["startedAt"] as? String).flatMap(iso.date(from:)) else { continue }
            let marks = CallMarkers(d)
            let id = identity(meta: m)
            out.append(Earlier(name: n, started: s, ended: (m["endedAt"] as? String).flatMap(iso.date(from:)),
                               identity: id, eventEnd: (m["eventEnd"] as? String).flatMap(iso.date(from:)),
                               continues: m["continues"] as? String ?? "",
                               skipped: marks.has(".skipped") || marks.has(".merge-failed") || !marks.has(".recorded")
                                   || id.app.isEmpty || m["askFirst"] as? Bool == true))
        }
        return out
    }

    /// The part being recorded now, in its first part (`.continued`): written or taken back.
    static func mark(head: String, part: String, root: URL, on: Bool) {
        guard isFolderName(head) else { return }
        let f = root.appendingPathComponent(head).appendingPathComponent(".continued")
        if on {
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent(head).path) else { return }
            PrivateFile.write(Data((part + "\n").utf8), to: f)
        } else if waitingFor(root.appendingPathComponent(head)) == part {
            try? FileManager.default.removeItem(at: f)
        }
    }

    /// The later part a first part waits for (its `.continued`), if any.
    static func waitingFor(_ head: URL) -> String? {
        guard let s = (try? String(contentsOf: head.appendingPathComponent(".continued"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), isFolderName(s) else { return nil }
        return s
    }

    /// The later part `part` will still join the first part `head` (as merge_parts.py's `coming`):
    /// it is there, still says it continues that one, and its run hasn't joined, given up or filed it.
    static func isComing(_ part: URL, to head: String) -> Bool {
        let marks = CallMarkers(part)
        guard isFolderName(part.lastPathComponent), FileManager.default.fileExists(atPath: part.path),
              CallMarkers.json(part.appendingPathComponent("meta.json"))["continues"] as? String == head else { return false }
        return ![".merged", ".skipped", ".merge-failed", ".filed", ".failed-\(Processor.maxAttempts)"].contains { marks.has($0) }
    }

    /// The first part `head` waits on a part still being recorded (`live`, or not ended yet): Home
    /// says "Rejoined". Once that part has ended its own run joins it; until then the call shows as
    /// any other call does.
    static func partRecording(head: URL, live: URL?) -> Bool {
        guard let part = waitingFor(head) else { return false }
        if live?.lastPathComponent == part { return true }
        let p = head.deletingLastPathComponent().appendingPathComponent(part, isDirectory: true)
        return isComing(p, to: head.lastPathComponent) && !CallMarkers(p).has(".recorded")
    }

    /// At start (after the recovery of an interrupted recording): a first part still waiting for a
    /// later part that will never join it stops waiting (its own run never comes to say so).
    static func tidy(root: URL) {
        let fm = FileManager.default
        for n in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where isFolderName(n) {
            let head = root.appendingPathComponent(n)
            guard fm.fileExists(atPath: head.appendingPathComponent(".continued").path) else { continue }
            let part = waitingFor(head)
            if part.map({ isComing(root.appendingPathComponent($0), to: n) }) != true {
                try? fm.removeItem(at: head.appendingPathComponent(".continued"))
                Log.write("\(n): its later part \(part ?? "?") won't join it; filed without it")
            }
        }
    }

    /// A short call kept for a rejoin (`.short`) that no rejoin came for: deleted, as any call too
    /// short to file is. Blocking: off the main thread. Returns the folders deleted.
    @discardableResult
    static func sweepShort(root: URL, now: Date = Date()) -> [String] {
        let fm = FileManager.default
        var gone: [String] = []
        for n in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where isFolderName(n) {
            let d = root.appendingPathComponent(n)
            func has(_ f: String) -> Bool { fm.fileExists(atPath: d.appendingPathComponent(f).path) }
            // Not one a rejoin is adding to (.continued, read before .short: joining takes both
            // away), nor one that was filed or is being filed by hand meanwhile (`--process`,
            // process.sh: neither takes .short away), nor one that got a part.
            guard !has(".continued"), !has(".filed"), !has(".parts.json"), !has(".lock"),
                  let t = (try? fm.attributesOfItem(atPath: d.appendingPathComponent(".short").path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(t) > shortKept else { continue }
            if (try? fm.removeItem(at: d)) != nil { gone.append(n) }
        }
        return gone
    }
}

extension AppController {
    /// The identity of the call being recorded, as known so far.
    func currentIdentity(_ call: DetectedCall) -> CallParts.Identity {
        CallParts.Identity(meetingURL: currentMeetingURL, eventKey: currentEventKey, eventIDs: currentEventIDs,
                           eventLinked: currentEventLinked, app: call.key, title: call.title,
                           zoomTabs: currentZoomTabs)
    }

    /// A rejoin of this call can be told as one now: by its meeting's code or number, or by its
    /// calendar event while that is still on. Else leaving it is waited out longer (a drop must not
    /// split it), and a short call of it isn't kept for a rejoin.
    func canBeToldAgain(_ call: DetectedCall, now: Date = Date()) -> Bool {
        let me = currentIdentity(call)
        return me.meeting != nil || (me.hasEvent && currentEventEnd.map { now < $0 } ?? false)
    }

    /// Once the call's meeting address or calendar event is known (or changes): is it the same
    /// meeting as an earlier recording, i.e. did the owner rejoin it? Then this recording is a later
    /// part of that call: meta.json says so ("continues"), the first part waits for it (.continued),
    /// and the badge and the notice say so. Only once the calendar has been looked at (an address
    /// alone may match a meeting that the event then tells apart) and the browser was asked for the
    /// address (the event alone may be the meeting before's, still on), and never after the owner said
    /// "Not the same call". Looked up off the main thread (it reads the recordings folder).
    func linkEarlierPart(_ rec: Recorder) {
        guard case .recording(let call?, let r, let dir, let started) = state, r === rec, !call.ask,
              currentEventLooked, currentAddressLooked, !currentSeparate else { return }
        let me = currentIdentity(call)
        let root = config.recordingsURL, name = dir.lastPathComponent
        DispatchQueue.global(qos: .utility).async {
            let earlier = me.isEmpty ? [] : CallParts.earlier(in: root)
            let head = CallParts.head(for: me, started: started, current: name, among: earlier)
            let part = head.map { CallParts.partNumber(head: $0, me: name, among: earlier) } ?? 1
            DispatchQueue.main.async {
                // Still this recording, and its meeting still the one looked up with.
                guard case .recording(_, let r2, _, _) = self.state, r2 === rec, !self.busy, !self.currentSeparate,
                      self.currentIdentity(call) == me else { return }
                self.setContinues(head ?? "", part: part, call: call, dir: dir, rec: rec)
            }
        }
    }

    /// This recording is part `part` of the call `head` started ("" : a call of its own). A first
    /// part it no longer continues is filed by itself (it may have stopped to wait for this one);
    /// the "Recording" notice and the badge say which it is.
    func setContinues(_ head: String, part: Int, call: DetectedCall, dir: URL, rec: Recorder) {
        let root = config.recordingsURL, name = dir.lastPathComponent
        guard head != currentContinues else {
            if !head.isEmpty && part != currentPart { currentPart = part; refreshIcon() }
            return
        }
        let old = currentContinues
        currentContinues = head
        currentPart = head.isEmpty ? 1 : part
        rewriteMeta(for: rec)
        if !old.isEmpty { releaseHead(old, part: name) }
        if head.isEmpty {
            Log.write("not the same meeting as \(old) after all: a call of its own")
            notify("● Recording this \(call.service) call", currentCallTitle(call) + liveHint(" · "),
                   category: "recording", id: Self.noteID("recording", dir))
        } else {
            CallParts.mark(head: head, part: name, root: root, on: true)
            clearNotification(Self.noteID("left", root.appendingPathComponent(head, isDirectory: true)))
            Log.write("rejoined the meeting of \(head): recorded as part \(part) of that call")
            // The "Recording" notice, replaced: this is the same call as before, not a new one.
            notify("● Recording again: you rejoined the \(call.service) call",
                   "Added to the same call as part \(part), and filed with it as one when it ends. Not the same call? Say so in the menu bar menu.",
                   category: "recording", id: Self.noteID("recording", dir))
        }
        refreshIcon()
    }

    /// The first part `head` no longer waits for the recording `part`: filed by itself now (it may
    /// have stopped to wait), unless it is a short call kept only for a rejoin (`.short`).
    func releaseHead(_ head: String, part: String) {
        let root = config.recordingsURL
        CallParts.mark(head: head, part: part, root: root, on: false)
        let d = root.appendingPathComponent(head, isDirectory: true)
        // (Not one waiting on the owner's answer to where it goes: it is filed once they answer.)
        let marks = CallMarkers(d)
        if config.autoProcess, !marks.has(".short"), !marks.has(".asking") {
            processor.enqueue(d)
        }
    }

    /// The menu's "Not the same call": the owner says this recording isn't the rest of the earlier
    /// call. It becomes a call of its own, and stays one for the rest of this recording.
    @objc func notTheSameCall() {
        guard !busy, case .recording(let call?, let rec, let dir, _) = state, !currentContinues.isEmpty else { return }
        Log.write("the owner says this isn't the same call as \(currentContinues)")
        currentSeparate = true
        setContinues("", part: 1, call: call, dir: dir, rec: rec)
    }
}
