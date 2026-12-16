import SwiftUI

struct LocalModelSettings: View {
    @ObservedObject var model: MainModel
    @State private var endpoint = ""
    @State private var modelID = ""
    @State private var loaded = false
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let config = Config.peek()
            if config.llmBackend.isEmpty {
                Toggle("Allow external AI and connected services", isOn: Binding(
                    get: { ExternalAccess.approved() },
                    set: { allowed in
                        if Config.set("externalAccessApproved", allowed) {
                            reload()
                            note = allowed ? "External processing is enabled." : "External processing is paused."
                        } else { note = "The settings file could not be saved." }
                    }))
                Text("Claude or Codex may receive transcripts and meeting details. Enabling access can resume automatic processing of waiting calls. This switch does not control updates or other apps.")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
            }
            Text("Local model for call notes").font(.subheadline.bold())
            if ExternalAccess.localModelConfigured() {
                Text("Selected: \(config.localModelID) at \(config.openaiBaseUrl). Connection has not been checked.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Request one structured response instead of tool calls", isOn: Binding(
                    get: { config.structuredLocalCalls },
                    set: { enabled in
                        if Config.set("structuredLocalCalls", enabled) {
                            model.actions.settingsChanged()
                            note = enabled ? "Structured output selected." : "Tool calls selected."
                        } else { note = "Could not save settings." }
                    }))
                Toggle("Automatically process finished and waiting calls", isOn: Binding(
                    get: { config.autoProcess },
                    set: { updateAutomation($0) }))
            } else if config.llmBackend == "openai" {
                Text("The saved direct API settings are incomplete. Call processing is held.")
                    .font(.callout).foregroundStyle(.orange)
            } else {
                Text("No local model is selected.").font(.callout).foregroundStyle(.secondary)
            }
            Text("LM Studio or Ollama can write call notes and live explanations through a loopback OpenAI-compatible service. Call Recorder saves the resulting notes in the call folder. Check the service's own data handling before using it.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("LM Studio address") { endpoint = "http://127.0.0.1:1234/v1"; modelID = "" }
                Button("Ollama address") { endpoint = "http://127.0.0.1:11434/v1"; modelID = "" }
            }
            TextField("Endpoint, for example http://127.0.0.1:1234/v1", text: $endpoint)
                .textFieldStyle(.roundedBorder)
            TextField("Model ID shown by your local server", text: $modelID)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Use this local model") { save() }.buttonStyle(.borderedProminent)
                if config.llmBackend == "openai" {
                    Button("Use Claude or Codex instead") {
                        if Config.setMany(["llmBackend": "", "externalAccessApproved": false,
                                           "autoProcess": false]) {
                            reload()
                            note = "Allow external AI above to use Claude or Codex. Automatic processing is off."
                        } else { note = "The settings file could not be saved." }
                    }
                }
            }
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
            Text("Saving selects this endpoint for call notes and live Explain. Saving switches off external AI and automatic processing.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear {
            guard !loaded else { return }
            let config = Config.peek()
            endpoint = config.openaiBaseUrl
            modelID = ExternalAccess.validLoopbackEndpoint(config.openaiBaseUrl) ? config.localModelID : ""
            loaded = true
        }
    }

    private func reload() {
        model.actions.settingsChanged()
        model.cancelCheck()
        model.runCheck()
    }

    private func updateAutomation(_ process: Bool) {
        let saved = Config.setMany(["autoProcess": process])
        if saved { model.actions.settingsChanged() }
        note = saved ? (process ? "Processing is on." : "Automatic processing is off.") : "Could not save settings."
    }

    private func save() {
        let base = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ExternalAccess.validLoopbackEndpoint(base) else {
            note = "Enter an explicit 127.0.0.1 or [::1] address with a port and /v1 path."
            return
        }
        guard !model.isEmpty else { note = "Enter the model ID provided by your local server."; return }
        let saved = Config.setMany(["llmBackend": "openai", "openaiBaseUrl": base,
                                    "localModelID": model, "directApiLocalOnly": true,
                                    "externalAccessApproved": false, "autoProcess": false])
        if saved { reload() }
        note = saved ? "Local route saved. Connection has not been checked." : "The settings file could not be saved."
    }
}
