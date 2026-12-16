import Foundation

struct RecordingSpace {
    enum Level { case unknown, normal, warning, critical }

    let warningMB: Int
    let reserveMB: Int

    init(warningMB: Int, reserveMB: Int) {
        let maxMB = Int.max / 1_000_000
        self.reserveMB = (1..<maxMB).contains(reserveMB) ? reserveMB : Config().recordingReserveMB
        self.warningMB = warningMB > self.reserveMB && warningMB <= maxMB
            ? warningMB : max(Config().recordingWarningMB, self.reserveMB + 1)
    }

    func level(availableBytes: Int64?) -> Level {
        guard let bytes = availableBytes, bytes >= 0 else { return .unknown }
        if bytes <= Int64(reserveMB) * 1_000_000 { return .critical }
        return bytes <= Int64(warningMB) * 1_000_000 ? .warning : .normal
    }

    /// Read the filesystem hosting the actual folder. Avoid cached URL properties and
    /// estimates that assume macOS will purge other files before the next write.
    static func availableBytes(at folder: URL) -> Int64? {
        guard folder.isFileURL,
              let attributes = try? FileManager.default.attributesOfFileSystem(forPath: folder.path)
        else { return nil }
        return (attributes[.systemFreeSize] as? NSNumber)?.int64Value
    }

    /// Each warning is shown once per recording, even when free space fluctuates.
    struct Monitor {
        private var warned = false
        private var unavailable = false

        mutating func notice(for level: Level) -> Level? {
            switch level {
            case .normal: return nil
            case .unknown:
                guard !unavailable else { return nil }
                unavailable = true
            case .warning:
                guard !warned else { return nil }
                warned = true
            case .critical: break
            }
            return level
        }
    }
}
