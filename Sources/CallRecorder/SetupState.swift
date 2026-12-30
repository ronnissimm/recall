import Foundation

/// What "Set up with Claude" (by hand or the background run after install) has set, for the Setup
/// page: done once anything it writes differs from the defaults.
struct SetupState: Equatable {
    var about = ""
    var callTypes: [String] = []
    var coached: [String] = []
    var team = false
    var privateDB = false
    var otherDBs = 0
    var destinations: [String] = []
    var callLanguage = "auto"
    var outputLanguage = "English"

    init() {}

    init(_ c: Config) {
        about = c.aboutUs.trimmingCharacters(in: .whitespacesAndNewlines)
        callTypes = c.callTypes.keys.sorted()
        coached = c.feedbackCallTypes.filter { c.callTypes[$0] != nil }.sorted()
        team = !c.notionCallsURL.isEmpty
        privateDB = !c.privateNotionURL.isEmpty
        otherDBs = c.notionDatabases.count
        destinations = c.destinations.keys.sorted()
        callLanguage = c.callLanguage
        outputLanguage = c.outputLanguage
        // What Claude was told about the calls, and whether they have somewhere to go (see `done`).
        described = !about.isEmpty || c.callTypes != Config().callTypes
        somewhere = team || privateDB || otherDBs > 0 || !destinations.isEmpty
            || !c.notionCallsDatabase.isEmpty || !c.privateNotionDatabase.isEmpty
    }

    /// Set up with Claude has written something about the calls (aboutUs, call types).
    private(set) var described = false
    /// There is a place calls can be filed to, going by the settings alone.
    private(set) var somewhere = false
    /// What `calltypes.py summary` says (RoutingSummary), when it has been read: it knows the
    /// routing rules, so it wins over `somewhere`. nil: not read (yet).
    var nowhere: Bool?
    /// One plain sentence on where calls go, from the same helper; "" until it has been read.
    var routing = ""
    /// Done once a place for calls is chosen (this Mac alone counts, when the owner says so);
    /// describing the calls alone isn't that.
    var done: Bool { nowhere.map { !$0 } ?? somewhere }

    /// With the routing summary when it has been read (Routing.current), as the Settings page has it.
    static func now(_ c: Config) -> SetupState {
        var s = SetupState(c)
        if let r = Routing.current() { s.nowhere = r.nowhere; s.routing = r.line }
        return s
    }

    static func label(_ type: String) -> String { type.replacingOccurrences(of: "_", with: " ") }

    /// Short lines for the Settings page: what is set, and what still waits.
    var lines: [(String, String)] {
        var out: [(String, String)] = []
        if !about.isEmpty { out.append(("About your calls", about.count > 180 ? String(about.prefix(177)) + "…" : about)) }
        out.append(("Call types", callTypes.map(Self.label).joined(separator: ", ")))
        if !coached.isEmpty { out.append(("Coaching on", coached.map(Self.label).joined(separator: ", "))) }
        var filed: [String] = []
        if team { filed.append("team database") }
        if privateDB { filed.append("private database") }
        if otherDBs > 0 { filed.append(otherDBs == 1 ? "1 more database" : "\(otherDBs) more databases") }
        filed += destinations
        let waiting = "not chosen yet: notes stay on this Mac until you choose a Notion database or another place"
        if nowhere == true { out.append(("Filed to", waiting)) }
        else if !routing.isEmpty { out.append(("Filed to", routing)) }
        else { out.append(("Filed to", filed.isEmpty ? waiting : filed.joined(separator: ", "))) }
        let heard = callLanguage == "auto" ? "detected" : callLanguage
        let notes = outputLanguage == "match" ? "the call's language" : outputLanguage
        out.append(("Languages", "calls \(heard), notes in \(notes)"))
        return out
    }
}
