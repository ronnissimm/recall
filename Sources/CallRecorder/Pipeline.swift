import Foundation

/// Where the pipeline is: its Python and its scripts. The installed copy (install.sh puts it in
/// ~/Library/Application Support/CallRecorder), else the checked-out one when the app runs from
/// the source tree (swift run).
enum Pipeline {
    /// The pipeline's own Python (the venv install.sh makes, with Whisper in it).
    static var python: String { Config.supportDir.appendingPathComponent("venv/bin/python").path }

    /// A script of the pipeline ("process.sh", "refile.py"…): the installed one, else the one in
    /// the source tree this app was built from.
    static func script(_ name: String) -> String {
        let installed = Config.supportDir.appendingPathComponent("pipeline/\(name)")
        if Bundle.main.bundleURL.pathExtension == "app" { return installed.path }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../pipeline/\(name)").standardized.path
    }

    /// The app's environment with a PATH that finds Claude Code, Homebrew and the rest: an app
    /// started by launchd has only the system's.
    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["HOME"] = home
        return env
    }

    /// The program that runs a script: bash for a .sh script, else the pipeline's Python.
    static func interpreter(for script: String) -> String {
        script.hasSuffix(".sh") ? "/bin/bash" : python
    }

    /// A pipeline script ready to start, the same way every time: its interpreter, the same
    /// environment (environment()), and its input from /dev/null unless `stdin` is given (a script
    /// never waits on the app's own input). Its output goes where the caller sets it (as with any
    /// Process: the app's own, until set). `path`: a script elsewhere than script(_:) finds it.
    static func process(_ name: String, _ args: [String] = [], stdin: FileHandle? = nil, path: String? = nil) -> Process {
        let file = path ?? script(name)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: interpreter(for: file))
        p.arguments = [file] + args
        p.environment = environment()
        if ["process.sh", "explain.py"].contains(name), ExternalAccess.localModelConfigured() {
            p.environment?["CALLREC_LOCAL_JOB"] = "1"
            p.environment?["CALLREC_CONFIG"] = Config.fileURL.path
        }
        p.standardInput = stdin ?? FileHandle.nullDevice
        return p
    }

    /// How a run of a script ended, and what it wrote.
    struct Result {
        /// The exit code; nil when it was stopped by a signal (also when it took too long).
        var status: Int32?
        /// Stopped because it ran past its time limit.
        var timedOut = false
        var out = Data()
        /// What it wrote on stderr (empty when `mergeErrors`: then that is in `out`).
        var err = Data()
        var ok: Bool { status == 0 }
        /// How it ended, as one of the pipeline's exit codes (nil: a signal, or another code).
        var exit: PipelineExit? { status.flatMap(PipelineExit.init(rawValue:)) }
        var text: String { String(decoding: out, as: UTF8.self) }
        var errText: String { String(decoding: err, as: UTF8.self) }
        /// The last line of what it wrote, at most `max` characters ("" when it wrote nothing).
        func lastLine(_ max: Int = 200) -> String {
            text.split(separator: "\n").last.map { String($0.prefix(max)) } ?? ""
        }
    }

    /// Runs a pipeline script (see process(_:)) to its end. Blocking: never on the main thread.
    /// stdout and stderr are read at the same time, so a script that writes a lot to one of them
    /// never blocks on a full pipe. `timeout`: stopped (SIGTERM) after that many seconds. `started`:
    /// the running process, for a caller that may stop it. `mergeErrors`: stderr goes into `out`,
    /// in the order written. nil when it couldn't be started.
    static func run(script name: String, args: [String] = [], timeout: TimeInterval? = nil, stdin: FileHandle? = nil,
                    mergeErrors: Bool = false, path: String? = nil, started: ((Process) -> Void)? = nil) -> Result? {
        let p = process(name, args, stdin: stdin, path: path)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = mergeErrors ? out : err
        // Not started: asking a process that never ran how it ended raises an exception.
        do { try p.run() } catch {
            Log.error("could not start \(name): \(error)")
            return nil
        }
        started?(p)
        let shared = Shared()
        if let timeout {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if p.isRunning { shared.timedOut = true; p.terminate() }
            }
        }
        let reading = DispatchGroup()
        if !mergeErrors {
            reading.enter()
            DispatchQueue.global(qos: .utility).async {
                shared.err = err.fileHandleForReading.readDataToEndOfFile()
                reading.leave()
            }
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        reading.wait()
        p.waitUntilExit()
        return Result(status: p.terminationReason == .exit ? p.terminationStatus : nil,
                      timedOut: shared.timedOut, out: outData, err: shared.err)
    }

    /// What the reader and the timer hand back from their own threads (under a lock).
    private final class Shared: @unchecked Sendable {
        private let lock = NSLock()
        private var _timedOut = false
        private var _err = Data()
        var timedOut: Bool {
            get { lock.withLock { _timedOut } }
            set { lock.withLock { _timedOut = newValue } }
        }
        var err: Data {
            get { lock.withLock { _err } }
            set { lock.withLock { _err = newValue } }
        }
    }
}
