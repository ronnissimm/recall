import Foundation
import Testing
@testable import CallRecorder

struct CallTaskReviewTests {
    @Test func onlyTheReviewedTextCanBeSentOnce() throws {
        let excerpt = "Alex will deliver the prototype on Friday."
        let prompts = Set(CallReviewTask.allCases.map { $0.prompt(excerpt) })
        #expect(prompts.count == 8)
        for prompt in prompts {
            #expect(prompt.hasSuffix(excerpt))
            let request = ReviewedRequest(model: "example-1", text: prompt)
            var stage = CallTaskReview.Stage.editing
            #expect(stage.approve(active: true, covered: false) == nil)
            stage = .reviewing(request)
            #expect(stage.approve(active: false, covered: false) == nil)
            #expect(stage.approve(active: true, covered: true) == nil)
            let sent = stage.approve(active: true, covered: false)
            #expect(sent?.text == prompt)
            #expect(sent?.model == "example-1")
            #expect(stage.approve(active: true, covered: false) == nil)
        }
    }

    @Test func isolatedRequest() {
        #expect(ReviewedRequest.usesDefaultHome(nil))
        #expect(!ReviewedRequest.usesDefaultHome("/alternate/account"))
        for id in ["--help", "one two", "a\nb", "/tmp/file"] { #expect(!ReviewedRequest.validModel(id)) }
        for id in ["", "example-1.2"] {
            #expect(ReviewedRequest.validModel(id))
            let request = ReviewedRequest(model: id, text: "Synthetic sensitive text")
            let args = request.arguments
            #expect(args.contains("--model") == !id.isEmpty)
            #expect(!args.joined().contains(request.text))
            #expect(args.last == "-")
            for flag in ["--ephemeral", "--ignore-user-config", "--ignore-rules", "read-only",
                         "forced_login_method=\"chatgpt\"", "web_search=\"disabled\""] {
                #expect(args.contains(flag))
            }
        }
    }

    @Test func flaggedRemarksBlockReview() throws {
        for marker in [".personal-decision", "personal.json", ".personal-remarks.json", "ask.json"] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            try Data("{}".utf8).write(to: folder.appendingPathComponent("meta.json"))
            try Data(#"{"call_type":"business"}"#.utf8).write(to: folder.appendingPathComponent("result.json"))
            #expect(CallReviewTask.permitted(folder))
            let remarks = #"[{"quote":"Synthetic remark"}]"#
            let value = marker == "ask.json" ? "{\"personal\":\(remarks)}" : marker == ".personal-decision" ? "omit" : remarks
            try Data(value.utf8).write(to: folder.appendingPathComponent(marker))
            #expect(!CallReviewTask.permitted(folder))
        }
    }

    @Test func recheckPrivacyAndRejectLinkedTranscripts() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try Data("{}".utf8).write(to: file("meta.json"))
        let transcript = file("transcript.md")
        try Data("Sample".utf8).write(to: transcript)
        #expect(CallReviewTask.transcript(folder) == nil)
        try Data(#"{"call_type":"business"}"#.utf8).write(to: file("result.json"))
        #expect(CallReviewTask.transcript(folder) == "Sample")
        try FileManager.default.linkItem(at: transcript, to: file("copy"))
        #expect(CallReviewTask.transcript(folder) == nil)
        try Data("personal".utf8).write(to: file(".call-type"))
        #expect(!CallReviewTask.permitted(folder))
    }
}
