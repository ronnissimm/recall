import AppKit
import SwiftUI

/// One integration as pipeline/integrations.py describes it: the one list of what Call Recorder can
/// connect to, whether each is connected on this Mac, and what its Connect button does.
struct Integration: Identifiable, Equatable {
    enum State: String { case on, off, problem, unknown }
    let id: String
    var group: String
    var name: String
    var what: String
    var state: State
    var detail: String
    /// "claude" (Set up with Claude, about this one), "connectors" (claude.ai connector settings) or "".
    var action: String
    var button: String
    /// The id of one of the app's own checks (a Mac permission, say "calendar") that decides the
    /// state when integrations.py can't tell.
    var appCheck = ""
    /// The claude.ai connector this one's state depends on ("Notion"), or "": only the setup check
    /// knows whether that is connected, so until it has run the state isn't shown as connected.
    var connector = ""
    /// Something the app does by itself, on by default (the brief, web lookup, follow-up drafts,
    /// the join card): shown with its state, but not counted as a connection.
    var feature = false

    /// Used when integrations.py doesn't say (its "connector" and "builtin" keys).
    static let connectors = ["notion": "Notion", "google-calendar": "Google Calendar", "brief-notion": "Notion", "brief-email": "Gmail"]
    static let features: Set<String> = ["ai", "brief", "web-lookup", "follow-up", "join-card"]

    /// Ids come from the registry and go on a command line, so only plain ones are taken.
    static func validID(_ s: String) -> Bool {
        s.range(of: "^[a-z][a-z0-9-]{0,39}$", options: .regularExpression) != nil
    }

    /// One line of `integrations.py` output, or nil.
    init?(json line: Data) {
        guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = j["id"] as? String, Self.validID(id),
              let name = j["name"] as? String else { return nil }
        self.id = id
        self.name = String(name.prefix(60))
        group = String(((j["group"] as? String) ?? "").prefix(60))
        what = String(((j["what"] as? String) ?? "").prefix(240))
        state = State(rawValue: (j["state"] as? String) ?? "") ?? .unknown
        detail = String(((j["detail"] as? String) ?? "").prefix(200))
        let a = (j["action"] as? String) ?? ""
        action = ["claude", "connectors"].contains(a) ? a : ""
        button = action.isEmpty ? "" : String(((j["button"] as? String) ?? "Connect…").prefix(30))
        appCheck = String(((j["app_check"] as? String) ?? "").prefix(40))
        connector = String(((j["connector"] as? String) ?? Self.connectors[id] ?? "").prefix(40))
        feature = (j["builtin"] as? Bool) ?? (j["feature"] as? Bool) ?? Self.features.contains(id)
    }

    /// Before the setup check has looked at the claude.ai connectors (`checked` false), one that
    /// depends on a connector isn't shown as connected: "not checked yet", grey, not green.
    func unverified(checked: Bool) -> Integration {
        guard state == .on, !connector.isEmpty, !checked else { return self }
        var i = self
        i.state = .unknown
        i.detail = String(("not checked yet: " + detail).prefix(200))
        return i
    }

    /// For "2 of 9 connected": the real connections, without the app's own features.
    static func connected(_ items: [Integration]) -> (on: Int, of: Int) {
        let real = items.filter { !$0.feature }
        return (real.filter { $0.state == .on }.count, real.count)
    }

    /// With the app's own check filled in, when integrations.py said "unknown".
    func resolved(_ checks: [MainModel.Check]) -> Integration {
        guard state == .unknown, !appCheck.isEmpty, let c = checks.first(where: { $0.id == appCheck }) else { return self }
        var i = self
        if let ok = c.ok { i.state = ok ? .on : .problem }
        if !c.detail.isEmpty { i.detail = String(c.detail.prefix(200)) }
        if i.state == .on && i.action == "claude" { i.button = "Change…" }
        return i
    }

    static func parse(_ out: Data) -> [Integration] {
        out.split(separator: 0x0A).compactMap { Integration(json: Data($0)) }
    }
}

/// The read-only tools found in the owner's other connectors (pipeline/discover_tools.py found):
/// the free ones are turned on for the brief by themselves, each server with its switch here; the
/// ones that may cost money wait for a "Use" here.
struct FoundTools: Equatable {
    struct Server: Identifiable, Equatable {
        let server: String   // the server's name, as discover_tools.py takes it back
        var name: String
        /// Its tools that may cost money (a server can have a free row and a paid row).
        var paid: Bool
        var on: Bool
        var tools: [String]  // plain labels ("get person context")
        var id: String { server + (paid ? "#paid" : "") }
    }
    var using: [Server] = []
    var ask: [Server] = []

    /// Names come from the owner's connectors and go on a command line: only plain ones are taken.
    static func validServer(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil
    }

    static func parse(_ out: Data) -> FoundTools {
        guard let j = try? JSONSerialization.jsonObject(with: out) as? [String: Any] else { return FoundTools() }
        func servers(_ k: String) -> [Server] {
            ((j[k] as? [[String: Any]]) ?? []).prefix(30).compactMap { s in
                guard let id = s["server"] as? String, validServer(id) else { return nil }
                let tools = ((s["tools"] as? [[String: Any]]) ?? []).prefix(12).compactMap { ($0["label"] as? String).map { String($0.prefix(60)) } }
                return Server(server: id, name: String(((s["name"] as? String) ?? id).prefix(40)), paid: (s["paid"] as? Bool) ?? false,
                              on: (s["on"] as? Bool) ?? false, tools: tools)
            }
        }
        return FoundTools(using: servers("using"), ask: servers("ask"))
    }
}

/// The connections' list (Settings): read from integrations.py off the main thread (it is quick and
/// offline), every so often while the window is open and right after the setup check.
@MainActor
final class IntegrationsModel: ObservableObject {
    @Published var items: [Integration] = []
    @Published var loaded = false
    /// The setup check has looked at the claude.ai connectors within the last week
    /// (setup/connectors.json, which doctor.py writes and integrations.py reads).
    @Published var connectorsChecked = false
    /// What discover_tools.py found in the owner's other connectors, and a line after a switch failed.
    @Published var found = FoundTools()
    @Published var foundNote = ""
    @Published var switching = false
    private var running = false
    private var again = false
    private var last: Date?

    struct Bunch: Identifiable { let id: String; let items: [Integration] }

    /// The list with the app's own checks filled in (see Integration.resolved).
    func current(_ checks: [MainModel.Check]) -> [Integration] {
        items.map { $0.resolved(checks).unverified(checked: connectorsChecked) }
    }

    /// Whether the connectors' state is known: the file is there, readable and under a week old.
    nonisolated static func connectorsKnown(_ data: Data?, now: Date = Date(), provider: String? = nil) -> Bool {
        guard let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let at = (j["checked"] as? NSNumber)?.doubleValue, j["servers"] is [String: Any],
              // Checked for the AI in use (integrations.py drops another AI's file).
              (j["provider"] as? String ?? "claude") == (provider ?? AI.provider.rawValue) else { return false }
        return now.timeIntervalSince1970 - at <= 7 * 86400
    }

    static func groups(_ items: [Integration]) -> [Bunch] {
        var order: [String] = []
        var by: [String: [Integration]] = [:]
        for i in items {
            if by[i.group] == nil { order.append(i.group) }
            by[i.group, default: []].append(i)
        }
        return order.map { Bunch(id: $0, items: by[$0] ?? []) }
    }

    /// `force`: now (after the check, or a Connect). Otherwise at most every 20 seconds.
    func refresh(force: Bool = false) {
        // A forced read asked for while one runs (a switch just changed something): read again after it.
        guard !running else { if force { again = true }; return }
        if !force, let last, Date().timeIntervalSince(last) < 20 { return }
        last = Date()
        let support = Config.supportDir
        guard FileManager.default.isExecutableFile(atPath: Pipeline.python) else { loaded = true; return }
        running = true
        DispatchQueue.global(qos: .utility).async {
            guard let r = Pipeline.run(script: "integrations.py", timeout: 60) else {
                DispatchQueue.main.async { self.running = false; self.loaded = true; self.again = false }
                return
            }
            let ok = r.ok
            let list = ok ? Integration.parse(r.out) : []
            let tools = Pipeline.run(script: "discover_tools.py", args: ["found"], timeout: 60)
            let found = tools?.ok == true ? tools.map { FoundTools.parse($0.out) } : nil
            let known = Self.connectorsKnown(try? Data(contentsOf: support.appendingPathComponent("setup/connectors.json")))
            DispatchQueue.main.async {
                self.running = false
                self.loaded = true
                if known != self.connectorsChecked { self.connectorsChecked = known }
                if ok, list != self.items { self.items = list }
                if let found, found != self.found { self.found = found }
                if self.again { self.again = false; self.refresh(force: true) }
            }
        }
    }

    /// The owner's switch for one server's found tools: `discover_tools.py set <server> on|off`, or
    /// use|decline for its tools that may cost money.
    func setFound(_ s: FoundTools.Server, _ on: Bool) {
        let server = s.server
        let verb = s.paid ? (on ? "use" : "decline") : (on ? "on" : "off")
        guard !switching, FoundTools.validServer(server) else { return }
        switching = true
        foundNote = ""
        // Shown at once; the list read after the change says how it really ended.
        if let i = found.using.firstIndex(where: { $0.id == s.id }) { found.using[i].on = on }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Pipeline.run(script: "discover_tools.py", args: ["set", server, verb], timeout: 60, mergeErrors: true)
            let ok = r?.ok == true
            let why = r.map { $0.text.split(separator: "\n").last.map { String($0.prefix(200)) } ?? "" } ?? "reinstall with scripts/install.sh"
            DispatchQueue.main.async {
                self.switching = false
                if ok { Log.write("brief: tools from \(server): \(verb)") }
                else { self.foundNote = "Couldn't change it: " + why.replacingOccurrences(of: "not saved: ", with: "") }
                self.refresh(force: true)
            }
        }
    }
}

/// Under "Other sources": the tools found in the owner's other connectors. On by themselves (read
/// only, shown only on the owner's screen); a switch per connector; paid ones wait for "Use".
struct FoundToolsView: View {
    @ObservedObject var list: IntegrationsModel

    var body: some View {
        let f = list.found
        if !f.using.isEmpty || !f.ask.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !f.using.isEmpty {
                    Text("From your connected tools, for the brief (read only, only you see it)").font(.caption.bold()).foregroundStyle(.secondary)
                    ForEach(f.using) { s in row(s) {
                        Toggle("", isOn: Binding(get: { s.on }, set: { list.setFound(s, $0) }))
                            .toggleStyle(.switch).labelsHidden().controlSize(.small).disabled(list.switching)
                    } }
                }
                if !f.ask.isEmpty {
                    Text("These may cost money (credits) each time: use them?").font(.caption.bold()).foregroundStyle(.orange)
                    ForEach(f.ask) { s in row(s) {
                        Button("Use") { list.setFound(s, true) }.controlSize(.small).disabled(list.switching)
                        Button("No thanks") { list.setFound(s, false) }.buttonStyle(.link).controlSize(.small).disabled(list.switching)
                    } }
                }
                if !list.foundNote.isEmpty { Text(list.foundNote).font(.caption).foregroundStyle(.orange) }
            }
            .padding(.leading, 24)
        }
    }

    private func row<C: View>(_ s: FoundTools.Server, @ViewBuilder _ control: () -> C) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                // The owner's connector and tool names: shown as written, never read as Markdown.
                Text(verbatim: s.name + (s.paid ? " (may cost money)" : "")).font(.callout)
                Text(verbatim: s.tools.joined(separator: ", ")).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
            }
            Spacer(minLength: 6)
            control()
        }
    }
}

/// One part of Settings' connections (SettingsSection): what is connected and what isn't, grouped,
/// each with its switch or Connect button; and a way to connect anything else.
struct ConnectionsCard: View {
    @ObservedObject var model: MainModel
    @ObservedObject var list: IntegrationsModel
    let section: SettingsSection
    let title: String
    let note: String

    var body: some View {
        let localBefore = section == .before && !ExternalAccess.approved()
        let items = list.current(model.checks).filter {
            SettingsSection.of($0) == section && (!localBefore || $0.id == "join-card")
        }
        Card {
            HStack {
                Text(title).font(.headline)
                Spacer()
                // Connectors connected on claude.ai show up after the check has looked again.
                if section != .ai {
                    Button("Check again") { model.runCheck() }.controlSize(.small).disabled(model.checking || model.saving)
                }
            }
            if localBefore {
                Note(ExternalAccess.localModelConfigured()
                     ? "Call notes and live explanations use \(AI.name) on this Mac. External guest research is paused."
                     : "External guest research is paused. You can still use the join card.")
            } else if !note.isEmpty { Note(note) }
            if items.isEmpty {
                Text(list.loaded ? (list.items.isEmpty ? "Couldn't read the list: reinstall with scripts/install.sh" : "Nothing here yet.") : "Reading…")
                    .font(.callout).foregroundStyle(.secondary)
            }
            let groups = IntegrationsModel.groups(items)
            ForEach(groups) { g in
                // A group's heading only when the card has more than one.
                if groups.count > 1 { Text(g.id).font(.subheadline.bold()).foregroundStyle(.secondary).padding(.top, 4) }
                ForEach(g.items) { i in IntegrationRow(model: model, list: list, item: i) }
            }
            if section != .ai && ExternalAccess.approved() {
                Divider()
                Button("Connect something else…") { model.actions.setUpFor("other") }
                    .help("Tell \(AI.name) which tool: it says whether Call Recorder can use it, and sets it up.")
            }
        }
    }
}

struct IntegrationRow: View {
    @ObservedObject var model: MainModel
    @ObservedObject var list: IntegrationsModel
    let item: Integration

    private var color: Color {
        switch item.state {
        case .on: return .green
        case .problem: return .red
        case .off, .unknown: return .secondary
        }
    }
    private var symbol: String {
        switch item.state {
        case .on: return "checkmark.circle.fill"
        case .problem: return "exclamationmark.circle.fill"
        case .off: return "circle"
        case .unknown: return "circle.dotted"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(Text(item.name).bold())  \(Text(item.detail).foregroundStyle(item.state == .problem ? Color.red : Color.secondary))")
                Text(item.what).font(.caption).foregroundStyle(.tertiary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            control
        }
        // The Join card's calendars, under its switch.
        if item.id == "join-card" && model.joinPopup && model.joinPopupSeconds > 0 {
            DisclosureGroup(model.calendarLinks.isEmpty ? "Calendar links" : "Calendar links (\(model.calendarLinks.count))") {
                CalendarLinksView(model: model).padding(.top, 4)
                // The conversation checks the Mac's Calendar and walks through adding a calendar's link.
                if ExternalAccess.approved() {
                    Button("Set up with \(AI.name)…") { run() }.controlSize(.small)
                }
            }
            .font(.callout).padding(.leading, 24)
        }
        if let note = model.switchNote[item.id], !note.isEmpty {
            Text(note).font(.caption).foregroundStyle(.orange).padding(.leading, 24)
                .fixedSize(horizontal: false, vertical: true)
        }
        if item.id == "brief-more" { FoundToolsView(list: list) }
        if item.id == "follow-up" && model.followUpOpenIn != "off" {
            DisclosureGroup("Your email style") { EmailStyleView(model: model).padding(.top, 4) }
                .font(.callout).padding(.leading, 24)
        }
        if item.id == "follow-up" && !model.followUpNote.isEmpty {
            Text(model.followUpNote).font(.caption).foregroundStyle(.orange).padding(.leading, 24)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func toggle(_ get: @escaping () -> Bool, _ set: @escaping (Bool) -> Void) -> some View {
        Toggle("", isOn: Binding(get: get, set: set)).toggleStyle(.switch).labelsHidden().controlSize(.small)
    }

    /// The recorder's own features are switched here, in their one place; the rest have a button.
    @ViewBuilder private var control: some View {
        switch item.id {
        case "join-card": toggle({ model.joinPopup && model.joinPopupSeconds > 0 }, { model.setJoinPopup($0) })
        case "brief": toggle({ model.brief && model.briefSeconds > 0 }, { model.setBrief($0) })
        case "web-lookup": toggle({ model.webLookup }, { model.setWebLookup($0) })
        case "brief-no-link": toggle({ model.briefNoLink && model.brief && model.briefSeconds > 0 }, { model.setBriefNoLink($0) })
            .disabled(!(model.brief && model.briefSeconds > 0))
        // Claude in Chrome reads the profile, and only Claude Code has it: with Codex the switch is off and fixed.
        case "brief-linkedin": toggle({ model.briefLinkedIn && !AI.isOpenAI }, { model.setBriefLinkedIn($0) }).disabled(AI.isOpenAI)
        case "follow-up":
            Picker("", selection: Binding(get: { model.followUpOpenIn }, set: { model.setFollowUp($0) })) {
                ForEach(Self.followUpPlaces, id: \.0) { Text($0.1).tag($0.0) }
            }
            .labelsHidden().fixedSize().controlSize(.small).disabled(model.saving)
            .help("Where the draft opens when you click Open follow-up. Automatic uses your email app, or WhatsApp for a contact with only a phone number.")
            // The conversation also picks the account to send from (followUpAccount).
            Button("Set up…") { run() }.controlSize(.small)
        default:
            if !item.button.isEmpty {
                Button(item.button) { run() }.controlSize(.small)
            }
        }
    }

    /// Where follow-up email drafts open (followUpOpenIn). Set up with Claude picks it for you.
    static let followUpPlaces: [(String, String)] = [
        ("auto", "Automatic"), ("mail", "Apple Mail"), ("outlook", "Outlook app"), ("default", "Default email app"),
        ("gmail", "Gmail (browser)"), ("outlookWeb", "Outlook on the web"), ("copy", "Copy to clipboard"), ("off", "Off"),
    ]

    private func run() {
        guard ExternalAccess.approved() else { return }
        switch item.action {
        case "claude": model.actions.setUpFor(item.id)
        case "connectors":
            // Codex has no connector page: its Connect conversation adds the server (integrations.py
            // sends "claude" then; this is for a list read before the owner switched).
            if AI.isOpenAI { model.actions.setUpFor(item.id) } else { NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/connectors")!) }
        default: break
        }
    }
}

/// Home: one line, only when a connection is broken, linking to where it is fixed in Settings.
struct ConnectedLine: View {
    @ObservedObject var model: MainModel
    @ObservedObject var list: IntegrationsModel

    var body: some View {
        let bad = list.current(model.checks).filter { $0.state == .problem }
        if !bad.isEmpty {
            Button { model.openSettings(SettingsSection.of(bad[0])) } label: {
                Label("Not working: " + bad.map(\.name).joined(separator: ", ") + ". Fix in Settings", systemImage: "exclamationmark.triangle.fill")
                    .lineLimit(2)
            }
            .buttonStyle(.link)
            .foregroundStyle(Color.orange)
        }
    }
}
