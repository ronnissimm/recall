import Foundation

/// New call types Claude suggests from recent calls (pipeline/suggest_types.py), for the Settings page.
struct TypeSuggestion: Codable, Hashable {
    var name: String
    var description: String
    var count: Int
    var examples: [String]

    struct File: Codable { var checked: Double?; var suggestions: [TypeSuggestion]? }
    static var fileURL: URL { Config.supportDir.appendingPathComponent("setup/type-suggestions.json") }

    /// What the file says now: when it was last made, and what it still offers.
    static func read() -> (checked: Date?, suggestions: [TypeSuggestion]) {
        guard let d = try? Data(contentsOf: fileURL), let f = try? JSONDecoder().decode(File.self, from: d) else { return (nil, []) }
        return (f.checked.map { Date(timeIntervalSince1970: $0) }, f.suggestions ?? [])
    }
}

/// The call types and where each one goes, as `pipeline/calltypes.py show` prints them, for the
/// Settings page's "Call types" card. The pipeline works out the places (the same routing the filing
/// uses), so the app only shows them.
struct CallTypesInfo: Codable, Equatable {
    struct Option: Codable, Hashable {
        var value: String
        var label: String
    }
    struct Row: Codable, Equatable, Identifiable {
        var name: String
        var description: String
        var coaching: Bool
        /// The picker's value: a place, "default" (no rule of its own), or "" when it goes to several.
        var choice: String
        var choiceLabel: String
        var several: Bool
        /// Set when the calls really go somewhere else for now (a place that isn't set up).
        var note: String
        /// The owner really is asked after each such call (also a type on Default when the default
        /// asks). Absent from an older pipeline's answer.
        var asks: Bool?
        var id: String { name }
    }
    var types: [Row]
    /// Calls of every other type (sharingDefault); its name is "".
    var other: Row
    /// Personal calls: on this Mac only unless the owner picks a place (sharing.personal). Absent
    /// from an older pipeline's answer.
    var personal: Row?
    var options: [Option]
    /// What the personal row offers: the places, without "Ask after the call".
    var personalOptions: [Option]?
    var defaultLabel: String

    static func parse(_ data: Data) -> CallTypesInfo? { try? JSONDecoder().decode(CallTypesInfo.self, from: data) }

    /// What a row's picker offers: Default (not for the other-types row), the places that are set
    /// up, and the row's own value when it is none of those (a place not set up, a Notion link).
    func picks(for row: Row, withDefault: Bool) -> [Option] {
        var out: [Option] = withDefault ? [Option(value: "default", label: defaultLabel)] : []
        out += row.name == "personal" ? (personalOptions ?? options.filter { $0.value != "ask" }) : options
        if !out.contains(where: { $0.value == row.choice }) { out.append(Option(value: row.choice, label: row.choiceLabel)) }
        return out
    }
}
