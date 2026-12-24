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
transcript.json, nor the live Explain excerpts, nor a line of audio_analysis.md or frames/index.md
that quotes a cut line or is about its time, nor a screen still taken while a cut line was said.
"""
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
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
COPIED = ("meta.json", "earlier.md", "linkedin-matches.json", ".call-type", ".speaker-names.json")
WHOLE_ONLY = ("transcript.json", "explains.md")   # hold every line: only when nothing was cut
SCRUBBED = ("audio_analysis.md",)   # quotes lines: when lines were cut, without the lines about them
CUT = ".cut"   # in the copy: the owner cut lines (the session saw the named transcript, no labels)
# Left from the call's filing, gone before it is filed again with the kept notes (as merge_parts.py does).
STALE = ("keyframes.json", ".followup-opened", ".claude_started", "review.html",
         *[f".deliver-failed-{n}" for n in range(1, 10)])
DROP_ENV = ("CALLREC_CONNECTIONS", "CALLREC_SEARCH_TOPICS", "ANTHROPIC_MODEL")
KEEP_FOR = 24 * 3600   # a copy (or a run's temp files) older than this is swept


def root():
    return os.path.join(cfg.SUPPORT, "redo")


def work(d):
    return os.path.join(root(), os.path.basename(os.path.normpath(d)))


def log(d, msg):
    """A line in the call's pipeline.log."""
    try:
        with open(os.path.join(d, "pipeline.log"), "a") as f:
            f.write(f"=== {time.strftime('%F %T')} redo: {msg}\n")
    except OSError:
        pass


def sweep(now=None):
    """Copies and temp files of runs that ended without a Keep or a Discard (the app quit, the call
    was deleted): gone after a day."""
    r = root()
    if not os.path.isdir(r) or os.path.islink(r):
        return
    now = now or time.time()
    for e in os.scandir(r):
        try:
            if now - e.stat(follow_symlinks=False).st_mtime < KEEP_FOR:
                continue
            if e.is_dir(follow_symlinks=False):
                shutil.rmtree(e.path, ignore_errors=True)
            else:
                os.remove(e.path)
        except OSError:
            pass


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
    if util.deleted_data(d):   # its flagged personal remarks went with the notes: nothing says what to leave out
        return "you deleted its transcript or notes from this Mac"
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
    if res.get("duplicate") is True:
        return "this call was filed as a copy of another call's page: redo that call instead"
    return ""


def filed_type(d, c=None):
    """The type the call was filed as (result.json), when the settings still have it, or ""."""
    import refile
    res = _json(os.path.join(d, "result.json"), None)
    t = str(res.get("call_type") or "").strip() if isinstance(res, dict) else ""
    try:
        return t if t and t.casefold() != "unknown" and "\n" not in t and len(t) <= 100 and refile.known(c if c is not None else cfg.load(), t) else ""
    except Exception:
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


TS = re.compile(r"^\[(\d{1,2}(?::\d\d){1,2})\] ")
ANY_TS = re.compile(r"(?<![\d:])(\d{1,2}(?::\d\d){1,2})(?![\d:])")
STILL = re.compile(r"^(\d{1,2}(?:-\d\d){1,2})\.(?:jpe?g|png)$")


def _secs(t, sep=":"):
    n = 0
    for x in t.split(sep):
        n = n * 60 + int(x)
    return n


def cut_ranges(orig, kept):
    """The times (start, end) in seconds of the transcript lines the owner cut: from a cut line's
    time to the next line's. A line they changed counts as cut."""
    have = {" ".join(line.split()) for line in kept.splitlines()}
    turns = [(_secs(m.group(1)), " ".join(line.split())) for line in orig.splitlines() for m in [TS.match(line)] if m]
    out = []
    for i, (t, line) in enumerate(turns):
        if line not in have:
            end = turns[i + 1][0] if i + 1 < len(turns) else float("inf")
            out.append((t, max(end, t + 1)))
    return out


def _in(t, ranges):
    return any(a <= t < b for a, b in ranges)


def scrub(text, ranges):
    """text for a run on a cut transcript: without its lines about the time of a cut line, and with
    nothing quoted (a quote can be from a cut line while the line is timed after it, as "replied
    after 2 s to: ..." is): a line is cut off at its first double quote."""
    out = []
    open_quote = False   # a quote that runs on to the next line: that line goes too
    for line in text.splitlines(keepends=True):
        if open_quote:
            open_quote = line.count('"') % 2 == 0
            continue
        if line.lstrip().startswith("|"):
            # A table row (talk time per speaker): kept, without the time of a cut line in it.
            line = ANY_TS.sub(lambda m: "(left out)" if _in(_secs(m.group(1)), ranges) else m.group(0), line)
        else:
            m = ANY_TS.search(line)
            if m and _in(_secs(m.group(1)), ranges):
                continue
        if '"' in line:
            open_quote = line.count('"') % 2 == 1
            line = line[:line.index('"')].rstrip() + " [quote left out]\n"
        out.append(line)
    return "".join(out)


def copy_inputs(d, w, text):
    """The call's files the analysis session reads, into the copy w. text: the transcript to use
    ("" for the call's own, with its voice labels, as the first filing had it)."""
    if os.path.isdir(w) and not os.path.islink(w):
        shutil.rmtree(w)
    elif os.path.lexists(w):
        os.remove(w)
    os.makedirs(w, mode=0o700)
    cut = bool(text.strip())
    ranges = []
    if cut:
        ranges = cut_ranges(_read(os.path.join(d, "transcript.md")) or "", text)
        util.atomic_write_bytes(os.path.join(w, CUT), b"1\n", mode=0o600)
    else:
        text = _read(os.path.join(d, util.LABELS_MD)) or _read(os.path.join(d, "transcript.md")) or ""
    util.atomic_write_bytes(os.path.join(w, "transcript.md"), text.encode("utf-8"), mode=0o600)
    filed = filed_type(d)
    if filed and not os.path.lexists(os.path.join(d, ".call-type")):   # the type it was filed as, as the filing had it
        util.atomic_write_bytes(os.path.join(w, ".call-type"), (filed + "\n").encode(), mode=0o600)
    for name in COPIED + SCRUBBED + (() if cut else WHOLE_ONLY):
        src = os.path.join(d, name)
        if os.path.isfile(src) and not os.path.islink(src):
            if cut and name in SCRUBBED:
                body = _read(src)
                if body is not None:
                    util.atomic_write_bytes(os.path.join(w, name), scrub(body, ranges).encode("utf-8"), mode=0o600)
            else:
                shutil.copyfile(src, os.path.join(w, name))
    frames = os.path.join(d, "frames")
    if os.path.isdir(frames) and not os.path.islink(frames):
        os.makedirs(os.path.join(w, "frames"), mode=0o700)
        left = set()
        for e in os.scandir(frames):
            if not e.is_file(follow_symlinks=False):
                continue
            m = STILL.match(e.name)
            if e.name == "index.md" or (cut and (not m or _in(_secs(m.group(1), "-"), ranges))):
                continue   # a still from a cut line's time (or one not named by its time) stays out
            shutil.copyfile(e.path, os.path.join(w, "frames", e.name))
            left.add(e.name)
        index = _read(os.path.join(frames, "index.md"))
        if index is not None:
            if cut:
                gone = {e.name for e in os.scandir(frames) if e.name not in left and e.name != "index.md"}
                index = "".join(line for line in scrub(index, ranges).splitlines(keepends=True)
                                if not any(g in line for g in gone))
            util.atomic_write_bytes(os.path.join(w, "frames", "index.md"), index.encode("utf-8"), mode=0o600)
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
    import usage
    try:
        o = config_for(c, which, model)
    except ValueError as e:
        print(f"refused: {e}")
        return EXIT_REFUSED
    os.makedirs(root(), mode=0o700, exist_ok=True)
    os.chmod(root(), 0o700)
    sweep()
    w = work(d)
    copy_inputs(d, w, text)
    sid = str(uuid.uuid4())
    conf = os.path.join(root(), f".{sid}.config.json")
    settings = os.path.join(root(), f".{sid}.settings.json")
    state = os.path.join(root(), f".{sid}.state")
    box = {"p": None}

    def on_term(*_):   # the app's Stop, or the app quitting: the session goes with this run
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if box["p"] is not None:
            _kill(box["p"])
        raise SystemExit(EXIT_FAILED)

    old = signal.signal(signal.SIGTERM, on_term)
    try:
        util.atomic_write_bytes(conf, json.dumps(o).encode(), mode=0o600)
        py = sys.executable
        util.atomic_write_bytes(settings, json.dumps(ss.analysis_settings(w, py, os.path.join(HERE, "session_wait.py"))).encode(), mode=0o600)
        env = {k: v for k, v in os.environ.items() if k not in DROP_ENV}
        env.update(CALLREC_CONFIG=conf, CALLREC_ROLE="analysis", ENABLE_CLAUDEAI_MCP_SERVERS="false",
                   CALLREC_CALL_DIR=w, CALLREC_ANALYSIS_STATE=state)
        if which == "claude" and model:
            env["ANTHROPIC_MODEL"] = model
        prompt = subprocess.run([py, os.path.join(HERE, "build_prompt.py"), os.path.join(HERE, "prompt.md"), w, "analysis"],
                                capture_output=True, text=True, env=env, timeout=120).stdout
        if not prompt.strip():
            print("failed: could not build the instructions for this call")
            log(d, "with another AI: could not build the instructions")
            return EXIT_FAILED
        claude = ai.path(o)
        if not claude or not os.access(claude, os.X_OK):
            print(f"failed: {ai.cli(o)} not found on this Mac")
            return EXIT_FAILED
        cmd = [claude, "--session-id", sid, "-p", prompt, "--output-format", "json",
               "--settings", settings, "--setting-sources", "project",
               "--tools", ss.analysis_tools(False), "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
               "--max-turns", "120"]
        senv = ai.env(claude, **{k: env[k] for k in env if k.startswith(("CALLREC_", "ENABLE_", "ANTHROPIC_MODEL"))})
        for k in DROP_ENV:   # ai.env starts again from this process's environment
            if k not in env:
                senv.pop(k, None)
        util.atomic_write_bytes(state, b"running\n", mode=0o600)
        log(d, f"with {which}{f' ({model})' if model else ''}{', transcript cut' if text.strip() else ''}: started")
        timed_out = False
        with open(os.path.join(w, "output.json"), "wb") as out, open(os.path.join(w, "session.log"), "wb") as err:
            # No Stop between starting the session and knowing it: it is stopped right after.
            signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
            try:
                box["p"] = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=out, stderr=err,
                                            cwd=w, env=senv, start_new_session=True,
                                            # the session itself takes SIGTERM as usual
                                            preexec_fn=lambda: signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM}))
            finally:
                signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
            try:
                rc = box["p"].wait(LIMIT)
            except subprocess.TimeoutExpired:
                _kill(box["p"])
                rc, timed_out = None, True
        box["p"] = None
        output = _read(os.path.join(w, "output.json")) or ""
        usage.record_output(d, "redo", output, claude)
        if timed_out:
            print("failed: the AI took too long (45 minutes)")
            log(d, "with another AI: stopped after 45 minutes")
            return EXIT_FAILED
        a = os.path.join(w, "analysis")
        if rc == 0 and os.path.isfile(os.path.join(a, "done.json")) and os.path.isfile(os.path.join(a, "summary.md")):
            for e in os.scandir(a):   # only plain files of its own: never a link into the call folder
                if e.is_symlink():
                    os.remove(e.path)
            if not os.path.isfile(os.path.join(a, "speakers.json")):
                # The filing session takes a missing one for an analysis that didn't finish.
                util.atomic_write_bytes(os.path.join(a, "speakers.json"), b"{}\n", mode=0o600)
            log(d, "with another AI: new notes ready to compare")
            print(w)
            return 0
        out = _json(os.path.join(w, "output.json"), {})
        said = out.get("result") if isinstance(out, dict) and isinstance(out.get("result"), str) else ""
        if not said.strip():
            tail = [x for x in (_read(os.path.join(w, "session.log")) or "").splitlines() if x.strip()]
            said = tail[-1] if tail else ""
        why = " ".join(said.split())[:300] or f"the AI stopped before finishing (exit {rc})"
        print("failed: " + why)
        log(d, "with another AI: didn't finish: " + why)
        return EXIT_FAILED
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)   # cleaning up: a late Stop changes nothing now
        for f in (conf, settings, state):
            try:
                os.remove(f)
            except OSError:
                pass
        signal.signal(signal.SIGTERM, old)


def _kill(p):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(p.pid, sig)
            p.wait(10)
            return
        except (ProcessLookupError, PermissionError):
            return
        except subprocess.TimeoutExpired:
            continue


def _speakers(path):
    v = _json(path, None)
    return v if isinstance(v, dict) and v else None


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
        # The new notes, made ready beside the old ones first: nothing of the call changes until
        # they are all there.
        staged = os.path.join(d, ".analysis-redo")
        if os.path.isdir(staged) and not os.path.islink(staged):
            shutil.rmtree(staged)
        elif os.path.lexists(staged):
            os.remove(staged)
        os.makedirs(staged, mode=0o700)
        for e in os.scandir(a):
            if e.is_file(follow_symlinks=False):
                shutil.copyfile(e.path, os.path.join(staged, e.name))
        # Who the voices are: a run on a cut transcript saw the names, not the voice labels, so it
        # can't say; nor can one that named nobody. The call's own names stay then.
        old = _speakers(os.path.join(d, "analysis", "speakers.json")) or _speakers(os.path.join(d, "speakers.json"))
        if old and (os.path.exists(os.path.join(w, CUT)) or not _speakers(os.path.join(staged, "speakers.json"))):
            util.atomic_write_json(os.path.join(staged, "speakers.json"), old, indent=1, ensure_ascii=False)
        pid = refile.page_id(d)
        # Filed again as the same type: not guessed again from the new notes (refile.py keeps .call-type).
        filed = filed_type(d, c)
        if filed and not os.path.lexists(os.path.join(d, ".call-type")):
            util.atomic_write_bytes(os.path.join(d, ".call-type"), (filed + "\n").encode(), mode=0o600)
        import merge_parts
        # Folders, Apple Notes and webhooks get the new version: their rolling-notes blocks come
        # out, and each is marked to be written (a webhook: sent, as "call.updated") again.
        st = _json(os.path.join(d, ".delivered.json"), {})
        if isinstance(st, dict) and st:
            try:
                import deliver
                deliver.unroll_delivered(c, d, st, list(st))
            except Exception as e:
                refile.log(d, f"rolling notes not updated: {type(e).__name__}")
            util.atomic_write_json(os.path.join(d, ".delivered.json"),
                                   {k: {**v, "ok": False, "sent": v.get("sent") is True or v.get("ok") is True}
                                    for k, v in st.items() if isinstance(v, dict)},
                                   indent=1, ensure_ascii=False)
        import deliver
        util.atomic_write_bytes(os.path.join(d, deliver.REDONE), f"{deliver.redone(d) + 1}\n".encode(), mode=0o600)
        for name in NOTES + STALE:
            p = os.path.join(d, name)
            if os.path.lexists(p) and not os.path.isdir(p):
                os.remove(p)
        kf = os.path.join(d, "keyframes")   # key screenshots: chosen again with the new notes
        if os.path.isdir(kf) and not os.path.islink(kf):
            shutil.rmtree(kf, ignore_errors=True)
        dest = os.path.join(d, "analysis")
        if os.path.isdir(dest) and not os.path.islink(dest):
            shutil.rmtree(dest)
        elif os.path.lexists(dest):
            os.remove(dest)
        os.rename(staged, dest)
        if pid and not os.path.lexists(os.path.join(d, merge_parts.SUPERSEDED)):   # one waiting to go stays the one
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
    sweep()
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
        try:
            return keep(c, os.path.abspath(argv[1]), argv[2] if len(argv) == 3 else "")
        except Exception as e:   # part way: not "nothing was changed" (exit 1)
            print(f"failed: {type(e).__name__}: {e}"[:300])
            log(os.path.abspath(argv[1]), f"keeping the new notes failed part way: {type(e).__name__}")
            return EXIT_FAILED
    if len(argv) == 2 and argv[0] == "discard":
        return discard(os.path.abspath(argv[1]))
    print(__doc__, file=sys.stderr)
    return EXIT_REFUSED


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
