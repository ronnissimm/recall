import SwiftUI

struct WorkstreamEditor: View {
    enum Mode: Identifiable {
        case areas, stream(Workstreams.Stream), call(String)
        var id: String {
            switch self {
            case .areas: return "areas"
            case .stream(let stream): return stream.id.uuidString
            case .call(let key): return key
            }
        }
    }

    let mode: Mode
    let original: Workstreams
    let calls: [WorkCall]
    let save: (Workstreams) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Workstreams
    @State private var stream: Workstreams.Stream
    @State private var phrases: String
    @State private var mergeTarget: UUID?
    @State private var confirmation = false
    @State private var message = ""

    init(mode: Mode, original: Workstreams, calls: [WorkCall], save: @escaping (Workstreams) throws -> Void) {
        self.mode = mode
        self.original = original
        self.calls = calls
        self.save = save
        _draft = State(initialValue: original)
        var value = Workstreams.Stream(area: original.areas[0].id, name: "")
        if case .stream(let existing) = mode { value = existing }
        _stream = State(initialValue: value)
        _phrases = State(initialValue: value.phrases.joined(separator: ", "))
    }

    private var call: WorkCall? {
        guard case .call(let key) = mode else { return nil }
        return calls.first { $0.workKey == key }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch mode {
                    case .areas: areas
                    case .stream: streamFields
                    case .call:
                        if let call { links(call) }
                        else { Text("This call is no longer available.") }
                    }
                }.padding(4)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(mergeTarget == nil ? "Save" : "Merge…") {
                    if mergeTarget != nil { confirmation = true } else { commit() }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 480, height: 480)
        .confirmationDialog("Merge into the selected workstream? This combines the matching rules and links and removes the original workstream.",
                            isPresented: $confirmation, titleVisibility: .visible) {
            Button("Merge workstreams", role: .destructive) { commit() }
        }
    }

    private var areas: some View {
        Group {
            Text("Edit areas").font(.title2.bold())
            Note("Move workstreams out of an area before removing it.")
            ForEach($draft.areas) { $area in
                HStack {
                    TextField("Area name", text: $area.name)
                    Button {
                        if let i = draft.areas.firstIndex(where: { $0.id == area.id }), i > 0 {
                            draft.areas.swapAt(i, i - 1)
                        }
                    } label: { Image(systemName: "arrow.up") }
                    .disabled(area.id == draft.areas.first?.id).accessibilityLabel("Move up")
                    Button {
                        let id = area.id
                        draft.areas.removeAll { $0.id == id }
                    } label: { Image(systemName: "minus.circle") }
                    .disabled(draft.areas.count == 1 || draft.streams.contains { $0.area == area.id })
                    .accessibilityLabel("Remove empty area")
                }
            }
            Button("Add area") { draft.areas.append(.init(name: "")) }
        }
    }

    private var streamFields: some View {
        Group {
            Text("Workstream").font(.title2.bold())
            TextField("Workstream name", text: $stream.name)
            Picker("Area", selection: $stream.area) {
                ForEach(draft.areas) { area in Text(area.name).tag(area.id) }
            }
            TextField("Matching phrases, separated by commas", text: $phrases)
            Note("Matches whole phrases in a call title or subject. Manual links take priority.")
            ForEach(stream.types.sorted(), id: \.self) { type in
                Toggle("Also match call type: " + type, isOn: Binding(
                    get: { !stream.disabledTypes.contains(type) },
                    set: { on in
                        if on { stream.disabledTypes.remove(type) } else { stream.disabledTypes.insert(type) }
                    }))
            }
            Toggle("Pin to top of area", isOn: $stream.pinned)
            if draft.streams.contains(where: { $0.id == stream.id }) {
                Toggle("Archive", isOn: $stream.archived)
                Picker("Merge into", selection: $mergeTarget) {
                    Text("Keep separate").tag(nil as UUID?)
                    ForEach(draft.streams.filter { $0.id != stream.id && !$0.archived }) { target in
                        Text(target.name).tag(Optional(target.id))
                    }
                }
            }
        }
    }

    @ViewBuilder private func links(_ call: WorkCall) -> some View {
        Text(call.title).font(.title2.bold())
        Note("Select all relevant workstreams. Changes here override automatic matches.")
        HStack {
            Button("Use automatic matches") { draft.links[call.workKey] = nil }
        }
        ForEach(draft.areas) { area in
            Text(area.name).font(.headline)
            ForEach(draft.streams.filter { $0.area == area.id }) { option in
                Toggle(option.name + (option.archived ? " (archived)" : ""), isOn: Binding(
                    get: { draft.assignments(for: call).contains(option.id) },
                    set: { on in
                        var ids = draft.assignments(for: call)
                        if on { ids.insert(option.id) } else { ids.remove(option.id) }
                        draft.links[call.workKey] = ids
                    }))
            }
        }
    }

    private func commit() {
        var value = draft
        switch mode {
        case .areas:
            for i in value.areas.indices {
                value.areas[i].name = value.areas[i].name.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        case .stream:
            var updated = stream
            updated.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.phrases = phrases.components(separatedBy: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            if let i = value.streams.firstIndex(where: { $0.id == updated.id }) {
                if updated.archived && !value.streams[i].archived && mergeTarget == nil {
                    updated.archivedCalls = Set(calls.filter { original.assignments(for: $0).contains(updated.id) }.map(\.workKey))
                } else if !updated.archived && value.streams[i].archived {
                    updated.archivedCalls = []
                }
                value.streams[i] = updated
                if let mergeTarget { value.merge(updated.id, into: mergeTarget) }
            } else { value.streams.append(updated) }
        case .call:
            guard call != nil else { return }
        }
        for names in [value.areas.map(\.name), value.streams.map(\.name)] {
            guard !names.contains(""), Set(names.map { $0.lowercased() }).count == names.count else {
                message = "Enter a different, non-empty name for each item."
                return
            }
        }
        do {
            try save(value)
            dismiss()
        } catch { message = "Couldn’t save these changes. Try again." }
    }
}
