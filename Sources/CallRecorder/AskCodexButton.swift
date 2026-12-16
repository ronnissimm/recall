import AppKit
import SwiftUI

struct AskCodexButton: View {
    private let context: String
    @State private var showingSheet = false

    init(context: String = "") {
        self.context = context
    }

    var body: some View {
        Button("Ask Codex", systemImage: "bubble.left") {
            showingSheet = true
        }
        .sheet(isPresented: $showingSheet) {
            AskCodexSheet(context: context)
        }
    }
}

struct AskCodexSheet: View {
    enum Stage {
        case editing
        case reviewing(AskRequest)
        case sending
        case answer(String)
        case failed

        mutating func approve(active: Bool, covered: Bool) -> AskRequest? {
            guard active, !covered, case .reviewing(let request) = self else { return nil }
            self = .sending
            return request
        }
    }

    let context: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appearsActive) private var active
    @State private var covered = false
    @State private var draft = ""
    @State private var model = AskModel.luna
    @State private var stage = Stage.editing
    @State private var operation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Ask Codex").font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Text("Send once shares the reviewed prompt with OpenAI even when automatic processing is local. Your default model stays unchanged. Requires the ChatGPT app and Codex signed in with ChatGPT.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            if covered || !active {
                VStack(spacing: 12) {
                    Label("Content hidden", systemImage: "eye.slash")
                    Button("Reveal") { covered = false }
                        .disabled(!active)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
            }
        }
        .padding(22)
        .frame(width: 580, height: 500)
        .onChange(of: active) { _, isActive in
            if !isActive { covered = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            covered = true
        }
        .onDisappear {
            operation?.cancel()
            operation = nil
            stage = .editing
            draft = ""
        }
    }

    @ViewBuilder
    private var content: some View {
        switch stage {
        case .editing:
            Picker("Model", selection: $model) {
                ForEach(AskModel.allCases, id: \.self) { choice in
                    Text(verbatim: choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            HStack {
                Text("Prompt").font(.headline)
                Spacer()
                if !context.isEmpty {
                    Button("Append brief to prompt") {
                        if !draft.isEmpty { draft += "\n\n" }
                        draft += context
                    }
                }
            }
            TextEditor(text: $draft)
                .autocorrectionDisabled()
                .font(.body.monospaced())
                .accessibilityLabel("Prompt")
                .border(.separator)
            HStack {
                Text("Remove any private details you do not want to share.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Review prompt") { stage = .reviewing(AskRequest(model: model, text: draft)) }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .reviewing(let request):
            Text("Full prompt for \(request.model.rawValue)").font(.headline)
            plainText(request.text)
            HStack {
                Button("Send once to OpenAI", action: sendOnce)
                    .buttonStyle(.borderedProminent)
                Spacer()
                Button("Edit prompt") { stage = .editing }
            }
        case .sending:
            ProgressView("Waiting for OpenAI… Closing this window cannot recall the request.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .answer(let answer):
            Text("Reply from \(model.rawValue)").font(.headline)
            plainText(answer)
        case .failed:
            Text("No reply received. OpenAI may have received your prompt. Check your Codex ChatGPT sign-in and model access before trying again.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button("Return to prompt") { stage = .editing }
        }
    }

    private func plainText(_ text: String) -> some View {
        ScrollView {
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sendOnce() {
        guard let request = stage.approve(active: active, covered: covered) else { return }
        operation = Task {
            do {
                let reply = try await request.send()
                if !Task.isCancelled { stage = .answer(reply) }
            } catch {
                if !Task.isCancelled { stage = .failed }
            }
            operation = nil
        }
    }
}
