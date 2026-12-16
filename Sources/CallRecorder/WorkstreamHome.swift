import SwiftUI

struct WorkstreamHome: View {
    @ObservedObject var main: MainModel
    @State private var loading = false
    @State private var request = UUID()
    @State private var board = Workstreams.initial()
    @State private var index = WorkIndex(Workstreams(), [])
    @State private var selected: UUID?
    @State private var collapsed: Set<UUID> = []
    @State private var showArchived = false
    @State private var showActions = false
    @State private var editor: WorkstreamEditor.Mode?
    @State private var needsTemplate = true
    @State private var loadFailed = false
    @State private var error = ""
    private let url = Config.supportDir.appendingPathComponent("workstreams.json")

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if loadFailed {
                Label("Couldn’t read workstreams.json. Your saved choices are unchanged.", systemImage: "exclamationmark.triangle")
                Button("Try again", action: load)
            } else if needsTemplate {
                Text("Choose your starting areas").font(.headline)
                Text("You can edit all areas and workstreams later.")
                Button("Start with one area") { start(Workstreams(areas: [.init(name: "Work")])) }
                Button("Use seven investment team areas") { start(.initial()) }
            } else if let stream = board.streams.first(where: { $0.id == selected }) {
                detail(stream)
            } else {
                overview
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
        }
        .onAppear {
            load()
            refresh()
        }
        .onChange(of: main.calls) { _, _ in refresh() }
        .sheet(item: $editor) { mode in
            WorkstreamEditor(mode: mode, original: board, calls: index.calls, save: save)
        }
    }

    private func refresh() {
        let root = main.actions.config().recordingsURL
        let ticket = UUID()
        request = ticket
        loading = true
        DispatchQueue.global(qos: .utility).async {
            let calls = WorkCall.recorded(in: root)
            DispatchQueue.main.async {
                guard ticket == request else { return }
                index = WorkIndex(board, calls)
                if case .call(let key) = editor, !calls.contains(where: { $0.workKey == key }) { editor = nil }
                loading = false
            }
        }
    }

    private func load() {
        do {
            needsTemplate = !FileManager.default.fileExists(atPath: url.path)
            if !needsTemplate { board = try Workstreams.read(url) }
            index = WorkIndex(board, index.calls)
            loadFailed = false
        } catch { loadFailed = true }
    }

    private func start(_ initial: Workstreams) {
        do {
            try save(initial)
            needsTemplate = false
        } catch { self.error = error.localizedDescription }
    }

    private func save(_ updated: Workstreams) throws {
        try updated.save(url)
        board = updated
        index = WorkIndex(updated, index.calls)
        error = ""
    }

    private func open(_ entry: WorkCall) {
        main.actions.openReview(entry.callFolder)
    }

    @ViewBuilder private var overview: some View {
        let openCount = index.calls.reduce(0) { $0 + pending($1) }
        HStack {
            if loading { ProgressView().controlSize(.small) }
            Button {
                showActions.toggle()
            } label: {
                Label("\(openCount) open actions", systemImage: showActions ? "chevron.down" : "checklist")
                    .font(.headline)
            }.buttonStyle(.borderless).disabled(openCount == 0)
            Spacer()
            Button("Edit areas") { editor = .areas }
            Button("New workstream") { editor = .stream(.init(area: board.areas[0].id, name: "")) }
                .buttonStyle(.borderedProminent)
        }
        if showActions && openCount > 0 {
            Card(tint: Color.green) {
                ForEach(index.calls.filter { pending($0) > 0 }) { call in
                    callLink(call)
                    ForEach(Array((call.notes?.actions ?? []).enumerated()), id: \.offset) { _, action in
                        if !action.text.isEmpty && !board.completed.contains(call.actionKey(action)) {
                            actionRow(call, action)
                        }
                    }
                }
            }
        }
        if !index.unassigned.isEmpty {
            DisclosureGroup("Calls to organise (\(index.unassigned.count))") {
                ForEach(index.unassigned) { call in callLink(call) }
            }
        }
        if !index.calls.isEmpty {
            DisclosureGroup("Manage call links") {
                ForEach(index.calls) { call in callLink(call) }
            }
        } else if !loading {
            Note("Work calls appear here after filing. Add a workstream or edit the areas below.")
        }
        ForEach(board.areas) { area in areaCard(area) }
        HStack {
            Toggle("Show archived", isOn: $showArchived)
            Spacer()
            Button("Refresh", action: refresh)
        }
    }

    private func areaCard(_ area: Workstreams.Area) -> some View {
        let streams = board.streams.filter { $0.area == area.id && (showArchived || !$0.archived) }
            .sorted { left, right in
                if left.pinned != right.pinned { return left.pinned }
                return (index.byStream[left.id]?.first?.start ?? .distantPast) >
                    (index.byStream[right.id]?.first?.start ?? .distantPast)
            }
        let active = streams.filter { index.byStream[$0.id] != nil || $0.pinned || $0.archived || $0.types.isEmpty && $0.phrases.isEmpty }
        return Card {
            HStack {
                Button {
                    if !collapsed.insert(area.id).inserted { collapsed.remove(area.id) }
                } label: {
                    Label(area.name, systemImage: collapsed.contains(area.id) ? "chevron.right" : "chevron.down")
                        .font(.title3.weight(.semibold))
                }.buttonStyle(.plain)
                Spacer()
                Button { editor = .stream(.init(area: area.id, name: "")) } label: {
                    Image(systemName: "plus.circle")
                }.buttonStyle(.borderless).accessibilityLabel("Add workstream to \(area.name)")
            }
            if !collapsed.contains(area.id) {
                ForEach(active) { stream in streamRow(stream) }
                let unused = streams.filter { !active.contains($0) }
                if !unused.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(unused) { stream in
                                Button(stream.name) { selected = stream.id }
                                    .font(.callout).buttonStyle(.borderless)
                                    .padding(.horizontal, 9).padding(.vertical, 4)
                                    .background(Color.accentColor.opacity(0.1), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                                    .help("No linked calls yet. Open to edit matching rules or link a call.")
                            }
                        }
                    }
                } else if streams.isEmpty { Note("Use + to add a workstream.") }
            }
        }
    }

    private func streamRow(_ stream: Workstreams.Stream) -> some View {
        let history = index.byStream[stream.id] ?? []
        let count = history.reduce(0) { $0 + pending($1) }
        return Button { selected = stream.id } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if stream.pinned { Image(systemName: "pin.fill") }
                        Text(stream.name).font(.headline).foregroundStyle(Color.primary)
                        if stream.archived { Text("Archived").font(.caption) }
                    }
                    if let last = history.first {
                        Text(last.title).lineLimit(2).foregroundStyle(.secondary)
                        Text(last.start, style: .date).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if count > 0 {
                    Text("\(count) open").font(.callout.weight(.medium)).padding(.horizontal, 9).padding(.vertical, 4)
                        .foregroundStyle(Color.green).background(Color.green.opacity(0.12), in: Capsule())
                }
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.contentShape(Rectangle()).padding(.vertical, 4)
        }.buttonStyle(.plain)
    }

    private func pending(_ call: WorkCall) -> Int {
        call.notes?.actions.filter { !$0.text.isEmpty && !board.completed.contains(call.actionKey($0)) }.count ?? 0
    }

    private func callLink(_ call: WorkCall) -> some View {
        HStack {
            Button(call.title) { open(call) }.buttonStyle(.link).multilineTextAlignment(.leading)
            Spacer()
            Text(call.start, style: .date).font(.caption).foregroundStyle(.secondary)
            Button("Organise") { editor = .call(call.workKey) }
        }.padding(.vertical, 4)
    }

    @ViewBuilder private func detail(_ stream: Workstreams.Stream) -> some View {
        let history = index.byStream[stream.id] ?? []
        HStack {
            Button { selected = nil } label: { Label("All workstreams", systemImage: "chevron.left") }
            Spacer()
            Button("Edit workstream") { editor = .stream(stream) }
        }
        Text(stream.name).font(.title.bold())
        if let latest = history.first {
            Card(tint: Color.green) {
                Text("Latest update").font(.headline)
                if let summary = latest.notes?.summary, !summary.isEmpty { Text(summary).textSelection(.enabled) }
                callLink(latest)
            }
            Text("Calls and actions").font(.title3.bold())
            ForEach(history) { call in
                Card {
                    callLink(call)
                    ForEach(Array((call.notes?.actions ?? []).enumerated()), id: \.offset) { _, action in
                        if !action.text.isEmpty { actionRow(call, action) }
                    }
                }
            }
        } else {
            Note("Link a call here or add phrases in Edit workstream to match future calls.")
        }
        DisclosureGroup("Link a call") {
            ForEach(index.calls) { call in callLink(call) }
        }
    }

    private func actionRow(_ call: WorkCall, _ action: WorkCall.Action) -> some View {
        let key = call.actionKey(action)
        return Toggle(isOn: Binding(get: { board.completed.contains(key) }, set: { done in
            var updated = board
            if done { updated.completed.insert(key) } else { updated.completed.remove(key) }
            do { try save(updated) } catch { self.error = "Couldn’t save the action. Try again." }
        })) {
            VStack(alignment: .leading) {
                Text(action.text).strikethrough(board.completed.contains(key))
                Text([action.owner, action.due].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.toggleStyle(.checkbox)
    }
}
