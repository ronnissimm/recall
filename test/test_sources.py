import json
import os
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
        ["mcp", "add", "--scope", "user", "crm", "-e", "K=v", "--", "npx", "-y", "@acme/crm"]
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
    ("crm\n", ["x"], None, (), True),
    ("crm", None, "https://a.example/mcp\n", (), True),
    ("crm", ["x"], None, ("K=v\nX=y",), True),
])
def test_check(src, name, command, url, env, bad):
    assert bool(src.check(name, command, url, env)) == bad


def fake_cli(tmp_path, code=0, out="", exists=False):
    p = tmp_path / "fakecli"
    log = tmp_path / "cli.log"
    # `mcp get`: no such server (exit 1), unless `exists`.
    p.write_text(f"#!/bin/sh\necho \"$@\" >> {log}\nif [ \"$2\" = get ]; then exit {0 if exists else 1}; fi\n"
                 f"echo '{out}' >&2\nexit {code}\n")
    p.chmod(0o755)
    return str(p), log


def test_add_records_without_secrets_and_remove(src, tmp_path, monkeypatch):
    prog, log = fake_cli(tmp_path)
    monkeypatch.setattr(src, "_cli", lambda c, kind=None: (prog, dict(os.environ), "claude"))
    r = src.add("crm", ["npx", "-y", "@acme/crm"], env=["API_KEY=s3cret"], c={}, scan=False)
    assert r["ok"], r
    rows = json.load(open(src.ADDED))
    assert rows == [{"name": "crm", "how": "command", "ai": "claude", "target": "npx …"}]
    assert "s3cret" not in open(src.ADDED).read()
    assert oct(os.stat(src.ADDED).st_mode & 0o777) == "0o600"
    assert "mcp add --scope user crm -e API_KEY=s3cret -- npx -y @acme/crm" in log.read_text()
    assert "already" in src.add("crm", ["x"], c={}, scan=False)["message"]
    assert src.remove("crm", c={})["ok"] and src.added() == []
    assert "mcp remove --scope user crm" in log.read_text()
    assert not src.remove("someone-elses", c={})["ok"]


def test_refused_add_hides_the_secret(src, tmp_path, monkeypatch):
    prog, _ = fake_cli(tmp_path, code=1, out="bad value s3cret for API_KEY")
    monkeypatch.setattr(src, "_cli", lambda c, kind=None: (prog, dict(os.environ), "codex"))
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


def test_add_refuses_a_server_added_another_way(src, tmp_path, monkeypatch):
    prog, log = fake_cli(tmp_path, exists=True)
    monkeypatch.setattr(src, "_cli", lambda c, kind=None: (prog, dict(os.environ), "codex"))
    assert "already has" in src.add("crm", ["x"], c={}, scan=False)["message"]
    assert "mcp add" not in log.read_text() and src.added() == []


def test_remove_uses_the_cli_it_was_added_to(src, tmp_path, monkeypatch):
    prog, log = fake_cli(tmp_path, code=1, out='No MCP server named "crm" in user scope')
    seen = []
    monkeypatch.setattr(src, "_cli", lambda c, kind=None: seen.append(kind) or (prog, dict(os.environ), kind))
    src._save([{"name": "crm", "how": "command", "ai": "codex", "target": "x"}])
    # Already gone from the CLI (removed by hand): the row goes too.
    assert src.remove("crm", c={})["ok"] and src.added() == [] and seen == ["codex"]
    monkeypatch.setattr(src, "_cli", lambda c, kind=None: None)
    src._save([{"name": "crm", "how": "command", "ai": "codex", "target": "x"}])
    assert not src.remove("crm", c={})["ok"] and src.added()


def test_short_secret_hides_the_cli_words(src, tmp_path, monkeypatch):
    prog, _ = fake_cli(tmp_path, code=1, out="flag 1 is bad")
    monkeypatch.setattr(src, "_cli", lambda c, kind=None: (prog, dict(os.environ), "claude"))
    r = src.add("crm", ["x"], env=["DEBUG=1"], c={}, scan=False)
    assert not r["ok"] and "flag" not in r["message"]


def test_target_keeps_keys_out(src):
    assert src.target(["npx", "srv", "--api-key", "sk-1"], None) == "npx …"
    assert src.target(None, "https://h.example/mcp?key=abc") == "https://h.example/mcp"


def test_keys_can_come_on_stdin_not_the_command_line(src, monkeypatch, capsys):
    """The app gives API keys on the script's input: its command line is readable by any program on
    the Mac for as long as it runs (and it runs while the new server's tools are looked for)."""
    import io
    got = {}
    monkeypatch.setattr(src, "add", lambda name, command, url, env: got.update(name=name, command=command, env=env) or {"ok": True})
    monkeypatch.setattr(sys, "stdin", io.StringIO("API_KEY=s3cret\n\n  OTHER=two words \n"))
    assert src.main(["add", "crm", "--command", "npx -y @acme/crm", "--env", "A=1", "--env-stdin"]) == 0
    assert got == {"name": "crm", "command": ["npx", "-y", "@acme/crm"], "env": ["A=1", "API_KEY=s3cret", "OTHER=two words"]}
    capsys.readouterr()
    swift = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "CallRecorder", "OwnSources.swift")).read()
    assert '"--env-stdin"' in swift and '"--env", e' not in swift
