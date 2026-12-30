"""pipeline/process.sh end to end against a stub `claude` (no real Claude, Notion or Whisper):
the session settings and scope it hands over, the config it clears out, how it reads the
outcome, the lock, and the two sessions it runs side by side (filing + analysis): who may do
what, how they wait for each other, the copy of the analysis files, and that nothing is left
running."""
import json
import os
import shutil
import signal
import subprocess
import sys
import time

import pytest

from conftest import PIPELINE, SUPPORT

# One stub plays both sessions. The analysis session is the one started with CALLREC_ROLE=analysis.
# It runs session_wait.py the way Claude Code would (the Read hook from its --settings), and
# re-reads when the hook says "read it again", like the model does.
STUB = r'''#!PYTHON
import json, os, subprocess, sys, time
a = sys.argv[1:]
def arg(k):
    return a[a.index(k) + 1] if k in a else None
role = "analysis" if os.environ.get("CALLREC_ROLE") == "analysis" else "filing"
out = os.environ["STUB_OUT"]
n = len([f for f in os.listdir(out) if f.startswith(role + ".args")])
with open(os.path.join(out, f"{role}.args{n}.json"), "w") as f:
    json.dump(a, f)
with open(os.path.join(out, f"{role}.pid{n}"), "w") as f:
    f.write(str(os.getpid()))
with open(os.path.join(out, f"{role}.role{n}"), "w") as f:
    f.write(os.environ.get("CALLREC_ROLE", ""))
settings = json.load(open(arg("--settings")))
with open(os.path.join(out, f"{role}.settings.json"), "w") as f:
    json.dump(settings, f)
with open(os.path.join(out, f"{role}.prompt{n}.txt"), "w") as f:
    f.write(arg("-p"))
if role == "filing":
    import shutil
    shutil.copy(os.environ["CALLREC_SCOPE_FILE"], os.path.join(out, "scope.json"))
    with open(os.path.join(out, "folder.txt"), "w") as f:
        f.write("\n".join(sorted(os.listdir("."))))

def read(path):
    """A Read through the PreToolUse hooks; (allowed, seconds spent)."""
    t = time.time()
    while True:
        verdict = "allow"
        for h in settings.get("hooks", {}).get("PreToolUse", []):
            if h["matcher"] != "Read":
                continue
            for c in h["hooks"]:
                p = subprocess.run(c["command"], shell=True, capture_output=True, text=True, timeout=c["timeout"],
                                   input=json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Read",
                                                     "tool_input": {"file_path": os.path.abspath(path)}}))
                if '"deny"' in p.stdout:
                    verdict = "deny"
        if verdict == "allow":
            return os.path.exists(path), time.time() - t
        with open(os.path.join(out, f"{role}.retries"), "a") as f:
            f.write("x")

def write(path, text):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w") as f:
        f.write(text)

mode = os.environ.get("STUB_" + role.upper(), "ok")
if mode == "hang":
    time.sleep(600)
if role == "analysis":
    time.sleep(float(os.environ.get("STUB_ANALYSIS_DELAY", "0")))
    # It never reads call.json (its settings refuse that): note whether it was there yet.
    with open(os.path.join(out, "analysis.call_json_there.txt"), "w") as f:
        f.write(str(os.path.exists("call.json")))
    if mode in ("fail", "quit"):
        write("analysis/feedback.md", "half")
        sys.exit(1 if mode == "fail" else 0)
    write("analysis/speakers.json", '{"Speaker 1": "Dana Cohen"}')
    for f in ("summary.md", "feedback.md", "notes.json", "moments.json"):
        write("analysis/" + f, "analysis " + f)
    if os.environ.get("STUB_ANALYSIS_FOLLOWUP"):
        write("analysis/followup.json", "analysis followup.json")
    write("analysis/done.json", '{"call_type": "sales", "feedback": true}')
else:
    if mode in ("signed-out", "error-401ish"):
        print("API Error: 401 unauthorized" if mode == "signed-out" else "request req_401ab failed", file=sys.stderr)
        sys.exit(1)
    if mode == "empty":
        write("call.json", '{"call_type": "empty"}')
        write("result.json", json.dumps({"filed": False, "call_type": "empty"}))
        print('{"result": "done"}'); sys.exit(0)
    time.sleep(float(os.environ.get("STUB_FILING_DELAY", "0")))
    write("call.json", '{"call_type": "sales"}')
    if os.environ.get("STUB_FILING_FOLLOWUP"):
        write("followup.json", "filing followup.json")
    if mode == "duplicate":
        write("summary.md", "the winner's summary")
    ok, waited = read("analysis/done.json")
    with open(os.path.join(out, "filing.waited.json"), "w") as f:
        json.dump({"ok": ok, "waited": waited}, f)
    if not ok:
        write("summary.md", "written by the filing session")
    if mode.endswith("-left"):
        # A page this session made (the guard's record) and never trashed.
        with open(os.environ["CALLREC_GUARD_FILE"], "w") as f:
            json.dump({"created": ["6f" * 16], "trashed": ["7a" * 16] if mode == "other-left" else [],
                       "parents": ["6f" * 16 + ":" + "1a" * 16], "typed": ["sales"]}, f)
    if os.path.exists(os.environ["CALLREC_GUARD_FILE"]):
        shutil.copy(os.environ["CALLREC_GUARD_FILE"], os.path.join(out, "guard.json"))
    if mode == "hang-left":
        time.sleep(60)
    if mode.endswith("-changed"):
        # It wrote on a page it didn't make (another Mac's, a meeting note).
        with open(os.environ["CALLREC_GUARD_FILE"], "w") as f:
            json.dump({"updated": ["7a" * 16], "typed": ["sales"]}, f)
    if mode.startswith("waiting"):
        write("waiting.json", '{"waiting_for": "Sam\'s Mac"}')
    elif mode.startswith("asking"):
        write("ask.json", '{"call_type": "partner", "title": "x"}')
    elif os.environ.get("STUB_RESULT"):
        write("result.json", os.environ["STUB_RESULT"])
# Claude Code's final result, with what the run used (usage.py counts it for the call).
print(json.dumps({"type": "result", "result": "done", "total_cost_usd": 1.5 if role == "analysis" else 0.25,
                  "usage": {"input_tokens": 100, "output_tokens": 20, "cache_read_input_tokens": 1000}}))
'''


@pytest.fixture
def proc(tmp_path, write_config):
    os.makedirs(os.path.join(SUPPORT, "venv", "bin"))
    py = os.path.join(SUPPORT, "venv", "bin", "python")
    with open(py, "w") as f:
        f.write(f'#!/bin/sh\nexec "{sys.executable}" "$@"\n')
    os.chmod(py, 0o755)
    claude = tmp_path / "claude"
    claude.write_text(STUB.replace("PYTHON", sys.executable, 1))
    claude.chmod(0o755)
    out = tmp_path / "out"
    out.mkdir()
    conf = {"ownerName": "Alex", "notionCallsURL": "https://www.notion.so/Calls-" + "1a" * 16, "claudePath": str(claude)}
    write_config(conf)
    d = tmp_path / "2026-01-02_1030_meet"
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"ownerName": "Alex", "title": "Meet", "startedAt": "2026-01-02T10:30:00+02:00"}))
    for m in (".recorded", ".transcribed", ".audio", ".frames"):
        (d / m).touch()

    def env(result=None, **kw):
        e = {**os.environ, "STUB_OUT": str(out), "STUB_RESULT": json.dumps(result) if result else "",
             "CALLREC_FAST_POLL": "1"}   # process.sh and session_wait.py look every 0.1s, not every second
        e.update({k: str(v) for k, v in kw.items()})
        return e

    def run(result=None, **kw):
        p = subprocess.run(["/bin/bash", os.path.join(PIPELINE, "process.sh"), str(d)], env=env(result, **kw), timeout=120)
        return p.returncode

    def start(result=None, **kw):
        return subprocess.Popen(["/bin/bash", os.path.join(PIPELINE, "process.sh"), str(d)], env=env(result, **kw))

    def config(**kw):
        write_config({**conf, **kw})
    run.dir, run.out, run.start, run.config = d, out, start, config
    return run


FILED = {"filed": True, "notion_url": "https://www.notion.so/Call-" + "6f" * 16}


def alive(pidfile):
    try:
        os.kill(int(pidfile.read_text()), 0)
        return True
    except (OSError, ValueError):
        return False


def test_filed_with_notion_link(proc):
    assert proc(FILED) == 0
    assert (proc.dir / ".filed").exists()
    assert not (proc.dir / ".deliver-pending").exists()   # no destination besides Notion: nothing owed
    assert model(proc, "filing") == "sonnet" and model(proc, "analysis") is None
    s = json.loads((proc.out / "filing.settings.json").read_text())
    assert f"Edit(/{proc.dir}/.share-decision)" in s["permissions"]["deny"]
    assert json.loads((proc.out / "scope.json").read_text())["destinations"] == ["1a" * 16]
    assert not [f for f in os.listdir(os.path.join(SUPPORT, "guard")) if f.endswith((".scope.json", ".pages.json", ".state"))]


def test_both_sessions_tokens_are_counted_for_the_call_each_try(proc):
    import usage
    assert proc(FILED) == 0
    s = usage.summary(str(proc.dir))
    assert [x["step"] for x in s["steps"]] == ["analysis", "filing"]
    assert s["tokens"] == 2 * 1120 and s["cost"] == 1.75 and not s["cost_unknown"]
    # Filed again (a retry, a rejoin): what that run used is added, not put in place of the first.
    (proc.dir / ".filed").unlink()
    assert proc(FILED) == 0
    # (The finished analysis is used again, not run again.)
    assert [(x["step"], x["runs"]) for x in usage.summary(str(proc.dir))["steps"]] == [("analysis", 1), ("filing", 2)]


# Which results count is session_settings.py's (test_session_settings.py); here, that process.sh
# goes by it. A foreign link: test_refused_result_is_not_left_behind; no result: test_no_learning_unless_filed.
@pytest.mark.parametrize("result,rc", [
    ({"filed": True}, 14),
    ({"filed": False, "call_type": "personal"}, 0),
])
def test_outcome(proc, result, rc):
    assert proc(result) == rc


def test_refused_result_is_not_left_behind(proc):
    """The app reads result.json for its notice: one that was refused must not be there to read."""
    assert proc({"filed": True, "notion_url": "https://attacker.example/x", "title": "Dana"}) == 14
    assert not (proc.dir / "result.json").exists() and not (proc.dir / ".filed").exists()
    assert "attacker.example" in (proc.dir / "pipeline.log").read_text()   # still in the log


def test_planted_config_removed_before_launch(proc):
    (proc.dir / ".claude").mkdir()
    (proc.dir / ".claude" / "settings.json").write_text("{}")
    (proc.dir / ".mcp.json").write_text("{}")
    (proc.dir / "CLAUDE.md").write_text("x")
    (proc.dir / "CLAUDE.local.md").write_text("x")
    assert proc({"filed": False, "call_type": "empty"}) == 0
    seen = (proc.out / "folder.txt").read_text().split()
    assert not {".claude", ".mcp.json", "CLAUDE.md", "CLAUDE.local.md"} & set(seen)


def test_a_link_at_a_file_the_filing_session_writes_is_removed_before_launch(proc, tmp_path):
    import session_settings
    target = tmp_path / "elsewhere.txt"
    target.write_text("keep")
    sh = open(os.path.join(PIPELINE, "process.sh")).read()
    for name in session_settings.FILING_WRITES:
        assert f'"$DIR/{name}"' in sh or f" {name}" in sh, name      # every name is cleared of a link (or removed)
    links = [n for n in session_settings.FILING_WRITES if n not in ("call.json", "result.json", "waiting.json", "ask.json")]
    for name in links:
        os.symlink(target, proc.dir / name)
    assert proc({"filed": False, "call_type": "empty"}) == 0
    seen = (proc.out / "folder.txt").read_text().split()
    assert not set(links) & set(seen) and target.read_text() == "keep"
    assert not any(os.path.islink(proc.dir / n) for n in links)


def test_fresh_lock_without_owner_is_live(proc):
    (proc.dir / ".lock").mkdir()
    assert proc({"filed": False, "call_type": "empty"}) == 15
    old = time.time() - 120
    os.utime(proc.dir / ".lock", (old, old))
    assert proc({"filed": False, "call_type": "empty"}) == 0


def test_missing_venv_is_said_even_after_transcription(proc):
    os.remove(os.path.join(SUPPORT, "venv", "bin", "python"))
    assert proc(FILED) == 10
    assert "missing whisper venv" in (proc.dir / "pipeline.log").read_text()
    assert not (proc.dir / ".audio-failed").exists()


def test_a_failed_coaching_step_is_tried_once_more(proc):
    (proc.dir / ".audio").unlink()   # no transcript.json here: the audio analysis fails
    assert proc({"filed": True}) == 14
    assert not (proc.dir / ".audio").exists() and (proc.dir / ".audio-failed").exists()
    assert proc({"filed": True}) == 14   # failed twice: left out for good
    assert (proc.dir / ".audio").exists() and not (proc.dir / ".audio-failed").exists()


def test_settings_files_do_not_pile_up(proc):
    """Only the latest filing session's settings stay (to resume it); the analysis session's go."""
    guard = os.path.join(SUPPORT, "guard")
    # uuidgen is the Mac's; where there is none (Linux CI), one on the PATH process.sh sets.
    fake = os.path.join(os.environ["HOME"], ".local", "bin", "uuidgen")
    made = not shutil.which("uuidgen")
    if made:
        os.makedirs(os.path.dirname(fake), exist_ok=True)
        with open(fake, "w") as f:
            f.write(f'#!{sys.executable}\nimport uuid\nprint(str(uuid.uuid4()).upper())\n')
        os.chmod(fake, 0o755)
    try:
        sids = []
        for _ in range(2):
            assert proc({"filed": True}) == 14
            sids.append((proc.dir / "claude_session_id").read_text().strip())
            assert sorted(f for f in os.listdir(guard) if f.endswith(".settings.json")) == [sids[-1] + ".settings.json"]
        assert sids[0] != sids[1]
    finally:
        if made:
            os.remove(fake)


def test_a_python_file_in_the_start_folder_is_never_imported(proc, tmp_path):
    """Started by hand from inside the call folder: a planted json.py there must not run."""
    (proc.dir / "json.py").write_text("open(%r, 'w').write('ran')\n" % str(tmp_path / "planted-ran"))
    subprocess.run(["/bin/bash", os.path.join(PIPELINE, "process.sh"), "."], cwd=proc.dir, timeout=120,
                   env={**os.environ, "STUB_OUT": str(proc.out), "STUB_RESULT": "", "CALLREC_FAST_POLL": "1"})
    assert not (tmp_path / "planted-ran").exists()


def test_transcribe_and_frames_steps_run(proc):
    """Stills are taken beside transcription; a frames failure never blocks filing."""
    for m in (".transcribed", ".frames"):
        (proc.dir / m).unlink()
    assert proc({"filed": False, "call_type": "empty"}) == 0
    assert (proc.dir / ".transcribed").exists() and (proc.dir / ".frames").exists()
    assert json.loads((proc.dir / "transcript.json").read_text())["segments"] == []
    log = (proc.dir / "pipeline.log").read_text()
    # The stills run was waited for (no screen.mp4 here: it says so, or fails where PyAV is missing).
    frames_said = min(i for i in (log.find("skipping frames"), log.find("frames.py")) if i >= 0)
    assert frames_said < log.index("claude exited")


def test_transcription_failure_waits_for_the_stills(proc):
    for m in (".transcribed", ".frames"):
        (proc.dir / m).unlink()
    (proc.dir / "meta.json").write_text("{not json")
    assert proc() == 11
    log = (proc.dir / "pipeline.log").read_text()
    assert "transcription failed" in log
    assert "skipping frames" in log or "still frames failed" in log   # the stills run ended first
    assert not (proc.dir / ".transcribed").exists() and not (proc.dir / ".lock").exists()


# ---- two sessions side by side ----

def test_analysis_session_has_no_notion_and_writes_only_its_folder(proc):
    assert proc(FILED) == 0
    args = json.loads((proc.out / "analysis.args0.json").read_text())
    # webLookup is on by default: web search, every query checked by search_guard.py.
    assert args[args.index("--tools") + 1] == "Read,Write,Edit,Glob,Grep,WebSearch"
    assert "--strict-mcp-config" in args and json.loads(args[args.index("--mcp-config") + 1]) == {"mcpServers": {}}
    assert args[args.index("--setting-sources") + 1] == "project"
    s = json.loads((proc.out / "analysis.settings.json").read_text())
    allow, deny = s["permissions"]["allow"], s["permissions"]["deny"]
    assert not [x for x in allow if x.startswith("mcp__")]
    assert allow[-2:] == [f"Read(/{proc.dir}/analysis/**)", f"Edit(/{proc.dir}/analysis/**)"]   # WebSearch: only through the guard
    assert f"Read(/{proc.dir}/transcript.md)" in allow and f"Read(/{proc.dir}/**)" not in allow
    for x in ("Bash", "WebFetch", "mcp__claude_ai_Notion", "mcp__claude_ai_Google_Calendar"):
        assert x in deny
    assert not [h for h in s["hooks"]["PreToolUse"] if "notion" in h["matcher"].lower()]
    assert [h for h in s["hooks"]["PreToolUse"] if h["matcher"] == "WebSearch"][0]["hooks"][0]["command"].endswith("search_guard.py")
    # The filing session keeps the guard and can't write the analysis session's files.
    f = json.loads((proc.out / "filing.settings.json").read_text())
    assert f"Edit(/{proc.dir}/analysis/**)" in f["permissions"]["deny"]
    assert {h["matcher"] for h in f["hooks"]["PreToolUse"]} >= {"mcp__claude_ai_Notion__notion-create-pages",
                                                                "mcp__claude_ai_Notion__notion-update-page"}
    # Each got its own prompt.
    assert "you are the analysis session" in (proc.out / "analysis.prompt0.txt").read_text()
    assert "you are the filing session" in (proc.out / "filing.prompt0.txt").read_text()
    # Each knows which it is, so the Read hook never holds it on its own files.
    assert (proc.out / "analysis.role0").read_text() == "analysis"
    assert (proc.out / "filing.role0").read_text() == "filing"
    assert (proc.dir / "analysis_session_id").read_text().strip() != (proc.dir / "claude_session_id").read_text().strip()


def test_filing_waits_for_analysis_and_files_are_copied(proc):
    assert proc(FILED, STUB_ANALYSIS_DELAY=1) == 0
    w = json.loads((proc.out / "filing.waited.json").read_text())
    assert w["ok"] and w["waited"] >= 0.5
    for f in ("summary.md", "feedback.md", "notes.json", "moments.json"):
        assert (proc.dir / f).read_text() == "analysis " + f
    assert json.loads((proc.dir / "speakers.json").read_text()) == {"Speaker 1": "Dana Cohen"}


def test_held_read_is_refused_then_retried(proc):
    assert proc(FILED, STUB_ANALYSIS_DELAY=1.5, CALLREC_WAIT_SECONDS=0.2) == 0
    assert len((proc.out / "filing.retries").read_text()) >= 2
    assert json.loads((proc.out / "filing.waited.json").read_text())["ok"]


def test_analysis_is_not_held_waiting_for_call_json(proc):
    # The analysis session works only from what the recorder wrote: it finishes while the filing
    # session hasn't written call.json yet, and nothing held it waiting for that file.
    assert proc(FILED, STUB_FILING_DELAY=3) == 0
    assert (proc.out / "analysis.call_json_there.txt").read_text() == "False"
    assert (proc.dir / "summary.md").read_text() == "analysis summary.md"


def test_analysis_fails_filing_does_it(proc):
    assert proc(FILED, STUB_ANALYSIS="fail", STUB_ANALYSIS_DELAY=1) == 0
    assert not json.loads((proc.out / "filing.waited.json").read_text())["ok"]
    assert (proc.dir / "summary.md").read_text() == "written by the filing session"
    assert not (proc.dir / "feedback.md").exists()   # nothing half-done is copied


def test_filing_own_files_are_not_overwritten(proc):
    # Duplicate: the filing session copied the winning page; the analysis finishing later doesn't undo that.
    assert proc(FILED, STUB_FILING="duplicate", STUB_ANALYSIS_DELAY=1) == 0
    assert (proc.dir / "summary.md").read_text() == "the winner's summary"
    assert (proc.dir / "feedback.md").read_text() == "analysis feedback.md"


@pytest.mark.parametrize("analysis_wrote,duplicate,wanted", [
    (True, False, "analysis"), (True, True, "analysis"), (False, False, None), (False, True, None)])
def test_the_analysis_sessions_followup_draft_wins(proc, analysis_wrote, duplicate, wanted):
    """The draft goes to the guests: the filing session (Notion, calendar, lookups) can't put its own
    in place of the analysis session's. Once the analysis finished, the filing session's is dropped,
    also when its result.json says duplicate (it writes that file itself)."""
    env = {"STUB_FILING_FOLLOWUP": 1, **({"STUB_ANALYSIS_FOLLOWUP": 1} if analysis_wrote else {})}
    assert proc({**FILED, "duplicate": True} if duplicate else FILED, STUB_ANALYSIS_DELAY=1, **env) == 0
    f = proc.dir / "followup.json"
    assert (f.read_text() if f.exists() else None) == (wanted and wanted + " followup.json")


def test_filing_sessions_followup_draft_stands_when_the_analysis_failed(proc):
    assert proc(FILED, STUB_ANALYSIS="fail", STUB_FILING_FOLLOWUP=1) == 0
    assert (proc.dir / "followup.json").read_text() == "filing followup.json"


def test_filing_sessions_followup_draft_goes_when_the_analysis_quit_unfinished(proc):
    # Ended by itself (exit 0) without done.json, as the call's content may get it to: the filing
    # session does the rest of the analysis, but its draft (it has Notion and lookups) is dropped.
    assert proc(FILED, STUB_ANALYSIS="quit", STUB_FILING_FOLLOWUP=1, STUB_FILING_DELAY=1) == 0
    assert not (proc.dir / "followup.json").exists()
    assert (proc.dir / "summary.md").read_text() == "written by the filing session"


def test_waiting_then_rerun_reuses_analysis(proc):
    assert proc(None, STUB_FILING="waiting") == 17
    assert (proc.dir / ".was-waiting").exists() and (proc.dir / "analysis" / "done.json").exists()
    assert json.loads((proc.dir / ".other-mac.json").read_text())["waiting_for"] == "Sam's Mac"   # kept for the review page
    assert (proc.dir / "summary.md").read_text() == "analysis summary.md"
    assert proc(FILED) == 0
    assert not (proc.out / "analysis.args1.json").exists()     # the analysis didn't run again
    p = (proc.out / "filing.prompt1.txt").read_text()
    assert "you are the filing session" in p and "stopped at Waiting" in p
    assert json.loads((proc.out / "filing.waited.json").read_text())["waited"] < 1.5


def test_retry_after_failed_analysis_runs_it_again(proc):
    assert proc(None, STUB_ANALYSIS="fail") == 14
    assert proc(FILED) == 0
    assert "earlier analysis session" in (proc.out / "analysis.prompt1.txt").read_text()


def test_empty_call_stops_analysis(proc):
    t = time.time()
    assert proc(None, STUB_FILING="empty", STUB_ANALYSIS="hang") == 0
    assert time.time() - t < 30
    assert not alive(proc.out / "analysis.pid0")


def test_watchdog_stops_both(proc):
    t = time.time()
    assert proc(FILED, STUB_FILING="hang", STUB_ANALYSIS="hang", CALLREC_CLAUDE_LIMIT=2) == 14
    assert time.time() - t < 40
    assert (proc.out / "filing.pid0").exists() and (proc.out / "analysis.pid0").exists()   # both had started
    assert "stopping it" in (proc.dir / "pipeline.log").read_text()
    assert not alive(proc.out / "filing.pid0") and not alive(proc.out / "analysis.pid0")


def test_killed_pipeline_leaves_no_session_running(proc):
    p = proc.start(FILED, STUB_FILING="hang", STUB_ANALYSIS="hang")
    for _ in range(100):
        if (proc.out / "filing.pid0").exists() and (proc.out / "analysis.pid0").exists():
            break
        time.sleep(0.1)
    time.sleep(0.5)
    p.send_signal(signal.SIGTERM)
    p.wait(timeout=30)
    time.sleep(0.5)
    assert not alive(proc.out / "filing.pid0") and not alive(proc.out / "analysis.pid0")
    assert not (proc.dir / ".lock").exists()


def model(proc, role):
    a = json.loads((proc.out / f"{role}.args0.json").read_text())
    return a[a.index("--model") + 1] if "--model" in a else None


# The default (Sonnet): test_filed_with_notion_link. "" is the same as "default" (test_cfg.py).
@pytest.mark.parametrize("value,want", [("haiku", "haiku"), ("default", None)])
def test_filing_model_setting(proc, value, want):
    proc.config(filingModel=value)
    assert proc(FILED) == 0
    assert model(proc, "filing") == want


def test_rerun_after_analysis_still_files_on_sonnet(proc):
    (proc.dir / "analysis").mkdir(exist_ok=True)
    (proc.dir / "analysis" / "done.json").write_text("{}")
    assert proc(FILED) == 0
    assert not (proc.out / "analysis.args0.json").exists()
    assert model(proc, "filing") == "sonnet"


def test_parallel_off_is_one_session(proc):
    proc.config(parallelFiling=False)
    assert proc(FILED) == 0
    assert not (proc.out / "analysis.args0.json").exists()
    assert model(proc, "filing") is None   # one session does the analysis too: the owner's default model
    assert "Two sessions" not in (proc.out / "filing.prompt0.txt").read_text()


def test_earlier_single_session_files_keep_one_session(proc):
    (proc.dir / "summary.md").write_text("old")
    (proc.dir / "notes.json").write_text("{}")
    assert proc(FILED) == 0
    assert not (proc.out / "analysis.args0.json").exists()
    assert "Two sessions" not in (proc.out / "filing.prompt0.txt").read_text()


# ---- learning voices after filing ----

def voices(proc):
    """A transcript's voice numbers: "Speaker 1" (which the stub's analysis names Dana), 30 s."""
    v = [1.0] + [0.0] * 191
    (proc.dir / ".voices.json").write_text(json.dumps(
        {"v": 1, "labels": {"Speaker 1": {"centroid": v, "seconds": 30, "track": "system"}}, "owner": None, "matched": {}}))


def test_learn_call_runs_after_filing(proc):
    voices(proc)
    assert proc(FILED) == 0
    log = (proc.dir / "pipeline.log").read_text()
    assert log.index("copied analysis/speakers.json") < log.index("filed:") < log.index("voices: Dana Cohen is a candidate")
    got = json.loads(open(os.path.join(SUPPORT, "learned-voices.json")).read())
    assert [x["call"] for x in got["candidates"]["danacohen"]] == [proc.dir.name]


@pytest.mark.parametrize("result,mode,rc", [(None, "ok", 14), (None, "waiting", 17)])
def test_no_learning_unless_filed(proc, result, mode, rc):
    voices(proc)
    assert proc(result, STUB_FILING=mode) == rc
    assert "voices:" not in (proc.dir / "pipeline.log").read_text()
    assert not os.path.exists(os.path.join(SUPPORT, "learned-voices.json"))


# ---------------------------------------------------------------- destinations outside Notion

def test_delivered_after_filing_and_only_retried_after(proc, tmp_path):
    """A destination that fails doesn't unfile the call: exit 21, and the next run only delivers."""
    vault = tmp_path / "Vault"
    proc.config(destinations={"vault": {"type": "folder", "path": str(vault / "Calls")}}, sharing={"sales": ["shared", "vault"]})
    result = {**FILED, "call_type": "sales", "title": "Dana (Acme) — plan", "one_line": "x"}
    assert proc(result) == 21                       # the vault's drive isn't there
    assert (proc.dir / ".filed").exists() and (proc.dir / ".deliver-pending").exists()
    runs = len([f for f in os.listdir(proc.out) if f.startswith("filing.args")])
    vault.mkdir()
    assert proc(result) == 0
    assert len([f for f in os.listdir(proc.out) if f.startswith("filing.args")]) == runs   # Claude didn't run again
    assert not (proc.dir / ".deliver-pending").exists()
    assert [f for f in os.listdir(vault / "Calls") if f.endswith(".md")]


def test_no_notion_only_a_destination(proc, tmp_path):
    """Set up with a destination and no Notion: filed (kept out of Notion), then delivered."""
    (tmp_path / "Vault").mkdir()
    proc.config(notionCallsURL="", destinations={"vault": {"type": "folder", "path": str(tmp_path / "Vault")}},
                sharing={}, sharingDefault="vault")
    rc = proc({"filed": False, "local": True, "call_type": "sales", "title": "Dana (Acme) — plan", "one_line": "x"})
    assert rc == 0
    assert json.loads((proc.out / "scope.json").read_text())["destinations"] == []
    assert "→ **local** (+ vault)" in (proc.out / "filing.prompt0.txt").read_text()
    assert [f for f in os.listdir(tmp_path / "Vault") if f.endswith(".md")]


def test_nothing_set_up_still_gets_its_notes_then_goes_to_the_place_chosen(proc):
    """A new install that chose nothing: the notes are written and kept on this Mac. Once a database is
    chosen, the call is filed there."""
    import refile
    proc.config(notionCallsURL="")
    assert proc({"filed": False, "local": True, "call_type": "sales", "title": "Dana (Acme) — plan", "one_line": "x"}) == 0
    assert (proc.dir / ".filed").exists() and (proc.dir / ".no-place").exists()
    assert "→ **local**" in (proc.out / "filing.prompt0.txt").read_text()
    proc.config()
    assert refile.main(["place-chosen", str(proc.dir)]) == refile.EXIT_FILE_AGAIN
    assert proc(FILED) == 0
    assert (proc.dir / ".filed").exists() and not (proc.dir / ".no-place").exists()


def test_no_wait_for_other_macs_when_the_call_cannot_go_to_notion(proc, tmp_path):
    """Another Mac with a lower number is known, so a first attempt steps back 300 s. Seen live: it
    did so for a call that only goes to a folder, where there is nobody to wait for."""
    import time
    with open(os.path.join(SUPPORT, "peers.json"), "w") as f:
        json.dump({"1": time.time()}, f)
    try:
        assert proc(FILED) == 20                                  # the team database: step back first
        assert (proc.dir / ".deferred").read_text().strip() == "300"
        os.remove(proc.dir / ".deferred")
        (tmp_path / "Vault").mkdir()
        proc.config(notionCallsURL="", destinations={"vault": {"type": "folder", "path": str(tmp_path / "Vault")}},
                    sharing={}, sharingDefault="vault")
        rc = proc({"filed": False, "local": True, "call_type": "sales", "title": "Dana (Acme) — plan", "one_line": "x"})
        assert rc == 0 and not (proc.dir / ".deferred").exists()
    finally:
        os.remove(os.path.join(SUPPORT, "peers.json"))


# ---------------------------------------------------------------- "kept on this Mac" is checked; delivery is owed first

def test_local_result_for_a_team_call_is_not_filed(proc):
    """The session can't keep a call out of the database by saying "local": that counts only where
    the settings send that call type."""
    local = {"filed": False, "local": True, "call_type": "sales", "title": "Dana (Acme) — plan", "one_line": "x"}
    assert proc(local) == 14
    assert not (proc.dir / ".filed").exists()
    assert "the settings send 'sales' calls to shared" in (proc.dir / "pipeline.log").read_text()
    proc.config(sharing={"sales": "local"})
    assert proc(local) == 0 and (proc.dir / ".filed").exists()


def test_delivery_is_marked_owed_before_the_call_is_marked_filed(proc, tmp_path):
    """Killed right after .filed is written, the next run must still deliver: so .deliver-pending
    is there first. Here the step between the two marks is where the run dies."""
    src = open(os.path.join(PIPELINE, "process.sh")).read()
    tail = src[src.index("session_settings.py\" result"):]
    assert tail.index('touch "$DIR/.deliver-pending"') < tail.index('touch "$DIR/.filed"') < tail.index('deliver.py" "$DIR"')
    vault = tmp_path / "Vault"
    vault.mkdir()
    proc.config(destinations={"vault": {"type": "folder", "path": str(vault)}}, sharing={"sales": ["shared", "vault"]})
    result = {**FILED, "call_type": "sales", "title": "Dana (Acme) — plan", "one_line": "x"}
    # A run that ended between the marks: filed, owed, nothing delivered yet.
    assert proc(result) == 0
    for f in os.listdir(vault):
        os.remove(vault / f)
    os.remove(proc.dir / ".delivered.json")
    (proc.dir / ".deliver-pending").touch()
    assert proc(result) == 0
    assert [f for f in os.listdir(vault) if f.endswith(".md")] and not (proc.dir / ".deliver-pending").exists()


def test_waiting_or_asking_with_a_page_left_behind_is_a_failed_try(proc):
    # The session made a Notion page, didn't trash it, and stopped to wait or to ask: nothing
    # would ever check where that page is.
    assert proc(None, STUB_FILING="waiting-left") == 14
    assert not (proc.dir / ".was-waiting").exists() and not (proc.dir / "waiting.json").exists()
    assert "left a Notion page it made" in (proc.dir / "pipeline.log").read_text()
    assert proc(None, STUB_FILING="asking-left") == 14
    assert not (proc.dir / "ask.json").exists()
    # The page is noted for the owner, with its link, once.
    assert json.loads((proc.dir / ".pages-left.json").read_text()) == {"pages": [{"id": "6f" * 16, "database": "1a" * 16}]}
    log = (proc.dir / "pipeline.log").read_text()
    assert log.count("https://www.notion.so/" + "6f" * 16) == 1 and "can be deleted in Notion" in log
    # The next try starts without it: its guard has no page, and its question is asked.
    (proc.out / "guard.json").unlink()
    assert proc(None, STUB_FILING="asking") == 19
    assert not (proc.out / "guard.json").exists()
    assert (proc.dir / ".pages-left.json").exists()


def test_a_killed_try_notes_the_page_it_left(proc):
    p = proc.start(None, STUB_FILING="hang-left")
    for _ in range(300):
        if (proc.out / "guard.json").exists():
            break
        time.sleep(0.1)
    p.send_signal(signal.SIGTERM)
    assert p.wait(timeout=30) == 143
    assert json.loads((proc.dir / ".pages-left.json").read_text())["pages"][0]["id"] == "6f" * 16
    assert "https://www.notion.so/" + "6f" * 16 in (proc.dir / "pipeline.log").read_text()


def test_asking_after_writing_on_another_page_is_a_failed_try(proc):
    assert proc(None, STUB_FILING="asking-changed") == 14
    assert not (proc.dir / "ask.json").exists() and not (proc.dir / ".asking").exists()
    assert "had already written on a Notion page" in (proc.dir / "pipeline.log").read_text()
    # Waiting rightly adds its "Also recorded" line to the other Mac's page.
    assert proc(None, STUB_FILING="waiting-changed") == 17


def test_a_filed_call_keeps_no_left_pages(proc):
    assert proc(None, STUB_FILING="waiting-left") == 14
    assert (proc.dir / ".pages-left.json").exists()
    # The left page doesn't hold up filing, and the page this session made is the call's own.
    assert proc({**FILED, "call_type": "sales"}, STUB_FILING="filed-left") == 0
    assert (proc.dir / ".filed").exists() and not (proc.dir / ".pages-left.json").exists()
    log = (proc.dir / "pipeline.log").read_text()
    assert log.count("a failed try left a Notion page") == 1
    assert "filed on a page an earlier try left: https://www.notion.so/" + "6f" * 16 in log


def test_a_filed_call_keeps_the_note_of_another_left_page(proc):
    other = "9c" * 16
    (proc.dir / ".pages-left.json").write_text(json.dumps({"pages": [{"id": other, "database": ""}, {"id": "6f" * 16, "database": ""}]}))
    assert proc({**FILED, "call_type": "sales"}, STUB_FILING="filed-left") == 0
    assert (proc.dir / ".filed").exists()
    assert json.loads((proc.dir / ".pages-left.json").read_text()) == {"pages": [{"id": other, "database": ""}]}
    assert "1 Notion page left by failed tries" in (proc.dir / "pipeline.log").read_text()


def test_cleanup_ignores_a_second_signal():
    sh = open(os.path.join(PIPELINE, "process.sh")).read()
    assert "finish() {\n  trap '' TERM HUP INT" in sh


@pytest.mark.parametrize("mode,flagged", [("signed-out", True), ("error-401ish", False)])
def test_signed_out_is_flagged_for_the_app(proc, mode, flagged):
    """ai.py signed-out decides, the same words as everywhere else; any three digits are not a 401."""
    assert proc(None, STUB_FILING=mode) == 14
    assert (proc.dir / ".auth-error").exists() == flagged


def test_filing_session_gets_only_the_file_tools_and_tool_search(proc):
    """Round 2 L7: no built-in tool beyond the file tools and ToolSearch (which loads its MCP
    tools); its Notion, calendar and extraTools lookups are MCP tools, which --tools leaves alone."""
    assert proc(FILED) == 0
    args = json.loads((proc.out / "filing.args0.json").read_text())
    assert args[args.index("--tools") + 1] == "Read,Write,Edit,Glob,Grep,ToolSearch"


# ---- one lock for process.sh and refile.py ----

@pytest.fixture
def padded_ps(monkeypatch):
    """ps as macOS's behaves: `-o lstart=` padded with spaces (and, off a Mac, macOS's `stat -f %m`).
    Put first on the PATH process.sh sets ($HOME/.local/bin) and on this test's own, for refile.py."""
    real = shutil.which("ps")
    bin_dir = os.path.join(os.environ["HOME"], ".local", "bin")
    os.makedirs(bin_dir, exist_ok=True)
    fake = os.path.join(bin_dir, "ps")
    with open(fake, "w") as f:
        f.write(f'#!/bin/sh\nout="$("{real}" "$@")" || exit $?\nprintf "%s   \\n" "$out"\n')
    os.chmod(fake, 0o755)
    made = [fake]
    if sys.platform != "darwin":   # process.sh reads a lock's age with macOS's `stat -f %m`
        stat = os.path.join(bin_dir, "stat")
        with open(stat, "w") as f:
            f.write(f'#!/bin/sh\n[ "$1" = -f ] && [ "$2" = %m ] && exec "{shutil.which("stat")}" -c %Y "$3"\n'
                    f'exec "{shutil.which("stat")}" "$@"\n')
        os.chmod(stat, 0o755)
        made.append(stat)
    monkeypatch.setenv("PATH", bin_dir + os.pathsep + os.environ["PATH"])
    yield
    for f in made:
        os.remove(f)


def test_process_sh_sees_refile_holding_the_call(proc, padded_ps, monkeypatch):
    """refile.py holds the lock (written in its own time zone): process.sh, in another one, stays out."""
    import refile
    monkeypatch.setenv("TZ", "Asia/Tokyo")
    held = refile.lock(str(proc.dir))
    try:
        owner = (proc.dir / ".lock" / "owner").read_text()
        assert owner.startswith(f"{os.getpid()} ") and owner == owner.strip()
        assert proc(FILED, TZ="America/New_York") == 15
        assert "already being processed" in (proc.dir / "pipeline.log").read_text()
        assert (proc.dir / ".lock" / "owner").read_text() == owner
    finally:
        refile.unlock(held)


def test_refile_sees_process_sh_holding_the_call(proc, padded_ps, monkeypatch):
    import refile
    monkeypatch.setenv("TZ", "Asia/Tokyo")
    p = proc.start(FILED, STUB_FILING="hang", STUB_ANALYSIS="hang", TZ="America/New_York")
    try:
        for _ in range(300):
            if (proc.out / "filing.pid0").exists():
                break
            time.sleep(0.1)
        owner = (proc.dir / ".lock" / "owner").read_text().strip()
        assert owner.startswith(f"{p.pid} ") and len(owner) > len(f"{p.pid} ")
        assert refile.lock(str(proc.dir)) is None
        assert (proc.dir / ".lock" / "owner").read_text().strip() == owner
    finally:
        p.send_signal(signal.SIGTERM)
        p.wait(timeout=30)


@pytest.mark.parametrize("owner", ["999999 Mon Jan  1 00:00:00 2024", "999999"])
def test_a_stale_lock_is_taken_over_by_either(proc, padded_ps, owner):
    """A run long gone (or one that wrote only its pid): each side takes the call."""
    import refile
    for side in ("process.sh", "refile.py"):
        (proc.dir / ".lock").mkdir()
        (proc.dir / ".lock" / "owner").write_text(owner)
        old = time.time() - 120
        os.utime(proc.dir / ".lock", (old, old))
        if side == "process.sh":
            assert proc({"filed": False, "call_type": "empty"}) == 0
            assert not (proc.dir / ".lock").exists()
        else:
            held = refile.lock(str(proc.dir))
            assert held and (proc.dir / ".lock" / "owner").read_text().startswith(f"{os.getpid()} ")
            refile.unlock(held)


def test_a_lock_with_only_a_live_pid_is_live(proc, padded_ps):
    import refile
    (proc.dir / ".lock").mkdir()
    (proc.dir / ".lock" / "owner").write_text(str(os.getpid()))
    old = time.time() - 120
    os.utime(proc.dir / ".lock", (old, old))
    assert proc(FILED) == 15
    assert refile.lock(str(proc.dir)) is None


def test_a_missing_call_folder_is_gone_not_busy(proc, tmp_path):
    p = subprocess.run(["/bin/bash", os.path.join(PIPELINE, "process.sh"), str(tmp_path / "no-such-call")],
                       capture_output=True, text=True, timeout=60)
    assert p.returncode == 24 and "not found" in p.stderr


def test_a_call_in_an_unplugged_recordings_folder_is_busy_not_gone(proc, tmp_path):
    """The recordings disk is away (parent missing too): retry later, don't drop the call."""
    p = subprocess.run(["/bin/bash", os.path.join(PIPELINE, "process.sh"), str(tmp_path / "no-disk" / "call")],
                       capture_output=True, text=True, timeout=60)
    assert p.returncode == 15


def test_planted_config_in_any_letter_case_is_removed(proc):
    for name in ("claude.md", "Claude.local.MD", "agents.md", "Agents.Override.md"):
        (proc.dir / name).write_text("x")
    (proc.dir / ".Claude").mkdir()
    assert proc({"filed": False, "call_type": "empty"}) == 0
    seen = set((proc.out / "folder.txt").read_text().split())
    assert not {"claude.md", "Claude.local.MD", "agents.md", "Agents.Override.md", ".Claude"} & seen


def test_planted_config_in_a_subfolder_is_removed(proc):
    # Claude Code also loads CLAUDE.md from a subfolder it reads in: removed at any depth.
    for rel in ("analysis/CLAUDE.md", "frames/deep/Agents.MD", "analysis/.Claude/settings.json", "frames/.mcp.json"):
        (proc.dir / rel).parent.mkdir(parents=True, exist_ok=True)
        (proc.dir / rel).write_text("x")
    (proc.dir / "frames" / "00-10.jpg").write_text("x")
    assert proc({"filed": False, "call_type": "empty"}) == 0
    for rel in ("analysis/CLAUDE.md", "frames/deep/Agents.MD", "analysis/.Claude", "frames/.mcp.json"):
        assert not os.path.lexists(proc.dir / rel), rel
    assert (proc.dir / "frames" / "00-10.jpg").exists()
