import AppKit
import SwiftUI
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

/// Command-line modes, for testing and diagnostics. Each one does its job and exits:
///   CallRecorder --detect                 print what the call detector sees
///   CallRecorder --ask-test               show the "Record this call?" popup for 10 s
///   CallRecorder --record-test [N] [bundle-id] ["window title"]   record N seconds into _record-test
///   CallRecorder --explain-test GUEST.wav [MIC.wav] [--summarize [SECONDS]]   run "Explain that" (or Summarize) on audio files
///   CallRecorder --process DIR            run the pipeline for one call folder
///   CallRecorder --cards-demo [PREFIX]    show one of every popup card (sample text); with PREFIX, also
///                                         save each as PREFIX-<name>.png and exit
/// Kept alive for --ask-test.
private var askTestPanel: PopupPanel?

enum CLI {
    /// Runs the mode named in `args`, if any (and never returns then).
    static func runIfAsked(_ args: [String]) {
        if args.contains("--detect") {
            let c = Config.load()
            print("audio processes:", CallDetector.describe())
            print("screen-recording permission:", CGPreflightScreenCaptureAccess())
            let titles = CallDetector.windowTitles()
            print("window titles visible: \(titles.count)")
            for t in titles.prefix(40) { print("  [\(t.pid)] \(t.owner): \(t.title)") }
            for b in ["com.google.Chrome", "com.apple.Safari"] where NSRunningApplication.runningApplications(withBundleIdentifier: b).count > 0 {
                print("tabs in \(b):", CallDetector.tabURLs(b).count)
            }
            print("detected call:", String(describing: CallDetector.detect(config: c)))
            exit(0)
        }

        if let i = args.firstIndex(of: "--cards-demo") {
            let prefix = i + 1 < args.count && !args[i + 1].hasPrefix("--") ? args[i + 1] : nil
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let cards = CardDemo.all()
            if let prefix {
                // Rendered straight from the view (no window, no screen-recording permission), on a
                // dark backdrop like the card's own.
                MainActor.assumeIsolated {   // at start, on the main thread
                for (name, c) in cards {
                    let m = CardModel(c.content)
                    m.countdown = c.countdown.map { s in   // a third of it gone
                        var d = CardCountdown(total: Double(s), now: 0)
                        d.pause(now: Double(s) / 3)
                        return d
                    }
                    m.working = c.countdown == nil && c.working
                    m.closable = name != "record"
                    let view = CardView(model: m)
                        .background(Color(white: 0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding(16)
                        .background(Color(white: 0.45))
                        .environment(\.colorScheme, .dark)
                    let r = ImageRenderer(content: view)
                    r.scale = 2
                    if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: "\(prefix)-\(name).png"))
                        print("\(prefix)-\(name).png")
                    }
                }
                }
                exit(0)
            }
            // All of them: those that don't fit the screen show as the ones above close.
            for (name, c) in cards { PopupPanel.show(c.content, countdown: c.countdown, working: c.working, closable: name != "record") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(0) }
            app.run()
        }

        if args.contains("--ask-test") {
            // Show the "Record this call?" popup for 10 s and print the answer (to check how it looks).
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            askTestPanel = AppController.showRecordAsk(service: "WhatsApp", detail: "Call Recorder asks before recording WhatsApp calls. Nothing is recorded unless you choose Record.") { yes in
                print(yes ? "Record" : "Skip"); exit(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { print("no answer"); exit(0) }
            app.run()
        }

        if let i = args.firstIndex(of: "--record-test") {
            // Record N seconds (default 10) of screen + mic + system audio into a test folder.
            let secs = Double(i + 1 < args.count ? args[i + 1] : "10") ?? 10
            let c = Config.load()
            let dir = c.recordingsURL.appendingPathComponent("_record-test")
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            print("screen permission:", CGPreflightScreenCaptureAccess(), " mic permission:", AVCaptureDevice.authorizationStatus(for: .audio).rawValue, "(3 = granted)")
            let rec = Recorder(dir: dir, config: c)
            Task {
                do {
                    // Optional: `--record-test N <bundle-id>` captures only that app, like a detected call.
                    let pid = i + 2 < args.count ? NSRunningApplication.runningApplications(withBundleIdentifier: args[i + 2]).first?.processIdentifier ?? 0 : 0
                    // and `--record-test N <bundle-id> "<window title>"` films only that window, like a browser call.
                    let win: String? = i + 3 < args.count ? args[i + 3] : nil
                    try await rec.start(preferPID: pid, meeting: win.map { Recorder.Meeting(name: $0) })
                    print("recording \(Int(secs)) s… (speak, and play some audio)")
                    try await Task.sleep(nanoseconds: UInt64(secs * 1e9))
                    let offs = await rec.stop()
                    let st = rec.audioStats
                    print("mic buffers: \(st.mic), system-audio buffers: \(st.system), offsets: \(offs)")
                    for f in ["screen.mp4", "mic.m4a", "system.m4a"] {
                        let a = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(f).path))?[.size] as? Int ?? 0
                        print("  \(f): \(a) bytes")
                    }
                    print("files in", dir.path)
                    exit(st.mic > 0 && st.system > 0 ? 0 : 2)
                } catch {
                    print("FAILED:", error.localizedDescription)
                    exit(1)
                }
            }
            RunLoop.main.run()
        }

        // Test the live "Explain" path without a call: feed a recording through the in-memory buffers as
        // if it were the call audio, then show the card. --explain-test <guest audio> [mic audio]
        if let i = args.firstIndex(of: "--explain-test"), i + 1 < args.count {
            func feed(_ path: String, into ring: AudioRing) {
                guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { print("can't read \(path)"); exit(1) }
                let fmt = f.processingFormat
                while true {
                    guard let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1024), (try? f.read(into: b)) != nil, b.frameLength > 0 else { break }
                    var sb: CMSampleBuffer?
                    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(fmt.sampleRate)),
                                                    presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
                    guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                                               refcon: nil, formatDescription: fmt.formatDescription, sampleCount: CMItemCount(b.frameLength),
                                               sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                               sampleSizeArray: nil, sampleBufferOut: &sb) == noErr, let s = sb,
                          CMSampleBufferSetDataBufferFromAudioBufferList(s, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                         flags: 0, bufferList: b.audioBufferList) == noErr else { continue }
                    ring.add(s)
                }
            }
            let guest = AudioRing(), me = AudioRing()
            feed(args[i + 1], into: guest)
            if i + 2 < args.count, !args[i + 2].hasPrefix("--") { feed(args[i + 2], into: me) }
            let sum = args.firstIndex(of: "--summarize")
            let kind: LiveAsk = sum == nil ? .explain : .summarize
            let secs = sum.flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? (kind == .explain ? 30 : 60)
            let cfg = Config.load()
            let t0 = Date()
            let (heard, answer) = AppController.explain(system: guest.last(secs), mic: me.last(secs), owner: cfg.ownerName,
                                                        model: cfg.explainModel, title: "Explain test", kind: kind, seconds: secs)
            print(String(format: "%.1f s", Date().timeIntervalSince(t0)))
            print("HEARD: \(heard)\nANSWER: \(answer)")
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            var first = CardContent(kind: .explain)
            first.subtitle = "Explain test"
            first.quote = heard
            first.body = answer
            PopupPanel.show(first, countdown: 12)
            var second = CardContent(kind: .info)
            second.body = "A second card stacks under the first."
            PopupPanel.show(second, countdown: 8)
            if let snap = ProcessInfo.processInfo.environment["EXPLAIN_SNAPSHOT"] {
                // Render the cards to PNGs (no screen-recording permission needed) to check their layout.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    for (n, p) in PopupPanel.open.enumerated() {
                        guard let v = p.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(snap)-\(n).png"))
                        print("card \(n): \(p.frame)")
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 14) { exit(0) }
            app.run()
        }

        if let i = args.firstIndex(of: "--process"), i + 1 < args.count {
            let p = Processor()
            let sem = DispatchSemaphore(value: 0)
            var result = false
            p.onDone = { _, ok in result = ok; sem.signal() }
            p.onGone = { _ in print("call folder is gone"); exit(1) }
            // Nothing more comes from this run: without this the wait below would never end.
            p.onWaiting = { _ in print("a later part of this call is being recorded; it is filed with that part when it ends"); exit(0) }
            let d = URL(fileURLWithPath: args[i + 1])
            if FileManager.default.fileExists(atPath: d.appendingPathComponent(".filed").path) { print("already filed"); exit(0) }
            // A missing folder is dropped or looked at later, never done: nothing would end the wait.
            if !FileManager.default.fileExists(atPath: d.path) { print("call folder not found: \(d.path)"); exit(1) }
            p.enqueue(d)
            sem.wait()
            exit(result ? 0 : 1)
        }
    }
}

/// Sample cards for --cards-demo: one of each kind, with long text where text gets long in real use.
enum CardDemo {
    struct Sample { var content: CardContent; var countdown: Int?; var working = false }

    static func all() -> [(String, Sample)] {
        var out: [(String, Sample)] = []
        let none = {}

        let team = AppController.readyChips(place: "shared", type: "sales", teamSetUp: true, privateSetUp: true)
        var ready = CardContent(kind: .ready)
        ready.title = "Quarterly pricing review with the Northwind procurement team and their new finance lead"
        ready.subtitle = "Sun 13 Dec, 15:02 · 47 min · Zoom"
        ready.body = "Agreed to send a revised three-year quote by Thursday; they want volume tiers above 500 seats and a pilot for the EMEA team before signing."
        ready.bodyLines = 4
        ready.chips = [.init(symbol: "tag.fill", text: team.type ?? "", tint: .blue, menu: [CardAction(title: "Change type", run: none)]),
                       .init(symbol: team.place!.symbol, text: team.place!.text, tint: team.place!.tint, menu: [CardAction(title: "Make private", run: none)])]
        ready.actions = [CardAction(title: "Review", run: none), CardAction(title: "Notion", run: none), CardAction(title: "Follow-up", run: none)]
        ready.more = [CardAction(title: "Make private", run: none), CardAction(title: "Change type", run: none)]
        ready.notes = [.init(symbol: "envelope.fill", text: "Follow-up email drafted: “Revised quote and next steps”. Nothing is sent: Follow-up opens it in your email app to check and send.", tint: .blue)]
        out.append(("ready-team", Sample(content: ready, countdown: 180)))

        let mine = AppController.readyChips(place: "private", type: "investor", teamSetUp: true, privateSetUp: true)
        var priv = CardContent(kind: .ready)
        priv.title = "Coffee chat with Dana"
        priv.subtitle = "Sun 13 Dec, 11:30 · 25 min · Google Meet"
        priv.body = "Dana is raising a seed fund; asked for an intro to two founders in climate."
        priv.chips = [.init(symbol: "tag.fill", text: mine.type ?? "", tint: .blue, menu: [CardAction(title: "Change type", run: none)]),
                      .init(symbol: mine.place!.symbol, text: mine.place!.text, tint: mine.place!.tint, menu: [CardAction(title: "Share with team…", run: none)])]
        priv.actions = [CardAction(title: "Review", run: none), CardAction(title: "Notion", run: none)]
        priv.more = [CardAction(title: "Share with team…", run: none), CardAction(title: "Change type", run: none)]
        priv.notes = [.init(symbol: "exclamationmark.triangle.fill", text: "Couldn't send it to crm-webhook yet; trying again later.", tint: .yellow)]
        out.append(("ready-private", Sample(content: priv, countdown: 60)))

        var ask = CardContent(kind: .ask)
        ask.title = "Intro call with Sam from a design agency about a possible partnership or reseller deal"
        ask.subtitle = "Sun 13 Dec, 16:10 · 31 min · Zoom"
        ask.chips = [.init(symbol: "tag", text: "Maybe partner", tint: .blue)]
        ask.body = "Claude couldn't tell what kind of call this was.\nSam's agency resells tools to mid-size studios and wants a referral fee."
        ask.footer = "No answer in a day keeps it private."
        ask.actions = [CardAction(title: "It's partner (team)", run: none), CardAction(title: "Keep private", run: none)]
        ask.more = [CardAction(title: "Other type", run: none)]
        out.append(("ask", Sample(content: ask, countdown: 3600)))

        // Share with team… on the Ready card: the question, the change under way, and one that failed.
        let plan = RefilePlan(ok: true, error: "", needsChoice: false, choices: [], action: "move",
                              lines: ["Its Notion page moves to your team database (the link stays the same). Your team can see it there."],
                              warning: "crm-webhook already got this call, and the recorder can't take it back from there.")
        var share = AppController.changeCard("Coffee chat with Dana", type: "investor", choice: "shared", placeOnly: true, plan: plan)
        share.actions = [CardAction(title: "Share with team"), CardAction(title: "Cancel")]
        out.append(("share", Sample(content: share, countdown: 120)))
        var failed = CardContent(kind: .problem)
        failed.eyebrow = "The change didn't go through"
        failed.title = "Coffee chat with Dana"
        failed.body = "Couldn't change it: the page couldn't be read in one of your call databases"
        failed.actions = [CardAction(title: "Try again"), CardAction(title: "Back")]
        out.append(("share-failed", Sample(content: failed, countdown: 300)))

        var join = CardContent(kind: .join)
        join.eyebrow = "Meeting starting"
        join.title = "Weekly product sync"
        join.subtitle = "Zoom · starts at 17:00"
        join.actions = [CardAction(title: "Join Zoom", run: none)]
        out.append(("join", Sample(content: join, countdown: 120)))

        out.append(("brief", Sample(content: AppController.briefCard(
            title: "Dana Levi · Northwind",
            text: "Dana Levi, Head of Procurement at Northwind; second call.\n## About\nCompany: Northwind sells logistics software to retailers; raised a $40M Series C (Oct 2026).\nMet: intro from Sam Ortiz (Sep 2026).\n## Where things stand\nWhy now: Dana asked to review pricing before their January budget freeze (email, 9 Dec).\nLast time (2 Dec): asked for volume pricing above 500 seats.\nOpen, you: send the security questionnaire (2 Dec).\nOpen, them: share their rollout timeline (2 Dec).\nDeal: Northwind expansion, proposal stage, $84k.\n## To raise\n- Whether the EMEA pilot can start in January.\n- What the new Series C means for their 2027 rollout.",
            sources: ["past calls", "calendar", "Notion", "email"]), countdown: 90)))
        out.append(("brief-working", Sample(content: AppController.briefCard(title: "Dana Levi · Northwind", text: "Preparing your brief…"),
                                            countdown: nil, working: true)))

        var ex = CardContent(kind: .explain)
        ex.subtitle = "The last 30 s · asked 12:03 into the call"
        ex.quote = "so if we move the SOC 2 type two audit to Q2 we can still hit the procurement window, assuming the DPA redlines come back before then"
        ex.body = "SOC 2 Type II is a security audit over months, not a one-off check. They're saying the audit can move to April–June and still be done in time for Northwind's buying cycle, as long as legal finishes the data-processing agreement first."
        out.append(("explain", Sample(content: ex, countdown: 45)))

        var rec = CardContent(kind: .record)
        rec.title = "WhatsApp call"
        rec.body = "Call Recorder asks before recording WhatsApp calls. Nothing is recorded unless you choose Record."
        rec.actions = [CardAction(title: "Record", run: none), CardAction(title: "Skip", run: none)]
        out.append(("record", Sample(content: rec, countdown: nil, working: false)))
        let guests = [LateGuest.Person(name: "Dana Levi", email: "dana@northwind.example"), .init(name: "Omer Katz", email: "omer@northwind.example")]
        let text = LateGuestCard.message.replacingOccurrences(of: "{owner}", with: "Sam")
        for (name, who, names, send) in [("late-send", 1, "Dana", true), ("late-draft", 2, "Dana and Omer", false)] {
            let some = Array(guests.prefix(who))
            var late = LateGuest.card(some, email: .init(to: some.map(\.email), subject: "Are you still joining? Northwind intro",
                                                         body: text.replacingOccurrences(of: "{names}", with: names), send: send),
                                      start: Date(timeIntervalSince1970: 1_797_260_400))
            late.actions = send ? [CardAction(title: "Send email", run: none), CardAction(title: "Edit first", run: none)] : [CardAction(title: "Open draft", run: none)]
            out.append((name, Sample(content: late, countdown: 300)))
        }
        return out
    }
}
