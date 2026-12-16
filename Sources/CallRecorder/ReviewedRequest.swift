import Foundation

/// A single reviewed prompt. No pipeline config, call directory or conversation history.
struct ReviewedRequest: Sendable {
    let model: String
    let text: String
    enum Failure: Error { case unavailable, invalid, noReply }

    static func validModel(_ id: String) -> Bool {
        id.isEmpty || id.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._-]*/#) != nil
    }

    static func usesDefaultHome(_ configured: String?) -> Bool {
        guard let configured else { return true }
        return configured == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
    }

    static let disabled = [
        "shell_tool", "unified_exec", "shell_snapshot", "hooks", "apps", "plugins", "remote_plugin",
        "browser_use", "browser_use_external", "in_app_browser", "computer_use", "image_generation",
        "multi_agent", "goals", "view_image", "memories", "sleep_tool", "tool_suggest", "code_mode_host",
        "workspace_dependencies", "skill_mcp_dependency_install", "mcp_connection_sharing",
        "daemon_auto_start", "unbounded_connection_retries"
    ]

    var arguments: [String] {
        ["exec"] + (model.isEmpty ? [] : ["--model", model]) + ["--ephemeral", "--ignore-user-config", "--ignore-rules",
         "--skip-git-repo-check", "--sandbox", "read-only", "--color", "never",
         "-c", "web_search=\"disabled\"", "-c", "forced_login_method=\"chatgpt\"",
         "-c", "project_doc_max_bytes=0", "-c", "analytics.enabled=false"] +
            Self.disabled.flatMap { ["--disable", $0] } + ["-"]
    }

    // The CLI can read its sign-in and the system runtime. Keep project files,
    // global instructions and local services outside the session.
    static let policy = """
    (version 1)
    (allow default)
    (deny file-write* (subpath "/"))
    (deny file-read-data (subpath "/Users") (subpath "/Volumes") (subpath "/System/Volumes/Data/Users")
        (subpath "/private/tmp") (subpath "/private/var/folders") (subpath "/private/var/root")
        (subpath "/opt") (subpath "/usr/local") (subpath "/Library/Application Support"))
    (allow file-read-data (literal (param "AUTH")) (literal (param "CLI")))
    (allow file-read-data file-write* (subpath (param "WORK")) (literal "/dev/null"))
    (deny process-exec)
    (allow process-exec (literal (param "CLI")))
    (deny network-outbound (remote unix-socket) (remote ip "localhost:*"))
    (allow network-outbound (remote unix-socket (path "/private/var/run/mDNSResponder")))
    """

    func send() async throws -> String {
        guard Self.usesDefaultHome(ProcessInfo.processInfo.environment["CODEX_HOME"]),
              Self.validModel(model), AI.isOpenAI, let path = AI.codexPath(),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.contains("\0") else { throw Failure.invalid }
        let cli = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let fm = FileManager.default
        let auth = fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
        guard (try auth.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).isRegularFile == true,
              auth.resolvingSymlinksInPath() == auth else { throw Failure.unavailable }
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--strict", "-R", "=anchor apple generic and identifier \"codex\" and certificate leaf[subject.OU] = \"2DC432GLL2\"", cli]
        verify.standardError = FileHandle.nullDevice
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else { throw Failure.unavailable }

        let work = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let home = work.appendingPathComponent("codex")
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: home.appendingPathComponent("auth.json"), withDestinationURL: auth)

        func run(_ args: [String], input: Data) throws -> String {
            try Task.checkCancellation()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = ["-D", "CLI=" + cli, "-D", "AUTH=" + auth.path, "-D", "WORK=" + work.path,
                                 "-p", Self.policy, cli] + args
            process.environment = ["HOME": work.path, "CODEX_HOME": home.path, "TMPDIR": work.path,
                                   "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "RUST_LOG": "off"]
            process.currentDirectoryURL = work
            let stdin = Pipe(), output = Pipe()
            process.standardInput = stdin
            process.standardOutput = output
            process.standardError = args.first == "login" ? output : FileHandle.nullDevice
            try process.run()
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure.noReply }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let status = try run(["login", "status"], input: Data())
        guard status.split(separator: "\n").last == "Logged in using ChatGPT" else { throw Failure.unavailable }
        let reply = try run(arguments, input: Data(text.utf8))
        guard !reply.isEmpty else { throw Failure.noReply }
        return reply
    }
}
