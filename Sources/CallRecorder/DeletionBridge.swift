import Foundation
import UserNotifications

struct DeletionReport: Decodable {
    let token: String
    var lines: [String]
}

enum DeletionBridge {
    struct Failure: LocalizedError, Decodable {
        let error: String
        var errorDescription: String? { error }
    }

    @MainActor static func run(folder: URL, selections: Set<String>, token: String? = nil,
                               prepHash: String? = nil) async throws -> DeletionReport {
        guard CallParts.isFolderName(folder.lastPathComponent),
              folder.deletingLastPathComponent().standardizedFileURL.path == Config.peek().recordingsURL.standardizedFileURL.path
        else { throw Failure(error: "Select a recording in the configured calls folder.") }
        let args = [folder.path, selections.sorted().joined(separator: ","), token ?? "", prepHash ?? ""]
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
            NotificationCenter.default.post(name: Notification.Name("MeetingDeletionCompleted"), object: folder,
                                            userInfo: ["choices": selections])
        }
        return report
    }
}
