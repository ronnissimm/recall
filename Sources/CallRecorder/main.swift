import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

let args = CommandLine.arguments
// Recordings, transcripts and logs are private: files this app (and the pipeline it starts) creates are owner-only.
umask(0o077)
CLI.runIfAsked(args)

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
MainActor.assumeIsolated { DockPresence.install(on: app, controller: controller) }
// Keep the elapsed time in the menu bar and on the corner badge ticking.
// .common: also while a menu is open.
let clock = Timer(timeInterval: 1, repeats: true) { _ in
    if case .recording = controller.state {
        controller.showRecordingTime()
        MainActor.assumeIsolated { MenuBarGroup.shared.changed(quiet: true) }
    }
}
RunLoop.main.add(clock, forMode: .common)
app.run()
