import Foundation
import Testing
@testable import CallRecorder

@Suite struct PersonContextTests {
    private let maya = PersonIdentity(name: "Maya Chen", email: "maya@northstar.example")

    private struct Fixture {
        let directory: URL
        let command: [String]

        init(_ response: String) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let output = directory.appendingPathComponent("response.json")
            try Data(response.utf8).write(to: output)
            let script = directory.appendingPathComponent("source.sh")
            try Data("#!/bin/sh\ncat >/dev/null\ncat \"$1\"\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            command = [script.path, output.path]
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test func acceptsTwoChannelsWithVerifiedIdentity() async throws {
        let fixture = try Fixture("""
        {
          "person":{"name":"Maya Chen","email":"MAYA@northstar.example"},
          "profileURL":"http://127.0.0.1:8771/e/maya",
          "role":"Product Lead","organisation":"Northstar","summary":"Pilot contact",
          "coverage":[
            {"channel":"whatsapp","checkedAt":"2026-12-12T09:00:00Z","status":"current"},
            {"channel":"email","checkedAt":"2026-12-12T09:05:00Z","status":"current"}
          ],
          "conversations":[
            {"channel":"email","at":"2026-12-08T10:00:00Z","direction":"incoming",
             "snippet":"Scope agreed","sourceID":"gmail:123","sourceURL":"https://mail.google.com/mail/u/0/#all/123"},
            {"channel":"whatsapp","at":"2026-12-11T11:00:00Z","direction":"incoming",
             "snippet":"Draft shared","sourceID":"wa:456"}
          ]
        }
        """)
        defer { fixture.remove() }
        let context = await PersonContextLoader.load(identity: maya, command: fixture.command)
        #expect(context.error == nil)
        #expect(context.identity == maya)
        #expect(context.profileURL?.absoluteString == "http://127.0.0.1:8771/e/maya")
        #expect(context.role == "Product Lead")
        #expect(context.coverage(for: .email)?.status == .current)
        #expect(context.coverage(for: .whatsapp)?.checkedAt != nil)
        #expect(context.conversations.map(\.channel) == [.whatsapp, .email])
        #expect(context.conversations.first?.sourceID == "wa:456")
    }

    @Test func refusesWrongPersonAndNameOnlyBinding() async throws {
        let fixture = try Fixture("""
        {"person":{"name":"Maya Chen","email":"other@northstar.example"},
         "coverage":[],"conversations":[]}
        """)
        defer { fixture.remove() }
        let wrong = await PersonContextLoader.load(identity: maya, command: fixture.command)
        #expect(wrong.profileURL == nil)
        #expect(wrong.conversations.isEmpty)
        #expect(wrong.coverage(for: .email)?.status == .error)

        let noEmail = await PersonContextLoader.load(identity: PersonIdentity(name: "Maya Chen", email: ""),
                                                     command: fixture.command)
        #expect(noEmail.coverage(for: .email)?.status == .unavailable)
        #expect(noEmail.conversations.isEmpty)
    }

    @Test func preservesSeparateStaleAndNoHitCoverage() async throws {
        let fixture = try Fixture("""
        {"person":{"name":"Maya Chen","email":"maya@northstar.example"},
         "coverage":[
           {"channel":"whatsapp","checkedAt":"2026-12-10T09:00:00Z","status":"stale"},
           {"channel":"email","checkedAt":"2026-12-12T09:05:00Z","status":"no_hit"}
         ],"conversations":[]}
        """)
        defer { fixture.remove() }
        let context = await PersonContextLoader.load(identity: maya, command: fixture.command)
        #expect(context.error == nil)
        #expect(context.coverage(for: .whatsapp)?.status == .stale)
        #expect(context.coverage(for: .email)?.status == .noHit)
        #expect(context.coverage(for: .email)?.checkedAt != nil)
        #expect(context.conversations.isEmpty)
    }

    @Test func showsNotesOnlyAsFreshCandidates() async throws {
        let fresh = try Fixture("""
        {"person":{"name":"Maya Chen","email":"maya@northstar.example"},
         "coverage":[{"channel":"notes","checkedAt":"2026-12-12T09:00:00Z","status":"current"}],
         "conversations":[],
         "notes":[{"title":"Maya project notes","snippet":"Candidate mention",
                   "sourceID":"apple-notes-index:42"}]}
        """)
        defer { fresh.remove() }
        let context = await PersonContextLoader.load(identity: maya, command: fresh.command)
        #expect(context.coverage(for: .notes)?.status == .current)
        #expect(context.notes.first?.sourceID == "apple-notes-index:42")

        let stale = try Fixture("""
        {"person":{"name":"Maya Chen","email":"maya@northstar.example"},
         "coverage":[{"channel":"notes","checkedAt":"2026-12-10T09:00:00Z","status":"stale"}],
         "conversations":[],"notes":[{"title":"Unsafe stale note","snippet":"Old",
                                    "sourceID":"apple-notes-index:43"}]}
        """)
        defer { stale.remove() }
        let rejected = await PersonContextLoader.load(identity: maya, command: stale.command)
        #expect(rejected.coverage(for: .notes)?.status == .error)
        #expect(rejected.notes.isEmpty)
    }

    @Test func refusesUnsafeProfileAndConversationLinks() async throws {
        for (profile, source) in [("file:///tmp/profile", "https://example.com/mail/1"),
                                  ("https://example.com/profile", "javascript:alert(1)")] {
            let fixture = try Fixture("""
            {"person":{"name":"Maya Chen","email":"maya@northstar.example"},
             "profileURL":"\(profile)",
             "coverage":[{"channel":"email","checkedAt":"2026-12-12T09:05:00Z","status":"current"}],
             "conversations":[{"channel":"email","at":"2026-12-12T09:00:00Z",
               "direction":"incoming","snippet":"Hello","sourceID":"mail:1","sourceURL":"\(source)"}]}
            """)
            defer { fixture.remove() }
            let context = await PersonContextLoader.load(identity: maya, command: fixture.command)
            #expect(context.coverage(for: .email)?.status == .error)
            #expect(context.profileURL == nil)
            #expect(context.conversations.isEmpty)
        }
    }

    @Test func reportsMalformedOrMissingSourceAsUnavailable() async throws {
        let fixture = try Fixture("This is not JSON")
        defer { fixture.remove() }
        let malformed = await PersonContextLoader.load(identity: maya, command: fixture.command)
        #expect(malformed.coverage(for: .email)?.status == .error)
        #expect(malformed.conversations.isEmpty)

        let undated = try Fixture("""
        {"person":{"name":"Maya Chen","email":"maya@northstar.example"},
         "coverage":[{"channel":"email","status":"current"}],"conversations":[]}
        """)
        defer { undated.remove() }
        let incomplete = await PersonContextLoader.load(identity: maya, command: undated.command)
        #expect(incomplete.coverage(for: .email)?.status == .error)

        let missing = await PersonContextLoader.load(identity: maya, command: [])
        #expect(missing.coverage(for: .email)?.status == .unavailable)
        #expect(missing.coverage(for: .whatsapp)?.status == .unavailable)
    }
}
