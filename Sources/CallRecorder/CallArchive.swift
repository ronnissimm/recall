import CryptoKit
import Darwin
import Foundation

enum CallArchive {
    enum Failure: LocalizedError {
        case passphrase, folder, unsupported, encryption, verification, detach, storage, rename, published

        var errorDescription: String? {
            switch self {
            case .passphrase: return "Use 16 or more non-space characters, including 8 different characters, without control characters (maximum 255 UTF-8 bytes)."
            case .folder: return "Choose an existing destination outside the recordings folder."
            case .unsupported: return "The recordings folder contains a link or an unsupported file."
            case .encryption: return "macOS could not create an encrypted disk image."
            case .verification: return "The archive could not be verified. Check that the recordings have finished processing."
            case .detach: return "Eject the CallRecorder Archive volume in Disk Utility before retrying."
            case .rename: return "This destination could not safely rename the archive without overwriting files. Choose another folder or drive."
            case .published: return "The final copy or the original files could not be verified. Keep the original. An unverified image may remain at the destination."
            case .storage: return "Check folder permissions and free space on the Mac and destination."
            }
        }
    }

    static func validPassphrase(_ value: String) -> Bool {
        let characters = value.filter { !$0.isWhitespace }
        return value.utf8.count <= 255 && characters.count >= 16 && Set(characters).count >= 8 &&
            value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func passphrasesMatch(_ password: String, _ confirmation: String) -> Bool {
        password.utf8.elementsEqual(confirmation.utf8)
    }

    static func create(source: URL, destination: URL, passphrase: String) async throws -> URL {
        try await Task.detached(priority: .utility) {
            do {
                return try archive(source, destination, passphrase)
            } catch let error as Failure {
                throw error
            } catch {
                throw Failure.storage
            }
        }.value
    }

    private static let fm = FileManager.default
    typealias Manifest = [String: String]

    private static func canonical(_ url: URL) throws -> URL {
        guard let path = realpath(url.path, nil) else { throw Failure.folder }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    private static func archive(_ source: URL, _ destination: URL, _ password: String) throws -> URL {
        guard validPassphrase(password) else { throw Failure.passphrase }
        guard source.isFileURL, destination.isFileURL,
              try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Failure.folder }
        let root = try canonical(source)
        let target = try canonical(destination)
        let temp = try canonical(fm.temporaryDirectory)
        for directory in [target, temp] {
            var relation = FileManager.URLRelationship.other
            try fm.getRelationship(&relation, ofDirectoryAt: root, toItemAt: directory)
            guard relation == .other, try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            else { throw Failure.folder }
        }

        try checkCapacity(root, temp, target)
        let workspace = temp.appendingPathComponent(UUID().uuidString)
        try makeDirectory(workspace)
        defer { try? fm.removeItem(at: workspace) }
        let manifest = try inventory(root)
        guard manifest.values.contains(where: { $0 != "directory" }) else { throw Failure.verification }

        let image = workspace.appendingPathComponent("Archive.dmg")
        try disk(["create", "-srcfolder", root.path, "-format", "UDRO", "-fs", "Case-sensitive HFS+",
                  "-nospotlight", "-volname", "CallRecorder Archive", "-encryption", "AES-256",
                  "-stdinpass", image.path], password, .encryption)
        let info = try disk(["isencrypted", "-plist", image.path], nil, .encryption)
        let properties = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
        guard properties?["encrypted"] as? Bool == true else { throw Failure.encryption }
        try verify(image, password, manifest)
        guard try inventory(root) == manifest else { throw Failure.verification }

        let name = "CallRecorder-\(UUID().uuidString).dmg"
        let partial = target.appendingPathComponent(".\(name).partial")
        let final = target.appendingPathComponent(name)
        let expected = try hash(image, copyingTo: partial)
        var published = false
        defer { if !published { unlink(partial.path) } }
        guard try hash(partial) == expected else { throw Failure.verification }
        guard renamex_np(partial.path, final.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.rename }
        published = true
        // Another writer may have replaced the shared file. Never unlink the published path.
        guard (try? hash(final)) == expected, (try? inventory(root)) == manifest else { throw Failure.published }
        return final
    }

    static func hasCapacity(bytes: Double, local: Double, destination: Double, sameVolume: Bool) -> Bool {
        // Reserve space for hdiutil's working image, the encrypted image and any local copy.
        let image = bytes * 1.10 + 16 * 1024 * 1024
        return local >= image * (sameVolume ? 3 : 2) && destination >= image
    }

    private static func checkCapacity(_ root: URL, _ temp: URL, _ target: URL) throws {
        var failed = false
        guard let files = fm.enumerator(at: root, includingPropertiesForKeys: nil, errorHandler: { _, _ in
            failed = true
            return false
        }) else { throw Failure.storage }
        var bytes = 0.0
        var hasFile = false
        for case let file as URL in files {
            let attrs = try fm.attributesOfItem(atPath: file.path)
            bytes += 8192 // Allocation blocks and catalogue entries, including empty directories.
            switch attrs[.type] as? FileAttributeType {
            case .typeDirectory: continue
            case .typeRegular:
                guard let size = attrs[.size] as? NSNumber else { throw Failure.storage }
                bytes += size.doubleValue
                hasFile = true
            default: throw Failure.unsupported
            }
        }
        let config = Config.peek()
        let limits = RecordingSpace(warningMB: config.recordingWarningMB, reserveMB: config.recordingReserveMB)
        let reserve = Double(limits.reserveMB) * 1_000_000
        let local = try fm.attributesOfFileSystem(forPath: temp.path)
        let remote = try fm.attributesOfFileSystem(forPath: target.path)
        guard hasFile, !failed, let available = local[.systemFreeSize] as? NSNumber,
              let free = remote[.systemFreeSize] as? NSNumber,
              hasCapacity(bytes: bytes, local: available.doubleValue - reserve, destination: free.doubleValue,
                          sameVolume: (local[.systemNumber] as? NSNumber) == (remote[.systemNumber] as? NSNumber))
        else { throw Failure.storage }
    }

    private static func makeDirectory(_ url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    private static func inventory(_ directory: URL, prefix: String = "") throws -> Manifest {
        var result: Manifest = [:]
        for file in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = file.lastPathComponent
            let path = prefix + name
            switch try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType {
            case .typeDirectory:
                result[path + "/"] = "directory"
                let children = try inventory(file, prefix: path + "/")
                try result.merge(children) { _, _ in throw Failure.unsupported }
            case .typeRegular:
                result[path] = try hash(file)
            default:
                throw Failure.unsupported
            }
        }
        return result
    }

    static func hash(_ url: URL, copyingTo output: URL? = nil) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.storage }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { throw Failure.unsupported }
        var writer: FileHandle?
        if let output {
            let dest = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
            guard dest >= 0 else { throw Failure.storage }
            writer = FileHandle(fileDescriptor: dest, closeOnDealloc: true)
        }
        var written = false
        defer { if let output, !written { unlink(output.path) } }
        var digest = SHA256()
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            digest.update(data: chunk)
            try writer?.write(contentsOf: chunk)
        }
        try writer?.synchronize()
        try writer?.close()
        written = true
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verify(_ image: URL, _ password: String, _ expected: Manifest) throws {
        // Keep the mount outside the workspace so cleanup can never recurse into a mounted volume.
        let mount = try canonical(fm.temporaryDirectory).appendingPathComponent(UUID().uuidString)
        try makeDirectory(mount)
        defer { rmdir(mount.path) }
        try disk(["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path,
                  "-stdinpass", image.path], password, .verification)
        let verified = Result {
            guard try mount.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true,
                  try inventory(mount) == expected
            else { throw Failure.verification }
        }
        do { try disk(["detach", mount.path], nil, .detach) }
        catch { try disk(["detach", "-force", mount.path], nil, .detach) }
        try verified.get()
    }

    @discardableResult
    private static func disk(_ arguments: [String], _ password: String?, _ failure: Failure) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let input = Pipe()
        if let password {
            try input.fileHandleForWriting.write(contentsOf: Data(password.utf8) + [0])
        }
        try input.fileHandleForWriting.close()
        process.standardInput = input
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw failure }
        return data
    }
}
