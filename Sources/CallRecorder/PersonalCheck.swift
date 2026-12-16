import SwiftUI

/// Settings → After a call: before a call goes where others read it, look for personal things the
/// owner said (personalCheck: "ask" by default, "omit", false; personalTopics: what counts,
/// build_prompt.PERSONAL_TOPICS when empty).
struct PersonalCheckCard: View {
    static let defaultTopics = "health; family and relationships; personal money and salary; what you think of a colleague or another company; a job search or leaving; private plans"
    /// personalCheck: "ask" (true, the default), "omit", or "off" (false).
    @State private var mode = "ask"
    @State private var topics = ""
    @State private var note = ""

    var body: some View {
        Card {
            SettingRow(title: "Personal remarks",
                       detail: "Before a call goes where others read it (the team database, or a place marked Others can read it), \(AI.name) looks for personal things you or a teammate said. Ask me: a card quotes them, with Leave these out ticked. Always leave out: no card. Your own transcript stays whole.") {
                Picker("", selection: Binding(get: { mode }, set: { v in
                    let value: Any = v == "off" ? false : v
                    if Config.set("personalCheck", value) { mode = v; note = "" } else { note = "Couldn't save it: check the settings file." }
                })) {
                    Text("Ask me").tag("ask")
                    Text("Always leave out").tag("omit")
                    Text("Off").tag("off")
                }.labelsHidden().fixedSize()
            }
            if mode != "off" {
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
            let v = s["personalCheck"]
            mode = v as? String == "omit" ? "omit" : (v as? Bool == false ? "off" : "ask")
            topics = (s["personalTopics"] as? String) ?? ""
        }
    }

    private func save() {
        let t = String(topics.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))
        note = Config.set("personalTopics", t) ? "Saved" : "Couldn't save it: check the settings file."
    }
}
