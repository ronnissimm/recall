import Testing
import Foundation
import AVFoundation
@testable import CallRecorder

/// The sound held in memory while a call is asked about: kept in order with its gaps, at most the
/// last `maxSeconds`, handed over whole on Record, zeroed on anything else.
@Suite struct HeldAudioTests {
    let rate = HeldAudio.rate

    func tone(_ seconds: Double, _ v: Float = 0.5) -> [Float] { [Float](repeating: v, count: Int(seconds * Double(HeldAudio.rate))) }

    @Test func steadySoundIsKeptInOrderInOneSecondStretches() {
        var h = HeldAudio()
        for i in 0..<25 { h.append(tone(0.1), at: 100 + Double(i) * 0.1) }
        #expect(abs(h.seconds - 2.5) < 0.001)
        #expect(h.start == 100)
        #expect(h.chunks.map(\.samples.count) == [rate, rate, rate / 2])
        #expect(abs(h.chunks[1].start - 101) < 0.001 && abs(h.chunks[2].start - 102) < 0.001)
        #expect(h.chunks[0].samples[0] == Int16(0.5 * 32767))
    }

    @Test func aGapStartsANewStretchAtItsTime() {
        var h = HeldAudio()
        h.append(tone(0.5), at: 10)
        h.append(tone(0.5), at: 13)   // 2.5 s of nothing (the call on hold)
        #expect(h.chunks.map(\.start) == [10, 13])
        // A small jitter or time going backwards carries on where it was.
        h.append(tone(0.1), at: 13.4)
        #expect(h.chunks.count == 2 && abs(h.chunks[1].end - 13.6) < 0.001)
    }

    @Test func onlyTheLastMinutesAreHeld() {
        var h = HeldAudio(maxSeconds: 3)
        for i in 0..<50 { h.append(tone(0.1), at: Double(i) * 0.1) }   // 5 s heard
        // At most a second over until drained (whole stretches go), never the start of the call.
        #expect(h.seconds <= 4 && h.seconds >= 3)
        #expect(h.droppedSeconds >= 1)
        let out = h.drain()
        #expect(out.reduce(0) { $0 + $1.samples.count } == 3 * rate)
        #expect(abs(out[0].start - 2) < 0.001)                         // the last 3 s: from 2 s on
        #expect(abs(h.droppedSeconds - 2) < 0.001)
        #expect(h.chunks.isEmpty && h.seconds == 0)                     // nothing held after
    }

    @Test func fiveMinutesIsTheDefaultCap() {
        #expect(HeldAudio().maxSamples == 5 * 60 * rate)
    }

    @Test func discardLetsEverythingGo() {
        var h = HeldAudio()
        h.append(tone(1.5), at: 0)
        #expect(abs(h.discard() - 1.5) < 0.001)
        #expect(h.chunks.isEmpty && h.seconds == 0 && h.start == nil)
        #expect(h.drain().isEmpty)
    }

    // Sound of the call before the one it is held for goes, to the sample.
    @Test func soundFromBeforeATimeIsThrownAway() {
        var h = HeldAudio()
        h.append(tone(3), at: 10)
        h.append(tone(1), at: 20)
        h.discard(before: 11.5)
        #expect(h.start == 11.5 && h.count == Int(2.5 * Double(HeldAudio.rate)))
        h.discard(before: 5)
        #expect(h.start == 11.5)
        h.discard(before: 15)
        #expect(h.start == 20 && h.seconds == 1)
        h.discard(before: 30)
        #expect(h.start == nil && h.count == 0)
    }

    @Test func heldSoundIsCutWhereTheRecordingsOwnStarts() {
        var h = HeldAudio()
        h.append(tone(2.5), at: 10)   // 10.0 ... 12.5, in stretches 10-11, 11-12, 12-12.5
        let all = h.drain()
        #expect(HeldAudio.cut(all, before: nil) == all)
        let cut = HeldAudio.cut(all, before: 11.5)
        #expect(cut.count == 2 && cut[1].samples.count == rate / 2 && abs(cut[1].end - 11.5) < 0.001)
        #expect(HeldAudio.cut(all, before: 9).isEmpty)
        #expect(HeldAudio.cut(all, before: 20) == all)
    }

    /// On Record the held sound goes at the front of the track, up to where the recording's own
    /// sound starts (which waited meanwhile), then that sound and the rest: nothing twice, no gap.
    @Test func heldSoundIsWrittenBeforeTheRecording() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        var h = HeldAudio()
        h.append(tone(3), at: 50)                       // held: 50 ... 53
        let w = TrackWriter(url: url)
        w.park()
        // The recording's stream started at 52 (before the held one stopped): those buffers wait.
        let t = TrackWriterTests()
        for i in 0..<10 { w.append(t.tone(seconds: 0.1, rate: 48_000, channels: 1, at: 52 + Double(i) * 0.1)) }
        w.unpark(held: h.drain())
        for i in 10..<20 { w.append(t.tone(seconds: 0.1, rate: 48_000, channels: 1, at: 52 + Double(i) * 0.1)) }
        await w.finish()
        #expect(w.failure == nil)
        #expect(abs(CMTimeGetSeconds(w.firstPTS ?? .invalid) - 50) < 0.01)
        let f = try AVAudioFile(forReading: url)
        #expect(abs(Double(f.length) / f.processingFormat.sampleRate - 4) < 0.2)   // 50 ... 54, the overlap once
    }
}
