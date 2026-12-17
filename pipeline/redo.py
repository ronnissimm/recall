#!/usr/bin/env python3
"""Redo a call's notes with another AI (Home → Recent calls → a call's … menu → Redo with another AI…).

  redo.py choices                       JSON: which AIs this Mac can use {"claude", "openai", "local"}
                                        (true/false) and "current", the one the owner's calls use now
  redo.py check <call dir>              exit 0 when the call can be redone; else 1, and why on stdout
  redo.py run <call dir> <ai> [model]   ai: claude | openai | local; model: blank for that AI's default.
                                        The transcript to use comes on stdin (the owner may have cut
                                        lines out); nothing on stdin: the call's whole transcript.
                                        Runs only the analysis session (the summary, coaching, action
                                        items and follow-up draft: prompt.md's analysis part), with the
                                        same limits as process.sh gives it, on a copy of the call's
                                        files in Support/redo/<call folder name>/: never in the call
                                        folder, never with Notion, calendar, web or any other tool.
                                        Prints that copy's folder; its analysis/ holds the new notes.
                                        Exit 0 done, 1 refused, 2 the session failed (its last words
                                        on stdout), 15 the call is being filed right now
  redo.py keep <call dir>               the new notes become the call's, and the call is filed again
                                        from the start with them (exit 30: the app queues it): its
                                        analysis/ is replaced, its Notion page from before goes to the
                                        Notion trash when it is filed again (.superseded-page, as for a
                                        rejoined call: merge_parts.py retire), and the folder is reset
                                        as for a change of type that files again (refile.py); its type
                                        and Team/Private answer stay. Exit 1 refused, 15 busy
  redo.py discard <call dir>            the copy goes

Only calls filed or kept on this Mac, with a transcript, that aren't personal and have no personal
remarks flagged or a sharing answer about them (the transcript still holds those remarks, and this
sends it to an AI the owner may not use for their calls). The owner sees and may cut the transcript
before anything is sent (the app), and the copy never holds what they cut: not the word-level
transcript.json, nor the live Explain excerpts.
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import cfg  # noqa: E402
import util  # noqa: E402

AIS = ("claude", "openai", "local")
LIMIT = 2700           # seconds, as process.sh gives a session
EXIT_REFUSED, EXIT_FAILED, EXIT_BUSY, EXIT_FILE_AGAIN = 1, 2, 15, 30
NOTES = ("summary.md", "notes.json", "feedback.md", "moments.json", "followup.json", "speakers.json")
# Copied for the session: what process.sh's analysis session reads (session_settings.RECORDER_FILES).
COPIED = ("audio_analysis.md", "meta.json", "earlier.md", "linkedin-matches.json")
WHOLE_ONLY = ("transcript.json", "explains.md")   # hold every line: only when nothing was cut


def root():
    return os.path.join(cfg.SUPPORT, "redo")


def work(d):
    return os.path.join(root(), os.path.basename(os.path.normpath(d)))


def _read(path, limit=None):
    try:
        if os.path.islink(path):
            return None
        with open(path, encoding="utf-8") as f:
            return f.read(limit) if limit else f.read()
    except (OSError, UnicodeDecodeError):
        return None


def _json(path, default):
    t = _read(path)
    try:
        return json.loads(t) if t is not None else default
    except ValueError:
        return default


def choices(c):
    import ai
    import codex_shim
    have = ai.installed(c)
    local = bool(codex_shim.cfg_text(c, "localModel")) and have["openai"]
    current = ai.provider(c)
    if current == "openai" and codex_shim.local_requested(c):
        current = "local"
    return {"claude": have["claude"], "openai": have["openai"], "local": local, "current": current}


def why_not(d):
    """Why this call can't be redone, or "" when it can."""
    if not os.path.isdir(d) or os.path.islink(d):
        return "no such call"
    if not (os.path.isfile(os.path.join(d, "transcript.md")) or os.path.isfile(os.path.join(d, util.LABELS_MD))):
        return "this call has no transcript"
    res = _json(os.path.join(d, "result.json"), None)
    if not isinstance(res, dict) or not os.path.exists(os.path.join(d, ".filed")):
        return "only a call that has been filed (or kept on this Mac) can be redone"
    kind = str(res.get("call_type") or "").strip().casefold()
    override = (_read(os.path.join(d, ".call-type"), 100) or "").strip().casefold()
    if "personal" in (kind, override) or "empty" in (kind, override) or res.get("personal") is True:
        return "personal and empty calls aren't redone"
    for name in ("personal.json", util.PERSONAL_REMARKS):
        p = os.path.join(d, name)
        if os.path.exists(p):
            v = _json(p, None)
            if v != []:
                return "this call has personal remarks flagged, and its transcript still holds them"
    if os.path.exists(os.path.join(d, util.PERSONAL_DECISION)):
        return "you made a sharing choice about personal remarks in this call"
    return ""


def config_for(c, which, model):
    """The settings the session runs with: the owner's, with this AI and model."""
    import codex_shim
    o = dict(c)
    o.pop("localTaskModels", None)
    o.pop("localCloudTasks", None)
    o["webLookup"] = False   # no web searches from a redo: only the transcript is sent
    if which == "claude":
        o["aiProvider"] = "claude"
    elif which == "openai":
        o["aiProvider"] = "openai"
        o.pop("localModel", None)
        if model:
            o["openaiModel"] = model
    else:
        o["aiProvider"] = "openai"
        if model:
            o["localModel"] = model
        if not codex_shim.cfg_text(o, "localModel"):
            raise ValueError("no local model is set up")
    return o


def valid_model(m):
    import re
    return m == "" or bool(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/@-]{0,99}", m))


def copy_inputs(d, w, text):
    """The call's files the analysis session reads, into the copy w. text: the transcript to use
    ("" for the call's own, with its voice labels, as the first filing had it)."""
    if os.path.isdir(w) and not os.path.islink(w):
        shutil.rmtree(w)
    elif os.path.lexists(w):
        os.remove(w)
    os.makedirs(w, mode=0o700)
    cut = bool(text.strip())
    if not cut:
        text = _read(os.path.join(d, util.LABELS_MD)) or _read(os.path.join(d, "transcript.md")) or ""
    util.atomic_write_bytes(os.path.join(w, "transcript.md"), text.encode("utf-8"), mode=0o600)
    for name in COPIED + (() if cut else WHOLE_ONLY):
        src = os.path.join(d, name)
        if os.path.isfile(src) and not os.path.islink(src):
            shutil.copyfile(src, os.path.join(w, name))
    frames = os.path.join(d, "frames")
    if os.path.isdir(frames) and not os.path.islink(frames):
        os.makedirs(os.path.join(w, "frames"), mode=0o700)
        for e in os.scandir(frames):
            if e.is_file(follow_symlinks=False):
                shutil.copyfile(e.path, os.path.join(w, "frames", e.name))
    os.makedirs(os.path.join(w, "analysis"), mode=0o700)


def run(c, d, which, model, text):
    if which not in AIS:
        print(f"refused: choose one of {', '.join(AIS)}")
        return EXIT_REFUSED
    if not valid_model(model):
        print("refused: that isn't a model name")
        return EXIT_REFUSED
    why = why_not(d)
    if why:
        print("refused: " + why)
        return EXIT_REFUSED
    if os.path.exists(os.path.join(d, ".lock")):
        print("this call is being filed right now; try again when it is done")
        return EXIT_BUSY
    import ai
    import session_settings as ss
    try:
        o = config_for(c, which, model)
    except ValueError as e:
        print(f"refused: {e}")
        return EXIT_REFUSED
    os.makedirs(root(), mode=0o700, exist_ok=True)
    os.chmod(root(), 0o700)
    w = work(d)
    copy_inputs(d, w, text)
    sid = str(uuid.uuid4())
    conf = os.path.join(root(), f".{sid}.config.json")
    settings = os.path.join(root(), f".{sid}.settings.json")
    try:
        util.atomic_write_bytes(conf, json.dumps(o).encode(), mode=0o600)
        py = sys.executable
        util.atomic_write_bytes(settings, json.dumps(ss.analysis_settings(w, py, os.path.join(HERE, "session_wait.py"))).encode(), mode=0o600)
        env = {k: v for k, v in os.environ.items() if k not in ("CALLREC_CONNECTIONS", "CALLREC_SEARCH_TOPICS", "ANTHROPIC_MODEL")}
        env.update(CALLREC_CONFIG=conf, CALLREC_ROLE="analysis", ENABLE_CLAUDEAI_MCP_SERVERS="false",
                   CALLREC_CALL_DIR=w, CALLREC_ANALYSIS_STATE=os.path.join(root(), f".{sid}.state"))
        if which == "claude" and model:
            env["ANTHROPIC_MODEL"] = model
        prompt = subprocess.run([py, os.path.join(HERE, "build_prompt.py"), os.path.join(HERE, "prompt.md"), w, "analysis"],
                                capture_output=True, text=True, env=env, timeout=120).stdout
        if not prompt.strip():
            print("failed: could not build the instructions for this call")
            return EXIT_FAILED
        claude = ai.path(o)
        if not claude or not os.access(claude, os.X_OK):
            print(f"failed: {ai.cli(o)} not found on this Mac")
            return EXIT_FAILED
        cmd = [claude, "--session-id", sid, "-p", prompt, "--output-format", "json",
               "--settings", settings, "--setting-sources", "project",
               "--tools", ss.analysis_tools(False), "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
               "--max-turns", "120"]
        util.atomic_write_bytes(os.path.join(root(), f".{sid}.state"), b"running\n", mode=0o600)
        with open(os.path.join(w, "output.json"), "wb") as out:
            p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.DEVNULL,
                                 cwd=w, env=ai.env(claude, **{k: env[k] for k in env if k.startswith(("CALLREC_", "ENABLE_", "ANTHROPIC_MODEL"))}),
                                 start_new_session=True)
            stop = lambda *_: _stop(p)   # noqa: E731  (the app's Cancel, or the app quitting)
            signal.signal(signal.SIGTERM, stop)
            try:
                rc = p.wait(LIMIT)
            except subprocess.TimeoutExpired:
                _stop(p)
                print("failed: the AI took too long (45 minutes)")
                return EXIT_FAILED
        a = os.path.join(w, "analysis")
        if rc == 0 and os.path.isfile(os.path.join(a, "done.json")) and os.path.isfile(os.path.join(a, "summary.md")):
            for e in os.scandir(a):   # only plain files of its own: never a link into the call folder
                if e.is_symlink():
                    os.remove(e.path)
            print(w)
            return 0
        out = _json(os.path.join(w, "output.json"), {})
        said = out.get("result") if isinstance(out, dict) and isinstance(out.get("result"), str) else ""
        print("failed: " + (" ".join(said.split())[:300] or f"the AI stopped before finishing (exit {rc})"))
        return EXIT_FAILED
    finally:
        for f in (conf, settings, os.path.join(root(), f".{sid}.state")):
            try:
                os.remove(f)
            except OSError:
                pass


def _stop(p):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(p.pid, sig)
            p.wait(10)
            break
        except (ProcessLookupError, PermissionError):
            break
        except subprocess.TimeoutExpired:
            continue
    raise SystemExit(EXIT_FAILED)


def keep(c, d, which=""):
    import refile
    w = work(d)
    a = os.path.join(w, "analysis")
    if not (os.path.isfile(os.path.join(a, "done.json")) and os.path.isfile(os.path.join(a, "summary.md"))):
        print("refused: there are no new notes for this call to keep")
        return EXIT_REFUSED
    held = refile.lock(d)
    if not held:
        print("this call is being filed right now; try again when it is done")
        return EXIT_BUSY
    try:
        why = why_not(d)
        if why:
            print("refused: " + why)
            return EXIT_REFUSED
        pid = refile.page_id(d)
        dest = os.path.join(d, "analysis")
        if os.path.isdir(dest) and not os.path.islink(dest):
            shutil.rmtree(dest)
        elif os.path.lexists(dest):
            os.remove(dest)
        os.makedirs(dest, mode=0o700)
        for e in os.scandir(a):
            if e.is_file(follow_symlinks=False):
                shutil.copyfile(e.path, os.path.join(dest, e.name))
        for name in NOTES:
            p = os.path.join(d, name)
            if os.path.lexists(p) and not os.path.isdir(p):
                os.remove(p)
        if pid:
            import merge_parts
            util.atomic_write_bytes(os.path.join(d, merge_parts.SUPERSEDED), (pid + "\n").encode(), mode=0o600)
        refile.reset_to_file_again(d)
        refile.log(d, "notes redone" + (f" with {which}" if which else "") + ": filing it again from the start"
                   + ("; its Notion page from before goes to the Notion trash" if pid else ""))
        shutil.rmtree(w, ignore_errors=True)
        print("filing it again with the new notes")
        return EXIT_FILE_AGAIN
    finally:
        refile.unlock(held)


def discard(d):
    shutil.rmtree(work(d), ignore_errors=True)
    return 0


def main(argv):
    c = cfg.load()
    if argv == ["choices"]:
        print(json.dumps(choices(c)))
        return 0
    if len(argv) == 2 and argv[0] == "check":
        why = why_not(argv[1])
        print(why or "ok")
        return EXIT_REFUSED if why else 0
    if len(argv) in (3, 4) and argv[0] == "run":
        text = "" if sys.stdin is None or sys.stdin.isatty() else sys.stdin.read()
        return run(c, os.path.abspath(argv[1]), argv[2], argv[3].strip() if len(argv) == 4 else "", text)
    if len(argv) in (2, 3) and argv[0] == "keep":
        return keep(c, os.path.abspath(argv[1]), argv[2] if len(argv) == 3 else "")
    if len(argv) == 2 and argv[0] == "discard":
        return discard(os.path.abspath(argv[1]))
    print(__doc__, file=sys.stderr)
    return EXIT_REFUSED


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
