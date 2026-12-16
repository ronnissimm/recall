import Foundation
import SwiftUI

extension Notification.Name {
    static let personSourcesChanged = Notification.Name("CallRecorder.personSourcesChanged")
}

struct LocalPersonSources: View {
    @State private var message = ""
    @State private var owner = Config.peek().calendarOwnerEmail
    @State private var snapshot = Config.peek().meetingPrepStatePath

    private struct Source {
        let name: String
        let flag: String
        let path: URL
        let directory: Bool

        var available: Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path.path, isDirectory: &isDirectory)
                && isDirectory.boolValue == directory
        }
    }

    private var sources: [Source] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            Source(name: "MsgVault email index", flag: "--msgvault-db",
                   path: home.appendingPathComponent(".msgvault/msgvault.db"), directory: false),
            Source(name: "WhatsApp local database", flag: "--whatsapp-db",
                   path: home.appendingPathComponent("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"), directory: false),
            Source(name: "Relationship profiles", flag: "--wiki-people-dir",
                   path: Config.supportDir.appendingPathComponent("people"), directory: true),
        ]
    }

    private var command: [String] {
        let python = Config.supportDir.appendingPathComponent("venv/bin/python")
        let script = URL(fileURLWithPath: Pipeline.script("person_context.py"))
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: script.path) else { return [] }
        var parts = [python.path, script.path]
        for source in sources where source.available {
            parts += [source.flag, source.path.path]
        }
        return parts.count > 2 ? parts : []
    }

    var body: some View {
        let saved = Config.peek().personContextCommand
        let detected = command
        VStack(alignment: .leading, spacing: 8) {
            Text("Meetings").font(.subheadline.bold())
            TextField("Exact calendar account email", text: $owner)
            TextField("Optional trusted meeting snapshot JSON path", text: $snapshot)
            Button("Save meeting sources") {
                if Config.set("calendarOwnerEmail", owner.trimmingCharacters(in: .whitespacesAndNewlines)),
                   Config.set("meetingPrepStatePath", snapshot.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    message = "Meeting sources saved."
                } else { message = "Could not save meeting sources." }
            }
            Text("Local sources for people").font(.subheadline.bold())
            Text("Selecting a person can read these sources on this Mac. The source status and dates appear on their profile. WhatsApp requires a verified identity in a profile under the app’s people folder.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(sources, id: \.flag) { source in
                HStack {
                    Image(systemName: source.available ? "checkmark.circle" : "circle.dotted")
                        .foregroundStyle(source.available ? .green : .secondary)
                    Text(source.name)
                    Spacer()
                    Text(source.available ? "Found on this Mac" : "Not found")
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            if saved == detected && !saved.isEmpty {
                Text("These detected sources are selected.").font(.caption).foregroundStyle(.secondary)
            } else if !saved.isEmpty {
                Text("A person source command is already saved. Choosing detected sources will replace it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Use detected local sources") {
                    UserDefaults.standard.set(Array(detected.dropFirst(2)), forKey: "selectedPersonSources")
                    NotificationCenter.default.post(name: .personSourcesChanged, object: nil)
                    message = "Saved. Open People and select a person to read their sources."
                }
                .buttonStyle(.borderedProminent)
                .disabled(detected.isEmpty || saved == detected)
                if !saved.isEmpty {
                    Button("Disconnect person sources") {
                        UserDefaults.standard.removeObject(forKey: "selectedPersonSources")
                        NotificationCenter.default.post(name: .personSourcesChanged, object: nil)
                        message = "Person source reads are off."
                    }
                }
            }
            if !sources.contains(where: { $0.available }) {
                Text("No local sources were found.").font(.caption).foregroundStyle(.secondary)
            } else if detected.isEmpty {
                Text("The local source helper or its Python environment is missing.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
