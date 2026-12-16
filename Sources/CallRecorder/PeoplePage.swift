import AppKit
import SwiftUI

struct PeoplePage: View {
    @ObservedObject var main: MainModel
    @ObservedObject var workspace: WorkspaceModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""

    private var people: [PersonIdentity] {
        guard !query.isEmpty else { return workspace.people }
        return workspace.people.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.email.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            list.frame(width: 270)
            Divider()
            ScrollView {
                if let person = workspace.selectedPerson { detail(person) }
                else { ContentUnavailableView("Select a person", systemImage: "person.crop.circle", description: Text("People from your calendar and recorded calls appear here.")) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(StudioPalette.canvas(colorScheme))
        .onAppear {
            let config = main.actions.config()
            workspace.refresh(root: main.folder, config: config)
            if let selected = workspace.selectedPerson {
                workspace.selectPerson(selected, command: config.personContextCommand)
            }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("People").font(.system(size: 30, weight: .semibold, design: .serif)).padding(.horizontal, 18).padding(.top, 22)
            TextField("Search people", text: $query).textFieldStyle(.roundedBorder).padding(.horizontal, 16)
            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(people, id: \.email) { person in
                        Button {
                            workspace.selectPerson(person, command: main.actions.config().personContextCommand)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(person.name.isEmpty ? person.email : person.name).font(.callout.weight(.semibold))
                                Text(person.email).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 10).fill(
                                workspace.selectedPerson?.email.caseInsensitiveCompare(person.email) == .orderedSame
                                ? WorkspaceStyle.paleBlue : .clear))
                        }
                        .buttonStyle(.plain).padding(.horizontal, 10)
                    }
                }
                .padding(.bottom, 18)
            }
        }
        .background(StudioPalette.surface(colorScheme))
    }

    private func detail(_ person: PersonIdentity) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top, spacing: 18) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 52)).foregroundStyle(WorkspaceStyle.blue)
                VStack(alignment: .leading, spacing: 5) {
                    Text(person.name.isEmpty ? person.email : person.name)
                        .font(.system(size: 32, weight: .semibold, design: .serif))
                    Text(person.email).foregroundStyle(.secondary).textSelection(.enabled)
                    if let role = workspace.personContext?.role, !role.isEmpty { Text(role) }
                    if let organisation = workspace.personContext?.organisation, !organisation.isEmpty {
                        Text(organisation).foregroundStyle(.secondary)
                    }
                }
            }

            if workspace.loadingPerson { ProgressView("Checking linked sources…") }
            else if let context = workspace.personContext {
                if let url = context.profileURL {
                    Button { NSWorkspace.shared.open(url) } label: {
                        Label("Open Wiki profile", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderedProminent).tint(WorkspaceStyle.blue)
                }
                if let summary = context.summary, !summary.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Profile").font(.headline)
                        Text(summary).textSelection(.enabled)
                    }
                }
                if let error = context.error, !error.isEmpty {
                    Text(error).font(.callout).foregroundStyle(.secondary)
                }
                if main.actions.config().personContextCommand.isEmpty {
                    Button("Choose local sources in Settings") { main.openSettings(.before) }
                        .buttonStyle(.link)
                }
                sourceStatus(context.coverage)
                conversations(context)
                possibleNotes(context.notes)
            }

            let related = workspace.meetings(with: person)
            if !related.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Meetings with this person").font(.headline)
                    ForEach(related) { meeting in
                        Button {
                            workspace.selectedMeetingID = meeting.id
                            main.page = .meetings
                        } label: {
                            HStack {
                                Text(meeting.title)
                                Spacer()
                                Text(meeting.start.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .frame(maxWidth: 850, alignment: .leading)
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sourceStatus(_ coverage: [PersonChannelCoverage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Source coverage").font(.headline)
            ForEach(Array(coverage.enumerated()), id: \.offset) { _, source in
                HStack {
                    Text(channelName(source.channel)).fontWeight(.medium)
                    Text(statusName(source.status, channel: source.channel)).foregroundStyle(.secondary)
                    Spacer()
                    if let checked = source.checkedAt {
                        Text("Checked \(checked.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let detail = source.detail, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func conversations(_ context: PersonContext) -> some View {
        let items = context.conversations
        let checked = context.coverage.contains {
            ($0.channel == .email || $0.channel == .whatsapp)
                && ![PersonSourceStatus.unavailable, .error].contains($0.status)
        }
        return VStack(alignment: .leading, spacing: 12) {
            Text("Recent conversations").font(.system(size: 25, weight: .semibold, design: .serif))
            if items.isEmpty {
                Text(checked ? "No conversations returned by the checked sources." : "No conversation source is available.")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Label(channelName(item.channel), systemImage: item.channel == .email ? "envelope" : "message")
                            .font(.callout.weight(.semibold))
                        Text(directionName(item.direction)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(item.at.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(item.snippet).textSelection(.enabled)
                    if let url = item.sourceURL {
                        Button("Open conversation") { NSWorkspace.shared.open(url) }.buttonStyle(.link)
                    } else if let id = item.sourceID, !id.isEmpty {
                        Text("Source: \(id)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            }
        }
    }

    @ViewBuilder private func possibleNotes(_ notes: [PersonNote]) -> some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Possible Apple Notes matches").font(.system(size: 25, weight: .semibold, design: .serif))
                Text("These are name matches in the local index. Check the note before treating it as this person's record.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(notes) { note in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(note.title).fontWeight(.medium)
                        if !note.snippet.isEmpty { Text(note.snippet).textSelection(.enabled) }
                        Text("Source: \(note.sourceID)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                }
            }
        }
    }

    private func channelName(_ channel: PersonChannel) -> String {
        switch channel { case .email: return "Email"; case .whatsapp: return "WhatsApp"; case .notes: return "Apple Notes" }
    }

    private func statusName(_ status: PersonSourceStatus, channel: PersonChannel) -> String {
        switch status {
        case .current: return channel == .email ? "Recent local index" : channel == .notes ? "Indexed candidates" : "Current"
        case .stale: return "Stale"
        case .noHit: return channel == .notes ? "No indexed name matches" : "No indexed messages"
        case .unavailable: return "Unavailable"
        case .error: return "Error"
        }
    }

    private func directionName(_ direction: PersonConversationDirection) -> String {
        switch direction { case .incoming: return "From them"; case .outgoing: return "From you"; case .unknown: return "Direction unknown" }
    }
}
