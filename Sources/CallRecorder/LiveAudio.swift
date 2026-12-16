import AVFoundation
import CoreMedia

/// The last 16 minutes of one audio track, kept in memory as 16 kHz mono while a call records,
/// so "Explain" and "Summarize" can hand the last stretch to Whisper without touching the files
/// being written. Kept as 16-bit samples: about 31 MB a track.
final class AudioRing {
    static let rate = 16_000.0
    /// The longest stretch Explain or Summarize can ask for.
    static let seconds = 16 * 60
    private var buf: [Int16]
    private var write = 0
    private var total: UInt64 = 0
    private var phase = 0.0          // fractional read position carried between buffers
    private let lock = NSLock()

    init(seconds: Int = AudioRing.seconds) { buf = [Int16](repeating: 0, count: seconds * Int(Self.rate)) }

    /// Called on the capture queue for every audio buffer.
    func add(_ sb: CMSampleBuffer) {
        guard sb.isValid, sb.numSamples > 0, let fd = sb.formatDescription, let asbd = fd.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate >= 8_000, let fmt = pcmFormat(asbd) else { return }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(sb.numSamples)) else { return }
        pcm.frameLength = AVAudioFrameCount(sb.numSamples)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(sb.numSamples),
                                                           into: pcm.mutableAudioBufferList) == noErr else { return }
        let n = Int(pcm.frameLength), ch = Int(fmt.channelCount)
        guard n > 0, ch > 0 else { return }
        // Mono: average the channels (interleaved or not).
        var mono = [Float](repeating: 0, count: n)
        if let f = pcm.floatChannelData {
            if fmt.isInterleaved {
                for i in 0..<n { var s: Float = 0; for c in 0..<ch { s += f[0][i * ch + c] }; mono[i] = s / Float(ch) }
            } else {
                for c in 0..<ch { for i in 0..<n { mono[i] += f[c][i] } }
                if ch > 1 { for i in 0..<n { mono[i] /= Float(ch) } }
            }
        } else if let s16 = pcm.int16ChannelData {
            if fmt.isInterleaved {
                for i in 0..<n { var s: Float = 0; for c in 0..<ch { s += Float(s16[0][i * ch + c]) }; mono[i] = s / Float(ch) / 32768 }
            } else {
                for c in 0..<ch { for i in 0..<n { mono[i] += Float(s16[c][i]) / 32768 } }
                if ch > 1 { for i in 0..<n { mono[i] /= Float(ch) } }
            }
        } else { return }
        // Resample to 16 kHz (linear interpolation; plenty for speech recognition).
        let step = fmt.sampleRate / Self.rate
        var out: [Float] = []
        out.reserveCapacity(Int(Double(n) / step) + 2)
        var pos = phase
        while pos < Double(n) {
            let i = Int(pos), frac = Float(pos - Double(i))
            let a = mono[i]
            let b = i + 1 < n ? mono[i + 1] : a
            out.append(a + (b - a) * frac)
            pos += step
        }
        phase = pos - Double(n)
        appendMono(out)
    }

    func appendMono(_ out: [Float]) {
        lock.lock()
        for v in out { buf[write] = Int16(max(-1, min(1, v)) * 32767); write = (write + 1) % buf.count }
        total += UInt64(out.count)
        lock.unlock()
    }

    var sampleCount: UInt64 { lock.withLock { total } }

    /// Copy at most a second. If a reader falls behind by more than one utterance,
    /// the absolute start tells it to discard any incomplete speech before the gap.
    func snapshot(since cursor: UInt64) -> (start: UInt64, samples: [Int16]) {
        lock.lock(); defer { lock.unlock() }
        guard cursor < total, !buf.isEmpty else { return (total, []) }
        let second = Int(Self.rate)
        let available = total - cursor
        let lag = available > UInt64(min(15 * second, buf.count)) ? second : Int(available)
        let n = min(lag, second)
        let offset = (write - lag + buf.count) % buf.count
        let split = min(n, buf.count - offset)
        var samples = Array(buf[offset..<(offset + split)])
        if split < n { samples.append(contentsOf: buf.prefix(n - split)) }
        return (total - UInt64(lag), samples)
    }

    /// The most recent `seconds` of audio (less if the call is younger than that).
    func last(_ seconds: Double) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let n = min(Int(total), buf.count, Int(seconds * Self.rate))
        var out = [Float](repeating: 0, count: n)
        var r = (write - n + buf.count) % buf.count
        for i in 0..<n { out[i] = Float(buf[r]) / 32767; r = (r + 1) % buf.count }
        return out
    }

    /// 16-bit mono WAV, what the Whisper helper reads.
    static func writeWAV(_ samples: [Float], to url: URL) throws {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(samples.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate) * 2); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        var pcm = [Int16](repeating: 0, count: samples.count)
        for (i, s) in samples.enumerated() { pcm[i] = Int16(max(-1, min(1, s)) * 32767) }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        try d.write(to: url)
    }
}
