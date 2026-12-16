import Foundation
import Darwin

struct PersonIdentity: Codable, Hashable, Sendable {
    var name: String
    var email: String
}

enum PersonChannel: String, Codable, CaseIterable, Sendable {
    case email
    case whatsapp
    case notes
}

enum PersonSourceStatus: String, Codable, Sendable {
    case current
    case stale
    case noHit = "no_hit"
    case unavailable
    case error
}

enum PersonConversationDirection: String, Codable, Sendable {
    case incoming
    case outgoing
    case unknown
}

struct PersonChannelCoverage: Sendable {
    var channel: PersonChannel
    var checkedAt: Date?
    var status: PersonSourceStatus
    var detail: String?
}

struct PersonConversation: Identifiable, Sendable {
    var channel: PersonChannel
    var at: Date
    var direction: PersonConversationDirection
    var snippet: String
    var sourceID: String?
    var sourceURL: URL?

    var id: String {
        let source = sourceID ?? sourceURL?.absoluteString ?? "\(at.timeIntervalSince1970):\(snippet)"
        return "\(channel.rawValue):\(source)"
    }
}

struct PersonNote: Identifiable, Sendable {
    var title: String
    var snippet: String
    var sourceID: String
    var id: String { sourceID }
}

struct PersonContext: Sendable {
    var identity: PersonIdentity
    var profileURL: URL?
    var role: String?
    var organisation: String?
    var summary: String?
    var coverage: [PersonChannelCoverage]
    var conversations: [PersonConversation]
    var notes: [PersonNote]
    var error: String?

    func coverage(for channel: PersonChannel) -> PersonChannelCoverage? {
        coverage.first { $0.channel == channel }
    }

    fileprivate static func unavailable(_ identity: PersonIdentity, status: PersonSourceStatus, reason: String) -> PersonContext {
        PersonContext(identity: identity, profileURL: nil, role: nil, organisation: nil, summary: nil,
                      coverage: PersonChannel.allCases.map {
                          PersonChannelCoverage(channel: $0, checkedAt: nil, status: status, detail: reason)
                      }, conversations: [], notes: [], error: reason)
    }
}

enum PersonContextLoader {
    /// The command is a trusted, owner-configured local executable and optional arguments.
    /// It receives {name,email} on stdin and returns one JSON object on stdout.
    static func load(identity: PersonIdentity, command: [String], timeout: TimeInterval = 5) async -> PersonContext {
        await Task.detached(priority: .userInitiated) {
            loadSynchronously(identity: identity, command: command, timeout: timeout)
        }.value
    }

    private static func loadSynchronously(identity: PersonIdentity, command: [String], timeout: TimeInterval) -> PersonContext {
        guard !identity.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .unavailable(identity, status: .unavailable, reason: "An email address is needed to match this person.")
        }
        guard let executable = command.first, !executable.isEmpty else {
            return .unavailable(identity, status: .unavailable, reason: "No person source is configured.")
        }
        guard executable.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: executable) else {
            return .unavailable(identity, status: .unavailable, reason: "The person source is unavailable.")
        }
        do {
            let data = try run(command: command, identity: identity, timeout: timeout)
            return try decode(data, identity: identity)
        } catch let error as SourceError {
            return .unavailable(identity, status: .error, reason: error.rawValue)
        } catch {
            return .unavailable(identity, status: .error, reason: "The person source could not be read.")
        }
    }

    private enum SourceError: String, Error {
        case launch = "The person source could not start."
        case timeout = "The person source timed out."
        case failed = "The person source failed."
        case tooLarge = "The person source returned too much data."
        case malformed = "The person source returned invalid data."
        case identity = "The person source returned a different person."
        case unsafeURL = "The person source returned an unsafe link."
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        Thread.sleep(forTimeInterval: 0.1)
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    private static func run(command: [String], identity: PersonIdentity, timeout: TimeInterval) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw SourceError.launch }
        defer {
            stop(process)
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        do {
            try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(identity))
            try input.fileHandleForWriting.close()
        } catch { throw SourceError.failed }

        let fd = output.fileHandleForReading.fileDescriptor
        let deadline = ProcessInfo.processInfo.systemUptime + (timeout > 0 ? timeout : 5)
        var data = Data()
        var ended = false
        var buffer = [UInt8](repeating: 0, count: 8192)
        while ProcessInfo.processInfo.systemUptime < deadline {
            if ended && !process.isRunning { break }
            if ended {
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            let ready = Darwin.poll(&descriptor, 1, Int32(max(0, min(remaining * 1000, 100))))
            if ready < 0 {
                if errno == EINTR { continue }
                throw SourceError.failed
            }
            if ready == 0 { continue }
            if descriptor.revents & Int16(POLLERR | POLLNVAL) != 0 { throw SourceError.failed }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 {
                ended = true
            } else if count > 0 {
                data.append(contentsOf: buffer[..<count])
                if data.count > 1_048_576 { throw SourceError.tooLarge }
            } else if errno != EINTR && errno != EAGAIN {
                throw SourceError.failed
            }
        }
        guard ended, !process.isRunning else { throw SourceError.timeout }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SourceError.failed }
        return data
    }

    private struct SourceResult: Decodable {
        struct Coverage: Decodable {
            var channel: PersonChannel
            var checkedAt: String?
            var status: PersonSourceStatus
            var detail: String?
        }
        struct Conversation: Decodable {
            var channel: PersonChannel
            var at: String
            var direction: PersonConversationDirection
            var snippet: String
            var sourceID: String?
            var sourceURL: String?
        }
        struct Note: Decodable {
            var title: String
            var snippet: String
            var sourceID: String
        }
        var person: PersonIdentity
        var profileURL: String?
        var role: String?
        var organisation: String?
        var summary: String?
        var coverage: [Coverage]
        var conversations: [Conversation]
        var notes: [Note]?
    }

    private static func date(_ value: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: value) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: value)
    }

    private static func safeURL(_ value: String?) throws -> URL? {
        guard let value else { return nil }
        guard let parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil,
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "::1", "localhost"].contains(host)),
              let url = parts.url else { throw SourceError.unsafeURL }
        return url
    }

    private static func decode(_ data: Data, identity: PersonIdentity) throws -> PersonContext {
        guard let result = try? JSONDecoder().decode(SourceResult.self, from: data) else { throw SourceError.malformed }
        let requested = identity.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let returned = result.person.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !returned.isEmpty, requested == returned else { throw SourceError.identity }
        let profileURL = try safeURL(result.profileURL)
        var seen = Set<PersonChannel>()
        var coverage = [PersonChannelCoverage]()
        for item in result.coverage {
            guard seen.insert(item.channel).inserted else { throw SourceError.malformed }
            let checkedAt = item.checkedAt.flatMap(date)
            guard item.checkedAt == nil || checkedAt != nil else { throw SourceError.malformed }
            if item.status == .current || item.status == .stale || item.status == .noHit {
                guard checkedAt != nil else { throw SourceError.malformed }
            }
            coverage.append(PersonChannelCoverage(channel: item.channel, checkedAt: checkedAt,
                                                  status: item.status, detail: item.detail))
        }
        for channel in PersonChannel.allCases where !seen.contains(channel) {
            coverage.append(PersonChannelCoverage(channel: channel, checkedAt: nil, status: .unavailable,
                                                  detail: "This channel was not provided."))
        }
        let conversations = try result.conversations.map { item -> PersonConversation in
            guard item.channel != .notes, let at = date(item.at), !item.snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let channel = coverage.first(where: { $0.channel == item.channel }),
                  channel.status == .current || channel.status == .stale else { throw SourceError.malformed }
            let sourceID = item.sourceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceURL = try safeURL(item.sourceURL)
            guard sourceID?.isEmpty == false || sourceURL != nil else { throw SourceError.malformed }
            return PersonConversation(channel: item.channel, at: at, direction: item.direction,
                                      snippet: item.snippet, sourceID: sourceID?.isEmpty == false ? sourceID : nil,
                                      sourceURL: sourceURL)
        }
        let notes = try (result.notes ?? []).map { item -> PersonNote in
            guard coverage.first(where: { $0.channel == .notes })?.status == .current,
                  !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  item.sourceID.hasPrefix("apple-notes-index:") else { throw SourceError.malformed }
            return PersonNote(title: item.title, snippet: item.snippet, sourceID: item.sourceID)
        }
        return PersonContext(identity: identity, profileURL: profileURL, role: result.role,
                             organisation: result.organisation, summary: result.summary,
                             coverage: coverage, conversations: conversations.sorted { $0.at > $1.at },
                             notes: notes, error: nil)
    }
}
