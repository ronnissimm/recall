import CryptoKit
import Foundation

struct Workstreams: Codable, Equatable {
    struct Area: Identifiable, Codable, Equatable {
        var id = UUID()
        var name: String
    }

    struct Stream: Identifiable, Codable, Equatable {
        var id = UUID()
        var area: UUID
        var name: String
        var phrases: [String] = []
        var types: Set<String> = []
        var disabledTypes: Set<String> = []
        var archivedCalls: Set<String> = []
        var pinned = false
        var archived = false
    }

    var areas: [Area] = []
    var streams: [Stream] = []
    // An explicit selection (including an empty one) always wins over suggestions.
    var links: [String: Set<UUID>] = [:]
    var completed: Set<String> = []

    static func initial() -> Self {
        var board = Self()
        func area(_ name: String, _ topics: [(String, [String], Set<String>)]) {
            let area = Area(name: name)
            board.areas.append(area)
            for (name, phrases, types) in topics {
                board.streams.append(Stream(area: area.id, name: name, phrases: phrases, types: types))
            }
        }
        area("Fundraising & LPs", [
            ("Prospective LPs", ["fundraising", "prospective lp"], ["lp_pipeline"]),
            ("Investor relations", ["lp update", "investor relations"], ["lp_existing", "investor"])
        ])
        area("Investments", [
            ("Deal pipeline", ["deal flow", "investment committee"], ["deal_flow"]),
            ("Due diligence", ["due diligence"], [])
        ])
        area("Portfolio", [("Portfolio support", ["portfolio support"], ["portfolio"])])
        area("Research & thesis", [
            ("AI infrastructure", ["ai infrastructure", "ai compute", "inference demand"], []),
            ("AI security", ["ai security", "agentic security"], [])
        ])
        area("Ecosystem & events", [
            ("Events", ["panel invitation", "event planning"], ["event"]),
            ("Investor network", ["vc network"], ["vc_peer"])
        ])
        area("Fund operations", [
            ("Investor onboarding", ["kyc", "investor onboarding"], []),
            ("Fund reporting", ["fund reporting", "quarterly reporting"], [])
        ])
        area("Internal & strategy", [
            ("Fund strategy", ["fund strategy"], []),
            ("Team priorities", ["team priorities"], ["internal"])
        ])
        return board
    }

    static func key(_ parts: [String]) -> String {
        let input = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
    }

    static func words(_ value: String) -> String {
        value.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    func assignments(for entry: WorkCall) -> Set<UUID> {
        if let manual = links[entry.workKey] { return manual }
        let lines = ([entry.title] + (entry.notes?.subjects.map(\.title) ?? [])).map { " " + Self.words($0) + " " }
        let active = streams.filter { !$0.archived }
        let hits = active.filter { stream in
            stream.phrases.contains { phrase in
                let term = Self.words(phrase)
                return !term.isEmpty && lines.contains { $0.contains(" " + term + " ") }
            }
        }
        let type = entry.workType
        let matches = hits.isEmpty ? active.filter { $0.types.contains(type) && !$0.disabledTypes.contains(type) } : hits
        let key = entry.workKey
        let history = streams.filter { $0.archivedCalls.contains(key) }
        return Set((matches + history).map(\.id))
    }

    mutating func merge(_ from: UUID, into to: UUID) {
        guard let source = streams.first(where: { $0.id == from }), from != to,
              let target = streams.firstIndex(where: { $0.id == to && !$0.archived }) else { return }
        streams[target].types.formUnion(source.types)
        streams[target].disabledTypes.formUnion(source.disabledTypes)
        streams[target].archivedCalls.formUnion(source.archivedCalls)
        streams[target].phrases = Array(Set(streams[target].phrases + source.phrases)).sorted()
        for key in links.keys where links[key]?.contains(from) == true {
            links[key]?.remove(from)
            links[key]?.insert(to)
        }
        streams.removeAll { $0.id == from }
    }

    var valid: Bool {
        let areaIDs = Set(areas.map(\.id)), streamIDs = Set(streams.map(\.id))
        return !areas.isEmpty && areaIDs.count == areas.count && streamIDs.count == streams.count
            && streams.allSatisfy { areaIDs.contains($0.area) }
            && links.values.allSatisfy { $0.isSubset(of: streamIDs) }
    }

    static func read(_ url: URL) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard value.valid else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    func save(_ url: URL) throws {
        guard valid else { throw CocoaError(.fileWriteUnknown) }
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard fm.createFile(atPath: temp.path, contents: try JSONEncoder().encode(self),
                            attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? fm.removeItem(at: temp) }
        guard try Self.read(temp) == self else { throw CocoaError(.fileWriteUnknown) }
        if rename(temp.path, url.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

extension WorkCall {
    var workKey: String { Workstreams.key([id]) }

    func actionKey(_ action: Action) -> String {
        Workstreams.key([workKey, action.text, action.owner, action.due, String(action.seconds ?? -1)])
    }
}

struct WorkIndex {
    var calls: [WorkCall] = []
    var byStream: [UUID: [WorkCall]] = [:]
    var unassigned: [WorkCall] = []

    init(_ board: Workstreams, _ meetings: [WorkCall]) {
        calls = meetings.sorted { $0.start > $1.start }
        for call in calls {
            let ids = board.assignments(for: call)
            if ids.isEmpty { unassigned.append(call) }
            for id in ids { byStream[id, default: []].append(call) }
        }
    }
}
