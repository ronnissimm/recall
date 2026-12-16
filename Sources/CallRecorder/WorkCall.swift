import Foundation

struct WorkCall: Identifiable {
    struct TimedNote: Equatable {
        let title: String
        let detail: String
        let seconds: Int?
    }

    struct Action: Equatable {
        let text: String
        let owner: String
        let due: String
        let seconds: Int?
    }

    struct Notes: Equatable {
        let summary: String
        let subjects: [TimedNote]
        let actions: [Action]
        let followups: [TimedNote]
    }


    let title: String
    let start: Date
    let callFolder: URL
    let notes: Notes?
    let workType: String
    var id: String { callFolder.standardizedFileURL.path }

    static func recorded(in root: URL) -> [WorkCall] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                   options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap { folder in
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let meta = json(folder.appendingPathComponent("meta.json")),
                  let start = date(meta["startedAt"]), (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return nil }
            let result = json(folder.appendingPathComponent("result.json")) ?? [:]
            let rawTitle = (result["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.flatMap { $0.isEmpty ? nil : $0 } ?? CallTitle.fromMeta(meta)
            let override = (try? String(contentsOf: folder.appendingPathComponent(".call-type"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let call = json(folder.appendingPathComponent("call.json")) ?? [:]
            let asking = json(folder.appendingPathComponent("ask.json")) ?? [:]
            let isPersonal: Bool
            if let override, !override.isEmpty {
                isPersonal = override == "personal"
            } else {
                isPersonal = (result["call_type"] as? String) == "personal"
                    || (call["call_type"] as? String) == "personal"
                    || (asking["call_type"] as? String) == "personal"
                    || meta["personal"] as? Bool == true
            }
            let type = (result["call_type"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let restricted = ["personal", "empty", "skipped", "private"]
            let labels = [type, override, call["call_type"] as? String, asking["call_type"] as? String].compactMap { $0 }
            let eligible = !isPersonal && meta["personal"] as? Bool != true && !type.isEmpty
                && !labels.contains { restricted.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
                && (override == nil || override == type)
                && [.filed, .kept].contains(CallState.of(folder))
                && ![".merged", ".short", ".skipped"].contains { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }

            guard eligible else { return nil }
            return WorkCall(title: title, start: start, callFolder: folder, notes: notes(in: folder), workType: type)
        }
    }

    private static func notes(in folder: URL) -> Notes? {
        let raw = json(folder.appendingPathComponent("notes.json"))
        let markdown = (try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)) ?? ""
        guard raw != nil || !markdown.isEmpty else { return nil }
        func timed(_ value: Any?, title: String, detail: String) -> [TimedNote] {
            (value as? [[String: Any]] ?? []).map {
                .init(title: $0[title] as? String ?? "", detail: $0[detail] as? String ?? "", seconds: seconds($0["t"]))
            }
        }
        return .init(summary: summary(markdown),
                     subjects: timed(raw?["subjects"], title: "title", detail: "detail"),
                     actions: (raw?["actions"] as? [[String: Any]] ?? []).map {
                         .init(text: $0["text"] as? String ?? "", owner: $0["owner"] as? String ?? "",
                               due: $0["due"] as? String ?? "", seconds: seconds($0["t"]))
                     },
                     followups: timed(raw?["followups"], title: "text", detail: ""))
    }

    private static func summary(_ markdown: String) -> String {
        let lines = markdown.components(separatedBy: .newlines)
        if let first = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "## summary" }) {
            return lines.dropFirst(first + 1).prefix { !$0.hasPrefix("## ") }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return markdown.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func seconds(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber else { return nil }
        return number.intValue >= 0 ? number.intValue : nil
    }

    private static func json(_ file: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    private static func date(_ raw: Any?) -> Date? {
        guard let raw = raw as? String else { return nil }
        let parser = ISO8601DateFormatter()
        if let date = parser.date(from: raw) { return date }
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: raw)
    }
}
