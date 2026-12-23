import SwiftUI

/// All calls: every call in the recordings folder, not only Home's newest few, to find one again by
/// its type or by what it was about. Search matches the call's title, its one-line summary, who was
/// on it (the notes' participants and the calendar invitees) and its subjects (notes.json), all read
/// from the call folders on this Mac: nothing is sent anywhere and no index is kept.
enum CallSearch {
    /// The type filter's choice for calls with no type yet.
    static let noType = "\u{1}none"

    struct Entry: Identifiable, Equatable {
        var call: CallItem
        var id: URL { call.id }
        /// One line, the one-line summary (result.json "one_line").
        var oneLine = ""
        var people: [String] = []
        var subjects: [String] = []
        /// Everything search looks in, folded (fold) once when read, not at every keystroke.
        var haystack = ""
    }

    /// Every call, newest first, as Home's rows are (CallItem.load without its limit).
    /// `cancelled`: asked between calls, so a read that is no longer wanted stops early (nil then).
    static func load(root: URL, live: URL?, autoProcess: Bool, filing: (URL) -> Bool,
                     cancelled: () -> Bool = { false }) -> [Entry]? {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted(by: >)
        var out: [Entry] = []
        for n in names {
            if cancelled() { return nil }
            let d = root.appendingPathComponent(n, isDirectory: true)
            if let row = readCall(d, refreshing: false, live: live, autoProcess: autoProcess, filing: filing) {
                out.append(row)
            }
        }
        return out
    }

    /// One row, read again (`refreshing`) or for the first time; nil when it isn't a call to list (any more).
    static func readCall(_ d: URL, refreshing: Bool, live: URL?, autoProcess: Bool,
                         filing: (URL) -> Bool) -> Entry? {
        // A row already shown stays while a rejoin is decided (.short).
        guard CallItem.isCallFolder(d, short: refreshing) else { return nil }
        return entry(CallItem.item(d, live: live, autoProcess: autoProcess, filing: filing))
    }

    private static func entry(_ call: CallItem) -> Entry {
        func json(_ n: String) -> [String: Any] {
            // At most 2 MB, and not through a link (as CallUsage reads usage.jsonl).
            let u = call.id.appendingPathComponent(n)
            guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  v.isRegularFile == true, v.isSymbolicLink != true, (v.fileSize ?? 0) <= 2_000_000 else { return [:] }
            return CallMarkers.json(u)
        }
        func rows(_ v: Any?) -> [[String: Any]] { ((v as? [Any]) ?? []).prefix(200).compactMap { $0 as? [String: Any] } }
        func text(_ v: Any?, _ max: Int) -> String {
            String(((v as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(max))
        }
        let notes = json("notes.json"), result = json("result.json"), meta = json("meta.json")
        var e = Entry(call: call)
        e.oneLine = text(result["one_line"], 300)
        var people: [String] = []
        func add(_ name: String) {
            if !name.isEmpty, !people.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { people.append(name) }
        }
        // The notes' participants, then who meta.json names (the Contacts card, the invitees), then
        // the guest. Someone known only by their email is found by it.
        for p in rows(notes["participants"]) + rows(meta["invitees"]) {
            let name = text(p["name"], 100)
            add(name.isEmpty ? text(p["email"], 100) : name)
        }
        if let c = meta["contact"] as? [String: Any] { add(text(c["name"], 100)) }
        add(text(result["guest"], 200))
        e.people = Array(people.prefix(50))
        e.subjects = rows(notes["subjects"]).map { text($0["title"], 200) }.filter { !$0.isEmpty }.prefix(50).map { $0 }
        e.haystack = fold(([call.title, e.oneLine, call.callType.replacingOccurrences(of: "_", with: " ")]
                           + e.people + e.subjects).joined(separator: " \u{2}"))
        return e
    }

    /// Lower case, no accents, punctuation as spaces: "Café-launch!" and "cafe launch" match.
    static func fold(_ s: String) -> String {
        let f = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return f.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    /// The calls of `type` ("" = every type, noType = none set) where every word of `query` is in
    /// the title, the summary line, a person or a subject. Newest first, as given.
    static func filter(_ entries: [Entry], query: String, type: String) -> [Entry] {
        let words = fold(query).split(separator: " ").map(String.init)
        return entries.filter { e in
            if type == noType { if !e.call.callType.isEmpty { return false } }
            else if !type.isEmpty, e.call.callType.caseInsensitiveCompare(type) != .orderedSame { return false }
            return words.allSatisfy { e.haystack.contains($0) }
        }
    }

    /// Why a call matched, when it isn't plain from its title: "With Dana Levi", "Subject: Pricing".
    static func reason(_ e: Entry, query: String) -> String {
        let words = fold(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return "" }
        let title = fold(e.call.title)
        if words.allSatisfy({ title.contains($0) }) { return "" }
        func hit(_ s: String) -> Bool { let f = fold(s); return words.contains { f.contains($0) } }
        let people = e.people.filter(hit)
        let subjects = e.subjects.filter(hit)
        var parts: [String] = []
        if !people.isEmpty { parts.append("With " + people.prefix(3).joined(separator: ", ")) }
        if !subjects.isEmpty { parts.append((subjects.count == 1 ? "Subject: " : "Subjects: ") + subjects.prefix(3).joined(separator: "; ")) }
        if parts.isEmpty, hit(e.oneLine) { parts.append(e.oneLine) }
        return parts.joined(separator: " · ")
    }

    /// The types the filter offers: the configured ones, then any other a call has (a type since
    /// removed), each once.
    static func types(_ configured: [String], _ entries: [Entry]) -> [String] {
        var out: [String] = []
        for t in configured + entries.map(\.call.callType) where !t.isEmpty {
            if !out.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) { out.append(t) }
        }
        return out
    }
}

struct AllCallsView: View {
    @ObservedObject var model: MainModel
    @State private var entries: [CallSearch.Entry]?
    @State private var types: [String] = []
    @State private var query = ""
    @State private var type = ""
    @State private var shown = 50
    /// Bumped by each full read: a row refresh begun before it doesn't write older rows back.
    @State private var generation = 0
    @State private var refreshing = false
    @State private var asking: AskScope?
    @State private var removing: CallItem?
    @State private var deletions = 0

    /// What makes the whole list read again: a call added or one of Home's newest changing, a type
    /// or place change starting or ending, another recordings folder. Older rows on screen are read
    /// again at each refresh of the window (refreshVisible), so their buttons stay true.
    private struct Reload: Equatable { let calls: [String]; let refiling: Set<URL>; let folder: URL; let deletions: Int }
    /// Home's newest calls by what search reads of them (a call filed gets its title and type),
    /// not by what changes all the time while one is filed (its token count).
    private var newest: [String] { model.calls.map { "\($0.id.path)|\($0.title)|\($0.callType)|\($0.state)" } }

    private var found: [CallSearch.Entry] { CallSearch.filter(entries ?? [], query: query, type: type) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("All calls").font(.title2.bold())
                Spacer()
                Button { model.actions.openFolder() } label: { Label("Recordings folder", systemImage: "folder") }
            }
            Note("Every call on this Mac. Search finds words in a call's title, summary, type, people and subjects.")
            HStack(spacing: 8) {
                TextField("Search titles, people and subjects", text: $query)
                    .textFieldStyle(.roundedBorder)
                Picker("Type", selection: $type) {
                    Text("All types").tag("")
                    ForEach(types, id: \.self) { t in
                        Text(verbatim: t.replacingOccurrences(of: "_", with: " ")).tag(t)
                    }
                    Text("No type").tag(CallSearch.noType)
                }
                .labelsHidden().fixedSize()
            }
            if let entries {
                let found = self.found
                if entries.isEmpty {
                    Card { Note("No calls yet. Your next call shows up here.") }
                } else if found.isEmpty {
                    Card { Note("No call matches. Try fewer words, or All types.") }
                } else {
                    HStack {
                        Text(found.count == entries.count ? "\(found.count) call\(found.count == 1 ? "" : "s")"
                             : "\(found.count) of \(entries.count) calls")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        let ready = AskScope(found)
                        Button { asking = ready } label: {
                            Label(found.count == entries.count ? "Ask about your calls…" : "Ask about these calls…", systemImage: "text.bubble")
                        }
                        .disabled(ready.calls.isEmpty)
                        .help(ready.calls.isEmpty ? "None of these calls has notes to ask about yet."
                              : "Ask a question and get an answer from these calls' notes. Search or pick a type first to ask about fewer.")
                    }
                    VStack(spacing: 0) {
                        let page = Array(found.prefix(shown))
                        ForEach(page) { e in
                            VStack(alignment: .leading, spacing: 0) {
                                CallRow(call: e.call, model: model, removing: $removing)
                                let why = CallSearch.reason(e, query: query)
                                if !why.isEmpty {
                                    Text(verbatim: why).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                                        .padding(.horizontal, 12).padding(.bottom, 8)
                                }
                            }
                            if e.id != page.last?.id { Divider() }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
                    if found.count > shown {
                        Button("Show \(min(50, found.count - shown)) more") { shown += 50 }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .onChange(of: query) { _, _ in shown = 50; watchVisible() }
        .onChange(of: type) { _, _ in shown = 50; watchVisible() }
        .onChange(of: shown) { _, _ in watchVisible() }
        .onReceive(model.refreshed) { refreshVisible() }
        .onDisappear { model.watchedCalls = [] }
        .sheet(item: $asking) { AskSheet(model: model, scope: $0) }
        .sheet(item: $removing) { RemovalSheet(call: $0) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MeetingDeletionCompleted"))) { _ in
            generation += 1
            entries = nil
            deletions += 1
            model.refresh()
        }
        .task(id: Reload(calls: newest, refiling: model.refiling.union(model.refilingElsewhere),
                         folder: model.folder, deletions: deletions)) {
            // Read off the main thread (a folder with years of calls); the list shown stays until
            // then, and a read that is no longer wanted (the folder changed again) stops early.
            let root = model.folder
            let live = model.now.liveDir
            let isFiling = model.actions.isFiling
            let stop = StopFlag()
            let read = await withTaskCancellationHandler {
                await Task.detached(priority: .utility) {
                    CallSearch.load(root: root, live: live, autoProcess: Config.peek().autoProcess,
                                    filing: isFiling, cancelled: { stop.isSet })
                }.value
            } onCancel: { stop.set() }
            guard let read, !Task.isCancelled else { return }
            generation += 1
            entries = read
            types = CallSearch.types(model.typeChoices, read)
            // A type no call has any more (its last call changed): back to All types.
            if !type.isEmpty, type != CallSearch.noType, !types.contains(type) { type = "" }
            watchVisible()
        }
    }

    /// The calls on screen: MainModel tells whether one is being changed from elsewhere (a notice,
    /// the ready card), as it does for Home's.
    private func watchVisible() {
        model.watchedCalls = Set(found.prefix(shown).map(\.id))
    }

    /// Read the rows on screen again (at most `shown`): what happened to an older call since (filed,
    /// its type changed, Team or Private answered, deleted in Finder) shows without reading every call.
    private func refreshVisible() {
        guard entries != nil, !refreshing else { return }
        // The first rows on screen, at most 60: a long page's lower rows are brought up to date by
        // the next full read.
        let ids = found.prefix(min(shown, 60)).map(\.id)
        guard !ids.isEmpty else { return }
        let started = generation
        refreshing = true
        let live = model.now.liveDir
        let isFiling = model.actions.isFiling
        Task {
            let fresh: [URL: CallSearch.Entry?] = await Task.detached(priority: .utility) {
                let auto = Config.peek().autoProcess
                var out: [URL: CallSearch.Entry?] = [:]
                for d in ids {
                    let row = CallSearch.readCall(d, refreshing: true, live: live,
                                                  autoProcess: auto, filing: isFiling)
                    out.updateValue(row, forKey: d) // Keep nil so the stale row is removed.
                }
                return out
            }.value
            refreshing = false
            guard started == generation, var now = self.entries else { return }
            var changed = false
            for (d, e) in fresh {
                guard let i = now.firstIndex(where: { $0.id == d }) else { continue }
                if let e { if now[i] != e { now[i] = e; changed = true } } else { now.remove(at: i); changed = true }
            }
            if changed {
                self.entries = now
                types = CallSearch.types(model.typeChoices, now)
                watchVisible()
            }
        }
    }
}

/// Set once, read from any thread: tells a background read to stop.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func set() { lock.lock(); on = true; lock.unlock() }
}
