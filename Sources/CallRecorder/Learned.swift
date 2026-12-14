import SwiftUI

/// What Call Recorder has learned on this Mac, as pipeline/learned.py show says it: the voices it
/// keeps by name (those heard on one call so far too), the call types you picked for people, and
/// your email style. Counts and names only.
struct Learned: Equatable {
    struct Voice: Equatable, Identifiable {
        let name: String
        /// "calls" (learned from your calls), "teammate" (a teammate's own print, from your team's
        /// pages) or "heard" (named on one call so far: kept as a candidate).
        let from: String
        var id: String { name }
    }
    var ownerVoice = ""
    /// Days of calls kept towards an automatic print of your voice (none made yet).
    var ownerHeard = 0
    /// Whether your print goes on the pages this Mac files in the team database.
    var ownerShared = false
    var voices: [Voice] = []
    var hintPeople = 0
    var hintCompanies = 0
    var hintCalls = 0
    var emailStyle = false
    var emailPeople = 0

    /// The card's first line: where what is listed is kept. Your own voice print is the one part
    /// that can leave this Mac (on the pages it files in the team database), so that is said.
    static func whereKept(ownerShared: Bool) -> String {
        "Kept on this Mac, from your own calls and choices. Forget any part you don't want kept. "
            + (ownerShared
               ? "One part also leaves this Mac: your own voice print is written on the pages you file in your team's database, so your teammates' Macs know your voice (\"shareVoicePrint\": false in the settings file stops that)."
               : "One part can also leave this Mac: once your own voice print is confirmed, it is written on the pages you file in a team database, so teammates' Macs know your voice (\"shareVoicePrint\": false in the settings file stops that).")
    }

    /// The Voices row: what is kept about your own voice, then how many other people's and from where.
    var voicesLine: String {
        var line = ""
        if ownerVoice == "auto" { line = "Your voice, learned from your calls. " }
        else if ownerVoice == "enrolled" { line = "Your voice, from the sample you recorded. " }
        else if ownerHeard > 0 { line = "Your voice is being learned from your calls (no print made yet). " }
        if voices.isEmpty {
            line += "No one else's yet."
        } else {
            let calls = voices.filter { $0.from == "calls" }.count
            let mates = voices.filter { $0.from == "teammate" }.count
            let heard = voices.filter { $0.from == "heard" }.count
            var parts: [String] = []
            if calls > 0 { parts.append("\(calls) \(calls == 1 ? "person" : "people") from your calls") }
            if mates > 0 { parts.append("\(mates) teammate\(mates == 1 ? "" : "s") from your team's pages") }
            if heard > 0 { parts.append("\(heard) heard on one call so far") }
            line += parts.joined(separator: ", ") + "."
        }
        return line + " So the transcript says who spoke."
    }

    /// What is said after Forget on your own voice: what is gone, and what Forget can't reach.
    static func ownerForgotten(wasShared: Bool) -> String {
        "Your voice print is deleted from this Mac and isn't learned from your calls again; record a sample to set it yourself."
            + (wasShared ? " Pages already filed in your team's database still carry it, and teammates' Macs drop it 60 days after the last such page." : "")
    }

    static func parse(_ data: Data) -> Learned? {
        guard let line = data.split(separator: 0x0A).last,
              let j = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { return nil }
        var l = Learned()
        l.ownerVoice = ["auto", "enrolled"].contains(j["ownerVoice"] as? String ?? "") ? (j["ownerVoice"] as! String) : ""
        l.voices = ((j["voices"] as? [[String: Any]]) ?? []).prefix(200).compactMap { v -> Voice? in
            // The whole name (Forget passes it back); cut only where it is shown.
            guard let n = v["name"] as? String, !n.isEmpty, n.unicodeScalars.count <= 200 else { return nil }
            let from = v["from"] as? String ?? ""
            return Voice(name: n, from: ["teammate", "heard"].contains(from) ? from : "calls")
        }
        l.ownerHeard = max(0, min((j["ownerVoiceHeard"] as? Int) ?? 0, 99))
        l.ownerShared = (j["ownerVoiceShared"] as? Bool) ?? false
        let h = (j["typeHints"] as? [String: Any]) ?? [:]
        l.hintPeople = (h["people"] as? Int) ?? 0
        l.hintCompanies = (h["companies"] as? Int) ?? 0
        l.hintCalls = (h["calls"] as? Int) ?? 0
        let e = (j["emailStyle"] as? [String: Any]) ?? [:]
        l.emailStyle = (e["learned"] as? Bool) ?? false
        l.emailPeople = (e["people"] as? Int) ?? 0
        return l
    }
}

/// Settings → AI and updates: everything it has learned on this Mac, each part with Forget.
struct LearnedCard: View {
    @ObservedObject var model: MainModel
    @State private var showVoices = false
    @State private var voiceSearch = ""
    @State private var confirm: (args: [String], title: String, done: String)?

    private func row(_ title: String, _ detail: String, forget: (args: [String], title: String, done: String)?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Note(detail)
            }
            Spacer(minLength: 8)
            if let f = forget {
                Button("Forget…") { confirm = f }.controlSize(.small).disabled(model.forgetting)
            }
        }
    }

    var body: some View {
        Card {
            HStack(alignment: .firstTextBaseline) {
                Text("What it has learned").font(.headline)
                Spacer()
                if model.forgetting { ProgressView().controlSize(.small) }
            }
            Note(Learned.whereKept(ownerShared: model.learned?.ownerShared ?? false))
            if let l = model.learned {
                Divider()
                row("Voices", l.voicesLine,
                    forget: l.ownerVoice == "auto" || (l.ownerVoice.isEmpty && l.ownerHeard > 0)
                        ? (["forget-owner-voice"], "Forget your voice?", Learned.ownerForgotten(wasShared: l.ownerShared)) : nil)
                // Only voices it really knows are listed: those heard on one call (a candidate each,
                // dropped after 6 months unless heard on another day) are only counted, so the list
                // stays the people you talk to again, not everyone you ever met. A search past 8.
                let known = l.voices.filter { $0.from != "heard" }
                let heard = l.voices.count - known.count
                let q = voiceSearch.trimmingCharacters(in: .whitespaces)
                let shown = q.isEmpty ? known : known.filter { $0.name.localizedCaseInsensitiveContains(q) }
                if !known.isEmpty {
                    DisclosureGroup(isExpanded: $showVoices) {
                        VStack(alignment: .leading, spacing: 4) {
                            if known.count > 8 {
                                TextField("Search names", text: $voiceSearch).textFieldStyle(.roundedBorder).font(.callout)
                            }
                            ForEach(shown) { v in
                                HStack {
                                    // A name from a transcript or a teammate's page: shown as written.
                                    Text(verbatim: String(v.name.prefix(80))).font(.callout).lineLimit(1)
                                    Text(v.from == "teammate" ? "teammate" : "from your calls").font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Forget") {
                                        confirm = (["forget-voice", v.name], "Forget \(String(v.name.prefix(80)))'s voice?",
                                                   v.from == "teammate"
                                                    ? "Forgotten on this Mac. It comes back from your team's pages while they share it."
                                                    : "Forgotten. That voice isn't learned from your calls again.")
                                    }
                                    .buttonStyle(.link).controlSize(.small).disabled(model.forgetting)
                                }
                            }
                        }
                        .padding(.top, 4)
                    } label: { Text("People it knows by voice (\(known.count))").font(.callout) }
                    .padding(.leading, 4)
                }
                if heard > 0 {
                    Note("\(heard) more heard on one call only: not listed, and forgotten after 6 months unless they're on another call. It knows up to 20 people by voice: the ones heard most recently.")
                        .padding(.leading, 4)
                }
                Divider()
                let hints = l.hintPeople + l.hintCompanies
                row("Call types you picked",
                    hints == 0 ? "When you change a call's type, the next call with the same people gets a hint. Nothing yet."
                        : "From \(l.hintCalls) call\(l.hintCalls == 1 ? "" : "s") you changed: \(l.hintPeople) \(l.hintPeople == 1 ? "person" : "people")"
                          + (l.hintCompanies > 0 ? " and \(l.hintCompanies) compan\(l.hintCompanies == 1 ? "y" : "ies")" : "")
                          + ". A hint for the next call with them, never a rule.",
                    forget: hints > 0 ? (["forget-type-hints"], "Forget the call types you picked for people?",
                                         "Forgotten. Later changes are remembered again.") : nil)
                Divider()
                // Where Settings → After a call draws the learned text (Integrations, EmailStyleView).
                let styleShown = model.followUpOpenIn != "off" && model.emailStyleOn && model.emailStyleCanLearn
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Your email style").font(.body.weight(.medium))
                        Note(l.emailStyle
                             ? "Learned from your sent mail" + (l.emailPeople > 0 ? ", with how you write to \(l.emailPeople) \(l.emailPeople == 1 ? "person" : "people")" : "")
                               + (styleShown ? ". Shown under After a call → Follow-up email." : ". Not shown under After a call now: follow-up drafts, Email history or learning from your sent mail is off.")
                             : "Not learned. It is learned from your sent mail when Email history and follow-ups are on.")
                    }
                    Spacer(minLength: 8)
                    if l.emailStyle {
                        if styleShown { Button("Show") { model.openSettings(.after) }.controlSize(.small) }
                        Button("Forget…") { confirm = (["email-style"], "Forget your email style?", "") }
                            .controlSize(.small).disabled(model.savingStyle)
                    }
                }
            } else {
                Text(model.learnedNote.isEmpty ? "Reading…" : model.learnedNote).font(.callout).foregroundStyle(.secondary)
            }
            if model.learned != nil && !model.learnedNote.isEmpty { Note(model.learnedNote) }
            if model.learned != nil && !model.emailStyleNote.isEmpty { Note(model.emailStyleNote) }
        }
        .onAppear { model.emailStyleNote = ""; model.loadLearned() }
        .confirmationDialog(confirm?.title ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            if let c = confirm {
                Button("Forget", role: .destructive) {
                    // The email style is forgotten through email_style.py, like under Follow-up email.
                    if c.args == ["email-style"] { model.forgetEmailStyle() } else { model.forgetLearned(c.args, done: c.done) }
                    confirm = nil
                }
            }
            Button("Cancel", role: .cancel) { confirm = nil }
        }
    }
}
