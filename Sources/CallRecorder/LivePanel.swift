import SwiftUI

/// Live lines while a call is recorded (pipeline/live_assist.py): one worker for the recording,
/// running while the Live transcript panel is open or the live feed is on, and stopped with the
/// recording. The feed (Settings → Recording → Live feed) gives each line to the owner's own tools
/// on this Mac: a file and, if set, their program. Nothing here is sent anywhere by the app.
extension AppController {
    @objc func openLivePanel() {
        guard !busy, case .recording(_, let recorder, let dir, _) = state else { return }
        livePanel.show(liveSession(recorder: recorder, dir: dir))
    }

    /// Pause or resume the live feed for this recording only (the setting stays as it is).
    @objc func toggleLiveFeed() {
        guard !busy, case .recording(_, let recorder, let dir, _) = state else { return }
        let session = liveSession(recorder: recorder, dir: dir)
        session.setFeeding(!session.feeding)
        // Paused: what was fed so far goes now, not after the call (a private call's start).
        if !session.feeding { LiveSession.removeFeedFileSoon() }
        Log.write(session.feeding ? "live feed resumed for this call" : "live feed paused for this call")
    }

    func liveSession(recorder: Recorder, dir: URL) -> LiveSession {
        if let s = liveLines, s.mic === recorder.liveMic { return s }
        liveLines?.end()
        let s = LiveSession(mic: recorder.liveMic, system: recorder.liveSystem, call: dir.lastPathComponent)
        liveLines = s
        return s
    }

    func startLiveFeedIfOn(recorder: Recorder, dir: URL) {
        guard config.liveFeed else { return }
        liveSession(recorder: recorder, dir: dir).setFeeding(true)
        Log.write("live feed on" + (config.liveFeedCommand.isEmpty ? "" : " (with your program)"))
    }

    /// The recording stopped: the panel closes, the worker stops, and the feed file goes a little
    /// later, so a tool following it reads the last lines and the end line first. Also at launch
    /// and quit (applicationDidFinishLaunching, applicationWillTerminate), for a recording cut short.
    func endLive() {
        livePanel.close()
        let fed = liveLines?.everFed ?? false
        liveLines?.end()
        liveLines = nil
        guard fed else { return }
        LiveSession.endings += 1
        let ending = LiveSession.endings
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            // Only this recording's file: not once another recording has fed or ended since.
            guard let self, LiveSession.endings == ending, self.liveLines?.everFed != true else { return }
            LiveSession.removeFeedFile()
        }
    }

    /// The setting turned off during a recording stops its feed now; a new program takes over now.
    func liveFeedSettingChanged() {
        guard let s = liveLines, s.everFed else { return }
        let c = Config.peek()
        if !c.liveFeed {
            if s.feeding { Log.write("live feed turned off in Settings: stopped for this call") }
            s.setFeeding(false)
            if FileManager.default.fileExists(atPath: LiveSession.feedFile.path) { LiveSession.removeFeedFileSoon() }
        } else if s.feeding, c.liveFeedCommand != s.program {
            s.restartFeed()
            Log.write("live feed program changed: restarted for this call")
        }
    }

    var liveFeedOn: Bool { liveLines?.feeding ?? false }
}

final class LivePanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var session: LiveSession?

    func show(_ session: LiveSession) {
        if let panel, self.session === session { panel.makeKeyAndOrderFront(nil); return }
        close()
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 560),
                             styleMask: [.titled, .closable, .resizable, .utilityWindow],
                             backing: .buffered, defer: false)
        window.title = "Live transcript"
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.hidesOnDeactivate = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.delegate = self
        window.contentView = NSHostingView(rootView: LiveTranscriptView(session: session))
        window.center()
        self.session = session
        panel = window
        window.makeKeyAndOrderFront(nil)
        session.setViewing(true)
    }

    func close() { panel?.close() }

    func windowWillClose(_ notification: Notification) {
        session?.setViewing(false)
        session = nil
        panel = nil
    }
}

final class LiveSession: ObservableObject {
    static var feedFile: URL { Config.supportDir.appendingPathComponent("live/feed.jsonl") }
    /// Recordings whose feed ended: the delayed delete removes only the last one's file.
    static var endings = 0
    /// Feeds started (each makes a new file): a delayed delete never takes a newer feed's file.
    static var feedStarts = 0
    static func removeFeedFile() { try? FileManager.default.removeItem(at: feedFile) }
    /// After a pause: a moment for the stopped worker's end line, unless a new feed started meanwhile.
    static func removeFeedFileSoon() {
        let started = feedStarts
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if feedStarts == started { removeFeedFile() }
        }
    }

    struct Turn: Identifiable {
        let id: Int
        let start: Double
        let track: String
        let text: String
        var time: String { String(format: "%02d:%02d", Int(start) / 60, Int(start) % 60) }
    }

    private struct Event: Decodable {
        let kind: String
        let id: Int?
        let track, text: String?
        let start: Double?
    }

    let mic, system: AudioRing
    let call: String
    private let feed: LiveFeed
    @Published private(set) var turns: [Turn] = []
    @Published private(set) var status = ""
    @Published private(set) var gaps = 0
    @Published private(set) var stopped = false
    /// The live feed runs for this recording (the setting turned it on, or the menu resumed it).
    @Published private(set) var feeding = false
    private(set) var viewing = false
    private(set) var everFed = false
    /// The program the running feed was started with (live_assist.py reads liveFeedCommand at its start).
    private(set) var program = ""
    private var running = false, runningFeed = false
    /// Each worker counts its lines from 1 and its times from 0: kept apart and in one timeline.
    private var generation = 0
    private var opened = Date(), workerStarted = Date()

    init(mic: AudioRing, system: AudioRing, call: String, feed: LiveFeed = LiveFeed()) {
        self.mic = mic
        self.system = system
        self.call = call
        self.feed = feed
    }

    /// The panel opened or closed. Closing clears what it showed.
    func setViewing(_ on: Bool) {
        guard on != viewing else { return }
        viewing = on
        turns.removeAll()
        gaps = 0
        if on { opened = Date() }
        update()
    }

    func setFeeding(_ on: Bool) {
        guard on != feeding else { return }
        feeding = on
        if on { everFed = true }
        update()
    }

    func retry() { if viewing || feeding { start() } }

    /// The worker reads the feed's program when it starts: start it again to use a new one.
    func restartFeed() { if feeding { start() } }

    func end() {
        viewing = false
        feeding = false
        stopWorker()
        turns.removeAll()
    }

    private func update() {
        if !viewing && !feeding { stopWorker(); return }
        if running && runningFeed == feeding { return }
        start()
    }

    private func stopWorker() {
        feed.stop()
        running = false
    }

    private func start() {
        generation += 1
        running = true
        runningFeed = feeding
        stopped = false
        workerStarted = Date()
        if feeding { program = Config.peek().liveFeedCommand; Self.feedStarts += 1 }
        status = "Starting local transcription"
        feed.start(mic: mic, system: system, arguments: feeding ? ["--feed", call] : [],
                   onLine: { [weak self] in self?.receive($0) },
                   onExit: { [weak self] in self?.failed() })
    }

    private func failed() {
        running = false
        stopped = true
        status = "Transcription stopped. Check the installed Whisper model."
        if feeding {
            // Said once, and the menu offers Resume: it doesn't claim to feed while nothing runs.
            feeding = false
            Log.write("live feed stopped: the live transcription worker ended")
        }
    }

    func receive(_ data: Data) {
        guard running, let event = try? JSONDecoder().decode(Event.self, from: data) else { return }
        switch event.kind {
        case "ready": status = feeding ? "Listening on this Mac · live feed on" : "Listening on this Mac"
        case "gap": if viewing { gaps += 1 }
        case "error": failed()
        case "feed-failed": Log.write("live feed: couldn't write \(Self.feedFile.lastPathComponent); the panel goes on without it")
        case "program-failed": Log.write("live feed: your program couldn't be started (it must be an executable file, a script starting with #!)")
        case "turn":
            guard viewing, let n = event.id, n > 0, n < 1 << 32, let raw = event.start, raw >= 0, raw < 1e9,
                  let track = event.track, ["mic", "system"].contains(track),
                  let text = event.text, !text.isEmpty else { return }
            let id = generation << 32 | n
            guard !turns.contains(where: { $0.id == id }) else { return }
            let start = max(0, raw + workerStarted.timeIntervalSince(opened))
            let index = turns.lastIndex(where: { $0.start <= start }).map { $0 + 1 } ?? 0
            turns.insert(Turn(id: id, start: start, track: track, text: text), at: index)
        default: break
        }
    }
}

private struct LiveTranscriptView: View {
    @ObservedObject var session: LiveSession
    @State private var follow = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle().fill(session.stopped ? Color.orange : Color.teal).frame(width: 8, height: 8)
                Text(session.status).font(.callout.weight(.medium))
                Spacer()
                if session.stopped { Button("Retry") { session.retry() } }
            }
            if session.gaps > 0 {
                Text("Audio gaps: \(session.gaps)").font(.caption).foregroundStyle(.orange)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if session.turns.isEmpty {
                            ContentUnavailableView("Waiting for speech", systemImage: "waveform",
                                description: Text("Speech from this point will appear here after a pause."))
                        }
                        ForEach(session.turns) { turn in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(turn.track == "mic" ? "Microphone" : "System audio")
                                        .foregroundStyle(turn.track == "mic" ? Color.teal : Color.indigo)
                                    Text(turn.time).monospacedDigit().foregroundStyle(.secondary)
                                }.font(.caption.weight(.semibold))
                                Text(verbatim: turn.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }.padding(.trailing, 6)
                }
                .onChange(of: session.turns.count) { _, _ in if follow { proxy.scrollTo("latest") } }
                .onChange(of: follow) { _, enabled in if enabled { proxy.scrollTo("latest") } }
            }
            Divider()
            Toggle("Follow", isOn: $follow)
            Text(session.feeding
                 ? "Live feed on: your own tools on this Mac get each line. Pause it from the menu bar."
                 : "Closing clears this preview. Keep it outside shared screens.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(minWidth: 385, minHeight: 340)
    }
}
