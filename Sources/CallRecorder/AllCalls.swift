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
    }

    /// Every call, newest first, as Home's rows are (CallItem.load without its limit).
    static func load(root: URL, live: URL?, autoProcess: Bool, filing: (URL) -> Bool) -> [Entry] {
        CallItem.load(root: root, live: live, limit: .max, autoProcess: autoProcess, filing: filing).map(entry)
    }

    static func entry(_ call: CallItem) -> Entry {
        func json(_ n: String) -> [String: Any] { CallMarkers.json(call.id.appendingPathComponent(n)) }
        func rows(_ v: Any?) -> [[String: Any]] { ((v as? [Any]) ?? []).prefix(200).compactMap { $0 as? [String: Any] } }
        func text(_ v: Any?, _ max: Int) -> String {
            String(((v as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(max))
        }
        let notes = json("notes.json"), result = json("result.json"), meta = json("meta.json")
        var e = Entry(call: call)
        e.oneLine = text(result["one_line"], 300)
        var people: [String] = []
        for p in rows(notes["participants"]) + rows(meta["invitees"]) {
            let name = text(p["name"], 100)
            if !name.isEmpty, !people.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { people.append(name) }
        }
        let guest = text(result["guest"], 200)
        if !guest.isEmpty, !people.contains(where: { $0.caseInsensitiveCompare(guest) == .orderedSame }) { people.append(guest) }
        e.people = Array(people.prefix(50))
        e.subjects = rows(notes["subjects"]).map { text($0["title"], 200) }.filter { !$0.isEmpty }.prefix(50).map { $0 }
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
            guard !words.isEmpty else { return true }
            let all = fold(([e.call.title, e.oneLine, e.call.callType.replacingOccurrences(of: "_", with: " ")]
                            + e.people + e.subjects).joined(separator: " \u{2}"))
            return words.allSatisfy { all.contains($0) }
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
    @State private var query = ""
    @State private var type = ""
    @State private var shown = 50

    /// What makes the list read again: Home's newest calls changing (a new call, one filed) or a
    /// type or place change starting or ending (on any call, an older one too).
    private struct Reload: Equatable { let calls: [CallItem]; let refiling: Set<URL>; let elsewhere: Set<URL>; let folder: URL }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("All calls").font(.title2.bold())
                Spacer()
                Button { model.actions.openFolder() } label: { Label("Recordings folder", systemImage: "folder") }
            }
            Note("Every call on this Mac. Search finds words in a call's title, summary, people and subjects.")
            HStack(spacing: 8) {
                TextField("Search titles, people and subjects", text: $query)
                    .textFieldStyle(.roundedBorder)
                Picker("Type", selection: $type) {
                    Text("All types").tag("")
                    ForEach(CallSearch.types(model.typeChoices, entries ?? []), id: \.self) { t in
                        Text(verbatim: t.replacingOccurrences(of: "_", with: " ")).tag(t)
                    }
                    Text("No type").tag(CallSearch.noType)
                }
                .labelsHidden().fixedSize()
            }
            if let entries {
                let found = CallSearch.filter(entries, query: query, type: type)
                if entries.isEmpty {
                    Card { Note("No calls yet. Your next call shows up here.") }
                } else if found.isEmpty {
                    Card { Note("No call matches. Try fewer words, or All types.") }
                } else {
                    Text(found.count == entries.count ? "\(found.count) call\(found.count == 1 ? "" : "s")"
                         : "\(found.count) of \(entries.count) calls")
                        .font(.callout).foregroundStyle(.secondary)
                    VStack(spacing: 0) {
                        let page = Array(found.prefix(shown))
                        ForEach(page) { e in
                            VStack(alignment: .leading, spacing: 0) {
                                CallRow(call: e.call, model: model)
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
        .onChange(of: query) { _, _ in shown = 50 }
        .onChange(of: type) { _, _ in shown = 50 }
        .task(id: Reload(calls: model.calls, refiling: model.refiling, elsewhere: model.refilingElsewhere, folder: model.folder)) {
            // Read off the main thread (a folder with years of calls); the list shown stays until then.
            let root = model.folder
            let live = model.now.liveDir
            let isFiling = model.actions.isFiling
            let auto = Config.peek().autoProcess
            let read = await Task.detached(priority: .utility) {
                CallSearch.load(root: root, live: live, autoProcess: auto, filing: isFiling)
            }.value
            if !Task.isCancelled { entries = read }
        }
    }
}
