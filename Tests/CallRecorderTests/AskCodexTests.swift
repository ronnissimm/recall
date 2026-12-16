import Foundation
import Testing
@testable import CallRecorder

struct AskCodexTests {
    @Test func onlyVisibleReviewCanSendOnce() throws {
        var state = AskCodexSheet.Stage.editing
        #expect(state.approve(active: true, covered: false) == nil)
        var draft = "Synthetic Orchard meeting"
        state = .reviewing(AskRequest(model: .terra, text: draft))
        draft += " excluded"
        #expect(state.approve(active: false, covered: false) == nil)
        #expect(state.approve(active: true, covered: true) == nil)
        let first = state.approve(active: true, covered: false)
        let approved = try #require(first)
        #expect(approved.model == .terra)
        #expect(approved.text == "Synthetic Orchard meeting")
        #expect(approved.text != draft)
        #expect(state.approve(active: true, covered: false) == nil)
        state = .failed
        #expect(state.approve(active: true, covered: false) == nil)
    }

    @Test func isolatedCLI() {
        for model in AskModel.allCases {
            let request = AskRequest(model: model, text: "Fixture private prompt")
            let args = request.arguments
            #expect(!args.joined().contains(request.text))
            #expect(args.last == "-")
            #expect(args.contains(model.rawValue))
            for flag in ["--ephemeral", "--ignore-user-config", "--ignore-rules", "read-only",
                         "forced_login_method=\"chatgpt\"", "web_search=\"disabled\""] {
                #expect(args.contains(flag))
            }
            for tool in ["apps", "plugins", "memories", "hooks", "shell_tool", "computer_use", "browser_use", "multi_agent"] {
                #expect(zip(args, args.dropFirst()).contains { $0 == "--disable" && $1 == tool })
            }
        }
    }
}
