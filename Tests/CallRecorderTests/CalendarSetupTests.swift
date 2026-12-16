import Testing
import Foundation
@testable import CallRecorder

/// Settings → Before a call → Your calendar: each way of reading the meetings says how it stands and
/// what its one button does, and the card says whether any way works.
@Suite struct CalendarSetupTests {
    @Test func nothingSetUpAsksForAccessFirst() {
        let s = CalendarSetup()
        #expect(!s.connected && !s.joinCardReads)
        #expect(s.headline.hasPrefix("Not connected"))
        #expect(s.macRow.action == .askAccess && s.macRow.button == "Allow…")
        #expect(s.linkRow.action == .pasteLink && s.linkRow.state == .off)
    }

    @Test func theMacsCalendarReadingIsConnected() {
        var s = CalendarSetup(mac: .reading, accounts: ["Google", "iCloud"])
        #expect(s.connected && s.joinCardReads)
        #expect(s.headline == "Connected through the Mac's Calendar")
        #expect(s.macRow.state == .on && s.macRow.detail == "reads Google, iCloud" && s.macRow.action == .addAccount)
        s.connector = .on
        #expect(s.connectorRow.detail.contains("the Join card uses the Mac's Calendar"))
    }

    @Test func accountsWithNoMeetingsPointAtInternetAccounts() {
        let s = CalendarSetup(mac: .noMeetings, accounts: ["iCloud"])
        #expect(!s.connected)
        #expect(s.macRow.state == .unknown && s.macRow.action == .addAccount && s.macRow.detail.contains("iCloud"))
        #expect(CalendarSetup(mac: .noAccounts).macRow.action == .addAccount)
    }

    @Test func deniedIsAProblemOnlyWhenNothingElseReads() {
        var s = CalendarSetup(mac: .denied)
        #expect(s.macRow.state == .problem && s.macRow.action == .openPrivacy)
        s.connectorFeeds = true
        #expect(s.connected && s.joinCardReads && s.macRow.state == .off)
        #expect(s.headline.contains("Google Calendar"))
    }

    @Test func theConnectorConnectedButNotYetRead() {
        let s = CalendarSetup(mac: .noAccounts, connector: .on, ai: "Codex")
        #expect(s.connected && !s.joinCardReads)
        #expect(s.headline == "Connected through Google Calendar in Codex")
        #expect(s.connectorRow.action == .connect && s.connectorRow.button == "Manage…")
        #expect(CalendarSetup(connector: .off).connectorRow.button == "Connect…")
    }

    @Test func linksAreCountedByTheirLabelsNeverShown() {
        let a = "https://calendar.google.com/calendar/ical/x%40y.com/private-secret/basic.ics"
        let b = "webcal://example.com/other-secret.ics"
        var s = CalendarSetup()
        s.count(links: [a, b], status: [CalendarLink.label(a): (true, "read"), CalendarLink.label(b): (false, "404")])
        #expect(s.links == 2 && s.linksOK == 1 && s.linksBad == 1)
        #expect(s.linkRow.state == .problem && !s.linkRow.detail.contains("secret"))
        #expect(s.connected)   // one link reads
        s.count(links: [a], status: [CalendarLink.label(a): (true, "read")])
        #expect(s.linkRow.state == .on && s.linkRow.detail == "reads 1 link for the Join card")
        #expect(s.headline.contains("Join card only"))
    }

    // Connected in the AI but turned off, or a link is read: the connector only names guests.
    @Test func theConnectorFeedsOnlyWhenTheAppMayReadIt() {
        var s = CalendarSetup(mac: .noAccounts, connector: .on, connectorAllowed: false)
        #expect(!s.connected && s.connectorRow.detail == "connected: names guests in your notes")
        // A read that worked counts, whatever the last setup check saw.
        s.connector = .off
        s.connectorFeeds = true
        #expect(s.connected && s.connectorRow.state == .on)
    }

    @Test func linksAreNotReadWhileTheJoinCardIsOff() {
        let a = "https://calendar.google.com/calendar/ical/x/basic.ics"
        var s = CalendarSetup(joinOn: false)
        s.count(links: [a], status: [CalendarLink.label(a): (true, "read")])
        #expect(s.linksOK == 0 && !s.connected && !s.joinCardReads)
        #expect(s.linkRow.state == .off && s.linkRow.detail.contains("Join card is off"))
    }
}
