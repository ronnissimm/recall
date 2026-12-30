import AppKit
import SoundAnalysis
import SwiftUI
import Vision

/// A guest who hasn't joined (`lateGuest`): the owner is on a calendar meeting with someone from
/// outside, some minutes in (`lateGuestMinutes`), and none of them is there. A card shows an email
/// that asks whether they are still joining or would rather reschedule; it goes out only when the
/// owner presses Send email. pipeline/late_guest.py says who is a guest and writes the email.
///
/// Whether a guest is there is told on this Mac, from two things the recording has anyway: somebody
/// speaking on the call's sound (macOS's own sound recognition), and the names the meeting shows on
/// screen (macOS's own text recognition). Nothing of it is kept or sent.
enum LateGuest {
    struct Person: Equatable {
        var name: String
        var email: String
    }

    /// A line of text on the meeting's screen; `box` from 0 to 1, from the bottom left (Vision's way).
    struct Line {
        var text: String
        var box: CGRect = .zero
    }

    /// How often the call is looked at.
    static let every: TimeInterval = 20
    /// The owner has been on the call at least this long before anyone is said to be missing.
    static let settle: TimeInterval = 60
    /// This long after the card was due it isn't shown any more (the owner joined very late, or it
    /// couldn't be told until then).
    static let window: TimeInterval = 15 * 60
    /// Seconds of speech on the call's sound that mean someone else is there: more than an app's own
    /// "Recording in progress".
    static let someone = 4.0

    static func due(start: Date, minutes: Int, since: Date) -> Date {
        max(start.addingTimeInterval(Double(max(0, minutes)) * 60), since.addingTimeInterval(settle))
    }
    static func over(start: Date, minutes: Int) -> Date {
        start.addingTimeInterval(Double(max(0, minutes)) * 60 + window)
    }

    // MARK: who is there

    /// The guests to ask about: [] when enough of them are there, nil when it can't be told.
    /// `seen`: addresses of the guests whose name was on screen; `speech`: someone was heard on the
    /// call's sound; `colleagues`: some are on the invite; `colleagueSeen`: one's name was on screen;
    /// `looked`: the meeting's window was read, or can't be on this call.
    static func missing(_ guests: [Person], seen: Set<String>, speech: Bool, colleagues: Bool, colleagueSeen: Bool,
                        looked: Bool = true, anyMissing: Bool) -> [Person]? {
        let rest = guests.filter { !seen.contains($0.email) }
        if rest.isEmpty || (!anyMissing && !seen.isEmpty) { return [] }
        if seen.isEmpty {
            // Silence, and no guest's name: nobody came. Not before the screen was read: they may be muted.
            if !speech { return looked ? rest : nil }
            // Someone speaks. With no colleague invited it is a guest; which one can't be told.
            if !colleagues { return guests.count == 1 || !anyMissing ? [] : nil }
            // It may be a colleague: only when the names on screen can be read, theirs among them.
            return colleagueSeen && rest.allSatisfy(readable) ? rest : nil
        }
        return rest.allSatisfy(readable) ? rest : nil
    }

    /// macOS reads names in Latin letters on screen; it doesn't read every alphabet (Hebrew), and
    /// such a guest could be there unseen.
    static func readable(_ p: Person) -> Bool {
        nameWords(p).contains { $0.unicodeScalars.allSatisfy { $0.value < 0x250 } }
    }

    static func words(_ s: String) -> [String] {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil).lowercased()
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The words of a person's name, first name first; from the address when the invite has no name.
    static func nameWords(_ p: Person) -> [String] {
        let name = p.name.contains("@") ? "" : p.name
        let parts = name.split(separator: ",", maxSplits: 1).map(String.init)
        // "Cohen, Dana", not "Dana Cohen, PhD".
        if parts.count == 2 { return words(parts[0]).count == 1 ? words(parts[1]) + words(parts[0]) : words(parts[0]) }
        let w = words(name)
        return !w.isEmpty ? w : words(String(p.email.prefix { $0 != "@" })).filter { $0.count >= 3 && Int($0) == nil }
    }

    /// Whether the meeting's screen shows this person as someone on the call: a short label with their
    /// first and last name, or their first name alone when nobody in `others` shares it. Not the
    /// meeting's own title (`title`), which often names the guest too, nor a list of people who
    /// were invited and aren't there.
    static func shows(_ p: Person, _ lines: [Line], title: String, others: [Person]) -> Bool {
        let name = nameWords(p)
        guard let first = name.first, let last = name.last, first.count >= 2 else { return false }
        let shared = others.contains { nameWords($0).first == first }
        let t = words(title)
        var asTitle = 0
        for l in present(lines) {
            let w = words(l.text)
            guard !w.isEmpty, w.count <= name.count + 3, !w.contains("linkedin"), !w.contains("invited") else { continue }
            if !t.isEmpty, holds(w, t) {
                // The title alone, when the title is just the guest's name: a second one is their label.
                if w == t { asTitle += 1 }
                if asTitle < 2 || w != t { continue }
            }
            if name.count >= 2, w.contains(first), w.contains(last) { return true }
            if !shared, w.first == first, w.count <= 3, first.count >= 3 || w.count == 1 { return true }
        }
        return false
    }

    /// `a` has `b`'s words, in a row.
    private static func holds(_ a: [String], _ b: [String]) -> Bool {
        a.count >= b.count && (0...(a.count - b.count)).contains { Array(a[$0..<($0 + b.count)]) == b }
    }

    /// Headings over the invited who aren't there, in the people lists of Meet, Zoom and Teams.
    private static let absent = ["also invited", "others invited", "not joined", "not in the call", "not in the meeting", "not in this call"]

    /// The lines without those under such a heading, in its column.
    static func present(_ lines: [Line]) -> [Line] {
        let heads = lines.filter { l in
            let w = words(l.text).joined(separator: " ")
            return absent.contains { w.hasPrefix($0) }
        }
        guard !heads.isEmpty else { return lines }
        return lines.filter { l in
            !heads.contains { h in l.box.midY <= h.box.midY && l.box.minX >= h.box.minX - 0.05 && l.box.minX <= h.box.minX + 0.3 }
        }
    }

    // MARK: reading the call

    /// The text on a picture. `browser`: a browser's window, whose top (tabs, address, bookmarks)
    /// is left out: a tab can hold the guest's name.
    static func read(_ image: CGImage, browser: Bool) -> [Line] {
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate
        r.usesLanguageCorrection = false
        r.automaticallyDetectsLanguage = true
        if browser { r.regionOfInterest = CGRect(x: 0, y: 0, width: 1, height: 0.86) }
        guard (try? VNImageRequestHandler(cgImage: image).perform([r])) != nil else { return [] }
        return (r.results ?? []).compactMap { o in
            o.topCandidates(1).first.map { Line(text: $0.string, box: o.boundingBox) }
        }
    }

    /// Seconds of speech in 16 kHz mono sound, by macOS's own sound recognition.
    static func speech(_ samples: [Float]) -> Double {
        // Silence (nobody there, or everyone muted) isn't worth looking at.
        guard samples.count > Int(AudioRing.rate * 2), samples.contains(where: { abs($0) > 0.003 }),
              let format = AVAudioFormat(standardFormatWithSampleRate: AudioRing.rate, channels: 1),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let out = pcm.floatChannelData,
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return 0 }
        pcm.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { out[0].update(from: $0.baseAddress!, count: samples.count) }
        request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 1000)
        request.overlapFactor = 0
        let heard = Heard()
        let analyzer = SNAudioStreamAnalyzer(format: format)
        guard (try? analyzer.add(request, withObserver: heard)) != nil else { return 0 }
        analyzer.analyze(pcm, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        return heard.seconds
    }

    private final class Heard: NSObject, SNResultsObserving {
        var seconds = 0.0
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let r = result as? SNClassificationResult,
                  (r.classification(forIdentifier: "speech")?.confidence ?? 0) >= 0.6 else { return }
            seconds += r.timeRange.duration.seconds
        }
    }

    // MARK: the card

    /// "Dana hasn't joined", "Dana and Omer haven't joined", "4 guests haven't joined".
    static func headline(_ missing: [Person]) -> String {
        func called(_ p: Person) -> String {
            guard !p.name.isEmpty, !p.name.contains("@") else { return p.email }
            let parts = p.name.split(separator: ",", maxSplits: 1).map(String.init)
            let given = parts.count == 2 && words(parts[0]).count == 1 ? parts[1] : p.name
            return given.split(separator: " ").first.map(String.init) ?? p.email
        }
        switch missing.count {
        case 1: return "\(called(missing[0])) hasn't joined"
        case 2: return "\(called(missing[0])) and \(called(missing[1])) haven't joined"
        default: return "\(missing.count) guests haven't joined"
        }
    }

    /// The email as late_guest.py wrote it.
    struct Email {
        var to: [String]
        var subject: String
        var body: String
        /// It can be sent from here; else only opened as a draft.
        var send: Bool

        init?(_ d: Data) {
            guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let to = j["to"] as? [String], !to.isEmpty,
                  let s = j["subject"] as? String, let b = j["body"] as? String else { return nil }
            self.to = to; subject = s; body = b; send = j["send"] as? Bool == true
        }
        init(to: [String], subject: String, body: String, send: Bool) {
            self.to = to; self.subject = subject; self.body = body; self.send = send
        }
    }

    /// The card with the whole email on it: what is sent is what is shown.
    static func card(_ missing: [Person], email: Email, start: Date) -> CardContent {
        var c = CardContent(kind: .late)
        c.title = headline(missing)
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        c.subtitle = "The meeting started at \(f.string(from: start))"
        c.body = "To: \(email.to.joined(separator: ", "))\nSubject: \(email.subject)\n\(email.body)"
        c.labelled = true
        c.scrolls = true
        c.footer = email.send ? "Sent from your Gmail, only when you press Send email." : "Opens as a draft for you to send."
        return c
    }
}

/// One recording's look-out for its guests. Main thread only.
final class LateGuestWatch {
    let dir: URL
    let ids: Set<String>
    var guests: [LateGuest.Person] = []
    var colleagues: [LateGuest.Person] = []
    /// late_guest.py has said who the guests are.
    var known = false
    var checking = false
    /// Nothing more to look for: a guest is there, the card was answered, or it is too late for it.
    var finished = false
    /// The card is up, or its email is being written.
    var asked = false
    /// Send was pressed: the card stays until it is known how that went.
    var sending = false
    var panel: PopupPanel?
    var seen: Set<String> = []
    var colleagueSeen = false
    /// The meeting's window was read at least once.
    var looked = false
    var speech = 0.0
    /// How much of the call's sound was listened to (AudioRing.sampleCount).
    var heardTo: UInt64 = 0

    init(dir: URL, ids: Set<String>) { self.dir = dir; self.ids = ids }
}

extension AppController {
    /// From the 2-second loop while a call is recorded, every 20 seconds: have the guests joined?
    func checkLateGuest(call: DetectedCall?, rec: Recorder, dir: URL, started: Date) {
        guard Date().timeIntervalSince(lateGuestLook) >= LateGuest.every else { return }
        lateGuestLook = Date()
        // Only a call that matched a calendar meeting with a link: never WhatsApp or a recording by hand.
        guard let call, !call.ask, currentContact == nil, currentEventLinked, let start = currentEventStart,
              !currentInvitees.isEmpty else { return dropLateGuest() }
        let ids = currentEventIDs.union([currentEventKey])
        if let w = lateGuest, w.dir != dir || w.ids != ids { dropLateGuest() }   // another event after all (repickEvent)
        let cfg = Config.peek()
        guard cfg.lateGuest, cfg.lateGuestSeconds > 0 else { return dropLateGuest() }
        guard lateGuest != nil || lateGuestDone.isDisjoint(with: ids) else { return }
        let w = lateGuest ?? LateGuestWatch(dir: dir, ids: ids)
        lateGuest = w
        guard !w.finished, !w.checking else { return }
        if !w.asked, Date() > LateGuest.over(start: start, minutes: cfg.lateGuestMinutes) { w.finished = true; return }
        w.checking = true
        if !w.known { return findGuests(w) }

        // Before the meeting's start it may be another call (an unplanned one in the same app): that the
        // window can be read counts, who is there doesn't.
        let early = Date() < start, canLook = rec.canPicture
        let me = LateGuest.Person(name: cfg.ownerName, email: "")
        let title = currentEventTitle, guests = w.guests, mates = w.colleagues
        let total = rec.liveSystem.sampleCount
        // At most two minutes at a time: more than the time since the last look.
        let fresh = min(120, Double(total - min(total, w.heardTo)) / AudioRing.rate)
        w.heardTo = total
        let listen = !early && w.speech < LateGuest.someone
        // Nobody else's voice alone settles it when no colleague is invited: the screen is read all the
        // same, for a guest who is there and muted.
        Task.detached(priority: .utility) { [weak self] in
            let speech = listen ? LateGuest.speech(rec.liveSystem.last(fresh)) : 0
            var lines: [LateGuest.Line] = []
            if let p = await rec.picture() { lines = LateGuest.read(p.image, browser: p.browser) }
            let all = guests + mates + [me], read = !lines.isEmpty
            func onScreen(_ p: LateGuest.Person) -> Bool {
                LateGuest.shows(p, lines, title: title, others: all.filter { $0 != p })
            }
            let seen = Set(guests.filter(onScreen).map(\.email)), mate = mates.contains(where: onScreen)
            await MainActor.run { [weak self] in
                guard let self, self.lateGuest === w else { return }
                w.checking = false
                w.looked = w.looked || read
                guard !early else { return }
                w.speech += speech
                w.seen.formUnion(seen)
                w.colleagueSeen = w.colleagueSeen || mate
                self.settleLateGuest(w, start: start, started: started, looked: w.looked || !canLook, cfg: cfg)
            }
        }
    }

    /// Who the call waits for (late_guest.py who).
    private func findGuests(_ w: LateGuestWatch) {
        let args = ["who", w.dir.path] + currentEventDeclined.sorted()
        DispatchQueue.global(qos: .utility).async {
            let r = Pipeline.run(script: "late_guest.py", args: args, timeout: 30)
            let j = r.flatMap { $0.ok ? try? JSONSerialization.jsonObject(with: $0.out) as? [String: Any] : nil }
            func people(_ k: String) -> [LateGuest.Person] {
                ((j?[k] as? [[String: Any]]) ?? []).map { .init(name: $0["name"] as? String ?? "", email: $0["email"] as? String ?? "") }
            }
            let guests = people("guests"), mates = people("colleagues")
            DispatchQueue.main.async {
                w.checking = false
                w.known = true
                w.guests = guests
                w.colleagues = mates
                if guests.isEmpty { w.finished = true }
                if j == nil { Log.callError(w.dir, "late guest: late_guest.py failed (\(r?.status.map(String.init) ?? "not run"))") }
                else { Log.call(w.dir, "late guest: \(guests.count) guest(s) and \(mates.count) colleague(s) on the invite") }
            }
        }
    }

    private func settleLateGuest(_ w: LateGuestWatch, start: Date, started: Date, looked: Bool, cfg: Config) {
        let missing = LateGuest.missing(w.guests, seen: w.seen, speech: w.speech >= LateGuest.someone, colleagues: !w.colleagues.isEmpty,
                                        colleagueSeen: w.colleagueSeen, looked: looked, anyMissing: cfg.lateGuestFor == "anyMissing")
        if missing?.isEmpty == true {
            Log.call(w.dir, "late guest: \(w.seen.isEmpty ? "someone is heard on the call" : "\(w.seen.count) of \(w.guests.count) guest(s) seen on the call")")
            w.finished = true
            lateGuestDone.formUnion(w.ids)
            if !w.sending { w.panel?.dismiss() }   // they made it: nothing to ask any more
            return
        }
        if w.asked {
            if !w.sending, w.panel?.isShown != true { w.finished = true }   // closed, or timed out
            return
        }
        guard let missing, Date() >= LateGuest.due(start: start, minutes: cfg.lateGuestMinutes, since: started) else { return }
        w.asked = true
        w.checking = true
        lateGuestDone.formUnion(w.ids)
        let args = ["write", w.dir.path] + missing.map(\.email)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "late_guest.py", args: args, timeout: 30)
            let email = r.flatMap { $0.ok ? LateGuest.Email($0.out) : nil }
            DispatchQueue.main.async {
                w.checking = false
                // The call ended, or its event turned out to be another.
                guard self.lateGuest === w, case .recording(_, _, let d, _) = self.state, d == w.dir else { return }
                guard let email else {
                    w.finished = true
                    Log.callError(w.dir, "late guest: no email written (\(r?.status.map(String.init) ?? "not run"))")
                    return
                }
                Log.call(w.dir, "late guest: \(missing.count) of \(w.guests.count) guest(s) not on the call; asking the owner")
                var c = LateGuest.card(missing, email: email, start: start)
                let open = CardAction(title: email.send ? "Edit first" : "Open draft") { [weak self] in self?.openLateGuest(w) }
                c.actions = email.send ? [CardAction(title: "Send email", staysOpen: true) { [weak self] in self?.sendLateGuest(w, to: missing) }, open] : [open]
                w.panel = PopupPanel.show(c, countdown: cfg.lateGuestSeconds)
            }
        }
    }

    /// The call is over, the event the watch was for isn't the call's (any more), or the setting is off.
    func dropLateGuest() {
        if let w = lateGuest, !w.sending { w.panel?.dismiss() }
        lateGuest = nil
    }

    private func sendLateGuest(_ w: LateGuestWatch, to missing: [LateGuest.Person]) {
        guard !w.sending else { return }
        w.sending = true
        let who = missing.count == 1 ? missing[0].email : "\(missing.count) guests"
        func card(_ kind: CardContent.Kind, _ eyebrow: String, _ title: String, _ body: String = "") -> CardContent {
            var c = CardContent(kind: kind)
            c.eyebrow = eyebrow; c.title = title; c.body = body
            return c
        }
        w.panel?.update(card(.late, "Sending", "Emailing \(who)…"), countdown: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "late_guest.py", args: ["send", w.dir.path], timeout: 120)
            let j = r.flatMap { $0.ok ? try? JSONSerialization.jsonObject(with: $0.out) as? [String: Any] : nil }
            // No answer from the script: it may have gone out.
            let state = r == nil ? "not-sent" : j?["state"] as? String ?? "unsure", why = String((j?["why"] as? String ?? "").prefix(200))
            DispatchQueue.main.async {
                w.sending = false
                w.finished = true
                Log.call(w.dir, "late guest: email \(state)\(why.isEmpty ? "" : " (\(why))")")
                var c: CardContent
                switch state {
                case "sent": c = card(.ready, "Email sent", "Asked \(who) whether they're still joining")
                case "not-sent":
                    c = card(.problem, "Not sent", "The email to \(who) didn't go out", why.isEmpty ? "" : why.prefix(1).uppercased() + why.dropFirst() + ".")
                    c.actions = [CardAction(title: "Open draft") { [weak self] in self?.openLateGuest(w) }]
                default: c = card(.problem, "Check your Sent mail", "The email to \(who) may have gone out", "Gmail didn't confirm it, so it isn't tried again by itself.")
                }
                if let p = w.panel, p.isShown { p.update(c, countdown: state == "sent" ? 10 : 120) }
                else { w.panel = PopupPanel.show(c, countdown: state == "sent" ? 10 : 120) }
            }
        }
    }

    private func openLateGuest(_ w: LateGuestWatch) {
        w.finished = true
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "late_guest.py", args: ["open", w.dir.path], timeout: 120, mergeErrors: true)
            let last = r?.lastLine() ?? "Reinstall with scripts/install.sh."
            DispatchQueue.main.async {
                Log.call(w.dir, "late guest: \(r?.ok == true ? last : "couldn't open the draft: " + last)")
                if r?.ok != true { self.notify("Couldn't open the email", last) }
                else if last.contains("clipboard") { self.notify("Email to your guest", last.prefix(1).uppercased() + last.dropFirst() + ".") }
            }
        }
    }
}

/// Settings → Recording: the card for a guest who hasn't joined, when it comes, for whom, and its email.
struct LateGuestCard: View {
    @State private var on = true
    @State private var minutes = 5
    @State private var stays = 300
    @State private var anyMissing = false
    @State private var send = true
    @State private var subject = ""
    @State private var message = ""
    @State private var note = ""
    /// late_guest.py's SUBJECT and MESSAGE, shown while the owner has none of their own.
    static let subject = "Are you still joining? {meeting}"
    static let message = """
    Hi {names},

    I'm on the call for our meeting. Are you still able to join?

    If now doesn't work, I'm happy to reschedule. Just let me know what time suits you.

    Best,
    {owner}
    """

    var body: some View {
        Card {
            SettingRow(title: "When a guest hasn't joined",
                       detail: "On a calendar meeting with someone from outside your company, a card offers to email them: are they still joining, or would they rather reschedule? You see the email first, and nothing is sent until you press the button.") {
                Toggle("", isOn: saved($on, "lateGuest")).toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            if on {
                Divider()
                SettingRow(title: "Ask after", detail: "Counted from the meeting's start time.") {
                    Stepper("\(minutes) min", value: saved($minutes, "lateGuestMinutes"), in: 0...60).fixedSize()
                }
                SettingRow(title: "With several guests",
                           detail: anyMissing ? "The email goes only to the ones who aren't there. It goes by the names shown in the meeting, so it asks only when it can read them."
                                              : "One guest on the call is enough: no card then.") {
                    Picker("", selection: Binding(get: { anyMissing }, set: { v in
                        if save("lateGuestFor", v ? "anyMissing" : "noneJoined") { anyMissing = v }
                    })) {
                        Text("Only if none joined").tag(false)
                        Text("If anyone is missing").tag(true)
                    }.labelsHidden().fixedSize()
                }
                SettingRow(title: "The button", detail: "Sending uses your Gmail connector in Claude. Without one, or with Codex, it opens a draft.") {
                    Picker("", selection: saved($send, "lateGuestSend")) {
                        Text("Sends the email").tag(true)
                        Text("Opens a draft").tag(false)
                    }.labelsHidden().fixedSize()
                }
                SettingRow(title: "Card stays up", detail: "It also closes by itself when the guest joins.") {
                    Picker("", selection: saved($stays, "lateGuestSeconds")) {
                        ForEach(Array(Set([60, 120, 300, 600, stays])).sorted(), id: \.self) { s in
                            Text(s % 60 == 0 ? "\(s / 60) min" : "\(s) s").tag(s)
                        }
                    }.labelsHidden().fixedSize()
                }
                Divider()
                Text("The email").font(.callout.weight(.medium))
                TextField("Subject", text: $subject)
                TextField("Message", text: $message, axis: .vertical).lineLimit(4...14)
                Note("{names} is the guests' first names, {meeting} the meeting's title, {owner} your name. Add your booking link here if you have one.")
                HStack {
                    Button("Save") { saveEmail() }.controlSize(.small)
                    Button("Use the default") { subject = Self.subject; message = Self.message; saveEmail() }.controlSize(.small)
                }
            }
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear {
            let c = Config.peek()
            on = c.lateGuest && c.lateGuestSeconds > 0; minutes = c.lateGuestMinutes; stays = c.lateGuestSeconds > 0 ? c.lateGuestSeconds : 300
            anyMissing = c.lateGuestFor == "anyMissing"; send = c.lateGuestSend
            subject = Self.orDefault(c.lateGuestSubject, Self.subject); message = Self.orDefault(c.lateGuestMessage, Self.message)
        }
    }

    static func orDefault(_ s: String, _ d: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? d : s
    }

    /// What is kept: "" for the default, so a better default later reaches everyone who never changed it.
    static func stored(_ s: String, _ d: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t == d ? "" : String(t.prefix(4000))
    }

    private func save(_ key: String, _ value: Any) -> Bool {
        let ok = key == "lateGuest" && value as? Bool == true
            ? Config.setMany(["lateGuest": true, "lateGuestSeconds": stays]) : Config.set(key, value)
        note = ok ? "" : "Couldn't save it: check the settings file."
        return ok
    }

    private func saved<T>(_ state: Binding<T>, _ key: String) -> Binding<T> {
        Binding(get: { state.wrappedValue }, set: { v in if save(key, v) { state.wrappedValue = v } })
    }

    private func saveEmail() {
        let ok = Config.setMany(["lateGuestSubject": Self.stored(subject, Self.subject), "lateGuestMessage": Self.stored(message, Self.message)])
        subject = Self.orDefault(subject, Self.subject)
        message = Self.orDefault(message, Self.message)
        note = ok ? "Saved" : "Couldn't save it: check the settings file."
    }
}
