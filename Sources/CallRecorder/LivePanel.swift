import SwiftUI

extension AppController {
    @objc func openLivePanel() {
        guard !busy, case .recording(_, let recorder, _, _) = state else { return }
        livePanel.show(mic: recorder.liveMic, system: recorder.liveSystem)
    }
}

final class LivePanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var session: LiveSession?

    func show(mic: AudioRing, system: AudioRing) {
        if let panel { panel.makeKeyAndOrderFront(nil); return }
        let session = LiveSession(mic: mic, system: system)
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
        session.start(mode: "rules")
    }

    func close() { panel?.close() }

    func windowWillClose(_ notification: Notification) {
        session?.stop()
        session = nil
        panel = nil
    }
}

final class LiveSession: ObservableObject {
    struct Turn: Identifiable {
        let id: Int
        let start: Double
        let track: String
        let text: String
        var action: String?
        var time: String { String(format: "%02d:%02d", Int(start) / 60, Int(start) % 60) }
    }

    private struct Event: Decodable {
        let kind: String
        let id: Int?
        let track, text, action: String?
        let start: Double?
    }

    let mic, system: AudioRing
    private let feed = LiveFeed()
    @Published private(set) var turns: [Turn] = []
    @Published private(set) var status = ""
    @Published private(set) var missed = 0
    @Published private(set) var gaps = 0
    @Published private(set) var mode = "rules"
    @Published private(set) var stopped = false

    init(mic: AudioRing, system: AudioRing) {
        self.mic = mic
        self.system = system
    }

    func start(mode: String) {
        stop()
        self.mode = mode
        status = "Starting local transcription"
        stopped = false
        feed.start(mic: mic, system: system, mode: mode, onLine: { [weak self] in self?.receive($0) },
                   onExit: { [weak self] in self?.failed() })
    }

    func stop() {
        feed.stop()
        turns.removeAll()
        missed = 0
        gaps = 0
        stopped = true
    }

    private func failed() {
        feed.stop()
        stopped = true
        status = "Transcription stopped. Check the installed Whisper model."
    }

    func receive(_ data: Data) {
        guard !stopped, let event = try? JSONDecoder().decode(Event.self, from: data) else { return }
        switch event.kind {
        case "ready": status = "Listening on this Mac"
        case "gap": gaps += 1
        case "missed": missed += 1
        case "error": failed()
        case "unavailable": status = "Transcribing only. Assessment unavailable."
        case "turn":
            guard let id = event.id, let start = event.start, start >= 0, start < Double(Int.max),
                  let track = event.track, ["mic", "system"].contains(track),
                  let text = event.text, !text.isEmpty, !turns.contains(where: { $0.id == id }) else { return }
            let index = turns.lastIndex(where: { $0.start <= start }).map { $0 + 1 } ?? 0
            turns.insert(Turn(id: id, start: start, track: track, text: text), at: index)
        case "decision":
            guard let id = event.id, let index = turns.lastIndex(where: { $0.id == id }) else { return }
            turns[index].action = event.action
        default: break
        }
    }
}

private struct LiveTranscriptView: View {
    @ObservedObject var session: LiveSession
    @State private var showMarks = false
    @State private var follow = true
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle().fill(session.stopped ? Color.orange : Color.teal).frame(width: 8, height: 8)
                Text(session.status).font(.callout.weight(.medium))
                Spacer()
                if session.stopped { Button("Retry") { session.start(mode: session.mode) } }
            }
            if session.gaps + session.missed > 0 {
                Text("Audio gaps: \(session.gaps) · Skipped assessments: \(session.missed)")
                    .font(.caption).foregroundStyle(.orange)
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
                                    Spacer()
                                    if showMarks, let action = turn.action, action != "ignore" {
                                        Text(action.capitalized).foregroundStyle(.secondary)
                                    }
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
            HStack {
                Toggle("Follow", isOn: $follow)
                Toggle("Show labels", isOn: $showMarks)
                Spacer()
                Button(session.mode == "clef" ? "Stop Clef" : "Use Clef…") {
                    if session.mode == "clef" { session.start(mode: "rules") } else { confirm = true }
                }
            }
            Text(session.mode == "clef" ? "Clef via local LM Studio. Stopping clears the panel." :
                    "Local rules. Closing clears this preview. Keep it outside shared screens.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(minWidth: 385, minHeight: 340)
        .alert("Use Clef for this call?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Clear and start Clef") { session.start(mode: "clef") }
        } message: {
            Text("This clears the preview and sends new transcript excerpts to cloudflare_clef-flash on this Mac’s LM Studio server. The server may log requests. Only this call uses Clef.")
        }
    }
}
