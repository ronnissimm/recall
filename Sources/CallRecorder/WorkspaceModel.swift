import Combine
import EventKit
import Foundation
import SwiftUI

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published private(set) var meetings: [MeetingEntry] = []
    @Published private(set) var loadingMeetings = false
    @Published private(set) var meetingPrepSnapshot: Date?
    @Published private(set) var meetingPrepError: String?
    @Published private(set) var loadingPerson = false
    @Published private(set) var personContext: PersonContext?
    @Published var selectedMeetingID: String?
    @Published var selectedPerson: PersonIdentity?
    @Published private(set) var monthsAhead = 1

    private var lastRead = Date.distantPast
    private var personRequest = UUID()
    private var sourceChanges: AnyCancellable?

    init() {
        sourceChanges = NotificationCenter.default.publisher(for: .personSourcesChanged)
            .sink { [weak self] _ in
                self?.personRequest = UUID()
                self?.selectedPerson = nil
                self?.personContext = nil
                self?.loadingPerson = false
            }
    }

    var selectedMeeting: MeetingEntry? {
        meetings.first { $0.id == selectedMeetingID }
    }

    var people: [PersonIdentity] {
        var byEmail: [String: PersonIdentity] = [:]
        for attendee in meetings.filter({ !$0.isPersonal }).flatMap(\.attendees) where !attendee.me {
            let email = attendee.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !email.isEmpty else { continue }
            if byEmail[email] == nil { byEmail[email] = PersonIdentity(name: attendee.name, email: email) }
        }
        return byEmail.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func refresh(root: URL, config: Config, force: Bool = false) {
        guard !loadingMeetings, force || Date().timeIntervalSince(lastRead) > 60 else { return }
        loadingMeetings = true
        let now = Date()
        let requestedMonths = monthsAhead
        let horizon = Calendar.current.date(byAdding: .month, value: requestedMonths, to: now) ?? now
        DispatchQueue.global(qos: .utility).async {
            let prep = MeetingPrepLoader.load(config: config, from: now.addingTimeInterval(-31 * 86400), through: horizon)
            let upcoming = prep?.meetings ?? MeetingLibrary.upcoming(from: MeetingJoin().workspaceEvents(
                ahead: horizon.timeIntervalSince(now), ownerEmail: config.calendarOwnerEmail, at: now))
            let recorded = MeetingLibrary.recorded(in: root, from: .distantPast, through: .distantFuture)
            let found = MeetingLibrary.reconcile(upcoming: upcoming, recorded: recorded)
            DispatchQueue.main.async {
                self.meetings = found
                self.meetingPrepSnapshot = prep?.snapshotAt
                self.meetingPrepError = prep?.error
                self.loadingMeetings = false
                self.lastRead = Date()
                if !self.meetings.contains(where: { $0.id == self.selectedMeetingID }) {
                    self.selectedMeetingID = self.meetings.first(where: { ($0.end ?? $0.start) > now })?.id
                        ?? self.meetings.first?.id
                }
                if self.monthsAhead != requestedMonths { self.refresh(root: root, config: config, force: true) }
            }
        }
    }

    func showLater(root: URL, config: Config) {
        monthsAhead += 1
        refresh(root: root, config: config, force: true)
    }

    func selectPerson(_ identity: PersonIdentity, command: [String]) {
        selectedPerson = identity
        personContext = nil
        loadingPerson = true
        let request = UUID()
        personRequest = request
        Task {
            guard personRequest == request else { return }
            let result = await PersonContextLoader.load(identity: identity, command: command)
            guard personRequest == request else { return }
            personContext = result
            loadingPerson = false
        }
    }

    func meetings(with identity: PersonIdentity) -> [MeetingEntry] {
        meetings.filter { entry in
            !entry.isPersonal && entry.attendees.contains {
                !$0.me && !$0.email.isEmpty && $0.email.caseInsensitiveCompare(identity.email) == .orderedSame
            }
        }
    }

    var calendarAccess: EKAuthorizationStatus { EKEventStore.authorizationStatus(for: .event) }
}
