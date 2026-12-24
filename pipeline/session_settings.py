#!/usr/bin/env python3
"""What the filing and analysis sessions may do, decided here and not by the model (process.sh
writes all three).

  session_settings.py settings <call dir> <python> <guard script>   the filing session's settings JSON
  session_settings.py analysis <call dir> <python>                  the analysis session's settings JSON
  session_settings.py analysis-tools                                its built-in tools, for --tools
  session_settings.py filing-tools                                  the filing session's built-in tools, for --tools
  session_settings.py scope <call dir>                              the guard's write scope JSON
  session_settings.py result <call dir>                             exit 0 when result.json is a finished filing

  session_settings.py pages-left                                    the pages this session made and didn't trash
  session_settings.py pages-changed                                 the pages it didn't make and wrote on
  session_settings.py keep-left <call dir> [--filed]                note those left pages in .pages-left.json (--filed: the call was filed; all but its page); prints a log line for each
  session_settings.py filed-left <call dir>                         the call is filed: keep the note for pages still left, drop the filed page

refile_settings() (refile.py): the re-file session's settings: the four Notion tools it needs, each
through the guard, and nothing else (no files, no calendar, no shell).

settings: the tools the job needs and nothing else; Notion writes and fetches go through the
guard hook (notion_guard.py). Files: read in the call folder (not .voices.json), and write only
the files the job writes there (FILING_WRITES).

analysis: the session that reads the transcript, audio analysis and frames and writes the summary
and coaching while the filing session works in Notion. No Notion, calendar, web or shell tools at
all (process.sh also starts it with only the file tools and no MCP servers); it may write only in
the call folder's analysis/ subfolder, and read only what the recorder wrote, never a file the
filing session writes (FILING_FILES). The recorder copies its files into the call folder.

Both sessions get session_wait.py on Read: it holds the filing session's read of a file the
analysis session hasn't written yet (analysis/speakers.json, analysis/done.json) until it is there.

scope: the Notion databases this call may be filed in (build_prompt.routing) and this Mac's own
voice print lines. The guard reads it; the session can't write it (it sits in Support/guard).
"""
import json
import os
import re
import shlex
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from notion_ids import TOOL_PREFIX as N  # noqa: E402

G = "mcp__claude_ai_Google_Calendar__"
ANALYSIS = "analysis"   # the analysis session's subfolder of the call folder
# What the analysis session writes there; process.sh copies each into the call folder when the
# session finished (analysis/done.json) and the filing session didn't write its own.
ANALYSIS_FILES = ("speakers.json", "summary.md", "feedback.md", "notes.json", "moments.json", "followup.json", "keyframes.json")
# The analysis session's built-in tools (process.sh passes them as --tools): files only.
ANALYSIS_TOOLS = ("Read", "Write", "Edit", "Glob", "Grep")
NOTION_TOOLS = ("notion-fetch", "notion-query-data-sources", "notion-search",
                "notion-create-pages", "notion-update-page", "notion-delete-pages")
CALENDAR_TOOLS = ("list_calendars", "list_events", "search_events", "get_event")
GUARD_BEFORE = ("notion-delete-pages", "notion-create-pages", "notion-update-page")
GUARD_AFTER = ("notion-create-pages", "notion-fetch", "notion-delete-pages")
# Key screenshots (keyFrames on): Notion's file upload, through the guard before and after (the
# guard sends the picture after Notion answers, so its hook gets longer).
UPLOAD_TOOL = "notion-create-file-upload"
UPLOAD_HOOK_TIMEOUT = 90
# Built-in tools the filing and analysis sessions never get (they do need the file tools).
DENY_TOOLS = ("Bash", "WebFetch", "WebSearch", "Task", "Agent", "NotebookEdit")
# Every built-in tool, for the lookup-only sessions that need none of them (the brief, the calendar
# read, the setup check, the database finder): denied by name, so it never depends on headless
# mode refusing what isn't allowed.
NO_BUILTINS = (*DENY_TOOLS, "Read", "Edit", "Write", "MultiEdit", "Glob", "Grep", "LS", "TodoWrite", "Skill",
               "SlashCommand", "ListMcpResourcesTool", "ReadMcpResourceTool", "KillShell", "BashOutput")
# Files in the call folder the session must never write. Dot files are the app's and process.sh's
# markers (.filed, .share-decision, .deferred, .was-waiting, .claude_started, ...) and Claude Code's
# own folder (.claude); CLAUDE*.md and .mcp.json would be loaded as instructions or servers by the
# next attempt, which runs in this folder; the rest is what the recorder wrote (the recording
# itself and its review page included).
# Instruction and configuration files anywhere below a folder too (Claude Code loads a CLAUDE.md
# from a subfolder it reads in), in any letter case (rules() adds that).
# Anything in a subfolder, at any depth: two rules, so it holds whether or not "*" may cross a "/".
SUBFOLDERS = ("*/*", "*/**/*")
NESTED = ("**/CLAUDE*.md", "**/AGENTS*.md", "**/.claude/**", "**/.codex/**", "**/.mcp.json")
PROTECTED = (".*", ".*/**", ".claude/**", ".mcp.json", "CLAUDE*.md", "AGENTS*.md", *NESTED,
             # Nothing in a subfolder: the session writes only the call folder's own files. Not "*/**":
             # Claude Code reads a rule ending in "/**" as "that folder itself and all below it", so
             # "*/**" acted as "*", matched call.json and refused every write (no call filed, Dec 2026).
             *SUBFOLDERS,
             "linkedin-matches.json",   # written by the recorder, for the analysis session
             ".share-decision", ".filed", ".deferred", ".prep-given", ".brief-whole",
             "*.m4a", "*.mp4", "*.wav", "*.mov", "review.html",
             ".was-waiting", ".claude_started", ".transcribed", ".audio", ".frames", ".recorded", ".skipped",
             ".asking", ".auth-error", ".needs-setup", ".lock/**", "meta.json", "transcript.json", "transcript.md",
             "audio_analysis.md", "frames/**", "explains.md", "earlier.md", "prep.md", "pipeline.log", "claude_output.json",
             "claude_session_id", "claude_sessions.txt", "analysis/**", "analysis_output.json",
             "analysis_session_id", "usage.jsonl")
# Files in the call folder the sessions must not read: .voices.json holds the voice prints of the
# call's unnamed voices (speakers.py learn-call reads it after filing); nothing in the job needs it.
# The transcript as it was before the talk before the guest joined was left out (trim_start.py):
# that talk stays out of the notes.
UNREADABLE = (".voices.json", ".transcript-untrimmed.md", ".transcript-untrimmed.json")
# What the analysis session may not read either: everything the filing session (Notion, calendar,
# lookups) writes, and what this run logs about it. Its draft goes to the guests, so it works only
# from what the recorder wrote (transcript.md, transcript.json, audio_analysis.md, frames/,
# explains.md, meta.json, linkedin-matches.json) and its own analysis/ files. The filing session
# can't write in a subfolder or those recorder files (PROTECTED).
# Everything the filing session may write: these files in the call folder and nothing else (an
# allow-list, so no other name it makes up can carry what its lookups return to the analysis session).
# The analysis session may read none of them (FILING_FILES).
FILING_WRITES = ("call.json", "result.json", "waiting.json", "ask.json", "speakers.json", "summary.md", "feedback.md",
                 "notes.json", "moments.json", "followup.json", "keyframes.json", "personal.json")
FILING_FILES = (*FILING_WRITES, "prep.md",   # the owner's brief: from their mail and lookups, for the page only
                "claude_output.json", "claude_session_id", "claude_sessions.txt", "pipeline.log*",
                "review.html",   # built from the filing session's files
                "keyframes/**",   # made as the filing session uploads: which ones exist would be a way to it
                ".*", ".*/**")
# What the recorder wrote for the analysis session: all it reads, with its own analysis/ files.
RECORDER_FILES = ("transcript.md", "transcript.json", "audio_analysis.md", "frames/**", "explains.md", "meta.json", "earlier.md",
                  "linkedin-matches.json")
HOOK_TIMEOUT = 20


def _folds():
    """Each ASCII letter's other spellings a case-insensitive disk opens as that letter: its other
    case, and the few other characters that fold to it (the long s "ſ" is "s", the Kelvin sign is "k")."""
    out = {c: {c.upper(), c.lower()} for c in "abcdefghijklmnopqrstuvwxyz"}
    for i in range(0x80, 0x10000):
        if chr(i).casefold() in out:
            out[chr(i).casefold()].add(chr(i))
    return {k: "".join(sorted(v)) for k, v in out.items()}


FOLDS = _folds()


def any_case(pattern):
    """`pattern` matching its letters in any case ("meta.json" -> "[Mm][Ee][Tt][Aa].[Jj][Ss][Oo][Nn]"),
    and with the other characters the disk takes for them ("[Ssſ]")."""
    return re.sub(r"[A-Za-z]", lambda m: f"[{FOLDS[m.group().lower()]}]", pattern)


def rules(tool, folder, patterns):
    """Deny rules for files in `folder`. The Mac's disk doesn't tell META.JSON from meta.json, and
    a rule may: each name is denied as written and, as a second rule, in any case."""
    out = []
    for p in patterns:
        out.append(f"{tool}({folder}/{p})")
        if any_case(p) != p:
            out.append(f"{tool}({folder}/{any_case(p)})")
    return out


# session_wait.py holds a read for at most WAIT_SECONDS (then asks the model to read again), so
# this is never what ends a wait.
WAIT_TIMEOUT = 300


def wait_hook(py, script):
    return {"matcher": "Read", "hooks": [{"type": "command", "command": f"{shlex.quote(py)} {shlex.quote(script)}",
                                          "timeout": WAIT_TIMEOUT}]}


def lookup_only(allow, deny=(), keep=(), hooks=None):
    """Settings for a session that may only call the `allow` tools: every built-in tool (but `keep`)
    and the `deny` tools refused, and `hooks` if any."""
    s = {"permissions": {"allow": list(allow), "deny": [t for t in NO_BUILTINS if t not in keep] + list(deny)}}
    if hooks:
        s["hooks"] = hooks
    return s


def settings(d, py, guard, extra_tools=(), connections="", key_frames=None):
    hook = [{"type": "command", "command": f"{shlex.quote(py)} {shlex.quote(guard)}", "timeout": HOOK_TIMEOUT}]
    wait = os.path.join(os.path.dirname(guard), "session_wait.py")
    if key_frames is None:
        import keyframes
        key_frames = keyframes.enabled()
    upload = [UPLOAD_TOOL] if key_frames else []
    up_hook = [{"matcher": N + UPLOAD_TOOL, "hooks": [{**hook[0], "timeout": UPLOAD_HOOK_TIMEOUT}]}] if key_frames else []
    return {
        "permissions": {
            "allow": [f"Read(/{d}/**)",  # Read covers Glob/Grep, Edit covers Write
                      *[f"Edit(/{d}/{f})" for f in FILING_WRITES],
                      *[N + t for t in (*NOTION_TOOLS, *upload)],
                      *[G + t for t in CALENDAR_TOOLS],
                      *extra_tools],   # read-only lookups the owner added; never Notion
            # Not the LinkedIn connections export (`connections`, kept for callers): it holds every
            # connection's email, and this session writes to Notion. Only the analysis session reads it.
            "deny": [*DENY_TOOLS, *rules("Edit", f"/{d}", PROTECTED), *rules("Read", f"/{d}", UNREADABLE)],
        },
        "hooks": {
            "PreToolUse": [*[{"matcher": N + t, "hooks": hook} for t in GUARD_BEFORE], *up_hook, wait_hook(py, wait)],
            "PostToolUse": [*[{"matcher": N + t, "hooks": hook} for t in GUARD_AFTER], *up_hook],
        },
    }


REFILE_TOOLS = ("notion-fetch", "notion-move-pages", "notion-delete-pages", "notion-update-page")


def refile_settings(py, guard):
    """The re-file session (refile.py): it moves or trashes one page and sets that page's type
    property, so it gets those Notion tools and nothing else, every one of them through the guard
    (which lets an update set only the type property). It never reads the call's files: it runs in
    an empty folder of its own. ToolSearch only loads those tools (Claude Code may list a
    connector's tools by name alone, or connect it after the first turn)."""
    hook = [{"type": "command", "command": f"{shlex.quote(py)} {shlex.quote(guard)}", "timeout": HOOK_TIMEOUT}]
    return {
        "permissions": {
            "allow": [N + t for t in REFILE_TOOLS],
            "deny": [*DENY_TOOLS, "Read", "Edit", "Write", "Glob", "Grep", G.rstrip("_"),
                     *[N + t for t in (*NOTION_TOOLS, UPLOAD_TOOL) if t not in REFILE_TOOLS]],
        },
        "hooks": {
            # Every Notion write goes through the guard, also the ones denied above (belt and braces).
            "PreToolUse": [{"matcher": N + t, "hooks": hook} for t in ("notion-move-pages", "notion-delete-pages",
                                                                       "notion-update-page", "notion-create-pages")],
            "PostToolUse": [{"matcher": N + t, "hooks": hook} for t in REFILE_TOOLS],
        },
    }


def analysis_settings(d, py, wait, connections="", web=False):
    """The analysis session: read the call folder, write only analysis/. No Notion, calendar or any
    other MCP tool (denied by server here, and process.sh loads no MCP servers for it).
    connections: the owner's LinkedIn connections export, which it may also read. web: it may run
    web searches for the attendees' background, each one checked by search_guard.py (only words
    from who the call was with), since it has read the transcript. WebSearch is not in `allow`: only
    the guard's own "allow" lets a search run, so a guard that fails or times out refuses it."""
    a = f"/{d}/{ANALYSIS}"
    hooks = [wait_hook(py, wait)]
    if web:
        guard = os.path.join(os.path.dirname(wait), "search_guard.py")
        hooks.append({"matcher": "WebSearch", "hooks": [{"type": "command", "command": f"{shlex.quote(py)} {shlex.quote(guard)}",
                                                         "timeout": HOOK_TIMEOUT}]})
    return {
        "permissions": {
            # Not the LinkedIn export itself: session_wait.py writes the matching rows (no emails)
            # to linkedin-matches.json in the call folder. `connections` is kept for callers.
            # Read: only the recorder's files and its own (Claude Code may still read its working
            # folder, which is why FILING_FILES is denied as well).
            "allow": [*[f"Read(/{d}/{f})" for f in RECORDER_FILES], f"Read({a}/**)", f"Edit({a}/**)"],
            "deny": [*(t for t in DENY_TOOLS if not (web and t == "WebSearch")), "ToolSearch", N.rstrip("_"), G.rstrip("_"),
                     *rules("Edit", a, (".*", ".*/**", "CLAUDE*.md", "AGENTS*.md", *NESTED, *SUBFOLDERS)),
                     *rules("Read", f"/{d}", UNREADABLE + FILING_FILES)],
        },
        "hooks": {"PreToolUse": hooks},
    }


def analysis_tools(web=False):
    """The analysis session's built-in tools, for process.sh's --tools."""
    return ",".join(ANALYSIS_TOOLS + (("WebSearch",) if web else ()))


def filing_tools():
    """The filing session's built-in tools, for process.sh's --tools: the file tools, and ToolSearch
    (Claude Code may load MCP tools through it). Its MCP tools are not built-in ones: --tools leaves
    them as the settings allow them."""
    return ",".join(ANALYSIS_TOOLS + ("ToolSearch",))


def scope(c, d):
    import build_prompt
    lines = []
    r = build_prompt.routing(c, d)
    if "shared" in r["used"]:
        try:
            import speakers
            lines = ["Voice print: " + l for l in speakers.my_lines(c)]
        except Exception:
            lines = []
    # Each type's own database: the guard lets a page be created only in the one the type the
    # session wrote in call.json goes to, so the type it reports and where the page is always agree.
    places = {t: sorted(build_prompt.place_ids(r, p)) for t, p in r["place"].items()}
    return {"destinations": sorted(build_prompt.scope_ids(r)), "voice_lines": lines, "places": places,
            "default": sorted(build_prompt.place_ids(r, r["place_default"]))}


def result_problem(c, d):
    """Why the session's result.json doesn't count as a finished filing (None when it does).
    The session wrote it after reading the call, so its word is checked against the settings:
    "filed" needs a Notion link, and "local" (kept on this Mac) counts only when that is where the
    settings send this call's type, so nothing said in a call can keep it out of the database."""
    import build_prompt
    import notion_ids
    try:
        with open(os.path.join(d, "result.json")) as f:
            r = json.load(f)
    except Exception as e:
        return f"result.json doesn't read as JSON ({type(e).__name__})"
    if not isinstance(r, dict):
        return "result.json is not an object"
    t = r.get("call_type")
    want = build_prompt.type_override(c, d)
    if want and not (isinstance(t, str) and t.strip().casefold() == want.casefold()):
        return f"the owner set this call's type to {want!r}, but it says {t!r}"
    if r.get("filed") is True:
        if not notion_ids.link(r.get("notion_url")):
            return "filed, but without a Notion link"
        return wrong_database(c, d, r)
    if r.get("filed") is not False:
        return "it doesn't say whether the call was filed"
    left = pages_left()
    if left:
        return f"it says not filed, but this session made a Notion page it didn't trash ({left})"
    # It wrote on a page it didn't make (another Mac's, a meeting note) as one type, and now says
    # the call is another type that isn't filed: those notes would stay on that page.
    typed = (guard_sets() or {}).get("typed") or set()
    if typed and not (isinstance(t, str) and t.strip().casefold() in typed):
        return (f"it says not filed as {t!r}, but it wrote on a Notion page when call.json said "
                f"{sorted(typed)[0]!r}")
    if t == "empty":
        return None
    if t == "personal" and build_prompt.personal_kept(build_prompt.routing(c, d, hold=False)):
        return None   # the built-in rule: personal calls go nowhere
    if r.get("local") is not True:
        return "not filed, and not a call that stays on this Mac"
    if not isinstance(t, str) or not t.strip():
        return "it names no call type"
    route = build_prompt.routing(c, d, hold=False)
    key = t.strip().casefold() if isinstance(t, str) else None
    place = next((v for k, v in route["place"].items() if k.casefold() == key), None)
    place = place or route["place_default"]
    if place == "local":   # also every type's place when no Notion database is set up
        return None
    return f"it says the call stays on this Mac, but the settings send {t!r} calls to {place}"


def guard_sets():
    """The guard's record of this session (CALLREC_GUARD_FILE) as sets of strings, or None when
    there is none to read (read as the guard reads it: notion_guard.read_state)."""
    import notion_guard
    return notion_guard.read_state(os.environ.get("CALLREC_GUARD_FILE", ""))


def pages_left():
    """Pages this filing session made and didn't trash, from the guard's record ("" when none)."""
    st = guard_sets() or {}
    return ", ".join(sorted(st.get("created", set()) - st.get("trashed", set())))


def pages_changed():
    """Pages this filing session didn't make and wrote on, from the guard's record ("" when none)."""
    st = guard_sets() or {}
    return ", ".join(sorted(st.get("updated", set()) - st.get("created", set())))


LEFT_FILE = ".pages-left.json"   # in the call folder; a dot file, so the AI sessions can't write it
# (PROTECTED denies them every dot file there). That is all it is safe from: any other program
# running as this user can write it, which is why nothing reads it to decide what a session may do.


def filed_pages(d):
    """The page the call is filed on: the ids in result.json's link and in .notion-page."""
    import notion_ids
    filed = set()
    try:
        with open(os.path.join(d, "result.json")) as f:
            r = json.load(f)
        if isinstance(r, dict) and isinstance(r.get("notion_url"), str):
            filed |= notion_ids.ids(r["notion_url"])
    except Exception:
        pass
    try:
        with open(os.path.join(d, ".notion-page")) as f:
            filed |= notion_ids.ids(f.read(200))
    except Exception:
        pass
    return filed


def keep_left(d, filed=False):
    """After a try that didn't file the call: the pages it made and didn't trash are added to
    .pages-left.json in the call folder (each id, and the database it was made in when known),
    as a note for the owner. Nothing reads that file to allow anything: the next try starts
    without those pages, and filing is not held up by them. Returns the pages this call added,
    one line each for pipeline.log ("" when none, or when there is no guard record to read).
    `filed`: the session did file the call; any other page it made and didn't trash (not the one
    the call is filed on: result.json's link, .notion-page) is noted the same way, marked
    "filed": true (an extra page, not a failed try's: the app words it so). When the page the call
    is filed on can't be told (no id in result.json's link or in .notion-page) nothing is noted:
    the call's own page would be called an extra one."""
    import notion_ids
    import util
    st = guard_sets()
    if st is None:
        return ""
    left = {notion_ids.norm(x) for x in st.get("created", set()) - st.get("trashed", set())
            if notion_ids.ID.fullmatch(x)}
    if filed:
        own = filed_pages(d)
        if not own:
            # A page this call was filed on but whose id can't be read: say nothing, or the
            # call's own page would be called an extra one. A call kept on this Mac has no
            # page of its own, so every page left is extra.
            try:
                with open(os.path.join(d, "result.json"), encoding="utf-8") as f:
                    res = json.load(f)
            except Exception:
                res = {}
            if not isinstance(res, dict) or res.get("filed") is not False:
                return ""
        left -= own
    if not left:
        return ""
    made_in = {}
    for x in st.get("parents", set()):
        page, _, db = x.partition(":")
        if notion_ids.ID.fullmatch(page) and notion_ids.ID.fullmatch(db):
            made_in[notion_ids.norm(page)] = notion_ids.norm(db)
    path = os.path.join(d, LEFT_FILE)
    pages = []
    try:
        if not os.path.islink(path):
            with open(path) as f:
                old = json.load(f)
            pages = left_entries(old)
    except Exception:
        pages = []
    have = {x["id"] for x in pages}
    new = sorted(left - have)
    if not new:
        return ""
    pages += [{"id": i, "database": made_in.get(i, ""), **({"filed": True} if filed else {})} for i in new]
    util.atomic_write_json(path, {"pages": pages[-LEFT_MAX:]})   # the newest ones, when there are too many
    os.chmod(path, 0o600)
    if filed:
        return "\n".join(f"the filing session also made a Notion page the call isn't filed on: https://www.notion.so/{i} "
                         "(it can be deleted in Notion)" for i in new)
    return "\n".join(f"a failed try left a Notion page it made: https://www.notion.so/{i} "
                     "(unless a later try files the call on it, it can be deleted in Notion)" for i in new)


LEFT_MAX = 200


def left_entries(old):
    """The pages a .pages-left.json names: each id once (the first note of it), ids only."""
    import notion_ids
    out, seen = [], set()
    for x in (old.get("pages") if isinstance(old, dict) and isinstance(old.get("pages"), list) else []):
        if not (isinstance(x, dict) and isinstance(x.get("id"), str) and notion_ids.ID.fullmatch(x["id"])):
            continue
        i = notion_ids.norm(x["id"])
        if i in seen:
            continue
        seen.add(i)
        db = x.get("database")
        e = {"id": i, "database": notion_ids.norm(db) if isinstance(db, str) and notion_ids.ID.fullmatch(db) else ""}
        if x.get("filed") is True:
            e["filed"] = True   # made by the session that filed the call, not by a failed try
        out.append(e)
    return out


def filed_left(d):
    """process.sh, once the call is filed: the note of pages earlier tries left (.pages-left.json)
    stays for the pages that are still left, so the app can show them to the owner (Home: Open,
    Dismiss). The page the call was filed on (result.json's link, .notion-page) is not a left page:
    it is dropped from the note, and that is said. No page left: the file goes. Returns the lines
    for pipeline.log."""
    import util
    path = os.path.join(d, LEFT_FILE)
    if os.path.islink(path):
        os.remove(path)
        return ""
    try:
        with open(path) as f:
            pages = left_entries(json.load(f))
    except FileNotFoundError:
        return ""
    except Exception:
        os.remove(path)
        return ""
    filed = filed_pages(d)
    keep = [x for x in pages if x["id"] not in filed]
    lines = [f"the call was filed on a page an earlier try left: https://www.notion.so/{x['id']} (no longer noted as left)"
             for x in pages if x["id"] in filed]
    if keep:
        util.atomic_write_json(path, {"pages": keep[-LEFT_MAX:]})
        os.chmod(path, 0o600)
        extra = all(x.get("filed") for x in keep)
        lines.append(f"{len(keep)} Notion page{'s' if len(keep) != 1 else ''} left "
                     f"{'by the filing session' if extra else 'by failed tries'} "
                     "stay noted in .pages-left.json (Home shows them)")
    else:
        os.remove(path)
    return "\n".join(lines)


def wrong_database(c, d, r):
    """The page the result names sits, as far as the guard saw (created there, or fetched there),
    in a database other than the one its call type goes to: why, else None. Nothing to compare
    without the guard's record (CALLREC_GUARD_FILE)."""
    import build_prompt
    import notion_ids
    lst = guard_sets()
    if lst is None:
        return None
    t = r.get("call_type")
    key = t.strip().casefold() if isinstance(t, str) else None
    if lst["typed"] and key not in lst["typed"]:
        return f"it says {t!r}, but call.json said {sorted(lst['typed'])[0]!r} when the page was made"
    pages = notion_ids.ids(r.get("notion_url") or "")
    if not pages & (lst["created"] | lst["pages"]):
        return "its Notion link is not a page this session created or opened in the database it files to"
    route = build_prompt.routing(c, d, hold=False)
    place = next((v for k, v in route["place"].items() if k.casefold() == key), None) or route["place_default"]
    want = build_prompt.place_ids(route, place)
    want |= {x.split(":")[0] for x in lst["dsmap"] if x.split(":")[-1] in want}

    def where(p):
        return {x.split(":", 1)[1] for x in lst["parents"] | lst["inside"] if ":" in x and x.split(":", 1)[0] == p}
    seen = set().union(*(where(p) for p in pages))
    if seen and not seen & want:
        return f"the page is in another database than the one {t!r} calls go to ({place})"
    # Every page this session made and didn't trash sits where the type goes (no page left behind
    # in the team database after the type changed).
    for p in lst["created"] - lst["trashed"]:
        w = where(p)
        if w and not w & want:
            return f"this session also made a page in another database than the one {t!r} calls go to ({place})"
    # The same for every page it didn't make but changed (another Mac's page, a meeting note it
    # claimed): the guard allowed each under the type call.json said then, and the type the result
    # reports must still send the call to where that page is.
    for p in lst["updated"] - lst["created"]:
        w = where(p)
        if w and not w & want:
            return f"this session also changed a page in another database than the one {t!r} calls go to ({place})"
    return None


if __name__ == "__main__":
    import cfg
    if len(sys.argv) == 5 and sys.argv[1] == "settings":
        import build_prompt
        c = cfg.load()
        print(json.dumps(settings(*sys.argv[2:5], build_prompt.extra_tools(c), build_prompt.connections_file(c))))
    elif len(sys.argv) == 4 and sys.argv[1] == "analysis":
        import build_prompt
        c = cfg.load()
        here = os.path.dirname(os.path.abspath(__file__))
        print(json.dumps(analysis_settings(sys.argv[2], sys.argv[3], os.path.join(here, "session_wait.py"),
                                           build_prompt.connections_file(c), build_prompt.web_lookup(c))))
    elif len(sys.argv) == 2 and sys.argv[1] == "analysis-tools":
        import build_prompt
        print(analysis_tools(build_prompt.web_lookup(cfg.load())))
    elif len(sys.argv) == 2 and sys.argv[1] == "filing-tools":
        print(filing_tools())
    elif len(sys.argv) == 3 and sys.argv[1] == "result":
        why = result_problem(cfg.load(), sys.argv[2])
        if why:
            print("result.json: " + why, file=sys.stderr)
        sys.exit(1 if why else 0)
    elif len(sys.argv) == 3 and sys.argv[1] == "filed-left":
        out = filed_left(sys.argv[2])
        if out:
            print(out)
    elif len(sys.argv) == 2 and sys.argv[1] == "pages-left":
        print(pages_left())
    elif len(sys.argv) == 2 and sys.argv[1] == "pages-changed":
        print(pages_changed())
    elif len(sys.argv) in (3, 4) and sys.argv[1] == "keep-left" and os.path.isdir(sys.argv[2]) and sys.argv[3:] in ([], ["--filed"]):
        out = keep_left(sys.argv[2], filed=sys.argv[3:] == ["--filed"])
        if out:
            print(out)
    elif len(sys.argv) == 3 and sys.argv[1] == "scope":
        print(json.dumps(scope(cfg.load(), sys.argv[2])))
    else:
        sys.exit(__doc__)
