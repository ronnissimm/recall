import SwiftUI

/// What one destination outside Notion gets besides the notes' lists (settings:
/// destinations.<name>.include): the summary, the coaching, the full transcript, the key
/// screenshots. pipeline/deliver.py reads the same list (includes()).
struct DestinationContent: Identifiable, Equatable {
    /// The parts, as deliver.INCLUDE names them, in the order the switches show them.
    static let parts = ["summary", "feedback", "transcript", "screens"]
    /// deliver.DEFAULT_INCLUDE and deliver.WEBHOOK_INCLUDE: what a destination without "include" gets.
    static let defaults = ["summary", "feedback", "screens"]
    static let webhookDefaults = ["summary", "feedback"]
    /// deliver.TYPES, and build_prompt.PLACES (names a destination can't have).
    static let types = ["folder", "webhook", "apple-notes"]
    static let places = ["shared", "private", "local", "ask"]

    let id: String        // the destination's name in settings
    let type: String
    let include: [String]
    /// The destination as it was read: a switch is saved only while it is still exactly this.
    let raw: NSDictionary

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.raw.isEqual(b.raw) }

    /// Only the ones deliver.configured() sends to: a name it takes (not a Notion place's or a Notion
    /// database's), the type's own address, and an include it accepts.
    init?(name: String, _ v: [String: Any], notionDatabases: [String: Any] = [:]) {
        guard name.range(of: "^[A-Za-z0-9_-]{1,40}$", options: .regularExpression) != nil,
              !Self.places.contains(name), notionDatabases[name] == nil,
              let type = v["type"] as? String, Self.types.contains(type) else { return nil }
        guard v["when"] == nil || ["every", "ask"].contains(v["when"] as? String ?? "-"),
              v["shared"] == nil || v["shared"] is Bool else { return nil }   // deliver.problem refuses those
        switch type {
        case "folder": guard (v["path"] as? String)?.isEmpty == false else { return nil }
        case "webhook": guard (v["url"] as? String)?.isEmpty == false else { return nil }
        default: break
        }
        id = name
        raw = v as NSDictionary
        self.type = type
        if let list = v["include"] as? [String], list.allSatisfy(Self.parts.contains) {
            include = list
        } else if v["include"] == nil || v["include"] is NSNull {
            include = type == "webhook" ? Self.webhookDefaults : Self.defaults
        } else {
            return nil   // an include the pipeline refuses (cfg.check): leave it to the settings file
        }
    }

    /// The destinations in these settings (Config.peekKeys()), by name.
    static func all(in keys: [String: Any]?) -> [Self] {
        guard let d = keys?["destinations"] as? [String: Any] else { return [] }
        let nd = keys?["notionDatabases"] as? [String: Any] ?? [:]
        return d.compactMap { k, v in (v as? [String: Any]).flatMap { Self(name: k, $0, notionDatabases: nd) } }.sorted { $0.id < $1.id }
    }

    var kind: String {
        switch type {
        case "folder": return "Notes folder"
        case "webhook": return "Webhook"
        default: return "Apple Notes"
        }
    }

    /// Turns one part on or off for this destination, keeping the rest of the settings as they are.
    /// Refused when the destination changed in any way since this copy was read (another type,
    /// address or include): a stale switch must never send more somewhere than the person saw.
    func set(_ part: String, _ on: Bool, in fileURL: URL = Config.fileURL) -> Bool {
        guard Self.parts.contains(part) else { return false }
        let now = Self.parts.filter { $0 == part ? on : include.contains($0) }
        return update("include", now, in: fileURL)
    }

    /// "Ask every time" (destinations.<name>.when "ask") or every call; deliver.py reads it.
    var asks: Bool { raw["when"] as? String == "ask" }
    /// Others can read what goes there (destinations.<name>.shared): personal remarks are checked first.
    var othersRead: Bool { raw["shared"] as? Bool == true }

    /// Changes one key of this destination (include, when, shared), under the same stale check.
    func update(_ key: String, _ value: Any, in fileURL: URL = Config.fileURL) -> Bool {
        guard ["include", "when", "shared"].contains(key) else { return false }
        return Config.withLock(beside: fileURL) { () -> Bool in
            guard let data = try? Data(contentsOf: fileURL),
                  var user = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  var all = user["destinations"] as? [String: Any],
                  var v = all[id] as? [String: Any], (v as NSDictionary).isEqual(raw),
                  Self(name: id, v, notionDatabases: user["notionDatabases"] as? [String: Any] ?? [:]) != nil else { return false }
            v[key] = value
            all[id] = v
            user["destinations"] = all
            guard let out = try? JSONSerialization.data(withJSONObject: user, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                  PrivateFile.write(out, to: fileURL) else { return false }
            Log.write("settings: destinations.\(id).\(key) changed")
            return true
        }
    }
}

/// Settings → After a call: one card per destination outside Notion, with a switch for each part.
struct DestinationContentCard: View {
    @ObservedObject var model: MainModel
    @State private var list: [DestinationContent] = []
    @State private var failed = false

    var body: some View {
        Group {
            if !list.isEmpty {
                Card {
                    Text("Each place you file to").font(.headline)
                    Note("Besides who was there, the topics, action items and follow-ups. A change applies to what is sent from now on, including calls still waiting to be sent; notes already there stay as they are.")
                    ForEach(list) { d in
                        Divider()
                        Text(verbatim: "\(d.id) · \(d.kind)").font(.callout).bold()
                        row("Summary", "summary", d, note: "The written summary of the call.")
                        row("Coaching", "feedback", d, note: "How the call went for you, where it got coaching. Never for personal calls.")
                        row("Full transcript", "transcript", d,
                            note: "Everything said on the call, with names. Anyone who can open this place can read it.")
                        row("Key screenshots", "screens", d,
                            note: "Only when Key screenshots is on under Recording, and your AI can see images.")
                        SettingRow(title: "When", detail: "Ask every time: after each call, a card asks whether to send it here.") {
                            Picker("", selection: Binding(get: { d.asks ? "ask" : "every" }, set: { v in
                                failed = !d.update("when", v)
                                reload()
                            })) {
                                Text("Every call").tag("every")
                                Text("Ask every time").tag("ask")
                            }.labelsHidden().fixedSize()
                        }
                        SettingRow(title: "Others can read it", detail: "A team folder, a shared CRM: personal things you said are checked before a call goes here.") {
                            Toggle("", isOn: Binding(get: { d.othersRead }, set: { v in
                                failed = !d.update("shared", v)
                                reload()
                            })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                        }
                    }
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: model.configStamp) { _, _ in reload() }
        .alert("Couldn’t save this change. The settings may have changed: look again and retry.", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func reload() { list = DestinationContent.all(in: Config.peekKeys()) }

    private func row(_ title: String, _ part: String, _ d: DestinationContent, note: String) -> some View {
        SettingRow(title: title, detail: note) {
            Toggle("", isOn: Binding(get: { d.include.contains(part) }, set: { on in
                failed = !d.set(part, on)
                reload()
            })).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
    }
}
