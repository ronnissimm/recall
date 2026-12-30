import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// An AVAudioFormat for a PCM stream description, also for more than two channels (which need a layout).
func pcmFormat(_ d: AudioStreamBasicDescription) -> AVAudioFormat? {
    var a = d
    if a.mChannelsPerFrame > 2 {
        guard let lay = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | a.mChannelsPerFrame) else { return nil }
        return AVAudioFormat(streamDescription: &a, channelLayout: lay)
    }
    return AVAudioFormat(streamDescription: &a)
}

/// Copies one audio stream's buffers out of ScreenCaptureKit and converts them to one fixed format
/// (48 kHz mono, 32-bit float). Shared by the track writer and the audio held while a call is asked
/// about (HeldCapture), so both hold exactly what a recording would.
final class MonoConverter {
    static let rate = 48_000.0
    let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MonoConverter.rate, channels: 1, interleaved: false)!
    /// For the log only (the track's file name).
    private let name: String
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    /// What comes in ("48000.0 Hz, 1 ch"), for the log.
    private(set) var input = ""

    init(name: String) { self.name = name }

    /// The buffer's samples in the fixed format, or nil for one that can't be read.
    func convert(_ sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard sb.isValid, sb.numSamples > 0, let fd = sb.formatDescription,
              let asbd = fd.audioStreamBasicDescription, asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate >= 8_000, asbd.mSampleRate <= 384_000,
              asbd.mChannelsPerFrame >= 1, asbd.mChannelsPerFrame <= 64 else { return nil }
        // 1. Copy the samples out of ScreenCaptureKit's buffer.
        guard let fmt = pcmFormat(asbd) else { return nil }
        let n = AVAudioFrameCount(sb.numSamples)
        guard let src = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n) else { return nil }
        src.frameLength = n
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(n), into: src.mutableAudioBufferList) == noErr else { return nil }
        // 2. Convert to the fixed format (a new converter whenever the input format changes).
        if inFormat == nil || inFormat! != fmt {
            if inFormat != nil { Log.write("track \(name): input changed to \(asbd.mSampleRate) Hz, \(asbd.mChannelsPerFrame) ch") }
            guard let c = AVAudioConverter(from: fmt, to: outFormat) else {
                Log.write("track \(name): can't convert \(asbd.mSampleRate) Hz, \(asbd.mChannelsPerFrame) ch; skipping it")
                return nil
            }
            if fmt.channelCount > 1 { c.downmix = true }
            converter = c; inFormat = fmt
            input = "\(asbd.mSampleRate) Hz, \(asbd.mChannelsPerFrame) ch"
        }
        guard let conv = converter else { return nil }
        let cap = AVAudioFrameCount(Double(n) * Self.rate / fmt.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return nil }
        var given = false
        var err: NSError?
        let st = conv.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return src
        }
        guard st != .error, out.frameLength > 0 else { return nil }
        return out
    }
}

/// Writes one audio stream (mic or system) to an AAC .m4a file.
///
/// Every buffer is copied and converted to one fixed format (48 kHz mono, 32-bit float) before it
/// reaches the encoder. The encoder never sees ScreenCaptureKit's own buffers (which it recycles)
/// or a format change: a microphone can switch mid-call (AirPods connecting move to 16-24 kHz,
/// a USB interface can have more channels), and feeding the AAC encoder buffers whose format
/// differs from the one it was set up with crashed inside AudioToolbox (seen on a teammate's Mac).
final class TrackWriter {
    let url: URL
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private(set) var firstPTS: CMTime?
    private(set) var buffers = 0
    private var failed = false
    /// Why this track stopped being written (disk full, encoder error); nil while it is fine.
    private(set) var failure: String?
    private static let rate = MonoConverter.rate
    private let conv: MonoConverter
    private var outFormat: AVAudioFormat { conv.outFormat }
    private var outDesc: CMAudioFormatDescription?
    private var nextPTS: CMTime?      // where the next converted frame goes (a running clock, so it never goes backwards)

    init(url: URL) { self.url = url; conv = MonoConverter(name: url.lastPathComponent) }

    /// While the held sound is written (park ... unpark): the live buffers, converted, wait here
    /// instead of being written, so the held sound goes first. nil otherwise.
    private var parked: [(AVAudioPCMBuffer, CMTime)]?
    private let parkLock = NSLock()

    func append(_ sb: CMSampleBuffer) {
        guard !failed, let out = conv.convert(sb) else { return }
        let waiting = parkLock.withLock { () -> Bool in
            guard parked != nil else { return false }
            parked!.append((out, sb.presentationTimeStamp))
            return true
        }
        if !waiting { append(out, at: sb.presentationTimeStamp) }
    }

    /// Before the recording's stream starts, when there is held sound (HeldCapture) to go first.
    func park() { parkLock.withLock { parked = [] } }

    /// The sound heard while the call was asked about, written first (each stretch at its own time,
    /// a gap filled with silence like any other), up to the first live sound, then the live sound
    /// that waited meanwhile; after that live buffers are written as they come. Off the capture
    /// queue: only this writes the file until it returns (live buffers wait in `parked`).
    func unpark(held: [HeldAudio.Chunk]) {
        let first = parkLock.withLock { parked?.first.map { CMTimeGetSeconds($0.1) } }
        for c in HeldAudio.cut(held, before: first) {
            guard !failed else { break }
            guard let pcm = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(c.samples.count)),
                  let d = pcm.floatChannelData else { continue }
            pcm.frameLength = AVAudioFrameCount(c.samples.count)
            for (i, v) in c.samples.enumerated() { d[0][i] = Float(v) / 32767 }
            append(pcm, at: CMTime(seconds: c.start, preferredTimescale: CMTimeScale(TrackWriter.rate)), wait: true)
        }
        // What waited, in batches, until none is left: then live buffers are written as they come.
        while true {
            let batch = parkLock.withLock { () -> [(AVAudioPCMBuffer, CMTime)] in
                let b = parked ?? []
                parked = b.isEmpty ? nil : []
                return b
            }
            if batch.isEmpty { return }
            for (out, pts) in batch { append(out, at: pts, wait: true) }
        }
    }

    /// One buffer already in the fixed format, at `pts` on the capture clock. `wait`: minutes of
    /// held audio come all at once, not in real time, so the encoder is waited for (briefly) rather
    /// than the buffer dropped.
    private func append(_ out: AVAudioPCMBuffer, at pts: CMTime, wait: Bool = false) {
        guard !failed else { return }
        // 3. Time: a running clock, so time never goes backwards. After a gap (a device switch,
        //    a stalled stream) the gap is filled with silence, so this track stays in step with the others.
        var at = nextPTS ?? pts
        var silence: (from: CMTime, frames: AVAudioFrameCount)?
        if pts.isValid, let next = nextPTS {
            let gap = CMTimeGetSeconds(CMTimeSubtract(pts, next))
            if gap > 0.25 {
                silence = (next, AVAudioFrameCount(min(gap, 600) * TrackWriter.rate))   // at most 10 minutes of silence
                at = pts
                Log.call(self.url.deletingLastPathComponent(), "track \(url.lastPathComponent): \(String(format: "%.2f", gap)) s gap filled with silence")
            }
        }
        nextPTS = CMTimeAdd(at, CMTime(value: CMTimeValue(out.frameLength), timescale: CMTimeScale(TrackWriter.rate)))
        guard let copy = sampleBuffer(out, at: at) else { return }
        // 4. Write.
        if writer == nil {
            do {
                let w = try AVAssetWriter(outputURL: url, fileType: .m4a)
                var layout = AudioChannelLayout()
                layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: TrackWriter.rate,
                    AVNumberOfChannelsKey: 1,
                    AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
                    AVEncoderBitRateKey: 64_000,
                ]
                let i = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: outDesc)
                i.expectsMediaDataInRealTime = true
                guard w.canAdd(i) else { throw NSError(domain: "CallRecorder", code: 1) }
                w.add(i)
                // Write in 10 s fragments: if the app is killed or the Mac loses power mid-call,
                // everything up to the last fragment is still playable and gets recovered.
                w.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
                guard w.startWriting() else { throw w.error ?? NSError(domain: "CallRecorder", code: 2) }
                w.startSession(atSourceTime: at)
                writer = w; input = i; firstPTS = at
                // `wait` is unpark, off the capture queue: conv.input is only read on that queue.
                Log.call(self.url.deletingLastPathComponent(), "track \(url.lastPathComponent): \(wait || conv.input.isEmpty ? "held audio" : conv.input) in, 48 kHz mono out")
            } catch {
                fail("could not start writing: \(error.localizedDescription)")
                return
            }
        }
        // Silence for a gap, one second at a time and only while the writer takes it: what it
        // doesn't take is skipped, and the next buffer's time still says where the sound goes.
        if var (t, left) = silence {
            var held = 0
            while left > 0, !failed, let i = input {
                // Held audio (`wait`) waits for the encoder here too, like its sound below.
                if !i.isReadyForMoreMediaData {
                    guard wait, held < 400, writer?.status == .writing else { break }
                    usleep(5_000); held += 1; continue
                }
                held = 0
                guard let z = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: min(left, 48_000)) else { break }
                z.frameLength = z.frameCapacity
                if let d = z.floatChannelData { d[0].update(repeating: 0, count: Int(z.frameLength)) }
                guard let b = sampleBuffer(z, at: t) else { break }
                write(b, to: i)
                t = CMTimeAdd(t, CMTime(value: CMTimeValue(z.frameLength), timescale: CMTimeScale(TrackWriter.rate)))
                left -= z.frameLength
            }
        }
        // Real time: a buffer the writer isn't ready for is dropped, and the next one's time says where it goes.
        var waited = 0
        while wait, waited < 400, let i = input, !failed, writer?.status == .writing, !i.isReadyForMoreMediaData { usleep(5_000); waited += 1 }
        if let i = input, !failed, i.isReadyForMoreMediaData { write(copy, to: i) }
        else if wait, !failed {
            // A writer that stopped is a failure (no more waiting on it); else this stretch is lost.
            if let w = writer, w.status == .failed { fail("could not write: \(w.error?.localizedDescription ?? "the writer stopped")") }
            else { Log.call(self.url.deletingLastPathComponent(), "track \(url.lastPathComponent): \(String(format: "%.2f", Double(out.frameLength) / TrackWriter.rate)) s dropped (the encoder wasn't ready)") }
        }
    }

    private func write(_ b: CMSampleBuffer, to i: AVAssetWriterInput) {
        if i.append(b) { buffers += 1 } else if let e = writer?.error { fail("could not write: \(e.localizedDescription)") }
    }

    private func fail(_ why: String) {
        failed = true
        failure = why
        Log.callError(self.url.deletingLastPathComponent(), "track \(url.lastPathComponent) failed: \(why)")
    }

    /// Our own sample buffer holding a copy of `pcm`, stamped at `at`.
    private func sampleBuffer(_ pcm: AVAudioPCMBuffer, at: CMTime) -> CMSampleBuffer? {
        if outDesc == nil {
            var d: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: outFormat.streamDescription,
                                                 layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                                 extensions: nil, formatDescriptionOut: &d) == noErr else { return nil }
            outDesc = d
        }
        var sb: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(TrackWriter.rate)),
                                        presentationTimeStamp: at, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                                   refcon: nil, formatDescription: outDesc, sampleCount: CMItemCount(pcm.frameLength),
                                   sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                   sampleSizeArray: nil, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        // Copies the samples into a block buffer the sample buffer owns.
        guard CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: kCFAllocatorDefault,
                                                             blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
                                                             bufferList: pcm.audioBufferList) == noErr else { return nil }
        return sb
    }

    func finish() async {
        guard let w = writer, w.status == .writing else { return }
        input?.markAsFinished()
        await w.finishWriting()
        if w.status != .completed { Log.call(self.url.deletingLastPathComponent(), "track \(url.lastPathComponent) finish: \(String(describing: w.error))") }
    }
}

/// Records the screen (H.264 .mp4 via VideoWriter), the system audio and the
/// microphone (separate .m4a files, so the transcript can tell the owner from the other side).
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    let dir: URL
    let config: Config
    private var stream: SCStream?
    /// Second stream that films only the meeting window (a window filter captures no app audio,
    /// so sound comes from the main stream, scoped to the call app).
    private var videoStream: SCStream?
    /// The screen, written from the frames (see VideoWriter). Used on audioQ only.
    private let video: VideoWriter
    /// True while the screen is filmed at all (a stream has a screen output).
    private var filming = false
    /// While true, frames are not written and the last picture (or black) is held: while what is
    /// filmed is being switched, and while nothing of the call is on screen. Used on audioQ only.
    private var holdFrames = false
    /// Frames from before the last switch finished are not written (one can still be on its way).
    private var framesFrom = CMTime.zero
    /// The latest picture that came while frames were held: written when the switch is done, so a
    /// still screen (cameras off, a still slide: no new frames) isn't left black or stale.
    private var heldFrame: (px: CVPixelBuffer, pts: CMTime)?
    /// A black frame the encoder wasn't ready for: tried again on the next frame.
    private var blackPending = false
    private let audioQ = DispatchQueue(label: "recorder.audio")
    private let mic: TrackWriter
    private let system: TrackWriter
    /// The last 16 minutes of each side in memory, for live "Explain" and "Summarize".
    let liveMic = AudioRing()
    let liveSystem = AudioRing()
    var onStreamError: ((Error) -> Void)?
    /// Guards videoStream and streamError: the stream delegate runs on a queue of its own.
    private let lock = NSLock()
    /// Set when the sound stream stopped by itself (also if that happened before anyone listened).
    private var streamError: Error?
    /// What's needed to keep filming only the call (see followCall). A browser call: its meeting
    /// window, filmed while the meeting tab is in front. A native app listed in callWindowTitles
    /// (WhatsApp, Zoom): its call window, wherever it moves; `window` is nil then.
    private struct Follow {
        /// A browser call: the window that holds the meeting tab; nil while it isn't known for sure
        /// (nothing is filmed then). Always nil for a native app.
        var window: SCWindow?
        let display: SCDisplay
        let pid: pid_t
        /// Titles that say the meeting tab is in front. A browser call: only those of the service
        /// the meeting tab's own title matched (see patterns(for:in:)).
        var patterns: [String]
        /// The Meet room code in the meeting tab's title, when it has one: then only a tab with
        /// that code is the call, not any tab whose title looks like a meeting.
        var code: String?
        /// False for a browser call until the meeting tab has been seen in front by its title (it
        /// was found by its tab's address, or its window couldn't be told apart): until then the
        /// browser is asked which window holds it and whether it is in front (followUnarmed).
        var armed = true
        /// A browser call (else a native app's call window).
        var browser = false
        /// A browser call found by its tab's address: that address, to ask the browser again which
        /// window holds it (and whether its tab is in front) while the title hasn't said so.
        var url: String?
        /// The window's title when the browser last said the meeting tab is in front: a change of
        /// it may be another tab, so the browser is asked again at once.
        var seenTitle: String?
        /// A native app whose call window is also known by the hidden mark its title starts with
        /// (WhatsApp), for an app language whose title patterns aren't listed.
        var byMark = false
        var native: Bool { !browser }
    }

    /// What is known of a browser call's window when its recording starts.
    struct Meeting {
        /// The title of the window that holds the meeting tab (its front tab's title): the one
        /// detection saw, or the one the browser gave. "" when not known.
        var name = ""
        /// Found by its tab's address (another tab was in front, or its title says nothing): that
        /// address, the window's place on the screen as the browser gives it, and whether the
        /// meeting tab is the one in front (nil: the browser doesn't say).
        var url: String?
        var bounds: CGRect?
        var front: Bool?
    }

    /// A window of the call app, for telling which one is the call's (pickWindow).
    struct WindowInfo: Equatable {
        var id: CGWindowID
        var title: String
        var frame: CGRect
    }
    private var follow: Follow?
    private var target: ScreenTarget = .call
    /// A native app's call window has been seen (until then its whole app is filmed when it hides).
    private var seenCallWindow = false
    private var following = false
    /// A switch was half done (the new filter is on, the crop is not): switch again next tick even
    /// if the target looks the same.
    private var switchPending = false
    /// The loop that follows the call (see startFollowing), and when it last looked for windows.
    private var followTask: Task<Void, Never>?
    private var lastLook = Date.distantPast
    /// Since when nothing of a browser call is filmed (another tab in front, no picture-in-picture).
    private var awaySince = Date.distantPast
    private var lastSwitchError: String?
    /// Said once that the meeting's window isn't known (not every 2 seconds).
    private var saidNoWindow = false
    /// A native app: when its call window started being looked for, and whether it was said that
    /// it isn't recognised (its title in a language not listed).
    private var nativeSince = Date()
    private var saidNoCallWindow = false
    /// A browser call found by its tab's address: the window's title changed and the browser
    /// couldn't be asked whether the meeting tab is still in front. Black until it says so (the
    /// browser is then asked every 2 seconds, not 4 times a second).
    private var blackUntilAnswer = false
    /// The video stream's settings, changed when the picture-in-picture is filmed (its part of the screen).
    private var videoCfg: SCStreamConfiguration?
    /// What is filmed now, for a still picture of it (picture): under `lock`. nil: nothing is filmed.
    private var filmed: (filter: SCContentFilter, area: CGRect, width: Int, height: Int)?
    /// The settings' own sourceRect (all of what the filter holds), as the video stream started with.
    private var wholeRect = CGRect.zero

    init(dir: URL, config: Config) {
        self.dir = dir
        self.config = config
        mic = TrackWriter(url: dir.appendingPathComponent("mic.m4a"))
        system = TrackWriter(url: dir.appendingPathComponent("system.m4a"))
        video = VideoWriter(url: dir.appendingPathComponent("screen.mp4"))
    }

    /// `meeting`: for browser calls, what is known of the browser window that holds the meeting tab.
    /// Then only that window is filmed (not the user's other browser windows), and nothing while
    /// it can't be told apart from the others for sure.
    /// `held`: the call's sound heard while the owner was asked (recordAskedCallsFromStart): written
    /// at the front of the tracks, so the files cover the call from when it was noticed (the screen
    /// video starts now; its offset in meta.json says so).
    func start(preferPID: pid_t, meeting: Meeting? = nil, held: HeldCapture? = nil) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // Record the display that shows the call app's biggest window; else the main display.
        var display = content.displays.first { $0.displayID == CGMainDisplayID() } ?? content.displays.first
        if preferPID != 0 {
            let wins = content.windows.filter { $0.owningApplication?.processID == preferPID && $0.isOnScreen }
            if let w = wins.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
               let d = content.displays.first(where: { $0.frame.intersects(w.frame) }) {
                display = d
            }
        }
        guard let display else { throw NSError(domain: "CallRecorder", code: 3, userInfo: [NSLocalizedDescriptionKey: "no display"]) }

        // Only the call app's sound and, for browser calls, only the meeting window, so other
        // apps and windows (personal chats, music, notifications) stay out of the recording.
        let callApp = preferPID == 0 ? nil : content.applications.first { $0.processID == preferPID }
        // The meeting window: by its place on the screen when the browser gave it, else by its
        // title, and only when one window alone fits (pickWindow). Several browser windows can
        // share a title ("New Tab"), and the wrong one may show anything.
        let appWins = content.windows.filter { $0.owningApplication?.processID == preferPID && $0.windowLayer == 0 }
        var callWindow: SCWindow?
        if let m = meeting {
            let meetingTitle = m.url == nil && Self.isCallTitle(m.name, patterns: Array(config.meetingTitles.keys))
            let id = Self.pickWindow(name: m.name, bounds: m.bounds, titleIsMeeting: meetingTitle,
                                     among: appWins.map { WindowInfo(id: $0.windowID, title: $0.title ?? "", frame: $0.frame) })
            callWindow = id.flatMap { id in appWins.first { $0.windowID == id } }
        }

        // Sound: only the call app (falls back to everything when there is no known call app).
        let audioFilter: SCContentFilter
        if config.recordOnlyCallApp, let callApp {
            audioFilter = SCContentFilter(display: display, including: [callApp], exceptingWindows: [])
            Log.call(self.dir, "capturing only \(callApp.bundleIdentifier) (pid \(preferPID))")
        } else {
            // Never this app's own cards (the brief, Explain): they can hold what the owner's own
            // sources say, and the video is read by the filing sessions.
            let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            audioFilter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            if me.isEmpty { Log.call(self.dir, "this app isn't in the list of apps to leave out of the recording: its cards are kept out only by being hidden from screen capture") }
        }
        // Picture: the meeting window when we know it, else the same as the sound.
        var videoFilter = audioFilter
        var size = CGSize(width: display.width, height: display.height)
        var startAway = false
        if config.recordOnlyCallApp, let m = meeting {
            // Found by a meeting title (the meeting tab was in front): while another tab is in front
            // of that window, film the call's picture-in-picture instead, or nothing.
            // Remembered from its title: the service's own patterns and the Meet room code, so
            // another tab whose title merely looks like some meeting isn't taken for the call.
            let all = config.meetingTitles, title = callWindow?.title ?? ""
            let byTitle = callWindow != nil && Self.isCallTitle(title, patterns: Array(all.keys))
            // Not by its title: the browser is asked every 2 seconds which window holds the
            // meeting tab and whether it is in front (followUnarmed), until the title says so.
            let filmNow = callWindow != nil && (byTitle || m.front != false)
            follow = Follow(window: callWindow, display: display, pid: preferPID, patterns: Self.patterns(for: title, in: all),
                            code: Self.meetCode(in: title), armed: byTitle, browser: true, url: m.url,
                            seenTitle: filmNow && !byTitle ? title : nil)
            if let callWindow, filmNow {
                videoFilter = SCContentFilter(desktopIndependentWindow: callWindow)
                size = callWindow.frame.size
                Log.call(self.dir, "filming only the meeting window '\(title)'")
                if !byTitle {
                    Log.call(self.dir, m.front == true ? "meeting tab found by its address, in front of its window: filming that window"
                              : "meeting tab found by its address, not its title: filming its window as it is until the meeting tab is in front")
                }
            } else {
                // Never another window, and never all of the browser's windows: nothing (black)
                // until the meeting's window is known and its tab is in front.
                videoFilter = SCContentFilter(display: display, including: [SCWindow]())
                target = .away
                awaySince = Date()
                startAway = true
                if callWindow == nil {
                    saidNoWindow = true
                    Log.call(self.dir, "can't tell which of \(appWins.count) browser windows holds the meeting: not filming the screen until it can be told (never another window)")
                } else {
                    Log.call(self.dir, "meeting tab found by its address, behind another tab of its window: not filming the screen until it is in front")
                }
            }
        }
        // A native app whose call has a window of its own (WhatsApp, Zoom): film only that window,
        // not the app's other windows (the chat list, the home window). Until it shows up, the app.
        var startArea = CGRect.null
        if config.recordOnlyCallApp, meeting == nil, let callApp,
           let pats = config.callWindowTitles.filter({ callApp.bundleIdentifier.hasPrefix($0.key) })
               .max(by: { $0.key.count < $1.key.count })?.value, !pats.isEmpty {
            let byMark = Self.marksCallWindow(callApp.bundleIdentifier)
            follow = Follow(window: nil, display: display, pid: preferPID, patterns: pats, byMark: byMark)
            nativeSince = Date()
            let found = Self.callWindow(content.windows.filter { $0.owningApplication?.processID == preferPID && $0.isOnScreen }
                .map { ($0.windowID, $0.windowLayer, $0.title ?? "", $0.frame) }, patterns: pats, byMark: byMark)
            // The frame stays the display's size (not the call window's), so a window made bigger
            // later is filmed at that size too.
            if let found, let w = content.windows.first(where: { $0.windowID == found.id }),
               let d = Self.display(for: found.frame, in: content.displays) {
                videoFilter = SCContentFilter(display: d, including: [w])
                startArea = Self.area(of: found.frame, on: d.frame)
                size = CGSize(width: d.width, height: d.height)
                target = .window(found.id, found.frame)
                seenCallWindow = true
                Log.call(self.dir, "filming only the call window '\(w.title ?? "")'")
            } else {
                // A filter of its own, so the picture is a stream of its own that can be switched
                // to the call window once it appears.
                videoFilter = SCContentFilter(display: display, including: [callApp], exceptingWindows: [])
                target = .app
                Log.call(self.dir, "call window not found yet: filming \(callApp.bundleIdentifier) until it shows")
            }
        }
        let separateVideo = videoFilter !== audioFilter

        func videoConfig(_ f: SCContentFilter, _ cfg: SCStreamConfiguration) {
            let scale = CGFloat(f.pointPixelScale)
            var w = Int(size.width * scale), h = Int(size.height * scale)
            if w > config.maxVideoWidth { h = h * config.maxVideoWidth / w; w = config.maxVideoWidth }
            cfg.width = max(2, w & ~1); cfg.height = max(2, h & ~1)
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, config.videoFPS)))
            cfg.showsCursor = true
            cfg.queueDepth = 6
            // A picture-in-picture window swapped in mid-call is smaller: scale it into the same frame.
            cfg.scalesToFit = true
            cfg.preservesAspectRatio = true
        }

        let cfg = SCStreamConfiguration()
        if config.recordScreen && !separateVideo {
            videoConfig(audioFilter, cfg)
        } else {
            cfg.width = 2; cfg.height = 2
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        }
        cfg.capturesAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 1
        cfg.excludesCurrentProcessAudio = true
        // Without the Microphone permission, still record the screen and the other side.
        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        cfg.captureMicrophone = micOK
        if !micOK { Log.call(self.dir, "microphone not authorized: recording without the owner's mic") }

        let s = SCStream(filter: audioFilter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQ)
        if micOK { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQ) }
        if config.recordScreen && !separateVideo {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: audioQ)
            filming = true
            lock.withLock { filmed = (audioFilter, .null, cfg.width, cfg.height) }
        }
        // Held sound: the live buffers wait until it is written, so it goes first.
        if held != nil { mic.park(); system.park() }
        try await s.startCapture()
        stream = s
        if let held {
            // Stopped only once this stream runs (no gap), and cut where its own sound starts (no
            // word twice). Written off the capture queue, which goes on taking the live sound.
            let h = await held.take()
            let (m, sy) = (mic, system)
            await Task.detached { m.unpark(held: h.mic); sy.unpark(held: h.system) }.value
            let secs = Double(max(h.mic.reduce(0) { $0 + $1.samples.count }, h.system.reduce(0) { $0 + $1.samples.count })) / Double(HeldAudio.rate)
            Log.call(self.dir, "kept \(Int(secs)) s from before Record" + (h.dropped >= 1 ? "; the first \(Int(h.dropped)) s of the call were dropped (only the last \(HeldAudio.maxSeconds / 60) min are held)" : ""))
        }
        do {

        if config.recordScreen && separateVideo {
            let vcfg = SCStreamConfiguration()
            videoConfig(videoFilter, vcfg)
            wholeRect = vcfg.sourceRect
            if !startArea.isNull { vcfg.sourceRect = startArea }
            videoCfg = vcfg
            vcfg.capturesAudio = false
            let v = SCStream(filter: videoFilter, configuration: vcfg, delegate: self)
            // Nothing to film yet: no frame is written until the meeting's window is filmed.
            if startAway { audioQ.sync { holdFrames = true } }
            try v.addStreamOutput(self, type: .screen, sampleHandlerQueue: audioQ)
            do {
                try await v.startCapture()
                lock.withLock { videoStream = v; filmed = (videoFilter, startArea, vcfg.width, vcfg.height) }
                filming = true
            } catch {
                // Keep the audio recording going even if the window can't be filmed.
                Log.call(self.dir, "window video failed (\(error)); recording sound only")
            }
        }
        } catch {
            try? await s.stopCapture()   // don't leave the audio stream running behind a failed start
            stream = nil
            throw error
        }
        Log.call(self.dir, "capture started on display \(display.displayID); video \(separateVideo ? "meeting window" : "display")")
        startFollowing()
    }

    /// How often the call is followed. A tab switch shows the other tab in the meeting window until
    /// it is noticed, so this is short: about a quarter of a second of it at most.
    static let followInterval: UInt64 = 250_000_000

    /// While filming only the call, check what is in front 4 times a second, until the recording stops.
    private func startFollowing() {
        guard config.recordScreen, lock.withLock({ follow != nil && videoStream != nil }) else { return }
        followTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                // Ends with the recording, or when the video stream is gone (nothing left to switch).
                guard let self, !self.stopping, self.lock.withLock({ self.videoStream != nil }) else { return }
                await self.followCall()
                try? await Task.sleep(nanoseconds: Recorder.followInterval)
            }
        }
    }

    /// While another tab is in front, how long before looking for the picture-in-picture again
    /// (finding it reads every window on screen, too much to do 4 times a second). Right after a
    /// switch, at once. With no picture-in-picture yet, soon for the first 2 seconds (the browser
    /// opens it a moment after the switch), then every 2 seconds. While filming it, every 2 seconds
    /// too, in case it closed, moved or another one opened.
    static func lookAgainAfter(_ t: ScreenTarget, awayFor: TimeInterval = 0) -> TimeInterval {
        switch t {
        case .pip: return 2
        case .away: return awayFor < 2 ? 0.5 : 2
        default: return 0
        }
    }

    // MARK: following the call's tab

    /// What the video shows. A browser call: its meeting window (the meeting tab is in front), the
    /// call's picture-in-picture window (another tab is in front; at this place on the screen, so a
    /// move or resize is followed), or nothing (black) when there is neither. A native app: its call
    /// window (at this place on the screen), the whole app until the call window shows, or nothing
    /// while the call window is hidden.
    enum ScreenTarget: Equatable { case call, pip(CGWindowID, CGRect), away, window(CGWindowID, CGRect), app }

    /// Hidden marks some apps put in titles (WhatsApp starts its call window's title with U+200E).
    static func plainTitle(_ t: String) -> String {
        t.replacingOccurrences(of: "[\u{200E}\u{200F}\u{202A}-\u{202E}\u{2066}-\u{2069}]", with: "", options: .regularExpression)
    }

    /// A native app's call window: an ordinary window whose title holds one of the patterns. The
    /// biggest one wins (a call window and its small floating thumbnail can share a title).
    /// `byMark` (WhatsApp): when no title matches (the app in a language not listed), the one
    /// ordinary window whose title starts with a direction mark, which only its call window has.
    static func callWindow(_ wins: [(id: CGWindowID, layer: Int, title: String, frame: CGRect)], patterns: [String],
                           byMark: Bool = false) -> (id: CGWindowID, frame: CGRect)? {
        let big = wins.filter { $0.layer == 0 && $0.frame.width >= 120 && $0.frame.height >= 90 }
        if let w = big.filter({ isCallTitle(plainTitle($0.title), patterns: patterns) })
            .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) { return (w.id, w.frame) }
        guard byMark else { return nil }
        let marked = big.filter { w in
            guard let c = w.title.unicodeScalars.first, c == "\u{200E}" || c == "\u{200F}" else { return false }
            return !plainTitle(w.title).trimmingCharacters(in: .whitespaces).isEmpty
        }
        return marked.count == 1 ? (marked[0].id, marked[0].frame) : nil
    }

    /// Apps whose call window's title starts with a direction mark (WhatsApp), by bundle id.
    static func marksCallWindow(_ bundleID: String) -> Bool {
        bundleID.hasPrefix("net.whatsapp.WhatsApp") || bundleID.hasPrefix("desktop.WhatsApp")
    }

    /// Where a native app's video goes next: its call window when it is on screen. Until the call
    /// window has been seen once, the whole app (so nothing is lost if its title isn't known). After
    /// that, while it is hidden: the app's floating call window if it shows one (Zoom's video strip
    /// while you share your screen, a mini call window), else nothing.
    static func nativeTarget(found: (id: CGWindowID, frame: CGRect)?, floating: (id: CGWindowID, frame: CGRect)?,
                             seen: Bool) -> ScreenTarget {
        if let w = found { return .window(w.id, w.frame) }
        if !seen { return .app }
        if let w = floating { return .window(w.id, w.frame) }
        return .away
    }

    /// The app's biggest floating window that is big enough to be a call's video (not a menu, a
    /// toolbar strip or a badge).
    static func floatingWindow(_ wins: [(id: CGWindowID, layer: Int, title: String, frame: CGRect)]) -> (id: CGWindowID, frame: CGRect)? {
        wins.filter { $0.layer > 0 && $0.layer < 20 && $0.frame.width >= 120 && $0.frame.height >= 90
            && $0.frame.width <= 1400 && $0.frame.height <= 1000 }   // not a screen-sized overlay (Zoom's share border)
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }.map { ($0.id, $0.frame) }
    }

    /// A window's place on a display, in that display's points (for sourceRect): only the part on
    /// that display, so a window partly off screen or across two screens never gives a bad rect.
    static func area(of frame: CGRect, on display: CGRect) -> CGRect {
        let r = frame.intersection(display)
        guard !r.isNull, r.width >= 2, r.height >= 2 else { return CGRect(x: 0, y: 0, width: display.width, height: display.height) }
        return CGRect(x: r.minX - display.minX, y: r.minY - display.minY, width: r.width, height: r.height)
    }

    /// The display that shows most of a window.
    static func bestDisplay(for frame: CGRect, in displays: [CGRect]) -> Int? {
        displays.indices.filter { displays[$0].intersects(frame) }.max { a, b in
            let x = displays[a].intersection(frame), y = displays[b].intersection(frame)
            return x.width * x.height < y.width * y.height
        }
    }
    private static func display(for frame: CGRect, in displays: [SCDisplay]) -> SCDisplay? {
        bestDisplay(for: frame, in: displays.map(\.frame)).map { displays[$0] }
    }

    /// The on-screen windows of one app, read without ScreenCaptureKit (cheap enough for every tick).
    private static func windows(of pid: pid_t) -> [(id: CGWindowID, layer: Int, title: String, frame: CGRect)] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
                  let id = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
            return (CGWindowID(id), w[kCGWindowLayer as String] as? Int ?? 0, w[kCGWindowName as String] as? String ?? "", frame)
        }
    }

    static func isCallTitle(_ title: String, patterns: [String]) -> Bool {
        patterns.contains { !$0.isEmpty && title.localizedCaseInsensitiveContains($0) }
    }

    /// The Meet room code in a Meet tab's title ("Meet - abc-defg-hij"); nil for any other title.
    static func meetCode(in title: String) -> String? {
        guard let r = title.range(of: #"(Meet [-–] |meet\.google\.com/)[a-z]{3}-[a-z]{4}-[a-z]{3}(?![a-z-])"#,
                                  options: .regularExpression) else { return nil }
        return String(title[r].suffix(12))
    }

    /// The title patterns that say the meeting tab is in front, once its title is known: those of
    /// the service(s) that title matched (`all`: pattern → service), not every service's. All of
    /// them when it matched none (a tab found by its address).
    static func patterns(for title: String, in all: [String: String]) -> [String] {
        let services = Set(all.filter { isCallTitle(title, patterns: [$0.key]) }.values)
        if services.isEmpty { return Array(all.keys) }
        return Array(all.filter { services.contains($0.value) }.keys)
    }

    /// The meeting tab is in front: a meeting title and, when the room code is known, that code.
    static func isMeetingTab(_ title: String, patterns: [String], code: String?) -> Bool {
        guard isCallTitle(title, patterns: patterns) else { return false }
        guard let code else { return true }
        // Another room's code: another meeting. No code: Meet may show the meeting's name instead
        // ("Meet – Weekly sync"), which still counts when it is a Meet tab's own title.
        if let other = meetCode(in: title) { return other == code }
        return title.hasPrefix("Meet - ") || title.hasPrefix("Meet – ")
    }

    /// nil title: the window couldn't be read (stay as it is, on the call).
    static func screenTarget(title: String?, patterns: [String], code: String? = nil,
                             pip: (id: CGWindowID, frame: CGRect)?) -> ScreenTarget {
        guard let title, !isMeetingTab(title, patterns: patterns, code: code) else { return .call }
        return pip.map { ScreenTarget.pip($0.id, $0.frame) } ?? .away
    }

    /// A picture-in-picture window of the browser: floating above normal windows (or named so), and
    /// small. Chrome opens one by itself for Meet when you switch tabs. The biggest one wins.
    static func pipWindow(_ wins: [(id: CGWindowID, layer: Int, title: String, size: CGSize)], except call: CGWindowID) -> CGWindowID? {
        wins.filter { w in
            w.id != call && (w.layer > 0 && w.layer < 20 || w.title.range(of: "picture.in.picture", options: [.regularExpression, .caseInsensitive]) != nil)
                && w.size.width >= 120 && w.size.height >= 90 && w.size.width <= 1400 && w.size.height <= 1000
        }.max { $0.size.width * $0.size.height < $1.size.width * $1.size.height }?.id
    }

    /// The meeting window's current title (its front tab), read without asking the browser.
    private static func title(of id: CGWindowID) -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let w = list.first else { return nil }
        return w[kCGWindowName as String] as? String
    }

    /// Called 4 times a second while recording (startFollowing): if another tab is now in front of the meeting tab,
    /// film the call's picture-in-picture window instead, or nothing; back to the window when the
    /// meeting tab is in front again. The video keeps running, so it stays in step with the sound.
    func followCall() async {
        guard config.recordScreen, let f = lock.withLock({ follow }), !stopping else { return }
        // One at a time.
        guard let v = lock.withLock({ () -> SCStream? in
            guard !following, let v = videoStream else { return nil }
            following = true
            return v
        }) else { return }
        defer { lock.withLock { following = false } }
        if f.native {
            // A native app: follow its call window, once a second (no other tab can show here, and
            // a window being dragged shouldn't re-switch the stream 4 times a second).
            let now = Date()
            guard lock.withLock({ () -> Bool in
                guard switchPending || now.timeIntervalSince(lastLook) >= 1 else { return false }
                lastLook = now
                return true
            }) else { return }
            let wins = Self.windows(of: f.pid)
            let found = Self.callWindow(wins, patterns: f.patterns, byMark: f.byMark)
            let (seen, say) = lock.withLock { () -> (Bool, Bool) in
                if found != nil { seenCallWindow = true }
                // Still not seen well into the call: its title is likely in a language not listed.
                let late = !seenCallWindow && !saidNoCallWindow && now.timeIntervalSince(nativeSince) >= 20
                if late { saidNoCallWindow = true }
                return (seenCallWindow, late)
            }
            if say {
                Log.call(self.dir, "the call window wasn't recognised by its title (an app language not listed?): filming the whole app. Add a piece of its title to callWindowTitles in the settings file to film only the call window")
            }
            let next = Self.nativeTarget(found: found, floating: Self.floatingWindow(wins), seen: seen)
            guard lock.withLock({ next != target || switchPending }) else { return }
            let content = next == .away ? nil : try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            await switchTo(next, on: v, follow: f, windows: content?.windows ?? [], displays: content?.displays ?? [])
            return
        }
        if !f.armed { await followUnarmed(f, on: v); return }
        guard let window = f.window else { return }
        let title = Self.title(of: window.windowID)
        // Another tab is in front (a title that can't be read: stay as it is, on the call).
        let away = title.map { !Self.isMeetingTab($0, patterns: f.patterns, code: f.code) } ?? false
        if away {
            // Already filming the picture-in-picture or nothing: look again only now and then.
            let now = Date()
            let due = lock.withLock { () -> Bool in
                let wait = Self.lookAgainAfter(target, awayFor: now.timeIntervalSince(awaySince))
                guard switchPending || now.timeIntervalSince(lastLook) >= wait else { return false }
                lastLook = now
                return true
            }
            guard due else { return }
        }
        if away, let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) {
            let wins = content.windows.filter { $0.owningApplication?.processID == f.pid }
            let id = Self.pipWindow(wins.map { ($0.windowID, $0.windowLayer, $0.title ?? "", $0.frame.size) }, except: window.windowID)
            // With its place on the screen: a picture-in-picture that was moved or resized is a new target.
            let pip = wins.first { $0.windowID == id }.map { (id: $0.windowID, frame: $0.frame) }
            let next = Self.screenTarget(title: title, patterns: f.patterns, code: f.code, pip: pip)
            await switchTo(next, on: v, follow: f, windows: wins, displays: content.displays)
        } else {
            await switchTo(Self.screenTarget(title: title, patterns: f.patterns, code: f.code, pip: nil), on: v, follow: f, windows: [], displays: [])
        }
    }

    /// A browser call whose meeting tab hasn't been seen in front by its title yet: it was found by
    /// its tab's address (another tab was in front, or its title says nothing about a meeting), or
    /// its window couldn't be told apart when the recording started. The window's title is read
    /// every time (once it is a meeting's, the call is followed by title like any other). Until
    /// then the browser is asked every 2 seconds which window holds the meeting tab and whether
    /// that tab is in front: the window is filmed only while it is, the call's picture-in-picture
    /// or nothing while another tab is, and nothing at all while the window isn't known for sure.
    private func followUnarmed(_ f: Follow, on v: SCStream) async {
        var f = f
        let title = f.window.flatMap { Self.title(of: $0.windowID) }
        if let title, Self.isCallTitle(title, patterns: f.patterns) {
            // Its title is known now: from here on only that service's titles (and room code) count.
            let pats = Self.patterns(for: title, in: config.meetingTitles), code = Self.meetCode(in: title)
            lock.withLock { follow?.armed = true; follow?.patterns = pats; follow?.code = code; blackUntilAnswer = false }
            Log.call(self.dir, "meeting tab in front: from now on filming only the call")
            return   // the next look, a moment from now, films it
        }
        // Black because the title changed while the browser didn't answer, and the title is back to
        // the one last confirmed as the meeting tab's: that tab is in front again. Film it again
        // without waiting for the browser (it may never answer again: Automation turned off).
        if let title, title == f.seenTitle,
           lock.withLock({ () -> Bool in
               guard blackUntilAnswer, target == .call else { return false }
               blackUntilAnswer = false
               switchPending = false
               return true
           }) {
            audioQ.sync { holdFrames = false; heldFrame = nil }
            Log.call(self.dir, "the meeting window's title is back to the meeting tab's: filming it again")
            return
        }
        // The filmed window's title changed: maybe another tab is in front now. Ask at once, and
        // write nothing new until the browser has answered.
        let changed = lock.withLock({ target == .call && !switchPending }) && title != nil && title != f.seenTitle
        let now = Date()
        guard lock.withLock({ () -> Bool in
            guard changed || switchPending && !blackUntilAnswer || now.timeIntervalSince(lastLook) >= 2 else { return false }
            lastLook = now
            return true
        }) else { return }
        if changed { audioQ.sync { holdFrames = true } }
        // Goes on with the picture as it was (the look changed nothing).
        func release() {
            audioQ.sync {
                holdFrames = false
                if let h = heldFrame { video.append(h.px, at: h.pts) }
                heldFrame = nil
            }
        }
        let look = await lookForMeeting(f)
        guard !stopping else { return }
        if case .unknown = look {} else { lock.withLock { blackUntilAnswer = false } }
        switch look {
        case .unknown:
            // The browser didn't answer this time; asked again in 2 seconds. Nothing changed: as it
            // was. The title changed: another tab may be in front, so never its picture: black
            // until the browser says the meeting tab is in front (pending: that answer switches back).
            guard changed else { break }
            let say = lock.withLock { () -> Bool in
                defer { blackUntilAnswer = true; switchPending = true }
                return !blackUntilAnswer
            }
            if say { Log.call(self.dir, "the meeting window's title changed and the browser didn't answer: not filming the screen until it says the meeting tab is in front") }
            let t = CMClockGetTime(CMClockGetHostTimeClock())
            audioQ.sync { holdFrames = true; heldFrame = nil; writeBlack(at: t) }
        case .nowhere:
            let say = lock.withLock { () -> Bool in
                defer { saidNoWindow = true }
                follow?.window = nil; follow?.seenTitle = nil
                return f.window != nil || !saidNoWindow
            }
            if say { Log.call(self.dir, "can't tell which browser window holds the meeting: not filming the screen until it can be told (never another window)") }
            f.window = nil
            await switchTo(.away, on: v, follow: f, windows: [], displays: [])
        case .found(let w, let front):
            let moved = w.windowID != f.window?.windowID
            let seen = front == false ? nil : Self.title(of: w.windowID)
            let wasCall = lock.withLock { () -> Bool in
                follow?.window = w; follow?.seenTitle = seen
                saidNoWindow = false
                return target == .call && !switchPending
            }
            f.window = w
            f.seenTitle = seen
            if moved { Log.call(self.dir, "the meeting is in the browser window '\(w.title ?? "")': that window is the one filmed from now on") }
            if front == false {
                // Another tab is in front of the meeting's: its picture-in-picture, or nothing.
                let away = await awayTarget(f)
                await switchTo(away.target, on: v, follow: f, windows: away.windows, displays: away.displays)
            } else if wasCall && !moved {
                if changed { release() }
            } else {
                // Another window than the one filmed: switch even though the target is still "the call".
                if moved { lock.withLock { switchPending = true } }
                await switchTo(.call, on: v, follow: f, windows: [], displays: [])
            }
        }
    }

    /// What asking for the meeting's window came to.
    private enum Look {
        /// This window, and whether the meeting tab is in front of it (nil: the browser doesn't say).
        case found(SCWindow, Bool?)
        /// Asked, and no window can be told to be the meeting's for sure.
        case nowhere
        /// Couldn't ask this time.
        case unknown
    }

    /// Which browser window holds the meeting now. Found by its tab's address: the browser says
    /// which window has that tab and where it is on the screen. Found by a title that couldn't be
    /// told apart at the start: the browser's window with a meeting's title now.
    private func lookForMeeting(_ f: Follow) async -> Look {
        let pid = f.pid
        var tab: CallDetector.MeetingTab?
        if let url = f.url {
            let cfg = config
            guard let all = await Task.detached(operation: { CallDetector.browserWindows(pid: pid) }).value else { return .unknown }
            tab = CallDetector.meetingTab(url: url, urlPatterns: Array(cfg.browserMeetingURLs.keys), in: all)
            if tab == nil { return .nowhere }
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return .unknown }
        let wins = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
        let infos = wins.map { WindowInfo(id: $0.windowID, title: $0.title ?? "", frame: $0.frame) }
        let id: CGWindowID?
        if let tab {
            id = Self.pickWindow(name: tab.name, bounds: tab.bounds, titleIsMeeting: false, among: infos)
        } else {
            // Every window with a meeting's title shows a meeting: the biggest of them.
            id = infos.filter { Self.isCallTitle($0.title, patterns: f.patterns) && $0.frame.width >= 120 && $0.frame.height >= 90 }
                .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }?.id
        }
        guard let id, let w = wins.first(where: { $0.windowID == id }) else { return .nowhere }
        // By its title: a meeting's title is the tab in front.
        let front: Bool? = tab == nil ? true : tab?.front
        return .found(w, front)
    }

    /// Another tab is in front of the meeting's: the call's picture-in-picture when the browser
    /// shows one, else nothing.
    private func awayTarget(_ f: Follow) async -> (target: ScreenTarget, windows: [SCWindow], displays: [SCDisplay]) {
        guard let window = f.window,
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return (.away, [], []) }
        let wins = content.windows.filter { $0.owningApplication?.processID == f.pid }
        let id = Self.pipWindow(wins.map { ($0.windowID, $0.windowLayer, $0.title ?? "", $0.frame.size) }, except: window.windowID)
        let pip = wins.first { $0.windowID == id }.map { ScreenTarget.pip($0.windowID, $0.frame) }
        return (pip ?? .away, wins, content.displays)
    }

    /// The window a browser call is in, among the browser's ordinary windows; nil when it can't
    /// be told for sure. With the window's place on the screen (the browser gave it with the
    /// meeting tab): the one window there; of several stacked exactly on each other, the one with
    /// that title; and when no window is there (it moved since), the only window with that title.
    /// By title alone: the only window with it. Several windows that share a title are never
    /// guessed between ("New Tab" twice), unless the title is a meeting's own: then each of them
    /// shows the meeting, and the biggest is filmed.
    static func pickWindow(name: String, bounds: CGRect?, titleIsMeeting: Bool, among wins: [WindowInfo]) -> CGWindowID? {
        // Ignoring the mute/sound badge and the space around it.
        func norm(_ t: String) -> String {
            t.replacingOccurrences(of: "[\u{1F507}\u{1F508}\u{1F509}\u{1F50A}]", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        let n = norm(name)
        if let b = bounds {
            let there = b.width >= 2 && b.height >= 2 ? wins.filter { sameFrame($0.frame, b) } : []
            if there.count == 1 { return there[0].id }
            let named = (there.isEmpty ? wins : there).filter { !n.isEmpty && norm($0.title) == n }
            return named.count == 1 ? named[0].id : nil
        }
        guard !n.isEmpty else { return nil }
        var named = wins.filter { $0.title == name }
        if named.isEmpty { named = wins.filter { norm($0.title) == n } }
        // A small change of the title between detection and now.
        if named.isEmpty { named = wins.filter { let t = norm($0.title); return !t.isEmpty && (t.contains(n) || n.contains(t)) } }
        if named.count == 1 { return named[0].id }
        guard titleIsMeeting else { return nil }
        return named.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }?.id
    }

    /// The same place on the screen, give or take a few points (a browser rounds its own numbers).
    static func sameFrame(_ a: CGRect, _ b: CGRect, within d: CGFloat = 3) -> Bool {
        abs(a.minX - b.minX) <= d && abs(a.minY - b.minY) <= d && abs(a.width - b.width) <= d && abs(a.height - b.height) <= d
    }

    private func switchTo(_ next: ScreenTarget, on v: SCStream, follow f: Follow,
                          windows: [SCWindow], displays: [SCDisplay]) async {
        guard lock.withLock({ next != target || switchPending }) else { return }
        let filter: SCContentFilter
        // The part of what the filter holds to film. All of it: the rect the stream's settings
        // started with, not a null rect (its origin is infinite); should that one ever be null,
        // a display's own rect.
        var area = wholeRect
        func all(_ d: SCDisplay) -> CGRect {
            wholeRect.isNull ? CGRect(x: 0, y: 0, width: d.width, height: d.height) : wholeRect
        }
        switch next {
        case .call:
            guard let w = f.window else { return }
            filter = SCContentFilter(desktopIndependentWindow: w)
        case .window(let id, let frame):
            // Like the picture-in-picture: its part of the display, so the stream outlives the window.
            guard let w = windows.first(where: { $0.windowID == id }) else { return }
            let d = Self.display(for: frame, in: displays) ?? f.display
            filter = SCContentFilter(display: d, including: [w])
            area = Self.area(of: frame, on: d.frame)
        case .app:
            guard let app = windows.first(where: { $0.owningApplication?.processID == f.pid })?.owningApplication else { return }
            filter = SCContentFilter(display: f.display, including: [app], exceptingWindows: [])
            area = all(f.display)
        case .pip(let id, let frame):
            // Filmed as its part of the display, not as a window: the browser closes the
            // picture-in-picture the moment the meeting tab is back, and a stream filming a closed
            // window stops for good (the rest of the call would have no video).
            guard let w = windows.first(where: { $0.windowID == id }) else { return }
            let d = Self.display(for: frame, in: displays) ?? f.display
            filter = SCContentFilter(display: d, including: [w])
            area = Self.area(of: frame, on: d.frame)
        case .away:
            filter = SCContentFilter(display: f.display, including: [SCWindow]())   // nothing: black frames
            area = all(f.display)
        }
        let before = lock.withLock { target }
        // Hold the last picture while switching: between the new filter and its crop the stream
        // films the whole display with only that window on it (seen as a small picture-in-picture
        // floating in a black screen).
        audioQ.sync { holdFrames = true }
        var filterOn = false
        do {
            // The filter first: a crop on another display only makes sense once the filter is on it.
            try await v.updateContentFilter(filter)
            filterOn = true
            if let c = videoCfg, c.sourceRect != area {
                let old = c.sourceRect
                c.sourceRect = area
                do { try await v.updateConfiguration(c) } catch { c.sourceRect = old; throw error }   // tried again next tick
            }
            let done = CMClockGetTime(CMClockGetHostTimeClock())   // frames from here on show the new target
            lock.withLock {
                if next == .away, before != .away { awaySince = Date() }
                target = next; switchPending = false; lastSwitchError = nil
                if let f = filmed { filmed = (filter, area == wholeRect ? .null : area, f.width, f.height) }
            }
            // Nothing of the call on screen: black, held until the call is back. Else the new picture.
            audioQ.sync {
                if next == .away {
                    holdFrames = true
                    writeBlack(at: done)
                } else {
                    holdFrames = false
                    blackPending = false
                    if let h = heldFrame, CMTimeCompare(h.pts, done) >= 0 { video.append(h.px, at: h.pts) }
                }
                heldFrame = nil
                framesFrom = done
            }
            switch next {
            case .call: Log.call(self.dir, "meeting tab in front again: filming the meeting window")
            case .pip(let id, _):
                // Not on every move of it.
                if case .pip(id, _) = before {} else { Log.call(self.dir, "another tab in front: filming the call's picture-in-picture") }
            case .away where f.browser && f.window == nil: break   // said where it was found out (followUnarmed)
            case .away where f.native: Log.call(self.dir, "call window hidden: not filming the screen until it is back")
            case .away: Log.call(self.dir, "another tab in front and no picture-in-picture: not filming the screen until the meeting tab is back")
            case .window(let id, _):
                if case .window(id, _) = before {} else { Log.call(self.dir, "filming only the call window") }   // not on every move
            case .app: Log.call(self.dir, "filming the call app")
            }
        } catch {
            // Tried 4 times a second: log a failure once, not every time.
            let e = "\(error)"
            if lock.withLock({ () -> Bool in defer { lastSwitchError = e }; return lastSwitchError != e }) {
                Log.call(self.dir, "could not switch what is filmed: \(e)")
            }
            if next != .call && before == .call || next == .away {
                // Never film the other tab, even if the switch failed: black until the call (or its
                // picture-in-picture) is filmed. Pending, so coming back switches (and stops the
                // black) even if the target then looks unchanged.
                lock.withLock { switchPending = true }
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                audioQ.sync { holdFrames = true; heldFrame = nil; writeBlack(at: now) }
            } else if filterOn {
                // The new filter is on but not its crop: keep holding, and finish the switch next tick.
                lock.withLock { switchPending = true }
            } else {
                // Nothing changed: film what was filmed before.
                audioQ.sync { holdFrames = before == .away }
            }
        }
    }

    /// On audioQ: a black frame, tried again with the next frame if the encoder wasn't ready.
    private func writeBlack(at t: CMTime) {
        blackPending = !video.appendBlack(at: t)
    }

    /// On audioQ: the video stream is gone for good, so the rest of the video is black, not the
    /// last picture frozen. No frame comes any more to try again with, so this tries by itself
    /// for a few seconds when the encoder isn't ready.
    private func blackOut(tries: Int = 20) {
        holdFrames = true
        heldFrame = nil
        writeBlack(at: CMClockGetTime(CMClockGetHostTimeClock()))
        guard blackPending, tries > 0, !stopping else { return }
        audioQ.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.blackOut(tries: tries - 1) }
    }

    /// Stops capture and finalises all files. Returns per-track start offsets in seconds
    /// relative to the earliest track, so the transcript lines up.
    private var stopResult: [String: Double]?
    private var stopping = false

    func stop() async -> [String: Double] {
        // Idempotent: a second stop (e.g. both streams erroring) waits for and returns the first.
        if stopping {
            while stopResult == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            return stopResult!
        }
        stopping = true
        followTask?.cancel()
        await followTask?.value   // a switch in flight finishes before the streams stop
        let end = CMClockGetTime(CMClockGetHostTimeClock())   // the video lasts until here, like the sound
        let v = lock.withLock { () -> SCStream? in defer { videoStream = nil }; return videoStream }
        for s in [stream, v].compactMap({ $0 }) {
            do { try await s.stopCapture() } catch { Log.call(self.dir, "stopCapture: \(error)") }
        }
        stream = nil
        // Let any sample still being appended on audioQ finish before the writers close.
        audioQ.sync {}
        await mic.finish()
        await system.finish()
        if filming { await video.finish(audioQ.sync { video.close(end: end) }) }
        var starts: [String: CMTime] = [:]
        if let t = mic.firstPTS { starts["mic"] = t }
        if let t = system.firstPTS { starts["system"] = t }
        if let t = video.firstPTS { starts["video"] = t }
        let base = starts.values.min() ?? .zero
        Log.call(self.dir, "stopped; mic buffers=\(mic.buffers) system buffers=\(system.buffers)")
        let r = starts.mapValues { CMTimeGetSeconds(CMTimeSubtract($0, base)) }
        stopResult = r
        return r
    }

    /// The call's own window is filmed whenever it is on screen: not a screen that isn't recorded, all of
    /// it, nor all of an app's windows (Teams: its chat list names people who aren't on the call).
    var canPicture: Bool {
        guard config.recordScreen, config.recordOnlyCallApp else { return false }
        return lock.withLock { filmed != nil && follow != nil && target != .app }
    }

    /// A still picture of what is filmed now, kept nowhere, and whether it is a browser's whole window
    /// (its tabs and address bar at the top). nil while nothing of the call is on screen, or when the
    /// call's own window isn't what is filmed (canPicture).
    func picture() async -> (image: CGImage, browser: Bool)? {
        guard canPicture, !stopping else { return nil }
        let now = lock.withLock { () -> (f: (filter: SCContentFilter, area: CGRect, width: Int, height: Int), target: ScreenTarget, browser: Bool)? in
            guard let filmed, target != .away, !switchPending else { return nil }
            return (filmed, target, follow?.browser == true && target == .call)
        }
        guard let now else { return nil }
        let c = SCStreamConfiguration()
        c.width = now.f.width; c.height = now.f.height
        c.showsCursor = false
        c.scalesToFit = true
        c.preservesAspectRatio = true
        if !now.f.area.isNull, now.f.area.width > 0 { c.sourceRect = now.f.area }
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: now.f.filter, configuration: c) else { return nil }
        // Another tab may have come in front meanwhile.
        return lock.withLock { target == now.target && !switchPending } ? (image, now.browser) : nil
    }

    var audioStats: (mic: Int, system: Int) { audioQ.sync { (mic.buffers, system.buffers) } }

    /// Why the recording can't go on: the sound stream stopped by itself, or a track could not
    /// be written (e.g. the disk is full). nil while all is well.
    var failure: String? {
        if let e = lock.withLock({ streamError }) { return e.localizedDescription }
        return audioQ.sync { mic.failure ?? system.failure }
    }

    /// The owner stopped the capture from macOS's own screen-recording control (the menu bar's
    /// recording indicator): a stop by hand, not a failure.
    var stoppedByOwner: Bool {
        lock.withLock { streamError }.map(Self.isUserStop) ?? false
    }
    static func isUserStop(_ e: Error) -> Bool {
        let ns = e as NSError
        return ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.userStopped.rawValue
    }


    // MARK: SCStreamOutput
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio: system.append(sb); liveSystem.add(sb)
        case .microphone: mic.append(sb); liveMic.add(sb)
        case .screen:
            let pts = sb.presentationTimeStamp
            if holdFrames {
                if blackPending { writeBlack(at: pts) }
                else if VideoWriter.isComplete(sb), let px = sb.imageBuffer { heldFrame = (px, pts) }
            } else if CMTimeCompare(pts, framesFrom) >= 0 { video.append(sb) }
        @unknown default: break
        }
    }

    // MARK: SCStreamDelegate
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Not the main (sound) stream: the meeting window went away (closed, tab dragged out),
        // or it was already let go. Keep recording the sound.
        let isVideo = lock.withLock { () -> Bool in
            if stream === videoStream { videoStream = nil; return true }
            return stream !== self.stream   // a stream that failed to start, or was already let go
        }
        if isVideo {
            guard !stopping else { Log.call(self.dir, "window video stopped (\(error))"); return }   // the recording is ending anyway
            // Not started again: the rest of the video is black (the sound goes on).
            Log.call(self.dir, "window video stopped (\(error)): the meeting window is gone. Still recording sound; the video is black from here to the end of the call")
            audioQ.async { [weak self] in self?.blackOut() }
            return
        }
        Log.callError(self.dir, "stream stopped with error: \(error)")
        lock.withLock { streamError = error }
        onStreamError?(error)
    }
}
