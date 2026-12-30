import AppKit
import SwiftUI
import AVFoundation
import Contacts
import CoreGraphics
import Darwin
import UserNotifications

/// After a call is processed: the "filed" notice, and the question "team or private?" for call
/// types set to ask.
/// Personal things the owner said, found before a call goes to the team (Settings → After a call).
enum PersonalRemarks {
    /// The personal things the owner said that the filing session found before sharing with the team
    /// (ask.json "personal", build_prompt.personal_rule): model output, shown only.
    static func list(_ dir: URL) -> [[String: String]] {
        let j = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("ask.json")))) as? [String: Any]
        let rows = (j?["personal"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        return rows.prefix(8).compactMap { r in
            guard let q = r["quote"] as? String, !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return ["t": String(((r["t"] as? String) ?? "").prefix(8)), "quote": String(q.prefix(200)),
                    "why": String(((r["why"] as? String) ?? "").prefix(60))]
        }
    }

    /// One line per remark, for the card and the notification: "12:03 “…” (health)".
    static func lines(_ rows: [[String: String]]) -> String {
        rows.map { r in
            let t = (r["t"] ?? "").isEmpty ? "" : r["t"]! + " "
            let why = (r["why"] ?? "").isEmpty ? "" : " (\(r["why"]!))"
            return "\(t)“\(r["quote"] ?? "")”\(why)"
        }.joined(separator: "\n")
    }
}

extension AppController {
    func finished(_ dir: URL, _ ok: Bool) {
        defer { checkSignInWarning(); askToSend(dir) }
        // One notification per call for what became of it: each takes the place of the one before
        // ("Call saved", an earlier try that failed).
        let fid = Self.noteID("filing", dir)
        // A review page made before filing ended has no Notion link: make it again, so reloading it shows one.
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("review.html").path) { openReview(dir, show: false) }
        let resultURL = dir.appendingPathComponent("result.json")
        // result.json counts only once process.sh accepted it (.filed). A run that ended "not a
        // failure" without filing (another run holds the folder, waiting for other Macs, nothing
        // set up) can leave one behind from an attempt that was refused.
        let accepted = FileManager.default.fileExists(atPath: dir.appendingPathComponent(".filed").path)
        if ok, accepted, let d = try? Data(contentsOf: resultURL),
           let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            let title = (r["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.callName(dir)
            let line = r["one_line"] as? String ?? ""
            if r["duplicate"] as? Bool == true {
                let by = r["filed_by"] as? String ?? "the other Mac"
                notify("Already filed by \(by): \(title)", line, url: r["notion_url"] as? String, about: dir, id: fid)
            } else if r["filed"] as? Bool == true {
                let dest = r["destination"] as? String ?? ""
                // Title: the call. Under it, what it is and where it went, as the Ready card's chips say it.
                let chips = Self.readyChips(place: dest, type: r["call_type"] as? String ?? "", teamSetUp: false, privateSetUp: false)
                let what = [chips.type, chips.place?.text ?? "Filed"].compactMap { $0 }.joined(separator: " · ")
                // Filed to the team: the notice itself offers Make private (where there is a private database).
                let unshare = dest == "shared" && privateSetUp
                // Filed privately: it offers Share with team… (asked on a card first).
                let share = Self.readyChips(place: dest, type: r["call_type"] as? String ?? "", teamSetUp: teamSetUp, privateSetUp: privateSetUp).move == .share
                // One signal per call: the Ready card says where it went and offers Make private. With the
                // card on, the notification goes quietly into Notification Center (no banner), for later.
                // The card closed by itself and was never touched (the owner walked away): the same
                // notice again, as a normal one that shows.
                let body = line + deliveryNote(dir), url = r["notion_url"] as? String
                let post = { [weak self] (quiet: Bool) -> Void in
                    self?.notify(title, body, subtitle: what, url: url, category: unshare ? "filed-team" : share ? "filed-private" : nil,
                                 dir: unshare || share ? dir : nil, about: dir, id: fid, quiet: quiet)
                }
                post(config.readyPopupSeconds > 0)
                showReady(dir, title: title, line: line, notion: url.flatMap(Self.notionURL),
                          place: dest, type: r["call_type"] as? String ?? "", unseen: unlessReplaced(fid) { post(false) })
            } else if r["local"] as? Bool == true {
                let sent = Self.delivered(dir).filter { $0.ok }.map { $0.name }
                let noPlace = FileManager.default.fileExists(atPath: dir.appendingPathComponent(".no-place").path)
                // (a place chosen while this one was being written up: it is looked at too)
                if noPlace { self.placeCheckedFor = "" }
                let chips = Self.readyChips(place: "local", type: r["call_type"] as? String ?? "", teamSetUp: false, privateSetUp: false, sentTo: sent)
                let what = [chips.type, chips.place?.text].compactMap { $0 }.joined(separator: " · ")
                let body = line + (sent.isEmpty ? (noPlace ? " The notes are on this Mac: click to choose where calls go." : " Summary and feedback are in the call's folder.") : "") + deliveryNote(dir)
                let post = { [weak self] (quiet: Bool) -> Void in
                    self?.notify(title, body, subtitle: what, action: noPlace ? "where" : nil, about: dir, id: fid, quiet: quiet)
                }
                post(config.readyPopupSeconds > 0)
                showReady(dir, title: title, line: line, notion: nil, place: "local", type: r["call_type"] as? String ?? "",
                          sentTo: sent, unseen: unlessReplaced(fid) { post(false) })
            } else {
                notify("Not filed to Notion", line, about: dir, id: fid)
            }
        } else if !ok, FileManager.default.fileExists(atPath: dir.appendingPathComponent(".auth-error").path) {
            notify("\(AI.cli) is signed out", "A Terminal window is open to sign in. Once you have, the waiting calls are filed by themselves.", action: "login", id: "login")
            if case .idle = state { openClaudeLogin(force: false) }
        } else if !ok {
            notify("Couldn't finish processing a call", "\(dir.lastPathComponent): see pipeline.log in the call folder. It retries by itself; Try again does it now.", category: "failed", dir: dir, id: fid)
        }
        refreshIcon()
    }

    /// "Your call is ready": a card with Review (the call with its transcript and coaching) and Open in
    /// Notion, closing itself after readyPopupSeconds (paused while the pointer is on it). Title and
    /// line come from the model, so they are only shown. When Claude drafted a follow-up email, the
    /// card says so and offers "Open follow-up"; the draft opens only when that is clicked (or from
    /// Home or the review page), never by itself.
    /// `unseen`: run if the card closes by its countdown and the owner never touched it.
    func showReady(_ dir: URL, title: String, line: String, notion: URL?, place: String = "", type: String = "",
                   sentTo: [String] = [], unseen: (() -> Void)? = nil) {
        guard config.readyPopupSeconds > 0 else { return }
        let ref = CardRef()
        let (c, secs) = readyContent(dir, title: title, line: line, notion: notion, place: place, type: type, sentTo: sentTo, ref: ref)
        ref.panel = PopupPanel.show(c, countdown: secs, onUnseen: unseen)
    }

    /// The Ready card for the call as it is filed now (after a change made on the card); nil when it
    /// isn't filed (it is being filed again).
    func readyAgain(_ dir: URL, _ ref: CardRef) -> (CardContent, Int)? {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(".filed").path) else { return nil }
        let r = CallMarkers.json(dir.appendingPathComponent("result.json"))
        guard !r.isEmpty else { return nil }
        let place = r["filed"] as? Bool == true ? r["destination"] as? String ?? "" : r["local"] as? Bool == true ? "local" : ""
        return readyContent(dir, title: (r["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.callName(dir),
                            line: r["one_line"] as? String ?? "", notion: (r["notion_url"] as? String).flatMap(Self.notionURL),
                            place: place, type: r["call_type"] as? String ?? "",
                            sentTo: place == "local" ? Self.delivered(dir).filter { $0.ok }.map { $0.name } : [], ref: ref)
    }

    /// The Ready card and the seconds it stays. `ref`: the card it is shown on, for the changes made there.
    private func readyContent(_ dir: URL, title: String, line: String, notion: URL?, place: String, type: String,
                              sentTo: [String], ref: CardRef) -> (CardContent, Int) {
        var secs = max(config.readyPopupSeconds, 1)
        var c = CardContent(kind: .ready)
        c.title = String(title.prefix(200))
        c.subtitle = CallItem.item(dir).subtitle
        c.body = line.isEmpty ? "Notes, transcript and coaching are ready." : String(line.prefix(400))
        c.bodyLines = 4
        c.actions = [CardAction(title: "Review") { [weak self] in self?.openReview(dir) }]
        if let notion { c.actions.append(CardAction(title: "Notion") { _ = NSWorkspace.shared.open(notion) }) }
        else if let note = Self.noteLink(dir) { c.actions.append(CardAction(title: "Note") { _ = NSWorkspace.shared.open(note) }) }

        // What the call is and where it went, each a chip, each a menu to change it (refile.py).
        let chips = Self.readyChips(place: place, type: type, teamSetUp: teamSetUp,
                                    privateSetUp: privateSetUp, sentTo: sentTo)
        // Both happen on this card, which then shows the call as it is filed now.
        let back = { [weak self] in self?.readyAgain(dir, ref) }
        let types = chips.canChangeType ? typeMenu(dir, except: type, ref: ref, wait: 120, back: back) : []
        let move: CardAction? = switch chips.move {
        case .makePrivate?: CardAction(title: "Make private", staysOpen: true) { [weak self] in
            // Its type as it is now: it may have been changed on Home meanwhile.
            self?.runChange(dir, CallItem.item(dir).callType, "private", ref: ref, wait: 120, back: back)
        }
        // Sharing is the direction that can't be taken back: asked first, on the same card.
        case .share?: CardAction(title: "Share with team…", staysOpen: true) { [weak self] in
            self?.askChange(dir, CallItem.item(dir).callType, "shared", ref: ref, wait: 120, back: back)
        }
        case nil: nil
        }
        if let t = chips.type {
            c.chips.append(CardContent.Chip(symbol: "tag.fill", text: t, tint: .blue, menu: types,
                                            help: "This call was filed as \(t)" + (chips.canChangeType ? ". Click to change its type." : ".")))
        }
        if let p = chips.place {
            c.chips.append(CardContent.Chip(symbol: p.symbol, text: p.text, tint: p.tint, menu: move.map { [$0] } ?? [], help: p.help))
            secs = max(secs, 60)   // time to read where it went and change it
        }
        c.more = [move, types.isEmpty ? nil : CardAction(title: "Change type", children: types)].compactMap { $0 }

        if hasFollowUp(dir) {
            c.actions.append(CardAction(title: "Follow-up") { [weak self] in self?.openFollowUp(dir) })
            let subject = Self.followUpSubject(dir)
            c.notes.append(.init(symbol: "envelope.fill",
                                 text: "Follow-up email drafted" + (subject.isEmpty ? "" : ": “\(subject)”") + ". Nothing is sent: Follow-up opens it in your email app to check and send.",
                                 tint: .blue))
            secs = max(secs, 180)   // time to read it and decide
        }
        let failed = deliveryNote(dir).trimmingCharacters(in: .whitespaces)
        if !failed.isEmpty { c.notes.append(.init(symbol: "exclamationmark.triangle.fill", text: failed, tint: .yellow)) }
        return (c, secs)
    }

    /// What the Ready card's chips say: the call's type (nil for none and for "empty"), where it went,
    /// and which one-click change fits (Make private / Share with team). Pure, for the tests.
    enum ReadyMove: Equatable { case makePrivate, share }
    struct ReadyPlace: Equatable { var symbol: String; var text: String; var tint: Color; var help: String }
    /// `sentTo`: for a call kept off Notion ("local"), the destinations it was sent to (Obsidian, a folder).
    nonisolated static func readyChips(place: String, type: String, teamSetUp: Bool, privateSetUp: Bool, sentTo: [String] = [])
        -> (type: String?, place: ReadyPlace?, move: ReadyMove?, canChangeType: Bool) {
        let plain = type.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        // Personal and empty calls aren't moved between team and private from here (as before).
        let movable = !plain.isEmpty && type != "personal" && type != "empty"
        let label: String? = plain.isEmpty || type == "empty" ? nil : plain.prefix(1).uppercased() + plain.dropFirst()
        let p: ReadyPlace?
        switch place {
        case "shared": p = ReadyPlace(symbol: "person.2.fill", text: "Shared with your team", tint: .green,
                                      help: "Filed to your team's database: your team can see it.")
        case "private": p = ReadyPlace(symbol: "lock.fill", text: "Private, only you", tint: .orange,
                                       help: "Filed to your private database: only you can see it.")
        case "local" where !sentTo.isEmpty:
            let names = sentTo.joined(separator: ", ")
            p = ReadyPlace(symbol: "tray.full.fill", text: "Filed to \(String(names.prefix(40)))", tint: .blue,
                           help: "Sent to \(names), not to a team database.")
        case "local": p = ReadyPlace(symbol: "laptopcomputer", text: "Only on this Mac", tint: .gray,
                                     help: "Kept on this Mac: not filed anywhere your team can see.")
        case "": p = nil
        default: p = ReadyPlace(symbol: "tray.full.fill", text: "Filed to \(String(place.prefix(40)))", tint: .blue, help: "Filed to \(place).")
        }
        var move: ReadyMove?
        if movable, place == "shared", privateSetUp { move = .makePrivate }
        else if movable, teamSetUp, place == "private" || place == "local" { move = .share }
        return (label, p, move, movable)
    }

    /// `run`, unless the notice `id` was replaced or taken back in the meantime (a change of type,
    /// Make private): for posting a call's notice again later without undoing a newer one.
    func unlessReplaced(_ id: String, _ run: @escaping () -> Void) -> () -> Void {
        let serial = noteSerials[id]
        return { [weak self] in
            guard let self, self.noteSerials[id] == serial else { return }
            run()
        }
    }

    /// There is a team database to share calls in.
    var teamSetUp: Bool { !config.notionCallsURL.isEmpty || !config.notionCallsDatabase.isEmpty }

    /// Calls can be kept private in a private database (without one, "private" is the Notion trash,
    /// which only a change of type does, after asking).
    var privateSetUp: Bool { !config.privateNotionURL.isEmpty || !config.privateNotionDatabase.isEmpty }

    /// "Make private" (the card, the notice): this call's page to the private database, type kept.
    func makePrivate(_ dir: URL) {
        guard privateSetUp else { confirmRefile(dir, nil, "private"); return }
        let type = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("result.json")))) as? [String: Any])?["call_type"] as? String ?? ""
        guard !type.isEmpty else { DispatchQueue.main.async { self.welcome.show(page: .home) }; return }
        guard !refilesRunning.contains(dir.path) else { return }
        guard !processor.holds(dir) else {
            notify("Couldn't make it private yet", "It is being filed right now: try again when it is done.", id: Self.noteID("filing", dir))
            return
        }
        notify("Making it private…", "Moving its Notion page to your private database.", id: Self.noteID("filing", dir))
        refile(dir, type, "private") { _, _ in }
    }

    /// Where the call's guessed type goes, in a word for the card's button ("team", "private",
    /// "this Mac", a database's name), as the pipeline works it out from the settings as they are
    /// now (refile.py where prints it: the settings may have changed since the call asked); nil
    /// when it doesn't say (the type asks, or it couldn't be run). Waits for the script (a few
    /// seconds at most): never on the main thread.
    nonisolated static func placeWord(_ dir: URL) -> String? {
        // It only reads the settings: one that hangs is stopped, and the card shows without the word.
        guard let r = Pipeline.run(script: "refile.py", args: ["where", dir.path], timeout: 10), r.ok else { return nil }
        let w = (r.text.split(separator: "\n").last.map(String.init) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return w.isEmpty ? nil : String(w.prefix(40))
    }

    // MARK: changing a call's place or type on a card, without opening the window

    /// The types a call can be changed to, as a card's menu; picking one asks on the same card.
    func typeMenu(_ dir: URL, except: String, ref: CardRef, wait: Int, back: @escaping () -> (CardContent, Int)?) -> [CardAction] {
        Self.typeChoices(Array(Config.peek().callTypes.keys), except: except).map { t in
            CardAction(title: t.replacingOccurrences(of: "_", with: " "), staysOpen: true) { [weak self] in
                self?.askChange(dir, t, nil, ref: ref, wait: wait, back: back)
            }
        }
    }

    /// Every type but the call's own, by name, "personal" last. Pure, for the tests.
    nonisolated static func typeChoices(_ types: [String], except: String) -> [String] {
        (types.filter { $0 != "personal" }.sorted() + ["personal"]).filter { $0.caseInsensitiveCompare(except) != .orderedSame }
    }

    /// A card asking about this change (what it does, before anything changes), for a notice's button
    /// or a type that turns out to ask where it goes.
    func confirmRefile(_ dir: URL, _ type: String?, _ choice: String?) {
        DispatchQueue.main.async {
            let t = type ?? CallItem.item(dir).callType
            guard !t.isEmpty else { return }
            let ref = CardRef()
            self.askChange(dir, t, choice, ref: ref, wait: 120) { [weak self] in
                if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".asking").path) {
                    self?.showQuestion(dir)   // not changed: its question again
                    return nil
                }
                return self?.readyAgain(dir, ref)
            }
        }
    }

    /// The change is Team or Private alone: the type stays.
    private func placeOnly(_ dir: URL, _ type: String, _ choice: String?) -> Bool {
        choice != nil && CallItem.item(dir).callType.caseInsensitiveCompare(type) == .orderedSame
    }

    /// What the change does (refile.py plan), then its button. `wait`: seconds the question stays.
    /// `back`: what the card shows after (the call as it is filed then); nil closes it.
    func askChange(_ dir: URL, _ type: String, _ choice: String?, ref: CardRef, wait: Int, back: @escaping () -> (CardContent, Int)?) {
        let name = Self.callName(dir), only = placeOnly(dir, type, choice)
        let checking = Self.changeCard(name, type: type, choice: choice, placeOnly: only, plan: nil)
        let panel: PopupPanel
        if let p = ref.panel, p.isShown { panel = p; p.update(checking, countdown: nil) }
        else { panel = PopupPanel.show(checking, countdown: nil); ref.panel = panel }
        panel.job += 1
        let job = panel.job
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "refile.py", args: ["plan", dir.path, type] + (choice.map { [$0] } ?? []), timeout: 120)
            let plan = r.flatMap { try? JSONDecoder().decode(RefilePlan.self, from: $0.out) }
                ?? RefilePlan.failed(r != nil ? "Couldn't work out what this changes" : "Couldn't run the recorder's pipeline: reinstall with scripts/install.sh")
            DispatchQueue.main.async { [weak self] in
                guard let self, let panel = ref.panel, panel.isShown, panel.job == job else { return }
                var c = Self.changeCard(name, type: type, choice: choice, placeOnly: only, plan: plan)
                if plan.ok, plan.needsChoice {
                    c.actions = plan.choices.map { ch in
                        CardAction(title: ch.value == "shared" ? "File to team" : "Keep private", staysOpen: true) { [weak self] in
                            self?.askChange(dir, type, ch.value, ref: ref, wait: wait, back: back)
                        }
                    }
                } else if plan.ok, plan.action != "none" {
                    c.actions = [CardAction(title: Self.changeButton(choice: choice, placeOnly: only), staysOpen: true) { [weak self] in
                        self?.runChange(dir, type, choice, ref: ref, wait: wait, back: back)
                    }]
                }
                c.actions.append(CardAction(title: c.actions.isEmpty ? "Back" : "Cancel", staysOpen: true) { Self.showBack(ref, back) })
                panel.update(c, countdown: wait)
            }
        }
    }

    /// Do it (refile.py run), with the card saying so, then the call as it is filed now, or why not.
    func runChange(_ dir: URL, _ type: String, _ choice: String?, ref: CardRef, wait: Int, back: @escaping () -> (CardContent, Int)?) {
        guard let panel = ref.panel, panel.isShown else { return }
        panel.job += 1
        let name = Self.callName(dir), only = placeOnly(dir, type, choice)
        var c = CardContent(kind: .info)
        c.eyebrow = !only ? "Changing its type…" : choice == "private" ? "Making it private…" : "Sharing with your team…"
        c.title = String(name.prefix(200))
        c.body = "This usually takes under a minute. You can close this card: a notification says how it went."
        panel.update(c, countdown: nil)
        refile(dir, type, choice, card: panel) { [weak self] ok, line in
            guard let self, panel.isShown else { return }
            if ok {
                if let (filed, secs) = self.readyAgain(dir, ref) {
                    var now = filed
                    if !line.isEmpty { now.notes.insert(.init(symbol: "checkmark.circle.fill", text: line, tint: .green), at: 0) }
                    panel.update(now, countdown: secs)
                } else if line.isEmpty {
                    panel.dismiss()
                } else {
                    var done = CardContent(kind: .info)
                    done.title = String(name.prefix(200))
                    done.body = line
                    panel.update(done, countdown: 10)
                }
                return
            }
            var p = CardContent(kind: .problem)
            // The type did change here, only the page didn't move (refile.py, exit 22).
            p.eyebrow = line.hasPrefix("Type changed, but") ? "Not moved in Notion" : "The change didn't go through"
            p.title = String(name.prefix(200))
            p.body = line
            // Try again looks at the call as it is now first, then asks.
            p.actions = [CardAction(title: "Try again", staysOpen: true) { [weak self] in
                self?.askChange(dir, type, choice, ref: ref, wait: wait, back: back)
            }, CardAction(title: "Back", staysOpen: true) { Self.showBack(ref, back) }]
            panel.update(p, countdown: nil, working: false)   // stays until closed: its notice was a quiet one
        }
    }

    private static func showBack(_ ref: CardRef, _ back: () -> (CardContent, Int)?) {
        guard let panel = ref.panel, panel.isShown else { return }
        panel.job += 1
        if let (c, secs) = back() { panel.update(c, countdown: secs) } else { panel.dismiss() }
    }

    nonisolated static func changeButton(choice: String?, placeOnly: Bool) -> String {
        !placeOnly ? "Change it" : choice == "private" ? "Make private" : "Share with team"
    }

    /// The question on the card: what changes, in refile.py's words (`plan` nil: still working it out).
    /// Without its buttons. Pure, for the tests and --cards-demo.
    nonisolated static func changeCard(_ call: String, type: String, choice: String?, placeOnly: Bool, plan: RefilePlan?) -> CardContent {
        var c = CardContent(kind: .ask)
        let label = type.replacingOccurrences(of: "_", with: " ")
        c.eyebrow = !placeOnly ? "Change to “\(label)”?" : choice == "private" ? "Make it private?" : "Share with your team?"
        c.title = String(call.prefix(200))
        guard let plan else { c.body = "Checking what this changes…"; return c }
        let error = plan.error.isEmpty ? "This call can't be changed now" : plan.error
        c.body = ((plan.ok ? [] : [error.prefix(1).uppercased() + error.dropFirst() + "."]) + plan.lines).joined(separator: "\n")
        if !plan.warning.isEmpty {
            c.notes.append(.init(symbol: "exclamationmark.triangle.fill", text: plan.warning, tint: .orange, lines: 0))
        }
        return c
    }

    /// The draft's subject (model text from followup.json: shown only, kept short and on one line).
    nonisolated static func followUpSubject(_ dir: URL) -> String {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("followup.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let s = j["subject"] as? String else { return "" }
        let one = s.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return one.count > 80 ? String(one.prefix(80)) + "…" : one
    }

    // MARK: the follow-up email draft

    /// The call has a follow-up draft (followup.json) and drafts aren't turned off. The settings
    /// file as it is now (Config.peek): the Settings page writes it directly.
    func hasFollowUp(_ dir: URL) -> Bool {
        Config.peek().followUpOpenIn != "off" && FileManager.default.fileExists(atPath: dir.appendingPathComponent("followup.json").path)
    }

    /// Open the draft where the settings say (pipeline/followup.py, which checks every address and
    /// builds the link itself; the model's text is never opened as a link). Nothing is sent.
    func openFollowUp(_ dir: URL) {
        guard !followUpsOpening.contains(dir.path) else { return }   // a second click while it opens
        followUpsOpening.insert(dir.path)
        // Making a Gmail draft takes a few seconds: say so if it isn't open by then.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if self.followUpsOpening.contains(dir.path) { self.notify("Follow-up draft", "Making your draft. It opens in a moment.") }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let r = Pipeline.run(script: "followup.py", args: ["open", dir.path], timeout: 120, mergeErrors: true) else {
                DispatchQueue.main.async {
                    self.followUpsOpening.remove(dir.path)
                    self.notify("Couldn't open the follow-up draft", "Reinstall with scripts/install.sh.")
                }
                return
            }
            let ok = r.ok
            let last = r.lastLine()
            DispatchQueue.main.async {
                self.followUpsOpening.remove(dir.path)
                Log.call(dir, "follow-up: \(ok ? last : "failed: " + last)")
                if !ok { self.notify("Couldn't open the follow-up draft", last) }
                else if last.contains("clipboard") { self.notify("Follow-up draft", last.prefix(1).uppercased() + last.dropFirst() + ".") }
            }
        }
    }

    // MARK: other destinations (pipeline/deliver.py: a notes folder, Apple Notes, a webhook)

    /// What deliver.py recorded in .delivered.json: per destination, whether it went through, and
    /// where. The recorder writes that file, never the model (the sessions can't write dot files).
    /// `final`: the destination refused the call for good (a 4xx answer); it isn't tried again.
    nonisolated static func delivered(_ dir: URL) -> [(name: String, ok: Bool, type: String, link: String, where_: String, final: Bool)] {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(".delivered.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [] }
        return j.keys.sorted().compactMap { k in
            guard let v = j[k] as? [String: Any] else { return nil }
            return (String(k.prefix(40)), v["ok"] as? Bool == true, v["type"] as? String ?? "",
                    v["link"] as? String ?? "", v["where"] as? String ?? "", v["final"] as? Bool == true)
        }
    }

    /// The first note the call was delivered to that the app may open: an obsidian:// link, an
    /// https link a webhook answered with, the Markdown file a folder destination wrote, or the
    /// Notes app for a call put in Apple Notes (Notes has no link to one note).
    nonisolated static func noteLink(_ dir: URL) -> URL? {
        for x in delivered(dir) where x.ok {
            if let u = URL(string: x.link), ["obsidian", "https"].contains(u.scheme?.lowercased() ?? "") { return u }
            if x.type == "folder", x.where_.hasPrefix("/"), x.where_.hasSuffix(".md"),
               FileManager.default.fileExists(atPath: x.where_) { return URL(fileURLWithPath: x.where_) }
            if x.type == "apple-notes" { return URL(fileURLWithPath: "/System/Applications/Notes.app") }
        }
        return nil
    }

    /// " Couldn't send it to crm yet; trying again later." when a destination failed, else "".
    func deliveryNote(_ dir: URL) -> String {
        let all = Self.delivered(dir)
        let later = all.filter { !$0.ok && !$0.final }.map { $0.name }
        let refused = all.filter { !$0.ok && $0.final }.map { $0.name }
        var s = later.isEmpty ? "" : " Couldn't send it to \(later.joined(separator: ", ")) yet; trying again later."
        if !refused.isEmpty { s += " \(refused.joined(separator: ", ")) refused it; see pipeline.log in the call folder." }
        return s
    }

    /// A later try at the destinations that failed (Processor.onDelivery).
    func delivered(_ dir: URL, _ ok: Bool) {
        let failed = Self.delivered(dir).filter { !$0.ok }.map { $0.name }
        if sendCards[dir.path] == nil { askToSend(dir) }   // not again on each retry of another place
        if ok {
            Log.call(dir, "sent to every destination")
        } else if Processor.deliveryAttempts(dir) >= Processor.maxDeliveryAttempts {
            notify("Couldn't send a call to \(failed.joined(separator: ", "))",
                   "\(dir.lastPathComponent): see pipeline.log in the call folder. Check that destination in Settings; it is tried again when the app restarts.", id: Self.noteID("deliver", dir))
        }
        refreshIcon()
    }

    /// result.json is written by the model, which read untrusted call content: only ever open
    /// an https Notion link from it, never another scheme or site.
    nonisolated static func notionURL(_ s: String) -> URL? {
        guard let u = URL(string: s), u.scheme == "https", let h = u.host, isNotionHost(h) else { return nil }
        return u
    }

    /// The hosts a Notion page link may have: the same list as the pipeline's (pipeline/notion_ids.py
    /// HOSTS), so a call the pipeline filed with a link shows it here too. A published page is
    /// <name>.notion.site; bare notion.site is no page's host.
    static let notionHosts: Set<String> = ["notion.so", "www.notion.so", "notion.com", "www.notion.com", "app.notion.com"]

    nonisolated static func isNotionHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return notionHosts.contains(h) || h.range(of: #"^[a-z0-9][a-z0-9-]*\.notion\.site$"#, options: .regularExpression) != nil
    }

    /// The cards asking about a call that is gone (DeletionBridge).
    func dismissCards(ofDeleted dir: URL) {
        guard Processor.gone(dir) else { return }
        for k in askCards.keys where URL(fileURLWithPath: k).lastPathComponent == dir.lastPathComponent { askCards.removeValue(forKey: k)?.dismiss() }
        for k in sendCards.keys where URL(fileURLWithPath: k).lastPathComponent == dir.lastPathComponent { sendCards.removeValue(forKey: k)?.dismiss() }
    }

    // MARK: where a call goes, when its type is set to "ask"
    func askingCalls() -> [URL] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: config.recordingsURL, includingPropertiesForKeys: nil)) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent(".asking").path) && !fm.fileExists(atPath: $0.appendingPathComponent(".filed").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// A call's name for the menu and notifications: the one Home shows (CallTitle.ofCall), else
    /// its folder's name.
    nonisolated static func callName(_ dir: URL) -> String {
        let t = CallTitle.ofCall(meta: CallMarkers.json(dir.appendingPathComponent("meta.json")),
                                 result: CallMarkers.json(dir.appendingPathComponent("result.json")))
        return t.isEmpty ? dir.lastPathComponent : t
    }

    /// What the filing session wrote about the call (model output, so only shown, never acted on).
    /// `unsure`: it couldn't tell the call's type (`guess` is its best guess).
    /// `guessType` is the guess as a type name, only when it is one of the call types (Config).
    func askInfo(_ dir: URL) -> (title: String, line: String, unsure: Bool, guess: String, guessType: String) {
        let j = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("ask.json")))) as? [String: Any]
        let t = (j?["title"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(120)) } ?? Self.callName(dir)
        let l = (j?["one_line"] as? String).map { String($0.prefix(200)) } ?? ""
        let raw = String(((j?["call_type"] as? String) ?? "").prefix(30))
        let known = Config.peek().callTypes.keys.contains(raw) && raw != "personal"
        return (t, l, j?["unsure"] as? Bool == true, raw.replacingOccurrences(of: "_", with: " "), known ? raw : "")
    }

    /// A call waiting for the owner: a notification with File to team / Keep private, and a card
    /// that stays on screen (the notification alone was easy to miss), also offering another type.
    func askWhere(_ dir: URL, remind: Bool = true) {
        if remind {
            let a = askInfo(dir)
            if !PersonalRemarks.list(dir).isEmpty {
                notify("You said something personal on this call", "Before it's shared: leave it out, share as is, or keep the call private? No answer in a day keeps it private.",
                       subtitle: String(a.title.prefix(120)), category: "share-personal", dir: dir, id: Self.noteID("share", dir))
            } else {
                let why = a.unsure ? "\(AI.name) couldn't tell what kind of call this was\(a.guess.isEmpty ? "" : " (maybe \(a.guess))"). " : ""
                notify("Where should this call go?", why + (a.line.isEmpty ? "" : a.line + " ") + "File to team or Keep private? No answer in a day keeps it private.",
                       subtitle: String(a.title.prefix(120)), category: "share", dir: dir, id: Self.noteID("share", dir))
            }
            showQuestion(dir)
        }
        refreshIcon()
    }

    /// The question's card, also when its notification is clicked. Nothing for a call answered meanwhile.
    func showQuestion(_ dir: URL) {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(".asking").path) else { return }
        let a = askInfo(dir)
        let personal = PersonalRemarks.list(dir)
        askCards[dir.path]?.dismiss()
        if !personal.isEmpty {
            let type = (CallMarkers.json(dir.appendingPathComponent("ask.json"))["call_type"] as? String) ?? ""
            DispatchQueue.global(qos: .userInitiated).async {
                // The places that ask every time for this type: answered on the same card.
                let r = Pipeline.run(script: "deliver.py", args: ["asks", dir.path, type], timeout: 60)
                var seen = Set<String>()
                let asks = (r.flatMap { try? JSONSerialization.jsonObject(with: $0.out) as? [String] } ?? [])
                    .filter { $0.range(of: "^[A-Za-z0-9_-]{1,40}$", options: .regularExpression) != nil && seen.insert($0).inserted }
                DispatchQueue.main.async { self.showPersonalCard(dir, a, personal, asks: asks) }
            }
        } else if a.unsure, !a.guessType.isEmpty {
            // Unsure of the type: the button names where the guess goes, worked out now.
            DispatchQueue.global(qos: .userInitiated).async {
                let goes = Self.placeWord(dir)
                DispatchQueue.main.async { self.showAskCard(dir, a, goes: goes) }
            }
        } else {
            showAskCard(dir, a, goes: nil)
        }
    }

    /// The card for a call that asks where it goes. `goes`: where its guessed type goes (placeWord).
    /// Not shown when the call no longer asks (answered meanwhile).
    private func showAskCard(_ dir: URL, _ a: (title: String, line: String, unsure: Bool, guess: String, guessType: String),
                             goes: String?) {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(".asking").path) else { return }
        askCards.removeValue(forKey: dir.path)?.dismiss()
        let ref = CardRef()
        let c = askContent(dir, a, goes: goes, ref: ref)
        let card = PopupPanel.show(c, countdown: 3600)
        ref.panel = card
        askCards[dir.path] = card
    }

    private func askContent(_ dir: URL, _ a: (title: String, line: String, unsure: Bool, guess: String, guessType: String),
                            goes: String?, ref: CardRef) -> CardContent {
        // What the recorder itself knows (when, how long, which app) beside the model's words.
        let facts = CallItem.item(dir).subtitle
        var c = CardContent(kind: .ask)
        c.title = String(a.title.prefix(200))
        c.subtitle = facts
        if a.unsure, !a.guess.isEmpty {
            c.chips.append(.init(symbol: "tag", text: "Maybe \(a.guess)", tint: .blue, help: "\(AI.name) couldn't tell what kind of call this was."))
        }
        // The guess is on the chip: said once.
        let unsure = a.unsure ? "\(AI.name) couldn't tell what kind of call this was." : ""
        c.body = unsure + (a.line.isEmpty ? "" : (unsure.isEmpty ? "" : "\n") + a.line)
        c.bodyLines = 5
        c.footer = "No answer in a day keeps it private."
        if a.unsure, !a.guessType.isEmpty {
            // Unsure of the type: the answer is the type, and it goes where that type goes.
            c.actions.append(CardAction(title: "It's \(a.guess)" + (goes.map { " (\($0))" } ?? "")) { [weak self] in
                // Pressing it closes the card; if the change didn't go through, the question
                // comes back, when the call still asks (a change that failed partway may have
                // answered it). An "ask" type still needs Team or Private (exit 23, its own card).
                self?.refile(dir, a.guessType, nil) { ok, _ in
                    guard !ok, FileManager.default.fileExists(atPath: dir.appendingPathComponent(".asking").path) else { return }
                    self?.askWhere(dir)
                }
            })
        } else {
            c.actions.append(CardAction(title: "File to team") { [weak self] in self?.decide(dir, "shared") })
        }
        c.actions.append(CardAction(title: "Keep private") { [weak self] in self?.decide(dir, "private") })
        // Another type: asked on this card; Cancel brings the question back.
        c.more = [CardAction(title: "Other type", children: typeMenu(dir, except: a.unsure ? a.guessType : "", ref: ref, wait: 3600) { [weak self] in
            guard let self, FileManager.default.fileExists(atPath: dir.appendingPathComponent(".asking").path) else { return nil }
            return (self.askContent(dir, a, goes: goes, ref: ref), 3600)
        })]
        return c
    }

    /// The card for a call that may go where others read it with personal things the owner said:
    /// the remarks, a ticked "Leave these out", and a ticked box for each place that asks every time
    /// (`asks`, deliver.py asks). Send / Keep private. One card answers both, before anything is shared.
    private func showPersonalCard(_ dir: URL, _ a: (title: String, line: String, unsure: Bool, guess: String, guessType: String),
                                  _ personal: [[String: String]], asks: [String]) {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(".asking").path) else { return }
        askCards.removeValue(forKey: dir.path)?.dismiss()
        var c = CardContent(kind: .ask)
        c.eyebrow = "Before it's shared"
        c.title = String(a.title.prefix(200))
        c.subtitle = CallItem.item(dir).subtitle
        c.chips.append(.init(symbol: "hand.raised", text: personal.count == 1 ? "1 personal remark" : "\(personal.count) personal remarks",
                             tint: .orange, help: "Things you said that others may not need to read (Settings → After a call)."))
        c.body = PersonalRemarks.lines(personal)
        c.bodyLines = 10
        let choices = CardChoices([.init(id: "", title: "Leave these out", help: "Kept out of the page, the notes and the transcript lines others see. Your own transcript stays whole.")]
                                  + asks.map { .init(id: "send:" + $0, title: "Send to \($0)", help: "This place asks every time (Settings → After a call).") },
                                  on: Set([""] + asks.map { "send:" + $0 }))
        c.choices = choices
        c.footer = "No answer in a day keeps it private."
        c.actions.append(CardAction(title: "Send") { [weak self] in
            Self.answerSends(dir, Dictionary(uniqueKeysWithValues: asks.map { ($0, choices.on.contains("send:" + $0)) }))
            self?.decide(dir, choices.on.contains("") ? "omit" : "shared")
        })
        c.actions.append(CardAction(title: "Keep private") { [weak self] in
            Self.answerSends(dir, Dictionary(uniqueKeysWithValues: asks.map { ($0, false) }))
            self?.decide(dir, "private")
        })
        askCards[dir.path] = PopupPanel.show(c, countdown: 3600)
    }

    // MARK: places that ask every time (destinations.<name>.when "ask", deliver.py SEND_ASK)

    /// The places waiting for the owner's yes or no for this filed call (.send-ask.json).
    nonisolated static func sendAsks(_ dir: URL) -> [String] {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(".send-ask.json")),
              let names = try? JSONSerialization.jsonObject(with: d) as? [String] else { return [] }
        var seen = Set<String>()
        return names.filter { $0.range(of: "^[A-Za-z0-9_-]{1,40}$", options: .regularExpression) != nil && seen.insert($0).inserted }
    }

    /// Adds the owner's answers (place → send or not) to .send-answers.json, which deliver.py reads.
    @discardableResult
    nonisolated static func answerSends(_ dir: URL, _ answers: [String: Bool]) -> Bool {
        guard !answers.isEmpty else { return true }
        let f = dir.appendingPathComponent(".send-answers.json")
        var all = ((try? Data(contentsOf: f)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Bool] }) ?? [:]
        all.merge(answers) { _, new in new }
        guard let data = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) else { return false }
        return PrivateFile.write(data, to: f)
    }

    /// A filed call that some place asks about: the card with a ticked box for each, Send / Don't send.
    func askToSend(_ dir: URL) {
        let asks = Self.sendAsks(dir)
        guard !asks.isEmpty else { return }
        sendCards.removeValue(forKey: dir.path)?.dismiss()   // shown again: a closed card can't be answered
        var c = CardContent(kind: .ask)
        c.eyebrow = "Before it's shared"
        c.title = String(Self.callName(dir).prefix(200))
        c.subtitle = CallItem.item(dir).subtitle
        let choices = CardChoices(asks.map { .init(id: $0, title: "Send to \($0)", help: "This place asks every time (Settings → After a call).") },
                                  on: Set(asks))
        c.choices = choices
        c.footer = "No answer in a day sends nothing."
        c.actions.append(CardAction(title: "Send") { [weak self] in
            self?.sendAnswered(dir, Dictionary(uniqueKeysWithValues: asks.map { ($0, choices.on.contains($0)) }))
        })
        c.actions.append(CardAction(title: "Don't send") { [weak self] in
            self?.sendAnswered(dir, Dictionary(uniqueKeysWithValues: asks.map { ($0, false) }))
        })
        notify("Send this call?", asks.joined(separator: ", ") + " asks every time. No answer in a day sends nothing.",
               subtitle: String(Self.callName(dir).prefix(120)), category: "send", dir: dir, id: Self.noteID("send", dir))
        sendCards[dir.path] = PopupPanel.show(c, countdown: 3600)
    }

    /// The answer: written, then a delivery run sends where the owner said yes (and clears the ask).
    func sendAnswered(_ dir: URL, _ answers: [String: Bool]) {
        sendCards.removeValue(forKey: dir.path)?.dismiss()
        lastSendAsked[dir.path] = nil
        clearNotification(Self.noteID("send", dir))
        guard Self.answerSends(dir, answers) else { Log.call(dir, "couldn't save the send answers"); return }
        Log.call(dir, "owner answered: send to \(answers.filter { $0.value }.keys.sorted()), not to \(answers.filter { !$0.value }.keys.sorted())")
        FileManager.default.createFile(atPath: dir.appendingPathComponent(".deliver-pending").path, contents: nil)
        processor.enqueue(dir)
    }

    /// The owner's answer (or the one-day default): run the filing again with it. "omit": to the
    /// team, without the personal remarks the session found (Leave them out); "shared" on such a
    /// call is Share as is.
    func decide(_ dir: URL, _ given: String) {
        let fm = FileManager.default
        guard ["shared", "private", "omit"].contains(given), fm.fileExists(atPath: dir.appendingPathComponent(".asking").path) else { return }
        let personal = PersonalRemarks.list(dir)
        let decision = dir.appendingPathComponent(".personal-decision")
        if !personal.isEmpty {
            // The personal-remarks question: answered in .personal-decision only (util.personal_decision),
            // with the remarks kept after ask.json goes. It never widens where the call goes: only
            // Keep private also narrows the Notion place. Not saved: no answer, asked again.
            let answer = given == "omit" ? "omit" : given == "shared" ? "keep" : "private"
            guard let data = try? JSONSerialization.data(withJSONObject: personal),
                  PrivateFile.write(data, to: dir.appendingPathComponent(".personal-remarks.json")),
                  PrivateFile.write(Data(answer.utf8), to: decision) else { return }
            if given == "private" {
                try? "private".write(to: dir.appendingPathComponent(".share-decision"), atomically: true, encoding: .utf8)
            }
        } else {
            guard given != "omit" else { return }   // a stale "leave them out" with nothing to leave out
            try? given.write(to: dir.appendingPathComponent(".share-decision"), atomically: true, encoding: .utf8)
        }
        try? fm.removeItem(at: dir.appendingPathComponent(".asking"))
        try? fm.removeItem(at: dir.appendingPathComponent("ask.json"))
        try? fm.removeItem(at: dir.appendingPathComponent(".guess-place"))
        clearNotification(Self.noteID("share", dir))   // answered: the question goes
        askCards.removeValue(forKey: dir.path)?.dismiss()
        Log.call(dir, "owner chose \(given)")
        processor.enqueue(dir)
        refreshIcon()
    }

    func expireAsks() {
        guard Date().timeIntervalSince(lastAskSweep) > 60 else { return }
        lastAskSweep = Date()
        for d in askingCalls() {
            let t = (try? FileManager.default.attributesOfItem(atPath: d.appendingPathComponent(".asking").path))?[.modificationDate] as? Date
            if let t, Date().timeIntervalSince(t) > 24 * 3600 { Log.call(d, "no answer in a day; keeping it private"); decide(d, "private") }
        }
        let fm = FileManager.default
        for d in ((try? fm.contentsOfDirectory(at: config.recordingsURL, includingPropertiesForKeys: nil)) ?? []) {
            let f = d.appendingPathComponent(".send-ask.json")
            guard let t = (try? fm.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date else { continue }
            if Date().timeIntervalSince(t) > 24 * 3600 {
                Log.call(d, "no answer in a day; not sent")
                sendAnswered(d, Dictionary(uniqueKeysWithValues: Self.sendAsks(d).map { ($0, false) }))
                try? fm.removeItem(at: f)
            } else if sendCards[d.path] == nil, lastSendAsked[d.path] == nil {
                lastSendAsked[d.path] = Date()
                askToSend(d)   // after a restart
            }
        }
    }

    // MARK: Redo with another AI (RedoSheet)

    /// redo.py keep put the new notes in and reset the folder (exit 30, as a change of type that
    /// files again): file it now. A question about it that was waiting is answered by this.
    func fileAgainAfterRedo(_ dir: URL) {
        Log.call(dir, "new notes kept: filing it again from the start")
        clearNotification(Self.noteID("share", dir))
        clearNotification(Self.noteID("filing", dir))
        askCards.removeValue(forKey: dir.path)?.dismiss()
        processor.enqueue(dir)
        refreshIcon()
    }

    /// Once a place for calls is chosen: the calls kept on this Mac only for want of one are filed
    /// there too (refile.py place-chosen decides, call by call). Looked at once per change of settings.
    func fileCallsKeptForWantOfPlace() {
        guard config.autoProcess, let r = Routing.current(), !r.nowhere else { return }
        let stamp = Routing.configStamp()
        guard stamp != placeCheckedFor else { return }
        placeCheckedFor = stamp
        let root = config.recordingsURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for d in Processor.waitingForPlace(root: root) {
                let end = Pipeline.run(script: "refile.py", args: ["place-chosen", d.path], timeout: 60)
                if end?.exit == .busy { DispatchQueue.main.async { self?.placeCheckedFor = "" } }   // being worked on: looked at again
                guard end?.exit == .fileAgain else { continue }
                Log.call(d, "a place for calls is chosen now; filing it there")
                self?.processor.enqueue(d)
            }
        }
    }

    // MARK: changing a call's type (Home → Recent calls → its … menu)

    /// pipeline/refile.py run: moves or trashes its Notion page, or files it again, so the call is
    /// where its new type goes. Never beside a filing of the same call (the folder lock, and here).
    /// `card`: the card the change was made on, which says how it went: while it is still on screen the
    /// notices go quietly into Notification Center.
    func refile(_ dir: URL, _ type: String, _ choice: String?, card: PopupPanel? = nil, done: @escaping (Bool, String) -> Void) {
        guard !processor.holds(dir) else { done(false, "It is being filed right now: try again when it is done."); return }
        guard !refilesRunning.contains(dir.path) else { done(false, "Its type is being changed right now."); return }
        refilesRunning.insert(dir.path)
        let p = Pipeline.process("refile.py", ["run", dir.path, type] + (choice.map { [$0] } ?? []))
        // What refile.py says on stderr (a crash, a destination that failed) goes to the call's
        // own log, after what is there (O_APPEND: refile.py and its session append to it too).
        let logFD = Darwin.open(dir.appendingPathComponent("pipeline.log").path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        let errLog: FileHandle? = logFD >= 0 ? FileHandle(fileDescriptor: logFD, closeOnDealloc: true) : nil
        let out = Pipe(); p.standardOutput = out; p.standardError = errLog ?? FileHandle.nullDevice
        // Team or Private alone (the type stays): said as that, not as a change of type.
        let placeOnly = choice != nil && CallItem.item(dir).callType.caseInsensitiveCompare(type) == .orderedSame
        do { try p.run() } catch {
            refilesRunning.remove(dir.path)
            done(false, "Couldn't run the recorder's pipeline: reinstall with scripts/install.sh."); return
        }
        Log.call(dir, "changing its type to \(type)\(choice.map { " (\($0))" } ?? "")")
        DispatchQueue.global(qos: .userInitiated).async {
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            let rc = p.terminationReason == .exit ? p.terminationStatus : -1
            let end = PipelineExit(rawValue: rc)
            let last = text.split(separator: "\n").last.map { String($0.prefix(400)) } ?? ""
            DispatchQueue.main.async {
                let said = "change of type exited \(rc)\(end.map { " (\($0))" } ?? ""): \(last)"
                // 1: refused before anything was done (said in its line); a signal (-1) is the app quitting.
                if end?.isFailure ?? (rc != 1 && rc != -1) { Log.callError(dir, said) } else { Log.call(dir, said) }
                self.refilesRunning.remove(dir.path)
                let label = type.replacingOccurrences(of: "_", with: " ")
                let quiet = card?.isShown == true
                switch end {
                case .notMoved?:
                    // The type changed here, but the Notion page isn't this Mac's to move: said
                    // plainly, never as done.
                    if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".deliver-pending").path) {
                        self.processor.enqueue(dir)   // a destination failed: sent again later
                    }
                    let why = last.prefix(1).uppercased() + last.dropFirst()
                    self.notify("Not moved in Notion", why, about: dir, id: Self.noteID("filing", dir), quiet: quiet)
                    done(false, why)
                case .needsChoice?:
                    // This type asks where it goes: its card has Team and Private.
                    self.clearNotification(Self.noteID("filing", dir))
                    card?.dismiss()   // that card takes its place
                    self.confirmRefile(dir, type, nil)
                    done(true, "")
                case .filed?, .deliveryFailed?:
                    if end == .deliveryFailed { self.processor.enqueue(dir) }   // a destination failed: sent again later
                    // Exit 0 with nothing done (it was already filed that way) is not a move.
                    let noChange = end == .filed && last.lowercased().hasPrefix("nothing to change")
                    let what = noChange ? "No change" : !placeOnly ? "Changed to \(label)" : choice == "private" ? "Made private" : "Moved to the team"
                    let detail = last.prefix(1).uppercased() + last.dropFirst() + "."
                    self.notify(what, detail, about: dir, id: Self.noteID("filing", dir), quiet: quiet)
                    self.askToSend(dir)   // a place the new type goes to may ask every time
                    done(true, "\(what). \(detail)")
                case .fileAgain?:
                    // Filed again from the start with this type (refile.py reset the folder). A
                    // question about it that was waiting is answered by this.
                    self.clearNotification(Self.noteID("share", dir))
                    self.clearNotification(Self.noteID("filing", dir))
                    if let asked = self.askCards.removeValue(forKey: dir.path), asked !== card { asked.dismiss() }
                    self.processor.enqueue(dir)
                    done(true, "Filing it again as \(label). It takes a few minutes, and a card shows when it is done.")
                case .partway?:
                    // refile.py itself failed while changing it, or the page's Type was set and the
                    // page then didn't move (its last line says which): the page or the folder may
                    // be half changed, so never "nothing was changed".
                    let why = last.isEmpty ? "Failed partway" : last.prefix(1).uppercased() + last.dropFirst()
                    self.notify("Couldn't change the call's type",
                                why + ". Check the call in Notion and pipeline.log in the call's folder.",
                                about: dir, id: Self.noteID("filing", dir), quiet: quiet)
                    done(false, "Couldn't change it: " + why + " (check the call in Notion and pipeline.log in its folder)")
                default:
                    var why = last.hasPrefix("not changed: ") ? String(last.dropFirst("not changed: ".count)) : last
                    if why.isEmpty { why = "see pipeline.log in the call's folder" }
                    why = why.prefix(1).uppercased() + why.dropFirst()
                    // 1 (refused), 14 (Notion couldn't be changed) and 15 (being filed right now) changed
                    // nothing. Any other end (a crash, a kill) may have stopped part-way.
                    let clean = rc == 1 || end == .failed || end == .busy
                    self.notify("Couldn't change the call's type",
                                why + (clean ? ". Nothing was changed." : ". It may have stopped part-way: check the call in Notion, and pipeline.log in the call's folder."),
                                about: dir, id: Self.noteID("filing", dir), quiet: quiet)
                    done(false, "Couldn't change it: " + why + (clean ? "" : " (check the call in Notion, and pipeline.log in its folder)"))
                }
                self.refreshIcon()
            }
        }
    }

    @objc func sendAskClicked(_ sender: NSMenuItem) {
        if let d = sender.representedObject as? URL { askToSend(d) }
    }

    @objc func shareChosen(_ s: NSMenuItem) {
        guard let (d, c) = s.representedObject as? (URL, String) else { return }
        decide(d, c)
    }
}
