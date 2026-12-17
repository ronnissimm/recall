import Foundation
import Testing
@testable import CallRecorder

@Suite struct LiveFeedTests {
    @Test func cursorSurvivesWrapAndOverrun() {
        let ring = AudioRing(seconds: 1)
        ring.appendMono(Array(repeating: 0, count: 15999))
        let cursor = ring.sampleCount
        ring.appendMono([1, -1, 0.5])
        let chunk = ring.snapshot(since: cursor)
        #expect(chunk.start == 15999)
        #expect(chunk.samples == [32767, -32767, 16383])
        #expect(ring.snapshot(since: 0).start == 2)
        #expect(ring.snapshot(since: 16002).samples.isEmpty)
        #expect(ring.last(1).count == 16000)
        let slow = AudioRing(seconds: 16)
        slow.appendMono(Array(repeating: 0, count: 240001))
        #expect(slow.snapshot(since: 0).start == 224001)
        #expect(slow.snapshot(since: 1).start == 1)
        #expect(slow.snapshot(since: 1).samples.count == 16000)
    }

    @Test func frameUsesLittleEndian() {
        let frame = LiveFeed.frame(track: 1, start: 0x0102030405060708, samples: [-2, 256])
        #expect(Array(frame) == [1, 8, 7, 6, 5, 4, 3, 2, 1, 2, 0, 0, 0, 254, 255, 0, 1])
    }

    private static func process(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-u", "-c", script]
        return process
    }

    @Test @MainActor func streamsOnlyNewSamplesAndDrainsLinesBeforeExit() async throws {
        let feed = LiveFeed { _ in
            Self.process(#"""
            import os, struct, sys
            def read():
                track, start, n = struct.unpack('<BQI', sys.stdin.buffer.read(13))
                return track, start, struct.unpack('<' + str(n) + 'h', sys.stdin.buffer.read(n * 2))
            assert os.environ['HF_HUB_OFFLINE'] == '1'
            assert read() == (0, 2, ())
            assert read() == (1, 1, ())
            assert read() == (0, 2, (32767, -32767))
            assert read() == (1, 1, (16383,))
            print('{"ok":true}')
            print('{"end":true}')
            """#)
        }
        defer { feed.stop() }
        let mic = AudioRing(seconds: 1), system = AudioRing(seconds: 1)
        mic.appendMono([0, 0])
        system.appendMono([0])
        var events: [String] = []
        feed.start(mic: mic, system: system, arguments: [], onLine: {
            #expect(Thread.isMainThread)
            events.append(String(decoding: $0, as: UTF8.self))
        }, onExit: {
            #expect(Thread.isMainThread)
            events.append("exit")
        })
        mic.appendMono([1, -1])
        system.appendMono([0.5])
        let deadline = ContinuousClock.now + .seconds(10)
        while events.last != "exit", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(events == [#"{"ok":true}"#, #"{"end":true}"#, "exit"])
    }

    @Test @MainActor func closedInputDoesNotSignalRecorder() async throws {
        let process = Self.process("import os, time; os.close(0); print('1'); time.sleep(30)")
        let feed = LiveFeed { _ in process }
        defer { feed.stop() }
        let mic = AudioRing(seconds: 1)
        var exited = false
        feed.start(mic: mic, system: AudioRing(seconds: 1), arguments: [], onLine: { _ in
            mic.appendMono([1])
        }, onExit: { exited = true })
        let deadline = ContinuousClock.now + .seconds(10)
        while !exited, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(exited)
        #expect(mic.sampleCount == 1)
    }

    @Test @MainActor func stopSuppressesBufferedLinesAndExit() async throws {
        let process = Self.process("import time; print('1'); print('2'); time.sleep(30)")
        let feed = LiveFeed { _ in process }
        defer { feed.stop() }
        var events: [String] = []
        feed.start(mic: AudioRing(seconds: 1), system: AudioRing(seconds: 1), arguments: [], onLine: {
            events.append(String(decoding: $0, as: UTF8.self))
            feed.stop()
        }, onExit: { events.append("exit") })
        let deadline = ContinuousClock.now + .seconds(10)
        while (events.isEmpty || process.isRunning), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(events == ["1"])
        #expect(!process.isRunning)
    }
}
