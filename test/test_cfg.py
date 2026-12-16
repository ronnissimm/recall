import json
import os
import time

import pytest

from conftest import SUPPORT, run_py

DB = "https://www.notion.so/team/Calls-" + "1a" * 16 + "?v=" + "2b" * 16


@pytest.mark.parametrize("link,ok", [
    (DB, True),
    ("https://notion.so/" + "1a" * 16, True),
    ("https://attacker.example/" + "1a" * 16, False),
    ("https://www.notion.so/no-id-here", False),
    ("https://www.notion.so/" + "1a" * 16 + " extra", False),
])
def test_set_notion(tmp_path, link, ok):
    path = tmp_path / "config.json"
    path.write_text(json.dumps({"ownerName": "Alex", "notionCallsDatabase": "old"}))
    rc, out, err = run_py("cfg.py", "set-notion", link, env={"CALLREC_CONFIG": str(path)})
    data = json.loads(path.read_text())
    assert (rc == 0) == ok
    if ok:
        assert data["notionCallsURL"] == link.strip() and "notionCallsDatabase" not in data
        assert oct(os.stat(path).st_mode & 0o777) == "0o600"
    else:
        assert data == {"ownerName": "Alex", "notionCallsDatabase": "old"}


def test_set_notion_refuses_broken_file(tmp_path):
    path = tmp_path / "config.json"
    path.write_text("{half")
    rc, _, _ = run_py("cfg.py", "set-notion", DB, env={"CALLREC_CONFIG": str(path)})
    assert rc != 0 and path.read_text() == "{half"


def test_set_notion_refuses_invalid_result(tmp_path):
    path = tmp_path / "config.json"
    path.write_text(json.dumps({"privateNotionURL": DB}))   # would make private calls shared
    rc, _, err = run_py("cfg.py", "set-notion", DB, env={"CALLREC_CONFIG": str(path)})
    assert rc != 0 and "not saved" in err


# --- the Mac number, bound to the hardware ----------------------------------------------------

def num_path():
    return os.path.join(SUPPORT, "mac-number")


def test_mac_number_made_once_and_bound(monkeypatch):
    import cfg
    n = cfg.mac_number()
    assert 100000 <= n <= 999999 and cfg.mac_number() == n
    assert open(num_path() + ".machine").read() == os.environ["CALLREC_HW_UUID"].upper()


def test_mac_number_from_before_binding_is_kept():
    import cfg
    open(num_path(), "w").write("123456\n")
    assert cfg.mac_number() == 123456
    assert open(num_path()).read().strip() == "123456"
    assert os.path.exists(num_path() + ".machine")


def test_mac_number_copied_from_another_mac_is_replaced():
    import cfg
    open(num_path(), "w").write("123456")
    open(num_path() + ".machine", "w").write("FFFFFFFF-0000-4000-8000-000000000009")
    n = cfg.mac_number()
    assert n != 123456 and cfg.mac_number() == n
    assert open(num_path() + ".machine").read() == os.environ["CALLREC_HW_UUID"].upper()


def test_mac_number_kept_when_hardware_id_unreadable(monkeypatch):
    import cfg
    open(num_path(), "w").write("123456")
    open(num_path() + ".machine", "w").write("FFFFFFFF-0000-4000-8000-000000000009")
    monkeypatch.setenv("CALLREC_HW_UUID", "")
    assert cfg.mac_number() == 123456


def test_learn_peers(tmp_path, monkeypatch):
    import cfg
    monkeypatch.setenv("CALLREC_MAC_NUMBER", "222222")
    a, b = tmp_path / "a", tmp_path / "b"
    for d in (a, b):
        d.mkdir()
        (d / "result.json").write_text(json.dumps({"other_macs": ["#333333", 222222, "x", 99, 1000000]}))
    cfg.learn(str(a))
    # Named by one call only: not counted yet (one steered call can't slow every later one).
    assert set(cfg._peer_entries()) == {333333} and cfg.peers() == {}
    cfg.learn(str(a))                       # the same call again, another day: still one call
    cfg.learn(str(b))                       # another call, the same day: still one day
    assert cfg.peers() == {}
    real = time.time
    monkeypatch.setattr(cfg.time, "time", lambda: real() + 86400)
    cfg.learn(str(b))                       # another call on another day: it counts
    assert set(cfg.peers()) == {333333}
    assert cfg.defer_seconds() == 0         # a higher number: this Mac doesn't wait for it
    monkeypatch.setenv("CALLREC_MAC_NUMBER", "444444")
    assert cfg.defer_seconds() == 300


def test_no_wait_for_a_call_no_teammate_was_on(monkeypatch, tmp_path):
    import cfg
    monkeypatch.setenv("CALLREC_MAC_NUMBER", "444444")
    os.makedirs(os.path.dirname(cfg.PEERS), exist_ok=True)
    json.dump({"333333": time.time()}, open(cfg.PEERS, "w"))
    call = tmp_path / "call"
    call.mkdir()

    def meta(invitees):
        (call / "meta.json").write_text(json.dumps({"invitees": invitees}))

    monkeypatch.setattr(cfg, "load", lambda: {"teammates": ["Alex Kim", "alex@example.com"]})
    meta([{"name": "Stephen Ward", "email": "steve@example.org"}])
    assert cfg.defer_seconds(str(call)) == 0            # the invite names no teammate
    assert cfg.defer_seconds() == 300                   # no call given: as before
    meta([{"name": "Dana Levi", "email": "dana@example.org"}, {"name": "", "email": "ALEX@example.com"}])
    assert cfg.defer_seconds(str(call)) == 300          # a teammate by address, any case
    meta([{"name": "Alex Kim <alex@other.example>", "email": ""}])
    assert cfg.defer_seconds(str(call)) == 300          # by name
    meta([{"name": "", "email": ""}])
    assert cfg.defer_seconds(str(call)) == 300          # a guest it can't tell
    meta([])
    assert cfg.defer_seconds(str(call)) == 300          # no guest list (WhatsApp, no invite)
    (call / "meta.json").unlink()
    assert cfg.defer_seconds(str(call)) == 300
    meta([{"name": "Stephen Ward", "email": ""}])
    assert cfg.defer_seconds(str(call)) == 300          # an address teammate can't be ruled out without one
    meta([{"name": "dana@example.org", "email": "dana@example.org"}])
    assert cfg.defer_seconds(str(call)) == 300          # a name that is only an address isn't a name
    meta([{"name": "Lee Park", "email": "lee@example.com"}])
    assert cfg.defer_seconds(str(call)) == 300          # a teammate's own company domain
    meta([{"name": "Kim, Alex", "email": ""}])
    assert cfg.defer_seconds(str(call)) == 300          # any word order
    meta([{"name": "Steve", "email": "s@example.org"}] * 20)
    assert cfg.defer_seconds(str(call)) == 300          # a list the app may have cut short
    monkeypatch.setattr(cfg, "load", lambda: {"teammates": ["Alex Kím"]})
    meta([{"name": "alex kim", "email": "z@example.org"}])
    assert cfg.defer_seconds(str(call)) == 300          # accents and case
    meta([{"name": "", "email": "someone@example.org"}])
    assert cfg.defer_seconds(str(call)) == 300          # known by name only, a guest with no name
    meta([{"name": "Stephen Ward", "email": "steve@example.org"}])
    assert cfg.defer_seconds(str(call)) == 0
    monkeypatch.setattr(cfg, "load", lambda: {"teammates": ["alex@example.com"]})
    meta([{"name": "Stephen Ward", "email": ""}])
    assert cfg.defer_seconds(str(call)) == 300          # known by address only, a guest with none
    meta([{"name": "Stephen Ward", "email": "steve@example.org"}])
    monkeypatch.setattr(cfg, "load", lambda: {})
    assert cfg.defer_seconds(str(call)) == 300          # no teammates setting: any call may be shared


def test_older_peers_file_still_counts(monkeypatch):
    import cfg
    monkeypatch.setenv("CALLREC_MAC_NUMBER", "444444")
    os.makedirs(os.path.dirname(cfg.PEERS), exist_ok=True)
    json.dump({"333333": time.time(), "111111": time.time() - 61 * 86400}, open(cfg.PEERS, "w"))
    assert set(cfg.peers()) == {333333} and cfg.defer_seconds() == 300


@pytest.mark.parametrize("text,ok", [
    ("ctrl+E", True), ("⌃S", True), ("⌃⌥R", True), ("ctrl+opt+R", True), ("cmd+shift+1", True),
    ("Control + Option + e", True), ("F5", True), ("shift+F12", True),
    ("E", False), ("shift+E", False), ("ctrl+", False), ("hyper+E", False), ("ctrl+F21", False), ("ctrl+Enter", False),
])
def test_shortcut_rule_matches_the_app(text, ok):
    import cfg
    assert cfg.shortcut_ok(text) is ok


def test_check_names_bad_shortcuts():
    import cfg
    assert cfg.check({"shortcuts": {"explain": "ctrl+E", "summarize": "", "menu": "off"}}) == []
    problems = cfg.check({"shortcuts": {"explain": "E", "sumarize": "ctrl+S"}})
    assert any(p.startswith("shortcuts.explain:") for p in problems)
    assert any(p.startswith("shortcuts.sumarize: no such shortcut") for p in problems)
    assert cfg.check({"shortcuts": "ctrl+E"})


@pytest.mark.parametrize("text,refused", [
    ("cmd+V", True), ("⌘C", True), ("cmd+Q", True), ("cmd+1", True), ("cmd+shift+Z", True), ("cmd+shift+4", True),
    ("cmd+shift+1", False), ("cmd+opt+V", False), ("ctrl+cmd+C", False), ("ctrl+V", False), ("cmd+F5", False),
])
def test_check_refuses_the_macs_own_shortcuts(text, refused):
    """Round 8: cmd+V and the like would take copy, paste or quit from every app."""
    import cfg
    problems = cfg.check({"shortcuts": {"explain": text}})
    assert any("the Mac's own shortcuts" in p for p in problems) is refused


@pytest.mark.parametrize("link", ["https://[x/basic.ics", "webcal://[::1", "https://a]b/x", "https://\u2100.example/x"])
def test_check_names_a_malformed_calendar_link(link):
    """Round 8 L3: a link the URL parser can't read is a problem line, not a crash."""
    import cfg
    problems = cfg.check({"calendarLinks": [link]})
    assert problems == ["calendarLinks item 1 is not an https:// or webcal:// calendar address (the secret iCal or ICS link)"]


def test_check_names_two_shortcuts_on_one_key():
    import cfg
    problems = cfg.check({"shortcuts": {"explain": "ctrl+E", "summarize": "⌃e"}})
    assert any("same key" in p for p in problems)
    assert cfg.check({"readyPopupSeconds": 1.5})
    assert cfg.check({"readyPopupSeconds": 60}) == []
    assert cfg.check({"joinPopup": False, "joinPopupMinutesBefore": 2, "joinPopupSeconds": 180}) == []
    assert cfg.check({"joinPopup": "yes"})
    assert cfg.check({"joinPopupSeconds": -1})
    assert cfg.check({"joinPopupMinutesBefore": 0.5})
    assert cfg.check({"calendarLinks": ["https://calendar.google.com/calendar/ical/x/private-abc/basic.ics",
                                         "webcal://outlook.office365.com/owa/calendar/a/b/reachcalendar.ics"]}) == []
    assert cfg.check({"calendarLinks": "https://example.com/a.ics"})
    secret = "http://calendar.example.com/private-s3cret/basic.ics"
    problems = cfg.check({"calendarLinks": [secret]})
    assert problems and not any("s3cret" in p for p in problems)   # never echoes the secret
    assert cfg.check({"calendarLinks": ["https://user@example.com/a.ics"]})


def test_check_call_window_titles():
    import cfg
    assert not any("callWindowTitles" in p for p in cfg.check({"callWindowTitles": {"us.zoom": ["Zoom Meeting"]}}))
    for bad in ({"us.zoom": "Zoom Meeting"}, {"us.zoom": [""]}, ["Zoom Meeting"], {"us.zoom": [3]}):
        assert any("callWindowTitles" in p for p in cfg.check({"callWindowTitles": bad}))


def test_extra_tools_never_reach_the_web():
    import build_prompt
    web = ["mcp__fetch__fetch", "mcp__brave-search__brave_web_search", "mcp__tavily__search", "mcp__exa__web_search_exa",
           "mcp__firecrawl__firecrawl_search", "mcp__crm__fetch_url"]
    ok = ["mcp__crm__search_contacts", "mcp__people__get_person"]
    assert build_prompt.extra_tools({"extraTools": web + ok}) == ok


def test_check_reports_wrong_types_without_crashing():
    """A list or object where text belongs is a problem to report, never a crash."""
    import cfg
    bad = {"ownerName": "Alex", "followUpOpenIn": ["gmail"], "feedbackCallTypes": [["a"], "sales"], "followUpCallTypes": [{"a": 1}],
           "extraTools": [["mcp__crm__search_people"], 5], "briefTools": [{"a": 1}, ["b"]], "sharing": {"sales": [["shared"]], "investor": {"a": 1}},
           "sharingDefault": {"a": 1}, "notionDatabases": {"board": ["x"]}, "destinations": {"vault": {"type": ["folder"]}},
           "followUpAccount": ["a@b.co"], "teammates": [["x"]], "shortcuts": {"explain": ["ctrl+E"]}, "calendarLinks": [["x"]],
           "briefCommand": [["x"]], "callTypes": {"sales": ["x"]}}
    probs = "\n".join(cfg.check(bad))
    for k in ("followUpOpenIn must be one of", "feedbackCallTypes must be a list of call type names", "followUpCallTypes must be a list",
              "extraTools: ['mcp__crm__search_people'] is not allowed", "extraTools: 5 is not allowed", "briefTools: {'a': 1} is not allowed",
              "sharing.sales:", "sharing.investor:", "sharingDefault:", "notionDatabases.board", "destinations.vault.type"):
        assert k in probs, k
    for v in ({"a": 1}, [1], 5, True):
        for k in ("followUpOpenIn", "feedbackCallTypes", "followUpCallTypes", "extraTools", "briefTools", "sharingDefault", "sharing"):
            assert any(k in p for p in cfg.check({k: v})), (k, v)


def test_check_names_the_place_a_typo_meant():
    import cfg
    probs = cfg.check({"notionCallsURL": DB.split("?")[0], "sharing": {"sales": "Private", "investor": "privat"}, "sharingDefault": "SHARED"})
    assert "sharing.sales: 'Private' must be written 'private'" in probs
    assert "sharingDefault: 'SHARED' must be written 'shared'" in probs
    assert any(p.startswith("sharing.investor: 'privat' is not one of") and "kept private" in p for p in probs)


# --- found on a live run -----------------------------------------------------------------------

def test_hebrew_stays_readable_in_the_settings_file(tmp_path, monkeypatch):
    """set-notion rewrote the whole file with \\u escapes: "אנחנו" became "\\u05d0\\u05e0…"."""
    path = tmp_path / "config.json"
    about = "אנחנו מוכרים תוכנה למרפאות"
    path.write_text(json.dumps({"ownerName": "Alex", "aboutUs": about}, ensure_ascii=False))
    rc, _, _ = run_py("cfg.py", "set-notion", DB, env={"CALLREC_CONFIG": str(path)})
    assert rc == 0 and about in path.read_text(encoding="utf-8") and "\\u05" not in path.read_text()
    # The other writers of the settings file: the Call types card, the follow-up picker.
    rc, out, _ = run_py("calltypes.py", "describe", "sales", "שיחת מכירה עם לקוח", env={"CALLREC_CONFIG": str(path)})
    assert rc == 0 and "שיחת מכירה עם לקוח" in path.read_text(encoding="utf-8") and "\\u05" not in path.read_text()
    rc, out, _ = run_py("followup.py", "set", "copy", env={"CALLREC_CONFIG": str(path)})
    if rc == 0:
        assert about in path.read_text(encoding="utf-8") and "\\u05" not in path.read_text()
    assert json.loads(path.read_text())["aboutUs"] == about


def test_extra_meeting_titles():
    import cfg
    assert cfg.check({"extraMeetingTitles": {"Daily standup": "Standup", "Riverside": "Riverside"}}) == []
    assert cfg.check({"extraMeetingTitles": {}}) == []
    for bad in ("Riverside", ["Riverside"], {"ok": 3}, {"  ": "x"}):
        assert any("extraMeetingTitles" in p for p in cfg.check({"extraMeetingTitles": bad}))


def test_call_apps_null_takes_one_out():
    import cfg
    assert cfg.check({"callApps": {"com.hnc.Discord": None, "us.zoom": "Zoom"}}) == []
    assert any("askApps" in p for p in cfg.check({"askApps": {"x": None}}))



def test_record_asked_calls_from_start_is_a_switch():
    # The app ignores a key of the wrong kind (the default, off, stays): the check says so.
    import cfg
    assert cfg.check({"recordAskedCallsFromStart": True}) == []
    assert "recordAskedCallsFromStart must be true or false" in cfg.check({"recordAskedCallsFromStart": "false"})

def test_filing_model():
    import cfg
    assert cfg.filing_model({}) == "sonnet"
    assert cfg.filing_model({"filingModel": " haiku "}) == "haiku"
    assert cfg.filing_model({"filingModel": "default"}) == cfg.filing_model({"filingModel": ""}) == ""
    assert cfg.filing_model({"filingModel": 3}) == "sonnet"
    assert "filingModel must be text" in cfg.check({"filingModel": 3})
    assert not cfg.check({"filingModel": "claude-sonnet-5-5"}) and not cfg.check({"filingModel": "sonnet[1m]"})
    assert any("filingModel must be a Claude model" in p for p in cfg.check({"filingModel": "gpt-5.5"}))
    # Bedrock and Vertex ids, and an inference profile, name a Claude model too.
    for m in ("us.anthropic.claude-sonnet-5-5-v1:0", "claude-sonnet-5-5@20260101",
              "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-sonnet-5-5-v1:0"):
        assert not cfg.check({"filingModel": m}), m
    assert not cfg.check({"aiProvider": "openai", "codexPath": "/x/codex", "filingModel": "gpt-5.5"})
    assert "openaiFilingModel must be text" in cfg.check({"openaiFilingModel": ["x"]})


def test_check_knows_every_wait_the_app_reads():
    """The waits before a call counts as over, and before a question closes: text or a negative
    number is said here, not silently ignored (or used) by the app."""
    import cfg
    bad = cfg.check({"unknownStopGraceSeconds": "soon", "askStopGraceSeconds": -5, "askTimeoutSeconds": True, "stopGraceSeconds": "soon"})
    for k in ("stopGraceSeconds", "unknownStopGraceSeconds", "askStopGraceSeconds", "askTimeoutSeconds"):
        assert f"{k} must be a number ≥ 0" in bad
    assert cfg.check({"unknownStopGraceSeconds": 45, "askStopGraceSeconds": 10.5, "askTimeoutSeconds": 0}) == []


def test_local_task_models_checked():
    import cfg
    ok = {"aiProvider": "openai", "localModel": "base", "localServer": "lmstudio"}
    assert not cfg.check({**ok, "localTaskModels": {"analysis": "big:14b"}})
    assert any("localTaskModels must be" in p for p in cfg.check({**ok, "localTaskModels": {"other": "x"}}))
    assert any("localTaskModels must be" in p for p in cfg.check({**ok, "localTaskModels": {"analysis": "--help"}}))
    assert any("needs a default localModel" in p for p in cfg.check({"localTaskModels": {"analysis": "x"}}))
    assert not cfg.check({**ok, "localCloudTasks": ["analysis", "explain"]})
    assert any("localCloudTasks must be" in p for p in cfg.check({**ok, "localCloudTasks": ["other"]}))
    assert any("localCloudTasks must be" in p for p in cfg.check({**ok, "localCloudTasks": "analysis"}))


def test_personal_check_settings():
    import cfg
    assert not cfg.check({"personalCheck": "omit", "personalTopics": "health"})
    assert not cfg.check({"personalCheck": False})
    assert any("personalCheck must be" in p for p in cfg.check({"personalCheck": "loud"}))
    assert any("personalTopics must be" in p for p in cfg.check({"personalTopics": 3}))
