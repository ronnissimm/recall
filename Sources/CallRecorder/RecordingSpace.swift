import Foundation

/// Free space on the recordings drive (settings lowSpaceWarnMB, lowSpaceStopMB). A recording
/// warns once when it gets low, and stops early, saved whole, before the drive is full: a full
/// drive cuts every track off mid-write. First proposed by Julian Levy (#16).
struct RecordingSpace {
    enum Level: Equatable { case normal, warning, critical }

    let warnMB: Int
    let stopMB: Int

    init(warnMB: Int, stopMB: Int) {
        let cap = Int(Int64.max / 1_000_000)
        self.stopMB = min(max(stopMB, 0), cap)
        self.warnMB = min(max(warnMB, self.stopMB), cap)
    }

    init(_ config: Config) { self.init(warnMB: config.lowSpaceWarnMB, stopMB: config.lowSpaceStopMB) }

    /// nil bytes (it couldn't be read): normal, never a reason to stop a call.
    func level(_ bytes: Int64?) -> Level {
        guard let bytes, bytes >= 0 else { return .normal }
        if stopMB > 0 && bytes <= Int64(stopMB) * 1_000_000 { return .critical }
        return bytes <= Int64(warnMB) * 1_000_000 ? .warning : .normal
    }

    /// The drive's free bytes for `folder` (the nearest folder that exists: the recordings folder
    /// may not be made yet): what macOS makes room for when an app writes (purgeable files, like
    /// local snapshots and iCloud copies, count as free), else what is free right now.
    static func freeBytes(at folder: URL) -> Int64? {
        var u = folder
        while !FileManager.default.fileExists(atPath: u.path) && u.pathComponents.count > 1 { u = u.deletingLastPathComponent() }
        u.removeAllCachedResourceValues()   // read on a queue with no run loop: the cache would never be flushed
        if let v = (try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage, v > 0 {
            return v
        }
        return ((try? FileManager.default.attributesOfFileSystem(forPath: u.path))?[.systemFreeSize] as? NSNumber)?.int64Value
    }
}
