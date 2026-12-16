import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct LinkedInTarget: Identifiable, Equatable {
    let id: URL

    init?(_ value: String) {
        let input = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: input),
              parts.scheme?.lowercased() == "https",
              let host = parts.percentEncodedHost?.lowercased(),
              ["www.linkedin.com", "linkedin.com"].contains(host),
              parts.user == nil, parts.password == nil, parts.port == nil,
              let match = parts.percentEncodedPath.wholeMatch(of: #/\/in\/([a-zA-Z0-9-]+)\/?/#),
              let url = URL(string: "https://www.linkedin.com/in/\(match.1)") else { return nil }
        id = url
    }

    func allows(_ url: URL?) -> Bool {
        guard let url else { return false }
        return LinkedInTarget(url.absoluteString) == self
    }
}

struct LinkedInDetails: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let text: String

    init?(target: LinkedInTarget?, notes: String) {
        let body = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target, !body.isEmpty else { return nil }
        text = "\(target.id.absoluteString)\n\n\(body)\n"
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let string = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        text = string
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
