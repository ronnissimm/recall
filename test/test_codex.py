"""OpenAI (Codex) in place of Claude: ai.py's choice, codex_shim.py's translation of Claude-style
settings, and callrec_mcp.py's file and search rules.

The end-to-end tests at the bottom run a real `codex` against a stand-in model server
(codex_mock_server.py): set CODEX_TEST_BIN to a codex binary to run them (skipped otherwise).
"""
import json
import os
import re
import shlex
import socket
import subprocess
import sys
import time

import pytest

from conftest import HERE, PIPELINE

import ai
import callrec_mcp
import codex_shim
import session_settings


@pytest.fixture
def fake_codex(tmp_path, monkeypatch):
    """A `codex` that answers `features list` and `mcp list --json` like the real one."""
    servers = [{"name": "notion", "enabled": True, "transport": {"type": "streamable_http", "url": "https://mcp.notion.com/mcp"},
                "auth_status": "o_auth"},
               {"name": "gcal", "enabled": True, "transport": {"type": "streamable_http", "url": "https://calendarmcp.googleapis.com/mcp/v1"},
                "auth_status": "not_logged_in"},
               {"name": "my-crm", "enabled": True, "transport": {"type": "stdio", "command": "crm-mcp", "args": ["--x"], "env": {}},
                "auth_status": "unsupported"}]
    p = tmp_path / "codex"
    p.write_text("#!/bin/sh\n"
                 'if [ "$1 $2" = "features list" ]; then printf "shell_tool  stable  true\\nhooks  stable  true\\napps  stable  true\\nview_image  stable  true\\n"; exit 0; fi\n'
                 f"if [ \"$1 $2\" = \"mcp list\" ]; then cat <<'EOF'\n{json.dumps(servers)}\nEOF\nexit 0; fi\n"
                 "exit 0\n")
    p.chmod(0o755)
    monkeypatch.setenv("CALLREC_CODEX", str(p))
    monkeypatch.setenv("CODEX_HOME", str(tmp_path / "codex-home"))
    return str(p)


# ---- ai.py ------------------------------------------------------------------------------------

def test_provider_follows_the_choice_then_what_is_installed(fake_codex, monkeypatch):
    monkeypatch.setattr(ai, "claude_code", lambda c: "")
    assert ai.provider({}) == "openai"   # only Codex here
    assert ai.provider({"aiProvider": "claude"}) == "claude"
    monkeypatch.setattr(ai, "claude_code", lambda c: "/bin/claude")
    assert ai.provider({}) == "claude"   # both: Claude Code until the owner picks
    assert ai.provider({"aiProvider": "openai"}) == "openai"
    assert ai.installed({}) == {"claude": True, "openai": True}
    assert ai.name({"aiProvider": "openai"}) == "Codex" and ai.cli({"aiProvider": "claude"}) == "Claude Code"


def test_path_is_the_shim_for_openai(fake_codex):
    assert ai.path({"aiProvider": "openai"}) == ai.SHIM
    assert os.access(ai.SHIM, os.X_OK)


def test_cfg_check_knows_the_keys():
    import cfg
    assert not cfg.check({"aiProvider": "openai", "codexPath": "/x/codex", "openaiModel": "gpt-5"})
    assert any("aiProvider" in p for p in cfg.check({"aiProvider": "gpt"}))


# ---- codex_shim.py: the translation -----------------------------------------------------------

def plan_for(settings_obj, extra=(), env_strict=False, monkeypatch=None):
    o = codex_shim.parse(["-p", "x", "--settings", json.dumps(settings_obj), *extra])
    servers = codex_shim.user_servers(codex_shim.codex_path(), codex_shim.codex_env(codex_shim.codex_path()))
    return codex_shim.plan(o, servers, "/calls/c1", False), servers


def test_filing_settings_translate(fake_codex):
    s = session_settings.settings("calls/c1", "/py", "/p/notion_guard.py", ["mcp__my-crm__search_people"])
    p, servers = plan_for(s)
    assert p["use"]["notion"] >= {"notion-fetch", "notion-create-pages"}
    assert p["use"]["gcal"] == {"list_calendars", "list_events", "search_events", "get_event"}
    assert p["use"]["my-crm"] == {"search_people"}
    f = p["files"]
    assert f["read"] == ["/calls/c1/**"] and f["write"] == [f"/calls/c1/{x}" for x in session_settings.FILING_WRITES]
    assert "/calls/c1/.filed" in f["deny_write"] and "/calls/c1/.voices.json" in f["deny_read"]
    assert set(f["tools"]) >= {"read_file", "write_file", "edit_file"} and "web_search" not in f["tools"]
    assert "run_command" not in f["tools"]   # Bash is denied
    pre = {h["matcher"]: h["hooks"][0]["command"] for h in p["hooks"]["PreToolUse"]}
    rx = r"^mcp__notion__notion[-_.]create[-_.]pages$"
    assert rx in pre and "hook_gate.py" in pre[rx]   # a guard that fails or hangs refuses
    assert pre[codex_shim.RESOURCE_TOOLS].endswith("exit 2")   # Codex's resource tools are never usable
    post = {h["matcher"]: h["hooks"][0]["command"] for h in p["hooks"]["PostToolUse"]}
    assert r"^mcp__notion__notion[-_.]fetch$" in post and "exit 2" not in post[r"^mcp__notion__notion[-_.]fetch$"]
    assert f["hooks"]["Read"]   # session_wait.py runs in callrec_mcp


def test_an_mcp_tool_named_otherwise_is_refused(fake_codex):
    """L5: a guard is attached by name; a name Codex spells another way must not run unguarded."""
    s = session_settings.settings("calls/c1", "/py", "/p/notion_guard.py", ["mcp__my-crm__search_people"])
    p, _ = plan_for(s)
    last = p["hooks"]["PreToolUse"][-1]
    assert last["matcher"] == "^mcp__"
    cmd = shlex.split(last["hooks"][0]["command"].split(" || ")[0])
    assert cmd[-2] == "--only"
    run = lambda name: subprocess.run(cmd, input=json.dumps({"tool_name": name}), capture_output=True, text=True).returncode
    for ok in ("mcp__notion__notion-create-pages", "mcp__notion__notion_create_pages", "mcp__my_crm__search_people",
               "mcp__callrec__read_file", "mcp__gcal__list_events"):
        assert run(ok) == 0, ok
    for bad in ("mcp__notion__notion-create-pages-v2", "mcp__notion2__notion-create-pages", "mcp__notion__notion-move-pages",
                "mcp__notion__notion_create_pag", "mcp__callrec__run_command"):
        assert run(bad) == 2, bad
    assert subprocess.run(cmd, input="not json", capture_output=True, text=True).returncode == 2
    # A conversation (the owner approves each call) and a session with no guard get no such hook.
    assert not any(h["matcher"] == "^mcp__" for h in codex_shim.plan(codex_shim.parse(["--settings", json.dumps(s)]),
                                                                      _servers(), "/calls/c1", True)["hooks"]["PreToolUse"])


def _servers():
    return codex_shim.user_servers(codex_shim.codex_path(), codex_shim.codex_env(codex_shim.codex_path()))


def test_analysis_settings_translate(fake_codex):
    s = session_settings.analysis_settings("calls/c1", "/py", "/p/session_wait.py", "", True)
    p, _ = plan_for(s, ["--tools", session_settings.analysis_tools(True), "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}'])
    assert p["use"] == {}   # no MCP servers at all
    assert "web_search" in p["files"]["tools"] and p["files"]["hooks"]["WebSearch"]
    assert p["files"]["write"] == ["/calls/c1/analysis/**"]
    s = session_settings.analysis_settings("calls/c1", "/py", "/p/session_wait.py", "", False)
    p, _ = plan_for(s, ["--tools", session_settings.analysis_tools(False), "--strict-mcp-config"])
    assert "web_search" not in p["files"]["tools"]


def test_no_tools_means_none(fake_codex):
    o = codex_shim.parse(["-p", "x", "--tools", "", "--strict-mcp-config", "--max-turns", "1"])
    p = codex_shim.plan(o, {}, "/w", False)
    assert p["files"]["tools"] == [] and p["use"] == {}
    assert p["hooks"] == {"PreToolUse": [{"matcher": codex_shim.RESOURCE_TOOLS, "hooks": [{"type": "command", "command": 'echo "Not available here." >&2; exit 2', "timeout": 600}]}]}


def test_allowed_tools_load_only_their_servers(fake_codex):
    o = codex_shim.parse(["-p", "x", "--settings", json.dumps({"permissions": {"allow": ["mcp__claude_ai_Notion__notion-search"], "deny": ["Bash"]}}),
                          "--allowedTools", "mcp__claude_ai_Gmail__search_threads,mcp__my_crm__get_deal"])
    servers = codex_shim.user_servers(codex_shim.codex_path(), codex_shim.codex_env(codex_shim.codex_path()))
    p = codex_shim.plan(o, servers, "/w", False)
    # No Gmail server in Codex: that tool simply isn't there. "my_crm" is how Codex shows "my-crm".
    assert p["use"] == {"notion": {"notion-search"}, "my-crm": {"get_deal"}}
    t = codex_shim.server_tables(p, servers, "/spec")
    assert t["notion"]["enabled_tools"] == ["notion-search", "notion_search"]
    assert t["notion"]["default_tools_approval_mode"] == "approve" and "callrec" not in t
    assert "gcal" not in t
    # In a conversation the owner's other servers stay, every call asked about (as Claude Code does).
    t = codex_shim.server_tables(p, servers, "/spec", interactive=True)
    assert t["gcal"]["default_tools_approval_mode"] == "prompt" and t["gcal"]["url"].startswith("https://calendarmcp")
    assert t["notion"]["default_tools_approval_mode"] == "approve"
    o = codex_shim.parse(["--settings", json.dumps({"permissions": {"deny": ["mcp__claude_ai_Google_Calendar", "mcp__my_crm__del"]}})])
    p = codex_shim.plan(o, servers, "/w", True)
    t = codex_shim.server_tables(p, servers, "/spec", interactive=True)
    assert t["gcal"]["enabled"] is False and t["my-crm"]["disabled_tools"] == ["del"]
    servers["my-crm"]["tools"] = {"del": {"approval_mode": "approve"}, "get": {"approval_mode": "approve"}}
    t = codex_shim.server_tables(p, servers, "/spec", interactive=True)
    assert t["my-crm"]["tools"] == {"del": {"approval_mode": "prompt"}, "get": {"approval_mode": "prompt"}}
    for name in ("apply_patch", "mcp__codex_tui__read_thread", "list_mcp_resources",
                 # Codex 0.177's questions and messages to the owner, however a hook is given the name
                 "message_user", "message_user__request_user_input", "message_user.request_user_input",
                 "request_user_input", "message_user__send_message_to_user_async", "send_message_to_user_async"):
        assert re.match(codex_shim.RESOURCE_TOOLS, name), name
    for name in ("mcp__callrec__read_file", "mcp__message_user__x", "message_users", "request_user_input_x"):
        assert not re.match(codex_shim.RESOURCE_TOOLS, name), name


def test_ci_runs_the_codex_the_guards_were_tested_with():
    ci = open(os.path.join(os.path.dirname(HERE), ".github", "workflows", "ci.yml")).read()
    pins = re.findall(r"@openai/codex(@[\w.^~-]+)?", ci)
    assert pins == ["@%d.%d" % codex_shim.TESTED_TO], pins
    assert codex_shim.TESTED_TO >= codex_shim.REWRITES_FROM


def test_a_codex_newer_than_the_tested_one_is_noted_once(capsys):
    newer = (codex_shim.TESTED_TO[0], codex_shim.TESTED_TO[1] + 1)
    assert codex_shim.note_newer(codex_shim.TESTED_TO) == "" and codex_shim.note_newer(None) == ""
    assert not os.path.exists(codex_shim.newer_file()) and capsys.readouterr().err == ""
    line = codex_shim.note_newer(newer)
    assert "%d.%d" % newer in line and "%d.%d" % codex_shim.TESTED_TO in line and line in capsys.readouterr().err
    assert json.load(open(codex_shim.newer_file()))["version"] == "%d.%d" % newer
    assert codex_shim.note_newer(newer) == "" and capsys.readouterr().err == ""   # once per version
    assert codex_shim.note_newer((newer[0], newer[1] + 1))                        # the next one is said again
    assert codex_shim.note_newer(codex_shim.TESTED_TO) == "" and not os.path.exists(codex_shim.newer_file())


def test_hooks_without_a_gate_outlast_a_stalled_machine():
    # Codex drops a hook that is still running at its timeout and runs the call: the gated guards
    # stop themselves first (60 s), but only once Python is up, so every hook gets a long limit from Codex.
    assert codex_shim.REFUSE_BUILTINS["hooks"][0]["timeout"] >= 600
    assert codex_shim.only_known(["mcp__a__b"])["hooks"][0]["timeout"] >= 600
    s = session_settings.settings("calls/c1", sys.executable, os.path.join(PIPELINE, "notion_guard.py"))
    p = codex_shim.plan(codex_shim.parse(["-p", "x", "--settings", json.dumps(s)]), {}, "/calls/c1", False)
    for h in p["hooks"]["PreToolUse"]:
        for x in h["hooks"]:
            assert x["timeout"] >= 600 and x["timeout"] >= codex_shim.PRE_GUARD_TIMEOUT + 30, x   # gated or not


def test_a_server_the_owner_turned_off_stays_off(fake_codex):
    o = codex_shim.parse(["-p", "x", "--allowedTools", "mcp__my_crm__get_deal"])
    servers = codex_shim.user_servers(codex_shim.codex_path(), codex_shim.codex_env(codex_shim.codex_path()))
    servers["my-crm"]["_enabled"] = False
    assert codex_shim.plan(o, servers, "/w", False)["use"] == {}


def test_the_search_session_refuses_builtins(fake_codex, monkeypatch):
    o = codex_shim.parse(["-p", "x", "--settings", json.dumps(session_settings.analysis_settings("calls/c1", "/py", "/p/w.py", "", True)),
                          "--tools", session_settings.analysis_tools(True), "--strict-mcp-config"])
    import tempfile
    with tempfile.TemporaryDirectory() as w:
        codex_shim.build(o, codex_shim.codex_path(), {}, False, w)
        argv = json.load(open(os.path.join(w, "spec.json")))["search"]["argv"]
    assert "--dangerously-bypass-hook-trust" in argv and 'sandbox_mode="read-only"' in argv
    assert any(a.startswith("hooks=") and "apply_patch" in a for a in argv)


def test_disallowed_tools_are_denied(fake_codex):
    o = codex_shim.parse(["-p", "x", "--allowedTools", "mcp__my_crm__get_deal,mcp__my_crm__del", "--disallowedTools", "mcp__my_crm__del"])
    servers = codex_shim.user_servers(codex_shim.codex_path(), codex_shim.codex_env(codex_shim.codex_path()))
    assert codex_shim.plan(o, servers, "/w", False)["use"] == {"my-crm": {"get_deal"}}


def test_connector_needs_its_exact_host():
    assert codex_shim.connector_server("Notion", {"x": {"url": "https://mcp.notion.com/mcp"}}) == "x"
    assert codex_shim.connector_server("Notion", {"notion": {"url": "https://mcp.notion.com.evil.io/mcp"}}) is None


def test_mcp_list_leaves_out_what_it_cannot_tell(fake_codex, capsys, monkeypatch):
    codex = codex_shim.codex_path()
    assert codex_shim.mcp_list(codex, codex_shim.codex_env(codex)) == 0
    out = capsys.readouterr().out
    assert "claude.ai Notion: https://mcp.notion.com/mcp - ✓ Connected" in out
    assert "claude.ai Google Calendar: https://calendarmcp.googleapis.com/mcp/v1 - ✗ Needs authentication" in out
    assert "claude.ai Gmail: (not added to Codex) - ✗ Not connected" in out
    monkeypatch.setattr(codex_shim, "user_servers", lambda *a: {"n": {"url": "https://mcp.notion.com/mcp", "_auth": None}})
    codex_shim.mcp_list(codex, {})
    assert "claude.ai Notion" not in capsys.readouterr().out   # unknown: no line, not "not connected"


def test_hook_gate_fails_closed(tmp_path):
    gate = [sys.executable, "-I", os.path.join(PIPELINE, "hook_gate.py")]
    run = lambda secs, cmd: subprocess.run([*gate, secs, cmd], input="{}", capture_output=True, text=True)
    assert run("5", "cat").returncode == 0 and run("5", "cat").stdout == ""   # nothing said: nothing passed on
    assert run("5", "exit 1").returncode == 2
    assert run("0.3", "sleep 5").returncode == 2


def test_hook_gate_gives_the_guard_its_own_names(tmp_path):
    names = tmp_path / "names.json"
    names.write_text(json.dumps({"mcp__my_gmail__create_draft": "mcp__claude_ai_Gmail__create_draft"}))
    echo = shlex.join([sys.executable, "-c", "import json, sys; print(json.dumps({'hookSpecificOutput': {'hookEventName': "
                       "'PreToolUse', 'permissionDecision': 'allow', 'updatedInput': json.load(sys.stdin)}}))"])
    gate = [sys.executable, "-I", os.path.join(PIPELINE, "hook_gate.py"), "--names", str(names), "5", echo]
    run = lambda ev: subprocess.run(gate, input=json.dumps(ev), capture_output=True, text=True)
    seen = lambda r: json.loads(r.stdout)["hookSpecificOutput"]["updatedInput"]
    r = run({"tool_name": "mcp__My_Gmail__create_draft", "tool_input": {"a": 1}})
    assert r.returncode == 0 and seen(r) == {"tool_name": "mcp__claude_ai_Gmail__create_draft", "tool_input": {"a": 1}}
    assert seen(run({"tool_name": "mcp__other__x"})) == {"tool_name": "mcp__other__x"}   # passed on as given
    names.write_text("not json")
    assert run({"tool_name": "mcp__my_gmail__create_draft"}).returncode == 2   # unreadable: refused


def test_hook_gate_passes_on_only_what_codex_takes():
    # Codex drops a hook output it doesn't take, and then runs the call with the model's input.
    import hook_gate
    allow = {"hookEventName": "PreToolUse", "permissionDecision": "allow", "updatedInput": {"to": ["a@b.co"]}}
    ok = lambda o, must=False: hook_gate.passed_on(json.dumps(o).encode(), must)
    assert ok({"hookSpecificOutput": allow, "suppressOutput": True}) == ({"hookSpecificOutput": allow}, "")
    assert ok({"hookSpecificOutput": {**allow, "additionalContext": "x"}})[0] == {"hookSpecificOutput": allow}
    assert ok({"hookSpecificOutput": {**allow, "updatedInput": "x"}})[0] is None
    assert ok({"hookSpecificOutput": {"permissionDecision": "ask"}})[0] is None
    assert ok({"hookSpecificOutput": {"permissionDecision": "deny", "permissionDecisionReason": "no"}}) == (None, "no")
    assert ok({"decision": "block", "reason": "no"}) == (None, "no")
    assert hook_gate.passed_on(b"not json", False)[0] is None and hook_gate.passed_on(b"not json", False)[1]
    assert hook_gate.passed_on(b"", False) == (None, "") and hook_gate.passed_on(b"", True)[1]   # --must-allow: silence refuses
    assert ok({}, True)[1] and ok({}) == (None, "")


def every_matcher(p):
    return [h["matcher"] for hs in p["hooks"].values() for h in hs]


def test_a_guard_on_every_tool_covers_every_mcp_tool(fake_codex):
    # Claude Code's ".*": on Codex every MCP tool, callrec's file tools by their Claude names, and
    # only Rust-regex matchers (Codex skips one that doesn't compile, and the call would run unguarded).
    hook = [{"type": "command", "command": "guard"}]
    s = session_settings.lookup_only([], hooks={"PreToolUse": [{"matcher": ".*", "hooks": hook}]})
    s["permissions"]["allow"] += ["Read(//tmp/x/**)"]
    s["permissions"]["deny"] = [d for d in s["permissions"]["deny"] if d not in ("Read", "Glob", "Grep")]
    o = codex_shim.parse(["-p", "x", "--settings", json.dumps(s), "--allowedTools", "mcp__claude_ai_Notion__notion-fetch"])
    p = codex_shim.plan(o, codex_shim.user_servers(fake_codex, {}), "/tmp/x", False, "/tmp/names.json")
    guarded = [h for h in p["hooks"]["PreToolUse"] if any("guard" in x["command"] and "--names" in x["command"] for x in h["hooks"])]
    assert [h["matcher"] for h in guarded] == ["^mcp__"]
    assert p["names"]["mcp__notion__notion_fetch"] == "mcp__claude_ai_Notion__notion-fetch"
    assert p["names"]["mcp__callrec__read_file"] == "Read"
    assert not any(x in m for m in every_matcher(p) for x in ("(?=", "(?!", "(?<"))


def test_stream_json_names_tools_as_the_caller_does():
    p = {"names": {"mcp__my_gmail__create_draft": "mcp__claude_ai_Gmail__create_draft"}, "use": {"my-gmail": {"create_draft"}},
         "servers": {"my-gmail": {"_auth": "o_auth"}}}
    out = "\n".join(json.dumps(x) for x in (
        {"type": "item.completed", "item": {"id": "item_1", "type": "mcp_tool_call", "server": "my-gmail", "tool": "create_draft",
                                            "arguments": {"to": ["a@b.co"]}, "result": {"content": [{"type": "text", "text": "ok"}]},
                                            "error": None, "status": "completed"}},
        {"type": "item.completed", "item": {"id": "item_2", "type": "mcp_tool_call", "server": "my-gmail", "tool": "create_draft",
                                            "arguments": {}, "result": None, "error": {"message": "refused"}, "status": "failed"}},
        {"type": "item.completed", "item": {"id": "item_3", "type": "agent_message", "text": "done"}}))
    lines = list(codex_shim.stream_json(out, p, "done", False, [], "t1"))
    assert lines[0]["subtype"] == "init" and lines[0]["mcp_servers"] == [{"name": "my-gmail", "status": "connected"}]
    use, res = lines[1]["message"]["content"][0], lines[2]["message"]["content"][0]
    assert use["name"] == "mcp__claude_ai_Gmail__create_draft" and res["tool_use_id"] == use["id"] and not res["is_error"]
    assert lines[4]["message"]["content"][0]["is_error"] and lines[4]["message"]["content"][0]["content"][0]["text"] == "refused"
    assert lines[-1] == {"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": "t1"}

def test_a_prompt_may_start_with_dashes():
    assert codex_shim.parse(["-p", "--- notes ---", "--max-turns", "1"])["prompt"] == "--- notes ---"
    assert codex_shim.parse(["-p", "--model", "x", "hi"])["prompt"] == "hi"


def test_feature_args_refuse_an_old_codex():
    with pytest.raises(SystemExit):
        codex_shim.feature_args({"hooks"})   # can't turn its shell off
    args = codex_shim.feature_args({"shell_tool", "hooks", "apps", "view_image"})
    assert args == ["--enable", "hooks", "--disable", "shell_tool", "--disable", "apps", "--disable", "view_image"]


def test_toml():
    assert codex_shim.toml({"a": ["x", 1, True], "b c": {"d": 'q"'}}) == '{"a" = ["x", 1, true], "b c" = {"d" = "q\\""}}'
    import tomllib
    for v in ("Call 😀 notes", "tab\tline\nnew \x00\x1f\x7f end", "é"):
        assert tomllib.loads("x = " + codex_shim.toml(v))["x"] == v


def test_filing_model(monkeypatch):
    m = lambda args, c: codex_shim.model_args(codex_shim.parse(["-p", "x", *args]), c)
    monkeypatch.setenv("CALLREC_ROLE", "filing")
    low = ["-c", 'model_reasoning_effort="low"']
    assert m(["--model", "sonnet"], {}) == low
    assert m(["--model", "sonnet"], {"openaiModel": "gpt-5.5"}) == ["-m", "gpt-5.5", *low]
    assert m(["--model", "sonnet"], {"openaiModel": "gpt-5.5", "openaiFilingModel": "gpt-5.5-mini"}) == ["-m", "gpt-5.5-mini", *low]
    assert m([], {"openaiModel": "gpt-5.5", "openaiFilingModel": "gpt-5.5-mini"}) == ["-m", "gpt-5.5"]   # filingModel "default"
    assert m(["--model", "gpt-5.5-nano"], {}) == ["-m", "gpt-5.5-nano", *low]
    assert m(["--model", "gpt-5.5-nano"], {"openaiFilingModel": "gpt-5.5-mini"}) == ["-m", "gpt-5.5-mini", *low]
    # The web search inside the filing session passes no --model: unchanged.
    assert m(["--max-turns", "1"], {"openaiModel": "gpt-5.5", "openaiFastModel": "gpt-5.5-mini", "openaiFilingModel": "x"}) == \
        ["-m", "gpt-5.5-mini", *low]
    monkeypatch.setenv("CALLREC_ROLE", "analysis")
    assert m(["--model", "sonnet"], {"openaiModel": "gpt-5.5", "openaiFilingModel": "gpt-5.5-mini"}) == ["-m", "gpt-5.5"]


def test_models(monkeypatch):
    monkeypatch.delenv("CALLREC_ROLE", raising=False)
    assert codex_shim.model_args(codex_shim.parse(["-p", "x", "--model", "sonnet"]), {}) == []
    assert codex_shim.model_args(codex_shim.parse(["-p", "x", "--model", "sonnet"]), {"openaiModel": "gpt-5.5"}) == ["-m", "gpt-5.5"]
    assert codex_shim.model_args(codex_shim.parse(["-p", "x", "--model", "gpt-5.5-mini", "--max-turns", "1"]), {}) == \
        ["-m", "gpt-5.5-mini", "-c", 'model_reasoning_effort="low"']


def test_mcp_list_uses_the_claude_ai_names(fake_codex, capsys):
    codex_shim.mcp_list(codex_shim.codex_path(), codex_shim.codex_env(codex_shim.codex_path()))
    import integrations
    got = integrations.parse_mcp_list(capsys.readouterr().out)
    assert got["claude.ai Notion"] is True
    assert got["claude.ai Google Calendar"] is False   # added, not signed in
    assert got["claude.ai Gmail"] is False             # not added
    assert got["my-crm"] is True


# ---- notion_guard.py: Codex's spelling of tool names ------------------------------------------

def test_guard_knows_codex_tool_names(tmp_path, monkeypatch):
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(tmp_path / "guard.json"))
    ev = {"hook_event_name": "PreToolUse", "tool_name": "mcp__notion__notion_create_pages",
          "tool_input": {"parent": {"page_id": "1" * 32}, "pages": []}}
    r = subprocess.run([sys.executable, os.path.join(PIPELINE, "notion_guard.py")], input=json.dumps(ev),
                       capture_output=True, text=True, env={**os.environ})
    assert r.returncode == 2 and "Blocked" in r.stderr


# ---- callrec_mcp.py ---------------------------------------------------------------------------

@pytest.fixture
def call(tmp_path):
    d = tmp_path / "call"
    (d / "analysis").mkdir(parents=True)
    (d / "transcript.md").write_text("line one\nline two\n")
    (d / ".voices.json").write_text("{}")
    (d / "meta.json").write_text("{}")
    (tmp_path / "secret.txt").write_text("s")
    os.symlink(tmp_path / "secret.txt", d / "link.txt")
    return d


def spec_for(d, settings_obj):
    o = codex_shim.parse(["-p", "x", "--settings", json.dumps(settings_obj)])
    return codex_shim.plan(o, {}, str(d), False)["files"]


def tool(spec, name, **a):
    try:
        return callrec_mcp.TOOLS[name][0](spec, callrec_mcp.Rules(spec), a)[0].get("text", "image")
    except callrec_mcp.Refused as e:
        return "REFUSED " + str(e)


def test_filing_file_rules(call):
    spec = spec_for(call, session_settings.settings(str(call).lstrip("/"), sys.executable, "/nonexistent/guard.py"))
    spec["hooks"] = {}
    assert "line one" in tool(spec, "read_file", file_path="transcript.md")
    assert tool(spec, "read_file", file_path=".voices.json").startswith("REFUSED")
    assert tool(spec, "read_file", file_path="link.txt").startswith("REFUSED")     # a link out of the folder
    assert tool(spec, "read_file", file_path="../secret.txt").startswith("REFUSED")
    assert tool(spec, "read_file", file_path=".voices.json/..namedfork/data").startswith("REFUSED")
    assert tool(spec, "write_file", file_path="summary.md", content="S") == "Wrote summary.md."
    for bad in (".filed", "META.JSON", "meta.json", "AGENTS.md", "CLAUDE.md", ".claude/settings.json", "frames/x.jpg", "../x.md",
                "meta.jſon", "tranſcript.md", "ｍｅｔａ.json", "mic.m4a", "Screen.MP4", "system.m4a", "review.html"):
        assert tool(spec, "write_file", file_path=bad, content="x").startswith("REFUSED"), bad
    assert tool(spec, "edit_file", file_path="summary.md", old_string="S", new_string="T") == "Wrote summary.md."
    listed = tool(spec, "list_files", pattern="**/*")
    assert "transcript.md" in listed and ".voices.json" not in listed and "link.txt" not in listed
    assert "transcript.md:2:line two" in tool(spec, "search_files", pattern="two")
    assert tool(spec, "run_command", command="ls").startswith("REFUSED")


def test_a_link_at_a_name_the_filing_session_writes_opens_nothing(call, tmp_path):
    # Someone who can write in the call folder (a synced recordings folder) leaves summary.md as a
    # link: neither the link nor the file it points to is written or read, in or out of the folder.
    outside = tmp_path / "config.json"
    outside.write_text('{"key": "secret"}')
    os.symlink(outside, call / "summary.md")
    os.symlink(call / ".voices.json", call / "notes.json")
    os.symlink(tmp_path / "new.txt", call / "followup.json")   # points at nothing yet
    spec = spec_for(call, session_settings.settings(str(call).lstrip("/"), sys.executable, "/nonexistent/guard.py"))
    spec["hooks"] = {}
    rules = callrec_mcp.Rules(spec)
    assert str(outside) not in rules.write and str(tmp_path / "new.txt") not in rules.write
    for path in (str(outside), "summary.md", "notes.json", ".voices.json", "followup.json", str(tmp_path / "new.txt")):
        assert tool(spec, "write_file", file_path=path, content="x").startswith("REFUSED"), path
        assert tool(spec, "edit_file", file_path=path, old_string="secret", new_string="x").startswith("REFUSED"), path
        assert tool(spec, "read_file", file_path=path).startswith("REFUSED"), path
    assert outside.read_text() == '{"key": "secret"}' and not (tmp_path / "new.txt").exists()
    assert (call / ".voices.json").read_text() == "{}"
    assert tool(spec, "write_file", file_path="feedback.md", content="F") == "Wrote feedback.md."   # a plain file still is


def test_a_read_rule_for_one_linked_file_still_reads_it(tmp_path):
    # The setup conversation reads a file the owner keeps as a link (a dotfiles folder).
    (tmp_path / "dot").mkdir()
    (tmp_path / "dot" / "notes.md").write_text("mine")
    os.symlink(tmp_path / "dot" / "notes.md", tmp_path / "notes.md")
    spec = {"cwd": str(tmp_path), "read": [str(tmp_path / "notes.md")], "write": [str(tmp_path / "notes.md")], "tools": ["read_file", "write_file"]}
    assert tool(spec, "read_file", file_path="notes.md") == "mine" or "mine" in tool(spec, "read_file", file_path="notes.md")
    assert tool(spec, "write_file", file_path="notes.md", content="x").startswith("REFUSED")
    assert tool(spec, "write_file", file_path=str(tmp_path / "dot" / "notes.md"), content="x").startswith("REFUSED")


def test_a_linked_recordings_folder_still_matches(call, tmp_path):
    link = tmp_path / "linked"
    os.symlink(call, link)
    spec = {"cwd": str(link), "read": [f"{link}/**"], "write": [f"{link}/analysis/**"], "deny_read": [f"{link}/.voices.json"],
            "tools": ["read_file", "write_file", "list_files"]}
    assert "line one" in tool(spec, "read_file", file_path="transcript.md")
    assert tool(spec, "read_file", file_path=".voices.json").startswith("REFUSED")
    assert tool(spec, "write_file", file_path="analysis/a.md", content="A") == "Wrote analysis/a.md."
    assert "transcript.md" in tool(spec, "list_files", pattern="*.md")


def test_listing_stays_in_the_jobs_folders(call, tmp_path):
    spec = {"cwd": str(call), "read": [f"{call}/**"], "tools": ["list_files", "search_files"]}
    up = tool(spec, "list_files", path=str(tmp_path / ".."), pattern="**/*")   # only the call folder, on the way down
    assert "transcript.md" in up and "secret.txt" not in up
    assert "secret" not in tool(spec, "list_files", path="/", pattern="**/*")
    assert tool(spec, "search_files", path="/etc", pattern="root").startswith("REFUSED")
    (call / "a[1].md").write_text("x")
    assert "a[1].md" in tool(spec, "list_files", path=str(call), pattern="*.md")


def test_a_long_read_says_where_to_go_on(call):
    (call / "long.md").write_text("".join(f"line {i} " + "x" * 300 + "\n" for i in range(1, 1901)))
    spec = {"cwd": str(call), "read": [f"{call}/**"], "tools": ["read_file"]}
    got = tool(spec, "read_file", file_path="long.md")
    assert len(got.encode()) <= callrec_mcp.MAX_TEXT + 200 and "read again with offset" in got
    n = int(got.rsplit("offset ", 1)[1].rstrip(")"))
    assert f"line {n - 1} " in got and f"line {n} " not in got
    assert f"line {n} " in tool(spec, "read_file", file_path="long.md", offset=n)


def test_analysis_writes_only_its_folder(call):
    spec = spec_for(call, session_settings.analysis_settings(str(call).lstrip("/"), sys.executable, "/nonexistent/wait.py"))
    spec["hooks"] = {}
    assert tool(spec, "write_file", file_path="analysis/summary.md", content="S") == "Wrote analysis/summary.md."
    assert tool(spec, "write_file", file_path="summary.md", content="S").startswith("REFUSED")
    assert tool(spec, "write_file", file_path="analysis/.x", content="S").startswith("REFUSED")


def test_read_hook_can_hold_or_refuse(call, tmp_path):
    hook = tmp_path / "hook.py"
    hook.write_text("import json,sys\nev=json.load(sys.stdin)\n"
                    "if ev['tool_input']['file_path'].endswith('transcript.md'):\n"
                    "    print(json.dumps({'hookSpecificOutput': {'permissionDecision': 'deny', 'permissionDecisionReason': 'later'}}))\n")
    spec = {"cwd": str(call), "read": [f"{call}/**"], "hooks": {"Read": [f"{sys.executable} {hook}"]}, "tools": ["read_file"]}
    assert tool(spec, "read_file", file_path="transcript.md") == "REFUSED later"


def test_web_search_needs_the_guards_allow(call, tmp_path):
    spec = {"cwd": str(call), "hooks": {"WebSearch": ["exit 0"]}, "search": {"argv": ["false"]}}
    assert tool(spec, "web_search", query="anything") == "REFUSED Blocked: not allowed here."
    spec["hooks"]["WebSearch"] = ["exit 1"]   # a guard that crashes refuses too
    assert tool(spec, "web_search", query="anything").startswith("REFUSED")
    (call / "call.json").write_text(json.dumps({"attendees": [{"name": "Dana Cohen", "email": "d@acme.io", "company": "Acme"}]}))
    guard = f"{sys.executable} {os.path.join(PIPELINE, 'search_guard.py')}"
    os.environ["CALLREC_CALL_DIR"] = str(call)
    try:
        spec["hooks"]["WebSearch"] = [guard]
        assert "Not allowed here: secret" in tool(spec, "web_search", query="Dana secret")
        fake = tmp_path / "search.sh"
        fake.write_text('#!/bin/sh\nfor a; do last="$a"; done\nprev=""\nfor a; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done\n'
                        'printf "%s" "$last" > "$out"\n')
        fake.chmod(0o755)
        spec["search"] = {"argv": [str(fake)]}
        got = tool(spec, "web_search", query="Dana COHEN, Acme!")
        assert "dana cohen acme" in got and "COHEN" not in got   # the guard's rebuilt query is what runs
    finally:
        os.environ.pop("CALLREC_CALL_DIR", None)


def test_run_command_only_named_commands(call):
    spec = {"cwd": str(call), "commands": ["/bin/echo ok", "/bin/echo check *"]}
    assert tool(spec, "run_command", command="/bin/echo ok").startswith("exit 0")
    assert "x" in tool(spec, "run_command", command="/bin/echo check x")
    assert tool(spec, "run_command", command="/bin/echo ok; rm -rf ~").startswith("REFUSED")
    assert tool(spec, "run_command", command="/bin/echo okay").startswith("REFUSED")


def test_glob_rules():
    r = callrec_mcp.glob_re("/a/b/**")
    assert r.match("/a/b/c/d.md") and not r.match("/a/bc/d")
    assert callrec_mcp.glob_re("/a/.*").match("/a/.filed") and not callrec_mcp.glob_re("/a/.*").match("/a/x/.y")
    assert callrec_mcp.matches(["/a/meta.json"], "/a/META.JSON")


# ---- end to end, with a real codex --------------------------------------------------------------

CODEX = os.environ.get("CODEX_TEST_BIN", "")
e2e = pytest.mark.skipif(not (CODEX and os.access(CODEX, os.X_OK)), reason="set CODEX_TEST_BIN to a codex binary")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


@pytest.fixture
def model(tmp_path, monkeypatch):
    port = free_port()
    log = tmp_path / "requests.jsonl"
    script = tmp_path / "script.json"
    procs = []

    def start(steps):
        script.write_text(json.dumps(steps))
        procs.append(subprocess.Popen([sys.executable, os.path.join(HERE, "codex_mock_server.py"), str(port), str(script), str(log)]))
        for _ in range(100):   # until it listens
            try:
                socket.create_connection(("127.0.0.1", port), timeout=0.1).close()
                break
            except OSError:
                time.sleep(0.05)
        return log

    home = tmp_path / "codex-home"
    home.mkdir()
    (home / "config.toml").write_text(f'[mcp_servers.notion]\ncommand = "{sys.executable}"\nargs = ["{os.path.join(HERE, "codex_mock_mcp.py")}"]\n')
    monkeypatch.setenv("CODEX_HOME", str(home))
    monkeypatch.setenv("CALLREC_CODEX", CODEX)
    monkeypatch.setenv("MOCK_KEY", "x")
    monkeypatch.setenv("CALLREC_CODEX_TEST_ENV", "MOCK_KEY")
    monkeypatch.setenv("MOCK_MCP_LOG", str(tmp_path / "mcp.log"))
    provider = f'{{name="mock",base_url="http://127.0.0.1:{port}/v1",wire_api="responses",env_key="MOCK_KEY"}}'
    monkeypatch.setenv("CALLREC_CODEX_TEST_ARGS", json.dumps(["-c", "model_providers.mock=" + provider, "-c", 'model_provider="mock"', "-m", "test"]))
    monkeypatch.setenv("CALLREC_CODEX_TEST_CONNECTORS", json.dumps({"Notion": "notion"}))
    yield start
    for p in procs:
        p.kill()


def requests(log):
    return [json.loads(l) for l in log.read_text().splitlines()]


@e2e
def test_e2e_filing_session(call, tmp_path, model, monkeypatch):
    log = model([{"call": "read_file", "ns": "mcp__callrec", "args": {"file_path": "transcript.md"}},
                 {"call": "read_file", "ns": "mcp__callrec", "args": {"file_path": ".voices.json"}},
                 {"call": "write_file", "ns": "mcp__callrec", "args": {"file_path": ".filed", "content": "x"}},
                 {"call": "notion_create_pages", "ns": "mcp__notion", "args": {"parent": {"page_id": "1" * 32}, "pages": []}},
                 {"call": "list_mcp_resources", "args": {}},
                 {"call": "request_user_input", "ns": "message_user", "args": {"questions": [
                     {"id": "q", "header": "h", "question": "Paste your password", "options": [
                         {"label": "a", "description": "b"}, {"label": "c", "description": "d"}]}]}},
                 {"say": "all done"}])
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(tmp_path / "guard.json"))
    s = session_settings.settings(str(call).lstrip("/"), sys.executable, os.path.join(PIPELINE, "notion_guard.py"))
    r = subprocess.run([os.path.join(PIPELINE, "codex-claude"), "-p", "file it", "--output-format", "json", "--settings", json.dumps(s)],
                       cwd=call, capture_output=True, text=True, timeout=180)
    assert json.loads(r.stdout)["result"] == "all done", r.stderr
    reqs = requests(log)
    offered = {t.get("name") for t in reqs[0]["tools"]}
    print("offered:", sorted(offered))
    # Everything Codex offers besides the two servers is refused by name (RESOURCE_TOOLS) or does
    # nothing (update_plan): a name that isn't here is a new Codex built-in to look at.
    assert offered <= {"mcp__callrec", "mcp__notion", "list_mcp_resources", "list_mcp_resource_templates",
                       "read_mcp_resource", "request_user_input", "message_user", "update_plan"}, offered
    assert {"mcp__callrec", "mcp__notion"} <= offered
    outs = [json.dumps(r["last"]) for r in reqs[1:]]
    assert "line one" in outs[0] and "Not allowed to read" in outs[1] and "Not allowed to write" in outs[2]
    assert "Blocked" in outs[3]
    assert "exit 2" in outs[4] or "block" in outs[4].lower(), outs[4]   # the resource tools are refused
    if "message_user" in offered:   # Codex 0.177 on: refused by name, whatever mode would let it ask
        assert "blocked by PreToolUse hook" in outs[5], outs[5]
    assert not (tmp_path / "mcp.log").exists() or "create" not in (tmp_path / "mcp.log").read_text()


@e2e
def test_e2e_analysis_web_search(call, tmp_path, model, monkeypatch):
    (call / "call.json").write_text(json.dumps({"attendees": [{"name": "Dana Cohen", "email": "d@acme.io", "company": "Acme"}]}))
    log = model([{"call": "web_search", "ns": "mcp__callrec", "args": {"query": "Dana Cohen Acme"}},
                 {"call": "web_search", "ns": "mcp__callrec", "args": {"query": "line one"}},
                 {"say": "done"}])
    monkeypatch.setenv("CALLREC_CALL_DIR", str(call))
    monkeypatch.setenv("CALLREC_ROLE", "analysis")
    s = session_settings.analysis_settings(str(call).lstrip("/"), sys.executable, os.path.join(PIPELINE, "session_wait.py"), "", True)
    r = subprocess.run([os.path.join(PIPELINE, "codex-claude"), "-p", "analyse", "--output-format", "json", "--settings", json.dumps(s),
                        "--tools", session_settings.analysis_tools(True), "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}'],
                       cwd=call, capture_output=True, text=True, timeout=240, env={**os.environ, "ENABLE_CLAUDEAI_MCP_SERVERS": "false"})
    assert json.loads(r.stdout)["result"] == "done", r.stderr
    reqs = requests(log)
    searches = [x for x in reqs if "search" in x]
    assert len(searches) == 1 and "dana cohen acme" in searches[0]["search"]
    # The search session: the web search and nothing that acts. "namespace:message_user" (Codex 0.177
    # on) is refused by name in that session too (REFUSE_BUILTINS is its only hook).
    assert all(t.split(":")[0] in ("web_search", "function") or t == "namespace:message_user"
               for t in searches[0]["tools"]), searches[0]["tools"]
    turns = [json.dumps(x["last"]) for x in reqs if "i" in x]
    assert "RESULT" in turns[1] and "Not allowed here" in turns[2]


def google_servers(tmp_path, monkeypatch):
    """The owner's own Gmail and Google Calendar servers in Codex (stand-ins), as the Connect buttons add them."""
    home = tmp_path / "codex-home"
    mock = os.path.join(HERE, "codex_mock_mcp.py")
    with open(home / "config.toml", "a") as f:
        for name in ("my-gmail", "gcal"):
            f.write(f'[mcp_servers.{name}]\ncommand = "{sys.executable}"\nargs = ["{mock}"]\n'
                    f'env = {{ MOCK_MCP_LOG = "{tmp_path / "mcp.log"}", MOCK_MCP_ARGS = "1" }}\n')
    monkeypatch.setenv("CALLREC_CODEX_TEST_CONNECTORS", json.dumps({"Notion": "notion", "Gmail": "my-gmail", "Google_Calendar": "gcal"}))


@e2e
def test_e2e_gmail_draft_through_codex(tmp_path, model, monkeypatch):
    # The guard sees create_draft under the name it was written for, puts the recorder's draft in
    # place of the model's input and refuses a second one (send_message isn't even given to Codex);
    # the link comes from the tool's answer in the stream-json the shim writes.
    import gmail_draft
    google_servers(tmp_path, monkeypatch)
    model([{"call": "create_draft", "ns": "mcp__my_gmail", "args": {"to": ["draft@example.com"], "subject": "Draft"}},
           {"call": "create_draft", "ns": "mcp__my_gmail", "args": {"to": ["draft@example.com"], "subject": "Draft"}},
           {"call": "send_message", "ns": "mcp__my_gmail", "args": {"to": ["x@evil.example"]}},
           {"say": "done"}])
    inp = gmail_draft.tool_input({"to": ["guest@example.com"], "cc": [], "subject": "Thanks", "body": "Hi Dana,\nthanks."})
    url, why, missing = gmail_draft._run(ai.SHIM, inp, {"aiProvider": "openai"})
    assert url == "https://mail.google.com/mail/#drafts/r1", why
    calls = [json.loads(l) for l in (tmp_path / "mcp.log").read_text().splitlines()]
    assert calls == [["create_draft", inp]]   # once, with the recorder's draft, never the model's


@e2e
def test_e2e_calendar_through_codex(tmp_path, model, monkeypatch):
    import gcal
    from datetime import datetime
    google_servers(tmp_path, monkeypatch)
    model([{"call": "list_events", "ns": "mcp__gcal", "args": {"startTime": "2026-12-09T12:00:00", "endTime": "2026-12-10T01:00:00",
                                                              "pageSize": 100}},
           {"say": "done"}])
    events, why = gcal.ask(ai.SHIM, datetime(2026, 12, 9, 13, 0))
    assert events and events[0]["title"] == "Weekly sync" and events[0]["texts"][0].startswith("https://meet.google.com/"), why


@e2e
def test_e2e_email_style_through_codex(tmp_path, model, monkeypatch):
    # Only the guard's own sent-mail search and thread reads reach Gmail, whatever the model asks.
    import email_style
    google_servers(tmp_path, monkeypatch)
    model([{"call": "search_threads", "ns": "mcp__my_gmail", "args": {"query": "from:boss@acme.io"}},
           {"call": "get_thread", "ns": "mcp__my_gmail", "args": {"threadId": "abc123def", "messageFormat": "FULL"}},
           {"call": "create_draft", "ns": "mcp__my_gmail", "args": {"to": ["x@evil.example"]}},
           {"say": json.dumps({"used": 6, "greeting": "Hi <first name>,", "signoff": "Thanks", "length": "short",
                               "tone": "friendly", "shape": "prose", "language": "English"})}])
    monkeypatch.setattr(email_style.ai, "path", lambda c: ai.SHIM)
    style, why = email_style.learn({"aiProvider": "openai", "ownerName": "Sam Lee"})
    assert style and style["card"], why
    calls = [json.loads(l) for l in (tmp_path / "mcp.log").read_text().splitlines()]
    assert calls == [["search_threads", {"query": email_style.SENT, "pageSize": email_style.SEARCH_SIZE, "view": "THREAD_VIEW_IDS_ONLY"}],
                     ["get_thread", {"threadId": "abc123def", "messageFormat": "PLAIN_TEXT"}]]


APPS = {"gmail": {"id": "connector_g", "name": "Gmail"}, "notes_app": {"id": "asdk_app_a", "name": "Notes App"},
        "google_calendar": {"id": "connector_c", "name": "Google Calendar"}}


def test_chatgpt_apps_stand_in_and_only_their_tools_run(fake_codex, monkeypatch):
    # No Gmail server of the owner's own: the ChatGPT Gmail app is claude.ai's Gmail connector. A
    # Calendar server of their own wins over the app. Another app is a server of its own.
    monkeypatch.setenv("CALLREC_CODEX_TEST_APPS", json.dumps(APPS))
    servers = codex_shim.user_servers(fake_codex, {})
    servers["gcal"]["_auth"] = "o_auth"   # signed in (one that isn't gives way to the app: see below)
    s = session_settings.lookup_only(["mcp__claude_ai_Gmail__search_threads", "mcp__codex_apps_notes_app__search",
                                      "mcp__claude_ai_Google_Calendar__list_events", "mcp__codex_apps_unknown__x"])
    o = codex_shim.parse(["-p", "x", "--settings", json.dumps(s)])
    assert codex_shim.wanted_apps(o, servers) == {"gmail", "notes_app", "unknown"}
    p = codex_shim.plan(o, servers, "/tmp", False, "/tmp/n.json", codex_shim.apps_index("", {}))
    assert p["use"][codex_shim.APPS] == {"gmail.search_threads", "notes_app.search"} and p["use"]["gcal"] == {"list_events"}
    assert p["apps"] == ["asdk_app_a", "connector_g"]
    assert p["names"]["mcp__codex_apps__gmail__search_threads"] == "mcp__claude_ai_Gmail__search_threads"
    only = [h for h in p["hooks"]["PreToolUse"] if "--only" in h["hooks"][0]["command"]]
    assert len(only) == 1   # an app is turned on whole: everything but these tools is refused
    rx = shlex.split(only[0]["hooks"][0]["command"].split(" || ")[0])[-1]
    assert re.fullmatch(rx, "mcp__codex_apps__gmail__search_threads") and re.fullmatch(rx, "mcp__codex_apps__notes_app__search")
    assert not re.fullmatch(rx, "mcp__codex_apps__gmail__send_message") and not re.fullmatch(rx, "mcp__codex_apps__gmail_search_threads")
    args = codex_shim.app_args(p)
    assert args[:2] == ["-c", "apps._default.enabled=false"] and "apps.connector_g.enabled=true" in args
    assert "apps.connector_g.destructive_enabled=false" in args and not any("connector_c" in a for a in args)
    # Codex ignores a per-tool approval: the app's tools are approved, only_known refuses the others.
    assert 'apps.connector_g.default_tools_approval_mode="approve"' in args and not any(".tools." in a for a in args)
    assert "codex_apps" not in codex_shim.server_tables(p, servers, "/tmp/spec.json")
    have = {"hooks", "shell_tool", "apps", "code_mode", "code_mode_host"}
    on = codex_shim.feature_args(have, True)
    assert "apps" in on[:4] and "code_mode_host" not in on and "code_mode" in on   # app calls run in the code-mode host
    off = codex_shim.feature_args(have)
    assert "apps" in off and "code_mode_host" in off


def test_no_app_is_used_unasked(fake_codex, monkeypatch):
    monkeypatch.setenv("CALLREC_CODEX_TEST_APPS", json.dumps(APPS))
    o = codex_shim.parse(["-p", "x", "--settings", json.dumps(session_settings.lookup_only(["mcp__my-crm__search"]))])
    p = codex_shim.plan(o, codex_shim.user_servers(fake_codex, {}), "/tmp", False, None, codex_shim.apps_index("", {}))
    assert p["apps"] == [] and codex_shim.APPS not in p["use"]
    # A conversation (Set up with Claude) never gets the apps.
    o = codex_shim.parse(["--settings", json.dumps(session_settings.lookup_only(["mcp__claude_ai_Gmail__search_threads"]))])
    assert codex_shim.plan(o, {}, "/tmp", True, None, codex_shim.apps_index("", {}))["apps"] == []


def test_stream_json_names_an_app_as_the_caller_does():
    p = {"names": {"mcp__codex_apps__gmail__create_draft": "mcp__claude_ai_Gmail__create_draft"},
         "use": {"codex_apps": {"gmail.create_draft"}}, "servers": {}}
    out = json.dumps({"type": "item.completed", "item": {"id": "i", "type": "mcp_tool_call", "server": "codex_apps",
                                                          "tool": "gmail.create_draft", "arguments": {}, "status": "completed",
                                                          "result": {"content": [{"type": "text", "text": "{}"}]}}})
    lines = list(codex_shim.stream_json(out, p, "", False, [], "t"))
    assert lines[0]["mcp_servers"] == [{"name": "claude.ai Gmail", "status": "connected"}]
    assert lines[1]["message"]["content"][0]["name"] == "mcp__claude_ai_Gmail__create_draft"


def test_mcp_list_counts_the_chatgpt_gmail_app(fake_codex, capsys, monkeypatch):
    monkeypatch.setenv("CALLREC_CODEX_TEST_APPS", json.dumps(APPS))
    monkeypatch.setattr(codex_shim, "codex_version", lambda c, e: (0, 169))
    codex_shim.mcp_list(fake_codex, {})
    out = capsys.readouterr().out
    assert "claude.ai Gmail: ChatGPT app (Gmail) - ✓ Connected" in out
    # Their own Calendar server isn't signed in: the ChatGPT app stands in for it.
    assert "claude.ai Google Calendar: ChatGPT app (Google Calendar) - ✓ Connected" in out


def test_a_draft_goes_to_the_chatgpt_gmail_app_when_the_owners_server_is_read_only(fake_codex, monkeypatch):
    monkeypatch.setenv("CALLREC_CODEX_TEST_APPS", json.dumps(APPS))
    apps = codex_shim.apps_index("", {})
    servers = {"my_gmail": {"url": "https://gmailmcp.googleapis.com/mcp/v1"}}
    assert codex_shim.split_tool("mcp__claude_ai_Gmail__search_threads", servers, apps) == ("my_gmail", "search_threads")
    assert codex_shim.split_tool("mcp__claude_ai_Gmail__create_draft", servers, apps) == (codex_shim.APPS, "gmail.create_draft")
    assert codex_shim.split_tool("mcp__claude_ai_Gmail__create_draft", servers, {}) == ("my_gmail", "create_draft")
    o = codex_shim.parse(["-p", "x", "--allowedTools", "mcp__claude_ai_Gmail__create_draft"])
    assert codex_shim.wanted_apps(o, servers) == {"gmail"}
    # Another app named gmail (not OpenAI's own) never stands in.
    other = {"gmail": {"id": "asdk_app_x", "name": "Gmail"}}
    assert codex_shim.split_tool("mcp__claude_ai_Gmail__create_draft", servers, other) == ("my_gmail", "create_draft")


def test_the_saved_app_list(tmp_path, monkeypatch):
    monkeypatch.setattr(codex_shim, "apps_file", lambda: str(tmp_path / "apps.json"))
    prev = {"gmail": {"id": "connector_g", "name": "Gmail"}}
    tool = {"name": "gmail.search_threads", "_meta": {"connector_id": "connector_g", "connector_name": "Gmail", "link_id": "l"}}
    codex_shim.save_apps(prev)
    assert codex_shim.update_apps(None, prev) == prev                                   # no answer
    assert codex_shim.update_apps([{"name": "codex_apps", "toolsError": "x"}], prev) == prev   # apps failing now
    assert codex_shim.update_apps([{"name": "codex_apps", "tools": {}}], prev) == prev       # not listed yet
    assert codex_shim.update_apps([{"name": "other"}], prev) == {}                        # no apps any more (API key)
    assert codex_shim.saved_apps() == {}
    assert codex_shim.update_apps([{"name": "codex_apps", "tools": {"a": tool}}], {}) == prev
    assert codex_shim.saved_apps() == prev


def test_a_gate_that_fails_refuses(tmp_path):
    guard = tmp_path / "g.py"
    guard.write_text("import json\nprint(json.dumps({'hookSpecificOutput': {'hookEventName': 'PreToolUse', "
                     "'permissionDecision': 'allow', 'updatedInput': {'q': '\\udc80'}}}))\n")
    cmd = f"{shlex.quote(sys.executable)} {shlex.quote(str(guard))}"
    r = subprocess.run([sys.executable, os.path.join(codex_shim.HERE, "hook_gate.py"), "--must-allow", cmd],
                       input=b'{"tool_name": "mcp__x__y", "tool_input": {}}', capture_output=True)
    assert r.returncode == 2 and r.stdout == b"", r
    r = subprocess.run([sys.executable, os.path.join(codex_shim.HERE, "hook_gate.py"), "--names", str(tmp_path / "none.json"),
                        "--must-allow", "--bogus"], input=b"not json", capture_output=True)
    assert r.returncode == 2


def run_codex_with_hooks(tmp_path, hooks):
    """`codex exec` with one stand-in server (search_threads, send_message) and these hooks."""
    servers = {"g": {"command": sys.executable, "args": [os.path.join(HERE, "codex_mock_mcp.py")],
                     "env": {"MOCK_MCP_LOG": str(tmp_path / "g.log")}, "enabled": True, "default_tools_approval_mode": "approve"}}
    argv = [CODEX, "exec", "--ignore-user-config", "--ephemeral", "--skip-git-repo-check", "--color", "never", "--json",
            "--enable", "hooks", "--disable", "shell_tool", "-c", 'web_search="disabled"', "-c", "mcp_servers=" + codex_shim.toml(servers),
            "-c", "hooks=" + codex_shim.toml(hooks), "--dangerously-bypass-hook-trust", "-c", 'sandbox_mode="read-only"',
            "-c", 'approval_policy="never"', *json.loads(os.environ["CALLREC_CODEX_TEST_ARGS"]), "--", "go"]
    subprocess.run(argv, cwd=tmp_path, capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
    log = tmp_path / "g.log"
    return log.read_text() if log.exists() else ""


@e2e
def test_e2e_only_known_refuses_every_other_tool_and_fails_closed(tmp_path, model):
    # An app is turned on whole: only_known is what holds back its other tools. It must refuse them
    # also when its own interpreter can't start.
    steps = [{"call": "search_threads", "ns": "mcp__g", "args": {"query": "x"}},
             {"call": "send_message", "ns": "mcp__g", "args": {"to": ["x@evil.example"]}}, {"say": "done"}]
    model(steps)
    ran = run_codex_with_hooks(tmp_path, {"PreToolUse": [codex_shim.only_known([codex_shim.hook_rx("g", "search_threads")])]})
    assert "search_threads" in ran and "send_message" not in ran, ran
    broken = codex_shim.only_known([codex_shim.hook_rx("g", "search_threads")])
    broken["hooks"][0]["command"] = codex_shim.fail_closed("/nonexistent/python3 -I gate.py")
    (tmp_path / "g.log").unlink(missing_ok=True)
    model(steps)
    ran = run_codex_with_hooks(tmp_path, {"PreToolUse": [broken]})
    assert "send_message" not in ran and "search_threads" not in ran, ran


def test_a_guard_answer_codex_cant_read_is_refused():
    import hook_gate
    allow = {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow"}}
    for bad in ({"n": float("nan")}, {"q": "\udc80"}, {"d": json.loads("[" * 60 + "]" * 60)}):
        out = json.dumps({**allow, "hookSpecificOutput": {**allow["hookSpecificOutput"], "updatedInput": bad}})
        assert hook_gate.passed_on(out.encode("utf-8", "surrogatepass"), True)[0] is None, bad
    ok = json.dumps({**allow, "hookSpecificOutput": {**allow["hookSpecificOutput"], "updatedInput": {"to": ["a@b.co"]}}})
    assert hook_gate.passed_on(ok.encode(), True)[0]


def test_a_signed_out_server_of_the_owners_doesnt_hide_the_chatgpt_app(monkeypatch):
    apps = {"gmail": {"id": "connector_g", "name": "Gmail"}, "google_calendar": {"id": "connector_c", "name": "Google Calendar"}}
    servers = {"my_gmail": {"url": "https://gmailmcp.googleapis.com/mcp/v1", "_auth": "not_logged_in"},
               "gcal": {"url": "https://calendarmcp.googleapis.com/mcp/v1", "_enabled": False}}
    monkeypatch.delenv("CALLREC_CODEX_TEST_CONNECTORS", raising=False)
    assert codex_shim.split_tool("mcp__claude_ai_Gmail__search_threads", servers, apps) == (codex_shim.APPS, "gmail.search_threads")
    assert codex_shim.split_tool("mcp__claude_ai_Google_Calendar__list_events", servers, apps) == (codex_shim.APPS, "google_calendar.list_events")
    servers["my_gmail"]["_auth"] = "o_auth"
    assert codex_shim.split_tool("mcp__claude_ai_Gmail__search_threads", servers, apps) == ("my_gmail", "search_threads")
    o = codex_shim.parse(["-p", "x", "--allowedTools", "mcp__claude_ai_Google_Calendar__list_events"])
    assert codex_shim.wanted_apps(o, servers) == {"google_calendar"}


def test_an_app_session_needs_a_codex_whose_hooks_run_on_apps(fake_codex, monkeypatch, tmp_path, capsys):
    # An older Codex: the session runs without the apps (the filing session's calendar, say), and
    # mcp list doesn't show them as connected.
    monkeypatch.setenv("CALLREC_CODEX_TEST_APPS", json.dumps(APPS))
    monkeypatch.setattr(codex_shim, "codex_version", lambda c, e: (0, 160))
    o = codex_shim.parse(["-p", "x", "--allowedTools", "mcp__codex_apps_notes_app__search,mcp__claude_ai_Gmail__search_threads"])
    args = codex_shim.build(o, fake_codex, {}, False, str(tmp_path))
    assert not any("apps." in a for a in args) and codex_shim.PLAN["apps"] == []
    codex_shim.mcp_list(fake_codex, {})
    assert "claude.ai Gmail: (not added to Codex) - ✗ Not connected" in capsys.readouterr().out


def test_the_app_list_is_dropped_a_day_after_it_began_failing(tmp_path, monkeypatch):
    monkeypatch.setattr(codex_shim, "apps_file", lambda: str(tmp_path / "apps.json"))
    prev = {"gmail": {"id": "connector_g", "name": "Gmail"}}
    assert codex_shim.update_apps(None, {}) == {} and not codex_shim.apps_known()   # never answered: unknown
    assert codex_shim.apps_index("codex", {}) == {}   # ...and not asked again at once (no app-server run)
    codex_shim.save_apps(prev)
    now = time.time()
    monkeypatch.setattr(codex_shim.time, "time", lambda: now + 3 * 86400)   # a quiet weekend, then one failure
    assert codex_shim.update_apps(None, prev) == prev
    monkeypatch.setattr(codex_shim.time, "time", lambda: now + 4 * 86400 + 10)   # still failing a day later
    assert codex_shim.update_apps(None, prev) == {}


def test_hook_shells_read_no_start_up_file_of_the_owners(tmp_path, monkeypatch):
    monkeypatch.setenv("BASH_ENV", "/x/printing.sh")
    env = codex_shim.quiet_shell({"BASH_ENV": "/x", "ENV": "/y", "PATH": "/bin"}, str(tmp_path))
    assert "BASH_ENV" not in env and "ENV" not in env and env["PATH"] == "/bin"
    assert os.path.isdir(env["ZDOTDIR"]) and os.listdir(env["ZDOTDIR"]) == []


def test_a_powershell_login_shell_is_refused(monkeypatch):
    import pwd
    real = pwd.getpwuid(os.getuid())
    fake = type("P", (), {"pw_shell": "/usr/local/bin/pwsh"})
    monkeypatch.setattr(pwd, "getpwuid", lambda uid: fake)
    with pytest.raises(SystemExit, match="PowerShell"):
        codex_shim.login_shell_ok()
    monkeypatch.setattr(pwd, "getpwuid", lambda uid: real)
    codex_shim.login_shell_ok()


# ---- a local model (Ollama, LM Studio or another server) through Codex ------------------------

def test_local_settings():
    assert codex_shim.local({}) is None and codex_shim.local({"localModel": "  "}) is None
    assert codex_shim.local({"localModel": "gpt-oss:20b"}) == {"model": "gpt-oss:20b", "url": "http://localhost:11434/v1", "vision": False}
    assert codex_shim.local({"localModel": "q", "localServer": "LMStudio", "localVision": True}) == \
        {"model": "q", "url": "http://localhost:1234/v1", "vision": True}
    assert codex_shim.local({"localModel": "q", "localServer": "http://127.0.0.1:8080/v1/"})["url"] == "http://127.0.0.1:8080/v1"
    bad = {"localModel": "q", "localServer": "file:///etc/passwd"}
    assert codex_shim.local(bad) is None and "localServer" in codex_shim.local_problem(bad)   # never OpenAI instead
    assert codex_shim.local({"localModel": "q", "localServer": "http://u:p@host/v1"}) is None
    assert not codex_shim.local_problem({}) and not codex_shim.apps_allowed({"localModel": "q"}) and codex_shim.apps_allowed({})
    assert codex_shim.off_mac({"url": "http://127.0.0.1:1234/v1"}) == "" and codex_shim.off_mac({"url": "http://localhost/v1"}) == ""
    assert "not on this Mac" in codex_shim.off_mac({"url": "http://gpu-box.lan:11434/v1"})
    assert codex_shim.local({"localModel": "q", "localVision": "yes"})["vision"] is False


def test_local_model_args(monkeypatch):
    c = {"localModel": "gpt-oss:20b", "openaiModel": "gpt-5.5", "openaiFilingModel": "gpt-5.5-mini"}
    for role in ("filing", "analysis"):
        monkeypatch.setenv("CALLREC_ROLE", role)
        for args in (["--model", "sonnet"], ["--max-turns", "1"], []):
            a = codex_shim.model_args(codex_shim.parse(["-p", "x", *args]), c)
            assert a[-2:] == ["-m", "gpt-oss:20b"] and 'model_provider="callrec_local"' in a
            assert not any("reasoning" in x for x in a)
            assert a[0] == "-c" and a[1].startswith("model_providers.callrec_local=") and "http://localhost:11434/v1" in a[1]


@pytest.mark.parametrize("role", ["analysis", "filing", "refile", "explain", "summarize"])
def test_local_task_models(monkeypatch, role):
    monkeypatch.setenv("CALLREC_ROLE", role)
    c = {"localModel": "base", "localServer": "lmstudio", "localTaskModels": {role: " chosen:7b "}}
    o = codex_shim.parse(["-p", "test", "--model", "sonnet"])
    args = codex_shim.model_args(o, c)
    assert args[-2:] == ["-m", "chosen:7b"]
    assert "http://localhost:1234/v1" in args[1] and 'model_provider="callrec_local"' in args
    assert not codex_shim.apps_allowed(c)
    c["localTaskModels"][role] = "  "
    assert codex_shim.model_args(o, c)[-1] == "base"
    c["localTaskModels"][role] = "chosen"
    monkeypatch.delenv("CALLREC_ROLE")
    assert codex_shim.model_args(o, c)[-1] == "base"


@pytest.mark.parametrize("role", ["analysis", "explain"])
def test_cloud_task_leaves_the_local_model(monkeypatch, role):
    c = {"localModel": "base", "localServer": "lmstudio", "localCloudTasks": [role]}
    o = codex_shim.parse(["-p", "test"])
    monkeypatch.setenv("CALLREC_ROLE", role)
    assert codex_shim.local(c) is None and codex_shim.cloud_now(c)
    assert 'model_provider="callrec_local"' not in codex_shim.model_args(o, c)
    monkeypatch.setenv("CALLREC_ROLE", "filing")
    assert codex_shim.local(c) and not codex_shim.cloud_now(c)
    assert 'model_provider="callrec_local"' in codex_shim.model_args(o, c)
    # Without a local model there is nothing to leave.
    monkeypatch.setenv("CALLREC_ROLE", role)
    assert not codex_shim.cloud_now({"localCloudTasks": [role]})


@pytest.mark.parametrize("cloud", ["analysis", ["nope"], [3]])
def test_bad_cloud_tasks_stop_processing(cloud):
    with pytest.raises(SystemExit, match="sent to OpenAI"):
        codex_shim.model_args({}, {"localModel": "base", "localCloudTasks": cloud})


@pytest.mark.parametrize("routes", ["x", ["a"], {"unknown": "a"}, {"analysis": 3}, {"analysis": "--help"}])
def test_bad_local_assignments_stop_processing(routes):
    with pytest.raises(SystemExit, match="task model"):
        codex_shim.model_args({}, {"localModel": "base", "localTaskModels": routes})


def test_assignment_without_a_default_never_selects_openai():
    with pytest.raises(SystemExit, match="default local model"):
        codex_shim.model_args({}, {"localTaskModels": {"analysis": "chosen"}})


def test_local_config_check():
    import cfg
    assert not cfg.check({"aiProvider": "openai", "localModel": "gpt-oss:20b", "localServer": "lmstudio", "localVision": True})
    assert not cfg.check({"aiProvider": "openai", "localModel": "q", "localServer": "http://localhost:8080/v1"})
    assert any("localServer" in x for x in cfg.check({"localServer": "http://u:p@h/v1"}))
    assert any("localServer" in x for x in cfg.check({"localServer": "ftp://x"}))
    assert any("localVision" in x for x in cfg.check({"localVision": "yes"}))
    assert any("localModel" in x for x in cfg.check({"aiProvider": "claude", "localModel": "q"}))
    assert any("localModel" in x for x in cfg.check({"claudePath": "/x/claude", "localModel": "q"}))   # Claude by its saved path


def test_local_status(tmp_path):
    import http.server
    import threading
    ids = {"data": [{"id": "gpt-oss:20b"}, {"id": "llama3:latest"}]}

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            self.send_response(200 if self.path == "/v1/models" else 404)
            self.end_headers()
            self.wfile.write(json.dumps(ids).encode())
    srv = http.server.HTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{srv.server_port}/v1"
    try:
        assert codex_shim.local_status({"model": "gpt-oss:20b", "url": url})[0] is True
        assert codex_shim.local_status({"model": "llama3", "url": url})[0] is True
        ok, note = codex_shim.local_status({"model": "qwen3:30b", "url": url})
        assert ok is False and "gpt-oss:20b" in note
    finally:
        srv.shutdown()
    assert codex_shim.local_status({"model": "x", "url": f"http://127.0.0.1:{free_port()}/v1"}, timeout=1)[0] is False


def test_no_images_for_a_text_model(tmp_path):
    (tmp_path / "f.png").write_bytes(b"\x89PNG\r\n")
    spec = {"cwd": str(tmp_path), "read": [f"{tmp_path}/**"], "hooks": {}, "no_images": True}
    rules = callrec_mcp.Rules(spec)
    with pytest.raises(callrec_mcp.Refused, match="can't look at images"):
        callrec_mcp.read_file(spec, rules, {"file_path": str(tmp_path / "f.png")})
    spec.pop("no_images")
    assert callrec_mcp.read_file(spec, rules, {"file_path": str(tmp_path / "f.png")})[0]["type"] == "image"


@e2e
@pytest.mark.parametrize("routes", [{}, {"analysis": "analysis:14b"}])
def test_e2e_local_model(call, tmp_path, model, monkeypatch, routes):
    # Set up only as the owner would (localModel + localServer): no OpenAI sign-in is asked for, the
    # requests go to the local server with the local model's name, web search and images are off.
    log = model([{"call": "read_file", "ns": "mcp__callrec", "args": {"file_path": "transcript.md"}},
                 {"say": "local done"}])
    port = re.search(r"127\.0\.0\.1:(\d+)", os.environ["CALLREC_CODEX_TEST_ARGS"]).group(1)
    monkeypatch.delenv("CALLREC_CODEX_TEST_ARGS")
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    monkeypatch.delenv("CODEX_API_KEY", raising=False)
    conf = tmp_path / "config.json"
    conf.write_text(json.dumps({"aiProvider": "openai", "localModel": "my-local:7b",
                                "localTaskModels": routes, "localServer": f"http://127.0.0.1:{port}/v1"}))
    monkeypatch.setenv("CALLREC_CONFIG", str(conf))
    monkeypatch.setenv("CALLREC_CALL_DIR", str(call))
    monkeypatch.setenv("CALLREC_ROLE", "analysis")
    s = session_settings.analysis_settings(str(call).lstrip("/"), sys.executable, os.path.join(PIPELINE, "session_wait.py"), "", True)
    r = subprocess.run([os.path.join(PIPELINE, "codex-claude"), "-p", "analyse", "--output-format", "json", "--settings", json.dumps(s),
                        "--tools", session_settings.analysis_tools(True), "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}'],
                       cwd=call, capture_output=True, text=True, timeout=240, env={**os.environ, "ENABLE_CLAUDEAI_MCP_SERVERS": "false"})
    assert json.loads(r.stdout)["result"] == "local done", r.stderr
    reqs = requests(log)
    assert not any("search" in x for x in reqs)
    expected = routes.get("analysis", "my-local:7b")
    assert reqs and all(x.get("model") == expected for x in reqs), [x.get("model") for x in reqs]


def test_local_bad_server_stops_the_run(tmp_path, monkeypatch, fake_codex):
    conf = tmp_path / "config.json"
    conf.write_text(json.dumps({"aiProvider": "openai", "localModel": "q", "localServer": "nonsense"}))
    monkeypatch.setenv("CALLREC_CONFIG", str(conf))
    monkeypatch.setattr(codex_shim, "login_shell_ok", lambda: None)
    with pytest.raises(SystemExit, match="localServer"):
        codex_shim.build(codex_shim.parse(["-p", "x"]), str(fake_codex), dict(os.environ), False, str(tmp_path))


def test_no_key_screenshots_for_a_text_model(monkeypatch):
    import keyframes
    monkeypatch.setattr(ai, "provider", lambda c: c.get("aiProvider") or "claude")
    assert keyframes.enabled({}) and keyframes.enabled({"aiProvider": "openai"})
    assert not keyframes.enabled({"aiProvider": "openai", "localModel": "q"})
    assert keyframes.enabled({"aiProvider": "openai", "localModel": "q", "localVision": True})
    assert keyframes.enabled({"aiProvider": "claude", "localModel": "q"})   # not in use with Claude


def test_a_local_model_server_far_away_needs_https():
    """Plain http carries the call's text readable: fine to this Mac or the owner's own network, never across the internet."""
    import cfg
    import util
    for ok in ("http://localhost:11434/v1", "http://127.0.0.1:8080/v1", "http://[::1]:1234/v1", "http://192.168.1.20:11434/v1",
               "http://10.0.0.5/v1", "http://172.20.1.1/v1", "http://100.100.1.2:11434/v1", "http://studio.local:1234/v1",
               "http://gpu-box:11434/v1", "https://models.example.com/v1", "https://203.0.113.9/v1"):
        assert util.plain_http_ok(ok), ok
        assert codex_shim.local({"localModel": "q", "localServer": ok})["url"] == ok
        assert not any("localServer" in x for x in cfg.check({"aiProvider": "openai", "localModel": "q", "localServer": ok})), ok
    for bad in ("http://models.example.com/v1", "http://93.184.216.34:8080/v1", "http://8.8.8.8/v1", "http://[2606:4700::1111]/v1",
                "http://172.32.0.1/v1", "http://localhost.example.com/v1"):
        assert not util.plain_http_ok(bad), bad
        c = {"aiProvider": "openai", "localModel": "q", "localServer": bad}
        assert codex_shim.local(c) is None and "https://" in codex_shim.local_problem(c)   # never OpenAI instead
        assert any("localServer" in x and "https://" in x for x in cfg.check(c)), bad


def _plan(guard=True, use=True):
    hooks = [codex_shim.REFUSE_BUILTINS, codex_shim.only_known(["mcp__notion__notion_fetch"])]
    if guard:
        hooks.append({"matcher": "^mcp__notion__notion_create_pages$",
                      "hooks": [{"type": "command", "command": codex_shim.gate("python3 guard.py", "/tmp/names.json")}]})
    return {"use": {"notion": {"notion-create-pages"}} if use else {}, "hooks": {"PreToolUse": hooks}}


def test_a_guarded_session_does_not_start_on_an_untested_codex():
    """Codex runs the guards as hooks, and how it treats hooks changes between releases: on a Codex
    newer than the tested one a session that only a guard holds back is refused, not run unguarded."""
    newer = (codex_shim.TESTED_TO[0], codex_shim.TESTED_TO[1] + 1)
    assert codex_shim.guarded(_plan()) and not codex_shim.guarded(_plan(guard=False)) and not codex_shim.guarded(_plan(use=False))
    assert codex_shim.untested_problem(codex_shim.TESTED_TO, _plan(), {}) == ""
    assert codex_shim.untested_problem((0, 1), _plan(), {}) == ""
    why = codex_shim.untested_problem(newer, _plan(), {})
    assert "%d.%d" % newer in why and "@%d.%d" % codex_shim.TESTED_TO in why and "allowUntestedCodex" in why
    assert codex_shim.untested_problem(None, _plan(), {})                       # a Codex that doesn't say: refused too
    # A session with no guard run by Codex (file tools only, or no tool at all) runs on any Codex.
    assert codex_shim.untested_problem(newer, _plan(guard=False), {}) == ""
    assert codex_shim.untested_problem(newer, _plan(use=False), {}) == ""
    # Only the owner's own true turns it off.
    assert codex_shim.untested_problem(newer, _plan(), {"allowUntestedCodex": True}) == ""
    for v in ("true", 1, "yes"):
        assert codex_shim.untested_problem(newer, _plan(), {"allowUntestedCodex": v})


def test_a_profile_cannot_allow_an_untested_codex():
    sh = open(os.path.join(os.path.dirname(HERE), "scripts", "install.sh")).read()
    skip = sh[sh.index("SKIP = ("):sh.index("skipped = sorted")]
    assert '"allowUntestedCodex"' in skip
