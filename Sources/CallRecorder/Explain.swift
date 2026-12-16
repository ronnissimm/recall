import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

/// Live "Explain that" and "Summarize": the last stretch of the call, transcribed on the Mac and
/// answered by Claude in a floating card. Pressing again right away goes twice as far back.
enum LiveAsk: String { case explain, summarize }

extension AppController {
    // MARK: live "Explain that" and "Summarize"
    @objc func explainClicked() { liveAsk(.explain) }
    @objc func summarizeClicked() { liveAsk(.summarize) }

    /// Registers the shortcuts from the settings: the menu's always, Explain and Summarize while
    /// a call is recorded (so outside calls their keys type as usual). Runs again when they change.
    func applyShortcuts() {
        let recording: Bool
        if case .recording = state { recording = true } else { recording = false }
        Hotkey.setAll([
            (1, recording ? config.shortcut("explain") : nil, "explain", { [weak self] at in self?.liveAsk(.explain, pressedAt: at) }),
            (3, recording ? config.shortcut("summarize") : nil, "summarize", { [weak self] at in self?.liveAsk(.summarize, pressedAt: at) }),
            (2, config.shortcut("menu"), "menu", { [weak self] _ in self?.showMenuAtPointer() }),
        ])
    }

    /// The settings file changed since it was last read: take up its shortcuts now.
    func reloadShortcutsIfEdited() {
        let m = (try? FileManager.default.attributesOfItem(atPath: Config.fileURL.path))?[.modificationDate] as? Date
        guard let m, m != shortcutsReadAt else { return }
        shortcutsReadAt = m
        let filed = config.autoProcess
        config = Config.load()
        applyShortcuts()
        // Filing turned on again: the calls that waited are filed now.
        if !filed && config.autoProcess { processor.resumePending(root: config.recordingsURL, autoProcess: true) }
    }

    /// "⌃E explains what was just said, ⌃S summarizes the last minute" with the shortcuts as set.
    func liveHint(_ prefix: String = "") -> String {
        let parts = [config.shortcut("explain").map { "\($0.label) explains what was just said" },
                     config.shortcut("summarize").map { "\($0.label) summarizes the last minute" }].compactMap { $0 }
        return parts.isEmpty ? "" : prefix + parts.joined(separator: ", ")
    }

    /// Takes the last stretch of the live call (both sides, from memory): 30 s for Explain, 1 min for
    /// Summarize. A press within a few seconds of the last one doubles it (up to 16 min) and redoes the
    /// same card; any other press opens a card of its own. `pressedAt`: when the key went down (a
    /// press handled late still counts from then); a second press within `Lookback.bounce` of it is ignored.
    func liveAsk(_ kind: LiveAsk, pressedAt: Date = Date()) {
        guard case .recording(let call, let rec, let dir, let started) = state else {
            var c = CardContent(kind: kind == .explain ? .explain : .summary)
            c.body = "No call is being recorded right now."
            PopupPanel.show(c, countdown: 6)
            return
        }
        let now = pressedAt
        var lb = lookbacks[kind] ?? Lookback(base: kind == .explain ? 30 : 60, limit: Double(AudioRing.seconds))
        if lb.isBounce(now), liveCards[kind]?.isShown == true {
            Log.write("\(kind.rawValue): a second press within \(Lookback.bounce) s, ignored")
            return
        }
        // "Again" only while that card is still on screen: within the window, or still working on the
        // last answer (a long stretch can take longer than the window). Otherwise start over.
        let open = liveCards[kind].map { $0.isShown && !$0.isKept } ?? false
        let stillWorking = liveCards[kind]?.process != nil || liveCards[kind]?.isWorking == true
        let again = open && (lb.continues(at: now) || stillWorking)
        if !again { lb = Lookback(base: lb.base, limit: lb.limit, window: lb.window) }
        let seconds = lb.press(at: now, again: again)
        lookbacks[kind] = lb
        let elapsed = max(0, now.timeIntervalSince(started))
        let at = Int(elapsed)
        let stamp = String(format: "%d:%02d", at / 60, at % 60)
        let whole = seconds >= elapsed
        let span = whole ? "the call so far" : "the last " + lookbackLabel(seconds)
        // What stretch it covers and when in the call it was asked, over the answer.
        var card0 = CardContent(kind: kind == .explain ? .explain : .summary)
        card0.subtitle = span.prefix(1).uppercased() + span.dropFirst() + " · asked \(stamp) into the call"
        card0.body = (kind == .explain ? "Listening back to " : "Summarizing ") + span + "…"
        card0.bodyLines = kind == .explain ? 12 : 18   // a long answer is cut rather than too tall for the screen
        let card = card0
        let panel: PopupPanel
        if again, let p = liveCards[kind], p.isShown, !p.isKept {
            p.update(card, countdown: nil)
            panel = p
        } else {
            panel = PopupPanel.show(card, countdown: nil)
        }
        liveCards[kind] = panel
        panel.job += 1
        panel.process?.terminate()   // the shorter answer still being worked on is no longer wanted
        panel.process = nil
        let job = panel.job
        let owner = config.ownerName, model = config.explainModel
        let callTitle = currentCallTitle(call)
        Log.write("\(kind.rawValue) requested at \(stamp) (\(Int(seconds)) s back)")
        DispatchQueue.global(qos: .userInitiated).async {
            let sys = rec.liveSystem.last(seconds), mic = rec.liveMic.last(seconds)   // up to 16 min: not on the main thread
            let (heard, answer) = Self.explain(system: sys, mic: mic, owner: owner, model: model, title: callTitle,
                                               kind: kind, seconds: min(seconds, max(1, elapsed)), callDir: dir) { p in
                DispatchQueue.main.async {
                    if panel.job == job && panel.isShown { panel.process = p } else { p.terminate() }
                }
            }
            DispatchQueue.main.async {
                // Pressed again meanwhile: the longer one answers on this card instead.
                // Closed before the answer came: its helper was stopped, nothing to show or keep.
                guard panel.job == job, panel.isShown else { return }
                panel.process = nil
                self.lookbacks[kind]?.answered()
                // Keep a record in the call folder: the filing session can use what was unclear.
                let head = kind == .explain ? "## \(stamp)" : "## \(stamp) · summary of \(span)"
                let line = "\(head)\n" + (heard.isEmpty ? "" : "Heard: \(heard)\n") + "\n\(answer)\n\n"
                let f = dir.appendingPathComponent("explains.md")
                Log.q.sync {   // one writer at a time
                    // The throwing writes: a full disk must not end the app (see Log.write).
                    if let h = try? FileHandle(forWritingTo: f) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8)); try? h.close() }
                    else { try? ("# Explained and summarized live during the call\n\n" + line).write(to: f, atomically: true, encoding: .utf8) }
                }
                var done = card
                done.quote = heard
                done.body = answer.replacingOccurrences(of: "\n\n", with: "\n")
                panel.update(done, countdown: kind == .explain ? 45 : 60 + min(60, Int(seconds) / 10))
            }
        }
    }

    /// What was heard, as one quote: without the speaker labels the transcript's lines start with
    /// ("Them:", "<owner>:"), which read as part of the sentence once the lines are joined.
    static func plainHeard(_ heard: String, owner: String) -> String {
        let names = ["Them", owner].filter { !$0.isEmpty }.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return heard.replacingOccurrences(of: "(^|\\s)(?:\(names)):\\s*", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Blocking: Whisper on the two snippets, then Claude (pipeline/explain.py). Never throws.
    static func explain(system: [Float], mic: [Float], owner: String, model: String, title: String,
                        kind: LiveAsk = .explain, seconds: Double = 30, callDir: URL? = nil,
                        started: ((Process) -> Void)? = nil) -> (String, String) {
        guard ExternalAccess.processingAllowed() else { return ("", "Call processing is paused in Settings.") }
        let local = ExternalAccess.localModelConfigured()
        let fm = FileManager.default
        let work = Config.supportDir.appendingPathComponent("explain/\(UUID().uuidString)")
        defer { try? fm.removeItem(at: work) }
        var heard = "", answer = "Something went wrong; see the log."
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            try AudioRing.writeWAV(system, to: work.appendingPathComponent("system.wav"))
            try AudioRing.writeWAV(mic, to: work.appendingPathComponent("mic.wav"))
            guard let r = Pipeline.run(script: "explain.py",
                                       // The call's folder: the tokens it uses are counted there (usage.py).
                                       args: [work.path, owner, local ? "" : claudePath(), local ? "" : model, title, kind.rawValue, String(Int(seconds.rounded()))]
                                           + (callDir.map { [$0.path] } ?? []),
                                       started: started) else { return (heard, answer) }
            if let j = try? JSONSerialization.jsonObject(with: r.out) as? [String: Any] {
                heard = plainHeard(j["heard"] as? String ?? "", owner: owner)
                answer = j["answer"] as? String ?? answer
            } else if let status = r.status {
                Log.write("\(kind.rawValue): no answer (exit \(status))")
            } else {
                // Stopped on purpose: a newer press asked for a longer stretch, or the card was closed.
                Log.write("\(kind.rawValue): cancelled")
            }
        } catch {
            Log.write("\(kind.rawValue) failed: \(error)")
        }
        return (heard, answer)
    }
}
