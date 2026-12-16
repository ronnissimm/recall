import Foundation

struct RecentCallGroup: Identifiable {
    enum Key: Hashable {
        case recent, pending, untyped, type(String)
    }

    let id: Key
    var calls: [CallItem]

    var heading: String? {
        switch id {
        case .recent: return nil
        case .pending: return "In progress or awaiting filing"
        case .untyped: return "No call type"
        case .type(let name): return name.replacingOccurrences(of: "_", with: " ")
        }
    }

    static func groups(_ calls: [CallItem], byType: Bool) -> [Self] {
        guard byType else { return [Self(id: .recent, calls: calls)] }
        // Keep the incoming newest-first order within each section and for the first appearance of each type.
        var result: [Self] = []
        for call in calls {
            let name = call.callType.trimmingCharacters(in: .whitespacesAndNewlines)
            let key: Key
            if !call.state.isFiled && call.state != .skipped { key = .pending }
            else { key = name.isEmpty ? .untyped : .type(name) }
            if let index = result.firstIndex(where: { $0.id == key }) {
                result[index].calls.append(call)
            } else {
                result.insert(Self(id: key, calls: [call]), at: key == .pending ? 0 : result.count)
            }
        }
        return result
    }
}
