import json
import os
import stat
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "pipeline"))


@pytest.fixture
def src(tmp_path, monkeypatch):
    import sources
    monkeypatch.setattr(sources, "WORK", str(tmp_path / "setup"))
    monkeypatch.setattr(sources, "ADDED", str(tmp_path / "setup" / "sources-added.json"))
    return sources


def test_add_args_per_cli(src):
    assert src.add_args("claude", "crm", ["npx", "-y", "@acme/crm"], env=["K=v"]) == \
        ["mcp", "add", "--scope", "user", "-e", "K=v", "crm", "--", "npx", "-y", "@acme/crm"]
    assert src.add_args("claude", "crm", url="https://x.example/mcp") == \
        ["mcp", "add", "--scope", "user", "--transport", "http", "crm", "https://x.example/mcp"]
    assert src.add_args("codex", "crm", ["/bin/crm", "--stdio"], env=["K=v"]) == \
        ["mcp", "add", "crm", "--env", "K=v", "--", "/bin/crm", "--stdio"]
    assert src.add_args("codex", "crm", url="https://x.example/mcp") == ["mcp", "add", "crm", "--url", "https://x.example/mcp"]


@pytest.mark.parametrize("name,command,url,env,bad", [
    ("crm", ["x"], None, (), False),
    ("my-notes_2", None, "https://a.example/mcp", (), False),
    ("local", None, "http://localhost:8080/mcp", (), False),
    ("", ["x"], None, (), True),
    ("a__b", ["x"], None, (), True),
    ("callrec", ["x"], None, (), True),
    ("-x", ["x"], None, (), True),
    ("crm", None, "http://evil.example/mcp", (), True),
    ("crm", None, "https://user:pw@a.example", (), True),
    ("crm", [], None, (), True),
    ("crm", ["x"], None, ("no-equals",), True),
])
def test_check(src, name, command, url, env, bad):
    assert bool(src.check(name, command, url, env)) == bad


def fake_cli(tmp_path, code=0, out=""):
    p = tmp_path / "fakecli"
    log = tmp_path / "cli.log"
    p.write_text(f"#!/bin/sh\necho \"$@\" >> {log}\necho '{out}' >&2\nexit {code}\n")
    p.chmod(0o755)
    return str(p), log


def test_add_records_without_secrets_and_remove(src, tmp_path, monkeypatch):
    prog, log = fake_cli(tmp_path)
    monkeypatch.setattr(src, "_cli", lambda c: (prog, dict(os.environ), "claude"))
    r = src.add("crm", ["npx", "-y", "@acme/crm"], env=["API_KEY=s3cret"], c={}, scan=False)
    assert r["ok"], r
    rows = json.load(open(src.ADDED))
    assert rows == [{"name": "crm", "how": "command", "ai": "claude", "target": "npx -y @acme/crm"}]
    assert "s3cret" not in open(src.ADDED).read()
    assert oct(os.stat(src.ADDED).st_mode & 0o777) == "0o600"
    assert "mcp add --scope user -e API_KEY=s3cret crm -- npx -y @acme/crm" in log.read_text()
    assert "already" in src.add("crm", ["x"], c={}, scan=False)["message"]
    assert src.remove("crm", c={})["ok"] and src.added() == []
    assert "mcp remove --scope user crm" in log.read_text()
    assert not src.remove("someone-elses", c={})["ok"]


def test_refused_add_hides_the_secret(src, tmp_path, monkeypatch):
    prog, _ = fake_cli(tmp_path, code=1, out="bad value s3cret for API_KEY")
    monkeypatch.setattr(src, "_cli", lambda c: (prog, dict(os.environ), "codex"))
    r = src.add("crm", ["x"], env=["API_KEY=s3cret"], c={}, scan=False)
    assert not r["ok"] and "s3cret" not in r["message"] and "…" in r["message"]
    assert src.added() == []


def test_test_command(src, tmp_path):
    prog = tmp_path / "notes.sh"
    prog.write_text("#!/bin/sh\npython3 -c 'import json,sys; d=json.load(sys.stdin); print(\"Met \" + d[\"people\"][0][\"name\"])'\n")
    prog.chmod(0o755)
    r = src.test_command({"briefCommand": str(prog)})
    assert r["ok"] and r["output"] == "Met Dana Cohen"
    prog.write_text("#!/bin/sh\necho oops >&2\nexit 3\n")
    r = src.test_command({"briefCommand": str(prog)})
    assert not r["ok"] and "exit code 3" in r["error"] and "oops" in r["error"]
    prog.write_text("#!/bin/sh\nsleep 5\n")
    r = src.test_command({"briefCommand": str(prog), "briefCommandSeconds": 1})
    assert not r["ok"] and "longer than 1 s" in r["error"]
    assert "No program" in src.test_command({})["error"]
    assert "can't run" in src.test_command({"briefCommand": str(tmp_path / "missing")})["error"]


def test_same_server(src):
    assert src.same("my_notes", "my-notes") and src.same("claude_ai_crm", "crm") and not src.same("crm2", "crm")
