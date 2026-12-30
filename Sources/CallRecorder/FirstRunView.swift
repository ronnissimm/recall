import AppKit
import SwiftUI

/// The first time: one page. macOS's permissions (without them nothing is recorded), and the AI if
/// it needs a choice. Everything else is optional and in Settings; Claude starts the setup by itself
/// once it is signed in.
struct FirstRunView: View {
    @ObservedObject var model: MainModel
    /// macOS was asked (or has nothing left to ask): the page's one button then ends the first run.
    @State private var asked = false

    private var allowed: Bool { ["screen", "mic"].allSatisfy { id in model.checks.contains { $0.id == id && $0.ok == true } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Welcome to Call Recorder").font(.largeTitle.bold())
            Text("It works by itself. When a call starts it records, and the menu bar icon turns into a red ● with a timer. After the call, \(AI.name) writes the notes and coaching, and a card in the corner opens the review.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if AIChoiceCard.worthShowing { AIChoiceCard(model: model) }
                    permissions
                    // On by default and it sends names out, so it is said here.
                    Note("To know who you're meeting, \(AI.name) also searches the web for guests' names and companies (only words from the invite). Turn it off, connect your tools and change the live keys in Settings, any time.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 12) {
                if asked && !allowed { Note("macOS may ask you to reopen Call Recorder after Screen Recording: that's expected.") }
                Spacer()
                if asked || allowed {
                    Button("Done") { model.finishFirstRun() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                } else {
                    // The answers show up by themselves (the rows are read again every few seconds).
                    Button("Allow access…") { asked = true; model.actions.askPermissions() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(28)
    }

    private var permissions: some View {
        Card {
            Text("Allow Call Recorder to hear and see the call").font(.headline)
            Note("Only the call app's sound and window are recorded, never your other apps. Calendar is optional: it puts a Join button before each meeting and tells who a call is with. Work meetings not in the Mac's Calendar app? Settings → Before a call → Your calendar has two other ways.")
            ForEach(model.checks.filter { ["screen", "mic", "notifications", "calendar"].contains($0.id) }) { c in
                CheckRow(model: model, check: c)
            }
            // Signed out: nothing is written without it. Shown only once the check has found that.
            ForEach(model.checks.filter { $0.id == "claude" && $0.ok == false && $0.fix == "signin" }) { c in CheckRow(model: model, check: c) }
        }
    }
}
