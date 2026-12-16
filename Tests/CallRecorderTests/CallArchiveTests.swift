import Foundation
import Testing
@testable import CallRecorder

@Suite struct CallArchiveTests {
    private let fm = FileManager.default

    @Test func passphraseRules() {
        #expect(!CallArchive.validPassphrase("too short"))
        #expect(!CallArchive.validPassphrase(String(repeating: "a", count: 32)))
        #expect(!CallArchive.validPassphrase("abcdefgh          "))
        #expect(!CallArchive.validPassphrase(UUID().uuidString + "\0"))
        #expect(!CallArchive.validPassphrase(String(repeating: "abcdefgh", count: 32)))
        #expect(CallArchive.validPassphrase(UUID().uuidString))
    }

    @Test func confirmationMatchesTheBytesUsedForEncryption() {
        let first = "caf\u{00E9}"
        let second = "cafe\u{0301}"
        #expect(first == second)
        #expect(!CallArchive.passphrasesMatch(first, second))
        #expect(CallArchive.passphrasesMatch(first, first))
    }

    @Test func capacityIncludesStagingAndImageOverhead() {
        let size = 100_000_000.0
        #expect(!CallArchive.hasCapacity(bytes: size, local: 4 * size, destination: size, sameVolume: false))
        #expect(!CallArchive.hasCapacity(bytes: size, local: 2 * size, destination: 2 * size, sameVolume: false))
        #expect(CallArchive.hasCapacity(bytes: size, local: 4 * size, destination: 2 * size, sameVolume: false))
        #expect(!CallArchive.hasCapacity(bytes: size, local: 3 * size, destination: 4 * size, sameVolume: true))
        #expect(CallArchive.hasCapacity(bytes: size, local: 4 * size, destination: 4 * size, sameVolume: true))
    }

    @Test func refusesNestedDestinationsLinksAndSpecialFiles() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Call")
        let nested = source.appendingPathComponent("Nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let alias = root.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: nested)
        for target in [source, nested, alias] {
            await #expect(throws: CallArchive.Failure.folder) {
                try await CallArchive.create(source: source, destination: target, passphrase: UUID().uuidString)
            }
        }
        let link = source.appendingPathComponent(".link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        await #expect(throws: CallArchive.Failure.unsupported) {
            try await CallArchive.create(source: source, destination: root, passphrase: UUID().uuidString)
        }
        try fm.removeItem(at: link)
        try #require(mkfifo(source.appendingPathComponent("fifo").path, 0o600) == 0)
        await #expect(throws: CallArchive.Failure.unsupported) {
            try await CallArchive.create(source: source, destination: root, passphrase: UUID().uuidString)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CALLRECORDER_TEST_DMG"] == "1"))
    func encryptedRoundTrip() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Synthetic Call")
        let nested = source.appendingPathComponent(".private")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = nested.appendingPathComponent(".hidden")
        let bytes = Data(repeating: 42, count: 1_048_591)
        try bytes.write(to: file)
        let existing = root.appendingPathComponent("existing.dmg")
        try Data([1]).write(to: existing)
        let result = try await CallArchive.create(source: source, destination: root, passphrase: UUID().uuidString)
        #expect(result.pathExtension == "dmg")
        #expect(!result.lastPathComponent.contains(source.lastPathComponent))
        #expect(try Data(contentsOf: result).starts(with: Data("encrcdsa".utf8)))
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Data(contentsOf: existing) == Data([1]))
        #expect(try fm.contentsOfDirectory(atPath: root.path).count == 3)
    }
}
