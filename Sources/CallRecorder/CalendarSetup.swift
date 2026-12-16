import AppKit
import SwiftUI

/// Settings → Before a call → Your calendar: the three ways Call Recorder can read the owner's
/// meetings, side by side, each with its state and one button. One is enough:
///  - the Mac's Calendar app (any account in Internet Accounts: Google, Outlook, iCloud), the one to
///    try first: instant, read on the Mac, and it feeds everything (Join card, brief, next call, invitees);
///  - Google Calendar through the AI's connector: no Mac setup, read about every 15 minutes when the
///    Mac's Calendar doesn't have the meetings (ConnectorCalendar), and it names guests in the notes;
///  - a calendar's secret iCal link (`calendarLinks`): only the Join card reads it.
struct CalendarSetup: Equatable {
    /// The Mac's Calendar app, as macOS and its accounts say.
    enum Mac: Equatable {
        /// macOS hasn't asked yet.
        case notAsked
        /// Not allowed (or only to add events): System Settings → Privacy → Calendars.
        case denied
        /// Allowed, but no Google, Outlook or iCloud account on this Mac.
        case noAccounts
        /// Accounts, but no meeting with a video link in the last or next 7 days: the work calendar
        /// is likely somewhere else.
        case noMeetings
        case reading
    }
    enum Action: Equatable { case askAccess, openPrivacy, addAccount, connect, pasteLink }
    struct Row: Equatable {
        var state: Integration.State
        var detail: String
        var button: String
        var action: Action
    }

    var mac: Mac = .notAsked
    /// The Mac's calendar accounts (their names as Internet Accounts shows them).
    var accounts: [String] = []
    /// The Google Calendar connector (pipeline/integrations.py's "google-calendar" row).
    var connector: Integration.State = .unknown
    /// The Join card and the brief read Google Calendar through the connector now.
    var connectorFeeds = false
    /// The app may read it for the Join card and brief: `calendarConnector` on and no calendar link read.
    var connectorAllowed = true
    /// The Join card is on (calendar links are read only then).
    var joinOn = true
    var links = 0
    var linksOK = 0
    var linksBad = 0
    /// The AI's name ("Claude", "Codex").
    var ai = "Claude"

    /// The Join card has meetings to read now (the connector counts once it is read).
    var joinCardReads: Bool { mac == .reading || connectorFeeds || linksOK > 0 }

    /// Some way reads the meetings.
    var connected: Bool { mac == .reading || (connector == .on && connectorAllowed) || connectorFeeds || linksOK > 0 }

    /// The line at the top of the card.
    var headline: String {
        if mac == .reading { return "Connected through the Mac's Calendar" }
        if (connector == .on && connectorAllowed) || connectorFeeds { return "Connected through Google Calendar in \(ai)" }
        if linksOK > 0 { return "Connected through a calendar link (Join card only)" }
        return "Not connected yet: pick one way below"
    }

    private var names: String {
        accounts.prefix(3).joined(separator: ", ") + (accounts.count > 3 ? " and \(accounts.count - 3) more" : "")
    }

    var macRow: Row {
        switch mac {
        case .notAsked:
            return Row(state: .off, detail: "not allowed yet: macOS asks once", button: "Allow…", action: .askAccess)
        case .denied:
            return Row(state: connected ? .off : .problem, detail: "not allowed in System Settings", button: "Allow…", action: .openPrivacy)
        case .noAccounts:
            return Row(state: .off, detail: "allowed, but no Google, Outlook or iCloud account on this Mac yet",
                       button: "Add account…", action: .addAccount)
        case .noMeetings:
            return Row(state: .unknown, detail: "reads \(names), but no meeting with a video link this week: is your work calendar added?",
                       button: "Add account…", action: .addAccount)
        case .reading:
            return Row(state: .on, detail: "reads \(names)", button: "Add account…", action: .addAccount)
        }
    }

    var connectorRow: Row {
        // A read that worked says it is connected, whatever the last setup check saw.
        if connectorFeeds {
            return Row(state: .on, detail: "connected: the Join card and brief read it, and it names guests in your notes",
                       button: "Manage…", action: .connect)
        }
        switch connector {
        case .on:
            let what = mac == .reading ? "names guests in your notes (the Join card uses the Mac's Calendar)"
                : !connectorAllowed ? "names guests in your notes"
                : "names guests in your notes; the Join card reads it within about 15 minutes"
            return Row(state: .on, detail: "connected: " + what, button: "Manage…", action: .connect)
        case .off:
            return Row(state: .off, detail: "not connected", button: "Connect…", action: .connect)
        case .problem, .unknown:
            return Row(state: .unknown, detail: "not checked yet: press Check again after connecting", button: "Connect…", action: .connect)
        }
    }

    var linkRow: Row {
        if links == 0 { return Row(state: .off, detail: "none", button: "Paste a link…", action: .pasteLink) }
        let n = links == 1 ? "1 link" : "\(links) links"
        if !joinOn { return Row(state: .off, detail: "\(n): not read while the Join card is off", button: "Links…", action: .pasteLink) }
        if linksBad > 0 { return Row(state: .problem, detail: "\(n): \(linksBad) can't be read", button: "Links…", action: .pasteLink) }
        if linksOK == links { return Row(state: .on, detail: "reads \(n) for the Join card", button: "Links…", action: .pasteLink) }
        return Row(state: .unknown, detail: "\(n), read within a minute", button: "Links…", action: .pasteLink)
    }

    /// The calendar links' states (MeetingJoin.feedStatus) counted.
    mutating func count(links all: [String], status: [String: (ok: Bool?, detail: String)]) {
        links = all.count
        // A status left from before the Join card was turned off says nothing now.
        let st = joinOn ? all.map { status[CalendarLink.label($0)]?.ok } : []
        linksOK = st.filter { $0 == true }.count
        linksBad = st.filter { $0 == false }.count
    }
}

/// The card itself, first under Settings → Before a call.
struct CalendarCard: View {
    @ObservedObject var model: MainModel
    @ObservedObject var list: IntegrationsModel
    /// The links' paste box: open by itself while there are links, until the button closes it.
    @State private var showLinks: Bool?

    private var setup: CalendarSetup {
        var s = model.calendarSetup
        s.connector = list.current(model.checks).first { $0.id == "google-calendar" }?.state ?? .unknown
        s.ai = AI.name
        return s
    }

    var body: some View {
        let s = setup
        Card {
            HStack(alignment: .firstTextBaseline) {
                Text("Your calendar").font(.headline)
                Spacer()
                Button("Check again") { model.runCheck() }.controlSize(.small).disabled(model.checking || model.saving)
            }
            Label(s.headline, systemImage: s.connected ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(s.connected ? Color.green : Color.orange).font(.callout.weight(.medium))
            Note("Call Recorder reads your meetings, and never changes them, for the Join card, the brief and who each call is with. One of these ways is enough.")
            row(s.macRow, icon: "calendar", title: "Mac Calendar app", badge: "Recommended",
                what: "Google, Outlook or iCloud, added to this Mac once. Instant, and your meetings never leave the Mac.")
            Divider()
            row(s.connectorRow, icon: "sparkles", title: "Google Calendar in \(AI.name)", badge: "",
                what: "No Mac setup: connect it to \(AI.name) once. Also names your guests in the notes. Checked about every 15 minutes, so a meeting added at the last minute can be missed.")
            Divider()
            row(s.linkRow, icon: "link", title: "Calendar link", badge: "",
                what: "For a work calendar you can't add to the Mac: paste its secret iCal address. Only the Join card uses it.")
            if showLinks ?? !model.calendarLinks.isEmpty {
                CalendarLinksView(model: model).padding(.leading, 30)
            }
            HStack {
                Spacer()
                // The conversation finds where the meetings are and walks through the way that fits.
                Button("Not sure which? Set up with \(AI.name)…") { model.actions.setUpFor("join-card") }
                    .buttonStyle(.link).controlSize(.small)
            }
        }
    }

    private func row(_ r: CalendarSetup.Row, icon: String, title: String, badge: String, what: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).bold()
                    if !badge.isEmpty {
                        Text(badge).font(.caption2.weight(.semibold)).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15))).foregroundStyle(Color.accentColor)
                    }
                }
                Label(r.detail, systemImage: Self.symbol(r.state))
                    .font(.callout).foregroundStyle(Self.color(r.state))
                Text(what).font(.caption).foregroundStyle(.tertiary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button(r.button) { act(r.action) }.controlSize(.small)
        }
    }

    static func symbol(_ s: Integration.State) -> String {
        switch s {
        case .on: return "checkmark.circle.fill"
        case .problem: return "exclamationmark.circle.fill"
        case .off: return "circle"
        case .unknown: return "circle.dotted"
        }
    }
    static func color(_ s: Integration.State) -> Color {
        switch s {
        case .on: return .green
        case .problem: return .red
        case .off, .unknown: return .secondary
        }
    }

    private func act(_ a: CalendarSetup.Action) {
        switch a {
        case .askAccess: model.actions.askCalendar()
        case .openPrivacy:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
        case .addAccount:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")!)
        case .connect:
            // Codex has no connector page: its Connect conversation adds the server.
            if AI.isOpenAI { model.actions.setUpFor("google-calendar") }
            else { NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/connectors")!) }
        case .pasteLink: showLinks = !(showLinks ?? !model.calendarLinks.isEmpty)
        }
    }
}
