import Foundation
import UserNotifications

struct DeletionReport: Decodable {
    let token: String
    var lines: [String]
}

/// Delete call data… (meeting_removal.py): a preview first, then the deletion of exactly that.
enum DeletionBridge {
    /// Posted once files of a call were deleted; the object is its folder.
    static let completed = Notification.Name("MeetingDeletionCompleted")

    struct Failure: LocalizedError, Decodable {
        let error: String
        var errorDescription: String? { error }
    }

    @MainActor static func run(folder: URL, selections: Set<String>, token: String? = nil) async throws -> DeletionReport {
        let root = Config.peek().recordingsURL
        guard CallParts.isFolderName(folder.lastPathComponent),
              folder.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path
        else { throw Failure(error: "Select a recording in the configured calls folder.") }
        // The path as the settings give it, which the helper compares with (the folder may be a link).
        let args = [root.appendingPathComponent(folder.lastPathComponent).path, selections.sorted().joined(separator: ","), token ?? ""]
        let report = try await Task.detached(priority: .userInitiated) {
            guard let result = Pipeline.run(script: "meeting_removal.py", args: args), result.ok else {
                throw Failure(error: "The removal helper stopped. Check the call before trying again.")
            }
            let decoder = JSONDecoder()
            if let failure = try? decoder.decode(Failure.self, from: result.out) { throw failure }
            return try decoder.decode(DeletionReport.self, from: result.out)
        }.value
        if token != nil {
            let ids = ["recording", "filing", "share", "deliver", "discard"].map { AppController.noteID($0, folder) }
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: ids)
            center.removeDeliveredNotifications(withIdentifiers: ids)
            Log.call(folder, "deleted by the owner: \(selections.contains("forget") ? "the whole call" : selections.sorted().joined(separator: ", "))")
            NotificationCenter.default.post(name: completed, object: folder)
        }
        return report
    }
}
