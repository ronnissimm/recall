import SwiftUI

struct AppleNotesOptions: Identifiable, Equatable {
    let id: String
    let account: String?
    let folder: String
    let include: [String]

    private init?(_ name: String, _ destination: [String: Any]) {
        guard destination["type"] as? String == "apple-notes",
              destination["account"] == nil || destination["account"] is String,
              let folder = destination["folder"] as? String ?? (destination["folder"] == nil ? "Calls" : nil) else { return nil }
        id = name
        account = destination["account"] as? String
        self.folder = folder
        if destination["include"] == nil || destination["include"] is NSNull {
            include = ["summary", "feedback", "screens"] // deliver.DEFAULT_INCLUDE
        } else {
            guard let parts = destination["include"] as? [String] else { return nil }
            include = parts
        }
    }

    static func load(from file: URL = Config.fileURL) -> [Self] {
        guard let data = try? Data(contentsOf: file),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let destinations = settings["destinations"] as? [String: [String: Any]] else { return [] }
        return destinations.compactMap { Self($0.key, $0.value) }.sorted { $0.id < $1.id }
    }

    func set(_ part: String, enabled: Bool, in file: URL = Config.fileURL) -> Bool {
        // A stale switch must never widen sharing after a destination has changed.
        let lock = file.deletingLastPathComponent().appendingPathComponent("config.lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, ["transcript", "screens"].contains(part),
              let data = try? Data(contentsOf: file),
              var settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var destinations = settings["destinations"] as? [String: [String: Any]],
              var destination = destinations[id], Self(id, destination) == self else { return false }
        var parts = include.filter { $0 != part }
        if enabled { parts.append(part) }
        destination["include"] = parts
        destinations[id] = destination
        settings["destinations"] = destinations
        guard let updated = try? JSONSerialization.data(withJSONObject: settings,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return false }
        return PrivateFile.write(updated, to: file)
    }
}

struct AppleNotesOptionsCard: View {
    @State private var destinations: [AppleNotesOptions] = []
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(destinations) { destination in
                Card {
                    Text(verbatim: "Apple Notes · \(destination.id)").font(.headline)
                    Text(verbatim: "\(destination.account ?? "Default account") › \(destination.folder)").font(.callout)
                    Note("Anyone with access to this folder can read what you include when a call is filed here. Existing notes stay as they are until refiled.")
                    option("Full transcript", "transcript", destination)
                    option("Key screenshots", "screens", destination)
                    Note("Screenshots also require Key screenshots in Recording and an AI that can see images.")
                }
            }
        }
        .onAppear { destinations = AppleNotesOptions.load() }
        .alert("Couldn’t save this change. Check the destination and try again.", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func option(_ title: String, _ part: String, _ destination: AppleNotesOptions) -> some View {
        Toggle(title, isOn: Binding(get: { destination.include.contains(part) }, set: { value in
            failed = !destination.set(part, enabled: value)
            destinations = AppleNotesOptions.load()
        })).toggleStyle(.switch).controlSize(.small)
    }
}
