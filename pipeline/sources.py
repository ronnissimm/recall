#!/usr/bin/env python3
"""Your own sources for the call-start brief, set up from Settings (Before a call → Other sources),
without a conversation: a tool server of your own (an MCP server, like a CRM's, a contacts or
messages archive) and your own program (briefCommand).

  sources.py add <name> --command "<program and its arguments>" [--env KEY=VALUE ...] [--env-stdin]
                        (--env-stdin: more KEY=VALUE lines on stdin, one a line: the app gives
                        keys this way, so they are on no command line while the tools are looked for)
  sources.py add <name> --url <https://…>
                        adds the MCP server to the AI you use (`claude mcp add --scope user`, or
                        `codex mcp add`), then looks for its read-only tools (discover_tools.py scan),
                        which the brief then uses like those of any other connector: each server
                        has its own switch under Other sources, and ones that may cost money wait
                        for your OK. Prints JSON {"ok", "message", "tools"}.
  sources.py remove <name>   takes out a server added here (never one added another way)
  sources.py list            the servers added here, as JSON [{"name", "how", "target"}]
  sources.py test-command    runs briefCommand once with a made-up meeting, as the brief would, and
                             prints JSON {"ok", "seconds", "output", "error"}

What the server's tools may do is decided as for every connector (discover_tools.py: read-only
tools about people, companies, deals, conversations and meetings, by their names); adding a server
here gives it no more than that. Environment values (API keys) go to the AI's own settings only:
never into setup/sources-added.json, the log or the output.
"""
import contextlib
import fcntl
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ai  # noqa: E402
import cfg  # noqa: E402
import util  # noqa: E402

WORK = os.path.join(cfg.SUPPORT, "setup")
ADDED = os.path.join(WORK, "sources-added.json")
# A server's name as both CLIs and the brief's tool names take it (discover_tools.SERVER_NAME, and
# not one of the AI's own or this app's).
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,39}")
RESERVED = {"callrec", "codex_apps", "claude_ai", "notion", "gmail", "google_calendar"}
ENV = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,63}=[^\n\x00]{0,4000}")
SAMPLE = {"title": "Intro call: Dana Cohen (Acme)", "event": "Intro call", "meetingURL": "https://meet.google.com/abc-defg-hij",
          "people": [{"name": "Dana Cohen", "email": "dana.cohen@acme.example", "company": "Acme"}]}


def added():
    v = util.read_json(ADDED, [], list)
    return [x for x in v if isinstance(x, dict) and isinstance(x.get("name"), str)]


def _save(rows):
    os.makedirs(WORK, exist_ok=True)
    util.atomic_write_json(ADDED, rows, mode=0o600, indent=1)


def _cli(c, kind=None):
    """(program, env, "claude"|"codex") for the AI in use (or for `kind`), or None when it isn't installed."""
    if kind == "codex" or (kind is None and ai.openai(c)):
        import codex_shim
        codex = codex_shim.codex_path(c)
        return (codex, codex_shim.codex_env(codex), "codex") if codex else None
    claude = ai.claude_code(c)
    if not claude:
        return None
    import doctor
    return claude, doctor.claude_env(claude), "claude"


def add_args(kind, name, command=None, url=None, env=()):
    """The `mcp add` arguments for that CLI (without the program itself)."""
    env = list(env)
    if kind == "claude":
        a = ["mcp", "add", "--scope", "user"]
        if url:
            return a + ["--transport", "http", name, url]
        # -e takes several values, so the name goes before it (or -e would swallow the name).
        a.append(name)
        for e in env:
            a += ["-e", e]
        return a + ["--"] + command
    a = ["mcp", "add", name]
    if url:
        return a + ["--url", url]
    for e in env:
        a += ["--env", e]
    return a + ["--"] + command


def check(name, command=None, url=None, env=()):
    """What is wrong with what was typed ("" when nothing is)."""
    if not NAME.fullmatch(name or "") or "__" in name or name.lower() in RESERVED:
        return "Give it a short name: letters, digits, - or _ (like crm or my-notes)."
    if any(x.get("name") == name for x in added()):
        return f"There is already a source called {name}: remove it first, or pick another name."
    if url is not None:
        if not re.fullmatch(r"https://[^\s/@]+(/\S*)?", url) and not re.fullmatch(r"http://(localhost|127\.0\.0\.1)(:\d+)?(/\S*)?", url):
            return "The address must start with https:// (or http://localhost for a server on this Mac)."
        return ""
    if not command:
        return "Give the command that starts the server, like: npx -y @acme/crm-mcp"
    for e in env:
        if not ENV.fullmatch(e):
            return "Each environment line must look like KEY=value."
    return ""


def add(name, command=None, url=None, env=(), c=None, scan=True):
    c = cfg.load() if c is None else c
    problem = check(name, command, url, env)
    if problem:
        return {"ok": False, "message": problem, "tools": []}
    cli = _cli(c)
    if not cli:
        return {"ok": False, "message": f"{ai.cli(c)} isn't installed on this Mac.", "tools": []}
    prog, env_run, kind = cli
    # One the person added another way: never written over (codex replaces it) or later removed here.
    if _run(prog, ["mcp", "get", name], env_run, 60)[0] == 0:
        return {"ok": False, "message": f"{ai.cli(c)} already has a server called {name}: pick another name.", "tools": []}
    code, err = _run(prog, add_args(kind, name, command, url, env), env_run, 120)
    if code != 0:
        # The CLI's own words, without anything that was typed in as a secret (a short value could be
        # any word of it: then none of its words).
        values = [e.split("=", 1)[1] for e in env]
        if code is None or any(0 < len(v) < 4 for v in values):
            err = ""
        for v in values:
            if v:
                err = err.replace(v, "…")
        return {"ok": False, "message": f"{ai.cli(c)} refused it: " + (err.splitlines() or ["no reason given"])[-1][:300], "tools": []}
    try:
        with _locked():
            _save(added() + [{"name": name, "how": "url" if url else "command", "ai": kind, "target": target(command, url)}])
    except OSError:
        _run(prog, remove_args(kind, name), env_run, 60)   # not kept track of: not left behind either
        return {"ok": False, "message": f"Couldn't keep track of {name} here, so it wasn't added.", "tools": []}
    if not scan:
        return {"ok": True, "message": f"Added {name}.", "tools": []}
    return {"ok": True, **found_for(name, c)}


def _run(prog, args, env, secs):
    """(exit code, what it said); (None, "") when it couldn't run or took too long."""
    try:
        r = subprocess.run([prog] + args, capture_output=True, text=True, errors="replace", env=env,
                           stdin=subprocess.DEVNULL, timeout=secs, cwd=tempfile.gettempdir())
    except (OSError, subprocess.TimeoutExpired):
        return None, ""
    return r.returncode, (r.stderr or "").strip() + "\n" + (r.stdout or "").strip()


def remove_args(kind, name):
    return ["mcp", "remove", "--scope", "user", name] if kind == "claude" else ["mcp", "remove", name]


@contextlib.contextmanager
def _locked():
    os.makedirs(WORK, mode=0o700, exist_ok=True)
    fd = os.open(os.path.join(WORK, "sources-added.lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def target(command, url):
    """What Settings shows for it: the program, or the address without its query (either can hold a key)."""
    if url:
        return re.sub(r"[?#].*", "", url)[:300]
    return (os.path.basename(command[0]) + (" …" if len(command) > 1 else ""))[:300]


def same(server, name):
    """A found server is the one added: the CLIs may write - as _ in tool names."""
    import discover_tools
    def k(x):
        return discover_tools.plain(x).replace("-", "_").casefold()
    return k(server) == k(name)


def found_for(name, c):
    """Looks for the new server's tools now (discover_tools.py scan) and says what the brief uses."""
    import discover_tools
    if discover_tools.scan(c) is None:
        return {"message": f"Added {name}. Its tools will show here after the next check.", "tools": []}
    f = discover_tools.found(c)
    rows = [(key, words, s) for key, words in (("using", ""), ("ask", " (they may cost money: press Use below to allow them)"))
            for s in f.get(key, [])]
    # The exact name first: "crm" must not take a claude.ai connector's "claude_ai_crm" tools.
    exact = [x for x in rows if x[2].get("server", "").replace("-", "_").casefold() == name.replace("-", "_").casefold()]
    for key, words, s in exact or [x for x in rows if same(x[2].get("server", ""), name)]:
        tools = [t.get("label") or t.get("name") for t in s.get("tools", [])]
        return {"message": f"Added {name}: the brief can look up {len(tools)} thing(s) with it{words}.", "tools": tools}
    return {"message": f"Added {name}, but none of its tools reads about people, companies or meetings, so the brief "
                       "doesn't use it. If it should, check the server is running and press Check again.", "tools": []}


def remove(name, c=None):
    c = cfg.load() if c is None else c
    rows = added()
    row = next((x for x in rows if x.get("name") == name), None)
    if not row:
        return {"ok": False, "message": f"{name} wasn't added here, so it isn't removed here."}
    kind = "codex" if row.get("ai") == "codex" else "claude"
    who = "Codex" if kind == "codex" else "Claude Code"
    # The CLI it was added to, even after a switch to the other AI: the server keeps its keys there.
    cli = _cli(c, kind)
    if not cli:
        return {"ok": False, "message": f"{name} was added to {who}, which isn't installed now, so it can't be removed here."}
    prog, env_run, _ = cli
    code, said = _run(prog, remove_args(kind, name), env_run, 60)
    if code != 0:
        gone = code is not None and _run(prog, ["mcp", "get", name], env_run, 60)[0] not in (0, None)
        if not gone:
            return {"ok": False, "message": f"{who} couldn't remove {name}."}
    with _locked():
        _save([x for x in added() if x.get("name") != name])
    return {"ok": True, "message": f"Removed {name}."}


def test_command(c=None):
    """briefCommand once, with a made-up meeting, as the brief runs it."""
    import brief
    c = cfg.load() if c is None else c
    cmd = brief.command(c)
    if not cmd:
        v = c.get("briefCommand")
        set_ = (isinstance(v, str) and v.strip()) or (isinstance(v, list) and v)
        return {"ok": False, "seconds": 0, "output": "",
                "error": "The program isn't there or can't run (it must be executable)." if set_ else "No program is set."}
    secs = c.get("briefCommandSeconds", brief.COMMAND_SECONDS)
    secs = secs if isinstance(secs, (int, float)) and not isinstance(secs, bool) and 1 <= secs <= 120 else brief.COMMAND_SECONDS
    t = time.monotonic()
    try:
        r = subprocess.run(cmd, input=json.dumps(SAMPLE), capture_output=True, text=True, errors="replace", timeout=secs,
                           cwd=tempfile.gettempdir())
    except subprocess.TimeoutExpired:
        return {"ok": False, "seconds": round(time.monotonic() - t, 1), "output": "",
                "error": f"It took longer than {secs:g} s (briefCommandSeconds), so the brief would skip it."}
    except OSError as e:
        return {"ok": False, "seconds": 0, "output": "", "error": f"It couldn't start: {e.strerror or e}"}
    out = (r.stdout or "").strip()
    took = round(time.monotonic() - t, 1)
    if r.returncode != 0:
        return {"ok": False, "seconds": took, "output": out[:2000],
                "error": f"It ended with exit code {r.returncode}: " + ((r.stderr or "").strip().splitlines() or [""])[-1][:300]}
    if not out:
        return {"ok": False, "seconds": took, "output": "", "error": "It printed nothing, so the brief would get nothing from it."}
    return {"ok": True, "seconds": took, "output": out[:2000], "error": ""}


def main(argv):
    if argv == ["list"]:
        print(json.dumps([{k: x.get(k, "") for k in ("name", "how", "target")} for x in added()], ensure_ascii=False))
        return 0
    if argv == ["test-command"]:
        print(json.dumps(test_command(), ensure_ascii=False))
        return 0
    if len(argv) == 2 and argv[0] == "remove":
        r = remove(argv[1])
        print(json.dumps(r, ensure_ascii=False))
        return 0 if r["ok"] else 1
    if len(argv) >= 4 and argv[0] == "add":   # (name, then at least --url/--command and its value)
        name, rest = argv[1], argv[2:]
        command = url = None
        env = []
        i = 0
        while i < len(rest):
            if rest[i] == "--url" and i + 1 < len(rest):
                url = rest[i + 1].strip()
            elif rest[i] == "--command" and i + 1 < len(rest):
                try:
                    command = shlex.split(rest[i + 1])
                except ValueError:
                    print(json.dumps({"ok": False, "message": "The command has an unclosed quote.", "tools": []}))
                    return 1
            elif rest[i] == "--env-stdin":
                env += [l.strip() for l in sys.stdin.read().splitlines() if l.strip()]
                i += 1
                continue
            elif rest[i] == "--env" and i + 1 < len(rest):
                env.append(rest[i + 1])
            else:
                print(__doc__, file=sys.stderr)
                return 2
            i += 2
        if (url is None) == (command is None):
            print(__doc__, file=sys.stderr)
            return 2
        r = add(name, command, url, env)
        print(json.dumps(r, ensure_ascii=False))
        return 0 if r["ok"] else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
