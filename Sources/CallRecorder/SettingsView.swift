import AppKit
import SwiftUI

/// The keys of one shortcut as keycaps.
struct Keycaps: View {
    let shortcut: Shortcut?
    var body: some View {
        HStack(spacing: 4) {
            if let sc = shortcut {
                let mods: [(Shortcut.Mods, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                ForEach(mods.filter { sc.mods.contains($0.0) }.map(\.1) + [sc.key], id: \.self) { k in
                    Text(k).font(.system(size: 16, weight: .bold, design: .monospaced))
                        .frame(minWidth: 22).padding(.horizontal, 6).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor)))
                }
            } else {
                Text("off").foregroundStyle(.tertiary)
            }
        }
    }
}

struct CheckRow: View {
    @ObservedObject var model: MainModel
    let check: MainModel.Check
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: check.ok == true ? "checkmark.circle.fill" : check.ok == false ? "xmark.circle.fill" : "circle.dotted")
                    .foregroundStyle(check.ok == true ? Color.green : check.ok == false ? Color.red : Color.secondary)
                Text("\(Text(check.title).bold())  \(Text(check.detail).foregroundStyle(.secondary))")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if check.suggest.isEmpty, check.ok != true || check.fix == "alerts", let f = model.fixAction(check.fix, check: check.id) {
                    Button(f.title) { f.run() }.controlSize(.small)
                }
            }
            if !check.suggest.isEmpty {
                // Claude's suggestions for where calls go: one click saves it and checks again.
                ForEach(check.suggest, id: \.self) { s in
                    // A database's title (from Notion): shown as written, never read as Markdown.
                    Button { model.use(s) } label: { Text(verbatim: "Use “\(s.title)”") }
                        .controlSize(.small).help(s.url).padding(.leading, 24)
                        .disabled(model.saving || model.checking)
                }
                Button("Something else: Set up with \(AI.name)…") { model.actions.setUp() }.controlSize(.small).padding(.leading, 24)
            }
        }
    }
}

/// Where one call type goes: the places that are set up, or its several places as text.
struct PlacePicker: View {
    @ObservedObject var model: MainModel
    let info: CallTypesInfo
    let row: CallTypesInfo.Row
    var withDefault = true

    var body: some View {
        if row.several {
            Text(row.choiceLabel).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        } else {
            Picker("", selection: Binding<String>(get: { row.choice }, set: { place in
                if place != row.choice {
                    model.changeCallTypes(row.name.isEmpty ? ["set-default", place] : ["set-place", row.name, place])
                }
            })) {
                ForEach(info.picks(for: row, withDefault: withDefault), id: \.value) { o in
                    Text(o.label).tag(o.value)
                }
            }
            .labelsHidden().fixedSize().disabled(model.saving)
        }
    }
}

/// Which AI writes the notes. Whichever one is installed is used; when both Claude Code and Codex
/// are, the owner is asked (once, here in the first run and on the Settings page) and can switch later.
struct AIChoiceCard: View {
    @ObservedObject var model: MainModel

    /// Only when there is something to do or choose: no AI, both (switch), or the chosen one gone.
    /// One AI that is installed and in use is just a line in Connections.
    static var worthShowing: Bool {
        let claude = AI.claudeInstalled, codex = AI.codexInstalled
        if claude && codex { return true }
        if !claude && !codex { return true }
        return (codex ? AI.Provider.openai : .claude) != AI.provider
    }
    @State private var tick = 0   // redrawn after a choice (the choice lives in the settings file)

    var body: some View {
        let claude = AI.claudeInstalled, codex = AI.codexInstalled
        let current = AI.provider
        let missing = (current == .claude && !claude) || (current == .openai && !codex)
        Card(tint: AI.choiceNeeded || missing ? .orange : nil) {
            if !claude && !codex {
                Text("Install an AI to write your notes").font(.headline)
                Text("Call Recorder uses Claude Code (Anthropic) or Codex (OpenAI) on this Mac. Install one and sign in, then click Check again: Claude Code from claude.com/claude-code, or Codex with `npm install -g @openai/codex` (or `brew install codex`) and `codex login`.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if claude && codex {
                Text(AI.choiceNeeded ? "Which AI should write your notes?" : "Your AI").font(.headline)
                Text(AI.choiceNeeded
                     ? "This Mac has both Claude Code and Codex. Pick the one you use: it writes the notes, coaching, briefs and follow-ups, with the same privacy limits either way. You can switch here any time."
                     : "\(AI.label(current)) writes your notes, coaching, briefs and follow-ups. Codex and Claude Code are both installed: switch any time.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    ForEach([AI.Provider.claude, .openai], id: \.rawValue) { p in
                        if AI.choiceNeeded || p != current {
                            Button(AI.choiceNeeded ? AI.label(p) : "Switch to \(AI.label(p))") { model.actions.chooseAI(p); tick += 1 }
                                .buttonStyle(.bordered)
                        } else {
                            Label(AI.label(p), systemImage: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                        }
                    }
                }
            } else if (codex ? AI.Provider.openai : .claude) != current {
                // The chosen one is gone (uninstalled) and only the other is here.
                let other: AI.Provider = codex ? .openai : .claude
                Text("\(AI.label(current)) isn't installed").font(.headline)
                Text("Your notes are set to be written by \(AI.label(current)), which isn't on this Mac now. \(AI.label(other)) is: switch to it, or install \(AI.label(current)) again.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Switch to \(AI.label(other))") { model.actions.chooseAI(other); tick += 1 }
                    .buttonStyle(.borderedProminent)
            } else {
                Text("Your AI: \(AI.label(current))").font(.headline)
                Group {
                    if codex {
                        Text("Codex (OpenAI) is the AI installed on this Mac, so it writes your notes, coaching, briefs and follow-ups. Sign in with `codex login` if you haven't.")
                    } else {
                        Text("Claude Code (Anthropic) is the AI installed on this Mac, so it writes your notes, coaching, briefs and follow-ups. If you use OpenAI instead, install Codex and it can be picked here.")
                    }
                }
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .id(tick)
    }
}

/// A model running on this Mac (Ollama, LM Studio or another local server) instead of OpenAI's,
/// through Codex: `localModel`, `localServer`, `localVision` in the settings file.
struct LocalModelCard: View {
    @ObservedObject var model: MainModel
    /// The limits, shown before anyone turns it on (the same list as docs/GUIDE.md's "Using a local model").
    static let limits = [
        "Notes are only as good as the model. Small models (under about 20B) often get the summary wrong or stop halfway through filing to Notion, because that takes many tool calls in a row. A folder or Obsidian is the safest place to file.",
        "No web search, so guests' roles aren't looked up.",
        "No ChatGPT apps (Gmail and Google Calendar through ChatGPT): the brief's email history, Gmail drafts and the calendar read need a Gmail or Calendar server added to Codex itself.",
        "Screenshots from the call are skipped, and no key screenshots are kept with the notes, unless the model can see images (tick the box below only if it can).",
        "Slower: a long call needs a big context (64k or more) and can take many minutes on a laptop, and the live answers and the brief at the start of a call may run out of time.",
    ]
    @State private var name = ""
    @State private var server = "ollama"
    @State private var url = ""
    @State private var vision = false
    @State private var assignments: [String: String] = [:]
    /// Tasks sent to OpenAI while the rest stay local (localCloudTasks, codex_shim.cloud_tasks).
    @State private var cloud: Set<String> = []
    private static let tasks = [
        ("analysis", "Separate call analysis"), ("filing", "Filing and combined calls"),
        ("refile", "Re-filing"), ("explain", "Live explanation"), ("summarize", "Live summary")
    ]
    @State private var note = ""

    private func load() {
        let s = Config.peekKeys() ?? [:]
        name = (s["localModel"] as? String) ?? ""
        let v = ((s["localServer"] as? String) ?? "ollama").trimmingCharacters(in: .whitespaces)
        if v.isEmpty || v.lowercased() == "ollama" { server = "ollama" }
        else if v.lowercased() == "lmstudio" { server = "lmstudio" }
        else { server = "url"; url = v }
        vision = (s["localVision"] as? Bool) ?? false
        // Only the tasks shown here: an unknown key from a hand edit would stop every run once saved back.
        let known = Set(Self.tasks.map(\.0))
        assignments = (s["localTaskModels"] as? [String: String] ?? [:]).filter { known.contains($0.key) }
        cloud = Set((s["localCloudTasks"] as? [String] ?? []).filter { known.contains($0) })
    }

    /// The same rule as codex_shim.LOCAL_URL: http(s), a host, no user:password@.
    private static func serverAddress(_ s: String) -> Bool {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = u.host, !host.isEmpty, u.user == nil, u.password == nil, !s.contains(" ") else { return false }
        return true
    }

    private func save() {
        let m = name.trimmingCharacters(in: .whitespaces)
        let where_ = server == "url" ? url.trimmingCharacters(in: .whitespaces) : server
        if !m.isEmpty && server == "url" && !LocalModelCard.serverAddress(where_) {
            note = "Give the server's address, like http://localhost:8080/v1"
            return
        }
        let routes = assignments.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.value.isEmpty }
        if routes.values.contains(where: { $0.hasPrefix("-") || $0.contains("\0") }) {
            note = "Check the model IDs under Models by task."
            return
        }
        if m.isEmpty && !routes.isEmpty {
            note = "Enter a default local model or reset the task assignments before switching to OpenAI."
            return
        }
        var values: [String: Any] = ["localVision": vision, "localModel": m, "localTaskModels": routes,
                                     "localCloudTasks": m.isEmpty ? [] : cloud.sorted()]
        if !m.isEmpty || server != "url" { values["localServer"] = where_ }
        guard Config.setMany(values) else {
            note = "Could not save the local model settings."
            return
        }
        // A local model runs through Codex: picking one is choosing Codex (and calls waiting on a
        // sign-in go again).
        if !m.isEmpty && AI.provider != .openai { model.actions.chooseAI(.openai) }
        note = m.isEmpty ? "Off: Codex uses OpenAI's models"
            : "Saved. Check everything tests the default model. Try each assigned task to check its model."
    }

    var body: some View {
        Card {
            Text("Local model").font(.headline)
            if !name.trimmingCharacters(in: .whitespaces).isEmpty && AI.provider != .openai {
                Text("Not in use: your notes are written by \(AI.label(AI.provider)). Save again to switch to Codex with this model.")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text("Run the notes on a model on this Mac (Ollama, LM Studio or another local server) instead of OpenAI's, through Codex. Leave the name empty to use OpenAI.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 3) {
                Text("What you give up with a local model:").font(.callout.weight(.medium))
                ForEach(LocalModelCard.limits, id: \.self) { l in
                    Text("• " + l).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                TextField("Model, like gpt-oss:20b", text: $name).frame(maxWidth: 220)
                Picker("", selection: $server) {
                    Text("Ollama").tag("ollama")
                    Text("LM Studio").tag("lmstudio")
                    Text("Other server").tag("url")
                }.labelsHidden().fixedSize()
                if server == "url" { TextField("http://localhost:8080/v1", text: $url).frame(maxWidth: 220) }
            }
            DisclosureGroup("Models by task") {
                Note("Enter model IDs from the same server. Blank fields use the default model above. When one session analyses and files a call, it uses the filing model.")
                Note("OpenAI sends that task to OpenAI's models instead, signed in to Codex: the call's text for that task leaves this Mac. The other tasks stay local. A call analysed and filed by one session counts as filing.")
                ForEach(Self.tasks, id: \.0) { task, label in
                    HStack {
                        Text(label)
                        Spacer()
                        TextField("Default", text: Binding(get: { assignments[task] ?? "" },
                                                           set: { assignments[task] = $0 })).frame(maxWidth: 220)
                            .accessibilityLabel(label).disabled(cloud.contains(task))
                        Toggle("OpenAI", isOn: Binding(get: { cloud.contains(task) },
                                                       set: { on in if on { cloud.insert(task) } else { cloud.remove(task) } }))
                            .toggleStyle(.checkbox).accessibilityLabel("\(label) on OpenAI")
                    }
                }
                Button("Reset all tasks to default") { assignments.removeAll(); cloud.removeAll() }
            }
            Toggle("All selected models can see images (screenshots from the call)", isOn: $vision)
            HStack {
                Button("Save") { save() }.buttonStyle(.bordered)
                if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .onAppear(perform: load)
    }
}

/// The live keys, in Settings: what each does, and the way to change them.
struct LiveKeysRows: View {
    @ObservedObject var model: MainModel

    private func row(_ id: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Keycaps(shortcut: model.keys[id] ?? nil).frame(width: 96, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Note(detail)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Live keys").font(.headline)
                Spacer()
                Button("Change shortcuts…") { model.actions.openSettings() }.controlSize(.small)
            }
            Note("Only while a call is recorded; the rest of the time the keys do what they always do. Press again to go twice as far back.")
            row("explain", "Explain what was just said", "A small card explains the last 30 seconds.")
            row("summarize", "Summarize the last minute", "Decisions, numbers, asks, and anything left open.")
            if (model.keys["menu"] ?? nil) != nil {
                row("menu", "Open the menu", "Wherever the pointer is, for when the notch hides the icon.")
            }
        }
    }
}

/// The setup check: problems first and always shown (at the top of Settings); what works folds away
/// (at the bottom, when nothing is wrong).
struct ChecksCard: View {
    @ObservedObject var model: MainModel
    @State private var showAll = false

    var body: some View {
        let problems = model.problems
        Card(tint: problems.contains { $0.ok == false } ? .orange : nil) {
            HStack {
                // "Everything works" only once the full check has run, not from the permission rows alone.
                Text(model.hasFailures ? "Needs your attention"
                     : problems.isEmpty && !model.checking && model.checkComplete ? "Everything works" : "Checks").font(.headline)
                Spacer()
                if model.checking { ProgressView().controlSize(.small) }
                Button("Check again") { model.runCheck() }.controlSize(.small).disabled(model.checking || model.saving)
            }
            if !model.checkNote.isEmpty { Note(model.checkNote) }
            ForEach(problems) { c in CheckRow(model: model, check: c) }
            let fine = model.checks.filter { $0.ok == true }
            if !fine.isEmpty {
                DisclosureGroup(isExpanded: $showAll) {
                    VStack(alignment: .leading, spacing: 6) { ForEach(fine) { c in CheckRow(model: model, check: c) } }
                        .padding(.top, 4)
                } label: {
                    Label("\(fine.count) working", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
        }
    }
}

/// How calls are filed: what the setup conversation set, Claude's suggested types, and the way to
/// change it in plain words. Before setup: the one button that starts it.
struct HowFiledCard: View {
    @ObservedObject var model: MainModel

    var body: some View {
        let s = model.setup
        if s.done {
            // The "Call types" card lists the types and their coaching, so not here as well.
            let listed = model.callTypes != nil
            let lines = s.lines.filter { !listed || ($0.0 != "Call types" && $0.0 != "Coaching on") }
            Card {
                HStack(alignment: .firstTextBaseline) {
                    Text("How calls are filed").font(.headline)
                    Spacer()
                    Button("Change with \(AI.name)…") { model.actions.setUp() }.controlSize(.small)
                        .help("In plain words, for example “add a board-meeting category”")
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                        GridRow {
                            Text(l.0).foregroundStyle(.secondary)
                            Text(l.1).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.callout)
                TypeSuggestionsView(model: model)
                if !model.typeNote.isEmpty { Note(model.typeNote) }
            }
        } else {
            // Not done: the AI may know the calls already (described), but there is nowhere to file them.
            Card(tint: s.described ? .orange : nil) {
                Text(s.described ? "Choose where calls go" : "Set up how calls are filed").font(.headline)
                Note(s.described
                     ? "Calls are recorded and wait until there is somewhere to file them: a Notion database, a notes folder or another place."
                     : "\(AI.name) asks a few questions about your calls and writes the settings. It also starts on this by itself once \(AI.cli) is signed in.")
                Button(s.described ? "Choose where calls go with \(AI.name)…" : "Set up with \(AI.name)…") { model.actions.setUp() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

/// New call types Claude suggests from recent calls, each with Add and Dismiss.
struct TypeSuggestionsView: View {
    @ObservedObject var model: MainModel
    var body: some View {
        if !model.suggestions.isEmpty {
            Divider()
            Text("\(AI.name) suggests from your recent calls").font(.subheadline.bold())
            ForEach(model.suggestions, id: \.name) { t in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        // Model-written: shown as written, never read as Markdown (no link in it is clickable).
                        Text("\(Text(SetupState.label(t.name)).bold()): \(Text(verbatim: t.description))")
                        Text("\(t.count) recent calls" + (t.examples.isEmpty ? "" : ", like " + t.examples.prefix(2).map { "“\($0)”" }.joined(separator: ", ")))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Add") { model.typeSuggestion("add", t) }.disabled(model.saving)
                    Button("Dismiss") { model.typeSuggestion("dismiss", t) }.buttonStyle(.link).disabled(model.saving)
                }
                .font(.callout)
            }
        }
    }
}

/// One call type, on one line: its name and description, and where it goes. Clicking it opens the
/// rest (the description to edit, coaching, remove).
struct CallTypeRow: View {
    @ObservedObject var model: MainModel
    let info: CallTypesInfo
    let row: CallTypesInfo.Row
    @State private var open = false
    @State private var text = ""
    @State private var confirming = false
    @FocusState private var editing: Bool

    /// Saved on Return and when the field is left; an emptied field goes back to what it was.
    private func save() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { text = row.description; return }
        if t != row.description { model.changeCallTypes(["describe", row.name, t]) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button { open.toggle() } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
                            .frame(width: 10)
                        Text(SetupState.label(row.name)).font(.body.weight(.medium)).lineLimit(1).layoutPriority(1)
                        if row.coaching {
                            Image(systemName: "graduationcap").font(.caption).foregroundStyle(.secondary)
                                .help("Gets the full coaching feedback")
                        }
                        if !open {
                            Text(row.description).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(open ? "" : "Edit this type")
                Spacer(minLength: 8)
                PlacePicker(model: model, info: info, row: row)
            }
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("What kind of call this is", text: $text)
                        .textFieldStyle(.roundedBorder).font(.callout)
                        .focused($editing)
                        .onSubmit { save() }
                    HStack {
                        Toggle("Coaching after these calls", isOn: Binding<Bool>(get: { row.coaching }, set: { on in
                            model.changeCallTypes(["set-coaching", row.name, on ? "on" : "off"])
                        }))
                        .toggleStyle(.checkbox).disabled(model.saving)
                        Spacer()
                        Button("Remove type…", role: .destructive) { confirming = true }
                            .buttonStyle(.link).disabled(model.saving || info.types.count < 2)
                    }
                    .font(.callout)
                }
                .padding(.leading, 16)
            }
            if !row.note.isEmpty {
                Text(row.note).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { text = row.description }
        .onChange(of: row.description) { _, new in text = new }
        .onChange(of: editing) { _, now in if !now { save() } }
        .confirmationDialog("Remove “\(SetupState.label(row.name))”?", isPresented: $confirming) {
            Button("Remove", role: .destructive) { model.changeCallTypes(["remove", row.name]) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(AI.name) stops sorting calls into this type. Calls already filed stay as they are.")
        }
    }
}

/// The call types, one line each, the place for every other call, and a way to add a type. Every
/// change goes through pipeline/calltypes.py, which also says where each type really goes.
struct CallTypesCard: View {
    @ObservedObject var model: MainModel
    let info: CallTypesInfo
    @State private var adding = false

    private var newName: String { model.newTypeName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var newDescription: String { model.newTypeDescription.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func add() {
        guard !newName.isEmpty, !newDescription.isEmpty else { return }
        model.changeCallTypes(["add", newName, newDescription],
                              done: "Added “\(newName)”. It goes where “Anything else” says until you pick a place.")
        adding = false
    }

    var body: some View {
        Card {
            HStack(alignment: .firstTextBaseline) {
                Text("Call types and where they go").font(.headline)
                Spacer()
                Button(adding ? "Cancel" : "Add a type…") { adding.toggle() }.controlSize(.small)
                Button("Change with \(AI.name)…") { model.actions.setUp() }.controlSize(.small)
                    .help("In plain words, for example “add a board-meeting category”")
            }
            Note("\(AI.name) sorts each call into one of these and files it where you pick. Personal calls stay on this Mac unless you pick a place for them below.")
            // What the setup set besides the types themselves (listed below): where calls go, languages.
            let lines = model.setup.lines.filter { $0.0 != "Call types" && $0.0 != "Coaching on" }
            if !lines.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                        GridRow {
                            Text(l.0).foregroundStyle(.secondary)
                            Text(l.1).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.callout)
            }
            if adding {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    TextField("Name, like board meeting", text: $model.newTypeName)
                        .textFieldStyle(.roundedBorder).frame(width: 170)
                    TextField("What kind of call it is", text: $model.newTypeDescription)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { add() }
                    Button("Add") { add() }.disabled(model.saving || newName.isEmpty || newDescription.isEmpty)
                }
            }
            ForEach(info.types) { t in
                Divider()
                CallTypeRow(model: model, info: info, row: t)
            }
            if let p = info.personal {
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Personal").font(.body.weight(.medium))
                        Text("Family, friends, doctors, anything non-work. Never coached, and never used in briefs or other calls' notes.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if !p.note.isEmpty {
                            Text(p.note).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.leading, 16)
                    Spacer(minLength: 8)
                    PlacePicker(model: model, info: info, row: p, withDefault: false)
                        .help("Where personal calls go. “Only this Mac” keeps them out of Notion and every other place.")
                }
            }
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Anything else").font(.body.weight(.medium)).padding(.leading, 16)
                if !info.other.note.isEmpty {
                    Text(info.other.note).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                PlacePicker(model: model, info: info, row: info.other, withDefault: false)
            }
            if !model.callTypeNote.isEmpty { Note(model.callTypeNote) }
            TypeSuggestionsView(model: model)
            if !model.typeNote.isEmpty { Note(model.typeNote) }
        }
    }
}

/// The four parts of Settings, in the order a call goes: what happens before it, after it, while it
/// is recorded, and the AI with what it has learned and the updates.
enum SettingsSection: String, CaseIterable, Identifiable {
    case before, after, recording, ai
    var id: String { rawValue }
    var title: String {
        switch self {
        case .before: return "Before a call"
        case .after: return "After a call"
        case .recording: return "Recording"
        case .ai: return "AI and updates"
        }
    }
    /// Its icon in the sidebar.
    var icon: String {
        switch self {
        case .before: return "calendar"
        case .after: return "tray.and.arrow.down"
        case .recording: return "record.circle"
        case .ai: return "sparkles"
        }
    }

    /// Where pipeline/integrations.py's rows go, by id. One it doesn't know (a later version's) goes
    /// by its group: "Where calls go" after a call, anything else before.
    static let byID: [String: SettingsSection] = [
        "ai": .ai,
        "notion": .after, "folder": .after, "apple-notes": .after, "webhook": .after, "follow-up": .after,
        "join-card": .before, "brief": .before, "brief-no-link": .before, "google-calendar": .before, "web-lookup": .before,
        "brief-linkedin": .before, "brief-notion": .before, "brief-email": .before, "brief-more": .before, "linkedin": .before,
    ]

    static func of(_ i: Integration) -> SettingsSection {
        if let s = byID[i.id] { return s }
        return i.group.lowercased().contains("where calls go") ? .after : .before
    }
}

struct SettingsPage: View {
    @ObservedObject var model: MainModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // The part is picked in the sidebar (MainView).
            Text(model.settingsSection.title).font(.title2.bold())
            // What needs fixing comes first, on every part; when nothing does, the check is under AI and updates.
            if model.hasFailures { ChecksCard(model: model) }
            switch model.settingsSection {
            case .before: BeforeCallSettings(model: model)
            case .after: AfterCallSettings(model: model)
            case .recording: RecordingSettings(model: model)
            case .ai: AISettings(model: model)
            }
            Text("Tell people you are recording: ask for consent at the start of the call.").font(.callout).foregroundStyle(.tertiary)
        }
    }
}

/// A title and a line under it, with a control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var control: Control
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Note(detail)
            }
            Spacer(minLength: 8)
            control
        }
    }
}

/// Before a call: the calendar first (what the rest reads), then the Join card, and the brief with
/// everything it reads about the guests.
struct BeforeCallSettings: View {
    @ObservedObject var model: MainModel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            CalendarCard(model: model, list: model.integrations)
            // Google Calendar is one of the calendar card's ways, so it isn't listed twice.
            ConnectionsCard(model: model, list: model.integrations, section: .before,
                            title: "Join card and brief",
                            note: "A card to join each meeting, and a short brief on who you're meeting when the call starts.",
                            hidden: ["google-calendar"])
            Card {
                SettingRow(title: "Hide details in automatic briefs",
                           detail: model.switchNote["hide-brief-details"]
                            ?? "A brief that pops up by itself says only that it's ready until you click Show details, so names stay off your screen. Briefs you open yourself, and the brief kept with the call, show as before.") {
                    Toggle("Hide details in automatic briefs", isOn: Binding(get: { model.hideBriefDetails }, set: { model.setHideBriefDetails($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                        .disabled(!(model.brief && model.briefSeconds > 0))
                }
            }
        }
    }
}

/// After a call: where the notes go, the call types, follow-up emails, and what the notes remember.
struct AfterCallSettings: View {
    @ObservedObject var model: MainModel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !model.setup.done || model.callTypes == nil { HowFiledCard(model: model) }
            if let info = model.callTypes { CallTypesCard(model: model, info: info) }
            ConnectionsCard(model: model, list: model.integrations, section: .after,
                            title: "Where notes go, and follow-ups",
                            note: "The places each call's notes are filed, and the follow-up email drafted after a call.")
            DestinationContentCard(model: model)
            PersonalCheckCard()
            Card {
                SettingRow(title: "Remember earlier calls",
                           detail: model.switchNote["remember-earlier"]
                            ?? "Notes and coaching use what your earlier calls with the same people said: a Since last time line, open items and your progress. Only from calls filed where this one's notes can go.") {
                    Toggle("", isOn: Binding(get: { model.rememberEarlierCalls }, set: { model.setRememberEarlierCalls($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                Divider()
                SettingRow(title: "Brief in the notes",
                           detail: model.switchNote["brief-in-notes"]
                            ?? "The page gets a Before the call section from the brief you saw. All of it only when the notes stay yours; on a team page, only who they are and what their company does.") {
                    Toggle("", isOn: Binding(get: { model.briefInNotes }, set: { model.setBriefInNotes($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                Divider()
                SettingRow(title: "Start when the guest joins",
                           detail: model.switchNote["trim-before-guest"]
                            ?? "When the invite names someone from outside, the talk on your side before they join (waiting, banter) is left out of the transcript and the notes, with a line saying how much.") {
                    Toggle("", isOn: Binding(get: { model.trimBeforeGuest }, set: { model.setTrimBeforeGuest($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
            }
        }
    }
}

/// What gets recorded: one line per call app (and browser meetings): Automatically record, Ask
/// every call or Don't record.
/// Ask first is the popup "Record this call?" with Record / Skip.
struct RecordAppsRows: View {
    @ObservedObject var model: MainModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What gets recorded").font(.headline)
            Note(model.switchNote["app-modes"]
                 ?? "Automatically record starts when the call does. Ask every call shows a card with Record and Skip. Don't record leaves that app's calls alone.")
            ForEach(model.recordApps, id: \.name) { a in
                HStack {
                    Text(a.name == Config.browserMeetingsName ? "Browser meetings (Meet, Zoom, Teams…)" : a.name)
                    Spacer(minLength: 8)
                    Picker("", selection: Binding(get: { a.mode }, set: { model.setAppMode(a.name, $0) })) {
                        Text("Automatically record").tag("record")
                        Text("Ask every call").tag("ask")
                        Text("Don't record").tag("off")
                    }
                    .labelsHidden().fixedSize()
                }
                .font(.callout)
            }
        }
    }
}

/// While a call is recorded: what is recorded and where, the REC badge, key screenshots, the live
/// keys, and the words transcription should spell right.
struct RecordingSettings: View {
    @ObservedObject var model: MainModel
    /// A macOS presentation choice of this app alone (read before the settings file is), so in UserDefaults.
    @AppStorage(DockPresence.key) private var showInDock = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card {
                RecordAppsRows(model: model)
                Divider()
                SettingRow(title: "Recordings folder", detail: (model.folder.path as NSString).abbreviatingWithTildeInPath) {
                    Button("Open") { model.actions.openFolder() }
                }
                Divider()
                SettingRow(title: "REC badge",
                           detail: model.switchNote["recording-badge"]
                            ?? "While a call records, a small red REC timer in the top-right corner. It hides while you share your screen. The menu bar timer stays either way.") {
                    Toggle("", isOn: Binding(get: { model.recordingBadge }, set: { model.setRecordingBadge($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                Divider()
                LiveFeedRow(model: model)
                Divider()
                SettingRow(title: "Show in Dock",
                           detail: "Call Recorder in the Dock and Command-Tab, besides the menu bar. Closing the window keeps the recorder running.") {
                    Toggle("", isOn: $showInDock)
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                        .onChange(of: showInDock) { _, visible in
                            if !DockPresence.set(visible) {
                                showInDock = NSApp.activationPolicy() == .regular
                            }
                        }
                }
                Divider()
                SettingRow(title: "Key screenshots",
                           detail: model.switchNote["key-frames"]
                            ?? "Slides, demos, charts and other screens with important information are saved with the notes (up to 20 a call, never just faces), in an On screen section and marked in the summary and transcript: on the Notion page, in folder notes and in Apple Notes. A webhook gets them only when its include lists \"screens\".") {
                    Toggle("", isOn: Binding(get: { model.keyFrames }, set: { model.setKeyFrames($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                Divider()
                SettingRow(title: "Asked-about calls from their start",
                           detail: model.switchNote["asked-from-start"]
                            ?? "From the moment a call that asks first is noticed (WhatsApp, a left-over meeting tab; also a ring or voice note, until it turns out not to be a call), its sound is kept in memory, never on disk, at most the last 5 minutes. Record adds it to the front of the recording (sound only: the screen starts at Record); Skip, no answer or the call ending throws it away. The other person isn't told, and some places require everyone's consent to record.") {
                    Toggle("", isOn: Binding(get: { model.recordAskedCallsFromStart }, set: { model.setRecordAskedCallsFromStart($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                Divider()
                LiveKeysRows(model: model)
            }
            LateGuestCard()
            WordsCard(model: model)
        }
    }
}

/// Names and words transcription should spell right: the people on the call (transcriptionHints)
/// and the owner's own list (vocabulary).
struct WordsCard: View {
    @ObservedObject var model: MainModel
    @State private var text = ""
    @State private var editing = false

    var body: some View {
        Card {
            SettingRow(title: "Spell names right",
                       detail: model.switchNote["transcription-hints"]
                        ?? "Transcription is given the names of the people on the call, from the invite and Contacts.") {
                Toggle("", isOn: Binding(get: { model.transcriptionHints }, set: { model.setTranscriptionHints($0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            if model.transcriptionHints {
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Your own words").font(.headline)
                        Note("Product names, jargon, people it gets wrong. Separate them with commas.")
                    }
                    Spacer(minLength: 8)
                    if !editing {
                        Button(model.vocabulary.isEmpty ? "Add words…" : "Edit…") {
                            text = model.vocabulary.joined(separator: ", "); editing = true
                        }
                        .controlSize(.small)
                    }
                }
                if editing {
                    TextField("Acme, Kubernetes, Dana Levi", text: $text, axis: .vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(2...5)
                    HStack(spacing: 8) {
                        Button("Save") { if model.setVocabulary(text) { editing = false } }.keyboardShortcut(.defaultAction)
                        Button("Cancel") { editing = false }
                    }
                    .controlSize(.small)
                } else if !model.vocabulary.isEmpty {
                    // The owner's own words: shown as written.
                    Text(verbatim: model.vocabulary.joined(separator: ", ")).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let n = model.switchNote["vocabulary"] {
                    Text(n).font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }
}

/// The AI that writes the notes, what it has learned, updates, and the check that everything works.
struct AISettings: View {
    @ObservedObject var model: MainModel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if AIChoiceCard.worthShowing { AIChoiceCard(model: model) }
            else { ConnectionsCard(model: model, list: model.integrations, section: .ai, title: "Your AI", note: "") }
            if AI.codexInstalled { LocalModelCard(model: model) }
            LearnedCard(model: model)
            Card {
                SettingRow(title: "Updates",
                           detail: (model.version.isEmpty ? "" : model.version + ". ")
                            + (!model.canUpdate ? "Built from source: update with git pull and scripts/install.sh."
                               : model.autoUpdate ? "New versions install by themselves while no call is recording or filing."
                               : "Automatic updates are off: click Check now to look for a new version.")) {
                    Button {
                        model.whatsNewOpen = true
                    } label: {
                        Text(model.unseenNotes.isEmpty ? "What's new" : "What's new (\(model.unseenNotes.count))")
                    }
                    if model.canUpdate { Button("Check now") { model.actions.checkUpdates() } }
                }
                if model.canUpdate {
                    Divider()
                    SettingRow(title: "Install updates automatically",
                               detail: model.switchNote["auto-update"]
                                ?? "Checks every 3 hours and installs only releases signed by the maintainers' keys. Off, nothing is installed until you click Check now.") {
                        Toggle("", isOn: Binding(get: { model.autoUpdate }, set: { model.setAutoUpdate($0) }))
                            .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    }
                }
                Divider()
                SettingRow(title: "Suggest a feature or report a bug",
                           detail: "Ask for something new and vote on other people's ideas on GitHub, or report what went wrong. \(AI.name) can also build the idea, or find the bug in this Mac's logs and fix it, as a pull request.") {
                    Button("Suggest…") { model.openSuggest(.idea) }
                    Button("Report a bug…") { model.openSuggest(.bug) }
                }
                Divider()
                SettingRow(title: "Everything else",
                           detail: "The settings file (each setting is explained in docs/GUIDE.md on GitHub), and the log for when something goes wrong.") {
                    Button("Edit settings file…") { model.actions.openSettings() }
                    Button("Open log") { model.actions.openLog() }
                }
            }
            if !model.hasFailures { ChecksCard(model: model) }
        }
    }
}

/// How the owner's follow-ups should read: their own words (followUpStyle), which win, and what
/// was learned from their sent mail (pipeline/email_style.py), with its switch and Forget.
struct EmailStyleView: View {
    @ObservedObject var model: MainModel
    @State private var text = ""
    @State private var editing = false

    private var learnedNote: String {
        if !model.emailStyleCanLearn {
            return "Turn on Email history (Gmail connector) to learn your style from your sent mail."
        }
        if model.emailStyle.isEmpty {
            let last = model.emailStyleLast.isEmpty ? "" : " Last try: \(model.emailStyleLast)."
            return "About once a week \(AI.name) reads up to 20 of your sent emails in Gmail and notes how you write. Nothing learned yet." + last
        }
        let box = model.emailStyleMailbox.isEmpty ? "" : " (\(model.emailStyleMailbox))"
        let people = model.emailStylePeople > 0
            ? " Also kept: the language and tone you use with \(model.emailStylePeople) people you write to most, with their addresses." : ""
        return "Learned from your sent mail\(box). Your own words above win." + people
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Your own words").font(.callout.weight(.medium))
            if editing {
                TextEditor(text: $text).font(.callout).frame(minHeight: 70, maxHeight: 140)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                HStack(spacing: 8) {
                    Button("Save") { model.setOwnStyle(text); editing = false }
                    Button("Cancel") { editing = false }
                }.controlSize(.small)
            } else {
                Note(model.ownStyle.isEmpty ? "How your follow-ups should read, in a sentence or two: length, tone, how you sign." : model.ownStyle)
                Button(model.ownStyle.isEmpty ? "Write them" : "Edit") {
                    text = model.ownStyle; model.emailStyleNote = ""; editing = true
                }.controlSize(.small)
            }
            Divider().padding(.vertical, 2)
            Toggle("Learn from my sent mail", isOn: Binding(get: { model.emailStyleOn }, set: { model.setEmailStyleOn($0) }))
                .toggleStyle(.switch).controlSize(.small)
            if model.emailStyleOn { Note(learnedNote) }
            if model.emailStyleOn && model.emailStyleCanLearn && !model.emailStyle.isEmpty {
                Text(model.emailStyle).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if !model.emailStyle.isEmpty || model.emailStylePeople > 0 {
                Button(model.emailStyleOn ? "Forget" : "Forget what was learned") { model.forgetEmailStyle() }
                    .controlSize(.small).disabled(model.savingStyle)
            }
            if !model.emailStyleNote.isEmpty {
                Text(model.emailStyleNote).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Calendars that aren't in macOS Calendar: their secret iCal addresses, pasted here.
struct CalendarLinksView: View {
    @ObservedObject var model: MainModel
    @State private var text = ""
    @State private var how = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Note("Paste the calendar's secret iCal address. Only this Mac reads the calendar; "
                     + "the address is kept in the settings file, which Set up with \(AI.name) and the Connect buttons send to \(AI.name).")
                Button { how.toggle() } label: { Image(systemName: "questionmark.circle") }
                    .buttonStyle(.borderless).help("Where to find it")
            }
            if how {
                Note("Google Calendar: Settings → your calendar → Integrate calendar → Secret address in iCal format. "
                     + "Outlook: Settings → Calendar → Shared calendars → Publish a calendar (Can view all details) → ICS link.")
            }
            ForEach(model.calendarLinks, id: \.self) { link in
                HStack(spacing: 8) {
                    Image(systemName: "calendar")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(CalendarLink.label(link)).font(.callout)
                        Text(model.linkStatus[CalendarLink.label(link)] ?? "read within a minute")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove") { model.removeCalendarLink(link) }.controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                SecureField("https://… or webcal://…", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if model.addCalendarLink(text) { text = "" } }
                Button("Add") { if model.addCalendarLink(text) { text = "" } }
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !model.linkNote.isEmpty {
                Text(model.linkNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The live feed (LivePanel.swift, live_assist.py --feed): each line said while recording goes to a
/// file on this Mac and to the owner's own program, so they can build live tools of their own.
struct LiveFeedRow: View {
    @ObservedObject var model: MainModel
    @State private var on = false
    @State private var command = ""
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingRow(title: "Live feed for your own tools",
                       detail: note ?? "While a call records, each line said (transcribed on this Mac) is written to ~/Library/Application Support/CallRecorder/live/feed.jsonl, and given to your program if you choose one. Nothing is sent anywhere by Call Recorder; what your program does with it is up to you. Lines can't be checked for personal remarks first, so pause it from the menu bar for a private call. Off by default.") {
                Toggle("", isOn: Binding(get: { on }, set: { v in if save(["liveFeed": v]) { on = v } }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            if on {
                HStack {
                    Text(command.isEmpty ? "No program: the file only" : (command as NSString).abbreviatingWithTildeInPath)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if !command.isEmpty { Button("Remove") { if save(["liveFeedCommand": ""]) { command = "" } } }
                    Button("Choose program…", action: choose)
                }
            }
        }
        .onAppear {
            let c = Config.peek()
            on = c.liveFeed
            command = c.liveFeedCommand
        }
    }

    private func save(_ values: [String: Any]) -> Bool {
        guard Config.setMany(values) else { note = MainModel.couldNotSave; return false }
        note = nil
        model.actions.settingsChanged()
        return true
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a program that reads the live lines (JSON, one per line) on its input"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), !dir.boolValue,
              FileManager.default.isExecutableFile(atPath: url.path) else {
            note = "That file can't be run. Make it executable (chmod +x) and choose it again."
            return
        }
        if save(["liveFeedCommand": url.path]) { command = url.path }
    }
}
