import Testing
@testable import CallRecorder

struct RemovalSheetTests {
    @Test func presetsIgnorePreviousCustomChoices() {
        let previous: Set<String> = ["summary", "brief"]
        #expect(RemovalMode.recording.selections(custom: previous) == ["media", "screens"])
        #expect(RemovalMode.summary.selections(custom: previous) == ["media", "screens", "transcript", "brief"])
        #expect(RemovalMode.forget.selections(custom: []) == ["media", "screens", "transcript", "summary", "brief", "forget"])
    }

    @Test func customCannotRequestWholeFolderDeletion() {
        let all: Set<String> = ["media", "screens", "transcript", "summary", "brief"]
        #expect(RemovalMode.custom.selections(custom: all.union(["forget", "unknown"])) == all)
        #expect(RemovalMode.custom.selections(custom: ["summary"]) == ["summary"])
        #expect(RemovalMode.custom.selections(custom: []).isEmpty)
    }
}
