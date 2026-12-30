import AppKit
import Foundation
import Testing
@testable import CallRecorder

/// LateGuest: whether a guest is on the call, and when the owner is asked about one who isn't.
struct LateGuestTests {
    typealias P = LateGuest.Person
    let dana = P(name: "Dana Cohen", email: "dana@northwind.example")
    let omer = P(name: "Levi, Omer", email: "omer@northwind.example")
    let alex = P(name: "Alex Kim", email: "alex@acme.example")

    func lines(_ t: String...) -> [LateGuest.Line] { t.map { .init(text: $0) } }
    func missing(_ g: [P], seen: Set<String> = [], speech: Bool = false, colleagues: Bool = false, colleagueSeen: Bool = false,
                 any: Bool = false) -> [P]? {
        LateGuest.missing(g, seen: seen, speech: speech, colleagues: colleagues, colleagueSeen: colleagueSeen, anyMissing: any)
    }

    @Test func aloneOnTheCallNobodyJoined() {
        #expect(missing([dana, omer]) == [dana, omer])
        #expect(missing([dana, omer], any: true) == [dana, omer])
        // Someone speaks and only guests are invited: a guest is there.
        #expect(missing([dana], speech: true) == [])
        #expect(missing([dana, omer], speech: true) == [])
        // Muted, but their name is on screen.
        #expect(missing([dana], seen: [dana.email]) == [])
    }

    @Test func talkingToAColleagueIsNotTheGuest() {
        #expect(missing([dana], speech: true, colleagues: true, colleagueSeen: true) == [dana])
        // The names on screen can't be read: not known, so no card.
        #expect(missing([dana], speech: true, colleagues: true) == nil)
        let hebrew = P(name: "דנה כהן", email: "d@northwind.example")
        #expect(missing([hebrew], speech: true, colleagues: true, colleagueSeen: true) == nil)
        #expect(missing([hebrew], colleagues: true) == [hebrew])   // silence is enough
        // Silence before the meeting's window was ever read: they may be there on mute.
        #expect(LateGuest.missing([dana], seen: [], speech: false, colleagues: false, colleagueSeen: false, looked: false, anyMissing: false) == nil)
    }

    @Test func oneGuestIsEnoughUnlessAskedForEach() {
        #expect(missing([dana, omer], seen: [dana.email]) == [])
        #expect(missing([dana, omer], seen: [dana.email], speech: true, any: true) == [omer])
        #expect(missing([dana, omer], seen: [dana.email, omer.email], any: true) == [])
        #expect(missing([dana, omer], speech: true, any: true) == nil)   // one of them, not known which
    }

    @Test func namesOnScreen() {
        func shows(_ p: P, _ l: [LateGuest.Line], title: String = "Northwind intro", others: [P] = []) -> Bool {
            LateGuest.shows(p, l, title: title, others: others)
        }
        #expect(shows(dana, lines("You", "Dana Cohen")))
        #expect(shows(dana, lines("DANA COHEN (Northwind)")))
        #expect(shows(dana, lines("Dana's iPhone")))
        #expect(shows(omer, lines("Omer Levi")) && shows(omer, lines("Omer")))
        #expect(shows(P(name: "", email: "dana.cohen@x.example"), lines("Dana Cohen")))
        #expect(shows(P(name: "José Díaz", email: "j@x.example"), lines("Jose Diaz")))
        #expect(!shows(dana, lines("Alex Kim", "5:02 PM", "Mute")))
        // Another Dana on the invite: the first name alone says nothing.
        #expect(!shows(dana, lines("Dana"), others: [P(name: "Dana Roe", email: "r@acme.example")]))
        // The owner's own tile, with the guest's first name.
        #expect(!shows(dana, lines("Dana Levi"), others: [P(name: "Dana", email: "")]) && shows(dana, lines("Dana Cohen"), others: [P(name: "Dana", email: "")]))
        // A sentence, a browser tab.
        #expect(!shows(dana, lines("Did Dana Cohen say when they would join us today", "Dana Cohen | LinkedIn")))
    }

    @Test func theMeetingsTitleIsNotTheGuest() {
        #expect(!LateGuest.shows(dana, lines("5:02 PM | Sam / Dana Cohen"), title: "Sam / Dana Cohen", others: []))
        #expect(LateGuest.shows(dana, lines("5:02 PM | Sam / Dana Cohen", "Dana Cohen"), title: "Sam / Dana Cohen", others: []))
        #expect(!LateGuest.shows(dana, lines("Dana Cohen"), title: "Dana Cohen", others: []))
        #expect(LateGuest.shows(dana, lines("Dana Cohen", "Dana Cohen"), title: "Dana Cohen", others: []))
    }

    @Test func invitedButNotThereIsNotOnTheCall() {
        func at(_ t: String, _ y: Double, x: Double = 0.8) -> LateGuest.Line { .init(text: t, box: CGRect(x: x, y: y, width: 0.1, height: 0.02)) }
        let list = [at("In the meeting", 0.9), at("Alex Kim", 0.85), at("Also invited (1)", 0.7), at("Dana Cohen", 0.65)]
        #expect(!LateGuest.shows(dana, list, title: "", others: [alex]) && LateGuest.shows(alex, list, title: "", others: [dana]))
        #expect(LateGuest.shows(dana, list + [at("Dana Cohen", 0.1, x: 0.05)], title: "", others: [alex]))   // their own tile
    }

    @Test func whenItIsDue() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        #expect(LateGuest.due(start: start, minutes: 5, since: start.addingTimeInterval(-600)) == start.addingTimeInterval(300))
        // The owner came late too: a minute on the call first.
        #expect(LateGuest.due(start: start, minutes: 5, since: start.addingTimeInterval(400)) == start.addingTimeInterval(460))
        #expect(LateGuest.over(start: start, minutes: 5) == start.addingTimeInterval(1200))
    }

    @Test func theCardShowsTheWholeEmail() {
        let e = LateGuest.Email(to: [dana.email], subject: "Still joining?", body: "Hi Dana,\n\nAre you?", send: true)
        let c = LateGuest.card([dana], email: e, start: Date())
        #expect(c.title == "Dana hasn't joined" && c.body.contains("To: dana@northwind.example\nSubject: Still joining?\nHi Dana,") && c.bodyLines == 0)
        #expect(LateGuest.headline([dana, omer]) == "Dana and Omer haven't joined")
        #expect(LateGuest.headline([dana, omer, alex]) == "3 guests haven't joined")
        #expect(LateGuest.Email(Data(#"{"to":[],"subject":"","body":""}"#.utf8)) == nil)
    }

    @Test func silenceIsNoSpeech() {
        #expect(LateGuest.speech([Float](repeating: 0, count: 16_000 * 10)) == 0)
        // A steady tone (a chime, hold music) isn't someone talking.
        #expect(LateGuest.speech((0..<160_000).map { Float(sin(Double($0) * 2 * .pi * 440 / 16_000)) * 0.3 }) < LateGuest.someone)
    }

    @Test func readsNamesOffAPicture() throws {
        let ctx = try #require(CGContext(data: nil, width: 1200, height: 700, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.15, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 700))
        func draw(_ s: String, _ x: CGFloat, _ y: CGFloat) {
            let a = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.white])
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(a), ctx)
        }
        draw("Alex Kim", 60, 80)
        draw("Dana Cohen", 700, 670)   // in a tab at the top of the browser's window
        let image = try #require(ctx.makeImage())
        let browser = LateGuest.read(image, browser: true), app = LateGuest.read(image, browser: false)
        #expect(LateGuest.shows(alex, browser, title: "", others: [dana]) && !LateGuest.shows(dana, browser, title: "", others: [alex]))
        #expect(LateGuest.shows(dana, app, title: "", others: [alex]))
    }

    @Test func theDefaultEmailIsKeptAsTheDefault() {
        #expect(LateGuestCard.stored(LateGuestCard.message + "\n", LateGuestCard.message) == "")
        #expect(LateGuestCard.stored(" Hey {names} ", LateGuestCard.message) == "Hey {names}")
        #expect(LateGuestCard.orDefault(" ", "x") == "x")
        // The same words late_guest.py uses.
        let py = (try? String(contentsOfFile: Pipeline.script("late_guest.py"), encoding: .utf8)) ?? ""
        #expect(py.contains("SUBJECT = \"\(LateGuestCard.subject)\"") && py.contains("MESSAGE = \"\"\"\(LateGuestCard.message)\"\"\""))
    }
}
