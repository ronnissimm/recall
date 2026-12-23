import Foundation

/// Runs pipeline/process.sh (transcribe locally, then `claude -p` files it to Notion)
/// for finished calls, one at a time. Marker files in each call folder make it
/// resumable: .recorded → .transcribed → .filed (or .failed-N).
final class Processor {
    private let q = DispatchQueue(label: "processor")
    private var queued: [URL] = []
    private var running = false
    var onChange: ((String?) -> Void)?
    var onDone: ((URL, Bool) -> Void)?
    /// The call's type is set to "ask": the owner chooses where it goes (ask.json in the folder).
    var onAsk: ((URL) -> Void)?
    /// A filed call was sent again to a destination that had failed (deliver.py): true when all went through.
    var onDelivery: ((URL, Bool) -> Void)?
    /// The call folder was deleted or moved before it was filed: dropped (its notices can go).
    var onGone: ((URL) -> Void)?
    /// A later part of a call joined its first part (the folder given): what was shown for that
    /// first part (an ask card) is out of date.
    var onMerged: ((URL) -> Void)?
    /// The call isn't filed now: a later part of it is being recorded, and it is filed with that
    /// part once it ends. Nothing else is said about this run (`CallRecorder --process` ends on it).
    var onWaiting: ((URL) -> Void)?
    static let maxAttempts = 3
    /// Looks at a call another Mac is still filing before the normal retries decide (waitBeforeRecheck).
    static let maxWaits = 12
    /// Tries at sending a filed call to a destination that failed (a folder, a webhook), 20 min apart and more.
    static let maxDeliveryAttempts = 5

    private var current: URL?

    func enqueue(_ dir: URL) {
        // One form for every caller (a folder URL from a listing ends in "/", a built one doesn't).
        let dir = URL(fileURLWithPath: dir.standardizedFileURL.path, isDirectory: true)
        q.async {
            // Skip a call that is queued, running now, or already done (timers and Retry can overlap).
            if self.queued.contains(dir) || self.current == dir { return }
            if Self.done(dir) { return }
            // Deleted (or moved) while it waited for a retry: nothing left to file.
            if Self.gone(dir) { Log.call(dir, "the call folder is gone; not filing it"); self.onGone?(dir); return }
            // The recordings folder isn't there now (a disk not mounted): look again later.
            if Self.away(dir) { self.lookAgainLater(dir); return }
            self.queued.append(dir)
            self.pump()
        }
    }

    /// Queued or being processed right now (from any thread).
    func holds(_ dir: URL) -> Bool {
        let dir = URL(fileURLWithPath: dir.standardizedFileURL.path, isDirectory: true)
        return q.sync { queued.contains(dir) || current == dir }
    }

    /// Filed, and sent everywhere it goes (a destination that failed leaves .deliver-pending).
    static func done(_ dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent(".filed").path)
            && !fm.fileExists(atPath: dir.appendingPathComponent(".deliver-pending").path)
    }

    /// The call folder isn't there any more (the owner deleted or moved it): it is missing while the
    /// recordings folder around it is there.
    static func gone(_ dir: URL) -> Bool {
        let fm = FileManager.default
        return !fm.fileExists(atPath: dir.path) && fm.fileExists(atPath: dir.deletingLastPathComponent().path)
    }

    /// The call folder can't be seen because the recordings folder isn't there either (an external or
    /// network disk not mounted now): not gone, only away for a while.
    static func away(_ dir: URL) -> Bool {
        let fm = FileManager.default
        return !fm.fileExists(atPath: dir.path) && !fm.fileExists(atPath: dir.deletingLastPathComponent().path)
    }

    /// Look at a call again in 10 minutes (on q, or from run).
    private func lookAgainLater(_ dir: URL) {
        Log.call(dir, "the recordings folder isn't there now; looking again in 10 min")
        q.asyncAfter(deadline: .now() + 10 * 60) { [weak self] in self?.enqueue(dir) }
    }

    static func deliveryAttempts(_ dir: URL) -> Int {
        (1...maxDeliveryAttempts).filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent(".deliver-failed-\($0)").path) }.count
    }

    /// Re-queue calls that were recorded but never filed (app crash, offline, reboot), and filed
    /// calls a destination still has to get. With `autoProcess` off nothing is filed by itself:
    /// recorded calls wait for the owner (Recent calls → File this call now); a call that is
    /// filed already still goes to the destinations it missed.
    func resumePending(root: URL, autoProcess: Bool = true) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        var waiting = 0
        defer { if waiting > 0 { Log.write("\(waiting) recorded call(s) wait to be filed by hand (File now: filing is off, or the drive was nearly full)") } }
        for d in items.sorted(by: { $0.path < $1.path }) {
            // A link to a call folder somewhere else isn't one of these calls (CallItem.isCallFolder).
            if (try? fm.attributesOfItem(atPath: d.path))?[.type] as? FileAttributeType == .typeSymbolicLink { continue }
            let marks = CallMarkers(d)
            let has = marks.has
            if has(".filed") {
                if has(".deliver-pending") {
                    // Each start of the app is a fresh round of tries (the owner may have fixed it).
                    for n in 1...Self.maxDeliveryAttempts { try? fm.removeItem(at: d.appendingPathComponent(".deliver-failed-\(n)")) }
                    Log.call(d, "sending the filed call to its destinations again")
                    enqueue(d)
                }
                continue
            }
            // A later part of a call joined its first part (.merged): filed with that one.
            // A short call kept only for a rejoin (.short): filed only with the part that joins it.
            guard has(".recorded"), !has(".skipped"), !has(".asking"), !has(".merged"), !has(".short") else { continue }
            // Filing off, or stopped for want of space (.space-hold): filed by hand (File now).
            guard autoProcess, !has(".space-hold") else { waiting += 1; continue }
            if marks.failures >= Self.maxAttempts { continue }
            Log.call(d, "resuming an unfinished call")
            enqueue(d)
        }
    }

    private func pump() {
        guard !running, !queued.isEmpty else { return }
        let dir = queued.removeFirst()
        running = true
        current = dir
        onChange?(dir.lastPathComponent)
        // Already filed: this run only sends it to a destination that failed before.
        let deliveryOnly = FileManager.default.fileExists(atPath: dir.appendingPathComponent(".filed").path)
        DispatchQueue.global().async {
            let ok = self.run(dir, deliveryOnly: deliveryOnly)
            self.q.async {
                self.running = false
                self.current = nil
                // A later part that will never join its first part now (filed on its own, failed for
                // good): that first part stops waiting for it and is filed.
                if let head = Self.headWaiting(on: dir) {
                    try? FileManager.default.removeItem(at: head.appendingPathComponent(".continued"))
                    Log.call(head, "its later part \(dir.lastPathComponent) won't join it; filed without it")
                    // (A short call kept only for a rejoin isn't filed by itself.)
                    let marks = CallMarkers(head)
                    if !marks.has(".short") && !marks.has(".asking") { self.enqueue(head) }
                }
                self.onChange?(self.queued.first?.lastPathComponent)
                // A folder that is gone was dropped, and one that is away is looked at again later:
                // nothing to say about either. Nor about a part of a call filed with another (nil).
                if FileManager.default.fileExists(atPath: dir.path) {
                    guard let ok else { self.pump(); return }
                    if deliveryOnly { self.onDelivery?(dir, ok) } else { self.onDone?(dir, ok) }
                } else if Self.gone(dir) {
                    self.onGone?(dir)
                }
                self.pump()
            }
        }
    }

    /// The last line of a log file that says something (its last 4 KB read), at most `max` characters.
    static func lastLogLine(_ url: URL, max: Int = 300) -> String {
        guard let h = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > 4096 ? end - 4096 : 0)
        let tail = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        // Not the run's own "=== … exit N" end line or a "--- " step line: the line before says why.
        return tail.split(whereSeparator: \.isNewline).last {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("=== ") && !t.hasPrefix("--- ")
        }
            .map { String($0.prefix(max)) } ?? ""
    }

    /// nil: nothing to say about this folder (a part of a call filed with its first part, or a call
    /// waiting for its part being recorded now).
    private func run(_ dir: URL, deliveryOnly: Bool) -> Bool? {
        if Self.gone(dir) { Log.call(dir, "the call folder is gone; not filing it"); return false }
        if Self.away(dir) { lookAgainLater(dir); return false }
        // Filed now by any way (File now, Change type, a part joining it): the low-space hold is over.
        if !deliveryOnly { try? FileManager.default.removeItem(at: dir.appendingPathComponent(".space-hold")) }
        Log.call(dir, "filing: running the pipeline (its own log: pipeline.log in the call folder)")
        // process.sh writes its own log into the call folder; what it says before that (a folder
        // that is gone) comes back here.
        let began = Date()
        guard let r = Pipeline.run(script: "process.sh", args: [dir.path], mergeErrors: true) else { return false }
        let said = r.lastLine(300)
        // The exit code by its name ("exited 20 (deferred)"), and as an ERROR when it is a failure.
        let how = r.status.map { "exited \($0)" + (r.exit.map { " (\($0))" } ?? "") } ?? "was stopped by a signal"
        let line = "filing: pipeline \(how) after \(Int(Date().timeIntervalSince(began))) s" + (said.isEmpty ? "" : ": \(said)")
        if r.status == nil {
            Log.call(dir, "WARN " + line)   // stopped by a signal: the app quitting, an update
        } else if r.exit?.isFailure ?? true {
            // process.sh writes into the call's pipeline.log: its last line is usually the reason.
            let why = Self.lastLogLine(dir.appendingPathComponent("pipeline.log"))
            Log.callError(dir, line + (why.isEmpty || why == said ? "" : " | pipeline.log ends: \(why)"))
        } else { Log.call(dir, line) }
        // Killed by a signal: no exit code (nil here).
        let end = r.exit
        if end == .filed { return true }
        if end == .merged {
            // A later part of a call the owner left and rejoined: the first part is filed again with it.
            if let head = Self.mergedHead(of: dir) {
                Log.call(dir, "joined \(head.lastPathComponent); filing that call with it")
                onMerged?(head)
                enqueue(head)
            }
            return nil
        }
        if end == .continued {
            // Its later part is still being recorded: that part's own run queues this one again.
            // One already recorded (filing was off, or its run is still to come) is filed now: it
            // joins this one, which is then queued again.
            if let part = CallParts.waitingFor(dir) {
                let p = dir.deletingLastPathComponent().appendingPathComponent(part, isDirectory: true)
                if CallMarkers(p).has(".recorded"), !CallMarkers(p).has(".space-hold"), CallParts.isComing(p, to: dir.lastPathComponent) {
                    Log.call(dir, "its later part \(part) is recorded; filing that first")
                    enqueue(p)
                    return nil
                }
            }
            if CallParts.waitingFor(dir).map({ CallParts.isComing(dir.deletingLastPathComponent().appendingPathComponent($0, isDirectory: true),
                                                                   to: dir.lastPathComponent) }) != true {
                // Let go of meanwhile ("Not the same call", another meeting after all): its enqueue
                // came while this run held it and was dropped. Filed now, in a moment.
                q.asyncAfter(deadline: .now() + 1) { [weak self] in self?.enqueue(dir) }
                return nil
            }
            Log.call(dir, "a later part of this call is being recorded; filed together with it")
            onWaiting?(dir)
            return nil
        }
        if end == .gone {
            // Deleted or moved since it was queued: nothing to retry, no marker (there is no folder).
            return false
        }
        if end == .deliveryFailed {
            // Filed, but a destination (a folder, a webhook) didn't take it: only that is tried
            // again (process.sh sees .filed and runs deliver.py alone), 20, 40, 60… min later.
            let n = Self.deliveryAttempts(dir) + 1
            FileManager.default.createFile(atPath: dir.appendingPathComponent(".deliver-failed-\(min(n, Self.maxDeliveryAttempts))").path, contents: nil)
            if n < Self.maxDeliveryAttempts {
                Log.call(dir, "a destination failed; sending again in \(n * 20) min")
                q.asyncAfter(deadline: .now() + Double(n) * 20 * 60) { [weak self] in self?.enqueue(dir) }
            }
            // The filing run: the call itself was filed, so its card and notice still show (they
            // name what failed). A delivery-only run that failed again is never a success, also
            // not the first one after a restart (which starts the count of tries afresh).
            return !deliveryOnly
        }
        if end == .busy {
            // Another run holds this call folder (e.g. a manual --process). Not a failure:
            // look again later in case that run dies without finishing.
            q.asyncAfter(deadline: .now() + 10 * 60) { [weak self] in self?.enqueue(dir) }
            return true
        }
        let fm = FileManager.default
        if end == .deferred {
            // Other Macs file into the same database: give them a few minutes to claim it first.
            let secs = Double((try? String(contentsOf: dir.appendingPathComponent(".deferred"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 300
            Log.call(dir, "letting other Macs claim it first; filing in \(Int(secs)) s")
            q.asyncAfter(deadline: .now() + max(30, min(secs, 900))) { [weak self] in self?.enqueue(dir) }
            return true
        }
        if end == .needsSetup {
            // No Notion database set up yet: not a failure. Hold it; look again every 30 min.
            fm.createFile(atPath: dir.appendingPathComponent(".needs-setup").path, contents: nil)
            q.asyncAfter(deadline: .now() + 30 * 60) { [weak self] in self?.enqueue(dir) }
            return true
        }
        try? fm.removeItem(at: dir.appendingPathComponent(".needs-setup"))
        // No longer waiting for a place: if it ever waits for one again, that is said again.
        try? fm.removeItem(at: dir.appendingPathComponent(".needs-setup-told"))
        if end == .asking {
            // The owner chooses where this one goes; the app asks and enqueues it again with the answer.
            fm.createFile(atPath: dir.appendingPathComponent(".asking").path, contents: nil)
            onAsk?(dir)
            return true
        }
        if end == .waitingOtherMac {
            // A teammate's Mac is still writing this call's Notion page (not a failure). Look again
            // soon at first (it usually takes a few minutes), then less often; after 12 looks (~4 h)
            // stop waiting and let the normal retries decide. A page claimed long ago and untouched
            // since is taken over by the filing session itself (prompt.md, "it gave up").
            let waits = CallMarkers(dir).waits
            if let wait = Self.waitBeforeRecheck(after: waits) {
                fm.createFile(atPath: dir.appendingPathComponent(".waiting-\(waits + 1)").path, contents: nil)
                Log.call(dir, "the other Mac is still filing it; checking again in \(Int(wait / 60)) min")
                q.asyncAfter(deadline: .now() + wait) { [weak self] in self?.enqueue(dir) }
                return true
            }
        }
        let n = ((1...Self.maxAttempts).first { !fm.fileExists(atPath: dir.appendingPathComponent(".failed-\($0)").path) }) ?? Self.maxAttempts
        fm.createFile(atPath: dir.appendingPathComponent(".failed-\(n)").path, contents: nil)
        if n < Self.maxAttempts {
            // Offline, Claude busy, Notion down: try again by itself later.
            let wait = Double(n) * 20 * 60
            Log.call(dir, "will retry in \(Int(wait / 60)) min (attempt \(n + 1) of \(Self.maxAttempts))")
            q.asyncAfter(deadline: .now() + wait) { [weak self] in self?.enqueue(dir) }
        }
        return false
    }

    /// The first part still waiting (.continued) for the later part `part`, which won't join it now.
    static func headWaiting(on part: URL) -> URL? {
        guard let h = CallMarkers.json(part.appendingPathComponent("meta.json"))["continues"] as? String,
              CallParts.isFolderName(h) else { return nil }
        let head = part.deletingLastPathComponent().appendingPathComponent(h, isDirectory: true)
        guard CallParts.waitingFor(head) == part.lastPathComponent, !CallParts.isComing(part, to: h) else { return nil }
        return head
    }

    /// The first part of the call that this later part joined (named in its .merged), beside it.
    static func mergedHead(of dir: URL) -> URL? {
        guard let name = (try? String(contentsOf: dir.appendingPathComponent(".merged"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), CallParts.isFolderName(name) else { return nil }
        return dir.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
    }

    /// Seconds before looking again at a call another Mac is still filing, after `waits` looks so
    /// far: 3, 5, 10, 15, 20 min, then every 30 min; nil after 12 looks (~4 h in all).
    static func waitBeforeRecheck(after waits: Int) -> Double? {
        let minutes = [3.0, 5, 10, 15, 20]
        guard waits < maxWaits else { return nil }
        return (waits < minutes.count ? minutes[waits] : 30) * 60
    }
}
