#!/usr/bin/env python3
"""Runs OpenAI's Codex CLI in place of Claude Code, for owners who chose OpenAI ("aiProvider": "openai").

Every part of the pipeline starts Claude Code the same few ways (claude -p with settings, tools and
MCP options; claude mcp list; claude auth login; a conversation for setup). When the owner chose
OpenAI, the "claude" those parts run is `codex-claude` (this file), which takes the same arguments
and runs `codex` with the same limits:

  claude -p PROMPT [options]   codex exec, headless, nothing saved, the owner's Codex config ignored
  claude [options] [PROMPT]    codex, a conversation in Terminal (Set up with Claude)
  claude mcp list              the owner's Codex MCP servers, in Claude Code's format (Notion,
                               Gmail and Google Calendar under the claude.ai names the app knows)
  claude auth login            codex login

What a session may do comes from the same Claude-style settings (--settings, --tools,
--allowedTools, --strict-mcp-config), translated:

  * Codex's own shell, web search, plugins, image viewer and agents are turned off, and so are the
    owner's ChatGPT apps but those a session is given (see "ChatGPT apps" below). Files and
    web search go through callrec_mcp.py, which applies the Read/Edit rules and runs the Read and
    WebSearch hooks (session_wait.py, search_guard.py) as Claude Code would.
  * An allowed MCP tool (mcp__claude_ai_Notion__notion-fetch, mcp__hubspot__search…) loads only its
    server, with only the allowed tools turned on. claude.ai's Notion, Gmail and Google Calendar
    connectors are the owner's Codex servers for mcp.notion.com, gmailmcp.googleapis.com and
    calendarmcp.googleapis.com (the same servers, with the same tool names).
  * Hooks on MCP tools (notion_guard.py) run as Codex hooks, a hook on every tool (".*") on every
    MCP tool. Codex lets a tool call through when a PreToolUse hook crashes, times out or refuses
    without a reason, so each one runs through hook_gate.py: any failure refuses, and the guard sees
    the tool's Claude-style name (mcp__claude_ai_Gmail__create_draft), whatever Codex calls it.
    Codex's MCP resource tools (which would reach every enabled server past enabled_tools) are
    always refused by a hook.
  * --output-format stream-json is written from `codex exec --json`: each MCP call and its answer as
    Claude Code shows them, by the names the caller gave (gcal.py and gmail_draft.py read answers
    from there).

What Codex still loads of the owner's own setup, which Call Recorder can't turn off from here: their
global instructions (~/.codex/AGENTS.md), hooks (~/.codex/hooks.json) and skills. These are the
owner's own, like ~/.claude/CLAUDE.md with Claude Code; a call folder's .codex, .agents and
AGENTS.md are removed before every session (process.sh), as its .claude and CLAUDE.md are.

If this Codex can't turn its shell off or run hooks, nothing runs (it is too old).
"""
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

# claude.ai connector name → the hosts of the same MCP server for Codex, and a word in a server's name.
CONNECTORS = {
    "Notion": (("mcp.notion.com",), "notion"),
    "Gmail": (("gmailmcp.googleapis.com",), "gmail"),
    "Google_Calendar": (("calendarmcp.googleapis.com",), "calendar"),
}
LABELS = {"Notion": "Notion", "Gmail": "Gmail", "Google_Calendar": "Google Calendar"}
# Codex features that give a session tools of its own: all off (those this Codex has).
OFF = ("shell_tool", "unified_exec", "apps", "plugins", "remote_plugin", "browser_use", "browser_use_external",
       "in_app_browser", "computer_use", "image_generation", "multi_agent", "multi_agent_v2", "goals", "view_image",
       "memories", "sleep_tool", "tool_suggest", "code_mode", "code_mode_host", "js_repl", "standalone_web_search",
       "request_permissions_tool", "workspace_dependencies", "skill_mcp_dependency_install", "code_mode_only",
       # Questions and messages to the owner from inside a session (the message_user tools).
       "default_mode_request_user_input", "send_message_to_user_async",
       # MCP tools named without mcp__: every hook matcher here would miss them.
       "non_prefixed_mcp_tool_names",
       # Skills read from the Mac, and a search tool put in front of the session's own (0.179).
       "host_skills_read", "pathless_host_skills", "prefer_search_mcp")
REQUIRED = ("shell_tool", "hooks")
FILE_TOOLS = {"Read": ("read_file", "list_files", "search_files"), "Glob": ("list_files",), "Grep": ("search_files",),
              "Write": ("write_file",), "Edit": ("edit_file", "write_file")}
CLAUDE_ALIASES = re.compile(r"^(sonnet|opus|haiku|fable|default|best|opusplan)(\[.*\])?$|^claude", re.I)
PRE_GUARD_TIMEOUT = 60
# Claude Code loads a connector's tools with ToolSearch first; Codex has them, or its own tool_search.
SEARCH_NOTE = ("Where these instructions say to load a tool with ToolSearch, skip that step: call the tool directly "
               "(Codex names it mcp__<server>__<tool>; if it isn't listed, find it with tool_search).")
# The instructions were written for Claude Code's tool names.
TOOL_NOTE = ("Where these instructions name the Read, Write, Edit, Glob, Grep, WebSearch or Bash tool, use the "
             "callrec tools instead: read_file (images too), write_file, edit_file, list_files, search_files, "
             "web_search and run_command (if they aren't listed, find them with tool_search). Nothing else can read "
             "or write files here: apply_patch and the shell are not available.")


# ---- finding codex ----------------------------------------------------------------------------

def config():
    try:
        import cfg
        return cfg.load()
    except Exception:
        return {}


def codex_path(c=None):
    c = config() if c is None else c
    cands = [os.environ.get("CALLREC_CODEX", ""), c.get("codexPath") if isinstance(c.get("codexPath"), str) else "",
             shutil.which("codex") or "", os.path.expanduser("~/.local/bin/codex"), "/opt/homebrew/bin/codex",
             "/usr/local/bin/codex", os.path.expanduser("~/.npm-global/bin/codex"), os.path.expanduser("~/.volta/bin/codex"),
             os.path.expanduser("~/.bun/bin/codex")]
    for p in cands:
        if p and os.access(p, os.X_OK) and not os.path.isdir(p):
            return p
    return ""


def codex_env(codex):
    env = dict(os.environ)
    # An npm-installed codex is a node script: its node lives next to it (launchd's PATH lacks it).
    env["PATH"] = ":".join([os.path.dirname(codex), os.path.expanduser("~/.local/bin"), "/opt/homebrew/bin",
                            "/usr/local/bin", env.get("PATH", "/usr/bin:/bin")])
    return env


def login_shell_ok():
    """Codex runs every hook in the owner's login shell; the guards' commands are POSIX shell, which
    PowerShell can't run (and then no guard would run at all)."""
    try:
        import pwd
        sh = os.path.basename(pwd.getpwuid(os.getuid()).pw_shell or "").lower()
    except (ImportError, KeyError, OSError):
        return
    if sh.startswith(("pwsh", "powershell")):
        raise SystemExit("codex-claude: Codex runs Call Recorder's guards in your login shell, and PowerShell can't run "
                         "them: set your login shell to zsh (chsh -s /bin/zsh) to use Codex here.")


def quiet_shell(env, work):
    """`env` for a headless run: Codex starts each hook in the owner's login shell, and a start-up file
    of theirs that prints (~/.zshenv, BASH_ENV) would put text before a guard's answer, which Codex
    then can't read, and so runs the call as the model wrote it. No start-up file of theirs is read."""
    env = dict(env)
    shell = os.path.join(work, "shell")
    os.makedirs(shell, mode=0o700, exist_ok=True)
    env["ZDOTDIR"] = shell
    for k in ("BASH_ENV", "ENV"):
        env.pop(k, None)
    return env


def codex_home():
    return os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex")


def test_args():
    """Extra codex arguments for the tests (a stand-in model server), as a JSON list."""
    try:
        v = json.loads(os.environ.get("CALLREC_CODEX_TEST_ARGS") or "[]")
        return [str(x) for x in v] if isinstance(v, list) else []
    except ValueError:
        return []


def features(codex, env):
    """The feature names this Codex knows (`codex features list`)."""
    try:
        r = subprocess.run([codex, "features", "list"], capture_output=True, text=True, timeout=60, env=env,
                           stdin=subprocess.DEVNULL)
    except Exception:
        return set()
    return {l.split()[0] for l in r.stdout.splitlines() if l.strip() and re.match(r"^[a-z0-9_.]+\s", l)}


# The first Codex seen to put a guard's updatedInput in place of the model's input (on MCP tools and
# ChatGPT apps): a session whose guard rebuilds the input (gmail_draft.py, email_style.py) needs it.
REWRITES_FROM = (0, 169)


def codex_version(codex, env):
    """(major, minor) of this Codex, or None when it doesn't say."""
    try:
        r = subprocess.run([codex, "--version"], capture_output=True, text=True, timeout=30, env=env, stdin=subprocess.DEVNULL)
    except Exception:
        return None
    m = re.search(r"(\d+)\.(\d+)", r.stdout or "")
    return (int(m.group(1)), int(m.group(2))) if m else None


# The newest Codex the guards were run against end to end (test_codex.py's e2e tests; CI installs
# exactly this one). Every guard rests on how Codex treats hooks and on which tools of its own it
# offers, and both change between releases (0.177 added the message_user tools). On a newer Codex a
# session whose guards Codex itself runs is not started (untested_problem).
TESTED_TO = (0, 179)


def newer_file():
    import cfg
    return os.path.join(cfg.SUPPORT, "setup", "codex-untested.json")


def note_newer(v):
    """Says once per Codex version, on stderr (the run's log), that this Codex is newer than the one
    the guards were tested with, and keeps that in Support/setup/codex-untested.json (removed again
    on a tested Codex). A session that needs no guard run by Codex still runs; one that does is
    stopped by build() (untested_problem). Returns the line it printed, or ""."""
    path = newer_file()
    try:
        if v is None or v <= TESTED_TO:
            if os.path.lexists(path):
                os.unlink(path)
            return ""
        this, tested = "%d.%d" % v, "%d.%d" % TESTED_TO
        try:
            with open(path, encoding="utf-8") as f:
                if json.load(f).get("version") == this:
                    return ""
        except (OSError, ValueError, AttributeError):
            pass
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        tmp = f"{path}.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"version": this, "tested": tested, "at": int(time.time())}, f)
        os.replace(tmp, path)
    except OSError:
        return ""
    line = (f"codex-claude: Codex {this} is newer than the newest one Call Recorder's guards were tested with "
            f"({tested}). Sessions that write to Notion or Gmail, or read them under a guard, wait until Call "
            "Recorder is updated.")
    print(line, file=sys.stderr)
    return line


def guarded(p):
    """The session has tools of the owner's servers or apps that only a guard holds back, and Codex
    is what runs that guard (a PreToolUse hook through hook_gate.py). callrec_mcp.py runs the file
    and web-search guards itself, whatever Codex does: a session with only those is not one."""
    return bool(p.get("use")) and any(
        "hook_gate.py" in x.get("command", "") and "--only" not in shlex.split(x.get("command", ""))
        for h in (p.get("hooks") or {}).get("PreToolUse", []) for x in h.get("hooks", []))


def untested_problem(v, p, c):
    """Why this session must not start on this Codex ("" when it may). Every guard Codex runs rests on
    how that Codex treats hooks: it runs a call whose hook it drops, can't read or misses by name, and
    that has changed between releases. So on a Codex newer than TESTED_TO (or one that doesn't say its
    version) a guarded session is refused, and the call waits; the owner can say otherwise
    (allowUntestedCodex, in the settings file only)."""
    if not guarded(p) or (v is not None and v <= TESTED_TO):
        return ""
    if isinstance(c, dict) and c.get("allowUntestedCodex") is True:
        return ""
    this = "%d.%d" % v if v else "of an unknown version"
    return (f"Codex {this} is newer than the newest one Call Recorder's guards were tested with (%d.%d), so this "
            "step, which writes to or reads your Notion or mail under a guard, was not started. Update Call "
            "Recorder (Settings → AI and updates → Check now); if there is no update yet, install the tested "
            "Codex (npm install -g @openai/codex@%d.%d), or set allowUntestedCodex to true in the settings file "
            "to run without that assurance." % (*TESTED_TO, *TESTED_TO))


def feature_args(have, apps=False):
    """Codex's features for a session: hooks on, everything in OFF off; with `apps`, the owner's
    ChatGPT apps on (app_args then turns on only the ones the session uses)."""
    missing = [f for f in REQUIRED if f not in have]
    if missing:
        raise SystemExit("This Codex is too old for Call Recorder (it can't turn off " + ", ".join(missing)
                         + "): update it with `npm install -g @openai/codex` or `brew upgrade codex`.")
    out = ["--enable", "hooks"]   # the guards are hooks: on, whatever the owner's config says
    if apps:
        out += ["--enable", "apps"]
    for f in OFF:
        # App tool calls run through Codex's code-mode host: it stays on with apps (code_mode, the
        # model's own code tool, stays off).
        if f in have and not (apps and f in ("apps", "code_mode_host")):
            out += ["--disable", f]
    return out


# ---- TOML for -c ------------------------------------------------------------------------------

_TOML_CTRL = {c: f"\\u{c:04x}" for c in list(range(0x20)) + [0x7f] if chr(c) not in "\n\t\r\b\f"}


def toml(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return json.dumps(v)
    if isinstance(v, str):
        # A TOML basic string: JSON's escapes, but UTF-8 as is (JSON's \\uD83D\\uDE00 surrogate pairs aren't
        # TOML) and every control character as \\uXXXX.
        return json.dumps(v, ensure_ascii=False).translate(_TOML_CTRL)
    if isinstance(v, (list, tuple)):
        return "[" + ", ".join(toml(x) for x in v) + "]"
    if isinstance(v, dict):
        return "{" + ", ".join(f"{toml(str(k))} = {toml(x)}" for k, x in v.items() if x is not None) + "}"
    raise ValueError(f"can't write {type(v).__name__} as TOML")


# ---- the owner's Codex MCP servers ------------------------------------------------------------

def user_servers(codex, env):
    """{name: its table} from the owner's Codex config (as written, when Python can read TOML), else
    from `codex mcp list --json`. Each also has "_auth" (Codex's auth status) when known."""
    global READ_TOML
    tables = {}
    READ_TOML = not os.path.exists(os.path.join(codex_home(), "config.toml"))
    try:
        try:
            import tomllib
        except ImportError:   # Python 3.10
            import tomli as tomllib
        with open(os.path.join(codex_home(), "config.toml"), "rb") as f:
            t = tomllib.load(f).get("mcp_servers")
        if isinstance(t, dict):
            tables = {k: dict(v) for k, v in t.items() if isinstance(v, dict)}
        READ_TOML = True
    except Exception:
        tables = {}
    listed = None
    try:
        r = subprocess.run([codex, "mcp", "list", "--json"], capture_output=True, text=True, timeout=60, env=env,
                           stdin=subprocess.DEVNULL)
        listed = json.loads(r.stdout) if r.returncode == 0 else None
    except Exception:
        listed = None
    global LISTED
    LISTED = isinstance(listed, list)
    out = {}
    for s in listed if isinstance(listed, list) else []:
        if not isinstance(s, dict) or not isinstance(s.get("name"), str):
            continue
        name, tr = s["name"], s.get("transport") or {}
        t = tables.get(name)
        if t is None:
            t = {k: v for k, v in tr.items() if k != "type" and v not in (None, [], {})}
        t = dict(t)
        t["_auth"] = s.get("auth_status")
        t["_enabled"] = s.get("enabled", True)
        out[name] = t
    for name, t in tables.items():
        out.setdefault(name, {**t, "_auth": None, "_enabled": t.get("enabled", True)})
    return out


READ_TOML = True   # whether the last user_servers() could read the owner's config.toml (or there is none)
LISTED = True   # whether the last user_servers() could ask Codex (else auth states are unknown)


# ---- the owner's ChatGPT apps (connectors) ---------------------------------------------------
# Signed in with ChatGPT, Codex has the owner's ChatGPT apps (Gmail, Google Calendar, a CRM...) as one
# built-in server, codex_apps: a tool there is "<namespace>.<tool>" (gmail.create_draft), and Codex's
# hooks name it mcp__codex_apps__<namespace>__<tool>. In Call Recorder's settings an app is a server
# of its own, codex_apps_<namespace> (mcp__codex_apps_notes_app__search), so every rule that works on
# servers works on it. ChatGPT's Gmail and Google Calendar apps have the same tools as Google's own
# servers: with no Gmail or Google Calendar server of the owner's own in Codex, they stand in for
# claude.ai's connectors (no OAuth client of their own needed).
APPS = "codex_apps"
APP_PREFIX = "codex_apps_"
# claude.ai connector → the ChatGPT app's namespace (Notion's app has other tools than Notion's server).
APP_FOR = {"Gmail": "gmail", "Google_Calendar": "google_calendar"}
# Tools that go to the ChatGPT app even when the owner has a server of their own for it: the one
# Connect adds is read-only (gmail.readonly), so only the app can make a draft.
APP_FIRST = {("Gmail", "create_draft")}
APPS_FRESH = 6 * 3600   # the list of apps is read again after this long (or when one is missing)
APPS_RETRY = 600        # a missing app is looked for again at most this often


def apps_file():
    import cfg
    return os.path.join(cfg.SUPPORT, "setup", "codex-apps.json")


def apps_from_status(servers):
    """{namespace: {"id": app id, "name": app name}} from app-server's mcpServerStatus/list data:
    the owner's own apps only (not OpenAI's built-in ones, connector_openai_…/implicit links)."""
    out = {}
    for srv in servers if isinstance(servers, list) else []:
        if not isinstance(srv, dict) or srv.get("name") != APPS:
            continue
        tools = srv.get("tools")
        for t in (tools.values() if isinstance(tools, dict) else tools if isinstance(tools, list) else []):
            if not isinstance(t, dict) or not isinstance(t.get("name"), str) or "." not in t["name"]:
                continue
            meta = t.get("_meta") if isinstance(t.get("_meta"), dict) else {}
            cid, link = meta.get("connector_id"), str(meta.get("link_id") or "")
            ns = t["name"].split(".", 1)[0]
            if not (isinstance(cid, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,80}", cid) and re.fullmatch(r"[a-z0-9_]{1,40}", ns)):
                continue
            if cid.startswith("connector_openai_") or link.startswith("implicit_link"):
                continue
            name = meta.get("connector_name") if isinstance(meta.get("connector_name"), str) else ns
            out.setdefault(ns, {"id": cid, "name": re.sub(r"[\x00-\x1f]", "", name)[:40]})
    return out


def app_server_status(codex, env, timeout=20):
    """app-server's mcpServerStatus/list (every page), or None when it didn't answer."""
    try:
        os.makedirs(os.path.dirname(apps_file()), mode=0o700, exist_ok=True)
        # Never in the session's own folder (a call folder): Codex reads project settings from there.
        p = subprocess.Popen([codex, "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, text=True, env=env, start_new_session=True,
                             cwd=os.path.dirname(apps_file()))
    except OSError:
        return None
    import threading

    def kill():
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
    timer = threading.Timer(timeout, kill)
    timer.start()

    def send(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    def answer(i):
        for line in p.stdout:
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if isinstance(m, dict) and m.get("id") == i:
                return m.get("result") if "result" in m else None
        return None
    try:
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"clientInfo": {"name": "call-recorder", "version": "1"}}})
        if answer(1) is None:
            return None
        send({"jsonrpc": "2.0", "method": "initialized"})
        out, cursor = [], None
        for n in range(2, 12):
            send({"jsonrpc": "2.0", "id": n, "method": "mcpServerStatus/list",
                  "params": {"detail": "toolsAndAuthOnly", **({"cursor": cursor} if cursor else {})}})
            r = answer(n)
            if not isinstance(r, dict) or not isinstance(r.get("data"), list):
                return None
            out += r["data"]
            cursor = r.get("nextCursor")
            if not cursor:
                return out
        return None
    except (OSError, ValueError):
        return None
    finally:
        timer.cancel()
        try:
            p.stdin.close()
        except (OSError, ValueError):
            pass
        kill()
        p.wait()


APPS_KEEP = 24 * 3600   # how long a list is kept after Codex's apps server began failing or listing nothing


def save_apps(apps, failing=0, unknown=False):
    """Saves the list; `failing`: since when Codex's apps server hasn't answered well (0: it did);
    `unknown`: it has never answered."""
    import util
    try:
        os.makedirs(os.path.dirname(apps_file()), mode=0o700, exist_ok=True)
        util.atomic_write_json(apps_file(), {"at": time.time(), "failing": failing, "apps": apps,
                                             **({"unknown": True} if unknown else {})})
    except OSError:
        pass


def valid_apps(v):
    """Only well-formed entries: they go into -c options (app_args)."""
    out = {}
    for ns, a in (v.items() if isinstance(v, dict) else []):
        if isinstance(ns, str) and re.fullmatch(r"[a-z0-9_]{1,40}", ns) and isinstance(a, dict) \
                and isinstance(a.get("id"), str) and re.fullmatch(r"[A-Za-z0-9_-]{1,80}", a["id"]):
            out[ns] = {"id": a["id"], "name": a["name"][:40] if isinstance(a.get("name"), str) else ns}
    return out


def apps_index(codex, env, need=(), force=False):
    """{namespace: {"id", "name"}} of the owner's ChatGPT apps: from Support/setup/codex-apps.json
    while it is fresh and has every app in `need` (or was looked for lately), else from Codex (and
    saved there). `force`: ask Codex now (the owner just connected one)."""
    if "CALLREC_CODEX_TEST_APPS" in os.environ:
        try:
            return valid_apps(json.loads(os.environ["CALLREC_CODEX_TEST_APPS"]))
        except ValueError:
            return {}
    try:
        with open(apps_file(), encoding="utf-8") as f:
            saved = json.load(f)
        at, apps = float(saved.get("at") or 0), valid_apps(saved.get("apps"))
    except (OSError, ValueError, TypeError, AttributeError):
        at, apps = 0, {}
    age = time.time() - at
    if not force and 0 <= age < APPS_FRESH and (all(n in apps for n in need) or age < APPS_RETRY):
        return apps
    if not codex:
        return apps
    return update_apps(app_server_status(codex, env), apps)


def apps_ok(codex, env):
    """Whether this Codex may use the owner's ChatGPT apps (see build)."""
    if "CALLREC_CODEX_TEST_APPS" in os.environ and not codex:
        return True
    v = codex_version(codex, env) if codex else None
    return v is not None and v >= REWRITES_FROM


def update_apps(status, previous):
    """Saves and returns the apps in app-server's answer `status`. No answer, or an apps server that
    failed or has no tools listed yet (sign-in ran out, ChatGPT down, still starting): the previous
    list is kept, and not asked for again for a while (the brief can't wait on it every time). An
    answer with no apps server at all (Codex signed in with an API key now, apps off): no apps."""
    srv = next((x for x in status or [] if isinstance(x, dict) and x.get("name") == APPS), None)
    if status is None or (previous and srv is not None and (srv.get("toolsError") or not srv.get("tools"))):
        if not os.path.exists(apps_file()) or saved_unknown():
            # Never answered: unknown (apps_known), and not asked again for a while (APPS_RETRY).
            save_apps({}, unknown=True)
            return {}
        since = saved_failing() or time.time()
        if time.time() - since < APPS_KEEP:
            save_apps(previous, since)
            return previous
        save_apps({}, since)   # failing for a day: no apps
        return {}
    apps = apps_from_status(status)
    save_apps(apps)
    return apps


def saved_failing():
    """Since when Codex's apps server hasn't answered well (0: it did, last time)."""
    try:
        with open(apps_file(), encoding="utf-8") as f:
            return float(json.load(f).get("failing") or 0)
    except (OSError, ValueError, TypeError, AttributeError):
        return 0.0


def saved_unknown():
    try:
        with open(apps_file(), encoding="utf-8") as f:
            return json.load(f).get("unknown") is True
    except (OSError, ValueError, TypeError, AttributeError):
        return False


def apps_known():
    """Whether Codex has ever answered about the owner's apps (a saved list, even an empty one)."""
    return "CALLREC_CODEX_TEST_APPS" in os.environ or (os.path.exists(apps_file()) and not saved_unknown())


def saved_apps():
    try:
        with open(apps_file(), encoding="utf-8") as f:
            return valid_apps(json.load(f).get("apps"))
    except (OSError, ValueError, TypeError, AttributeError):
        return {}


def connector_server(label, servers):
    hosts, _word = CONNECTORS[label]
    try:   # the tests' stand-in servers run locally, with no URL
        t = json.loads(os.environ.get("CALLREC_CODEX_TEST_CONNECTORS") or "{}").get(label)
        if t in servers:
            return t
    except (ValueError, AttributeError):
        pass
    # An enabled one first: a turned-off copy mustn't hide it.
    for name, t in sorted(servers.items(), key=lambda kv: (kv[1].get("_enabled", True) is False, kv[0])):
        try:
            host = (urllib.parse.urlparse(str(t.get("url") or "")).hostname or "").lower()
        except ValueError:
            host = ""
        if host in hosts:
            return name
    return None


def usable(t):
    """Whether the owner's server can answer: on, and signed in (or its state unknown)."""
    return t.get("_enabled", True) is not False and t.get("_auth") != "not_logged_in"


def is_openai_app(apps, ns):
    """Whether the owner's app `ns` is OpenAI's own (Gmail / Google Calendar: connector_…), not
    another app of that name."""
    a = (apps or {}).get(ns) if ns else None
    return isinstance(a, dict) and str(a.get("id", "")).startswith("connector_") \
        and not str(a.get("id", "")).startswith("connector_openai_")


def split_tool(name, servers, apps=None):
    """("server", "tool") for a Claude-style MCP tool name, or None when no Codex server has it. A
    ChatGPT app's tool is (APPS, "<namespace>.<tool>") (see apps_index)."""
    m = re.match(r"^mcp__(.+?)__(.+)$", name)
    if not m:
        return None
    server, tool = m.group(1), m.group(2)
    apps = apps or {}
    c = re.match(r"^claude_ai_(.+)$", server)
    if c and c.group(1) in CONNECTORS:
        s = connector_server(c.group(1), servers)
        ns = APP_FOR.get(c.group(1))
        # Only OpenAI's own Gmail / Google Calendar app (connector_…), never another app of that name.
        ok = is_openai_app(apps, ns) and re.fullmatch(r"[A-Za-z0-9_-]+", tool)
        if s and not (ok and ((c.group(1), tool) in APP_FIRST or not usable(servers[s]))):
            return s, tool
        return (APPS, f"{ns}.{tool}") if ok else None
    if server == APPS:
        return None   # Codex's own name: never a server of the owner's
    if server.startswith(APP_PREFIX) and server not in servers and not any(sanitize(s) == server for s in servers):
        ns = server[len(APP_PREFIX):]
        return (APPS, f"{ns}.{tool}") if ns in apps and re.fullmatch(r"[A-Za-z0-9_-]+", tool) else None
    if server in servers:
        return server, tool
    for s in servers:   # the name as Codex shows it to the model ("my-crm" → "my_crm")
        if sanitize(s) == server:
            return s, tool
    return None


def sanitize(s):
    return re.sub(r"[^A-Za-z0-9_]", "_", s)


def name_re(s):
    """A regex for a server or tool name however Codex spells it (hyphens and dots may be underscores)."""
    return "".join("[-_.]" if ch in "-_." else re.escape(ch) for ch in s)


def tool_variants(tool):
    return list(dict.fromkeys([tool, tool.replace("-", "_"), tool.replace("_", "-")]))


# ---- reading Claude-style arguments -----------------------------------------------------------

VALUE = {"-p", "--print", "--model", "--system-prompt", "--append-system-prompt", "--settings", "--setting-sources",
         "--tools", "--allowedTools", "--allowed-tools", "--disallowedTools", "--mcp-config", "--max-turns",
         "--output-format", "--session-id", "--add-dir", "--permission-mode"}
FLAGS = {"--strict-mcp-config", "--no-session-persistence", "--verbose"}


def parse(argv):
    o = {"prompt": None, "print": False, "positional": []}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-p", "--print"):
            o["print"] = True
            if i + 1 < len(argv) and argv[i + 1] not in VALUE and argv[i + 1] not in FLAGS:
                o["prompt"] = argv[i + 1]
                i += 1
        elif a in VALUE:
            if i + 1 >= len(argv):
                raise SystemExit(f"{a} needs a value")
            o.setdefault(a, []).append(argv[i + 1])
            i += 1
        elif a in FLAGS:
            o[a] = True
        elif a.startswith("-"):
            raise SystemExit(f"codex-claude: unknown option {a}")
        else:
            o["positional"].append(a)
        i += 1
    if o["prompt"] is None and o["positional"]:
        o["prompt"] = o["positional"][-1]
    return o


def one(o, k, default=None):
    v = o.get(k)
    return v[-1] if v else default


def load_settings(o):
    s = one(o, "--settings")
    if not s:
        return {}
    try:
        if s.lstrip().startswith("{"):
            return json.loads(s)
        with open(s) as f:
            return json.load(f)
    except Exception as e:
        raise SystemExit(f"codex-claude: settings don't read ({e})")


def rule(entry):
    """("Read", "/abs/path/**") for "Read(//abs/path/**)"; ("mcp__x__y", None) for a tool name."""
    m = re.match(r"^([A-Za-z]+)\((.*)\)$", entry, re.S)
    if not m:
        return entry, None
    tool, arg = m.group(1), m.group(2)
    if tool in ("Read", "Edit", "Write") and arg.startswith("//"):
        arg = arg[1:]
    elif tool in ("Read", "Edit", "Write") and arg.startswith("~/"):
        arg = os.path.expanduser(arg)
    return tool, arg


def split_list(vals):
    out = []
    for v in vals or []:
        out += [x.strip() for x in re.split(r"[,\s]+", v) if x.strip()] if "(" not in v else [v]
    return out


# ---- the translation --------------------------------------------------------------------------

# Codex's own tools that no feature turns off: its MCP resource tools (they reach every enabled server's
# resources, past enabled_tools), the conversation's thread tools (they read other Codex sessions),
# apply_patch (refused by the read-only sandbox, but only after reading the file: an oracle) and the
# message_user namespace (Codex 0.177: request_user_input and its siblings put a question or a message
# in front of the owner; nobody is there in a headless run, and a session's text reaches the owner only
# through the recorder's files).
RESOURCE_TOOLS = (r"^(read_mcp_resource|list_mcp_resources|list_mcp_resource_templates|apply_patch"
                  r"|mcp__codex_tui__.*|message_user|message_user(__|\.).*|request_user_input"
                  r"|send_message_to_user_async|send_user_message_async)$")


# Codex drops a hook that is still running when its own timeout ends, and the call then runs. The
# guards have the gate's limit inside Codex's; these two hooks have no gate and nothing waits on
# them, so a stalled machine (swap, a sleeping disk) gets ten minutes before Codex gives up on them.
PLAIN_HOOK_TIMEOUT = 600
# The gated guards (Notion, Gmail draft, style, search): the gate itself ends a slow guard at
# PRE_GUARD_TIMEOUT and refuses, but its clock starts only once Python is up. Codex's own limit lets
# the call run when it passes, so it is as far away as the plain hooks': a stalled Mac can't open it.
GATED_HOOK_TIMEOUT = max(PLAIN_HOOK_TIMEOUT, PRE_GUARD_TIMEOUT + 30)

REFUSE_BUILTINS = {"matcher": RESOURCE_TOOLS,
                   "hooks": [{"type": "command", "command": 'echo "Not available here." >&2; exit 2',
                              "timeout": PLAIN_HOOK_TIMEOUT}]}


def fail_closed(cmd):
    """`cmd` as a hook command that refuses (exit 2) whatever way it fails: Codex runs a call whose
    hook couldn't start, was killed or exited with anything but 0 or 2."""
    return (f"{cmd} || {{ s=$?; [ \"$s\" -eq 2 ] || echo 'refused: the guard gate failed' >&2; exit 2; }}")


def gate(cmd, names=None, must_allow=False):
    """A PreToolUse command that refuses (exit 2) when the guard fails, crashes or runs out of time.
    `names`: a file of {Codex's spelling of a tool: its Claude-style name}, so the guard sees the name
    it was written for (mcp__claude_ai_Gmail__create_draft, not mcp__my_gmail__create_draft)."""
    return fail_closed(" ".join(shlex.quote(x) for x in (
        sys.executable, "-I", os.path.join(HERE, "hook_gate.py"), *(("--names", names) if names else ()),
        *(("--must-allow",) if must_allow else ()), str(PRE_GUARD_TIMEOUT), cmd)))


def codex_spelling(server, tool):
    """The tool's name as Codex passes it to hooks: mcp__<server>__<tool>, anything but letters,
    digits and _ as _ (hook_gate.py compares names this way, case aside); a ChatGPT app's
    "<namespace>.<tool>" as <namespace>__<tool>."""
    if server == APPS and "." in tool:
        tool = tool.replace(".", "__", 1)
    return f"mcp__{sanitize(server)}__{sanitize(tool)}".lower()


def hook_rx(server, tool):
    """A Codex hook matcher for exactly this tool (Rust regex)."""
    if server == APPS and "." in tool:
        ns, t = tool.split(".", 1)
        return f"mcp__{APPS}__{name_re(ns)}__{name_re(t)}"
    return f"mcp__{name_re(server)}__{name_re(tool)}"


# A Claude Code matcher that takes every tool.
EVERY = ("", "*", ".*")
# callrec_mcp.py's tools by the Claude Code tool each stands for (what a guard on every tool sees).
CALLREC_NAMES = {"read_file": "Read", "list_files": "Glob", "search_files": "Grep", "write_file": "Write",
                 "edit_file": "Edit", "web_search": "WebSearch", "run_command": "Bash"}


def only_known(names):
    """A PreToolUse hook on every MCP tool that refuses any name but `names` (regexes)."""
    rx = "(?:" + "|".join(names) + ")" if names else "(?!)"
    cmd = fail_closed(" ".join(shlex.quote(x) for x in (sys.executable, "-I", os.path.join(HERE, "hook_gate.py"), "--only", rx)))
    return {"matcher": "^mcp__", "hooks": [{"type": "command", "command": cmd, "timeout": PLAIN_HOOK_TIMEOUT}]}


def plan(o, servers, cwd, interactive, names_path=None, apps=None):
    """What the Codex session gets: {"files": spec for callrec_mcp, "servers": {name: tools}, "ask": {...},
    "hooks": codex hooks table, "names": {Codex spelling: Claude-style name}}. `names_path` is where
    build() writes "names", for the guards (gate). `apps`: the owner's ChatGPT apps (apps_index), for
    a headless run only ("apps" in the result: the app ids it turns on)."""
    apps = {} if interactive else (apps or {})
    st = load_settings(o)
    perms = st.get("permissions") or {}
    allow, deny, ask = list(perms.get("allow") or []), list(perms.get("deny") or []), list(perms.get("ask") or [])
    allow += split_list(o.get("--allowedTools")) + split_list(o.get("--allowed-tools"))
    deny += split_list(o.get("--disallowedTools"))
    builtins = None   # --tools: the built-in tools that exist at all ("" = none)
    if o.get("--tools") is not None:
        builtins = set(split_list(o.get("--tools")))
    denied_names = {rule(d)[0] for d in deny if rule(d)[1] is None}

    class Denied:
        """A deny rule names a tool, a whole server ("mcp__S", "mcp__S__*") or a tool."""
        def __contains__(self, t):
            if t in denied_names:
                return True
            m = re.match(r"^(mcp__.+?)__", t)
            return bool(m) and (m.group(1) in denied_names or m.group(1) + "__*" in denied_names)
    denied = Denied()

    def builtin_ok(t):
        return t not in denied and (builtins is None or t in builtins)

    spec = {"cwd": cwd, "read": [], "write": [], "deny_read": [], "deny_write": [], "tools": [], "commands": [],
            "hooks": {}, "env": {k: v for k, v in os.environ.items() if k.startswith("CALLREC_") or k in ("PATH", "HOME", "USER", "TMPDIR", "LANG")}}
    names = []
    for a in allow:
        tool, arg = rule(a)
        if tool in ("Read", "Edit", "Write") and arg:
            (spec["read"] if tool == "Read" else spec["write"]).append(arg)
            if tool == "Read":
                for t in ("Read", "Glob", "Grep"):
                    if builtin_ok(t):
                        names += FILE_TOOLS[t]
            elif builtin_ok("Edit") or builtin_ok("Write"):
                names += FILE_TOOLS["Edit"]
        elif tool == "Bash" and arg and builtin_ok("Bash"):
            spec["commands"].append(arg)
            names.append("run_command")
    for d in deny:
        tool, arg = rule(d)
        if tool == "Read" and arg:
            spec["deny_read"].append(arg)
        elif tool in ("Edit", "Write") and arg:
            spec["deny_write"].append(arg)
    if interactive:
        # In a conversation the owner is there: Claude Code would ask about anything else; here the
        # settings file's folder is what setup reads and writes.
        pass
    hooks = st.get("hooks") or {}
    codex_hooks = {}
    for event in ("PreToolUse", "PostToolUse"):
        for h in hooks.get(event) or []:
            matcher = h.get("matcher", "")
            cmds = [x.get("command") for x in h.get("hooks") or [] if x.get("type", "command") == "command" and x.get("command")]
            every = matcher in EVERY
            if every:
                # Every tool, as with Claude Code: every MCP tool of this session, callrec's file tools
                # too (the guard sees them as Read, Write…: CALLREC_NAMES). Codex's matchers are Rust
                # regexes: no lookaround (a matcher that doesn't compile is skipped, and the call runs).
                # Such a guard decides alone, as with Claude Code where its tools aren't in `allow`
                # (ai.hook_only_tools names them to Codex only so that they exist): it must say allow.
                rx = "^mcp__"
            elif matcher in ("Read", "WebSearch"):
                if event == "PreToolUse":
                    spec["hooks"].setdefault(matcher, []).extend(cmds)
                continue
            else:
                if re.search(r"[|*()\[\]+?^$\\{}]", matcher):
                    # A pattern: Codex would need it translated, and a guard left out lets its tools run.
                    raise SystemExit(f"codex-claude: hook matcher {matcher!r} isn't supported")
                st_ = split_tool(matcher, servers, apps)
                if not st_:
                    continue
                rx = f"^{hook_rx(*st_)}$"
            if event == "PreToolUse":
                # Codex lets the call through when a hook crashes or times out: the gate turns both into a refusal.
                cmds = [gate(c, names_path, every) for c in cmds]
            codex_hooks.setdefault(event, []).append(
                {"matcher": rx, "hooks": [{"type": "command", "command": c, "timeout": GATED_HOOK_TIMEOUT} for c in cmds]})
    # Codex's own MCP resource tools reach every enabled server's resources, past enabled_tools: never.
    codex_hooks.setdefault("PreToolUse", []).append(
        REFUSE_BUILTINS)
    # WebSearch: only with a hook that says allow (callrec_mcp requires it), as with Claude Code,
    # where it is never in `allow` and only the guard's "allow" lets a search run.
    if builtin_ok("WebSearch") and "WebSearch" in spec["hooks"]:
        names.append("web_search")
    spec["tools"] = list(dict.fromkeys(names))

    use, asks, names = {}, {}, {}
    strict = o.get("--strict-mcp-config") or os.environ.get("ENABLE_CLAUDEAI_MCP_SERVERS") == "false"
    extra = one(o, "--mcp-config")
    if extra:
        try:
            if json.loads(extra).get("mcpServers"):
                raise SystemExit("codex-claude: --mcp-config with servers isn't supported")
        except ValueError:
            raise SystemExit("codex-claude: --mcp-config doesn't read")
    for lst, into in ((allow, use), (ask if interactive else [], asks)):
        for a in lst:
            tool, arg = rule(a)
            if arg is not None or not tool.startswith("mcp__") or tool in denied:
                continue
            # Claude Code: with --strict-mcp-config and no servers given, no MCP tool exists at all.
            if strict:
                continue
            st_ = split_tool(tool, servers, apps)
            if st_ and (st_[0] == APPS or servers[st_[0]].get("_enabled", True) is not False):   # one the owner turned off stays off
                into.setdefault(st_[0], set()).add(st_[1])
                k = codex_spelling(*st_)
                if k not in names or tool.startswith("mcp__claude_ai_"):   # the connector's own name wins
                    names[k] = tool
    # Denied tools by server (for the owner's other servers in a conversation, see server_tables).
    deny_by = {}
    for d in deny:
        tool, arg = rule(d)
        if arg is None and tool.startswith("mcp__"):
            st_ = split_tool(tool, servers, apps) if not tool.endswith("__*") else None
            if st_:
                deny_by.setdefault(st_[0], set()).add(st_[1])
    if not interactive and (APPS in use or any(h["matcher"].startswith("^mcp__") for h in codex_hooks.get("PreToolUse", []))):
        # A guard is attached by the tool's name: if Codex ever spells a name another way (a shortened
        # long name, a renamed server), the guard wouldn't run and the call would. So every MCP call
        # whose name isn't one of the exact tools this session was given is refused. A ChatGPT app is
        # turned on whole (Codex can't turn on some of its tools only): its other tools are refused here.
        known = [hook_rx(s_, t) for s_, ts in use.items() for t in sorted(ts)]
        known += [f"mcp__callrec__{name_re(t)}" for t in spec["tools"]]
        codex_hooks["PreToolUse"].append(only_known(known))
    off = {s_ for s_ in servers if any(("mcp__" + x) in denied_names or ("mcp__" + x + "__*") in denied_names
                                        for x in (s_, sanitize(s_)))}
    for label in CONNECTORS:
        s_ = connector_server(label, servers)
        if s_ and ("mcp__claude_ai_" + label in denied_names or "mcp__claude_ai_" + label + "__*" in denied_names):
            off.add(s_)
    for t in spec["tools"]:
        names[codex_spelling("callrec", t)] = CALLREC_NAMES.get(t, t)
    on_apps = sorted({apps[t.split(".", 1)[0]]["id"] for t in use.get(APPS, ()) if t.split(".", 1)[0] in apps})
    return {"files": spec, "use": use, "ask": asks, "hooks": codex_hooks, "deny": deny_by, "off": off, "names": names,
            "apps": on_apps, "app_ids": {ns: a["id"] for ns, a in apps.items()}}


def server_tables(p, servers, spec_path, interactive=False):
    out = {}
    if interactive:
        # In a conversation the owner is there, and Claude Code shows their other connectors too, asking
        # before each use: the owner's other servers stay as they set them, with every call asked about
        # (their own approval settings dropped), denied tools off, and a denied server off.
        for name, t in servers.items():
            if name not in p["use"] and name not in p["ask"]:
                u = {k: v for k, v in t.items() if not k.startswith("_") and k not in (
                    "enabled_tools", "default_tools_approval_mode", "tools")}
                u["default_tools_approval_mode"] = "prompt"
                # -c merges into config.toml: an approval the owner set per tool would stay unless it is
                # written over here, one by one.
                own = t.get("tools") if isinstance(t.get("tools"), dict) else {}
                if own:
                    u["tools"] = {k: {"approval_mode": "prompt"} for k in own}
                if p.get("deny", {}).get(name):
                    u["disabled_tools"] = sorted({v for x in p["deny"][name] for v in tool_variants(x)}
                                                 | set(u.get("disabled_tools") or []))
                if name in p.get("off", set()):
                    u["enabled"] = False
                out[name] = u
    for name in sorted((set(p["use"]) | set(p["ask"])) - {APPS}):   # apps: app_args
        t = {k: v for k, v in servers[name].items() if not k.startswith("_") and k not in (
            "enabled", "enabled_tools", "disabled_tools", "default_tools_approval_mode", "tools", "required")}
        tools = sorted({v for x in p["use"].get(name, set()) | p["ask"].get(name, set()) for v in tool_variants(x)})
        t["enabled"] = True
        t["enabled_tools"] = tools
        t["default_tools_approval_mode"] = "approve"
        if p["ask"].get(name):
            t["tools"] = {v: {"approval_mode": "prompt"} for x in p["ask"][name] if x not in p["use"].get(name, set())
                          for v in tool_variants(x)}
        out[name] = t
    if p["files"]["tools"]:
        out["callrec"] = {"command": sys.executable, "args": ["-I", os.path.join(HERE, "callrec_mcp.py")],
                          "env": {"CALLREC_MCP_SPEC": spec_path}, "enabled": True,
                          "enabled_tools": p["files"]["tools"], "default_tools_approval_mode": "approve",
                          "startup_timeout_sec": 30, "tool_timeout_sec": 600}
    return out


def app_args(p):
    """-c options that turn on only the ChatGPT apps this session uses. Codex can't turn on some of an
    app's tools only (per-tool enabled hides every tool, per-tool approval_mode is ignored), so each
    used app is on whole with its tools approved, and only_known (a must-allow guard on every MCP
    tool) refuses every tool of it the session wasn't given. Nothing an app marks destructive runs."""
    out = ["-c", "apps._default.enabled=false"]
    for i in p.get("apps") or []:
        out += ["-c", f"apps.{i}.enabled=true", "-c", f'apps.{i}.default_tools_approval_mode="approve"',
                "-c", f"apps.{i}.destructive_enabled=false"]
    return out


def wanted_apps(o, servers):
    """The ChatGPT app namespaces a headless run's allowed tools may need (none: Codex isn't asked)."""
    st = load_settings(o)
    allow = list((st.get("permissions") or {}).get("allow") or []) + split_list(o.get("--allowedTools")) \
        + split_list(o.get("--allowed-tools"))
    need = set()
    for a in allow:
        m = re.match(r"^mcp__(.+?)__(.*)$", a)
        if not m:
            continue
        server = m.group(1)
        c = re.match(r"^claude_ai_(.+)$", server)
        own = connector_server(c.group(1), servers) if c and c.group(1) in APP_FOR else None
        if c and c.group(1) in APP_FOR and (not own or not usable(servers[own]) or (c.group(1), m.group(2)) in APP_FIRST):
            need.add(APP_FOR[c.group(1)])
        elif server.startswith(APP_PREFIX) and server not in servers:
            need.add(server[len(APP_PREFIX):])
    return need


def search_env(env):
    """What the search session needs to sign in as the owner (Codex passes an MCP server only a few
    variables of its own)."""
    keep = {"PATH", "HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "CODEX_HOME", "OPENAI_API_KEY", "CODEX_API_KEY",
            "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "no_proxy",
            "all_proxy", "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS"}
    keep |= set(filter(None, os.environ.get("CALLREC_CODEX_TEST_ENV", "").split(",")))
    return {k: v for k, v in env.items() if k in keep}


def cfg_text(c, k):
    v = c.get(k)
    return v.strip() if isinstance(v, str) and v.strip() else None


# A model on this Mac instead of OpenAI's ("localModel"): Codex talks to the server's OpenAI-style
# Responses API (Ollama 0.13.3 on, LM Studio 0.3.29 on, or any server that speaks it at a URL).
LOCAL_SERVERS = {"ollama": "http://localhost:11434/v1", "lmstudio": "http://localhost:1234/v1"}
# No user:password@ in it (it would be printed in Check everything).
LOCAL_URL = re.compile(r"^https?://[^\s/@]+(/\S*)?$")
LOOPBACK = re.compile(r"^https?://(localhost|127(\.\d{1,3}){3}|\[::1\])(:\d+)?(/|$)", re.I)


def local_requested(c):
    """The owner set a local model (it may still be set up wrong: local_problem)."""
    return bool(cfg_text(c if isinstance(c, dict) else {}, "localModel"))


def local_server(c):
    """The server's address from "localServer" (default Ollama's), or None when it isn't one."""
    server = cfg_text(c, "localServer") or "ollama"
    if server.lower() in LOCAL_SERVERS:
        return LOCAL_SERVERS[server.lower()]
    # Without TLS only to this Mac or the owner's own network: never a call's text across the internet in the clear.
    import util
    return server.rstrip("/") if LOCAL_URL.match(server) and util.plain_http_ok(server) else None


TASKS = ("analysis", "filing", "refile", "explain", "summarize")


def cloud_tasks(c):
    """The tasks the owner sends to OpenAI while the rest stay on the local model ("localCloudTasks")."""
    v = (c.get("localCloudTasks") or []) if isinstance(c, dict) else []
    return [t for t in v if t in TASKS] if isinstance(v, list) else []


def cloud_now(c):
    """This run (CALLREC_ROLE) is one of those tasks: it runs on OpenAI's models, signed in, as without
    a local model."""
    return local_requested(c if isinstance(c, dict) else {}) and os.environ.get("CALLREC_ROLE") in cloud_tasks(c)


def local(c):
    """{"model", "url", "vision"} when the owner runs a local model through Codex (and this task isn't
    one sent to OpenAI), else None."""
    c = c if isinstance(c, dict) else {}
    if not local_requested(c) or not local_server(c) or cloud_now(c):
        return None
    return {"model": cfg_text(c, "localModel"), "url": local_server(c), "vision": c.get("localVision") is True}


def local_problem(c):
    """Why a local model that was asked for can't be used ("" when it can, or none was asked for):
    then nothing runs, rather than the call going to OpenAI instead."""
    routes = (c.get("localTaskModels") or {}) if isinstance(c, dict) else {}
    if not isinstance(routes, dict) or any(
            role not in TASKS
            or not isinstance(model, str) or model.strip().startswith("-") or "\x00" in model
            for role, model in routes.items()):
        return "Check the task model IDs in Settings → AI → Local model."
    if routes and not local_requested(c):
        return "Choose a default local model or clear the task assignments in Settings → AI → Local model."
    cloud = c.get("localCloudTasks") if isinstance(c, dict) else None
    if cloud is not None and not (isinstance(cloud, list) and all(t in TASKS for t in cloud)):
        return "Check the tasks sent to OpenAI in Settings → AI → Local model."
    if local_requested(c) and not local_server(c):
        return ("localServer isn't a server address this can use: \"ollama\", \"lmstudio\", http://host:port/v1 for "
                "a server on this Mac or your own network, or https:// for one further away "
                "(Settings → AI → Local model)")
    return ""


def apps_allowed(c=None):
    """ChatGPT apps need OpenAI's servers: never with a local model."""
    return not local_requested(config() if c is None else c)


def off_mac(loc):
    """A note when the "local" server isn't on this Mac (the call's text goes over the network)."""
    return "" if LOOPBACK.match(loc["url"]) else " (not on this Mac: the call's text goes to that server)"


def local_args(loc):
    """Codex's provider options for the local server: no OpenAI sign-in, no key."""
    provider = {"name": "Local model", "base_url": loc["url"], "wire_api": "responses"}
    return ["-c", "model_providers.callrec_local=" + toml(provider), "-c", 'model_provider="callrec_local"',
            "-m", loc["model"]]


def local_status(loc, timeout=5):
    """(ok, note) for the local server: answering, and serving the model (None: couldn't tell)."""
    import urllib.request
    try:
        with urllib.request.urlopen(loc["url"] + "/models", timeout=timeout) as r:
            j = json.loads(r.read(1 << 20) or b"{}")
    except Exception as e:
        return False, f"no answer at {loc['url']} ({type(e).__name__}): start Ollama or LM Studio's server"
    ids = {str(m.get("id"))[:80] for m in (j.get("data") or [])[:500] if isinstance(m, dict)} if isinstance(j, dict) else set()
    want = loc["model"]
    if want in ids or (":" not in want and want + ":latest" in ids):
        return True, f"{want} at {loc['url']}" + off_mac(loc)
    if not ids:
        return None, f"the server at {loc['url']} lists no models"
    return False, f"{want} isn't on the server (it has {', '.join(sorted(ids)[:5])}): pull it, or pick one of those"


def model_args(o, c):
    problem = local_problem(c)
    if problem:
        raise SystemExit("codex-claude: " + problem)
    loc = local(c)
    if loc:
        task = os.environ.get("CALLREC_ROLE")
        loc["model"] = cfg_text(c.get("localTaskModels", {}), task) or loc["model"]
        return local_args(loc)
    want = one(o, "--model")
    fast = one(o, "--max-turns") == "1"
    # process.sh asks for a lighter model for the filing session ("filingModel", a Claude name such
    # as "sonnet"): with Codex that is "openaiFilingModel" (or the usual model) at low reasoning effort.
    # Without --model the filing session runs like the analysis session.
    filing = bool(want) and os.environ.get("CALLREC_ROLE") == "filing"
    model = None
    if filing and cfg_text(c, "openaiFilingModel"):
        model = cfg_text(c, "openaiFilingModel")
    elif want and not CLAUDE_ALIASES.match(want):
        model = want   # already an OpenAI model name
    elif filing:
        model = cfg_text(c, "openaiModel")
    else:
        model = (fast and cfg_text(c, "openaiFastModel")) or cfg_text(c, "openaiModel")
    out = ["-m", model] if model else []
    if fast or filing:
        out += ["-c", 'model_reasoning_effort="low"']
    return out


def instructions(o):
    parts = [x for x in (one(o, "--system-prompt"), one(o, "--append-system-prompt")) if x]
    return "\n\n".join(parts)


def model_name(server, tool):
    """How Codex shows an MCP tool to the model: mcp__<server>__<tool> (a ChatGPT app's tool as
    mcp__codex_apps__<namespace>_<tool>)."""
    if server == APPS and "." in tool:
        ns, t = tool.split(".", 1)
        return f"mcp__{APPS}__{ns}_{sanitize(t)}"
    return f"mcp__{sanitize(server)}__{sanitize(tool)}"


def name_note(p):
    """For instructions that name tools as Claude Code knows them: what each is called here."""
    rows = []
    for server, tools in sorted((p.get("use") or {}).items()):
        for t in sorted(tools):
            claude = (p.get("names") or {}).get(codex_spelling(server, t))
            if claude and claude != model_name(server, t):
                rows.append(f"- {claude} is {model_name(server, t)} here")
    if not rows:
        return ""
    return "Where these instructions name a tool, it may have another name here:\n" + "\n".join(rows[:60])


def build(o, codex, env, interactive, work):
    c = config()
    strict = o.get("--strict-mcp-config") or os.environ.get("ENABLE_CLAUDEAI_MCP_SERVERS") == "false"
    # No MCP tool can be used (plan() drops them all): don't ask every server for its state.
    servers = {} if strict and not interactive else user_servers(codex, env)
    if interactive and not (LISTED and READ_TOML):
        # The conversation loads the owner's config: without knowing its servers they can't be made to ask.
        raise SystemExit("codex-claude: couldn't read your Codex servers (`codex mcp list` or ~/.codex/config.toml): "
                         "check that Codex works, then try again")
    login_shell_ok()
    if local_problem(c):
        raise SystemExit("codex-claude: " + local_problem(c))
    cwd = os.getcwd()
    names_path = os.path.join(work, "names.json")
    loc = local(c)
    # ChatGPT apps need a ChatGPT sign-in: not with a local model.
    # Not for a task sent to OpenAI either: with a local model set, apps_allowed() says none everywhere.
    need = set() if interactive or strict or local_requested(c) else wanted_apps(o, servers)
    # An app is turned on whole: only the guards hold back its other tools, so apps are used only on a
    # Codex whose hooks are known to run on app calls. On an older one the session runs without them.
    apps = apps_index(codex, env, need) if need and apps_ok(codex, env) else {}
    p = plan(o, servers, cwd, interactive, names_path, apps)
    if loc:
        # Web search is OpenAI's own tool, run on their servers: none with a local model. A model that
        # can't see images gets told so instead of a picture its server would refuse.
        p["files"]["tools"] = [t for t in p["files"]["tools"] if t != "web_search"]
        if not loc["vision"]:
            p["files"]["no_images"] = True
    fd = os.open(names_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(p["names"], f)
    PLAN.clear()
    PLAN.update(p, servers=servers)
    spec_path = os.path.join(work, "spec.json")
    if p["files"]["tools"]:
        if "web_search" in p["files"]["tools"]:
            p["files"]["search"] = {"argv": [codex, "exec", "--ignore-user-config", "--ephemeral", "--skip-git-repo-check",
                                             "--color", "never", *feature_args(features(codex, env)),
                                             "-c", 'web_search="live"', "-c", "mcp_servers={}",
                                             # It reads web pages: Codex's own built-ins (apply_patch…) refused here too.
                                             "-c", "hooks=" + toml({"PreToolUse": [REFUSE_BUILTINS]}),
                                             "-c", 'sandbox_mode="read-only"', "-c", 'approval_policy="never"',
                                             "--dangerously-bypass-hook-trust",
                                             "-c", "project_doc_max_bytes=0", *model_args({"--max-turns": ["1"]}, c),
                                             *test_args()],
                                    "env": search_env(env)}
        fd = os.open(spec_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(p["files"], f)
    tables = server_tables(p, servers, spec_path, interactive)
    v = codex_version(codex, env)
    note_newer(v)
    if not interactive:
        problem = untested_problem(v, p, c)
        if problem:
            raise SystemExit("codex-claude: " + problem)
    if any("--must-allow" in x.get("command", "") for h in p["hooks"].get("PreToolUse", []) for x in h["hooks"]):
        if v is None or v < REWRITES_FROM:
            raise SystemExit("This Codex is too old for this part of Call Recorder (its guards can't set a tool's input): "
                             "update it with `npm install -g @openai/codex` or `brew upgrade codex`.")
    have = features(codex, env)
    args = [*feature_args(have, bool(p["apps"])), *(app_args(p) if p["apps"] else []),
            "-c", "mcp_servers=" + toml(tables),
            "-c", "hooks=" + toml(p["hooks"]),
            "-c", 'web_search="disabled"',
            "-c", "project_doc_max_bytes=0",
            # Codex cuts the middle out of a longer tool result without saying so (a long transcript
            # would be read as its head and tail): callrec_mcp's reads stay under this and say "read on".
            "-c", "tool_output_token_limit=100000",
            "-c", 'sandbox_mode="read-only"',
            *model_args(o, c)]
    args.append("--dangerously-bypass-hook-trust")   # the hooks are ours, written just now (there is always one)
    ins = instructions(o)
    if p["files"]["tools"]:
        ins = (ins + "\n\n" if ins else "") + TOOL_NOTE
    if "ToolSearch" in (o.get("prompt") or "") + ins:
        ins = (ins + "\n\n" if ins else "") + SEARCH_NOTE
    renamed = name_note(p)
    if renamed:
        ins = (ins + "\n\n" if ins else "") + renamed
    if ins:
        args += ["-c", "developer_instructions=" + toml(ins)]
    if not interactive:
        args += ["-c", 'approval_policy="never"']
    return args + test_args()


# ---- running ----------------------------------------------------------------------------------

CHILD = None
PLAN = {}   # the last build()'s plan (run_print's stream-json names the tools as the caller knows them)


def _stop(sig, _frame):
    if CHILD and CHILD.poll() is None:
        try:
            CHILD.terminate()
            CHILD.wait(2)
        except Exception:
            CHILD.kill()
    sys.exit(128 + sig)


def run_print(o, codex, env, work):
    global CHILD
    c = config()
    if not test_args() and not (local_requested(c) and not cloud_now(c)) and not (env.get("OPENAI_API_KEY") or env.get("CODEX_API_KEY")):
        r = subprocess.run([codex, "login", "status"], capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
        if r.returncode != 0:
            print("Codex is not logged in: run `codex login` (Call Recorder menu → Sign in…)", file=sys.stderr)
            return 1
    args = build(o, codex, env, False, work)
    out = os.path.join(work, "last.txt")
    # The prompt comes on stdin, as `claude -p` takes one with none in its arguments: only when the
    # caller says so (brief.py with the owner's own text), never by waiting for an open stdin.
    from_stdin = o["prompt"] is None and os.environ.get("CALLREC_PROMPT_STDIN") == "1"
    prompt = "-" if from_stdin else o["prompt"] or ""
    argv = [codex, "exec", "--ignore-user-config", "--ephemeral", "--skip-git-repo-check", "--color", "never",
            "--json", "-o", out, *args, "--", prompt]
    CHILD = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             stdin=None if from_stdin else subprocess.DEVNULL,
                             text=True, env=quiet_shell(env, work))
    streaming = one(o, "--output-format") == "stream-json"
    if streaming:
        # Each call and its answer is written as it comes, as Claude Code does: a caller that stops
        # the run (its time ran out) still has what was done (gmail_draft.py keeps a draft's link).
        import threading
        err_parts = []
        t = threading.Thread(target=lambda: err_parts.append(CHILD.stderr.read()), daemon=True)
        t.start()
        lines, started = [], False
        for line in CHILD.stdout:
            lines.append(line)
            try:
                ev = json.loads(line)
            except ValueError:
                ev = None
            if not started and isinstance(ev, dict) and ev.get("type") == "thread.started":
                started = True
                print(json.dumps(stream_init(PLAN, str(ev.get("thread_id") or "")), ensure_ascii=False), flush=True)
            for x in stream_events(line, PLAN):
                if not started:
                    started = True
                    print(json.dumps(stream_init(PLAN, ""), ensure_ascii=False), flush=True)
                print(json.dumps(x, ensure_ascii=False), flush=True)
        CHILD.wait()
        t.join(5)
        stdout, stderr = "".join(lines), "".join(err_parts)
        if not started:
            print(json.dumps(stream_init(PLAN, ""), ensure_ascii=False), flush=True)
    else:
        stdout, stderr = CHILD.communicate()
    rc = CHILD.returncode
    tid, errors = "", []
    usage = run_usage(stdout)
    for line in stdout.splitlines():
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if not isinstance(ev, dict):
            continue
        if ev.get("type") == "thread.started":
            tid = str(ev.get("thread_id") or "")
        elif ev.get("type") in ("error", "turn.failed"):
            err = ev.get("error")
            e = ev.get("message") or (err.get("message") if isinstance(err, dict) else err)
            if e:
                errors.append(str(e))
    try:
        with open(out, encoding="utf-8") as f:
            text = f.read().strip()
    except OSError:
        text = ""
    for e in errors:
        print(e, file=sys.stderr)
    sys.stderr.write("\n".join(l for l in stderr.splitlines() if not l.startswith(("WARNING: proceeding", "Reading additional input"))
                               and "dangerously-bypass-hook-trust" not in l) + ("\n" if stderr else ""))
    failed = rc != 0 or (errors and not text)
    if streaming:
        print(json.dumps(stream_result(text, failed, errors, tid, usage), ensure_ascii=False), flush=True)
    elif one(o, "--output-format") == "json":
        print(json.dumps(stream_result(text, failed, errors, tid, usage)))
    else:
        print(text)
    return rc if rc else (1 if failed else 0)


def claude_name(server, tool, p):
    """The Claude-style name of an MCP tool Codex ran (the name the caller allowed it by)."""
    return (p.get("names") or {}).get(codex_spelling(server, tool)) or f"mcp__{server}__{tool}"


def stream_init(p, tid):
    """Claude Code's stream-json first line: the MCP servers the session was given, with their states,
    by the names the caller knows them by."""
    servers = p.get("servers") or {}
    init = []
    for t in sorted((p.get("use") or {}).get(APPS) or ()):   # a ChatGPT app
        ns = t.split(".", 1)[0]
        label = next((LABELS[k] for k, v in APP_FOR.items() if v == ns), None)
        entry = {"name": ("claude.ai " + label) if label else APP_PREFIX + ns, "status": "connected"}
        if entry not in init:
            init.append(entry)
    for name in sorted((set(p.get("use") or {}) | set(p.get("ask") or {})) - {APPS}):
        label = next((LABELS[k] for k in CONNECTORS if connector_server(k, servers) == name), None)
        auth = (servers.get(name) or {}).get("_auth")
        init.append({"name": ("claude.ai " + label) if label else name,
                     "status": "needs-auth" if auth == "not_logged_in" else "connected"})
    return {"type": "system", "subtype": "init", "session_id": tid, "mcp_servers": init}


def stream_events(line, p):
    """Claude Code's stream-json lines for one `codex exec --json` line: an MCP call and its answer
    (tool_use, then tool_result, by the name the caller allowed it by), or the model's text."""
    try:
        ev = json.loads(line)
    except ValueError:
        return []
    item = ev.get("item") if isinstance(ev, dict) and ev.get("type") == "item.completed" else None
    if not isinstance(item, dict):
        return []
    if item.get("type") == "mcp_tool_call" and isinstance(item.get("server"), str) and isinstance(item.get("tool"), str):
        iid = "toolu_" + str(item.get("id") or "")
        res = item.get("result") if isinstance(item.get("result"), dict) else {}
        content = res.get("content") if isinstance(res.get("content"), list) else []
        err = item.get("error")
        if err and not content:
            msg = err.get("message") if isinstance(err, dict) else err
            content = [{"type": "text", "text": str(msg)}]
        return [{"type": "assistant", "message": {"role": "assistant", "content": [
                    {"type": "tool_use", "id": iid, "name": claude_name(item["server"], item["tool"], p),
                     "input": item.get("arguments") if isinstance(item.get("arguments"), dict) else {}}]}},
                {"type": "user", "message": {"role": "user", "content": [
                    {"type": "tool_result", "tool_use_id": iid, "content": content,
                     "is_error": bool(err) or item.get("status") != "completed" or res.get("isError") is True}]}}]
    if item.get("type") == "agent_message" and isinstance(item.get("text"), str):
        return [{"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": item["text"]}]}}]
    return []


def stream_result(text, failed, errors, tid, usage=None):
    r = {"type": "result", "subtype": "error" if failed else "success", "is_error": bool(failed),
         "result": text or ("; ".join(errors) if errors else ""), "session_id": tid}
    if usage:
        # Claude Code's shape, so usage.py reads both alike. No total_cost_usd: Codex doesn't say.
        r["usage"] = usage
        r["provider"] = "openai"
    return r


def run_usage(stdout):
    """The tokens a `codex exec --json` run used, added up over its turns (turn.completed "usage"),
    in Claude Code's words: input_tokens without the cached ones, cache_read_input_tokens,
    output_tokens. None when no turn said."""
    inp = cached = out = 0
    for line in (stdout or "").splitlines():
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        u = ev.get("usage") if isinstance(ev, dict) and ev.get("type") == "turn.completed" else None
        if isinstance(u, dict):
            def n(k):
                v = u.get(k)
                return v if isinstance(v, int) and not isinstance(v, bool) and v > 0 else 0
            inp += n("input_tokens")
            cached += n("cached_input_tokens")
            out += n("output_tokens")
    if not (inp or out):
        return None
    cached = min(cached, inp)
    return {"input_tokens": inp - cached, "cache_read_input_tokens": cached, "output_tokens": out}


def stream_json(stdout, p, text, failed, errors, tid):
    """Claude Code's --output-format stream-json lines for a whole `codex exec --json` output (run_print
    writes them as they come). The callers read tool answers from here (gcal.py, gmail_draft.py),
    never from the model's text."""
    yield stream_init(p, tid)
    for line in stdout.splitlines():
        yield from stream_events(line, p)
    yield stream_result(text, failed, errors, tid)


def run_conversation(o, codex, env, work):
    global CHILD
    args = build(o, codex, env, True, work)
    # Not --ignore-user-config: the owner signs in and picks a model here. Their config.toml servers that
    # the settings don't name ask before every call (server_tables), as Claude Code's connectors do.
    argv = [codex, "--no-alt-screen", "-a", "on-request", *args]
    if o["prompt"]:
        argv += ["--", o["prompt"]]
    CHILD = subprocess.Popen(argv, env=env)
    return CHILD.wait()


def mcp_list(codex, env):
    """`claude mcp list` lines for the owner's Codex servers."""
    servers = user_servers(codex, env)
    if not LISTED:
        print("codex-claude: `codex mcp list` failed; connector states unknown", file=sys.stderr)
        return 1
    seen = set()
    apps = None
    for label in CONNECTORS:
        s = connector_server(label, servers)
        name = "claude.ai " + LABELS[label]
        if (not s or not usable(servers[s])) and label in APP_FOR:
            if apps is None:   # a Codex too old for apps (or a local model): they can't be used, so they aren't there
                usable_apps = apps_allowed() and apps_ok(codex, env)
                apps = apps_index(codex, env, set(APP_FOR.values())) if usable_apps else {}
            if is_openai_app(apps, APP_FOR[label]):   # the owner's ChatGPT app stands in for it
                if s:
                    seen.add(s)
                print(f"{name}: ChatGPT app ({apps[APP_FOR[label]].get('name') or LABELS[label]}) - ✓ Connected")
                continue
            if not s and usable_apps and not apps_known():
                continue   # Codex didn't say whether the owner has the app: unknown, no line
        if not s:
            print(f"{name}: (not added to Codex) - ✗ Not connected")
            continue
        seen.add(s)
        st = status(servers[s])
        t = servers[s]
        if st == "✓ Connected" and t.get("_auth") == "unsupported" and t.get("url") and not (
                t.get("bearer_token_env_var") or t.get("http_headers") or t.get("env_http_headers")):
            st = "? Unknown"   # an OAuth server whose sign-in Codex couldn't ask about (offline, a proxy)
        if st != "? Unknown":   # an unknown state is no answer (doctor reads a missing line as unknown)
            print(f"{name}: {servers[s].get('url') or servers[s].get('command') or s} - {st}")
    for s, t in sorted(servers.items()):
        if s not in seen:
            print(f"{s}: {t.get('url') or t.get('command') or ''} - {status(t)}")
    return 0


def status(t):
    if not t.get("_enabled", True):
        return "✗ Disabled"
    a = t.get("_auth")
    if a in ("o_auth", "oauth", "bearer_token", "unsupported"):
        return "✓ Connected"
    if a == "not_logged_in":
        return "✗ Needs authentication"
    return "? Unknown"


def main(argv):
    codex = codex_path()
    if not codex:
        print("Codex isn't installed: install it (npm install -g @openai/codex, or brew install codex) and sign in", file=sys.stderr)
        return 12
    env = codex_env(codex)
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, _stop)
    if argv[:2] == ["mcp", "list"]:
        return mcp_list(codex, env)
    if argv[:2] == ["auth", "login"] or argv[:1] == ["login"]:
        return subprocess.call([codex, "login"], env=env)
    if argv[:2] == ["auth", "status"]:
        return subprocess.call([codex, "login", "status"], env=env)
    if argv[:1] in (["--version"], ["-v"]):
        return subprocess.call([codex, "--version"], env=env)
    o = parse(argv)
    with tempfile.TemporaryDirectory(prefix="callrec-codex-") as work:
        os.chmod(work, 0o700)
        if o["print"]:
            return run_print(o, codex, env, work)
        return run_conversation(o, codex, env, work)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
