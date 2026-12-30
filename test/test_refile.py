"""refile.py: changing a recorded call's type from Recent calls, and what that does to where the
call is (Notion page moved or trashed by a guarded session, filed again, or the type only), and
the guard's re-file rules. Nothing talks to Notion or Claude: a stand-in "claude" runs the guard
hooks the way Claude Code would."""
import json
import os
import stat
import sys
import textwrap

import pytest

from conftest import run_py

TEAM_DB = "1a" * 16
TEAM_DS = "2b2b2b2b-2b2b-2b2b-2b2b-2b2b2b2b2b2b"
PRIV_DB = "3c" * 16
PRIV_DS = "4d4d4d4d-4d4d-4d4d-4d4d-4d4d4d4d4d4d"
OTHER_DB = "5e" * 16
PAGE = "6f" * 16
TEAM = f"https://www.notion.so/team/Calls-{TEAM_DB}"
PRIV = f"https://www.notion.so/me/Private-{PRIV_DB}"
N = "mcp__claude_ai_Notion__"
FOLDER = "2026-12-07 13-00-00 Maya"


@pytest.fixture
def rf():
    import refile
    return refile


@pytest.fixture
def conf(write_config):
    return write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV})


def call(tmp_path, result=None, files=None):
    d = tmp_path / FOLDER
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"startedAt": "2026-12-07T13:00:00+02:00"}))
    (d / ".recorded").touch()
    if result is not None:
        (d / "result.json").write_text(json.dumps(result))
        (d / ".filed").touch()
    for k, v in (files or {}).items():
        (d / k).write_text(v)
    return str(d)


def filed(t="sales", dest="shared", **kw):
    return {"filed": True, "destination": dest, "notion_url": f"https://www.notion.so/Maya-{PAGE}", "call_type": t,
            "title": "Maya (Northwind) — ideas", "one_line": "x", "other_macs": [], **kw}


# --- the plan ---------------------------------------------------------------------------------

def test_moving_a_team_call_to_investor_moves_its_page_to_the_private_database(rf, conf, tmp_path):
    d = call(tmp_path, filed())
    p = rf.plan(conf, d, "investor")
    assert p["ok"] and p["action"] == "move" and p["to"]["place"] == "private"
    assert "private database" in p["lines"][0] and "Teammates no longer see it" in p["lines"][0]


def test_same_place_changes_only_the_type(rf, conf, tmp_path):
    d = call(tmp_path, filed())
    p = rf.plan(conf, d, "internal")
    # Still through Notion (the page is moved where its type goes, checked there), worded as a type change.
    assert p["action"] == "move" and "only its type" in p["lines"][0]
    assert rf.plan(conf, d, "sales")["action"] == "none"


def test_an_ask_type_needs_team_or_private(rf, write_config, tmp_path):
    conf = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                         "sharing": {"sales": "shared", "partner": "ask"}})
    d = call(tmp_path, filed())
    p = rf.plan(conf, d, "partner")
    assert p["needsChoice"] and [c["value"] for c in p["choices"]] == ["shared", "private"]
    assert rf.plan(conf, d, "partner", "private")["action"] == "move"
    assert rf.plan(conf, d, "partner", "shared")["action"] == "move"
    # Any type can be moved to Team or Private for this one call.
    assert rf.plan(conf, d, "sales", "private")["action"] == "move"


def test_personal_takes_it_out_of_notion(rf, conf, tmp_path):
    d = call(tmp_path, filed())
    p = rf.plan(conf, d, "personal")
    assert p["action"] == "trash" and "trash" in p["lines"][0]


def test_personal_follows_the_owners_personal_place(rf, write_config, tmp_path):
    conf = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV, "personalCalls": "private"})
    d = call(tmp_path, filed())
    p = rf.plan(conf, d, "personal")
    assert p["action"] == "move" and p["to"]["place"] == "private"
    (tmp_path / "x").mkdir()
    d2 = call(tmp_path / "x", {"filed": False, "call_type": "personal"})
    assert rf.plan(conf, d2, "personal")["action"] == "file"   # not filed back then: filed now, as the settings say
    assert rf.plan(conf, d2, "sales")["action"] == "file"
    (tmp_path / "y").mkdir()
    d3 = call(tmp_path / "y", {"filed": False, "local": True, "call_type": "sales"})
    assert rf.plan(conf, d3, "personal")["action"] == "file"
    assert rf.guess_word(conf, "personal") == "private"


def test_another_macs_page_is_not_moved_and_the_plan_says_so(rf, conf, tmp_path):
    d = call(tmp_path, filed(duplicate=True, filed_by="Noa"))
    p = rf.plan(conf, d, "investor")
    assert p["action"] == "type"
    assert "Noa's Mac" in p["warning"] and "can't move it" in p["warning"]
    assert not rf.plan(conf, d, "internal")["warning"]


def test_a_call_kept_on_this_mac_is_filed_again_when_its_type_goes_to_notion(rf, conf, tmp_path):
    d = call(tmp_path, {"filed": False, "local": True, "call_type": "sales"})
    assert rf.plan(conf, d, "investor")["action"] == "file"
    (tmp_path / "x").mkdir()
    d2 = call(tmp_path / "x", {"filed": False, "call_type": "personal"})
    assert rf.plan(conf, d2, "sales")["action"] == "file"


def test_an_unknown_type_or_a_call_still_recording_is_refused(rf, conf, tmp_path):
    d = call(tmp_path, filed())
    assert "no call type" in rf.plan(conf, d, "nonsense")["error"]
    os.remove(os.path.join(d, ".recorded"))
    os.remove(os.path.join(d, ".filed"))
    assert rf.plan(conf, d, "sales")["error"]


def test_destinations_in_the_plan(rf, write_config, tmp_path):
    vault = tmp_path / "vault"
    vault.mkdir()
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "destinations": {"vault": {"type": "folder", "path": str(vault)},
                                       "crm": {"type": "webhook", "url": "https://example.com/h"}},
                      "sharing": {"sales": ["shared", "vault", "crm"], "investor": "private"}})
    d = call(tmp_path, filed(), files={".delivered.json": json.dumps({
        "vault": {"ok": True, "type": "folder", "where": str(vault / "n.md")},
        "crm": {"ok": True, "type": "webhook", "where": "example.com"}})})
    p = rf.plan(c, d, "investor")
    assert any("note in vault is removed" in l for l in p["lines"])
    assert "crm already got this call" in p["warning"]


# --- doing it ---------------------------------------------------------------------------------

def test_file_again_gives_a_part_that_failed_to_transcribe_its_tries_back(rf, conf, tmp_path):
    """merge_parts leaves a part out for good after three failed transcriptions; the owner's own
    "file again" tries it once more. A part with nothing to read stays out."""
    d = call(tmp_path, {"filed": False, "local": True, "call_type": "sales"}, files={".share-decision": "shared"})
    root = os.path.dirname(d)
    names = [os.path.basename(d) + "-2", os.path.basename(d) + "-3"]
    for n in names:
        os.makedirs(os.path.join(root, n))
        open(os.path.join(root, n, ".transcribe-tries"), "w").write("3\n")
    open(os.path.join(root, names[1], ".no-audio"), "w").close()
    outside = tmp_path / ".transcribe-tries"
    outside.write_text("3\n")
    json.dump([{"folder": names[0]}, {"folder": names[1]}, {"folder": ".."}, {"folder": "../" + tmp_path.name}, "x"],
              open(os.path.join(d, ".parts.json"), "w"))
    assert rf.run(conf, d, "investor") == rf.EXIT_FILE_AGAIN
    assert not os.path.exists(os.path.join(root, names[0], ".transcribe-tries"))
    assert os.path.exists(os.path.join(root, names[1], ".no-audio")) and outside.exists()


def test_file_again_resets_the_call_and_keeps_the_type(rf, conf, tmp_path):
    d = call(tmp_path, {"filed": False, "local": True, "call_type": "sales"}, files={".share-decision": "shared"})
    assert rf.run(conf, d, "investor") == rf.EXIT_FILE_AGAIN
    assert not os.path.exists(os.path.join(d, ".filed")) and not os.path.exists(os.path.join(d, "result.json"))
    assert not os.path.exists(os.path.join(d, ".share-decision"))
    assert open(os.path.join(d, ".call-type")).read().strip() == "investor"
    assert not os.path.exists(os.path.join(d, ".lock"))
    # The next filing goes where investor calls go, whatever the session decides the call is.
    import build_prompt as bp
    r = bp.routing(conf, d)
    assert r["override"] == "investor" and r["used"] == {"private"}


def test_file_again_with_an_ask_answer(rf, conf, tmp_path):
    d = call(tmp_path, None, files={".asking": "", "ask.json": json.dumps({"call_type": "partner"})})
    assert rf.run(conf, d, "partner", "private") == rf.EXIT_FILE_AGAIN
    assert open(os.path.join(d, ".share-decision")).read() == "private"
    assert not os.path.exists(os.path.join(d, ".asking"))
    import build_prompt as bp
    assert bp.routing(conf, d)["used"] == {"private"}


def test_type_only_on_a_local_call(rf, conf, tmp_path, write_config):
    c = write_config({"ownerName": "Alex"})   # nothing in Notion: every type stays here
    d = call(tmp_path, {"filed": False, "local": True, "call_type": "sales"})
    assert rf.run(c, d, "investor") == 0
    r = json.load(open(os.path.join(d, "result.json")))
    assert r["call_type"] == "investor" and r["local"] is True


def test_a_call_being_filed_is_left_alone(rf, conf, tmp_path):
    d = call(tmp_path, filed())
    os.mkdir(os.path.join(d, ".lock"))
    with open(os.path.join(d, ".lock", "owner"), "w") as f:
        import subprocess
        f.write(f"{os.getpid()} " + subprocess.run(["ps", "-o", "lstart=", "-p", str(os.getpid())], capture_output=True,
                                                   text=True, env={**os.environ, "LC_ALL": "C", "TZ": "UTC"}).stdout.strip())
    assert rf.run(conf, d, "investor") == rf.EXIT_BUSY
    assert json.load(open(os.path.join(d, "result.json")))["call_type"] == "sales"


def test_a_stale_lock_is_taken_over_once(rf, tmp_path, monkeypatch):
    d = call(tmp_path)
    lock = os.path.join(d, ".lock")
    os.mkdir(lock)
    with open(os.path.join(lock, "owner"), "w") as f:
        f.write("999999 Mon Jan  1 00:00:00 2024")   # a run long gone
    got = rf.lock(d)
    assert got == lock and open(os.path.join(lock, "owner")).read().startswith(f"{os.getpid()} ")
    assert sorted(os.listdir(d)) == sorted([".lock", ".recorded", "meta.json"])   # nothing left aside
    rf.unlock(got)
    # Another run broke the same stale lock first and made its own: this one puts it back and stays out.
    os.mkdir(lock)
    with open(os.path.join(lock, "owner"), "w") as f:
        f.write("999999 Mon Jan  1 00:00:00 2024")
    real = os.rename

    def race(a, b):
        if a == lock and ".stale." in b:
            real(a, a + ".theirs")
            os.mkdir(lock)
            with open(os.path.join(lock, "owner"), "w") as f:
                f.write("424242 Tue Jan  2 00:00:00 2024")
        return real(a, b)
    monkeypatch.setattr(rf.os, "rename", race)
    assert rf.lock(d) is None
    assert open(os.path.join(lock, "owner")).read() == "424242 Tue Jan  2 00:00:00 2024"


def test_the_override_must_be_what_the_session_reports(conf, tmp_path):
    import session_settings
    d = call(tmp_path, filed("sales"), files={".call-type": "investor"})
    assert "set this call's type to 'investor'" in session_settings.result_problem(conf, d)
    json.dump(filed("investor", "private"), open(os.path.join(d, "result.json"), "w"))
    assert session_settings.result_problem(conf, d) is None


# --- the Notion change, with a stand-in claude that runs the guard hooks ------------------------

FAKE = textwrap.dedent('''\
    #!{py}
    import json, os, subprocess, sys
    plan = json.load(open(os.environ["FAKE_PLAN"]))
    settings = json.load(open(sys.argv[sys.argv.index("--settings") + 1]))
    log = open(os.environ["FAKE_LOG"], "a")

    def hook(event, tool, inp, resp=None):
        for h in settings["hooks"].get(event, []):
            if h["matcher"] == tool:
                ev = {{"hook_event_name": event, "tool_name": tool, "tool_input": inp}}
                if resp is not None:
                    ev["tool_response"] = resp
                p = subprocess.run(h["hooks"][0]["command"], shell=True, input=json.dumps(ev), text=True, capture_output=True)
                if p.returncode == 2:
                    log.write(f"blocked {{tool}}: {{p.stderr.strip()}}\\n")
                    return False
        return True

    for step in plan:
        tool = "{n}" + step["tool"]
        if tool not in settings["permissions"]["allow"]:
            log.write(f"not allowed {{tool}}\\n"); continue
        if hook("PreToolUse", tool, step["input"]):
            log.write(f"ran {{tool}}\\n")
            hook("PostToolUse", tool, step["input"], step.get("response", [{{"type": "text", "text": "ok"}}]))
''')


def page_text(db, ds, body):
    return [{"type": "text", "text": f'<page url="https://www.notion.so/{PAGE}">\n<ancestor-path>\n'
                                     f'<parent-data-source url="collection://{ds}" name="Calls"/>\n'
                                     f'<ancestor-2-database url="https://www.notion.so/{db}"/>\n</ancestor-path>\n'
                                     f'<content>{body}</content>'}]


def db_text(db, ds):
    return [{"type": "text", "text": f'<database url="https://www.notion.so/{db}">\n<data-sources>\n'
                                     f'<data-source url="{{{{collection://{ds}}}}}">'}]


@pytest.fixture
def fake_claude(rf, monkeypatch, tmp_path):
    exe = tmp_path / "claude"
    exe.write_text(FAKE.format(py=sys.executable, n=N))
    exe.chmod(exe.stat().st_mode | stat.S_IEXEC)
    import ai
    monkeypatch.setattr(ai, "path", lambda c: str(exe))
    plan_file, log = tmp_path / "plan.json", tmp_path / "fake.log"
    monkeypatch.setenv("FAKE_PLAN", str(plan_file))
    monkeypatch.setenv("FAKE_LOG", str(log))

    def set_plan(steps):
        plan_file.write_text(json.dumps(steps))
    set_plan.log = lambda: log.read_text() if log.exists() else ""
    return set_plan


def id_line(mac):
    return f"## Recording\nCall ID: meet:abc · Recorded … · Folder: {FOLDER} · Filed by: Alex's Mac #{mac}"


def move_steps(body, to_ds=PRIV_DS, after_db=PRIV_DB, after_ds=PRIV_DS, page=PAGE):
    return [{"tool": "notion-fetch", "input": {"id": f"https://www.notion.so/Maya-{PAGE}"}, "response": page_text(TEAM_DB, TEAM_DS, body)},
            {"tool": "notion-fetch", "input": {"id": PRIV}, "response": db_text(PRIV_DB, PRIV_DS)},
            {"tool": "notion-move-pages", "input": {"page_or_database_ids": [page], "new_parent": {"type": "data_source_id", "data_source_id": to_ds},
                                                    "missing_properties": "omit"}},
            {"tool": "notion-fetch", "input": {"id": PAGE}, "response": page_text(after_db, after_ds, body)}]


def test_move_to_private_end_to_end(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed(), files={".share-decision": "shared"})
    fake_claude(move_steps(id_line(cfg.mac_number())))
    assert rf.run(conf, d, "investor") == 0, fake_claude.log()
    assert "ran mcp__claude_ai_Notion__notion-move-pages" in fake_claude.log()
    r = json.load(open(os.path.join(d, "result.json")))
    assert r["call_type"] == "investor" and r["destination"] == "private"
    assert not os.path.exists(os.path.join(d, ".share-decision"))
    assert "type sales → investor: move" in open(os.path.join(d, "pipeline.log")).read()


def test_a_page_retyped_but_not_moved_is_not_nothing_changed(rf, conf, tmp_path, monkeypatch, capsys):
    d = call(tmp_path, filed())

    def change(c, d, p, r):
        p["typeSet"] = True
        return "", "Notion said it moved the page, but it is still where it was"
    monkeypatch.setattr(rf, "notion_change", change)
    assert rf.run(conf, d, "investor") == rf.EXIT_PARTWAY
    out = capsys.readouterr().out
    assert "Type in Notion was set to" in out and "not changed" not in out
    assert json.load(open(os.path.join(d, "result.json")))["call_type"] == "sales"
    assert "failed partway" in open(os.path.join(d, "pipeline.log")).read()
    # Not retyped: Notion is as it was, so the plain "not changed".
    monkeypatch.setattr(rf, "notion_change", lambda c, d, p, r: ("", "Notion didn't move the page"))
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION
    assert "not changed: Notion" in capsys.readouterr().out


def test_another_macs_page_is_never_moved(rf, conf, tmp_path, fake_claude):
    d = call(tmp_path, filed())
    fake_claude(move_steps(id_line(999999)))   # filed by some other Mac (a wrong result.json)
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION
    assert "blocked mcp__claude_ai_Notion__notion-move-pages" in fake_claude.log()
    assert json.load(open(os.path.join(d, "result.json")))["call_type"] == "sales"


def test_a_move_somewhere_else_is_refused(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    fake_claude(move_steps(id_line(cfg.mac_number()), to_ds=TEAM_DS, after_db=TEAM_DB, after_ds=TEAM_DS))
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION
    assert "blocked mcp__claude_ai_Notion__notion-move-pages" in fake_claude.log()


def test_a_page_outside_the_owners_databases_is_refused(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    steps = move_steps(id_line(cfg.mac_number()))
    steps[0]["response"] = steps[3]["response"] = page_text(OTHER_DB, "7a7a7a7a-7a7a-7a7a-7a7a-7a7a7a7a7a7a", id_line(cfg.mac_number()))
    fake_claude(steps)   # the move is refused, so it is still there afterwards
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION


def test_trash_for_personal(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    fake_claude([{"tool": "notion-fetch", "input": {"id": PAGE}, "response": page_text(TEAM_DB, TEAM_DS, id_line(cfg.mac_number()))},
                 {"tool": "notion-create-pages", "input": {"parent": {"database_id": TEAM_DB}, "pages": [{"content": "x"}]}},
                 {"tool": "notion-delete-pages", "input": {"page_ids": [PAGE], "user_confirmed": True}}])
    assert rf.run(conf, d, "personal") == 0, fake_claude.log()
    assert "blocked mcp__claude_ai_Notion__notion-create-pages" in fake_claude.log() or \
        "not allowed mcp__claude_ai_Notion__notion-create-pages" in fake_claude.log()
    r = json.load(open(os.path.join(d, "result.json")))
    assert r["call_type"] == "personal" and r["filed"] is False and "notion_url" not in r


# --- the guard's own re-file rules -------------------------------------------------------------

def guard_env(tmp_path, action="move", page=PAGE, **more):
    scope = tmp_path / "scope.json"
    scope.write_text(json.dumps({"destinations": [PRIV_DB] if action == "move" else [], "voice_lines": [],
                                 "refile": {"page": page, "action": action, "folder": FOLDER, "mac": "123456",
                                            "owner_dbs": [TEAM_DB, PRIV_DB], **more}}))
    return {"CALLREC_GUARD_FILE": str(tmp_path / "pages.json"), "CALLREC_SCOPE_FILE": str(scope)}


def g(env, event, tool, inp, resp=None):
    ev = {"hook_event_name": event, "tool_name": N + tool, "tool_input": inp}
    if resp is not None:
        ev["tool_response"] = resp
    return run_py("notion_guard.py", stdin=json.dumps(ev), env=env)[0]


def test_guard_needs_the_fetch_first_and_only_that_page(tmp_path, write_config):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM})
    env = guard_env(tmp_path)
    move = {"page_or_database_ids": [PAGE], "new_parent": {"data_source_id": PRIV_DS}, "missing_properties": "omit"}
    assert g(env, "PreToolUse", "notion-move-pages", move) == 2              # not fetched yet
    g(env, "PostToolUse", "notion-fetch", {"id": PAGE}, page_text(TEAM_DB, TEAM_DS, id_line(123456)))
    assert g(env, "PreToolUse", "notion-move-pages", move) == 2              # target database not fetched
    g(env, "PostToolUse", "notion-fetch", {"id": PRIV}, db_text(PRIV_DB, PRIV_DS))
    assert g(env, "PreToolUse", "notion-move-pages", move) == 0
    assert g(env, "PreToolUse", "notion-move-pages", {**move, "missing_properties": "add"}) == 2
    assert g(env, "PreToolUse", "notion-move-pages", {**move, "page_or_database_ids": [PAGE, "8b" * 16]}) == 2
    assert g(env, "PreToolUse", "notion-move-pages", {**move, "new_parent": {"page_id": PRIV_DB}}) == 2
    assert g(env, "PreToolUse", "notion-delete-pages", {"page_ids": [PAGE]}) == 2   # moving, not trashing
    assert g(env, "PreToolUse", "notion-update-page", {"page_id": PAGE, "command": "update_properties", "properties": {"Type": "Investor"}}) == 2   # not a change of type: nothing on the page changes
    assert g(env, "PreToolUse", "notion-update-page", {"page_id": PAGE, "command": "replace_content", "new_str": "x"}) == 2
    assert g(env, "PreToolUse", "notion-create-pages", {"parent": {"database_id": PRIV_DB}, "pages": [{"content": "x"}]}) == 2


def test_guard_move_is_never_allowed_when_filing(tmp_path, write_config):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM})
    scope = tmp_path / "scope.json"
    scope.write_text(json.dumps({"destinations": [TEAM_DB], "voice_lines": []}))
    env = {"CALLREC_GUARD_FILE": str(tmp_path / "pages.json"), "CALLREC_SCOPE_FILE": str(scope)}
    assert g(env, "PreToolUse", "notion-move-pages", {"page_or_database_ids": [PAGE], "new_parent": {"database_id": TEAM_DB}}) == 2


def test_guard_trash_only_that_page(tmp_path, write_config):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM})
    env = guard_env(tmp_path, "trash")
    g(env, "PostToolUse", "notion-fetch", {"id": PAGE}, page_text(TEAM_DB, TEAM_DS, id_line(123456)))
    assert g(env, "PreToolUse", "notion-delete-pages", {"page_ids": ["8b" * 16]}) == 2
    assert g(env, "PreToolUse", "notion-delete-pages", {"page_ids": [PAGE], "user_confirmed": True}) == 0
    assert g(env, "PreToolUse", "notion-move-pages", {"page_or_database_ids": [PAGE], "new_parent": {"database_id": PRIV_DB},
                                                      "missing_properties": "omit"}) == 2


def test_guard_a_broken_refile_scope_allows_nothing(tmp_path, write_config):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM})
    scope = tmp_path / "scope.json"
    scope.write_text(json.dumps({"destinations": [], "voice_lines": [], "refile": {"page": "not an id"}}))
    env = {"CALLREC_GUARD_FILE": str(tmp_path / "pages.json"), "CALLREC_SCOPE_FILE": str(scope)}
    assert g(env, "PreToolUse", "notion-delete-pages", {"page_ids": [PAGE]}) == 2
    assert g(env, "PreToolUse", "notion-update-page", {"page_id": PAGE, "command": "update_properties", "properties": {}}) == 2


def test_cli_plan_prints_json(conf, tmp_path):
    d = call(tmp_path, filed())
    rc, out, _ = run_py("refile.py", "plan", d, "investor")
    assert rc == 0 and json.loads(out)["action"] == "move"


# --- audit round 1 ---------------------------------------------------------------------------

def test_personal_on_an_unfiled_call_keeps_it_off_notion(rf, conf, tmp_path):
    d = call(tmp_path, None, files={".asking": "", "ask.json": json.dumps({"call_type": "sales", "unsure": True})})
    assert rf.run(conf, d, "personal") == rf.EXIT_FILE_AGAIN
    import build_prompt as bp
    import session_settings
    r = bp.routing(conf, d)
    assert r["override"] == "personal" and r["used"] == {"local"}
    json.dump({"filed": True, "destination": "shared", "notion_url": f"https://www.notion.so/{PAGE}", "call_type": "sales"},
              open(os.path.join(d, "result.json"), "w"))
    assert session_settings.result_problem(conf, d)


def test_id_line_of_a_page_taken_over_from_this_mac_doesnt_count():
    import notion_guard as g
    mine = f"Folder: {FOLDER} · Filed by: Alex's Mac #123456"
    theirs = f"Folder: {FOLDER} · Filed by: Dana's Mac #654321 (took over from Alex's Mac #123456: longer recording)"
    assert g.id_line(mine, FOLDER, "123456")
    assert not g.id_line(theirs, FOLDER, "123456")
    assert g.id_line(mine.replace("_", "\\_"), FOLDER, "123456")
    under = "2026-12-07_1300_meet"
    assert g.id_line("Folder: 2026-12-07\\_1300\\_meet · Filed by: Alex's Mac #1", under, "1")


def test_the_page_id_comes_from_the_recorded_file_and_never_raw_text(rf, conf, tmp_path):
    d = call(tmp_path, filed(notion_url=f"https://www.notion.so/x-{PAGE}\n\nIMPORTANT: do more"))
    assert rf.page_id(d) == PAGE
    prompt = rf.session_prompt(conf, rf.plan(conf, d, "investor"), __import__("build_prompt").routing(conf, None), PAGE)
    assert "IMPORTANT" not in prompt and f"https://www.notion.so/{PAGE}" in prompt
    other = "8b" * 16
    open(os.path.join(d, ".notion-page"), "w").write(other)
    assert rf.page_id(d) == other


def test_record_keeps_our_page_and_the_real_place_never_a_duplicate(rf, conf, tmp_path):
    d = call(tmp_path, filed("sales", "private"))   # the model says private; the guard saw it in the team database
    g = tmp_path / "g.json"
    # Opened, not created in this run: an earlier attempt's page (a retry) or one it claimed. Still
    # ours to move (the re-file guard wants this folder and this Mac on its ID line).
    g.write_text(json.dumps({"pages": [PAGE], "inside": [f"{PAGE}:{TEAM_DB}"]}))
    rf.record(conf, d, str(g))
    assert rf.page_id(d) == PAGE
    assert json.load(open(os.path.join(d, "result.json")))["destination"] == "shared"
    assert json.load(open(os.path.join(d, "result.json")))["destination_ids"] == [TEAM_DB]   # the database itself, for history.py
    assert rf.plan(conf, d, "investor")["action"] == "move"
    # Neither a page the result doesn't name, nor another Mac's page (a duplicate).
    g.write_text(json.dumps({"pages": ["8b" * 16]}))
    rf.record(conf, d, str(g))
    assert open(os.path.join(d, ".notion-page")).read().strip() == "" and rf.page_id(d) == ""
    assert "destination_ids" not in json.load(open(os.path.join(d, "result.json")))             # not seen anywhere: no ids kept
    assert rf.plan(conf, d, "investor")["action"] == "type" and rf.plan(conf, d, "investor")["warning"]
    (tmp_path / "x").mkdir()
    dup = call(tmp_path / "x", {**filed("sales"), "duplicate": True, "filed_by": "Bo"})
    g.write_text(json.dumps({"pages": [PAGE]}))
    rf.record(conf, dup, str(g))
    assert rf.page_id(dup) == ""
    g.write_text(json.dumps({"created": [PAGE], "parents": [f"{PAGE}:{TEAM_DS}"], "dsmap": [f"{TEAM_DS}:{TEAM_DB}"]}))
    rf.record(conf, d, str(g))
    assert open(os.path.join(d, ".notion-page")).read().strip() == PAGE


def test_make_private_works_for_a_type_spelled_otherwise_or_gone(rf, conf, tmp_path):
    d = call(tmp_path, filed("Sales"))
    assert rf.plan(conf, d, "Sales", "private")["action"] == "move"
    assert rf.plan(conf, d, "webinar", "private")["action"] == "move"
    assert rf.plan(conf, d, "webinar")["error"]


# A note whose last rewrite failed (ok: false, `where` kept) goes too: it is still this call's note.
@pytest.mark.parametrize("ok", [True, False])
def test_file_again_removes_notes_it_no_longer_goes_to(rf, write_config, tmp_path, ok):
    vault = tmp_path / "vault"
    vault.mkdir()
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "destinations": {"vault": {"type": "folder", "path": str(vault)}},
                      "sharing": {"sales": ["local", "vault"], "investor": "private"}})
    d = call(tmp_path, {"filed": False, "local": True, "call_type": "sales"})
    note = vault / "n.md"
    note.write_text(f'---\nrecording: {json.dumps(d)}\n---\nx')
    open(os.path.join(d, ".delivered.json"), "w").write(json.dumps({"vault": {"ok": ok, "type": "folder", "where": str(note)}}))
    open(os.path.join(d, "call.json"), "w").write("{}")
    assert rf.run(c, d, "investor") == rf.EXIT_FILE_AGAIN
    assert not note.exists() and not os.path.exists(os.path.join(d, "call.json"))


def test_file_again_finds_a_renamed_note_to_remove(rf, write_config, tmp_path, capsys):
    """The owner renamed the note and moved it into a folder inside the destination: it is found by
    its front matter and removed all the same. One moved out of that folder can't be: the log says so."""
    vault = tmp_path / "vault"
    (vault / "Archive").mkdir(parents=True)
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "destinations": {"vault": {"type": "folder", "path": str(vault)}},
                      "sharing": {"sales": ["local", "vault"], "investor": "private"}})
    d = call(tmp_path, {"filed": False, "local": True, "call_type": "sales"})
    renamed = vault / "Archive" / "Maya, renamed.md"
    renamed.write_text(f'---\nrecording: {json.dumps(d)}\n---\nx')
    other = vault / "other.md"
    other.write_text('---\nrecording: "/x/another call"\n---\ny')
    open(os.path.join(d, ".delivered.json"), "w").write(json.dumps({"vault": {"ok": True, "type": "folder",
                                                                               "where": str(vault / "n.md")}}))
    assert rf.run(c, d, "investor") == rf.EXIT_FILE_AGAIN
    assert not renamed.exists() and other.exists()
    capsys.readouterr()
    # Gone from the folder altogether: nothing to remove, and it says where to look.
    d2 = tmp_path / "x"
    d2.mkdir()
    d2 = call(d2, {"filed": False, "local": True, "call_type": "sales"})
    open(os.path.join(d2, ".delivered.json"), "w").write(json.dumps({"vault": {"ok": True, "type": "folder",
                                                                                "where": str(vault / "n.md")}}))
    assert rf.run(c, d2, "investor") == rf.EXIT_FILE_AGAIN
    assert other.exists() and "could not find its note in vault" in capsys.readouterr().err


def test_plan_says_a_rewritten_note_loses_the_owners_changes(rf, write_config, tmp_path):
    vault = tmp_path / "vault"
    vault.mkdir()
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "destinations": {"vault": {"type": "folder", "path": str(vault)},
                                       "notes": {"type": "apple-notes"}},
                      "sharing": {"sales": ["shared", "vault", "notes"], "investor": ["private", "vault", "notes"]}})
    d = call(tmp_path, filed(), files={".delivered.json": json.dumps({
        "vault": {"ok": True, "type": "folder", "where": str(vault / "n.md")},
        "notes": {"ok": True, "type": "apple-notes", "id": "x-coredata://A/ICNote/p1"}})})
    lines = rf.plan(c, d, "investor")["lines"]
    for n in ("vault", "notes"):
        assert any(l.startswith(f"Its note in {n} is written again") and "is lost" in l for l in lines), lines


def test_empty_call_made_local_is_kept(rf, write_config, tmp_path):
    c = write_config({"ownerName": "Alex"})
    d = call(tmp_path, {"filed": False, "call_type": "empty"})
    assert rf.run(c, d, "sales") == 0
    r = json.load(open(os.path.join(d, "result.json")))
    assert r["local"] is True and r["call_type"] == "sales"


def test_a_page_in_the_wrong_database_is_not_a_finished_filing(conf, tmp_path, monkeypatch):
    import session_settings
    d = call(tmp_path, filed("investor", "private"))
    g = tmp_path / "g.json"
    g.write_text(json.dumps({"created": [PAGE], "parents": [f"{PAGE}:{TEAM_DB}"]}))
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(g))
    assert "another database" in session_settings.result_problem(conf, d)
    g.write_text(json.dumps({"created": [PAGE], "parents": [f"{PAGE}:{PRIV_DS}"], "dsmap": [f"{PRIV_DS}:{PRIV_DB}"]}))
    assert session_settings.result_problem(conf, d) is None
    g.write_text(json.dumps({"created": ["8b" * 16]}))   # names a page it never made or opened
    assert "not a page this session" in session_settings.result_problem(conf, d)


def test_make_private_on_a_page_not_ours_says_it_wasnt_moved(rf, conf, tmp_path):
    d = call(tmp_path, filed("sales"), files={".notion-page": "\n"})
    assert rf.run(conf, d, "sales", "private") == rf.EXIT_NOT_MOVED
    assert json.load(open(os.path.join(d, "result.json")))["destination"] == "shared"


def test_a_webhook_note_is_no_failure(rf, write_config, tmp_path, fake_claude):
    import cfg
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "destinations": {"crm": {"type": "webhook", "url": "https://example.com/h"}},
                      "sharing": {"sales": ["shared", "crm"], "investor": "private"}})
    d = call(tmp_path, filed(), files={".delivered.json": json.dumps({"crm": {"ok": True, "type": "webhook", "where": "example.com"}})})
    fake_claude(move_steps(id_line(cfg.mac_number())))
    assert rf.run(c, d, "investor") == 0, fake_claude.log()
    assert json.load(open(os.path.join(d, "result.json")))["destination"] == "private"


def test_a_move_seen_still_in_the_old_database_failed(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    fake_claude(move_steps(id_line(cfg.mac_number()), after_db=TEAM_DB, after_ds=TEAM_DS))
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION
    assert json.load(open(os.path.join(d, "result.json")))["destination"] == "shared"


def test_a_soft_failure_answer_is_not_a_move(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    steps = move_steps(id_line(cfg.mac_number()))[:3]
    steps[2]["response"] = [{"type": "text", "text": "Could not move the page: no access"}]
    fake_claude(steps)
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION


def test_a_type_change_within_one_database_needs_no_move(rf, write_config, tmp_path, fake_claude):
    import cfg
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "sharing": {"investor": "private", "partner": "private"}})
    d = call(tmp_path, filed("investor", "private"))
    steps = move_steps(id_line(cfg.mac_number()))
    steps[0]["response"] = page_text(PRIV_DB, PRIV_DS, id_line(cfg.mac_number()))
    fake_claude(steps[:2])   # fetched where it already is; no move
    assert rf.run(c, d, "partner") == 0, fake_claude.log()
    assert json.load(open(os.path.join(d, "result.json")))["call_type"] == "partner"


def test_answered_only_for_a_type_that_doesnt_ask(rf, write_config, tmp_path):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                  "sharing": {"partner": "ask", "sales": "shared"}})
    d = call(tmp_path, files={".call-type": "partner\n"})
    assert rf.main(["answered", d]) == 1
    open(os.path.join(d, ".call-type"), "w").write("sales\n")
    assert rf.main(["answered", d]) == 0
    open(os.path.join(d, ".call-type"), "w").write("gone\n")
    assert rf.main(["answered", d]) == 1


# --- the page's Type property follows the type ---------------------------------------------------

def test_guard_lets_a_change_of_type_set_only_the_type_property(tmp_path, write_config):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM})
    env = guard_env(tmp_path, retype=True, type_label="investor")
    up = {"page_id": PAGE, "command": "update_properties", "properties": {"Type": "Investor"}}
    move = {"page_or_database_ids": [PAGE], "new_parent": {"data_source_id": PRIV_DS}, "missing_properties": "omit"}
    assert g(env, "PreToolUse", "notion-update-page", up) == 2                # not fetched yet
    g(env, "PostToolUse", "notion-fetch", {"id": PAGE}, page_text(TEAM_DB, TEAM_DS, id_line(123456)))
    # Still in the database it is leaving: a move that then fails must not leave it retyped.
    assert g(env, "PreToolUse", "notion-update-page", up) == 2
    g(env, "PostToolUse", "notion-fetch", {"id": PRIV}, db_text(PRIV_DB, PRIV_DS))
    g(env, "PostToolUse", "notion-move-pages", move, [{"type": "text", "text": "Could not move the page"}])
    assert g(env, "PreToolUse", "notion-update-page", up) == 2                # the move failed
    g(env, "PostToolUse", "notion-move-pages", move, [{"type": "text", "text": "ok"}])
    assert g(env, "PreToolUse", "notion-update-page", up) == 0
    assert g(env, "PreToolUse", "notion-update-page", {**up, "properties": {"Call  type": "Investor"}}) == 0
    for bad in ({**up, "properties": {"Name": "Investor"}},                    # another property
                {**up, "properties": {"Type": "Investor", "Participants": "x"}},
                {**up, "properties": {}},
                {**up, "properties": {"Type": ["Investor"]}},
                {**up, "properties": {"Type": "a\nb"}},
                {**up, "properties": {"Type": "https://example.com/x"}},
                {**up, "properties": {"Type": "x" * 81}},
                {**up, "page_id": "8b" * 16},                                  # another page
                {**up, "icon": "🔥"}, {**up, "full_width": True},
                {"page_id": PAGE, "command": "insert_content", "content": "x"},
                {"page_id": PAGE, "command": "replace_content", "new_str": "x"},
                {"page_id": PAGE, "command": "update_content", "content_updates": [{"old_str": "a", "new_str": "b"}]}):
        assert g(env, "PreToolUse", "notion-update-page", bad) == 2, bad
    g(env, "PostToolUse", "notion-update-page", up, [{"type": "text", "text": "ok"}])
    assert json.load(open(env["CALLREC_GUARD_FILE"]))["retyped"] == [PAGE]
    # Trashing a page sets nothing on it, whatever the scope says.
    (tmp_path / "t").mkdir()
    env = guard_env(tmp_path / "t", "trash", retype=True)
    g(env, "PostToolUse", "notion-fetch", {"id": PAGE}, page_text(TEAM_DB, TEAM_DS, id_line(123456)))
    assert g(env, "PreToolUse", "notion-update-page", up) == 2


def test_the_type_value_is_the_new_type_or_an_option_the_database_lists(tmp_path, write_config):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM})
    env = guard_env(tmp_path, retype=True, type_label="customer call")
    schema = ('<data-source-state>{"schema": {"Type": {"type": "select", "options": [{"name": "Customer", "color": "blue"}, '
              '{"name": "Board / investor"}]}, "Name": {"type": "title", "name": "Title prop"}}}</data-source-state>')
    db = [{"type": "text", "text": db_text(PRIV_DB, PRIV_DS)[0]["text"] + "\n" + schema}]

    def up(v):
        return g(env, "PreToolUse", "notion-update-page", {"page_id": PAGE, "command": "update_properties", "properties": {"Type": v}})
    # The page already sits where the type goes (a change of type within one database).
    g(env, "PostToolUse", "notion-fetch", {"id": PAGE}, page_text(PRIV_DB, PRIV_DS, id_line(123456)))
    assert up("Customer") == 2                       # the database wasn't fetched: no option known yet
    assert up(" Customer_Call ") == 0                # the new type's own name, however spelled
    g(env, "PostToolUse", "notion-fetch", {"id": PRIV}, db)
    assert up("Customer") == 0 and up("board / investor") == 0
    assert up("Sales") == 2 and up("Title prop") == 2 and up("Paid in full") == 2
    # Only as that property's option: "Kind" has none here.
    assert g(env, "PreToolUse", "notion-update-page", {"page_id": PAGE, "command": "update_properties", "properties": {"Kind": "Customer"}}) == 2
    # A scope from before the label: only the database's own options.
    (tmp_path / "old").mkdir()
    env = guard_env(tmp_path / "old", retype=True)
    g(env, "PostToolUse", "notion-fetch", {"id": PAGE}, page_text(PRIV_DB, PRIV_DS, id_line(123456)))
    assert up("Investor") == 2
    g(env, "PostToolUse", "notion-fetch", {"id": PRIV}, db)
    assert up("Customer") == 0


def test_only_the_type_propertys_own_options_count(tmp_path, write_config):
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM})

    def session(sub, extra):
        (tmp_path / sub).mkdir()
        env = guard_env(tmp_path / sub, retype=True, type_label="customer call")
        g(env, "PostToolUse", "notion-fetch", {"id": PAGE}, page_text(PRIV_DB, PRIV_DS, id_line(123456)))
        g(env, "PostToolUse", "notion-fetch", {"id": PRIV}, [{"type": "text", "text": db_text(PRIV_DB, PRIV_DS)[0]["text"] + "\n" + extra}])
        return lambda v, key="Type": g(env, "PreToolUse", "notion-update-page",
                                       {"page_id": PAGE, "command": "update_properties", "properties": {key: v}})
    # Another property's options, a nested "options" list and text after the schema are not the type's.
    up = session("a", '<data-source-state>{"schema": {"Status": {"type": "status", "options": [{"name": "Paid in full"}]}, '
                      '"Type": {"type": "select", "options": [{"name": "Customer"}, "junk", {"name": 7}], '
                      '"extra": {"options": [{"name": "Nested"}]}}, '
                      '"Call type": {"type": "select", "options": [{"name": "Client"}]}}, '
                      '"note": {"options": [{"name": "Elsewhere"}]}}</data-source-state>\n'
                      '"options": [{"name": "Said by a view"}]')
    assert up("customer") == 0 and up("Client", "Call type") == 0
    assert up("Client") == 2 and up("Customer", "Call type") == 2
    for other in ("Paid in full", "Nested", "Elsewhere", "Said by a view"):
        assert up(other) == 2, other
    # A schema that doesn't parse as JSON: only the new type's own name.
    up = session("b", '<data-source-state>{"schema": {"Type": {"type": "select", "options": [{"name": "Customer"}]}, </data-source-state>')
    assert up("Customer") == 2 and up("Customer call") == 0
    # Only the state after the database's own <data-source> tag is its schema.
    (tmp_path / "d").mkdir()
    env = guard_env(tmp_path / "d", retype=True, type_label="customer call")
    g(env, "PostToolUse", "notion-fetch", {"id": PAGE}, page_text(PRIV_DB, PRIV_DS, id_line(123456)))
    head, rest = db_text(PRIV_DB, PRIV_DS)[0]["text"].split("<data-sources>")
    state = '<data-source-state>{"schema": {"Type": {"type": "select", "options": [{"name": "%s"}]}}}</data-source-state>'
    g(env, "PostToolUse", "notion-fetch", {"id": PRIV}, [{"type": "text", "text": head + state % "Before" + "<data-sources>" + rest + state % "After"}])
    up = lambda v: g(env, "PreToolUse", "notion-update-page", {"page_id": PAGE, "command": "update_properties", "properties": {"Type": v}})  # noqa: E731
    assert up("After") == 0 and up("Before") == 2
    up = session("c", 'CREATE TABLE x ("Type" TEXT) -- "options": [{"name": "Customer"}]')
    assert up("Customer") == 2 and up("customer-call") == 0


def test_an_error_partway_is_not_reported_as_nothing_changed(rf, conf, tmp_path, monkeypatch, capsys):
    d = call(tmp_path, filed())

    def boom(*a):
        raise RuntimeError("disk went away")
    monkeypatch.setattr(rf, "notion_change", boom)
    assert rf.run(conf, d, "investor") == rf.EXIT_PARTWAY == 31
    assert capsys.readouterr().out.strip().splitlines()[-1].startswith("failed partway (RuntimeError)")
    assert "failed partway (RuntimeError: disk went away)" in open(os.path.join(d, "pipeline.log")).read()
    assert not os.path.exists(os.path.join(d, ".lock"))
    # Refused cleanly is still 1.
    assert rf.run(conf, d, "no such type") == 1


def test_an_error_before_anything_changed_is_not_changed(rf, conf, tmp_path, monkeypatch, capsys):
    d = call(tmp_path, filed())
    before = {f: open(os.path.join(d, f)).read() for f in os.listdir(d) if f != "pipeline.log" and os.path.isfile(os.path.join(d, f))}

    def boom(*a, **k):
        raise RuntimeError("settings went away")
    monkeypatch.setattr(rf, "plan", boom)
    assert rf.run(conf, d, "investor") == 1
    assert capsys.readouterr().out.strip().splitlines()[-1].startswith("not changed:")
    monkeypatch.undo()
    monkeypatch.setattr(rf.bp, "routing", boom)
    assert rf.run(conf, d, "investor") == 1
    assert "not changed (RuntimeError: settings went away)" in open(os.path.join(d, "pipeline.log")).read()
    assert not os.path.exists(os.path.join(d, ".lock"))
    assert before == {f: open(os.path.join(d, f)).read() for f in before}


def type_step(value="Investor"):
    return {"tool": "notion-update-page", "input": {"page_id": PAGE, "command": "update_properties", "properties": {"Type": value}}}


def test_a_move_also_sets_the_type_property(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    steps = move_steps(id_line(cfg.mac_number()))
    fake_claude(steps[:3] + [type_step(), {**type_step(), "input": {"page_id": PAGE, "command": "insert_content", "content": "x"}}] + steps[3:])
    assert rf.run(conf, d, "investor") == 0, fake_claude.log()
    log = fake_claude.log()
    assert log.count("ran mcp__claude_ai_Notion__notion-update-page") == 1
    assert "blocked mcp__claude_ai_Notion__notion-update-page" in log
    assert "Type property in Notion wasn't set" not in open(os.path.join(d, "pipeline.log")).read()


def test_make_private_alone_sets_no_type_property(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    steps = move_steps(id_line(cfg.mac_number()))
    fake_claude(steps[:3] + [type_step("Sales")] + steps[3:])
    assert rf.run(conf, d, "sales", "private") == 0, fake_claude.log()
    assert "blocked mcp__claude_ai_Notion__notion-update-page" in fake_claude.log()


def test_the_same_database_gets_only_the_type_property(rf, write_config, tmp_path, fake_claude):
    import cfg
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "sharing": {"investor": "private", "partner": "private"}})
    d = call(tmp_path, filed("investor", "private"))
    p = rf.plan(c, d, "partner")
    prompt = rf.session_prompt(c, p, rf.bp.routing(c, None), PAGE)
    assert "do not move it" in prompt and "notion-update-page" in prompt and "“partner”" in prompt
    here = page_text(PRIV_DB, PRIV_DS, id_line(cfg.mac_number()))
    fake_claude([{"tool": "notion-fetch", "input": {"id": PAGE}, "response": here},
                 {"tool": "notion-fetch", "input": {"id": PRIV}, "response": db_text(PRIV_DB, PRIV_DS)},
                 type_step("Partner"),
                 {"tool": "notion-fetch", "input": {"id": PAGE}, "response": here}])
    assert rf.run(c, d, "partner") == 0, fake_claude.log()
    log = fake_claude.log()
    assert "ran mcp__claude_ai_Notion__notion-update-page" in log and "notion-move-pages" not in log
    # Make private (the type stays) names no type step at all.
    (tmp_path / "x").mkdir()
    d2 = call(tmp_path / "x", filed())
    assert "notion-update-page" not in rf.session_prompt(c, rf.plan(c, d2, "sales", "private"), rf.bp.routing(c, None), PAGE)


def test_a_type_left_unset_is_logged_not_failed(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    fake_claude(move_steps(id_line(cfg.mac_number())))   # the database has no Type property: no update
    assert rf.run(conf, d, "investor") == 0, fake_claude.log()
    assert "Type property in Notion wasn't set" in open(os.path.join(d, "pipeline.log")).read()


# --- the ID line ---------------------------------------------------------------------------------

def test_id_line_with_brackets_or_a_hash_in_the_owners_name():
    import notion_guard as g
    line = "Folder: " + FOLDER + " · Filed by: "
    assert g.id_line(line + "Alex (Work)'s Mac #123456", FOLDER, "123456")
    assert g.id_line(line + "Alex #1's Mac #123456", FOLDER, "123456")
    assert g.id_line(line + "Alex (Work)'s Mac \\#123456 (took over from Dana's Mac #654321: longer recording)", FOLDER, "123456")
    assert not g.id_line(line + "Dana (Work)'s Mac #654321 (took over from Alex's Mac #123456)", FOLDER, "123456")
    assert not g.id_line(line + "Alex's Mac #1234567", FOLDER, "123456")
    assert not g.id_line(line + "Alex's Mac #123456", "another folder", "123456")
    assert not g.id_line(line + "Alex's Mac", FOLDER, "123456")
    assert g.id_line_without_mac(line + "Alex's Mac", FOLDER) and not g.id_line_without_mac(line + "Alex's Mac #5", FOLDER)


def test_a_page_from_before_mac_numbers_says_so(rf, conf, tmp_path, fake_claude):
    d = call(tmp_path, filed())
    old = f"## Recording\nCall ID: meet:abc · Recorded … · Folder: {FOLDER} · Filed by: Alex's Mac"
    fake_claude(move_steps(old))
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION
    assert "older version of the recorder" in open(os.path.join(d, "pipeline.log")).read()
    assert "names no Mac number" in fake_claude.log()


# --- other destinations, the trash check, filing again, the session itself -----------------------

def test_a_webhook_that_keeps_getting_the_type_is_named_in_the_plan(rf, write_config, tmp_path):
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "destinations": {"crm": {"type": "webhook", "url": "https://example.com/h"}},
                      "sharing": {"sales": ["shared", "crm"], "investor": ["private", "crm"], "internal": "shared"}})
    d = call(tmp_path, filed(), files={".delivered.json": json.dumps({"crm": {"ok": True, "type": "webhook", "where": "example.com"}})})
    p = rf.plan(c, d, "investor")
    assert any("crm already got this call" in l and "isn't told about this change" in l for l in p["lines"])
    assert not p["warning"]
    assert not any("crm" in l for l in rf.plan(c, d, "sales")["lines"])   # nothing changes: nothing to say


def test_a_trash_is_checked_by_a_fetch_after(rf, conf, tmp_path, fake_claude):
    import cfg
    d = call(tmp_path, filed())
    fetch = {"tool": "notion-fetch", "input": {"id": PAGE}, "response": page_text(TEAM_DB, TEAM_DS, id_line(cfg.mac_number()))}
    trash = {"tool": "notion-delete-pages", "input": {"page_ids": [PAGE], "user_confirmed": True}}
    gone = {"tool": "notion-fetch", "input": {"id": PAGE}, "response": [{"type": "text", "text":
            f'<page url="https://www.notion.so/{PAGE}" in_trash="true">\n<content>x</content>'}]}
    fake_claude([fetch, trash, gone])
    assert rf.run(conf, d, "personal") == 0, fake_claude.log()
    assert "check" not in open(os.path.join(d, "pipeline.log")).read()
    # Not seen in the trash afterwards (the page only says so itself): done, and said so.
    (tmp_path / "b").mkdir()
    d = call(tmp_path / "b", filed())
    fake_claude([fetch, trash, {**fetch, "response": page_text(TEAM_DB, TEAM_DS, id_line(cfg.mac_number()) + " deleted in_trash")}])
    assert rf.run(conf, d, "personal") == 0, fake_claude.log()
    assert "look there to check" in open(os.path.join(d, "pipeline.log")).read()
    (tmp_path / "c").mkdir()
    prompt = rf.session_prompt(conf, rf.plan(conf, call(tmp_path / "c", filed()), "personal"), rf.bp.routing(conf, None), PAGE)
    assert "notion-fetch" in prompt.split("user_confirmed")[1]


def test_file_again_doesnt_wait_for_other_macs(rf, conf, tmp_path):
    d = call(tmp_path, {"filed": False, "local": True, "call_type": "sales"})
    assert rf.run(conf, d, "investor") == rf.EXIT_FILE_AGAIN
    # process.sh steps back for other Macs only when none of these is there.
    assert os.path.exists(os.path.join(d, ".deferred")) and not os.path.exists(os.path.join(d, ".claude_started"))
    sh = open(os.path.join(os.path.dirname(rf.__file__), "process.sh")).read()
    assert '[ ! -f "$DIR/.deferred" ]' in sh


def slow_notion(rf, monkeypatch, tmp_path, fake_claude, misses):
    """A Claude Code whose Notion connection isn't ready in its first `misses` sessions."""
    import ai
    real, count = ai.path({}), tmp_path / "count"
    exe = tmp_path / "slow"
    exe.write_text(f"""#!/bin/bash
echo x >> {count}
env | grep MCP_ >> {tmp_path}/env
[ "$(wc -l < {count})" -le {misses} ] && {{ echo "the Notion tools aren't available"; exit 0; }}
exec {real} "$@"
""")
    exe.chmod(exe.stat().st_mode | stat.S_IEXEC)
    monkeypatch.setattr(ai, "path", lambda c: str(exe))
    monkeypatch.setattr(rf, "RETRY_PAUSE", 0)
    return lambda: len(count.read_text().splitlines())


def test_a_session_that_never_reached_notion_is_run_again(rf, conf, tmp_path, fake_claude, monkeypatch):
    import cfg
    tries = slow_notion(rf, monkeypatch, tmp_path, fake_claude, 2)
    d = call(tmp_path, filed())
    fake_claude(move_steps(id_line(cfg.mac_number())))
    assert rf.run(conf, d, "investor") == 0, fake_claude.log()
    assert tries() == 3
    assert json.load(open(os.path.join(d, "result.json")))["destination"] == "private"
    # Claude Code is told to wait for its connectors before the first turn.
    assert "MCP_CONNECTION_NONBLOCKING=0" in (tmp_path / "env").read_text()
    # A long page reaches the guard whole, not saved to a file.
    assert "MAX_MCP_OUTPUT_TOKENS=100000" in (tmp_path / "env").read_text()


def test_notion_never_reached_is_said_as_that(rf, conf, tmp_path, fake_claude, monkeypatch, capsys):
    tries = slow_notion(rf, monkeypatch, tmp_path, fake_claude, 99)
    d = call(tmp_path, filed())
    fake_claude([])
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION
    assert tries() == rf.TRIES
    assert "not changed: Notion couldn't be reached" in capsys.readouterr().out
    assert json.load(open(os.path.join(d, "result.json")))["call_type"] == "sales"


def test_a_page_that_was_read_and_refused_is_not_tried_again(rf, conf, tmp_path, fake_claude, monkeypatch):
    tries = slow_notion(rf, monkeypatch, tmp_path, fake_claude, 0)
    d = call(tmp_path, filed())
    fake_claude(move_steps(id_line(999999)))
    assert rf.run(conf, d, "investor") == rf.EXIT_NOTION
    assert tries() == 1


def test_a_page_notion_answered_about_but_could_not_open_is_not_tried_again(rf, conf, tmp_path, fake_claude, monkeypatch, capsys):
    tries = slow_notion(rf, monkeypatch, tmp_path, fake_claude, 0)
    d = call(tmp_path, filed())
    fake_claude([{"tool": "notion-fetch", "input": {"id": PAGE}, "response": [{"type": "text", "text": "Could not find page"}]}])
    assert rf.run(conf, d, "personal") == rf.EXIT_NOTION
    assert tries() == 1
    assert "the page couldn't be read in one of your call databases" in capsys.readouterr().out


def test_the_session_can_load_its_tools_and_only_those():
    import session_settings
    p = session_settings.refile_settings("/py", "/g/notion_guard.py")["permissions"]
    assert "ToolSearch" not in p["deny"]   # denied, Claude Code couldn't load a connector's tools
    assert all(t.startswith(N) for t in p["allow"]) and {"Bash", "Read", "Edit", "WebFetch"} <= set(p["deny"])


def test_the_session_runs_on_the_filing_model_in_one_empty_folder(rf, write_config, tmp_path, monkeypatch):
    import ai
    import cfg
    exe = tmp_path / "claude"
    exe.write_text(f"#!{sys.executable}\nimport json, os, sys\n"
                   "json.dump({'argv': sys.argv[1:], 'cwd': os.getcwd(), 'there': os.listdir('.')}, open(os.environ['FAKE_SEEN'], 'w'))\n")
    exe.chmod(exe.stat().st_mode | stat.S_IEXEC)
    monkeypatch.setattr(ai, "path", lambda c: str(exe))
    monkeypatch.setenv("FAKE_SEEN", str(tmp_path / "seen.json"))
    monkeypatch.setattr(rf, "RETRY_PAUSE", 0)
    work = os.path.join(cfg.SUPPORT, rf.WORK)
    os.makedirs(os.path.join(work, ".claude"))
    open(os.path.join(work, "CLAUDE.md"), "w").write("planted")
    for conf, model in (({}, ["--model", "sonnet"]), ({"filingModel": "haiku"}, ["--model", "haiku"]), ({"filingModel": "default"}, None)):
        c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV, **conf})
        sub = tmp_path / (model[1] if model else "own")
        sub.mkdir()
        d = call(sub, filed())
        assert rf.run(c, d, "investor") == rf.EXIT_NOTION   # the stand-in does nothing in Notion
        seen = json.load(open(tmp_path / "seen.json"))
        assert os.path.realpath(seen["cwd"]) == os.path.realpath(work) and seen["there"] == []
        if model:
            i = seen["argv"].index("--model")
            assert seen["argv"][i:i + 2] == model
        else:
            assert "--model" not in seen["argv"]
    assert os.path.isdir(work)


def test_where_names_the_guessed_types_place(rf, write_config, tmp_path, capsys):
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "sharing": {"sales": "shared", "investor": "private", "partner": "ask"}})
    words = {}
    for t in ("sales", "Investor", "partner", "nope", "personal"):
        words[t] = rf.guess_word(c, t)
    assert words == {"sales": "team", "Investor": "private", "partner": "", "nope": "", "personal": "this Mac"}
    d = call(tmp_path, files={"ask.json": json.dumps({"call_type": "sales", "unsure": True})})
    capsys.readouterr()
    assert rf.main(["where", d]) == 0
    assert capsys.readouterr().out == "team\n" and not os.path.exists(os.path.join(d, ".guess-place"))
    # Asked again after the settings changed: the word is today's, not the one from when it asked.
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV, "sharing": {"sales": "private"}})
    assert rf.main(["where", d]) == 0
    assert capsys.readouterr().out == "private\n"
    # Without a team database, a shared type is filed privately: the word says so.
    c2 = write_config({"ownerName": "Alex", "privateNotionURL": PRIV, "sharing": {"sales": "shared"}})
    assert rf.guess_word(c2, "sales") == "private"


def test_where_names_destinations_too(rf, write_config, tmp_path):
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                      "destinations": {"hook": {"type": "webhook", "url": "https://example.com/h"}},
                      "sharing": {"sales": ["hook"], "investor": ["private", "hook"]}})
    assert rf.guess_word(c, "sales") == "hook"
    assert rf.guess_word(c, "investor") == "private + hook"


# --- no place chosen yet ----------------------------------------------------------------------

LOCAL = {"filed": False, "local": True, "call_type": "sales", "title": "Maya (Northwind) — ideas", "one_line": "x"}


def marked(d):
    return os.path.exists(os.path.join(d, ".no-place"))


def test_a_call_kept_for_want_of_a_place_goes_there_once_one_is_chosen(rf, write_config, tmp_path):
    d = call(tmp_path, LOCAL, {"summary.md": "notes"})
    rf.mark_no_place(write_config({"ownerName": "Alex"}), d)
    assert marked(d)
    assert rf.place_chosen(write_config({"ownerName": "Alex"}), d) == 0 and marked(d)   # still none
    assert rf.place_chosen(write_config({"ownerName": "Alex", "notionCallsURL": TEAM}), d) == rf.EXIT_FILE_AGAIN
    left = os.listdir(d)
    assert not {".filed", ".no-place", "result.json"} & set(left) and {".recorded", "summary.md", "meta.json"} <= set(left)


def test_choosing_this_mac_settles_it(rf, write_config, tmp_path):
    import calltypes
    d = call(tmp_path, LOCAL)
    c = write_config({"ownerName": "Alex"})
    assert calltypes.summary(c)["nowhere"] is True
    rf.mark_no_place(c, d)
    assert run_py("calltypes.py", "set-default", "local")[0] == 0
    import cfg
    c = cfg.load()
    assert calltypes.summary(c)["nowhere"] is False
    assert rf.place_chosen(c, d) == 0 and not marked(d) and os.path.exists(os.path.join(d, ".filed"))
    # A call kept here on purpose is never sent out by a place chosen later.
    rf.mark_no_place(c, d)
    assert not marked(d)
    assert rf.place_chosen(write_config({"ownerName": "Alex", "notionCallsURL": TEAM}), d) == 0
    assert os.path.exists(os.path.join(d, ".filed"))


@pytest.mark.parametrize("t", ["personal", "Personal", "empty", ""])
def test_personal_and_empty_calls_are_never_marked(rf, write_config, tmp_path, t):
    d = call(tmp_path, {**LOCAL, "call_type": t})
    rf.mark_no_place(write_config({"ownerName": "Alex"}), d)
    assert not marked(d)


def test_a_call_whose_type_stays_here_is_left_alone(rf, write_config, tmp_path):
    d = call(tmp_path, LOCAL, {".no-place": ""})
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "sharing": {"sales": "local"}})
    assert rf.place_chosen(c, d) == 0 and not marked(d) and os.path.exists(os.path.join(d, ".filed"))


def test_a_busy_call_is_left_for_later(rf, write_config, tmp_path):
    d = call(tmp_path, LOCAL, {".no-place": ""})
    held = rf.lock(d)
    try:
        assert rf.place_chosen(write_config({"ownerName": "Alex", "notionCallsURL": TEAM}), d) == rf.EXIT_BUSY and marked(d)
    finally:
        rf.unlock(held)


def test_a_type_changed_to_personal_loses_the_mark(rf, write_config, tmp_path):
    d = call(tmp_path, {**LOCAL, "call_type": "personal"}, {".no-place": ""})
    c = write_config({"ownerName": "Alex", "notionCallsURL": TEAM, "sharingDefault": "shared"})
    assert rf.place_chosen(c, d) == 0 and not marked(d) and os.path.exists(os.path.join(d, ".filed"))
