import Testing
import Foundation
@testable import CallRecorder

/// The popup cards: what the Ready card's chips say (the call's type, where it went, which one-click
/// change it offers), and how card text is cut and labelled.
@Suite struct PopupCardTests {
    @Test func countdownRunsByTheClockAndPausesInBetween() {
        var c = CardCountdown(total: 60, now: 100)
        #expect(c.fraction(now: 100) == 1)
        #expect(c.left(now: 115) == 45)   // no ticks needed in between
        c.pause(now: 120)
        c.pause(now: 125)                 // paused already: nothing more is taken off
        #expect(c.left(now: 500) == 40)
        c.resume(now: 500)
        c.resume(now: 505)                // running already: no time given back
        #expect(c.left(now: 510) == 30)
        #expect(c.fraction(now: 510) == 0.5)
        #expect(c.left(now: 1000) == 0)
    }

    @Test func onlyAPointerThatMovedOnTheCardHoldsItOpen() {
        // The card opened (or moved) under a pointer left lying there: it counts down.
        #expect(!PopupPanel.pointerHolds(held: false, inside: true, moved: false))
        #expect(PopupPanel.pointerHolds(held: false, inside: true, moved: true))
        // Still reading, hand off the mouse.
        #expect(PopupPanel.pointerHolds(held: true, inside: true, moved: false))
        // The card moved away from under the pointer, with no exit event: it goes on.
        #expect(!PopupPanel.pointerHolds(held: true, inside: false, moved: false))
        #expect(!PopupPanel.pointerHolds(held: true, inside: false, moved: true))
        // In the card's own ⋯ menu, which reaches outside the card.
        #expect(PopupPanel.pointerHolds(held: true, inside: false, moved: true, tracking: true))
        #expect(!PopupPanel.pointerHolds(held: false, inside: false, moved: true, tracking: true))
    }

    @Test func teamCallOffersMakePrivateWhenThereIsAPrivateDatabase() {
        let r = AppController.readyChips(place: "shared", type: "sales", teamSetUp: true, privateSetUp: true)
        #expect(r.type == "Sales")
        #expect(r.place?.text == "Shared with your team")
        #expect(r.move == .makePrivate)
        #expect(r.canChangeType)
        // No private database: nothing to move it to from the card.
        #expect(AppController.readyChips(place: "shared", type: "sales", teamSetUp: true, privateSetUp: false).move == nil)
    }

    @Test func privateOrLocalCallOffersShareOnlyWithATeamDatabase() {
        let p = AppController.readyChips(place: "private", type: "other_business", teamSetUp: true, privateSetUp: true)
        #expect(p.type == "Other business")
        #expect(p.place?.text == "Private, only you")
        #expect(p.move == .share)
        #expect(AppController.readyChips(place: "local", type: "sales", teamSetUp: true, privateSetUp: false).move == .share)
        #expect(AppController.readyChips(place: "private", type: "sales", teamSetUp: false, privateSetUp: true).move == nil)
    }

    @Test func personalAndEmptyCallsShowTheirTypeButAreNotMoved() {
        for t in ["personal", "empty"] {
            let r = AppController.readyChips(place: "private", type: t, teamSetUp: true, privateSetUp: true)
            #expect(r.type == (t == "personal" ? "Personal" : nil))
            #expect(r.move == nil)
            #expect(!r.canChangeType)
        }
        let none = AppController.readyChips(place: "shared", type: "", teamSetUp: true, privateSetUp: true)
        #expect(none.type == nil)
        #expect(none.move == nil)
    }

    @Test func placeChipNamesWhereItWent() {
        #expect(AppController.readyChips(place: "local", type: "sales", teamSetUp: false, privateSetUp: false).place?.text == "Only on this Mac")
        #expect(AppController.readyChips(place: "local", type: "sales", teamSetUp: false, privateSetUp: false,
                                         sentTo: ["Obsidian"]).place?.text == "Filed to Obsidian")
        #expect(AppController.readyChips(place: "Board vault", type: "board", teamSetUp: false, privateSetUp: false).place?.text == "Filed to Board vault")
        #expect(AppController.readyChips(place: "", type: "sales", teamSetUp: true, privateSetUp: true).place == nil)
        // A long database name is cut: the chip stays on the card.
        let long = AppController.readyChips(place: String(repeating: "x", count: 90), type: "", teamSetUp: false, privateSetUp: false)
        #expect((long.place?.text.count ?? 0) <= "Filed to ".count + 40)
    }

    @Test func changeCardSaysWhatChangesAndNeverCutsTheWarning() {
        let warning = String(repeating: "Read this. ", count: 40)
        let plan = RefilePlan(ok: true, error: "", needsChoice: false, choices: [], action: "move", lines: ["It moves.", "It is sent to crm."], warning: warning)
        let c = AppController.changeCard("Acme", type: "other_business", choice: "shared", placeOnly: true, plan: plan)
        #expect(c.eyebrow == "Share with your team?")
        #expect(c.body == "It moves.\nIt is sent to crm." && c.bodyLines == 0)
        #expect(c.notes.first?.text == warning && c.notes.first?.lines == 0)
        #expect(AppController.changeCard("Acme", type: "other_business", choice: nil, placeOnly: false, plan: nil).eyebrow == "Change to “other business”?")
        // Refused: says why, no "Share" wording that sounds done.
        #expect(AppController.changeCard("Acme", type: "sales", choice: nil, placeOnly: false, plan: .failed("no such type")).body == "No such type.")
        #expect(AppController.changeButton(choice: "private", placeOnly: true) == "Make private")
        #expect(AppController.changeButton(choice: "private", placeOnly: false) == "Change it")
    }

    @Test func typeMenuLeavesOutTheCallsOwnType() {
        #expect(AppController.typeChoices(["sales", "personal", "investor"], except: "Sales") == ["investor", "personal"])
        #expect(AppController.typeChoices(["sales", "investor"], except: "") == ["investor", "sales", "personal"])
    }

    @MainActor @Test func anActionThatStaysKeepsItsCard() {
        var c = CardContent(kind: .info)
        c.title = "x"
        let p = PopupPanel.show(c, countdown: 60)
        var ran = 0
        p.model.onAction(CardAction(title: "a", staysOpen: true) { ran += 1 })
        #expect(p.isShown && ran == 1)
        p.model.onAction(CardAction(title: "b") { ran += 1 })
        #expect(!p.isShown && ran == 2)
    }

    @Test func briefLabelsAreBoldOnlyForShortLabels() {
        #expect(CardView.label(of: "Last time (2 Dec): asked about pricing.")?.0 == "Last time (2 Dec): ")
        #expect(CardView.label(of: "Raise: the pilot.")?.1 == "the pilot.")
        // A sentence with a colon later on (a full stop before it), or a long lead-in, is not a label.
        #expect(CardView.label(of: "Dana runs procurement. She said: no.") == nil)
        #expect(CardView.label(of: "Dana Levi, Head of Procurement at Northwind said: yes") == nil)
        #expect(CardView.label(of: "No colon here") == nil)
        #expect(String(CardView.labelled("Raise: a\n\nOpen, you: b").characters) == "Raise: a\nOpen, you: b")
    }

    @Test func briefSectionsAndPoints() {
        #expect(CardView.heading(of: "## About") == "About")
        #expect(CardView.heading(of: "### To raise **") == "To raise")
        #expect(CardView.heading(of: "#hashtag") == nil)
        #expect(CardView.heading(of: "##### Too deep") == nil)
        #expect(CardView.bullet(of: "- the pilot") == "the pilot")
        #expect(CardView.bullet(of: "-5% churn") == nil)
        // A heading gets a small gap above it and is upper case; a point gets a bullet.
        let text = String(CardView.labelled("Sam Lee, CTO.\n## To raise\n- the pilot").characters)
        #expect(text == "Sam Lee, CTO.\n\nTO RAISE\n•  the pilot")
    }

    @Test func automaticBriefHidesDetailsUntilRevealed() throws {
        let pending = AppController.automaticBriefCard(title: "Guest", hideDetails: true)
        #expect(pending.title.isEmpty)
        #expect(pending.body == "Preparing your brief…")
        #expect(pending.reveal == nil)
        let cover = AppController.automaticBriefCard(title: "Guest", text: "Private text", sources: ["Source"], hideDetails: true)
        #expect(cover.title == "Your brief is ready")
        #expect(cover.body.isEmpty && cover.footer.isEmpty && cover.subtitle.isEmpty)
        let reveal = try #require(cover.reveal)
        let details = reveal()
        #expect(details.title == "Guest")
        #expect(details.body == "Private text")
        #expect(details.footer == "Checked: Source")
        #expect(details.scrolls)
        #expect(details.reveal == nil)
        // An error is said at once, without the guest's name.
        let problem = AppController.automaticBriefCard(title: "Guest", text: "Claude took too long", problem: true, hideDetails: true)
        #expect(problem.title == "Brief" && problem.body == "Claude took too long" && problem.reveal == nil)
    }

    @Test func automaticBriefShowsDetailsByDefault() {
        let hide = Config().hideBriefDetails
        #expect(!hide)
        let pending = AppController.automaticBriefCard(title: "Guest", hideDetails: hide)
        #expect(pending.title == "Guest")
        let ready = AppController.automaticBriefCard(title: "Guest", text: "Text", hideDetails: hide)
        #expect(ready.title == "Guest" && ready.body == "Text")
        #expect(ready.reveal == nil)
    }

    @Test func briefRowsAreAllShown() {
        let long = String(repeating: "x", count: 400)
        let text = "Sam Lee, CTO.\n\n## To raise\n- the pilot\n- " + long + "\n" + Array(repeating: "Met: line", count: 60).joined(separator: "\n")
        let rows = CardView.rows(text)
        #expect(rows.count == 64)   // every line, however long the brief
        #expect(Array(rows.map(\.text).prefix(4)) == ["Sam Lee, CTO.", "## To raise", "the pilot", long])
        #expect(Array(rows.map(\.point).prefix(5)) == [false, false, true, true, false])
        #expect(rows[1].heading && rows[1].index == 1)
        let card = AppController.briefCard(title: "Sam Lee", text: text)
        #expect(card.scrolls && card.bodyLines == 0)
        // Scrolls only past the screen's height, less room for the rest of the card.
        #expect(CardView.bodyMaxHeight(screen: 875) == 683)
        #expect(CardView.bodyMaxHeight(screen: 300) == 200)
        // An error in the brief's place isn't the brief: cut at a line count, no scrolling.
        let problem = AppController.briefCard(title: "Sam Lee", text: text, problem: true)
        #expect(!problem.scrolls && problem.bodyLines == 36)
    }

    @MainActor @Test func briefScrollsOnlyPastItsCap() {
        let short = CardModel(AppController.briefCard(title: "Sam Lee", text: "Sam Lee, CTO.\n## To raise\n- the pilot"))
        #expect(short.bodyHeight > 20 && !short.bodyScrolls)
        #expect(short.bodyShown == short.bodyHeight)
        let long = CardModel(AppController.briefCard(title: "Sam Lee", text: Array(repeating: "- " + String(repeating: "word ", count: 30), count: 40).joined(separator: "\n")))
        #expect(long.bodyHeight > 1000)
        long.bodyCap = 300   // cards above leave less room: the brief shrinks and scrolls
        #expect(long.bodyScrolls && long.bodyShown == 300)
        // A cap a rounding error under the height still shows it whole.
        short.bodyCap = short.bodyHeight - 0.5
        #expect(!short.bodyScrolls)
        #expect(CardModel(CardContent(kind: .info)).bodyHeight == 0)
    }

    @Test func longQuotesKeepTheirEnd() {
        let heard = String(repeating: "word ", count: 80) + "the end"
        let q = CardView.quoted(heard)
        #expect(q.hasPrefix("“…"))
        #expect(q.hasSuffix("the end”"))
        #expect(q.count < 175)
        #expect(CardView.quoted("short") == "“short”")
        // No space to cut at: the end is still shown.
        let noSpaces = String(repeating: "字", count: 200)
        #expect(CardView.quoted(noSpaces) == "“…" + String(repeating: "字", count: 160) + "”")
    }

    @Test func demoCardsAllHaveAnEyebrowAndFitTheirButtons() {
        for (name, s) in CardDemo.all() {
            #expect(!(s.content.eyebrow ?? s.content.kind.label).isEmpty, "\(name)")
            #expect(s.content.actions.count <= 3, "\(name)")
        }
    }
}
