#!/usr/bin/env python3
"""Which AI the owner uses: Claude (Claude Code, the default) or OpenAI (the Codex CLI), set by
"aiProvider" in config.json. With OpenAI, every part of the pipeline that runs "claude" runs
codex-claude instead (codex_shim.py), which takes the same arguments and keeps the same limits.

  ai.py path      the "claude" to run (Claude Code, or codex-claude), or nothing when it isn't installed
  ai.py name      what to call it in messages: "Claude" or "Codex"
  ai.py cli       the program's name: "Claude Code" or "Codex"
  ai.py provider  "claude" or "openai"
  ai.py installed {"claude": true|false, "openai": true|false}
  ai.py signed-out <file>...  exit 0 when one of the files reads as the CLI's "signed out" error
                              (a JSON output file: its "result" only), else 1

The rest is for the scripts that run "claude" headless themselves (brief, explain, gcal, doctor,
find_notion, suggest_types): one way to spot a signed-out CLI, one environment, one set of
"no tools at all" flags, and one way to take the CLI down with the helper.
"""
import json
import os
import re
import shutil
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
SHIM = os.path.join(HERE, "codex-claude")


def provider(c):
    """The owner's choice ("aiProvider"); with none, whichever one is installed (Claude Code when both
    are: the app's first run asks then, and saves the answer)."""
    v = c.get("aiProvider") if isinstance(c, dict) else None
    if v in ("claude", "openai"):
        return v
    c = c if isinstance(c, dict) else {}
    # Set up with Claude Code before (its path saved): still Claude, even if that path went stale,
    # so the calls never move to another company's AI without the owner choosing it.
    if claude_code(c) or (isinstance(c.get("claudePath"), str) and c["claudePath"].strip()):
        return "claude"
    import codex_shim
    return "openai" if codex_shim.codex_path(c if isinstance(c, dict) else {}) else "claude"


def installed(c):
    """{"claude": bool, "openai": bool}: which of the two this Mac has."""
    import codex_shim
    c = c if isinstance(c, dict) else {}
    return {"claude": bool(claude_code(c)), "openai": bool(codex_shim.codex_path(c))}


def openai(c):
    return provider(c) == "openai"


def name(c):
    return "Codex" if openai(c) else "Claude"


def cli(c):
    return "Codex" if openai(c) else "Claude Code"


def claude_code(c):
    p = c.get("claudePath", "") if isinstance(c, dict) else ""
    if isinstance(p, str) and p and os.access(p, os.X_OK):
        return p
    for p in [shutil.which("claude") or "", os.path.expanduser("~/.local/bin/claude"),
              os.path.expanduser("~/.claude/local/claude"), "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]:
        if p and os.access(p, os.X_OK):
            return p
    return ""


def path(c):
    """The program the pipeline runs as "claude", or "" when the chosen AI isn't installed."""
    if openai(c):
        import codex_shim
        return SHIM if codex_shim.codex_path(c) and os.access(SHIM, os.X_OK) else ""
    return claude_code(c)


# The CLI's own words when it is signed out or its sign-in ran out, as Claude Code and Codex print
# them: "Not logged in · Please run /login", "Invalid API key · Please run /login", "OAuth token has
# expired", "API Error: 401 {...authentication_error...}", "Your credentials could not be refreshed",
# "run claude auth login" / "codex login". Only these phrases, never words a call can be about
# ("the session expired", "error 401 from the API", "sign in again", "single sign-on
# authentication"). A 401 counts only as the CLI's own HTTP status, never as any three digits.
AUTH_RE = re.compile(
    r"not logged in|please run /login\b|invalid api key|authentication_error|oauth token (?:has expired|revoked)"
    r"|(?:credentials|access token) could not be refreshed|\bclaude auth login\b|\bcodex login\b"
    r"|(?m:^\W*(?:error:\s*)?authentication failed\b)"
    r"|api error:? 401\b|\bhttp(?:/[\d.]+)? 401\b|\b401 unauthorized\b|\"status\": ?401\b",
    re.I)
# How a run's final result starts when the CLI itself failed (not a report that quotes a call).
CLI_ERROR = ("API Error", "Not logged in", "Invalid API key", "OAuth token")


def signed_out(text):
    return bool(AUTH_RE.search(text or ""))


def result_signed_out(j):
    """A run's final JSON result says the CLI is signed out: only when the run itself failed
    (is_error) or the result is the CLI's own error line, never a session's report that quotes a
    call about signing in."""
    if not isinstance(j, dict):
        return False
    r = str(j.get("result") or "")
    return (j.get("is_error") is True or r.lstrip().startswith(CLI_ERROR)) and signed_out(r)


def signed_out_message(claude):
    """The message for a signed-out CLI; `claude` is the program that ran (see words)."""
    return f"{words(claude)[1]} is signed out. Use the Call Recorder menu → Sign in…"


def words(claude):
    """(name, cli) for messages about the program that ran: ("Claude", "Claude Code"), or ("Codex",
    "Codex") when it is codex-claude (OpenAI)."""
    return ("Codex", "Codex") if is_codex(claude) else ("Claude", "Claude Code")


def is_codex(claude):
    """Whether `claude` is codex-claude (OpenAI's Codex in Claude Code's place)."""
    return os.path.basename(claude or "") == "codex-claude"


def hook_only_tools(claude, tools):
    """--allowedTools for a session whose tools run only on its guard's "allow" (a PreToolUse hook on
    every tool, nothing in `allow`). Claude Code runs such a tool on the hook's "allow"; Codex can call
    only the tools it was given (codex_shim.py), and its guards fail closed there (hook_gate.py),
    so with Codex they are named. Never with Claude Code: there a guard that fails or times out would
    let an allowed tool through."""
    return ["--allowedTools", ",".join(tools)] if is_codex(claude) and tools else []


def connector_place(c=None):
    """Where the owner connects Gmail, Google Calendar and Notion: claude.ai, or Codex (Settings →
    Connect, which adds the server to Codex)."""
    if c is None:
        import cfg
        c = cfg.load()
    return "Codex (Settings → Connect)" if openai(c) else "claude.ai"


def env(claude, **extra):
    """This process's environment for running `claude`: its own folder first on PATH (Claude Code's
    installer puts node beside it), plus `extra`."""
    e = dict(os.environ)
    e["PATH"] = os.path.dirname(claude) + ":" + e.get("PATH", "/usr/bin:/bin")
    e.update(extra)
    return e


# No MCP server at all: not the owner's, not the claude.ai connectors (the env switch below).
NO_MCP = ("--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}')
NO_MCP_ENV = {"ENABLE_CLAUDEAI_MCP_SERVERS": "false"}


def no_tools(tools=""):
    """The flags for a session that reads untrusted text: only these built-in tools (none by
    default) and no MCP server. Pass NO_MCP_ENV in its environment too."""
    return ["--tools", tools, *NO_MCP]


def stop_with_children(first=None):
    """The app stops a helper (SIGTERM) when its answer is no longer wanted: make this process a
    group of its own and take every child (the "claude" it runs) down with it. first: what to do
    before that (deleting what the run left on disk)."""
    import signal
    try:
        os.setpgrp()
    except OSError:
        return

    def stop(*_):
        try:
            if first:
                first()
        finally:
            os.killpg(0, signal.SIGKILL)
    signal.signal(signal.SIGTERM, stop)


def _signed_out_file(path):
    try:
        with open(path, errors="replace") as f:
            text = f.read()
    except OSError:
        return False
    try:
        j = json.loads(text)
    except ValueError:
        return signed_out(text)
    return result_signed_out(j)


if __name__ == "__main__":
    if sys.argv[1:2] == ["signed-out"] and len(sys.argv) > 2:
        sys.exit(0 if any(_signed_out_file(p) for p in sys.argv[2:]) else 1)
    import cfg
    c = cfg.load()
    what = sys.argv[1] if len(sys.argv) == 2 else ""
    if what == "path":
        print(path(c))
    elif what == "name":
        print(name(c))
    elif what == "cli":
        print(cli(c))
    elif what == "provider":
        print(provider(c))
    elif what == "installed":
        import json
        print(json.dumps(installed(c)))
    else:
        sys.exit(__doc__)
