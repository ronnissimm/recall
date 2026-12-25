import SwiftUI

enum RemovalMode: String, CaseIterable {
    case recording = "Delete the recording and screenshots"
    case summary = "Keep notes and results, remove recordings, screenshots, transcripts and briefs"
    case forget = "Delete the entire call folder"
    case custom = "Choose what to delete"

    static let categories = [
        ("media", "Audio and video"),
        ("screens", "Screenshots"),
        ("transcript", "Transcript"),
        ("summary", "Summary and notes"),
        ("brief", "Meeting brief")
    ]

    func selections(custom: Set<String>) -> Set<String> {
        let available = Set(Self.categories.map { $0.0 })
        switch self {
        case .recording: return ["media", "screens"]
        case .summary: return ["media", "screens", "transcript", "brief"]
        case .forget: return available.union(["forget"])
        case .custom: return available.intersection(custom)
        }
    }
}

struct RemovalSheet: View {
    let call: CallItem
    @Environment(\.dismiss) private var dismiss
    @State private var mode = RemovalMode.recording
    @State private var custom: Set<String> = []
    @State private var busy = false
    @State private var failure: String?
    @State private var stage = Stage.choose

    private enum Stage {
        case choose
        case confirm(DeletionReport, Set<String>)
        case complete(DeletionReport)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Delete call data").font(.title2.bold())
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: call.title).font(.headline).lineLimit(2)
                Text(verbatim: call.subtitle).foregroundStyle(.secondary)
            }
            Text("Deletes files on this Mac, for good: they don’t go to the Trash.")
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            switch stage {
            case .choose:
                Picker("What to delete", selection: $mode) {
                    ForEach(RemovalMode.allCases, id: \.self) { Text($0.rawValue).fixedSize(horizontal: false, vertical: true).tag($0) }
                }
                .pickerStyle(.radioGroup).labelsHidden()
                if mode == .custom {
                    VStack(alignment: .leading) {
                        ForEach(RemovalMode.categories, id: \.0) { item in
                            Toggle(item.1, isOn: Binding(
                                get: { custom.contains(item.0) },
                                set: { selected in
                                    if selected { custom.insert(item.0) }
                                    else { custom.remove(item.0) }
                                }))
                        }
                    }
                    .padding(.leading, 22)
                }
            case .confirm(let report, _):
                details(report)
                copies
                Text("Delete these files permanently? You cannot undo this.").font(.headline)
            case .complete(let report):
                details(report)
                copies
            }
            if let failure {
                Text(verbatim: failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                switch stage {
                case .choose:
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    let keys = mode.selections(custom: custom)
                    Button("Preview deletion") { run(keys) }.disabled(keys.isEmpty)
                case .confirm(let report, let keys):
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Back") { stage = .choose }
                    Button("Delete permanently", role: .destructive) { run(keys, token: report.token) }
                case .complete:
                    Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .padding(24).frame(width: 510)
    }

    /// Where the call's notes stay, to delete them there by hand.
    @ViewBuilder private var copies: some View {
        if call.notion != nil || call.note != nil {
            HStack(spacing: 10) {
                Text("Its notes also stay here:").foregroundStyle(.secondary)
                if let n = call.notion { Link("Notion page", destination: n) }
                if let n = call.note { Link("Your note", destination: n) }
            }
        }
    }

    private func details(_ report: DeletionReport) -> some View {
        ScrollView {
            Text(verbatim: report.lines.joined(separator: "\n"))
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
        .frame(height: 190)
    }

    private func run(_ keys: Set<String>, token: String? = nil) {
        guard !busy else { return }
        busy = true
        failure = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                let report = try await DeletionBridge.run(folder: call.id, selections: keys, token: token)
                if token != nil {
                    stage = .complete(report)
                } else if report.token.isEmpty || report.lines.isEmpty {
                    failure = "No deletion preview is available for this selection."
                } else {
                    stage = .confirm(report, keys)
                }
            } catch {
                stage = .choose
                failure = error.localizedDescription
            }
        }
    }
}
