import SwiftUI

/// The calls a question is about: the ones listed when Ask was pressed (the page's search and type
/// filter) that have notes and aren't personal. pipeline/ask.py checks each again before it reads it.
struct AskScope: Identifiable {
    struct Call: Equatable { let dir: URL; let title: String; let started: Date? }
    let id = UUID()
    let calls: [Call]

    init(_ entries: [CallSearch.Entry]) {
        calls = entries.filter { e in
            let type = e.call.callType.lowercased()
            return [.filed, .duplicate, .kept].contains(e.call.state) && type != "personal" && type != "empty"
        }.map { Call(dir: $0.id, title: $0.call.title, started: $0.call.started) }
    }
}

/// A conversation about those calls (pipeline/ask.py). Kept in memory only: closing the sheet ends it.
@MainActor
final class AskModel: ObservableObject {
    struct Source: Equatable, Identifiable { let n: Int; let call: AskScope.Call; var id: Int { n } }
    struct Turn: Identifiable {
        let id = UUID()
        let question: String
        let answer: String
        let sources: [Source]
        /// "Read 6 of 23 calls · 31k tokens".
        let footnote: String
    }

    @Published private(set) var turns: [Turn] = []
    @Published private(set) var asking = ""
    @Published private(set) var error = ""
    @Published var draft = ""
    var busy: Bool { !asking.isEmpty }
    private var run: Run?

    /// The helper going now: Stop reaches it even before the app hears it started, and its late
    /// answer is dropped.
    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var stopped = false
        func started(_ p: Process) {
            lock.lock(); process = p; let stop = stopped; lock.unlock()
            if stop { p.terminate() }
        }
        func stop() {
            lock.lock(); stopped = true; let p = process; lock.unlock()
            if let p, p.isRunning { p.terminate() }
        }
    }

    /// What ask.py reads on stdin.
    static func input(_ question: String, _ calls: [AskScope.Call], _ turns: [Turn]) -> Data? {
        try? JSONSerialization.data(withJSONObject: [
            "question": question, "calls": calls.map { $0.dir.lastPathComponent },
            "history": turns.suffix(6).map { ["question": $0.question, "answer": $0.answer] }] as [String: Any])
    }

    /// ask.py's answer as a turn, or why there is none.
    static func turn(_ question: String, _ out: Data?, _ calls: [AskScope.Call]) -> Result<Turn, AskError> {
        guard let out, let j = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
              let answer = j["answer"] as? String, !answer.isEmpty else {
            return .failure(AskError(text: "No answer this time. Try again."))
        }
        guard j["ok"] as? Bool == true else { return .failure(AskError(text: answer)) }
        let sources = ((j["sources"] as? [[String: Any]]) ?? []).compactMap { s -> Source? in
            guard let n = s["n"] as? Int, let name = s["call"] as? String,
                  let call = calls.first(where: { $0.dir.lastPathComponent == name }) else { return nil }
            return Source(n: n, call: call)
        }
        let listed = j["listed"] as? Int ?? 0, read = j["read"] as? Int ?? 0, of = j["of"] as? Int ?? 0, tokens = j["tokens"] as? Int ?? 0
        return .success(Turn(question: question, answer: answer, sources: sources,
                             footnote: "Read the notes of \(read) of \(of) call\(of == 1 ? "" : "s")"
                                 + (listed > 0 && listed < of ? ", chosen from the \(listed) closest to your question" : "")
                                 + (tokens > 0 ? " · \(CallUsage.short(tokens)) tokens" : "")))
    }

    struct AskError: Error { let text: String }

    func ask(_ calls: [AskScope.Call]) {
        let question = String(draft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        guard !question.isEmpty, !busy, let input = Self.input(question, calls, turns) else { return }
        asking = question
        error = ""
        draft = ""
        let run = Run()
        self.run = run
        Log.write("ask: a question about \(calls.count) call(s)")
        let claude = AI.runPath()   // the one the sheet named (AI.reader)
        DispatchQueue.global(qos: .userInitiated).async {
            signal(SIGPIPE, SIG_IGN)   // a helper gone before it read: the write fails instead of ending the app
            let pipe = Pipe()
            // Longer than both of ask.py's runs together (a local model gets 10 minutes for each).
            let r = Pipeline.run(script: "ask.py", args: [claude], timeout: 1260, stdin: pipe.fileHandleForReading) { p in
                run.started(p)
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.write(contentsOf: input)
                try? pipe.fileHandleForWriting.close()
            }
            DispatchQueue.main.async {
                guard self.run === run else { return }   // stopped meanwhile
                self.run = nil
                self.asking = ""
                // Its steps: counts and how each run ended, never what was asked or answered.
                for l in (r?.errText ?? "").split(separator: "\n") where l.contains(" ask[") { Log.write("ask: \(l.prefix(200))") }
                switch Self.turn(question, r?.ok == true ? r?.out : nil, calls) {
                case .success(let t): self.turns.append(t)
                case .failure(let e):
                    self.error = e.text
                    if self.draft.isEmpty { self.draft = question }
                    Log.warn("ask: no answer" + (r.map { ": exit \($0.status.map(String.init) ?? "stopped")" } ?? ""))
                }
            }
        }
    }

    func stop() {
        guard let run else { return }
        run.stop()
        self.run = nil
        if draft.isEmpty { draft = asking }
        asking = ""
    }
}

/// Ask about these calls (All calls): a question in plain words, the answer with the calls it came
/// from, and follow-up questions.
struct AskSheet: View {
    @ObservedObject var model: MainModel
    let scope: AskScope
    @StateObject private var chat = AskModel()
    @Environment(\.dismiss) private var dismiss
    /// Who reads the notes, as shown here. Changed while this is open: Ask waits for a new look.
    @State private var reader = AI.reader
    @FocusState private var typing: Bool

    private static let day: DateFormatter = { let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none; return f }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Ask about \(scope.calls.count) call\(scope.calls.count == 1 ? "" : "s")").font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Note("Answers come from these calls' notes, which go to \(reader) with your question. No recordings or transcripts are sent, and personal calls are never included. Closing this clears the conversation.")
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if chat.turns.isEmpty, !chat.busy {
                            Note("For example: What did I promise and not do yet? · Who asked about pricing, and what did they say? · Draft my tasks from this week's calls.")
                        }
                        ForEach(chat.turns) { turn($0) }
                        if chat.busy {
                            Text(verbatim: chat.asking).bold()
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Reading your notes… This can take a minute or two.").foregroundStyle(.secondary)
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
                }
                .onChange(of: chat.asking) { _, asked in if !asked.isEmpty { scroll.scrollTo("end") } }
                .onChange(of: chat.turns.count) { _, _ in if let last = chat.turns.last { scroll.scrollTo(last.id, anchor: .top) } }
            }
            if !chat.error.isEmpty {
                Text(verbatim: chat.error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .bottom) {
                TextField(chat.turns.isEmpty ? "Your question" : "Ask a follow-up", text: $chat.draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...5).focused($typing)
                    .onSubmit(send)
                if chat.busy {
                    Button("Stop") { chat.stop() }
                } else {
                    Button("Ask", action: send)   // Return asks too (onSubmit)
                        .disabled(chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 640, height: 560)
        .onAppear { typing = true }
        .onDisappear { chat.stop() }
    }

    private func send() {
        guard reader == AI.reader else { reader = AI.reader; return }
        chat.ask(scope.calls)
    }

    private func turn(_ t: AskModel.Turn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: t.question).bold()
            // Model text from what guests said: shown as written, never read as Markdown (no links).
            Text(verbatim: t.answer).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            ForEach(t.sources) { s in
                Button { model.actions.openReview(s.call.dir) } label: {
                    Text(verbatim: "[\(s.n)] \(s.call.title)" + (s.call.started.map { " · \(Self.day.string(from: $0))" } ?? ""))
                        .lineLimit(1).truncationMode(.tail)
                }
                .buttonStyle(.link).help("Open this call's review page")
            }
            Text(verbatim: t.footnote).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(t.id)
    }
}
