import Foundation
import Testing
@testable import CallRecorder

struct CallSearchTests {
    private func folder(_ calls: [(name: String, files: [String: String])]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for c in calls {
            let d = root.appendingPathComponent(c.name)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            for (n, text) in c.files { try Data(text.utf8).write(to: d.appendingPathComponent(n)) }
        }
        return root
    }

    @Test func skipsLinkedCallFoldersOnLoadAndRefresh() throws {
        let fm = FileManager.default
        let root = try folder([(name: "original", files: ["meta.json": "{}"])])
        defer { try? fm.removeItem(at: root) }
        let external = try folder([(name: "outside", files: ["meta.json": "{}", "notes.json": #"{"subjects":[{"title":"External"}]}"#])])
        defer { try? fm.removeItem(at: external) }
        let target = external.appendingPathComponent("outside")
        try fm.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: target)

        let rows = try #require(CallSearch.load(root: root, live: nil, autoProcess: true, filing: { _ in false }))
        #expect(rows.map { $0.id.lastPathComponent } == ["original"])

        let visible = try #require(rows.first { $0.id.lastPathComponent == "original" })
        try fm.moveItem(at: visible.id, to: external.appendingPathComponent("moved"))
        try fm.createSymbolicLink(atPath: visible.id.path, withDestinationPath: target.path)
        #expect(CallSearch.readCall(visible.id, refreshing: true, live: nil,
                                    autoProcess: true, filing: { _ in false }) == nil)
    }

    @Test func loadsEveryCallNotOnlyHomesNewest() throws {
        let calls = (0..<(CallItem.shown + 5)).map { i in
            (name: String(format: "2026-01-%02d_1000-meet", i + 1),
             files: ["meta.json": #"{"app":"Zoom"}"#, ".filed": "", "result.json": #"{"call_type":"sales","title":"Call \#(i)"}"#])
        }
        let root = try folder(calls)
        defer { try? FileManager.default.removeItem(at: root) }
        let all = try #require(CallSearch.load(root: root, live: nil, autoProcess: true, filing: { _ in false }))
        #expect(all.count == CallItem.shown + 5)
        #expect(all.first?.id.lastPathComponent == "2026-01-15_1000-meet")   // newest first
    }

    @Test func searchesTitlePeopleSubjectsAndFiltersByType() throws {
        let root = try folder([
            (name: "2026-02-01_0900-meet", files: [
                "meta.json": #"{"invitees":[{"name":"Dana Lévi","email":"d@example.com"}]}"#, ".filed": "",
                "result.json": #"{"call_type":"investor","title":"Quarterly update","guest":"Northwind","one_line":"Went over the plan."}"#,
                "notes.json": #"{"participants":[{"name":"Bo Lee","role":"CFO"}],"subjects":[{"title":"Pricing model","detail":"x"},{"title":"Hiring"}]}"#]),
            (name: "2026-02-02_0900-meet", files: [
                "meta.json": "{}", ".filed": "",
                "result.json": #"{"call_type":"sales","title":"Pricing with Acme"}"#]),
            (name: "2026-02-03_0900-meet", files: ["meta.json": "{}", ".filed": "", "result.json": #"{"title":"Untyped"}"#]),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let all = try #require(CallSearch.load(root: root, live: nil, autoProcess: true, filing: { _ in false }))
        func titles(_ q: String, _ t: String = "") -> [String] { CallSearch.filter(all, query: q, type: t).map(\.call.title) }

        #expect(titles("") == ["Untyped", "Pricing with Acme", "Quarterly update"])
        #expect(titles("pricing") == ["Pricing with Acme", "Quarterly update"])
        #expect(titles("dana levi") == ["Quarterly update"])        // accents and case folded
        #expect(titles("northwind hiring") == ["Quarterly update"])  // every word, any field
        #expect(titles("pricing acme hiring").isEmpty)
        #expect(titles("", "sales") == ["Pricing with Acme"])
        #expect(titles("", "SALES") == ["Pricing with Acme"])
        #expect(titles("", CallSearch.noType) == ["Untyped"])
        #expect(titles("pricing", "investor") == ["Quarterly update"])

        let q = try #require(all.first { $0.call.title == "Quarterly update" })
        #expect(q.people == ["Bo Lee", "Dana Lévi", "Northwind"])
        #expect(CallSearch.reason(q, query: "pricing") == "Subject: Pricing model")
        #expect(CallSearch.reason(q, query: "bo") == "With Bo Lee")
        #expect(CallSearch.reason(q, query: "quarterly") == "")      // plain from the title
        #expect(CallSearch.types(["sales", "personal"], all) == ["sales", "personal", "investor"])
    }

    @Test func searchFindsEmailOnlyInviteesAndTheContactsCard() throws {
        let root = try folder([(name: "2026-03-01_0900-call", files: [
            "meta.json": #"{"contact":{"name":"Sam Ortiz"},"invitees":[{"name":"","email":"kim@example.org"}]}"#, ".filed": "",
            "result.json": #"{"call_type":"sales","title":"Intro"}"#])])
        defer { try? FileManager.default.removeItem(at: root) }
        let all = try #require(CallSearch.load(root: root, live: nil, autoProcess: true, filing: { _ in false }))
        #expect(all.first?.people == ["kim@example.org", "Sam Ortiz"])
        #expect(CallSearch.filter(all, query: "ortiz", type: "").count == 1)
        #expect(CallSearch.filter(all, query: "kim example", type: "").count == 1)
    }

    @Test func aStoppedReadReturnsNothing() throws {
        let root = try folder([(name: "2026-03-01_0900-call", files: ["meta.json": "{}"])])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(CallSearch.load(root: root, live: nil, autoProcess: true, filing: { _ in false }, cancelled: { true }) == nil)
    }

    @Test func foldIgnoresPunctuationAndAccents() {
        #expect(CallSearch.fold("Café-Launch!  Q3") == "cafe launch q3")
    }
}
