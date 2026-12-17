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

    @Test func loadsEveryCallNotOnlyHomesNewest() throws {
        let calls = (0..<(CallItem.shown + 5)).map { i in
            (name: String(format: "2026-01-%02d_1000-meet", i + 1),
             files: ["meta.json": #"{"app":"Zoom"}"#, ".filed": "", "result.json": #"{"call_type":"sales","title":"Call \#(i)"}"#])
        }
        let root = try folder(calls)
        defer { try? FileManager.default.removeItem(at: root) }
        let all = CallSearch.load(root: root, live: nil, autoProcess: true, filing: { _ in false })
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
        let all = CallSearch.load(root: root, live: nil, autoProcess: true, filing: { _ in false })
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

    @Test func foldIgnoresPunctuationAndAccents() {
        #expect(CallSearch.fold("Café-Launch!  Q3") == "cafe launch q3")
    }
}
