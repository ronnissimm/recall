import AppKit
import SwiftUI

struct HomeView: View {
    @ObservedObject var model: MainModel

    @State private var removing: CallItem?

    private var line: String {
        if model.now.recording { return "Tell people you are recording. Live keys work now." }
        if model.now.paused { return "Calls aren't recorded until you resume." }
        return "Calls are recorded by themselves. Tell people you are recording."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Card(tint: model.now.recording ? .red : model.now.paused ? .gray : .accentColor) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: model.now.recording ? "record.circle.fill" : model.now.paused ? "pause.circle" : "waveform")
                        .font(.title).foregroundStyle(model.now.recording ? Color.red : model.now.paused ? Color.secondary : Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.now.text.isEmpty ? "Watching for calls" : model.now.text).font(.headline)
                        Text(line).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if model.now.recording {
                        Button("Stop recording") { model.actions.stop(); model.refresh() }
                    } else {
                        if model.now.paused { Button("Resume") { model.actions.resume(); model.refresh() } }
                        Button("Record now") { model.actions.record(); model.refresh() }
                    }
                }
                let bad = model.checks.filter { $0.ok == false }
                // The one that changes every recording: said plainly here, not only in Settings.
                if bad.contains(where: { $0.id == "mic" }) {
                    Button { model.actions.micPrefs() } label: {
                        Label("Microphone not allowed: calls are recorded without your side. Allow…", systemImage: "mic.slash.fill")
                    }
                    .buttonStyle(.link).foregroundStyle(.orange)
                }
                if !bad.isEmpty {
                    Button { model.openSettings() } label: {
                        Label("\(bad.count) thing\(bad.count == 1 ? "" : "s") to fix in Settings", systemImage: "exclamationmark.triangle.fill")
                    }
                    .buttonStyle(.link).foregroundStyle(.orange)
                }
                ConnectedLine(model: model, list: model.integrations)
            }

            if model.setup.nowhere == true { ChoosePlaceCard(model: model) }

            if let next = model.nextCall { NextCallCard(model: model, next: next).id("\(next.key)|\(next.start.timeIntervalSince1970)") }

            HStack {
                Text("Recent calls").font(.title3.bold())
                Spacer()
                if model.calls.count >= CallItem.shown {
                    Button { model.page = .calls } label: { Label("All calls", systemImage: "magnifyingglass") }
                }
                Button { model.actions.openFolder() } label: { Label("Recordings folder", systemImage: "folder") }
            }
            if model.calls.isEmpty {
                Card { Note("No calls yet. Your next call shows up here.") }
            } else {
                VStack(spacing: 0) {
                    ForEach(model.calls) { c in
                        CallRow(call: c, model: model, removing: $removing)
                        if c.id != model.calls.last?.id { Divider() }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
            }
        }
        .sheet(item: $removing) { RemovalSheet(call: $0) }
        .onReceive(NotificationCenter.default.publisher(for: DeletionBridge.completed)) { _ in
            model.refresh()
        }
    }
}

/// Home, until a place is chosen: the notes are written and kept on this Mac, and one click files
/// them (and the calls so far) in the Notion database the setup check found, or settles on this Mac.
struct ChoosePlaceCard: View {
    @ObservedObject var model: MainModel

    var body: some View {
        let found = model.checks.first { $0.id == "where" }?.suggest ?? []
        Card {
            Text("Your notes are kept on this Mac").font(.headline)
            Note("File them somewhere too? The calls you already have go there as well."
                 + (model.checking && found.isEmpty ? " Looking for a place in your Notion…" : ""))
            HStack(spacing: 8) {
                ForEach(found.prefix(2), id: \.self) { s in
                    // A database's title (from Notion): shown as written, never read as Markdown.
                    Button { model.use(s) } label: { Text(verbatim: "Use “\(s.title)” in Notion").lineLimit(1) }.help(s.url)
                }
                Button("Choose a place…") { model.actions.setUp() }
                    .help("Notion, a notes folder such as Obsidian, Apple Notes or a webhook: \(AI.name) sets it up with you.")
                Button("Keep them here") { model.changeCallTypes(["set-default", "local"]) }.buttonStyle(.link)
                    .help("Change it any time in Settings → After a call")
            }
            .controlSize(.small).disabled(model.saving)
        }
    }
}

/// "Change this call to investor?": what it does, from refile.py plan, before anything changes.
struct RefileSheet: View {
    @ObservedObject var model: MainModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let a = model.refileAsk, a.type.isEmpty {
                // Change type… from a call's menu: pick the type for this call first.
                Text("Change this call's type").font(.title3.bold())
                Text(a.call.title).foregroundStyle(.secondary).lineLimit(2)
                if !a.call.callType.isEmpty {
                    Text(verbatim: "Now: \(a.call.callType.replacingOccurrences(of: "_", with: " "))").font(.callout).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(model.typeChoices.filter { a.call.state == .asking || $0.caseInsensitiveCompare(a.call.callType) != .orderedSame }, id: \.self) { t in
                        Button(t.replacingOccurrences(of: "_", with: " ")) { model.askRefile(a.call, t) }
                    }
                }
                HStack { Spacer(); Button("Cancel") { model.refileAsk = nil }.keyboardShortcut(.cancelAction) }
            } else if let a = model.refileAsk {
                // Team or Private alone (the type stays) is not a change of type: said as what it is.
                let placeOnly = a.choice != nil && a.type.caseInsensitiveCompare(a.call.callType) == .orderedSame
                let toPrivate = a.choice == "private"
                let typeLabel = a.type.replacingOccurrences(of: "_", with: " ")
                let title: String = !placeOnly ? "Change to “\(typeLabel)”?" : (toPrivate ? "Make this call private?" : "Share this call with the team?")
                let confirm: String = !placeOnly ? "Change it" : (toPrivate ? "Make private" : "Share with team")
                Text(title).font(.title3.bold())
                Text(a.call.title).foregroundStyle(.secondary).lineLimit(2)
                if let plan = a.plan {
                    if !plan.ok {
                        Text(plan.error.isEmpty ? "This call can't be changed now." : plan.error.prefix(1).uppercased() + plan.error.dropFirst() + ".")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(plan.lines, id: \.self) { l in
                        Label(l, systemImage: "arrow.right").fixedSize(horizontal: false, vertical: true)
                    }
                    if !plan.warning.isEmpty {
                        Label(plan.warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Spacer()
                        Button("Cancel") { model.refileAsk = nil }.keyboardShortcut(.cancelAction)
                        if plan.needsChoice {
                            ForEach(plan.choices, id: \.self) { c in
                                Button(c.value == "shared" ? "File to team" : "Keep private") { model.askRefile(a.call, a.type, choice: c.value) }
                            }
                        } else if plan.ok && plan.action != "none" {
                            Button(confirm) { model.confirmRefile() }.keyboardShortcut(.defaultAction)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                    HStack { Spacer(); Button("Cancel") { model.refileAsk = nil }.keyboardShortcut(.cancelAction) }
                }
            }
        }
        .padding(20).frame(width: 440)
    }
}

struct CallRow: View {
    let call: CallItem
    @ObservedObject var model: MainModel
    @Binding var removing: CallItem?
    @State private var fixingNames = false
    @State private var rerunning = false

    /// A call whose type can be changed now: done with (filed, kept, not filed, waiting for an
    /// answer, given up on, or waiting to be filed by hand), and not being filed or changed now.
    /// Fix speaker names: a call done with (never while it is being filed or changed, when a
    /// session may still write speakers.json) that has a transcript.
    private var canFixNames: Bool {
        [CallState.filed, .duplicate, .kept, .notFiled].contains(call.state) && call.hasReview
            && !changing && !model.actions.isFiling(call.id)
    }
    private var canChangeType: Bool {
        let done: [CallState] = [.filed, .duplicate, .kept, .notFiled, .asking, .failed, .manual]
        return done.contains(call.state) && !changing && !model.actions.isFiling(call.id)
    }

    /// The line about Notion pages left behind: by failed tries, or extra ones made while it was filed.
    private var leftText: String {
        let n = call.leftPages.count
        if call.leftExtra == n { return n == 1 ? "An extra page was left in Notion" : "\(n) extra pages were left in Notion" }
        if call.leftExtra == 0 { return n == 1 ? "A failed try left a page in Notion" : "Failed tries left \(n) pages in Notion" }
        return "\(n) pages were left in Notion"
    }

    /// Its type or place is being changed right now, from Home or from anywhere else.
    private var changing: Bool { model.refiling.contains(call.id) || model.refilingElsewhere.contains(call.id) }

    /// The menu's "File … to the team / privately" offers only a place that is set up and that the call isn't in already.
    private var canShare: Bool {
        (model.setup.team || !model.actions.config().notionCallsDatabase.isEmpty) && call.place != "Team"
    }
    private var canMakePrivate: Bool {
        (model.setup.privateDB || !model.actions.config().privateNotionDatabase.isEmpty) && call.place != "Private"
    }

    private var badge: (text: String, color: Color, help: String) {
        switch call.state {
        case .recording: return ("Recording", .red, "Being recorded now")
        case .waitingPart: return ("Rejoined", .red, "You rejoined this meeting: the rest is being recorded now, and filed with this call as one when it ends")
        case .interrupted: return ("Interrupted", .secondary, "The recording stopped before the call ended (the app quit or the Mac restarted)")
        case .filing: return ("Filing…", .blue, "\(AI.name) is writing the notes")
        case .manual: return ("Not filed", .secondary, "Waiting for File now (filing is off, or the drive was nearly full): it transcribes and files this call")
        case .signedOut: return ("\(AI.name) signed out", .orange, "Filed by itself once \(AI.cli) is signed in again")
        case .waitingOther: return ("Other Mac filing", .blue, "A teammate's Mac is filing this call; this one checks again later")
        case .retrying: return ("Retrying", .orange, "Filing failed; it tries again by itself, or use Try filing again")
        case .filed: return (call.place.isEmpty ? "Filed" : call.place, .green, call.notion == nil && call.note != nil ? "Filed" : "Filed to Notion")
        case .duplicate:
            let by = call.filedBy.isEmpty ? "Another Mac" : "\(call.filedBy)'s Mac"
            return (call.place.isEmpty ? "Filed by other Mac" : "\(call.place) · other Mac", .green,
                    "\(by) filed this call\(call.place.isEmpty ? "" : " (\(call.place))"). This Mac can't move that page: change it in Notion.")
        case .kept: return call.place.isEmpty ? ("This Mac", Color.secondary, "Notes kept in the call's folder")
            : (call.place, Color.green, "Sent to \(call.place); the notes are also in the call's folder")
        case .notFiled: return ("Not filed", .secondary, "Nothing to file (empty or personal)")
        case .asking: return ("Where to?", .orange, "Choose where it goes (or pick its type); no answer in a day keeps it private")
        case .failed: return ("Couldn't file", .red, "Filing failed three times: see pipeline.log in its folder, or use Try filing again")
        case .skipped: return ("Skipped", .secondary, "Too short, or you chose not to keep it")
        }
    }

    private var canWatch: Bool { call.hasReview && call.state != .recording }
    private var showFollowUp: Bool {
        call.hasFollowUp && model.followUpOpenIn != "off" && !changing && [CallState.filed, .duplicate, .kept].contains(call.state)
    }
    private var kind: String { call.callType.replacingOccurrences(of: "_", with: " ") }

    private func pill(_ text: String) -> some View {
        Text(text)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }

    /// The type pill as a menu of every type: picking one opens the same card as Change type…
    /// (refile.py plan: what moves where, Team or Private when the type needs it, then confirm),
    /// so the guards, the learning from changes and the notes on Home are all the same.
    /// A call with no type yet shows "Set type".
    private var typeMenu: some View {
        Menu {
            ForEach(model.typeChoices, id: \.self) { t in
                let label = t.replacingOccurrences(of: "_", with: " ")
                // Waiting for Team or Private, its type is only a guess: picking it confirms it.
                if call.state != .asking, t.caseInsensitiveCompare(call.callType) == .orderedSame {
                    Toggle(label, isOn: .constant(true)).disabled(true)
                } else {
                    Button(label) { model.askRefile(call, t) }
                }
            }
        } label: {
            // The whole capsule is the control (a click on its rim never opens the call), and it
            // looks like the plain pill, plus a small chevron.
            HStack(spacing: 3) {
                Text(call.callType.isEmpty ? "Set type" : kind)
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(call.callType.isEmpty ? 0.08 : 0.15)))
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(call.callType.isEmpty ? "Pick this call's type" : "Change this call's type")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(call.title).font(.body.weight(.medium)).lineLimit(1).truncationMode(.tail)
                HStack(spacing: 6) {
                    Text(call.subtitle).foregroundStyle(.secondary)
                    if canChangeType {
                        // The type pill is the type menu: pick another type right here.
                        typeMenu
                    } else if !call.callType.isEmpty {
                        pill(kind)
                            .help(changing || model.actions.isFiling(call.id) ? "Its type can be changed once this finishes" : "Its type")
                    }
                    // What the AI runs for this call used: hover for each step.
                    if let u = call.usage {
                        Text(u.label).foregroundStyle(.secondary).monospacedDigit().help(u.help)
                    }
                }
                .font(.caption).lineLimit(1)
                if let note = model.refileNote[call.id] {
                    Text(note).font(.caption).foregroundStyle(.orange).lineLimit(2)
                }
                if !call.leftPages.isEmpty {
                    HStack(spacing: 8) {
                        Text(leftText)
                            .foregroundStyle(.orange)
                            .help(call.leftExtra == call.leftPages.count
                                  ? "Not this call's page: filing made it as well. You can delete it in Notion."
                                  : "Not this call's page: a try that didn't finish made it. You can delete it in Notion.")
                        Button("Open") { if let p = call.leftPages.last { NSWorkspace.shared.open(p) } }.buttonStyle(.link)
                            .help(call.leftPages.count == 1 ? "Open that page in Notion" : "Open the newest of them in Notion (pipeline.log in the call's folder lists them all)")
                        Button("Dismiss") {
                            try? FileManager.default.removeItem(at: call.id.appendingPathComponent(".pages-left.json"))
                            model.refresh()
                        }.buttonStyle(.link).help("Stop showing this (the page itself stays in Notion)")
                    }
                    .font(.caption).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if changing {
                Text("Changing…").font(.caption.weight(.medium)).foregroundStyle(.blue).help("Changing its type and where it is filed").lineLimit(1)
            } else {
                Text(badge.text).font(.caption.weight(.medium)).foregroundStyle(badge.color).help(badge.help).lineLimit(1)
            }
            switch call.state {
            case .failed: Button("Try filing again") { model.actions.retry(call.id); model.refresh() }.controlSize(.small)
            case .retrying:
                // Between tries (not while one runs): now, instead of at the next try by itself.
                if !model.actions.isFiling(call.id) {
                    Button("Try filing again") { model.actions.retry(call.id); model.refresh() }.controlSize(.small)
                        .help("Try now instead of waiting for the next try")
                }
            case .manual: Button("File now") { model.actions.retry(call.id); model.refresh() }.controlSize(.small)
            case .asking where !PersonalRemarks.list(call.id).isEmpty:
                Button("Leave out & share") { model.actions.decide(call.id, "omit"); model.refresh() }.controlSize(.small)
                    .help(PersonalRemarks.lines(PersonalRemarks.list(call.id)))
                Button("Share as is") { model.actions.decide(call.id, "shared"); model.refresh() }.controlSize(.small)
                Button("Private") { model.actions.decide(call.id, "private"); model.refresh() }.controlSize(.small)
            case .asking:
                Button("Team") { model.actions.decide(call.id, "shared"); model.refresh() }.controlSize(.small)
                Button("Private") { model.actions.decide(call.id, "private"); model.refresh() }.controlSize(.small)
            case .signedOut: Button("Sign in…") { model.actions.signIn() }.controlSize(.small)
            default: EmptyView()
            }
            // The follow-up email draft, one click away (never sent by itself).
            if showFollowUp {
                Button { model.actions.openFollowUp(call.id) } label: { Label("Follow-up", systemImage: "envelope") }
                    .controlSize(.small)
                    .help("Open the follow-up email draft for this call. It is never sent by itself.")
            }
            // Everything else about the call, in one menu.
            Menu {
                if canWatch { Button("Watch with transcript and coaching") { model.actions.openReview(call.id) } }
                if let n = call.notion { Button("Open in Notion") { NSWorkspace.shared.open(n) } }
                if let n = call.note { Button("Open the note") { NSWorkspace.shared.open(n) } }
                if call.hasFollowUp && model.followUpOpenIn != "off" {
                    Button("Open follow-up email draft") { model.actions.openFollowUp(call.id) }
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([call.id]) }
                // Redo with another AI (RedoSheet; redo.py check says no for personal calls and the rest).
                if canFixNames, call.state == .filed || call.state == .kept, !call.callType.isEmpty,
                   !["personal", "empty"].contains(call.callType) {
                    Button("Redo with another AI…") { rerunning = true }
                }
                if canFixNames { Button("Fix speaker names…") { fixingNames = true } }
                if canChangeType {
                    Divider()
                    Button("Change type…") { model.pickType(call) }
                    if call.state != .asking, !call.callType.isEmpty, call.callType != "personal", call.callType != "empty" {
                        // Only a place that is set up and that the call isn't in already.
                        if canShare { Button { model.askRefile(call, call.callType, choice: "shared") } label: { Text(verbatim: "File “\(kind)” to the team") } }
                        if canMakePrivate { Button { model.askRefile(call, call.callType, choice: "private") } label: { Text(verbatim: "File “\(kind)” privately") } }
                    }
                }
                Divider()
                Button("Delete call data…", role: .destructive) { removing = call }
                    .disabled(changing || model.actions.isFiling(call.id)
                              || [.recording, .filing, .waitingPart, .waitingOther].contains(call.state))
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("More for this call")
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .sheet(isPresented: $rerunning) { RedoSheet(folder: call.id, onKept: model.actions.fileAgain).id(call.id) }
        .sheet(isPresented: $fixingNames) { SpeakerNamesSheet(dir: call.id) }
        // The row itself opens the call: the review, or its folder while there is none yet.
        .contentShape(Rectangle())
        .onTapGesture {
            if canWatch { model.actions.openReview(call.id) }
            else if call.state != .recording { NSWorkspace.shared.activateFileViewerSelecting([call.id]) }
        }
        .help(canWatch ? "Click to watch with the transcript and coaching" : "")
    }
}

/// Home: the next meeting with someone else on it, with Join and its brief when it is written.
struct NextCallCard: View {
    @ObservedObject var model: MainModel
    let next: NextCall
    @ObservedObject private var context = BriefContext.shared
    @State private var editing = false

    private var canAddContext: Bool {
        switch next.brief {
        case .off, .none: return false
        case .later, .writing, .ready: return next.start > Date()
        }
    }

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "calendar").font(.title).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    // Its own clock: "in 25 min" counts down while the window sits open.
                    TimelineView(.periodic(from: .now, by: 20)) { ctx in
                        let until = next.until(now: ctx.date)
                        Text(verbatim: "Next call · \(next.when(now: ctx.date))" + (until.isEmpty ? "" : " (\(until))"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    // Calendar text: shown as written, never read as Markdown.
                    Text(verbatim: next.title.isEmpty ? "Meeting" : next.title).font(.headline).lineLimit(1).truncationMode(.tail)
                    if !next.who.isEmpty {
                        Text(verbatim: "With \(next.who)").font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                    if !next.briefLine.isEmpty {
                        Label(next.briefLine, systemImage: next.brief == .ready ? "doc.text.fill" : "doc.text")
                            .font(.caption).foregroundStyle(next.brief == .ready ? Color.green : Color.secondary)
                    }
                }
                Spacer(minLength: 8)
                if canAddContext {
                    Button(context.text(key: next.key, ids: next.ids, reader: AI.reader).isEmpty ? "Add context…" : "Edit context…") { editing = true }
                        .help("Tell the brief something the invite doesn't say, such as news or what you want from this call.")
                }
                if next.brief == .ready {
                    Button("View brief") { model.actions.showNextBrief() }
                        .help("Opens the brief in its card in the corner, left out of screen sharing. It also opens by itself when the call starts.")
                }
                if next.opening != nil {
                    Button(next.service.isEmpty ? "Join" : "Join \(next.service)") { model.actions.joinNextCall() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .sheet(isPresented: $editing) { BriefContextSheet(model: model, next: next) }
    }
}

/// What the owner wants the next meeting's brief to know (BriefContext).
struct BriefContextSheet: View {
    @ObservedObject var model: MainModel
    let next: NextCall
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    /// Who reads it, as shown here. The AI changed while this is open: Save waits for a new look.
    @State private var reader = AI.reader

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Context for this brief").font(.title3.bold())
            Text(verbatim: next.title.isEmpty ? "Meeting" : next.title).foregroundStyle(.secondary).lineLimit(1)
            TextEditor(text: $draft).font(.body).frame(height: 135).border(.separator)
                .accessibilityLabel("Context for this brief")
            Note("Goes to \(reader), for this meeting's brief only. The brief may repeat it. Filed notes can include the brief (Settings → After a call), but notes your team can read leave this one out. The text itself isn't kept: it goes once the meeting is under way, or when you quit.")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard reader == AI.reader else { reader = AI.reader; return }
                    model.actions.setBriefContext(draft, next)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 460)
        .onAppear { draft = BriefContext.shared.text(key: next.key, ids: next.ids, reader: reader) }
    }
}
