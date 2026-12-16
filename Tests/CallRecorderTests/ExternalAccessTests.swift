import Foundation
import Testing
@testable import CallRecorder

@Suite struct ExternalAccessTests {
    @Test func directModelTakesPrecedenceOverSavedCLI() {
        for provider in ["claude", "openai"] {
            var keys = ["aiProvider": provider, "llmBackend": "openai", "localModelID": "test-local"]
            #expect(AI.directLabel(keys) == "test-local")
            keys["localModelID"] = " "
            #expect(AI.directLabel(keys) == "Local model")
            keys["llmBackend"] = ""
            #expect(AI.directLabel(keys) == nil)
        }
    }

    @Test func requiresAnExplicitBooleanApproval() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(!ExternalAccess.approved(in: file))
        try Data(#"{"externalAccessApproved":"true"}"#.utf8).write(to: file)
        #expect(!ExternalAccess.approved(in: file))
        try Data(#"{"externalAccessApproved":1}"#.utf8).write(to: file)
        #expect(!ExternalAccess.approved(in: file))
        try Data(#"{"externalAccessApproved":true}"#.utf8).write(to: file)
        #expect(ExternalAccess.approved(in: file))
    }

    @Test func existingCLIConfigurationStillWorks() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"ownerName":"Alex"}"#.utf8).write(to: file)
        #expect(ExternalAccess.approved(in: file))
    }

    @Test func localProcessingNeedsAnExplicitLoopbackRoute() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let valid = #"{"ownerName":"Alex","llmBackend":"openai","localModelID":"local-model","openaiBaseUrl":"http://127.0.0.1:1234/v1","directApiLocalOnly":true,"externalAccessApproved":false}"#
        try Data(valid.utf8).write(to: file)
        #expect(ExternalAccess.localModelConfigured(in: file))
        #expect(ExternalAccess.processingAllowed(in: file))
        #expect(!ExternalAccess.processingAllowed(in: file, deliveryOnly: true))
        #expect(!ExternalAccess.approved(in: file))

        for endpoint in ["http://localhost:1234/v1", "http://127.0.0.1:1234/v1/other",
                         "http://127.0.0.1:0/v1", "https://example.com/v1"] {
            #expect(!ExternalAccess.validLoopbackEndpoint(endpoint))
        }
        try Data(valid.replacingOccurrences(of: "directApiLocalOnly\":true", with: "directApiLocalOnly\":1").utf8).write(to: file)
        #expect(!ExternalAccess.processingAllowed(in: file))
    }
}
