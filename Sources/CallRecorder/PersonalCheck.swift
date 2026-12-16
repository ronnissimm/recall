import SwiftUI

/// Settings → After a call: before a call goes to the team database, look for personal things the
/// owner said (personalCheck, on by default; personalTopics: what counts, build_prompt.PERSONAL_TOPICS
/// when empty). One found asks: Leave them out, Share as is, or Keep private.
struct PersonalCheckCard: View {
    static let defaultTopics = "your own or your family's health, family or relationships, personal money, a job search or leaving, and what you think of a named colleague"
    @State private var on = true
    @State private var topics = ""
    @State private var note = ""

    var body: some View {
        Card {
            SettingRow(title: "Check for personal remarks",
                       detail: "Before a call goes to your team, \(AI.name) looks for personal things you said. If it finds any, you choose: leave them out, share as is, or keep the call private.") {
                Toggle("", isOn: Binding(get: { on }, set: { v in
                    if Config.set("personalCheck", v) { on = v; note = "" } else { note = "Couldn't save it: check the settings file." }
                })).toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            if on {
                Text("What counts as personal").font(.callout.weight(.medium))
                TextField(Self.defaultTopics, text: $topics, axis: .vertical).lineLimit(2...4)
                    .onSubmit(save)
                HStack {
                    Button("Save") { save() }.controlSize(.small)
                    Button("Use the default") { topics = ""; save() }.controlSize(.small)
                    if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .onAppear {
            let s = Config.peekKeys() ?? [:]
            on = (s["personalCheck"] as? Bool) ?? true
            topics = (s["personalTopics"] as? String) ?? ""
        }
    }

    private func save() {
        let t = String(topics.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))
        note = Config.set("personalTopics", t) ? "Saved" : "Couldn't save it: check the settings file."
    }
}
