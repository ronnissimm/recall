import SwiftUI

struct RecordingStorageDetail: View {
    let folder: URL
    @State private var available: Int64?

    var body: some View {
        let config = Config.peek()
        let limits = RecordingSpace(warningMB: config.recordingWarningMB, reserveMB: config.recordingReserveMB)
        let free = available.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) + " free" } ?? "Space unavailable"
        VStack(alignment: .leading, spacing: 6) {
            Label(free, systemImage: "externaldrive").font(.headline)
                .foregroundStyle(limits.level(availableBytes: available) == .normal ? Color.primary : .orange)
            MediaEncryptionSettings()
            Text("Warn at \(limits.warningMB) MB. Stop recording at \(limits.reserveMB) MB. To archive a completed call, choose Encrypted archive from its menu on Home.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .task(id: folder) {
            let root = folder
            while !Task.isCancelled {
                let bytes = await Task.detached { RecordingSpace.availableBytes(at: root) }.value
                if Task.isCancelled { return }
                available = bytes
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}

struct ArchiveSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: MainModel
    let source: URL
    @State private var destination: URL?
    @State private var password = ""
    @State private var confirm = ""
    @State private var running = false
    @State private var result: URL?
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Encrypted archive", systemImage: "lock.doc").font(.title2.bold())
            Text(source.lastPathComponent).font(.headline).textSelection(.enabled)
            if let result {
                Label("Archive verified", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                Text(result.path).textSelection(.enabled)
                Text("Your original is still here. Open the disk image with your passphrase and check that it contains the latest versions of your files before removing the original in Finder. Removing it also removes local playback and history for this call.")
                HStack {
                    Button("Show archive") { NSWorkspace.shared.activateFileViewerSelecting([result]) }
                    Button("Show original") { NSWorkspace.shared.activateFileViewerSelecting([source]) }
                }
            } else if running {
                ProgressView("Encrypting and checking every file…")
                Text("Keep Call Recorder open and the destination connected.").foregroundStyle(.secondary)
            } else {
                Text("Save this call folder, including its media and notes, as an AES-256 encrypted disk image. Choose a mounted shared drive or another folder. The original stays in its current folder.")
                Button("Choose destination…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK { destination = panel.url }
                }
                if let destination { Text(destination.path).font(.callout).textSelection(.enabled) }
                SecureField("Archive passphrase", text: $password)
                SecureField("Repeat passphrase", text: $confirm)
                Text("Use at least 16 non-space characters with 8 different characters. Store the passphrase separately. Call Recorder cannot recover it.").font(.callout).foregroundStyle(.secondary)
                if !confirm.isEmpty && !matches { Text("The passphrases differ.").foregroundStyle(.orange) }
                if !message.isEmpty { Text(message).foregroundStyle(.red) }
            }
            if !running {
                HStack {
                    Spacer()
                    Button(result == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    if result == nil {
                        Button("Encrypt and verify") { start() }.buttonStyle(.borderedProminent)
                            .disabled(destination == nil || !matches || !CallArchive.validPassphrase(password))
                    }
                }
            }
        }
        .padding(24).frame(width: 480).fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(running)
    }

    private var matches: Bool { CallArchive.passphrasesMatch(password, confirm) }

    private func start() {
        guard !running, let destination, matches else { return }
        let marks = CallMarkers(source)
        guard !model.now.recording, !model.actions.isFiling(source), !model.refiling.contains(source),
              !model.refilingElsewhere.contains(source), !marks.has(".deliver-pending"),
              CallState.of(source).isFiled else {
            message = "Wait for recording, filing and pending delivery to finish."
            return
        }
        let secret = password
        password = ""
        confirm = ""
        running = true
        Task {
            defer { running = false }
            do {
                result = try await CallArchive.create(source: source, destination: destination, passphrase: secret)
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
