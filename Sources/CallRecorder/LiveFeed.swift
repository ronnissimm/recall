import Darwin
import Foundation

/// Start and stop on the main thread. Each invocation owns its own pipes and cursors.
final class LiveFeed {
    private let makeProcess: ([String]) -> Process
    private var current: Session?

    init(makeProcess: @escaping ([String]) -> Process = { Pipeline.process("live_assist.py", $0) }) {
        self.makeProcess = makeProcess
    }

    func start(mic: AudioRing, system: AudioRing, arguments: [String],
               onLine: @escaping (Data) -> Void, onExit: @escaping () -> Void) {
        stop()
        let session = Session(mic: mic, system: system)
        current = session
        let make = makeProcess
        session.queue.async { [weak self, weak session] in
            guard let session, !session.stopped else { return }
            session.run(make(arguments)) { [weak self, weak session] data in
                DispatchQueue.main.sync {
                    guard let self, let session, self.current === session else { return }
                    if let data { onLine(data) }
                    else { self.current = nil; onExit() }
                }
            }
        }
    }

    func stop() {
        let previous = current
        current = nil
        previous?.stop()
    }

    deinit { current?.stop() }

    static func frame(track: UInt8, start: UInt64, samples: [Int16]) -> Data {
        var bytes = Data([track])
        withUnsafeBytes(of: start.littleEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(samples.count).littleEndian) { bytes.append(contentsOf: $0) }
        // macOS runs on little-endian CPUs.
        samples.withUnsafeBytes { bytes.append(contentsOf: $0) }
        return bytes
    }

    private final class Session {
        let queue = DispatchQueue(label: "CallRecorder.LiveFeed", qos: .userInitiated)
        private let rings: [AudioRing]
        private var cursors: [UInt64]
        private var pending = Data()
        private var line = Data()
        private let input = Pipe(), output = Pipe()
        private var child: Process?
        private var deliver: ((Data?) -> Void)?
        private let lock = NSLock()
        private var cancelled = false
        var stopped: Bool { lock.withLock { cancelled } }

        init(mic: AudioRing, system: AudioRing) {
            rings = [mic, system]
            cursors = [mic.sampleCount, system.sampleCount]
            for i in rings.indices {
                pending.append(LiveFeed.frame(track: UInt8(i), start: cursors[i], samples: []))
            }
        }

        func run(_ process: Process, deliver: @escaping (Data?) -> Void) {
            self.deliver = deliver
            let writer = input.fileHandleForWriting.fileDescriptor
            let reader = output.fileHandleForReading.fileDescriptor
            guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
                  fcntl(writer, F_SETFL, O_NONBLOCK) == 0, fcntl(reader, F_SETFL, O_NONBLOCK) == 0
            else { finish(); return }
            var env = process.environment ?? [:]
            for key in ["HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_DATASETS_OFFLINE",
                        "HF_HUB_DISABLE_TELEMETRY", "PYTHONUNBUFFERED"] { env[key] = "1" }
            process.environment = env
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { finish(); return }
            child = process
            poll()
        }

        private func poll() {
            guard let child, !stopped else { return }
            var buffer = [UInt8](repeating: 0, count: 16384)
            let n = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if n > 0 {
                for byte in buffer.prefix(n) {
                    if byte == 10 {
                        if !line.isEmpty { deliver?(line); line.removeAll(keepingCapacity: true) }
                        guard !stopped else { return }
                    } else {
                        line.append(byte)
                        // Reject an unterminated record larger than a full second of both PCM streams.
                        if line.count > Int(AudioRing.rate) * 4 { finish(); return }
                    }
                }
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                finish()
                return
            }
            if pending.isEmpty {
                for i in rings.indices {
                    let (start, samples) = rings[i].snapshot(since: cursors[i])
                    if samples.isEmpty { continue }
                    pending.append(LiveFeed.frame(track: UInt8(i), start: start, samples: samples))
                    cursors[i] = start + UInt64(samples.count)
                }
            }
            if !pending.isEmpty && child.isRunning {
                let sent = lock.withLock {
                    guard !cancelled else { return 0 }
                    return pending.withUnsafeBytes {
                        Darwin.write(input.fileHandleForWriting.fileDescriptor, $0.baseAddress, $0.count)
                    }
                }
                if sent > 0 { pending.removeFirst(sent) }
                else if sent < 0 && errno != EAGAIN && errno != EINTR {
                    // Drain final status lines even when the helper closes its input first.
                    pending.removeAll()
                    if child.isRunning { child.terminate() }
                }
            }
            let delay: DispatchTimeInterval = pending.isEmpty && n < buffer.count ? .milliseconds(500) : .milliseconds(20)
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.poll() }
        }

        func stop() {
            lock.withLock { cancelled = true }
            queue.async { self.finish() }
        }

        private func finish() {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if let child, child.isRunning { child.terminate() }
            child = nil
            deliver?(nil)
            deliver = nil
        }
    }
}
