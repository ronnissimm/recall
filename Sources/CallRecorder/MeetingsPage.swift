import AppKit
import SwiftUI

enum WorkspaceStyle {
    static let blue = Color(red: 0.13, green: 0.27, blue: 0.86)
    static let paleBlue = Color(red: 0.93, green: 0.95, blue: 1)
    static let amber = Color(red: 0.98, green: 0.91, blue: 0.74)
}

struct MeetingsPage: View {
    @ObservedObject var main: MainModel
    @ObservedObject var workspace: WorkspaceModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""

    private var upcoming: [MeetingEntry] { filtered.filter { ($0.end ?? $0.start) > Date() } }
    private var earlier: [MeetingEntry] { filtered.filter { ($0.end ?? $0.start) <= Date() } }
    private var filtered: [MeetingEntry] {
        guard !query.isEmpty else { return workspace.meetings }
        return workspace.meetings.filter { entry in
            entry.title.localizedCaseInsensitiveContains(query) || entry.attendees.contains {
                $0.name.localizedCaseInsensitiveContains(query) || $0.email.localizedCaseInsensitiveContains(query)
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            list
                .frame(width: 290)
            Divider()
            ScrollView {
                if let entry = workspace.selectedMeeting { detail(entry) }
                else if workspace.loadingMeetings { ProgressView("Loading meetings…").padding(32) }
                else { ContentUnavailableView("No meetings yet", systemImage: "calendar", description: Text("Calendar meetings and recorded calls appear here.")) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(StudioPalette.canvas(colorScheme))
        .onAppear { workspace.refresh(root: main.folder, config: main.actions.config()) }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            workspace.refresh(root: main.folder, config: main.actions.config())
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Meetings").font(.system(size: 30, weight: .semibold, design: .serif)).padding(.horizontal, 18).padding(.top, 22)
            TextField("Search meetings or people", text: $query)
                .textFieldStyle(.roundedBorder).padding(.horizontal, 16)
            if let error = workspace.meetingPrepError {
                Text(error).font(.caption).foregroundStyle(.orange).padding(.horizontal, 18)
            } else if let snapshot = workspace.meetingPrepSnapshot {
                Text("Meeting Prep snapshot: \(snapshot.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18)
            }
            if main.actions.config().meetingPrepStatePath.isEmpty,
               main.actions.config().calendarOwnerEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Set calendarOwnerEmail in settings to show your calendar meetings.")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18)
            }
            if main.actions.config().meetingPrepStatePath.isEmpty && workspace.calendarAccess != .fullAccess && upcoming.isEmpty {
                Text("Calendar access is unavailable. Recorded calls still appear below.")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    section("Upcoming and in progress", entries: upcoming)
                    Button("Show later meetings") { workspace.showLater(root: main.folder, config: main.actions.config()) }
                        .buttonStyle(.link).font(.caption).padding(.horizontal, 18).padding(.bottom, 12)
                    section("Earlier", entries: earlier)
                }
                .padding(.bottom, 18)
            }
        }
        .background(StudioPalette.surface(colorScheme))
    }

    private func section(_ title: String, entries: [MeetingEntry]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline).padding(.horizontal, 18).padding(.top, 10)
            if entries.isEmpty { Text("None shown").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18) }
            ForEach(entries) { entry in
                Button { workspace.selectedMeetingID = entry.id } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title).font(.callout.weight(.semibold)).lineLimit(2)
                        Text(entry.start.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        if let prep = entry.prep {
                            Label(prep.available && prep.accessVerified
                                  ? (entry.start > Date() ? "Brief available" : "Earlier prep brief")
                                  : "Prep record: \(prep.status)", systemImage: "doc.text.magnifyingglass")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if entry.isPersonal {
                            Label("Private", systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                        } else if entry.notes != nil {
                            Label("Notes", systemImage: "doc.text").font(.caption).foregroundStyle(WorkspaceStyle.blue)
                        } else if entry.callFolder != nil {
                            Label("Recording", systemImage: "waveform").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(workspace.selectedMeetingID == entry.id ? WorkspaceStyle.paleBlue : .clear))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
            }
        }
    }

    private func detail(_ entry: MeetingEntry) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(entry.title).font(.system(size: 32, weight: .semibold, design: .serif)).textSelection(.enabled)
                    Text(entry.start.formatted(date: .complete, time: .shortened)).foregroundStyle(.secondary)
                }
                Spacer()
                Text(entry.isPersonal ? "Private" : entry.start > Date() ? "Upcoming" : (entry.end ?? entry.start) > Date() ? "In progress" : "Past")
                    .font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill((entry.end ?? entry.start) > Date() ? WorkspaceStyle.amber : Color(nsColor: .controlBackgroundColor)))
            }
            if !entry.isPersonal && entry.attendees.contains(where: { !$0.me && !$0.email.isEmpty }) {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(Array(entry.attendees.enumerated()), id: \.offset) { _, attendee in
                            if !attendee.me && !attendee.email.isEmpty {
                                Button {
                                    workspace.selectPerson(PersonIdentity(name: attendee.name, email: attendee.email),
                                                           command: main.actions.config().personContextCommand)
                                    main.page = .people
                                } label: {
                                    Label(attendee.name.isEmpty ? attendee.email : attendee.name, systemImage: "person.crop.circle")
                                        .font(.callout).padding(.horizontal, 10).padding(.vertical, 6)
                                        .background(Capsule().fill(WorkspaceStyle.paleBlue))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            if (entry.end ?? entry.start) > Date() { upcomingDetail(entry) }
            else { pastDetail(entry) }
        }
        .frame(maxWidth: 760, alignment: .leading)
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func briefButton(_ pdf: URL) -> some View {
        Button {
            if let file = MeetingPrepLoader.briefPDF(pdf.path) { NSWorkspace.shared.open(file) }
        } label: { Label("Open snapshot brief", systemImage: "doc.text") }
    }

    private func upcomingDetail(_ entry: MeetingEntry) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if let url = entry.joinURL {
                Button { NSWorkspace.shared.open(url) } label: { Label("Join meeting", systemImage: "video") }
                    .buttonStyle(.borderedProminent).tint(WorkspaceStyle.blue)
            }
            Divider()
            Text("Brief").font(.system(size: 25, weight: .semibold, design: .serif))
            if let prep = entry.prep {
                if prep.available && prep.accessVerified, let pdf = prep.pdfURL {
                    briefButton(pdf)
                        .buttonStyle(.borderedProminent).tint(WorkspaceStyle.blue)
                } else {
                    Text("Meeting Prep status: \(prep.status). No readable PDF marked as verified is available in this snapshot.")
                        .foregroundStyle(.secondary)
                }
                if let observed = prep.observedAt {
                    Text("Calendar record checked \(observed.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Open a verified brief by selecting a local snapshot in Settings.").foregroundStyle(.secondary)
            }
            if entry.attendees.contains(where: { !$0.me && !$0.email.isEmpty }) {
                Text("Select a person above to see their linked profile and recent conversations.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func pastDetail(_ entry: MeetingEntry) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if let folder = entry.callFolder {
                HStack {
                    Button { main.actions.openReview(folder) } label: { Label("Watch recording", systemImage: "play.rectangle") }
                        .buttonStyle(.borderedProminent).tint(WorkspaceStyle.blue)
                    if let note = entry.noteURL {
                        Button(note.path.hasSuffix("Notes.app") ? "Open Notes app" : "Open saved note") { NSWorkspace.shared.open(note) }
                    }
                }
            }
            Divider()
            Text("Meeting notes").font(.system(size: 25, weight: .semibold, design: .serif))
            if let notes = entry.notes {
                if !notes.summary.isEmpty { Text(notes.summary).textSelection(.enabled) }
                noteSection("Subjects", items: notes.subjects)
                if !notes.actions.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Actions").font(.headline)
                        ForEach(Array(notes.actions.enumerated()), id: \.offset) { _, action in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(action.text).textSelection(.enabled)
                                Text([action.owner, action.due, action.seconds.map(timeLabel) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                noteSection("Follow-ups", items: notes.followups)
            } else {
                Text(entry.callFolder == nil ? "No recording is linked to this meeting." : "Notes are not ready for this recording.")
                    .foregroundStyle(.secondary)
            }
            if let prep = entry.prep, prep.available && prep.accessVerified, let pdf = prep.pdfURL {
                Divider()
                Text("Earlier prep brief").font(.system(size: 25, weight: .semibold, design: .serif))
                briefButton(pdf)
                    .buttonStyle(.link)
                Text("This brief was prepared before the meeting. It does not record what was said.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func noteSection(_ title: String, items: [MeetingEntry.TimedNote]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).fontWeight(.medium).textSelection(.enabled)
                        if !item.detail.isEmpty { Text(item.detail).textSelection(.enabled) }
                        if let seconds = item.seconds {
                            Text(timeLabel(seconds)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func timeLabel(_ seconds: Int) -> String {
        return String(format: "%02d:%02d in recording", seconds / 60, seconds % 60)
    }
}
