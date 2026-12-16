import Foundation
import Testing
@testable import CallRecorder

struct RecentCallGroupTests {
    private func call(_ id: String, _ type: String, _ state: CallState = .filed) -> CallItem {
        CallItem(id: URL(fileURLWithPath: "/tmp/" + id), title: "Same title", started: nil,
                 seconds: nil, app: "", state: state, callType: type, place: "", notion: nil,
                 note: nil, hasReview: false)
    }

    @Test func keepsUrgentRowsVisibleAndPreservesEveryCall() {
        let rows = [call("a", "design_review"), call("b", "sales"), call("c", "design_review", .kept),
                    call("d", "sales", .asking), call("e", "", .manual), call("f", "", .skipped)]
        let groups = RecentCallGroup.groups(rows, byType: true)
        #expect(groups.map(\.id) == [.pending, .type("design_review"), .type("sales"), .untyped])
        #expect(groups.map { $0.calls.map { $0.id.lastPathComponent } } == [["d","e"],["a","c"],["b"],["f"]])
        #expect(groups[1].heading == "design review")
        let original = RecentCallGroup.groups(rows, byType: false)
        #expect(original.count == 1 && original.first?.calls == rows)
        #expect(original.first?.heading == nil)
    }

    @Test func changingTypeMovesTheRow() {
        var rows = [call("a", "one"), call("b", "two")]
        rows[0].callType = "two"
        #expect(RecentCallGroup.groups(rows, byType: true).count == 1)
        #expect(RecentCallGroup.groups([], byType: true).isEmpty)
    }
}
