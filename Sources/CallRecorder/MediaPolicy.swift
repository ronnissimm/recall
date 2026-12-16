import Foundation
import Darwin

enum MediaPolicy {
    struct Receipt: Codable {
        let name: String
        let sha256: String
        let hashes: [String: String]
        let ended: Double
    }

    private static let fm = FileManager.default
    private static let gate = NSLock()
    private static let receipt = ".media-archive.json"
    private static let exemption = ".keep-local"
    private static let hold = ".media-sealing"
    private static var setting: URL { Config.supportDir.appendingPathComponent("encrypt-media") }
    static var enabled: Bool { fm.fileExists(atPath: setting.path) }
    private static var next = Date.distantPast
    private static var running = false
    private static var warned = false

    static func setEnabled(_ on: Bool) throws {
        gate.lock()
        defer { gate.unlock() }
        if on { try Data().write(to: setting, options: .atomic) }
        else if enabled { try fm.removeItem(at: setting) }
        changed()
    }

    private static func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .mediaPolicyChanged, object: nil) }
    }

    // Rejoined recordings follow the first part's lock.
    private static func head(_ dir: URL) -> URL {
        let merged = try? String(contentsOf: dir.appendingPathComponent(".merged"), encoding: .utf8)
        let name = merged?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (CallMarkers.json(dir.appendingPathComponent("meta.json"))["continues"] as? String ?? "")
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0") else { return dir }
        let sibling = dir.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        guard (try? sibling.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])).map({
            $0.isDirectory == true && $0.isSymbolicLink == false
        }) == true else { return dir }
        return sibling
    }

    static func exempt(_ dir: URL) -> Bool {
        fm.fileExists(atPath: head(dir).appendingPathComponent(exemption).path)
    }

    static func sealed(_ dir: URL) -> Bool {
        hasReceipt(dir) && !fm.fileExists(atPath: dir.appendingPathComponent(hold).path)
    }

    private static func hasReceipt(_ dir: URL) -> Bool {
        fm.fileExists(atPath: dir.appendingPathComponent(receipt).path)
    }

    static func toggle(_ dir: URL) throws {
        gate.lock()
        defer { gate.unlock() }
        let first = head(dir)
        guard enabled, !hasReceipt(dir), !hasReceipt(first) else { throw CallArchive.Failure.verification }
        let marker = first.appendingPathComponent(exemption)
        if exempt(dir) { guard unlink(marker.path) == 0 else { throw CallArchive.Failure.storage } }
        else { try Data().write(to: marker, options: .withoutOverwriting) }
    }

    static func image(_ dir: URL) throws -> URL {
        let data = try Data(contentsOf: dir.appendingPathComponent(receipt))
        let r = try JSONDecoder().decode(Receipt.self, from: data)
        guard r.name.range(of: #"^CallRecorder-[A-F0-9-]{36}\.dmg$"#, options: .regularExpression) != nil
        else { throw CallArchive.Failure.verification }
        let file = dir.appendingPathComponent(r.name)
        guard try CallArchive.hash(file) == r.sha256 else { throw CallArchive.Failure.verification }
        return file
    }

    static func sweep(_ root: URL, failure: @escaping () -> Void) {
        guard !running, Date() >= next else { return }
        running = true
        next = Date().addingTimeInterval(60)
        Task.detached(priority: .utility) {
            var failed = false
            do {
                let calls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                for dir in calls where enabled && !dir.lastPathComponent.hasPrefix("_") {
                    do { try await seal(dir) }
                    catch { failed = true }
                }
            } catch { failed = true }
            let report = failed
            DispatchQueue.main.async {
                running = false
                if report && !warned { failure() }
                warned = report
            }
        }
    }

    private static func modified(_ url: URL) throws -> Date {
        let a = try fm.attributesOfItem(atPath: url.path)
        guard a[.type] as? FileAttributeType == .typeRegular, let date = a[.modificationDate] as? Date
        else { throw CallArchive.Failure.unsupported }
        return date
    }

    private static func ready(_ dir: URL, _ first: URL) -> Bool {
        for folder in [dir, first] {
            if [".lock", ".continued", ".deliver-pending", ".space-hold", ".asking"].contains(where: {
                fm.fileExists(atPath: folder.appendingPathComponent($0).path)
            }) { return false }
        }
        return enabled && !exempt(dir) && !sealed(dir) && head(dir).path == first.path
    }

    static func seal(_ dir: URL) async throws {
        guard try fm.attributesOfItem(atPath: dir.path)[.type] as? FileAttributeType == .typeDirectory else { return }
        let names = try fm.contentsOfDirectory(atPath: dir.path)
        guard !names.contains(hold) else { throw CallArchive.Failure.verification }
        guard names.contains(".recorded"), !sealed(dir), !exempt(dir) else { return }
        let first = head(dir)
        let tracks = names.filter { $0.range(of: #"^(mic|system)([.-][a-zA-Z0-9_-]+)?\.m4a$|^screen([.-][a-zA-Z0-9_-]+)?\.mp4$"#, options: .regularExpression) != nil }
        guard !tracks.isEmpty else { return }
        var ended = try modified(dir.appendingPathComponent(".recorded"))
        for name in tracks { ended = max(ended, try modified(dir.appendingPathComponent(name))) }
        if let end = CallMarkers.json(first.appendingPathComponent("meta.json"))["endedAt"] as? String,
           let date = ISO8601DateFormatter().date(from: end) { ended = max(ended, date) }
        guard Date().timeIntervalSince(ended) >= 86400 else { return }
        guard ready(dir, first), fm.fileExists(atPath: first.appendingPathComponent(".filed").path),
              ["transcript.md", "transcript.json"].contains(where: { fm.fileExists(atPath: first.appendingPathComponent($0).path) })
        else { throw CallArchive.Failure.verification }
        let password = try MediaKey.read()
        let stage = dir.appendingPathComponent(hold, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var linked: [URL] = []
        var retiring = false
        defer {
            if !retiring {
                for link in linked { unlink(link.path) }
                rmdir(stage.path)
            }
        }
        var hashes: [String: String] = [:]
        for name in tracks {
            let file = dir.appendingPathComponent(name), copy = stage.appendingPathComponent(name)
            guard (try fm.attributesOfItem(atPath: file.path)[.referenceCount] as? NSNumber)?.intValue == 1
            else { throw CallArchive.Failure.unsupported }
            try fm.linkItem(at: file, to: copy)
            linked.append(copy)
            hashes[name] = try CallArchive.hash(copy)
        }
        let archive = try await CallArchive.create(source: stage, destination: dir, passphrase: password)
        let digest = try CallArchive.hash(archive)
        try CallArchive.verify(archive, MediaKey.read(), hashes)
        guard try CallArchive.hash(archive) == digest else { throw CallArchive.Failure.verification }
        let r = Receipt(name: archive.lastPathComponent, sha256: digest, hashes: hashes, ended: ended.timeIntervalSince1970)
        let anchor = stage.appendingPathComponent(r.name)
        try fm.linkItem(at: archive, to: anchor)
        linked.append(anchor)
        guard try CallArchive.hash(anchor) == digest else { throw CallArchive.Failure.verification }
        try commit(dir, first, stage, r, &retiring)
        // Keep recovery links until the published image is still present and byte-identical.
        guard try CallArchive.hash(archive) == digest else { throw CallArchive.Failure.verification }
        for link in linked {
            var a = stat(), b = stat()
            guard lstat(archive.path, &a) == 0, lstat(anchor.path, &b) == 0,
                  a.st_ino == b.st_ino, a.st_dev == b.st_dev, unlink(link.path) == 0
            else { throw CallArchive.Failure.storage }
        }
        guard rmdir(stage.path) == 0 else { throw CallArchive.Failure.storage }
        changed()
    }

    private static func commit(_ dir: URL, _ first: URL, _ stage: URL, _ r: Receipt, _ retiring: inout Bool) throws {
        for (name, hash) in r.hashes {
            guard try CallArchive.hash(dir.appendingPathComponent(name)) == hash else { throw CallArchive.Failure.verification }
        }
        gate.lock()
        defer { gate.unlock() }
        guard ready(dir, first) else { throw CallArchive.Failure.verification }
        for name in r.hashes.keys {
            let src = dir.appendingPathComponent(name), link = stage.appendingPathComponent(name)
            var a = stat(), b = stat()
            guard lstat(src.path, &a) == 0, lstat(link.path, &b) == 0, a.st_ino == b.st_ino,
                  a.st_dev == b.st_dev, a.st_nlink == 2, a.st_mode & S_IFMT == S_IFREG,
                  Double(a.st_mtimespec.tv_sec) <= r.ended else { throw CallArchive.Failure.verification }
        }
        // Publish the recovery record before removing any directory entry.
        try JSONEncoder().encode(r).write(to: dir.appendingPathComponent(receipt), options: .withoutOverwriting)
        retiring = true
        for name in r.hashes.keys {
            let source = dir.appendingPathComponent(name)
            let quarantine = stage.appendingPathComponent("original-" + name)
            guard renamex_np(source.path, quarantine.path, UInt32(RENAME_EXCL)) == 0
            else { throw CallArchive.Failure.storage }
            var a = stat(), b = stat()
            guard lstat(quarantine.path, &a) == 0, lstat(stage.appendingPathComponent(name).path, &b) == 0,
                  a.st_ino == b.st_ino, a.st_dev == b.st_dev, unlink(quarantine.path) == 0
            else { throw CallArchive.Failure.verification }
        }
    }
}
