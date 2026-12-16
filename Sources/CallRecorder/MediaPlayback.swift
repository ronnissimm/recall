import AppKit
import AVKit

@MainActor
enum MediaPlayback {
    private static var sessions = [URL: Session]()

    static func open(_ dir: URL) {
        if let session = sessions[dir] {
            session.window.makeKeyAndOrderFront(nil)
            return
        }
        let session = Session(dir)
        sessions[dir] = session
        session.start()
    }

    @MainActor
    private final class Session: NSObject, NSWindowDelegate {
        let dir: URL
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        private let mount = Mount()
        private let view = AVPlayerView()
        private var loading: Task<Void, Never>?
        private var status: NSKeyValueObservation?
        private var closed = false

        init(_ dir: URL) {
            self.dir = dir
            super.init()
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.title = "Opening recording…"
            window.contentView = view
            window.center()
            NotificationCenter.default.addObserver(self, selector: #selector(quit),
                                                   name: NSApplication.willTerminateNotification, object: nil)
        }

        func start() {
            window.makeKeyAndOrderFront(nil)
            loading = Task { [self] in
                do {
                    let folder = try await Task.detached(priority: .userInitiated) { [dir, mount] in
                        try mount.attach(image: MediaPolicy.image(dir), password: MediaKey.read())
                    }.value
                    try Task.checkCancellation()
                    let composition = try await makeComposition(folder, dir)
                    try Task.checkCancellation()
                    let video = try await !composition.loadTracks(withMediaType: .video).isEmpty
                    try Task.checkCancellation()
                    window.title = dir.lastPathComponent
                    if video {
                        window.setContentSize(NSSize(width: 880, height: 495))
                        window.center()
                    }
                    let item = AVPlayerItem(asset: composition)
                    NotificationCenter.default.addObserver(self, selector: #selector(playbackFailed),
                                                           name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
                    status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                        guard item.status == .failed else { return }
                        Task { @MainActor in self?.fail(Failure.unreadable) }
                    }
                    let player = AVPlayer(playerItem: item)
                    player.allowsExternalPlayback = false
                    view.controlsStyle = .inline
                    view.player = player
                    player.play()
                } catch {
                    fail(error)
                }
            }
        }

        @objc private nonisolated func playbackFailed(_ notification: Notification) {
            Task { @MainActor in self.fail(Failure.unreadable) }
        }

        private func fail(_ error: Error) {
            guard !closed else { return }
            window.close()
            let alert = NSAlert(error: error)
            alert.runModal()
        }

        private func stop() {
            closed = true
            loading?.cancel()
            status?.invalidate()
            view.player?.pause()
            view.player?.replaceCurrentItem(with: nil)
            view.player = nil
        }

        func windowWillClose(_ notification: Notification) {
            stop()
            sessions[dir] = nil
            Task {
                let removed = await Task.detached { [mount] in mount.close() }.value
                if !removed { NSAlert(error: Failure.detach).runModal() }
                NotificationCenter.default.removeObserver(self)
            }
        }

        @objc private func quit(_ notification: Notification) {
            stop()
            // A close can still be ejecting when the application quits.
            if !mount.close() { NSAlert(error: Failure.detach).runModal() }
        }
    }

    private enum Failure: LocalizedError {
        case attach, unreadable, detach
        var errorDescription: String? {
            switch self {
            case .attach: return "macOS could not open the encrypted recording read-only."
            case .unreadable: return "The recording has no playable media or could not be decoded."
            case .detach: return "The recording is still mounted. Eject it in Disk Utility."
            }
        }
    }

    private struct Metadata: Decodable {
        let trackOffsets: [String: Double]?
    }

    private nonisolated static func makeComposition(_ folder: URL, _ dir: URL) async throws -> AVMutableComposition {
        let data = try Data(contentsOf: dir.appendingPathComponent("meta.json"))
        let offsets = try JSONDecoder().decode(Metadata.self, from: data).trackOffsets ?? [:]
        let composition = AVMutableComposition()
        let sources: [(String, String, AVMediaType)] = [
            ("mic", "mic.m4a", .audio), ("system", "system.m4a", .audio), ("video", "screen.mp4", .video)
        ]
        for (key, name, type) in sources {
            try Task.checkCancellation()
            let url = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular
            else { throw Failure.unreadable }
            let asset = AVURLAsset(url: url)
            guard let source = try? await asset.loadTracks(withMediaType: type).first,
                  let range = try? await source.load(.timeRange), range.duration > .zero,
                  let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let start = CMTime(seconds: max(0, offsets[key] ?? 0), preferredTimescale: 60000)
            do {
                try track.insertTimeRange(range, of: source, at: start)
            } catch {
                composition.removeTrack(track)
            }
        }
        guard composition.duration > .zero else { throw Failure.unreadable }
        return composition
    }

    private final class Mount: @unchecked Sendable {
        // Serialise attach and eject, including a quit while the key or image is being fetched.
        private let lock = NSLock()
        private var closed = false
        private var root: URL?

        func attach(image: URL, password: String) throws -> URL {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { throw CancellationError() }
            let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            root = parent
            let folder = parent.appendingPathComponent("media")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            guard disk(["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", folder.path,
                        "-stdinpass", image.path], password),
                  try folder.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true
            else { throw Failure.attach }
            return folder
        }

        func close() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            closed = true
            guard let root else { return true }
            let path = root.appendingPathComponent("media").path
            // rmdir only succeeds on an empty, unmounted directory.
            if rmdir(path) != 0 && errno != ENOENT {
                guard disk(["detach", path]) || disk(["detach", "-force", path]) else { return false }
                rmdir(path)
            }
            rmdir(root.path)
            self.root = nil
            return true
        }

        private func disk(_ arguments: [String], _ password: String? = nil) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                let input = Pipe()
                if let password { try input.fileHandleForWriting.write(contentsOf: Data(password.utf8) + [0]) }
                try input.fileHandleForWriting.close()
                process.standardInput = input
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus == 0
            } catch {
                return false
            }
        }
    }
}
