import AppKit
import SwiftUI

/// The first time: one page. macOS's permissions (without them nothing is recorded), and the AI if
/// it needs a choice. Everything else is optional and in Settings; Claude starts the setup by itself
/// once it is signed in.
struct FirstRunView: View {
    @ObservedObject var model: MainModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Welcome to Call Recorder").font(.largeTitle.bold())
            Text("It works by itself. When a call starts it records, and the menu bar icon turns into a red ● with a timer. After the call, \(AI.name) writes the notes and coaching, files them by your rules, and a card in the corner opens the review.")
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
            HStack {
                Spacer()
                Button("Done") { model.finishFirstRun() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
    }

    private var permissions: some View {
        Card {
            HStack {
                Text("Allow Call Recorder to hear and see the call").font(.headline)
                Spacer()
                Button("Check again") { model.refreshPermissions() }.controlSize(.small)
            }
            Note("Only the call app's sound and window are recorded, never your other apps. Calendar is optional: it puts a Join button before each meeting and tells who a call is with. Work meetings not in the Mac's Calendar app? Settings → Before a call → Your calendar has two other ways.")
            ForEach(model.checks.filter { ["screen", "mic", "notifications", "calendar"].contains($0.id) }) { c in
                CheckRow(model: model, check: c)
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                // The answers show up by themselves (the rows are read again every few seconds).
                Button("Ask me now") { model.actions.askPermissions() }.buttonStyle(.borderedProminent)
                Note("macOS may ask you to reopen Call Recorder after Screen Recording: that's expected.")
            }
        }
    }
}
