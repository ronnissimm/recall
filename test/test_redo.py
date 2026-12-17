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
