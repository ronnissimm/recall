import AppKit
import SwiftUI

struct FirstRunView: View {
    @ObservedObject var model: MainModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Welcome to Call Recorder").font(.largeTitle.bold())
            Text("With permission, Call Recorder can record calls automatically. The menu bar shows a red timer during recording. Choose how to process calls below.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    permissions
                    Card { LocalModelSettings(model: model) }
                    if ExternalAccess.approved() && Config.peek().llmBackend != "openai" {
                        if AIChoiceCard.worthShowing { AIChoiceCard(model: model) }
                        Note("For meeting briefs, \(AI.name) can search the web for guests’ names and companies from the invite. You can change this under Settings → Before a call.")
                    }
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
            Note("Only the call app's sound and window are recorded, never your other apps. Calendar is optional: it tells who a call is with.")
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
