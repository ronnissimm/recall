import Foundation

/// How a pipeline run ended: the exit codes of pipeline/process.sh (filing a call) and of
/// `refile.py run` (changing a call's type). The numbers must match the EXIT_* names at the top of
/// pipeline/process.sh and in pipeline/refile.py: test/test_exit_codes.py checks every case here.
enum PipelineExit: Int32 {
    // process.sh
    /// Filed (or nothing left to do).
    case filed = 0
    /// The pipeline's Python isn't installed (install.sh makes it).
    case noVenv = 10
    case transcribeFailed = 11
    /// Claude Code (or Codex) isn't on this Mac.
    case noCLI = 12
    case noFolder = 13
    /// Filing failed. From `refile.py run`: Notion couldn't be changed (nothing was).
    case failed = 14
    /// Another run holds this call folder (a manual --process, or a change of type).
    case busy = 15
    /// The settings or the session's files couldn't be made.
    case brokenSetup = 16
    /// A teammate's Mac is still writing this call's Notion page.
    case waitingOtherMac = 17
    /// The call's type asks where it goes: the owner chooses (ask.json).
    case asking = 19
    /// Other Macs that file into the same database get a few minutes to claim it first (.deferred).
    case deferred = 20
    /// Filed, but a destination (a folder, a webhook) didn't take it: sent again later.
    case deliveryFailed = 21
    /// The call folder isn't there any more (deleted or moved): dropped, never retried.
    case gone = 24
    /// A later part of a call the owner left and rejoined: filed with the first part (its folder is
    /// named in the part's .merged), which is queued again.
    case merged = 25
    /// A later part of this call is still being recorded: it is filed once that part joins it.
    case continued = 26

    // refile.py run
    /// The type changed here, but the Notion page isn't this Mac's to move.
    case notMoved = 22
    /// The type's place is "ask": run again with shared or private.
    case needsChoice = 23
    /// The call is filed again from the start with its new type.
    case fileAgain = 30
    /// Stopped part-way: the page or the folder may be half changed.
    case partway = 31
}

extension PipelineExit {
    /// A run that went wrong (the log says ERROR), not one that waits, asks or hands over on purpose.
    var isFailure: Bool {
        switch self {
        case .noVenv, .transcribeFailed, .noCLI, .noFolder, .failed, .brokenSetup, .deliveryFailed, .partway: return true
        default: return false
        }
    }
}

extension Process {
    /// How it ended, when it exited with one of the pipeline's codes (nil: killed by a signal, or
    /// another code, such as 1 for a change refused before anything was done).
    var pipelineExit: PipelineExit? {
        terminationReason == .exit ? PipelineExit(rawValue: terminationStatus) : nil
    }
}
