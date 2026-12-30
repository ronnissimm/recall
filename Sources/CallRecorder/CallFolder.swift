import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

/// What is written into a call's folder while it is recorded: meta.json, the Contacts card of the
/// person on the call, the meeting address, and the recovery of a recording cut off by a crash.
extension AppController {
    /// A call cut off by a crash, force quit or power loss has a start-only meta.json and no
    /// .recorded marker. Its audio is readable up to the last 10 s fragment: close it off from the
    /// files' last write time and process it like any other call.
    /// One whose files were finished (meta.json has its end) but that the app stopped before marking
    /// is marked now, as it is.
    func recoverInterrupted() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: config.recordingsURL, includingPropertiesForKeys: nil)) ?? []
        for d in dirs where !d.lastPathComponent.hasPrefix("_") {
            let has = { (n: String) in fm.fileExists(atPath: d.appendingPathComponent(n).path) }
            guard has("meta.json"), !has(".recorded"), !has(".skipped"), !has(".filed"),
                  let data = try? Data(contentsOf: d.appendingPathComponent("meta.json")),
                  var m = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let s = m["startedAt"] as? String,
                  let started = ISO8601DateFormatter().date(from: s) else { continue }
            // The owner was deleting it when that was cut off (meeting_removal.py): never filed again.
            // It stays on Home as interrupted, to delete once more.
            if ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).contains(where: { $0.hasPrefix(".removing-") }) {
                Log.call(d, "a deletion of this call didn't finish; not recovering it")
                continue
            }
            // A trim of the end the app didn't get to finish (TailTrim): its half-written copy.
            for f in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] where f.hasPrefix(".trim-") {
                try? fm.removeItem(at: d.appendingPathComponent(f))
            }
            var last = started, audio: Int64 = 0
            for f in ["mic.m4a", "system.m4a", "screen.mp4"] {
                let a = try? fm.attributesOfItem(atPath: d.appendingPathComponent(f).path)
                if let t = a?[.modificationDate] as? Date { last = max(last, t) }
                if f != "screen.mp4", let n = a?[.size] as? Int64 { audio += n }
            }
            if m["endedAt"] != nil {
                // Saved whole: the app stopped between writing its end and marking it (stopRecording).
                let dur = (m["durationSeconds"] as? NSNumber)?.doubleValue ?? last.timeIntervalSince(started)
                // As stopRecording decides: a short call is dropped, a short manual recording is kept.
                let manual = (m["detectedBundle"] as? String ?? "").isEmpty
                // A later part of a call is kept however short (it goes with the first part).
                let part = !(m["continues"] as? String ?? "").isEmpty
                let usable = audio >= 16_384 && (manual || part || dur >= config.minimumCallSeconds)
                fm.createFile(atPath: d.appendingPathComponent(usable ? ".recorded" : ".skipped").path, contents: nil)
                Log.call(d, "saved recording was never marked; " + (usable ? "marked as recorded" : "too short or no audio; skipped"))
                continue
            }
            let dur = last.timeIntervalSince(started)
            if audio < 16_384 || (dur < config.minimumCallSeconds && (m["continues"] as? String ?? "").isEmpty) {
                Log.call(d, "interrupted recording has no usable audio; skipping it")
                fm.createFile(atPath: d.appendingPathComponent(".skipped").path, contents: nil)
                continue
            }
            let iso = ISO8601DateFormatter(); iso.timeZone = .current; iso.formatOptions = [.withInternetDateTime]
            m["endedAt"] = iso.string(from: last)
            m["durationSeconds"] = Int(dur)
            m["recovered"] = "The app stopped during this call (crash, force quit or power loss); the end may be cut."
            if let out = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: d.appendingPathComponent("meta.json"))
            }
            fm.createFile(atPath: d.appendingPathComponent(".recorded").path, contents: nil)
            Log.call(d, "recovered an interrupted recording (\(Int(dur)) s)")
            notify("Recovered an interrupted call", "\(d.lastPathComponent): the app stopped during it. "
                   + (config.autoProcess ? "Filing what was recorded." : "What was recorded is kept; filing is off."),
                   id: Self.noteID("filing", d))
        }
    }

    func writeMeta(dir: URL, call: DetectedCall?, started: Date, ended: Date?, offsets: [String: Double]) {
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        iso.formatOptions = [.withInternetDateTime]
        var m: [String: Any] = [
            "app": call?.service ?? "Manual recording",
            // The calendar event's title when known, else what the window's says, else who the call
            // is with, else the app: never an address or a meeting code (the analysis names it later).
            "title": currentCallTitle(call),
            // The window's own title, kept apart: the pipeline finds the same call on other Macs by
            // the meeting code in it when the browser didn't give the address.
            "windowTitle": String((call?.title ?? "").prefix(300)),
            // The calendar event's own title, so the name can be worked out again from what was known.
            "eventTitle": currentEventTitle,
            "eventKey": currentEventKey,
            // The same event from the other calendar, and whether it has a meeting link (CallParts.Identity).
            "eventIDs": currentEventIDs.sorted(),
            "eventLinked": currentEventLinked,
            // Recorded only after asking (WhatsApp…): never taken for the first part of a rejoined call.
            "askFirst": call?.ask ?? false,
            "meetingURL": currentMeetingURL,
            "zoomTabs": currentZoomTabs.sorted(),
            "detectedBundle": call?.key ?? "",
            "startedAt": iso.string(from: started),
            "timeZone": TimeZone.current.identifier,
            "ownerName": config.ownerName,
            "trackOffsets": offsets,
            "files": ["screen": "screen.mp4", "mic": "mic.m4a (\(config.ownerName)'s microphone)", "system": "system.m4a (call audio: the other side)"],
        ]
        if let who = currentContact { m["contact"] = who }
        // When the matched calendar event was to end: a later call on the same link after it is the
        // next meeting, not a rejoin (CallParts.Earlier.ranItsTime).
        if !currentEventKey.isEmpty, let end = currentEventEnd { m["eventEnd"] = iso.string(from: end) }
        // The owner left this meeting and came back: the first part of the call (merge_parts.py).
        if !currentContinues.isEmpty { m["continues"] = currentContinues }
        // Who was invited, from the calendar event the call matched (the pipeline reads this).
        // Always written, empty when no event matched: the pipeline then trusts no one as invited,
        // rather than falling back to the attendees a filing session wrote after reading the call.
        m["invitees"] = currentInvitees
        m["ownerDomains"] = currentOwnerDomains
        if let ended {
            m["endedAt"] = iso.string(from: ended)
            m["durationSeconds"] = Int(ended.timeIntervalSince(started))
        }
        // Written more than once while the call is recorded: whole or not at all.
        if let d = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        }
    }

    /// The call's name while it is recorded (meta.json, the live cards): see CallTitle.plain.
    func currentCallTitle(_ call: DetectedCall?) -> String {
        var people: [String] = []
        if let c = currentContact {
            if let n = c["name"] as? String, !n.isEmpty { people.append(n) } else if let p = (c["phones"] as? [String])?.first { people.append(p) }
        }
        people += currentInvitees.compactMap { $0["name"] }
        return CallTitle.plain(service: call?.service ?? "", title: call?.title ?? "", event: currentEventTitle, people: people)
    }

    /// meta.json again while the call is recorded: the meeting's address, the Contacts card and the
    /// invite's people arrive after the start, and a call cut off by a crash is recovered from
    /// this file, so it should hold them by then. Not while starting or stopping (those write it).
    func rewriteMeta(for rec: Recorder) {
        guard !busy, case .recording(let call, let r, let dir, let started) = state, r === rec else { return }
        writeMeta(dir: dir, call: call, started: started, ended: nil, offsets: [:])
    }

    /// The calendar event the call matched (Brief.swift looks it up): its people go into meta.json
    /// as "invitees", name and email each, without the owner, and its title becomes the call's.
    /// `replace`: another event than the one noted before (repickEvent): what it doesn't have is
    /// taken back too.
    func noteEvent(title: String, people: [[String: Any]], rec: Recorder, replace: Bool = false, key: String = "",
                   ids: Set<String> = [], linked: Bool = false, end: Date? = nil, start: Date? = nil) {
        guard case .recording(_, let r, _, _) = state, r === rec else { return }
        let invitees = MeetingJoin.invitees(people)
        let own = MeetingJoin.ownerDomains(people)
        let t = CallTitle.clean(title)
        if !key.isEmpty {
            currentEventEnd = end
            currentEventStart = start
            currentEventDeclined = Set(people.filter { $0["declined"] as? Bool == true }.compactMap { ($0["email"] as? String)?.lowercased() })
        }
        if !key.isEmpty && (key != currentEventKey || ids != currentEventIDs || linked != currentEventLinked) {
            currentEventKey = key
            currentEventIDs = ids
            currentEventLinked = linked
            rewriteMeta(for: rec)
            linkEarlierPart(rec)   // the same meeting rejoined: one call
        }
        if replace {
            guard invitees != currentInvitees || t != currentEventTitle || own != currentOwnerDomains else { return }
            currentInvitees = invitees
            currentOwnerDomains = own
            currentEventTitle = t
            rewriteMeta(for: rec)
            return
        }
        guard (!invitees.isEmpty && invitees != currentInvitees) || (!t.isEmpty && t != currentEventTitle)
                || (!own.isEmpty && own != currentOwnerDomains) else { return }
        if !invitees.isEmpty { currentInvitees = invitees }
        if !own.isEmpty { currentOwnerDomains = own }
        if !t.isEmpty { currentEventTitle = t }
        rewriteMeta(for: rec)
    }

    // MARK: video retention (deleteVideoAfterDays)

    /// Once in the 2-second loop: at start and then once a day, off the main thread, delete the
    /// screen video of calls filed more than `deleteVideoAfterDays` days ago (0: keep forever).
    /// Never of the call being recorded or of one the processor holds.
    func deleteOldVideosIfDue() {
        let days = config.deleteVideoAfterDays, root = config.recordingsURL, processor = self.processor
        guard days > 0, Date().timeIntervalSince(lastVideoSweep) >= 24 * 3600 else { return }
        lastVideoSweep = Date()
        var recording: String?
        if case .recording(_, _, let dir, _) = state { recording = dir.standardizedFileURL.path }
        let live = recording
        DispatchQueue.global(qos: .utility).async {
            let done = Self.deleteOldVideos(root: root, days: days) { d in
                d.standardizedFileURL.path == live || processor.holds(d)
            }
            if !done.isEmpty { Log.write("deleted the screen video of \(done.count) call(s) filed over \(days) days ago: \(done.joined(separator: ", "))") }
        }
    }

    /// A call folder's screen video: screen.mp4, or a part of it (screen-2.mp4, screen.part2.mp4).
    nonisolated static func isScreenVideo(_ name: String) -> Bool {
        name == "screen.mp4" || (name.hasSuffix(".mp4") && (name.hasPrefix("screen-") || name.hasPrefix("screen.")))
    }

    /// Deletes the screen video (nothing else) of every call folder in `root` whose .filed marker
    /// is more than `days` days old, except the folders `skip` names. Returns those folders' names.
    nonisolated static func deleteOldVideos(root: URL, days: Int, now: Date = Date(), skip: (URL) -> Bool) -> [String] {
        guard days > 0 else { return [] }
        let fm = FileManager.default
        let limit = now.addingTimeInterval(-Double(days) * 86400)
        var done: [String] = []
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for d in dirs.sorted(by: { $0.path < $1.path }) where !d.lastPathComponent.hasPrefix("_") {
            // A later part of a rejoined call (.merged) is filed with its first part: by that one's .filed.
            let filedBy = fm.fileExists(atPath: d.appendingPathComponent(".merged").path) ? (Processor.mergedHead(of: d) ?? d) : d
            guard let filed = (try? fm.attributesOfItem(atPath: filedBy.appendingPathComponent(".filed").path))?[.modificationDate] as? Date,
                  filed < limit, !skip(d) else { continue }
            var removed = false
            for name in ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []) where isScreenVideo(name) {
                if (try? fm.removeItem(at: d.appendingPathComponent(name))) != nil { removed = true }
            }
            if removed { done.append(d.lastPathComponent) }
        }
        return done
    }

    /// Who a one-to-one app call (WhatsApp, FaceTime…) is with, from the call window's title:
    /// the matching Contacts card (name, company, job title, phones, emails), or the number itself
    /// when the title is one. Asks for Contacts access the first time; nil when there's nothing.
    static func contactInfo(_ title: String) -> [String: Any]? {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 2, t.count <= 80 else { return nil }
        let digits = t.filter(\.isNumber)
        if digits.count >= 7, t.allSatisfy({ $0.isNumber || " +-()".contains($0) }) {
            return ["phones": [t], "source": "call window title"]
        }
        let store = CNContactStore()
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .notDetermined:
            store.requestAccess(for: .contacts) { ok, _ in Log.write("contacts permission: \(ok)") }
            return nil
        case .authorized: break
        default: return nil
        }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey, CNContactJobTitleKey,
                    CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        guard let found = try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: t), keysToFetch: keys),
              found.count == 1, let c = found.first else { return nil }   // only an unambiguous match
        // The lookup above also matches on part of a name: take the card only when the window
        // title is that person's whole name.
        let full = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        guard !full.isEmpty, t.compare(full, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame else { return nil }
        var out: [String: Any] = ["name": full, "source": "Contacts"]
        if !c.organizationName.isEmpty { out["company"] = c.organizationName }
        if !c.jobTitle.isEmpty { out["jobTitle"] = c.jobTitle }
        let phones = c.phoneNumbers.map { $0.value.stringValue }, emails = c.emailAddresses.map { $0.value as String }
        if !phones.isEmpty { out["phones"] = phones }
        if !emails.isEmpty { out["emails"] = emails }
        return out
    }

    /// The meeting's address when the browser shows it (used to match the same call across Macs,
    /// to find its calendar event and to tell a rejoin of the same meeting: CallParts). Only an
    /// address that is this call's own: an older meeting tab left open is another meeting, and
    /// taking it would file this call with that one. "" when it can't be told.
    static func meetingURL(_ c: DetectedCall, _ config: Config) -> String {
        // Found by its tab's address: that address, unless it was a guess among several meeting tabs.
        if c.title.hasPrefix("http") { return c.tabGuessed ? "" : c.title }
        guard c.isBrowser, let b = NSRunningApplication(processIdentifier: c.ownerPID)?.bundleIdentifier else { return "" }
        // A Meet window title carries the room code: only that room's tab counts (an old Meet
        // tab left open must not give this Mac a different call key than the other Mac).
        if let r = c.title.range(of: "[a-z]{3}-[a-z]{4}-[a-z]{3}", options: .regularExpression) {
            let code = String(c.title[r])
            return CallDetector.tabURLs(b).first { $0.contains(code) } ?? ""
        }
        // Found by its window's title: the tab in front of that window, never the first meeting
        // tab in the browser's own order.
        guard let windows = CallDetector.browserWindows(pid: c.ownerPID) else { return "" }
        return CallDetector.callTabURL(title: c.title, service: c.service, patterns: config.browserMeetingURLs, in: windows)
    }
}

/// Cutting the wait after a call off its files: when a call ends by itself the app keeps
/// recording for the few seconds of the grace period (in case it was only a blip), and whatever
/// was said in that time (often the people in the room talking about the call) is not part of the call.
enum TailTrim {
    static let tracks: [(file: String, key: String, type: AVFileType)] =
        [("mic.m4a", "mic", .m4a), ("system.m4a", "system", .m4a), ("screen.mp4", "video", .mp4)]

    /// Cuts the last `seconds` of the recording off every track in `dir`, in place. Tracks start
    /// at `offsets` (seconds after the first one). The audio tracks run without gaps to the stop,
    /// so they mark where the recording ended; the screen track may end earlier (frames come
    /// only when something changes) and is cut at the same moment, not by the same amount.
    /// A track that can't be trimmed is left whole. Returns the names of the trimmed tracks.
    @discardableResult
    static func trim(dir: URL, seconds: Double, offsets: [String: Double]) async -> [String] {
        guard seconds > 0 else { return [] }
        var ends: [String: (url: URL, start: Double, end: Double)] = [:]
        for t in tracks {
            let url = dir.appendingPathComponent(t.file)
            guard FileManager.default.fileExists(atPath: url.path),
                  let d = try? await AVURLAsset(url: url).load(.duration), d.isNumeric else { continue }
            let start = offsets[t.key] ?? 0
            ends[t.key] = (url, start, start + CMTimeGetSeconds(d))
        }
        guard let recordingEnd = ["mic", "system"].compactMap({ ends[$0]?.end }).max() else { return [] }
        let cutAt = recordingEnd - seconds
        var done: [String] = []
        for t in tracks {
            guard let e = ends[t.key], e.end > cutAt else { continue }
            if await trimFile(e.url, keep: cutAt - e.start, as: t.type) { done.append(t.file) }
        }
        return done
    }

    static func trimFile(_ url: URL, keep: Double, as type: AVFileType) async -> Bool {
        guard keep >= 1 else { return false }   // nothing worth keeping: leave it, the length check decides
        let asset = AVURLAsset(url: url)
        guard let ex = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { return false }
        ex.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: keep, preferredTimescale: 600))
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".trim-" + url.lastPathComponent)
        try? FileManager.default.removeItem(at: tmp)
        do {
            try await ex.export(to: tmp, as: type)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            Log.write("could not trim the end of \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }
}
