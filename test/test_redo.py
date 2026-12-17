"""Redo a call's notes with another AI (pipeline/redo.py)."""
import json
import os
import stat
import sys

import pytest

FOLDER = "2026-12-07_1300_zoom-us"
PAGE = "1234567890abcdef1234567890abcdef"
TEAM = "https://www.notion.so/team-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"


@pytest.fixture
def redo():
    import redo
    return redo


@pytest.fixture
def conf(write_config):
    return write_config({"ownerName": "Alex", "notionCallsURL": TEAM})


def call(tmp_path, t="sales", files=None, filed=True):
    d = tmp_path / FOLDER
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"startedAt": "2026-12-07T13:00:00+02:00"}))
    (d / ".recorded").touch()
    (d / "transcript.md").write_text("**Alex:** hello\n**Maya:** secret plan\n")
    (d / ".transcript-labels.md").write_text("**Alex:** hello\n**Speaker 2:** secret plan\n")
    (d / "transcript.json").write_text("[]")
    (d / "explains.md").write_text("secret plan")
    (d / "summary.md").write_text("old summary")
    (d / "analysis").mkdir()
    (d / "analysis" / "summary.md").write_text("old summary")
    if filed:
        (d / "result.json").write_text(json.dumps({"filed": True, "call_type": t, "destination": "shared",
                                                   "notion_url": f"https://www.notion.so/Maya-{PAGE}"}))
        (d / ".filed").touch()
    for k, v in (files or {}).items():
        (d / k).write_text(v)
    return str(d)


@pytest.mark.parametrize("t,files,filed,why", [
    ("sales", {}, True, ""),
    ("personal", {}, True, "personal"),
    ("empty", {}, True, "personal and empty"),
    ("sales", {"personal.json": '["a remark"]'}, True, "personal remarks"),
    ("sales", {".personal-remarks.json": '[{"quote": "x"}]'}, True, "personal remarks"),
    ("sales", {".personal-decision": "omit"}, True, "sharing choice"),
    ("sales", {"personal.json": "[]"}, True, ""),
    ("sales", {".call-type": "personal"}, True, "personal"),
    ("sales", {}, False, "filed"),
])
def test_which_calls_can_be_redone(redo, conf, tmp_path, t, files, filed, why):
    got = redo.why_not(call(tmp_path, t, files, filed))
    assert (why in got) if why else got == ""


def test_the_copy_holds_only_what_the_owner_kept(redo, conf, tmp_path):
    d = call(tmp_path)
    w = str(tmp_path / "copy")
    redo.copy_inputs(d, w, "**Alex:** hello\n")
    assert open(os.path.join(w, "transcript.md")).read() == "**Alex:** hello\n"
    assert not os.path.exists(os.path.join(w, "transcript.json"))   # every word, the cut lines too
    assert not os.path.exists(os.path.join(w, "explains.md"))
    assert os.path.isfile(os.path.join(w, "meta.json"))
    assert os.listdir(os.path.join(w, "analysis")) == []
    redo.copy_inputs(d, w, "")   # nothing cut: the labelled transcript, as the first filing read it
    assert "Speaker 2" in open(os.path.join(w, "transcript.md")).read()
    assert os.path.isfile(os.path.join(w, "transcript.json"))


def test_settings_for_each_ai(redo):
    base = {"aiProvider": "claude", "localModel": "qwen", "localTaskModels": {"analysis": "x"},
            "localCloudTasks": ["analysis"], "webLookup": True, "openaiModel": "gpt-a"}
    o = redo.config_for(base, "openai", "gpt-b")
    assert o["aiProvider"] == "openai" and o["openaiModel"] == "gpt-b" and "localModel" not in o
    assert "localTaskModels" not in o and "localCloudTasks" not in o and o["webLookup"] is False
    assert redo.config_for(base, "local", "")["localModel"] == "qwen"
    assert redo.config_for(base, "claude", "opus")["aiProvider"] == "claude"
    with pytest.raises(ValueError):
        redo.config_for({}, "local", "")
    assert base["webLookup"] is True   # the owner's own settings are never changed


@pytest.mark.parametrize("m,ok", [("", True), ("gpt-5.2", True), ("qwen3:32b", True), ("a b", False),
                                  ("--model", False), ("x;rm", False)])
def test_model_names(redo, m, ok):
    assert redo.valid_model(m) is ok


FAKE = """#!{py}
import json, os, sys
open(os.environ["FAKE_ARGS"], "w").write(json.dumps({{"argv": sys.argv[1:], "model": os.environ.get("ANTHROPIC_MODEL", ""),
    "config": os.environ.get("CALLREC_CONFIG", ""), "cwd": os.getcwd()}}))
if os.environ.get("FAKE_FAIL"):
    print(json.dumps({{"result": "Usage limit reached"}})); sys.exit(1)
os.makedirs("analysis", exist_ok=True)
open("analysis/summary.md", "w").write("new summary")
open("analysis/done.json", "w").write("{{}}")
print(json.dumps({{"result": "done"}}))
"""


@pytest.fixture
def fake_claude(monkeypatch, tmp_path):
    exe = tmp_path / "claude"
    exe.write_text(FAKE.format(py=sys.executable))
    exe.chmod(exe.stat().st_mode | stat.S_IEXEC)
    import ai
    monkeypatch.setattr(ai, "path", lambda c: str(exe))
    args = tmp_path / "args.json"
    monkeypatch.setenv("FAKE_ARGS", str(args))
    return lambda: json.loads(args.read_text())


def test_run_writes_new_notes_in_a_copy_and_never_the_call(redo, conf, tmp_path, fake_claude, capsys):
    d = call(tmp_path)
    assert redo.run(redo.cfg.load(), d, "claude", "opus", "") == 0
    w = capsys.readouterr().out.strip()
    assert w == redo.work(d)
    assert open(os.path.join(w, "analysis", "summary.md")).read() == "new summary"
    assert open(os.path.join(d, "analysis", "summary.md")).read() == "old summary"
    got = fake_claude()
    assert got["model"] == "opus" and got["cwd"] == os.path.realpath(w) or got["cwd"] == w
    a = got["argv"]
    assert a[a.index("--tools") + 1] == "Read,Write,Edit,Glob,Grep"
    assert "--strict-mcp-config" in a and a[a.index("--mcp-config") + 1] == '{"mcpServers":{}}'
    assert not os.path.exists(got["config"])   # the session's settings copy is gone after
    assert oct(os.stat(redo.root()).st_mode & 0o777) == "0o700"


def test_run_refuses_and_fails_plainly(redo, conf, tmp_path, fake_claude, capsys, monkeypatch):
    d = call(tmp_path, "personal")
    assert redo.run(redo.cfg.load(), d, "claude", "", "") == redo.EXIT_REFUSED
    assert "refused" in capsys.readouterr().out
    d2 = tmp_path / "other"
    d2.mkdir()
    d = call(d2)
    assert redo.run(redo.cfg.load(), d, "gemini", "", "") == redo.EXIT_REFUSED
    assert redo.run(redo.cfg.load(), d, "claude", "--x", "") == redo.EXIT_REFUSED
    open(os.path.join(d, ".lock"), "w").close()
    assert redo.run(redo.cfg.load(), d, "claude", "", "") == redo.EXIT_BUSY
    os.remove(os.path.join(d, ".lock"))
    capsys.readouterr()
    monkeypatch.setenv("FAKE_FAIL", "1")
    assert redo.run(redo.cfg.load(), d, "claude", "", "") == redo.EXIT_FAILED
    assert "Usage limit reached" in capsys.readouterr().out


def test_keep_files_the_call_again_and_retires_its_page(redo, conf, tmp_path, fake_claude, capsys):
    d = call(tmp_path, files={".call-type": "sales", ".notion-page": PAGE, "notes.json": "{}", "feedback.md": "old"})
    assert redo.keep(redo.cfg.load(), d) == redo.EXIT_REFUSED   # nothing redone yet
    assert redo.run(redo.cfg.load(), d, "claude", "", "") == 0
    assert redo.keep(redo.cfg.load(), d, "claude") == redo.EXIT_FILE_AGAIN
    assert open(os.path.join(d, "analysis", "summary.md")).read() == "new summary"
    assert os.path.isfile(os.path.join(d, "analysis", "done.json"))
    for gone in (".filed", "result.json", "summary.md", "notes.json", "feedback.md", ".notion-page"):
        assert not os.path.exists(os.path.join(d, gone)), gone
    assert open(os.path.join(d, ".superseded-page")).read().strip() == PAGE
    assert open(os.path.join(d, ".call-type")).read() == "sales"   # the type stays
    assert "Speaker 2" in open(os.path.join(d, "transcript.md")).read()   # labels back for the sessions
    assert not os.path.exists(redo.work(d))
    assert "notes redone with claude" in open(os.path.join(d, "pipeline.log")).read()


def test_keep_waits_for_a_filing(redo, conf, tmp_path, fake_claude, monkeypatch):
    d = call(tmp_path)
    assert redo.run(redo.cfg.load(), d, "claude", "", "") == 0
    import refile
    monkeypatch.setattr(refile, "lock", lambda d: None)
    assert redo.keep(redo.cfg.load(), d) == redo.EXIT_BUSY
    assert os.path.exists(os.path.join(d, ".filed"))


CUT_CALL = {
    "transcript.md": "[00:01] **Alex:** hello there\n\n[00:20] **Maya:** the merger is in March\n\n[00:40] **Alex:** good to know\n",
    "audio_analysis.md": ("# Audio\n\n- 00:22 Maya replied after **3.0 s** (long silence) to: \"hello there\"\n"
                          "- 00:41 Alex replied after **0.2 s** (quick reply) to: \"the merger is in March\"\n"
                          "- 00:25 **Maya** started while **Alex** was still talking (0.5 s overlap): \"is in\"\n"
                          "Speaking time: Alex 60%, Maya 40%\n"),
    "frames/index.md": ("3 frames\n\n- 00-05.jpg\n- 00-25.jpg\n- 00-45.jpg\n\n## Who is talking\n\n"
                        "- Maya: **Speaker 2** saying \"the merger is in March\"\n- Alex: **Speaker 1** saying \"good to know\"\n"),
    "frames/00-05.jpg": "a", "frames/00-25.jpg": "b", "frames/00-45.jpg": "c",
}


def cut_call(tmp_path):
    d = call(tmp_path)
    os.makedirs(os.path.join(d, "frames"))
    for k, v in CUT_CALL.items():
        open(os.path.join(d, k), "w").write(v)
    return d


def test_a_cut_line_is_nowhere_in_the_copy(redo, conf, tmp_path):
    d = cut_call(tmp_path)
    w = str(tmp_path / "copy")
    kept = "[00:01] **Alex:** hello there\n\n[00:40] **Alex:** good to know\n"
    redo.copy_inputs(d, w, kept)
    for root, _, files in os.walk(w):
        for f in files:
            body = open(os.path.join(root, f), encoding="utf-8", errors="replace").read()
            assert "merger" not in body and "is in" not in body, f
    assert sorted(os.listdir(os.path.join(w, "frames"))) == ["00-05.jpg", "00-45.jpg", "index.md"]
    a = open(os.path.join(w, "audio_analysis.md")).read()
    assert "Speaking time" in a and "hello there" not in a and '"' not in a   # 00:22 is in the cut line's time
    index = open(os.path.join(w, "frames", "index.md")).read()
    assert "Alex: **Speaker 1** saying [quote left out]" in index and '"' not in index
    assert open(os.path.join(w, ".call-type")).read().strip() == "sales"   # filed as: not guessed again
    assert os.path.exists(os.path.join(w, redo.CUT))
    redo.copy_inputs(d, w, "")   # nothing cut: all of it, as it is
    assert "merger" in open(os.path.join(w, "audio_analysis.md")).read()
    assert len(os.listdir(os.path.join(w, "frames"))) == 4 and not os.path.exists(os.path.join(w, redo.CUT))


def test_keep_sends_the_new_notes_everywhere_again_and_keeps_names(redo, conf, tmp_path, fake_claude, capsys):
    d = call(tmp_path, files={".delivered.json": json.dumps({"notes": {"type": "folder", "ok": True, "where": "/x.md"},
                                                            "crm": {"type": "webhook", "ok": True}}),
                              "keyframes.json": "[]", ".claude_started": "", ".deliver-failed-1": ""})
    json.dump({"Speaker 2": "Maya"}, open(os.path.join(d, "analysis", "speakers.json"), "w"))
    assert redo.run(redo.cfg.load(), d, "claude", "", "**Alex:** hello\n") == 0   # cut: no labels to name
    assert json.load(open(os.path.join(redo.work(d), "analysis", "speakers.json"))) == {}
    assert redo.keep(redo.cfg.load(), d) == redo.EXIT_FILE_AGAIN
    st = json.load(open(os.path.join(d, ".delivered.json")))
    assert all(v["ok"] is False and v["sent"] is True for v in st.values())
    assert open(os.path.join(d, ".redone")).read().strip() == "1"
    assert open(os.path.join(d, ".call-type")).read().strip() == "sales"   # filed again as the same type
    assert json.load(open(os.path.join(d, "analysis", "speakers.json"))) == {"Speaker 2": "Maya"}
    for gone in ("keyframes.json", ".claude_started", ".deliver-failed-1", ".analysis-redo"):
        assert not os.path.exists(os.path.join(d, gone)), gone


def test_redo_tokens_count_and_old_copies_go(redo, conf, tmp_path, fake_claude, capsys):
    d = call(tmp_path, files={"result.json": json.dumps({"filed": True, "call_type": "sales", "duplicate": True})})
    assert "copy of another" in redo.why_not(d)
    d = call(tmp_path / "x" if os.makedirs(tmp_path / "x") is None else None)
    assert redo.run(redo.cfg.load(), d, "claude", "", "") == 0
    assert "redo" in open(os.path.join(d, "pipeline.log")).read()
    old = os.path.join(redo.root(), "2026-01-01_0900_old")
    os.makedirs(old)
    os.utime(old, (1, 1))
    redo.discard(d)
    assert not os.path.exists(old) and not os.path.exists(redo.work(d))


def test_stills_after_a_cut_last_line_stay_out(redo, conf, tmp_path):
    d = cut_call(tmp_path)
    open(os.path.join(d, "frames", "14-30.jpg"), "w").write("d")
    w = str(tmp_path / "copy")
    redo.copy_inputs(d, w, "[00:01] **Alex:** hello there\n\n[00:20] **Maya:** the merger is in March\n")
    assert "14-30.jpg" not in os.listdir(os.path.join(w, "frames")) and "00-45.jpg" not in os.listdir(os.path.join(w, "frames"))


def test_the_session_can_be_stopped_with_sigterm(redo, conf, tmp_path, monkeypatch, capsys):
    """Stop reaches the session itself (not only by SIGKILL after a wait)."""
    import ai
    exe = tmp_path / "claude"
    exe.write_text(f"#!{sys.executable}\nimport os, signal, sys\n"
                   "blocked = signal.SIGTERM in signal.pthread_sigmask(signal.SIG_BLOCK, set())\n"
                   "print(blocked); sys.exit(0)\n")
    exe.chmod(0o755)
    monkeypatch.setattr(ai, "path", lambda c: str(exe))
    d = call(tmp_path)
    redo.run(redo.cfg.load(), d, "claude", "", "")
    assert open(os.path.join(redo.work(d), "output.json")).read().strip() == "False"


def test_scrub_keeps_talk_time_rows_and_drops_quotes_over_two_lines(redo):
    text = ('| Speaker | Share | Longest turn |\n| Maya | 40% | 00:20 |\n'
            '- 00:50 Alex replied to: "first part\nsecond part"\n- after\n')
    out = redo.scrub(text, [(15, 30)])
    assert "| Maya | 40% | (left out) |" in out and "second part" not in out and "- after" in out
