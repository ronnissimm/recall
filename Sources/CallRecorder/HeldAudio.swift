import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// The sound of a call that is recorded only after asking (WhatsApp), kept while the owner hasn't
/// answered (`recordAskedCallsFromStart`), so a late Record still covers the call from its start.
/// Memory only, never a file: on Record it is written at the front of the tracks; on anything else
/// the samples it holds are overwritten with zeros and let go (each stretch has its second
/// reserved up front, so it isn't copied as it fills; the short-lived buffers a sample passes
/// through on its way in are only let go). One track (mic or system), 48 kHz mono 16-bit, in stretches of at most
/// a second, each at its time on the capture clock. At most the last `maxSeconds`: the oldest
/// second goes when more comes (about 29 MB a track at 5 minutes).
struct HeldAudio {
    static let rate = 48_000
    /// The longest stretch held: what came before is dropped (and the log says so).
    static let maxSeconds = 5 * 60

    struct Chunk: Equatable {
        /// Seconds on the capture clock of the first sample.
        var start: Double
        var samples: [Int16]
        var end: Double { start + Double(samples.count) / Double(HeldAudio.rate) }
    }

    let maxSamples: Int
    private(set) var chunks: [Chunk] = []
    private(set) var count = 0
    /// Seconds dropped from the front to stay under the cap.
    private(set) var droppedSeconds = 0.0

    /// The held stretches up to `t` (capture clock), nothing at or after it: on Record the
    /// recording's own stream has started before this one stopped, and from its first sound on
    /// the recording has it already (no word twice). nil: all of it.
    static func cut(_ chunks: [Chunk], before t: Double?) -> [Chunk] {
        guard let t else { return chunks }
        var out: [Chunk] = []
        for c in chunks {
            if c.end <= t { out.append(c); continue }
            let keep = Int(((t - c.start) * Double(rate)).rounded(.down))
            if keep > 0 { out.append(Chunk(start: c.start, samples: Array(c.samples.prefix(keep)))) }
            break
        }
        return out
    }

    init(maxSeconds: Int = HeldAudio.maxSeconds) { maxSamples = maxSeconds * Self.rate }

    var seconds: Double { Double(count) / Double(Self.rate) }
    /// When the oldest sample held was heard (capture clock), nil when nothing is held.
    var start: Double? { chunks.first?.start }

    /// Samples heard at `at` (capture clock seconds), 48 kHz mono in -1...1. A gap of more than a
    /// quarter second starts a new stretch (filled with silence when written, as the track writer
    /// does); less, or time going backwards, carries on from where the last one ended.
    mutating func append(_ samples: [Float], at: Double) {
        var i = 0
        while i < samples.count {
            let t = at + Double(i) / Double(Self.rate)
            if let last = chunks.last, t - last.end <= 0.25 {
                if last.samples.count >= Self.rate { chunks.append(Chunk(start: last.end, samples: [])); chunks[chunks.count - 1].samples.reserveCapacity(Self.rate) }
            } else {
                chunks.append(Chunk(start: t, samples: []))
                chunks[chunks.count - 1].samples.reserveCapacity(Self.rate)
            }
            let n = min(Self.rate - chunks[chunks.count - 1].samples.count, samples.count - i)
            for v in samples[i..<(i + n)] { chunks[chunks.count - 1].samples.append(Int16(max(-1, min(1, v)) * 32767)) }
            count += n
            i += n
        }
        // Whole stretches only (cheap): the held audio is at most a second over the cap until drained.
        while let f = chunks.first, count - f.samples.count >= maxSamples { dropFirst() }
    }

    /// Everything held, at most `maxSeconds`, for writing; nothing is held after.
    mutating func drain() -> [Chunk] {
        if count > maxSamples, !chunks.isEmpty {
            let cut = count - maxSamples
            zero(&chunks[0].samples, upTo: cut)
            chunks[0].samples.removeFirst(cut)
            chunks[0].start += Double(cut) / Double(Self.rate)
            count -= cut
            droppedSeconds += Double(cut) / Double(Self.rate)
        }
        defer { chunks = []; count = 0 }
        return chunks
    }

    /// Throws away what was heard before `t` (capture clock seconds), zeroed: the call before's.
    mutating func discard(before t: Double) {
        while let f = chunks.first, f.end <= t {
            zero(&chunks[0].samples, upTo: f.samples.count)
            chunks.removeFirst()
            count -= f.samples.count
        }
        guard let f = chunks.first, f.start < t else { return }
        let n = min(f.samples.count, Int(((t - f.start) * Double(Self.rate)).rounded(.up)))
        zero(&chunks[0].samples, upTo: n)
        chunks[0].samples.removeFirst(n)
        chunks[0].start += Double(n) / Double(Self.rate)
        count -= n
    }

    /// Throws away what is held: the samples are overwritten with zeros, then let go. Returns the seconds discarded.
    @discardableResult
    mutating func discard() -> Double {
        let s = seconds
        for i in chunks.indices { zero(&chunks[i].samples, upTo: chunks[i].samples.count) }
        chunks = []
        count = 0
        return s
    }

    private mutating func dropFirst() {
        var f = chunks.removeFirst()
        zero(&f.samples, upTo: f.samples.count)
        count -= f.samples.count
        droppedSeconds += Double(f.samples.count) / Double(Self.rate)
    }

    private func zero(_ s: inout [Int16], upTo n: Int) {
        s.withUnsafeMutableBufferPointer { b in for i in 0..<min(n, b.count) { b[i] = 0 } }
    }
}

/// Captures the asked call's sound (the call app's audio and the mic, as a recording would) into
/// `HeldAudio` while the owner is asked. Never writes a file. `take` hands it to the recording
/// (Record); `discard` zeroes it (anything else).
final class HeldCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    /// The call it holds (DetectedCall.key).
    let key: String
    private let q = DispatchQueue(label: "held.audio")
    // Used on q only.
    private var stream: SCStream?
    private var mic = HeldAudio()
    private var system = HeldAudio()
    private let micConv = MonoConverter(name: "held mic")
    private let systemConv = MonoConverter(name: "held system")
    private var closed = false
    private var started = false

    /// It is listening (or was, until take or discard): what the question may promise.
    var listening: Bool { q.sync { started } }

    init(key: String) { self.key = key }

    /// Starts listening to `pid`'s sound and the mic. A failure is only logged: the question is
    /// asked all the same, and Record records from then on.
    func start(pid: pid_t, config: Config) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return }
            // The same sound a recording would take (Recorder.start): only the call app when it is known.
            let callApp = pid == 0 ? nil : content.applications.first { $0.processID == pid }
            let filter: SCContentFilter
            if config.recordOnlyCallApp, let callApp {
                filter = SCContentFilter(display: display, including: [callApp], exceptingWindows: [])
            } else {
                let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            }
            let cfg = SCStreamConfiguration()
            cfg.width = 2; cfg.height = 2
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            cfg.capturesAudio = true
            cfg.sampleRate = 48_000
            cfg.channelCount = 1
            cfg.excludesCurrentProcessAudio = true
            let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            cfg.captureMicrophone = micOK
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: q)
            if micOK { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: q) }
            try await s.startCapture()
            // Answered (or over) while it was starting: stop it again at once.
            let late = q.sync { () -> Bool in if !closed { stream = s; started = true }; return closed }
            if late { try? await s.stopCapture() }
        } catch {
            Log.write("could not hold the call's sound before an answer: \(error.localizedDescription)")
        }
    }

    /// Record: stops listening and hands over what is held (mic, system), at most the cap, and the
    /// seconds dropped from its start to stay under it.
    func take() async -> (mic: [HeldAudio.Chunk], system: [HeldAudio.Chunk], dropped: Double) {
        await stop()
        return q.sync {
            let m = mic.drain(), s = system.drain()
            return (m, s, max(mic.droppedSeconds, system.droppedSeconds))
        }
    }

    /// When the oldest sound held was heard (at most the cap ago): the recording's start on Record.
    var since: Date? {
        let first = q.sync { [mic.start, system.start].compactMap { $0 }.min() }
        guard let first else { return nil }
        let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        return Date().addingTimeInterval(-min(now - first, Double(HeldAudio.maxSeconds)))
    }

    /// Keeps only what was heard in the last `seconds`.
    func keep(last seconds: Double) {
        let t = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) - seconds
        q.sync { mic.discard(before: t); system.discard(before: t) }
    }

    /// Anything but Record: stops listening and zeroes what is held at once. Returns its seconds.
    @discardableResult
    func discard() -> Double {
        let (secs, s) = q.sync { () -> (Double, SCStream?) in
            closed = true
            let secs = max(mic.discard(), system.discard())
            defer { stream = nil }
            return (secs, stream)
        }
        if let s { Task { try? await s.stopCapture() } }
        return secs
    }

    private func stop() async {
        let s = q.sync { () -> SCStream? in closed = true; defer { stream = nil }; return stream }
        if let s { try? await s.stopCapture() }
        q.sync {}   // a buffer still being added finishes first
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !closed else { return }
        let t = CMTimeGetSeconds(sb.presentationTimeStamp)
        guard t.isFinite else { return }
        switch type {
        case .audio: if let b = systemConv.convert(sb) { system.append(Self.samples(b), at: t) }
        case .microphone: if let b = micConv.convert(sb) { mic.append(Self.samples(b), at: t) }
        default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.write("holding the call's sound stopped: \(error.localizedDescription)")
        q.sync { started = false }
    }

    private static func samples(_ b: AVAudioPCMBuffer) -> [Float] {
        guard let d = b.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: d[0], count: Int(b.frameLength)))
    }
}
