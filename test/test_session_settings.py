"""The session's settings, compared with a snapshot (test/snapshots/session_settings.json).
If a change is meant, update the snapshot in the same commit and say why."""
import json
import os

from conftest import HERE, run_py

SNAP = os.path.join(HERE, "snapshots", "session_settings.json")
DIR = "/Users/someone/Calls/2026-01-02_1030-meet"


def test_snapshot():
    import session_settings
    got = session_settings.settings(DIR, "/venv/bin/python", "/pipeline/notion_guard.py", ["mcp__crm__search_people"])
    assert got == json.load(open(SNAP))


def test_protected_files_denied():
    import session_settings
    deny = session_settings.settings(DIR, "py", "guard")["permissions"]["deny"]
    for f in (".claude/**", ".mcp.json", "CLAUDE*.md", ".share-decision", ".filed", ".deferred", ".was-waiting", ".*", "usage.jsonl"):
        assert f"Edit(/{DIR}/{f})" in deny
    for f in ("result.json", "notes.json", "moments.json", "ask.json", "waiting.json", "speakers.json", "summary.md", "feedback.md"):
        assert not any(d.endswith("/" + f + ")") for d in deny)   # the session writes these


def test_protected_files_denied_in_any_case(tmp_path):
    """The Mac's disk opens META.JSON as meta.json: the rules must refuse both."""
    import fnmatch
    import session_settings
    assert session_settings.any_case(".mcp.json") == ".[Mm][Cc][Pp].[Jj][Ssſ][Oo][Nn]"
    deny = session_settings.settings(DIR, "py", "guard")["permissions"]["deny"]
    edits = [r[len("Edit("):-1] for r in deny if r.startswith("Edit(")]
    for name in ("META.JSON", "Meta.json", "claude.md", "Claude.local.MD", ".MCP.json", "Transcript.MD",
                 "Pipeline.log", "FRAMES/a.jpg", "Analysis/done.json", "Claude_Session_Id",
                 "meta.jſon", "tranſcript.md", "audio_analyſis.md",   # the long s: an "s" to the disk
                 "mic.m4a", "system.M4A", "screen.mp4", "Review.html"):   # the recording itself
        assert any(fnmatch.fnmatchcase(f"/{DIR}/{name}", r) for r in edits), name
    assert f"Read(/{DIR}/.[Vv][Oo][Ii][Cc][Ee][Ssſ].[Jj][Ssſ][Oo][Nn])" in deny
    for name in ("result.json", "Summary.md", "NOTES.JSON"):    # still the session's to write
        assert not any(fnmatch.fnmatchcase(f"/{DIR}/{name}", r) for r in edits), name
    a = session_settings.analysis_settings(DIR, "py", "/p/session_wait.py")["permissions"]["deny"]
    assert f"Edit(/{DIR}/analysis/[Cc][Ll][Aa][Uu][Dd][Ee]*.[Mm][Dd])" in a
    assert session_settings.FOLDS["k"] == "Kk\u212a"   # the Kelvin sign is a "k" to the disk
    assert f"Edit(/{DIR}/analysis/CLAUDE*.md)" in a


def test_cli(write_config, tmp_path):
    d = tmp_path / "call"
    d.mkdir()
    write_config({"ownerName": "Alex", "notionCallsURL": "https://www.notion.so/Calls-" + "1a" * 16,
                  "extraTools": ["mcp__crm__search_people", "mcp__crm__delete_person"]})
    rc, out, _ = run_py("session_settings.py", "settings", str(d), "/py", "/guard.py")
    s = json.loads(out)
    assert rc == 0 and "mcp__crm__search_people" in s["permissions"]["allow"]
    assert "mcp__crm__delete_person" not in s["permissions"]["allow"]
    rc, out, _ = run_py("session_settings.py", "scope", str(d))
    team = ["1a" * 16]
    assert rc == 0 and json.loads(out) == {"destinations": team, "voice_lines": [], "default": [],
                                           "places": {"sales": team, "investor": [], "partner": [], "internal": team,
                                                      "other_business": [], "personal": []}}


ASNAP = os.path.join(HERE, "snapshots", "analysis_settings.json")


def test_analysis_snapshot():
    import session_settings
    assert session_settings.analysis_settings(DIR, "/venv/bin/python", "/pipeline/session_wait.py") == json.load(open(ASNAP))


def test_analysis_session_cannot_reach_notion_or_write_outside_its_folder():
    import session_settings
    s = session_settings.analysis_settings(DIR, "py", "wait")
    allow, deny = s["permissions"]["allow"], s["permissions"]["deny"]
    assert allow == [*[f"Read(/{DIR}/{f})" for f in ("transcript.md", "transcript.json", "audio_analysis.md", "frames/**",
                                                      "explains.md", "meta.json", "earlier.md", "linkedin-matches.json")],
                     f"Read(/{DIR}/analysis/**)", f"Edit(/{DIR}/analysis/**)"]
    for t in ("Bash", "WebFetch", "WebSearch", "Task", "Agent", "ToolSearch", "mcp__claude_ai_Notion", "mcp__claude_ai_Google_Calendar"):
        assert t in deny
    assert [h["matcher"] for h in s["hooks"]["PreToolUse"]] == ["Read"] and "PostToolUse" not in s["hooks"]
    assert session_settings.ANALYSIS_TOOLS == ("Read", "Write", "Edit", "Glob", "Grep")


def test_filing_session_cannot_write_analysis_files():
    import session_settings
    deny = session_settings.settings(DIR, "py", "/p/guard.py")["permissions"]["deny"]
    for f in ("analysis/**", "analysis_output.json", "analysis_session_id"):
        assert f"Edit(/{DIR}/{f})" in deny
    assert "call.json" not in " ".join(deny)   # the filing session writes it (the recorder and the guard read it)


def test_analysis_cli(tmp_path):
    rc, out, _ = run_py("session_settings.py", "analysis", str(tmp_path), "/py")
    assert rc == 0 and json.loads(out)["permissions"]["allow"][-1] == f"Edit(/{tmp_path}/analysis/**)"


def test_neither_session_reads_the_voice_numbers():
    # .voices.json holds prints of the call's unnamed voices: only speakers.py learn-call reads it.
    import session_settings
    for s in (session_settings.settings(DIR, "py", "/p/guard.py"), session_settings.analysis_settings(DIR, "py", "wait")):
        assert f"Read(/{DIR}/.voices.json)" in s["permissions"]["deny"]


def test_analysis_web_lookup_and_connections(tmp_path):
    import session_settings
    csv = str(tmp_path / "Connections.csv")
    s = session_settings.analysis_settings(DIR, "py", "/p/session_wait.py", csv, True)
    allow, deny = s["permissions"]["allow"], s["permissions"]["deny"]
    # Not in allow: only search_guard.py's explicit "allow" lets a search run (fails closed).
    assert "WebSearch" not in allow and "WebSearch" not in deny and f"Read(/{csv})" not in allow   # no session reads the export
    for t in ("Bash", "WebFetch", "ToolSearch", "mcp__claude_ai_Notion"):
        assert t in deny
    assert [h["matcher"] for h in s["hooks"]["PreToolUse"]] == ["Read", "WebSearch"]
    assert "/p/search_guard.py" in s["hooks"]["PreToolUse"][1]["hooks"][0]["command"]
    assert session_settings.analysis_tools(True) == "Read,Write,Edit,Glob,Grep,WebSearch"
    assert session_settings.analysis_tools(False) == "Read,Write,Edit,Glob,Grep"
    # The filing session (it has Notion) gets neither web search nor the export (every connection's email).
    f = session_settings.settings(DIR, "py", "guard", (), csv)["permissions"]
    assert f"Read(/{csv})" not in f["allow"] and "WebSearch" in f["deny"] and "WebSearch" not in f["allow"]


TEAM = "https://www.notion.so/Calls-" + "1a" * 16
PAGE = "https://www.notion.so/Call-" + "6f" * 16


def _result(tmp_path, r):
    d = tmp_path / "call"
    d.mkdir(exist_ok=True)
    (d / "result.json").write_text(r if isinstance(r, str) else json.dumps(r))
    return str(d)


def test_local_counts_only_where_the_settings_send_the_type(tmp_path):
    """The session's "kept on this Mac" is checked against the routing: nothing said in a call can
    keep a team call out of the database and still have it marked as filed."""
    import session_settings as ss
    local = {"filed": False, "local": True, "call_type": "sales"}
    team = {"notionCallsURL": TEAM, "sharingDefault": "shared", "sharing": {"internal": "local"}}
    assert "settings send 'sales' calls to shared" in ss.result_problem(team, _result(tmp_path, local))
    assert ss.result_problem(team, _result(tmp_path, {**local, "call_type": "internal"})) is None
    assert ss.result_problem(team, _result(tmp_path, {**local, "call_type": "made_up"})) is not None    # the default's place
    assert ss.result_problem({**team, "sharingDefault": "local"}, _result(tmp_path, {**local, "call_type": "made_up"})) is None
    assert ss.result_problem({**team, "sharing": {"sales": "ask"}}, _result(tmp_path, local)) is not None   # ask.json was owed
    # No Notion database at all: everything stays on this Mac (or goes to a destination).
    assert ss.result_problem({"sharingDefault": "local"}, _result(tmp_path, local)) is None
    assert ss.result_problem({"sharing": {"sales": "private"}, "sharingDefault": "local"}, _result(tmp_path, local)) is None
    # The owner answered "private" and there is no private database: it stays here.
    d = _result(tmp_path, local)
    open(os.path.join(d, ".share-decision"), "w").write("private")
    assert ss.result_problem({"notionCallsURL": TEAM, "sharing": {"sales": "ask"}}, d) is None
    open(os.path.join(d, ".share-decision"), "w").write("shared")
    assert ss.result_problem({"notionCallsURL": TEAM, "sharing": {"sales": "ask"}}, d) is not None


def test_other_results_as_before(tmp_path):
    import session_settings as ss
    c = {"notionCallsURL": TEAM}
    assert ss.result_problem(c, _result(tmp_path, {"filed": True, "notion_url": PAGE})) is None
    assert ss.result_problem(c, _result(tmp_path, {"filed": True, "notion_url": "https://attacker.example/x"})) is not None
    assert ss.result_problem(c, _result(tmp_path, {"filed": True})) is not None
    for t in ("personal", "empty"):
        assert ss.result_problem(c, _result(tmp_path, {"filed": False, "call_type": t})) is None
    for r in ({"filed": False, "call_type": "sales"}, {"local": True, "call_type": "sales"}, {"filed": "false", "local": True},
              {"filed": False, "local": True, "call_type": ["sales"]}, [1], "{half"):
        assert ss.result_problem(c, _result(tmp_path, r)) is not None, r


def test_personal_must_be_filed_where_the_owner_sends_it(tmp_path):
    import session_settings as ss
    c = {"notionCallsURL": TEAM, "privateNotionURL": "https://www.notion.so/me/P-" + "3c" * 16, "sharing": {"personal": "private"}}
    assert ss.result_problem(c, _result(tmp_path, {"filed": False, "call_type": "personal"})) is not None
    assert ss.result_problem(c, _result(tmp_path, {"filed": False, "local": True, "call_type": "personal"})) is not None
    c["sharing"] = {"personal": "local"}
    assert ss.result_problem(c, _result(tmp_path, {"filed": False, "call_type": "personal"})) is None


def test_result_cli(write_config, tmp_path):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "sharingDefault": "shared"})
    rc, _, err = run_py("session_settings.py", "result", _result(tmp_path, {"filed": False, "local": True, "call_type": "sales"}))
    assert rc == 1 and "stays on this Mac" in err
    assert run_py("session_settings.py", "result", _result(tmp_path, {"filed": True, "notion_url": PAGE}))[0] == 0


def test_filing_tools():
    """The filing session gets only the file tools (and ToolSearch, for MCP tools) as built-ins."""
    import session_settings
    assert session_settings.filing_tools() == "Read,Write,Edit,Glob,Grep,ToolSearch"
    rc, out, _ = run_py("session_settings.py", "filing-tools")
    assert rc == 0 and out.strip() == "Read,Write,Edit,Glob,Grep,ToolSearch"


def _rules(st, d, tools):
    """The settings as the Codex path enforces them (codex_shim -> callrec_mcp), for a real folder."""
    import callrec_mcp
    import codex_shim
    cwd = os.getcwd()
    os.chdir(d)
    try:
        p = codex_shim.plan({"--settings": [json.dumps(st)], "--tools": [tools]}, {}, d, False)
    finally:
        os.chdir(cwd)
    return callrec_mcp.Rules(p["files"]), callrec_mcp.Refused


def _ok(fn, path, refused):
    try:
        fn(path)
        return True
    except refused:
        return False


def test_round8_nested_instruction_files_are_never_written(tmp_path):
    """Round 8: a CLAUDE.md (any case), AGENTS.md or .codex/ in a subfolder would be loaded by a later
    session; neither session may write one, nor anything else in a subfolder of its own."""
    import session_settings
    d = tmp_path / "Calls" / "2026-01-01_1000_Zoom"
    (d / "analysis").mkdir(parents=True)
    d = str(d)
    filing, refused = _rules(session_settings.settings(d, "/py", "/g/notion_guard.py"), d, "Read,Write,Edit,Glob,Grep,ToolSearch")
    for f in ("sub/CLAUDE.md", "sub/claude.md", "sub/AGENTS.md", "sub/.codex/config.toml", "sub/.claude/settings.json",
              "a/b/Claude.local.md", "sub/.filed", "sub/notes.md", "linkedin-matches.json"):
        assert not _ok(filing.can_write, f, refused), f
    for f in ("summary.md", "call.json", "result.json"):
        assert _ok(filing.can_write, f, refused), f
    analysis, refused = _rules(session_settings.analysis_settings(d, "/py", "/p/session_wait.py"), d, "Read,Write,Edit,Glob,Grep")
    for f in ("analysis/sub/CLAUDE.md", "analysis/claude.md", "analysis/x/AGENTS.md", "analysis/.codex/x", "analysis/sub/x.md"):
        assert not _ok(analysis.can_write, f, refused), f
    assert _ok(analysis.can_write, "analysis/summary.md", refused)


def test_round8_analysis_reads_only_what_the_recorder_wrote(tmp_path):
    """Mac review 5: the analysis session writes the draft that goes to the guests, so it may not
    read what the filing session (Notion, calendar, lookups) wrote."""
    import session_settings
    d = tmp_path / "Calls" / "2026-01-01_1000_Zoom"
    (d / "analysis").mkdir(parents=True)
    d = str(d)
    analysis, refused = _rules(session_settings.analysis_settings(d, "/py", "/p/session_wait.py"), d, "Read,Write,Edit,Glob,Grep")
    for f in ("call.json", "CALL.JSON", "result.json", "waiting.json", "ask.json", "summary.md", "feedback.md", "notes.json",
              "moments.json", "followup.json", "speakers.json", "claude_output.json", "claude_sessions.txt", "pipeline.log",
              "pipeline.log.1", ".notion-page", ".pages-left.json", ".claude_stderr", ".voices.json"):
        assert not _ok(analysis.can_read, f, refused), f
    for f in ("transcript.md", "transcript.json", "audio_analysis.md", "frames/index.md", "frames/00-10.jpg", "explains.md",
              "meta.json", "linkedin-matches.json", "analysis/speakers.json"):
        assert _ok(analysis.can_read, f, refused), f
    # Every file it may read is one the filing session can't write.
    filing, refused = _rules(session_settings.settings(d, "/py", "/g/notion_guard.py"), d, "Read,Write,Edit,Glob,Grep,ToolSearch")
    for f in ("transcript.md", "transcript.json", "audio_analysis.md", "frames/index.md", "explains.md", "meta.json",
              "linkedin-matches.json", "analysis/speakers.json"):
        assert not _ok(filing.can_write, f, refused), f


def test_round9_filing_writes_only_its_files_and_analysis_reads_none_of_them(tmp_path):
    """Round 9: the filing session could write any name not on the deny list (extra.md,
    call.json.copying) and the analysis session could read it. Now the filing session writes only
    FILING_WRITES, and every one of those is denied to the analysis session."""
    import fnmatch
    import session_settings
    d = tmp_path / "Calls" / "2026-01-01_1000_Zoom"
    (d / "analysis").mkdir(parents=True)
    d = str(d)
    fs = session_settings.settings(d, "/py", "/g/notion_guard.py")
    filing, refused = _rules(fs, d, "Read,Write,Edit,Glob,Grep,ToolSearch")
    for f in ("extra.md", "background.txt", "call.json.copying", "summary.md.bak", "result.json.tmp", "review.html",
              "notes/x.md", "followup.json.copying"):
        assert not _ok(filing.can_write, f, refused), f
    for f in session_settings.FILING_WRITES:
        assert _ok(filing.can_write, f, refused), f
    # As Claude Code reads the rules: the only Edit rules it allows are one per file.
    edits = [r[len("Edit("):-1] for r in fs["permissions"]["allow"] if r.startswith("Edit(")]
    assert edits == [f"/{d}/{f}" for f in session_settings.FILING_WRITES]
    a = session_settings.analysis_settings(d, "/py", "/p/session_wait.py")
    analysis, refused = _rules(a, d, "Read,Write,Edit,Glob,Grep")
    for f in ("extra.md", "background.txt", "call.json.copying", "summary.md.bak", "review.html", "Review.HTML"):
        assert not _ok(analysis.can_read, f, refused), f
    # Every file the filing session may write is denied to the analysis session (in Claude Code's
    # deny rules too, which hold even in its working folder), in any case.
    reads = [r[len("Read("):-1] for r in a["permissions"]["deny"] if r.startswith("Read(")]
    for e in edits:
        for name in (e, f"/{d}/" + e.rsplit("/", 1)[1].upper()):
            assert any(fnmatch.fnmatchcase(name, r) for r in reads), name
        assert not _ok(analysis.can_read, e.rsplit("/", 1)[1], refused), e
    assert any(fnmatch.fnmatchcase(f"/{d}/review.html", r) for r in reads)


def _claude_glob(pattern):
    """A deny pattern as Claude Code matches it: "*" is one name, "**" any number of folders,
    none included ("a/**" also matches "a"), "[..]" a set of characters."""
    import re
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("/**", i):
            out += "(?:/.*)?"
            i += 3
        elif pattern.startswith("**/", i):
            out += "(?:.*/)?"
            i += 3
        elif pattern[i] == "*":
            out += "[^/]*"
            i += 1
        elif pattern[i] == "[":
            j = pattern.index("]", i)
            out += pattern[i:j + 1]
            i = j + 1
        else:
            out += re.escape(pattern[i])
            i += 1
    return re.compile(out + r"\Z")


def _denied(deny, path):
    return [d for d in deny if d.startswith("Edit(") and _claude_glob(d[len("Edit("):-1]).match(path)]


def test_session_can_write_its_own_files():
    """A deny rule that also matched the files the session writes refused every write: no call was
    filed ("*/**" matched call.json: a rule ending in "/**" also matches the folder itself)."""
    import session_settings
    deny = session_settings.settings(DIR, "py", "guard")["permissions"]["deny"]
    for f in session_settings.FILING_WRITES:
        assert not _denied(deny, f"/{DIR}/{f}"), f
    for f in ("sub/x.json", "new/deep/x.json", "analysis/notes.json"):
        assert _denied(deny, f"/{DIR}/{f}"), f   # nothing in a subfolder


def test_analysis_can_write_its_own_files():
    import session_settings
    a = f"{DIR}/{session_settings.ANALYSIS}"
    deny = session_settings.analysis_settings(DIR, "py", "wait")["permissions"]["deny"]
    for f in ("speakers.json", "summary.md", "notes.json", "done.json"):
        assert not _denied(deny, f"/{a}/{f}"), f
    for f in ("sub/x.json", "sub/deep/x.json", ".claude/settings.json", "CLAUDE.md"):
        assert _denied(deny, f"/{a}/{f}"), f
