import Testing
import Foundation
@testable import CallRecorder

/// The "Call types" card reads what pipeline/calltypes.py show prints, and builds each picker from it.
@Suite struct CallTypesTests {
    static let shown = """
    {"types": [
      {"name": "sales", "description": "a sale", "coaching": true, "rule": "shared",
       "effective": {"place": "local", "destinations": [], "label": "Only this Mac"}, "several": false,
       "note": "No team database is set up yet: these calls go to Only this Mac for now.",
       "choice": "shared", "choiceLabel": "Team database (not set up)"},
      {"name": "hiring", "description": "an interview", "coaching": false, "rule": null,
       "effective": {"place": "ask", "destinations": [], "label": "Ask after the call"}, "several": false,
       "note": "", "choice": "default", "choiceLabel": "Default (Ask after the call)"},
      {"name": "board", "description": "the board", "coaching": false, "rule": ["private", "vault"],
       "effective": {"place": "private", "destinations": ["vault"], "label": "Private database + vault"}, "several": true,
       "note": "Goes to several places. Change it with Claude.", "choice": "", "choiceLabel": "Several: Private database + vault"}],
     "other": {"name": "", "description": "", "coaching": false, "rule": "ask",
       "effective": {"place": "ask", "destinations": [], "label": "Ask after the call"}, "several": false,
       "note": "", "choice": "ask", "choiceLabel": "Ask after the call"},
     "options": [{"value": "private", "label": "Private database"}, {"value": "ask", "label": "Ask after the call"},
                 {"value": "local", "label": "Only this Mac"}],
     "defaultLabel": "Default (Ask after the call)"}
    """

    @Test func readsWhatThePipelinePrints() {
        guard let info = CallTypesInfo.parse(Data(Self.shown.utf8)) else {
            Issue.record("the sample doesn't parse")
            return
        }
        #expect(info.types.map(\.name) == ["sales", "hiring", "board"])
        #expect(info.types[0].coaching && !info.types[1].coaching)
        #expect(info.types[2].several && info.types[2].choiceLabel == "Several: Private database + vault")
        #expect(info.other.choice == "ask")
        #expect(CallTypesInfo.parse(Data("not json".utf8)) == nil)
    }

    @Test func pickerOffersDefaultThePlacesAndTheCurrentValue() {
        guard let info = CallTypesInfo.parse(Data(Self.shown.utf8)) else {
            Issue.record("the sample doesn't parse")
            return
        }
        // A place that isn't set up is still shown as the current value, last.
        let sales = info.picks(for: info.types[0], withDefault: true)
        #expect(sales.map(\.value) == ["default", "private", "ask", "local", "shared"])
        #expect(sales.last?.label == "Team database (not set up)")
        #expect(info.picks(for: info.types[1], withDefault: true).map(\.value) == ["default", "private", "ask", "local"])
        // The row for every other call has no Default.
        #expect(info.picks(for: info.other, withDefault: false).map(\.value) == ["private", "ask", "local"])
        // An older pipeline's answer has no personal row.
        #expect(info.personal == nil)
    }

    @Test func personalRowNeverOffersAsk() {
        let json = Self.shown.replacingOccurrences(of: "\"defaultLabel\":", with: """
            "personal": {"name": "personal", "description": "non-work", "coaching": false, "rule": "local", "asks": false,
              "effective": {"place": "local", "destinations": [], "label": "Only this Mac"}, "several": false,
              "note": "", "choice": "local", "choiceLabel": "Only this Mac"},
            "personalOptions": [{"value": "private", "label": "Private database"}, {"value": "local", "label": "Only this Mac"}],
            "defaultLabel":
            """)
        guard let info = CallTypesInfo.parse(Data(json.utf8)), let p = info.personal else {
            Issue.record("the sample doesn't parse")
            return
        }
        #expect(info.picks(for: p, withDefault: false).map(\.value) == ["private", "local"])
        // Without personalOptions (never written so, but safe): the places less "ask".
        var older = info
        older.personalOptions = nil
        #expect(older.picks(for: p, withDefault: false).map(\.value) == ["private", "local"])
    }
}
