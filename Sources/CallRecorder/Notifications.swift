import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

/// Notifications: posting them and acting on their buttons.
extension AppController {
    // MARK: notifications
    /// `id`: one notification per kind and call (noteID). A later one with the same id takes the
    /// place of the earlier one, so they don't pile up (with the Alerts style they stay on screen).
    /// `quiet`: into Notification Center without a banner or sound, for what a card on screen already
    /// says (the Ready card), so it is still there for someone who was away. When that card then
    /// closes by itself untouched, the same notice is posted again as a normal one (Filing.swift).
    /// `subtitle`: a short line under the title (what a filed call is and where it went).
    /// `about`: the call it is about, for the log only (`dir` also makes its actions act on that call).
    func notify(_ title: String, _ body: String, subtitle: String = "", url: String? = nil, action: String? = nil, category: String? = nil,
                dir: URL? = nil, about: URL? = nil, id: String? = nil, quiet: Bool = false) {
        // A call's notice carries what the call was about (its one-line summary): only its title and
        // length are logged, tagged with the call. Other notices (an update, a setting) are logged whole.
        if let call = about ?? dir {
            Log.call(call, "notify: \(title)\(subtitle.isEmpty ? "" : " [\(subtitle)]") (\(body.count) characters)")
        } else {
            Log.write("notify: \(title)\(subtitle.isEmpty ? "" : " [\(subtitle)]") — \(body)")
        }
        if let id { noteSerials[id, default: 0] += 1 }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.subtitle = subtitle
        if quiet { c.interruptionLevel = .passive }
        if let category { c.categoryIdentifier = category }
        var info: [String: String] = [:]
        if let url, Self.notionURL(url) != nil { info["url"] = url }
        if let action { info["action"] = action }
        if let dir { info["dir"] = dir.path }
        c.userInfo = info
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id ?? UUID().uuidString, content: c, trigger: nil))
    }

    /// The id of a call's notification of one kind: "recording" while it is recorded, "filing" for
    /// what became of it after (saved, filed, couldn't be filed), "share" for the team-or-private
    /// question, "deliver" for a destination that failed.
    nonisolated static func noteID(_ kind: String, _ dir: URL) -> String { "\(kind)|\(dir.lastPathComponent)" }

    /// Take a notification back (shown or still to be shown).
    func clearNotification(_ id: String) {
        noteSerials[id, default: 0] += 1
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    /// At start: a "Recording…" notification left on screen by a copy that stopped mid-call.
    func clearStaleRecordingNotices() {
        UNUserNotificationCenter.current().getDeliveredNotifications { notes in
            let stale = notes.map { $0.request.identifier }.filter { $0.hasPrefix("recording|") }
            if !stale.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: stale) }
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // A quiet one (what the Ready card already says) only goes into the list.
        notification.request.content.interruptionLevel == .passive ? [.list] : [.banner, .list]
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        // Seen: a quiet notice the owner clicked is not posted again as a banner.
        let seenID = response.notification.request.identifier
        await MainActor.run { self.noteSerials[seenID, default: 0] += 1 }
        if response.actionIdentifier.hasPrefix("share-"),
           let path = response.notification.request.content.userInfo["dir"] as? String {
            let choice = String(response.actionIdentifier.dropFirst("share-".count))
            await MainActor.run { self.decide(URL(fileURLWithPath: path, isDirectory: true), choice) }
            return
        }
        if response.actionIdentifier == "refile-private",
           let path = response.notification.request.content.userInfo["dir"] as? String {
            // "Make private" on the "Filed to your team" notice: the same as the card's button.
            let dir = URL(fileURLWithPath: path, isDirectory: true)
            await MainActor.run { self.makePrivate(dir) }
            return
        }
        if response.actionIdentifier == "refile-share",
           let path = response.notification.request.content.userInfo["dir"] as? String {
            // "Share with team…" on a privately filed call's notice: asked on a card first.
            await MainActor.run { self.confirmRefile(URL(fileURLWithPath: path, isDirectory: true), nil, "shared") }
            return
        }
        if response.actionIdentifier == "file-again",
           let path = response.notification.request.content.userInfo["dir"] as? String {
            let dir = URL(fileURLWithPath: path, isDirectory: true)
            await MainActor.run {
                // Filed (or asking where it goes) meanwhile, by its own retry: nothing to do.
                let settled = [".filed", ".asking", ".skipped", ".merged"].contains {
                    FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
                }
                guard !settled, !self.processor.holds(dir) else { return }
                self.retry(dir: dir)
            }
            return
        }
        if response.notification.request.content.categoryIdentifier == "send",
           let path = response.notification.request.content.userInfo["dir"] as? String {
            // Clicked "Send this call?": the card again, so it can be answered.
            await MainActor.run { self.askToSend(URL(fileURLWithPath: path, isDirectory: true)) }
            return
        }
        if ["share", "share-personal"].contains(response.notification.request.content.categoryIdentifier) {
            // Clicked the banner itself: the question's card (again, when it was closed).
            if let path = response.notification.request.content.userInfo["dir"] as? String {
                await MainActor.run { self.showQuestion(URL(fileURLWithPath: path, isDirectory: true)) }
            }
            return
        }
        if response.actionIdentifier == "explain" {
            await MainActor.run { self.liveAsk(.explain) }
            return
        }
        if response.actionIdentifier == "summarize" {
            await MainActor.run { self.liveAsk(.summarize) }
            return
        }
        if response.notification.request.content.userInfo["action"] as? String == "login" {
            await MainActor.run { self.openClaudeLogin(force: true) }
            return
        }
        if response.notification.request.content.userInfo["action"] as? String == "types" {
            await MainActor.run { self.welcome.show(page: .settings, section: .after) }
            return
        }
        if response.notification.request.content.userInfo["action"] as? String == "askmenu" {
            await MainActor.run { self.showMenuAtPointer() }   // the menu has Record / Skip for that call
            return
        }
        if response.notification.request.content.userInfo["action"] as? String == "whatsnew" {
            await MainActor.run { self.welcome.show(whatsNew: true) }
            return
        }
        if response.notification.request.content.userInfo["action"] as? String == "settings" {
            await MainActor.run { self.welcome.show(page: .settings) }
            return
        }
        if response.notification.request.content.userInfo["action"] as? String == "where" {
            // No place for calls yet: where that is chosen.
            await MainActor.run { self.welcome.show(page: .settings, section: .after) }
            return
        }
        if response.notification.request.content.userInfo["action"] as? String == "setup" {
            await MainActor.run { self.setUpWithClaude() }
            return
        }
        if let s = response.notification.request.content.userInfo["url"] as? String, let u = Self.notionURL(s) {
            await MainActor.run { _ = NSWorkspace.shared.open(u) }
        }
    }
}
