import SwiftUI

enum RecentSubjects {
    struct Group: Identifiable {
        let id: String
        let title: String
        var calls: [CallItem]
    }

    static func groups(_ calls: [CallItem]) -> [Group] {
        var found = [String: Group]()
        for call in calls {
            for title in headings(call) {
                let key = title.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
                guard !key.isEmpty, found[key]?.calls.contains(where: { $0.id == call.id }) != true else { continue }
                found[key, default: Group(id: key, title: title, calls: [])].calls.append(call)
            }
        }
        return found.values.sorted {
            if $0.calls.count != $1.calls.count { return $0.calls.count > $1.calls.count }
            return $0.id < $1.id
        }
    }

    private static func headings(_ call: CallItem) -> [String] {
        func read(_ name: String) -> [String: Any]? {
            let path = call.id.appendingPathComponent(name).path
            let fd = open(path.hasPrefix("/var/") ? "/private" + path : path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  let data = try? file.readToEnd() else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        func absent(_ name: String) -> Bool {
            var info = stat()
            return lstat(call.id.appendingPathComponent(name).path, &info) != 0 && errno == ENOENT
        }
        let excluded = ["personal", "private", "empty", "skipped", "confidential", "personal_meeting"]
        guard [.filed, .kept].contains(call.state), call.hasReview,
              FileManager.default.fileExists(atPath: call.id.appendingPathComponent(".filed").path),
              call.place.lowercased() != "private",
              [".asking", ".skipped", ".merged", ".short", ".lock", ".personal-decision",
               ".personal-remarks.json", "personal.json", ".call-type"].allSatisfy(absent),
              let meta = read("meta.json"), let result = read("result.json"),
              let type = result["call_type"] as? String, type == call.callType, !type.isEmpty else { return [] }
        for row in [meta, result] {
            for flag in ["private", "isPrivate", "is_private", "personal", "isPersonal", "is_personal"]
                where row[flag] != nil && row[flag] as? Bool != false { return [] }
            for key in ["call_type", "visibility", "meeting_type", "meetingType", "destination"] {
                if let value = row[key] as? String, excluded.contains(value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)) {
                    return []
                }
            }
        }
        guard let subjects = read("notes.json")?["subjects"] as? [[String: Any]] else { return [] }
        return subjects.compactMap { ($0["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

struct RecentSubjectsView: View {
    @ObservedObject var model: MainModel
    @State private var expanded = false
    @State private var filter = ""
    @State private var groups: [RecentSubjects.Group]?

    var body: some View {
        DisclosureGroup("Browse recent subjects", isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Find a subject", text: $filter).textFieldStyle(.roundedBorder)
                    if let groups {
                        let matches = groups.filter { filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) }
                        if matches.isEmpty { Note("No matching subject headings in eligible recent calls.") }
                        ForEach(matches) { group in
                            DisclosureGroup {
                                ForEach(group.calls) { call in
                                    Button {
                                        model.actions.openReview(call.id)
                                    } label: {
                                        Text(verbatim: call.title)
                                        Text(call.subtitle).foregroundStyle(.secondary)
                                    }.buttonStyle(.link)
                                }
                            } label: {
                                Text(verbatim: group.title)
                                Text(group.calls.count == 1 ? "1 call" : "\(group.calls.count) calls")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else { ProgressView().controlSize(.small) }
                }.padding(.top, 6)
                .task(id: model.calls) {
                    groups = nil
                    let recent = model.calls
                    let result = await Task.detached(priority: .utility) { RecentSubjects.groups(recent) }.value
                    if !Task.isCancelled { groups = result }
                }
            }
        }
        .onChange(of: expanded) { _, visible in
            if !visible { groups = nil; filter = "" }
        }
    }
}
