"""The Settings page's "Call types" card: what `calltypes.py show` says about each type (the place it
really goes to, as routing() decides), and what each change writes into the settings file."""
import json
import subprocess
import sys

import pytest

from conftest import PIPELINE

TEAM = "https://www.notion.so/0123456789abcdef0123456789abcdef"
PRIV = "https://www.notion.so/fedcba9876543210fedcba9876543210"
BOARD = "https://www.notion.so/00112233445566778899aabbccddeeff"


@pytest.fixture
def ct(monkeypatch):
    import calltypes
    monkeypatch.setattr(calltypes.cfg.time, "sleep", lambda s: None)
    return calltypes


@pytest.fixture
def conf(tmp_path):
    p = tmp_path / "config.json"

    def write(c):
        p.write_text(json.dumps(c))
        return str(p)
    write.path = str(p)
    write.read = lambda: json.loads(p.read_text())
    return write


def rows(shown):
    return {r["name"]: r for r in shown["types"]}


def test_show_without_any_database_says_where_calls_really_go(ct):
    s = ct.show({})
    r = rows(s)
    assert list(r) == ["sales", "investor", "partner", "internal", "other_business"]
    # The built-in rules (sales and internal shared, investor private, the rest ask), none set up.
    assert r["sales"]["choice"] == "shared" and r["sales"]["choiceLabel"] == "Team database (not set up)"
    assert {t: x["effective"]["place"] for t, x in r.items()} == dict.fromkeys(r, "local")
    assert "Only this Mac" in r["sales"]["note"] and "team database" in r["sales"]["note"]
    assert "private database" in r["investor"]["note"]
    assert r["partner"]["choice"] == "private" and r["partner"]["note"]
    assert [o["value"] for o in s["options"]] == ["ask", "local"]
    assert s["other"]["choice"] == "private" and s["defaultLabel"] == "Default (Only this Mac)"
    assert [t for t, x in r.items() if x["coaching"]] == ["sales"]


def test_show_with_databases(ct):
    c = {"notionCallsURL": TEAM, "privateNotionURL": PRIV, "notionDatabases": {"board": BOARD},
         "destinations": {"vault": {"type": "folder", "path": "/tmp/vault"}},
         "callTypes": {"sales": "a sale", "board_meeting": "the board", "hiring": "an interview", "other": "the rest"},
         "sharing": {"sales": "shared", "board_meeting": "board", "other": ["private", "vault"]},
         "sharingDefault": "ask", "feedbackCallTypes": ["sales", "hiring"]}
    s = ct.show(c)
    r = rows(s)
    assert [o["value"] for o in s["options"]] == ["shared", "private", "ask", "local", "board", "vault"]
    assert s["options"][0]["label"] == "Team database" and s["options"][-1]["label"] == "vault (folder)"
    assert r["sales"]["choice"] == "shared" and r["sales"]["note"] == "" and r["sales"]["effective"]["label"] == "Team database"
    assert r["board_meeting"]["choice"] == "board" and r["board_meeting"]["effective"]["place"] == "board"
    assert r["hiring"]["choice"] == "default" and r["hiring"]["rule"] is None
    assert r["hiring"]["choiceLabel"] == s["defaultLabel"] == "Default (Ask after the call)"
    assert r["other"]["several"] and r["other"]["choiceLabel"] == "Several: Private database + vault"
    assert r["other"]["effective"] == {"place": "private", "destinations": ["vault"], "label": "Private database + vault"}
    assert "setup conversation" in r["other"]["note"]
    assert [t for t, x in r.items() if x["coaching"]] == ["sales", "hiring"]


def test_show_falls_back_to_the_more_private_place(ct):
    r = rows(ct.show({"privateNotionURL": PRIV}))
    assert r["sales"]["effective"]["place"] == "private" and "Private database" in r["sales"]["note"]
    assert r["investor"]["note"] == "" and r["partner"]["effective"]["place"] == "private"
    r = rows(ct.show({"notionCallsURL": TEAM}))
    assert r["sales"]["note"] == "" and r["investor"]["effective"]["place"] == "local"
    assert r["partner"]["effective"]["place"] == "local" and "private database" in r["partner"]["note"]


def test_show_agrees_with_routing(ct):
    import build_prompt
    for c in ({}, {"notionCallsURL": TEAM}, {"privateNotionURL": PRIV}, {"notionCallsURL": TEAM, "privateNotionURL": PRIV},
              {"notionCallsURL": TEAM, "sharing": {"sales": "privat"}, "sharingDefault": "Shared"}):
        route = build_prompt.routing(c, None, hold=False)
        got = ct.show(c)
        assert {x["name"]: x["effective"]["place"] for x in got["types"] + [got["personal"]]} == route["place"]
        assert got["other"]["effective"]["place"] == route["place_default"]


def test_show_names_a_place_that_is_not_known(ct):
    s = ct.show({"notionCallsURL": TEAM, "sharing": {"sales": "privat", "internal": "Shared"}})
    r = rows(s)
    assert r["sales"]["choice"] == "privat" and "not a place" in r["sales"]["note"]
    assert r["internal"]["choice"] == "shared" and r["internal"]["note"] == ""


def test_set_place_writes_the_built_in_rules_with_it(ct, conf):
    path = conf({"notionCallsURL": TEAM, "aboutUs": "We sell things."})
    assert ct.cfg.edit(ct.set_place("partner", "local"), path) == "saved"
    c = conf.read()
    # The other types keep the place they had by default, now written down.
    assert c["sharing"] == {"sales": "shared", "investor": "private", "partner": "local", "internal": "shared", "other_business": "private"}
    assert c["aboutUs"] == "We sell things." and "callTypes" not in c and "sharingDefault" not in c


def test_set_place_default_removes_the_rule(ct, conf):
    path = conf({"notionCallsURL": TEAM, "sharing": {"sales": "shared", "internal": "local"}})
    assert ct.cfg.edit(ct.set_place("sales", "default"), path) == "saved"
    assert conf.read()["sharing"] == {"internal": "local"}
    assert rows(ct.show(conf.read()))["sales"]["choice"] == "default"
    before = open(path).read()
    assert ct.cfg.edit(ct.set_place("sales", "default"), path) == "saved" and open(path).read() == before


def test_set_place_refuses_what_is_not_a_place_or_a_type(ct, conf):
    path = conf({"notionCallsURL": TEAM})
    before = open(path).read()
    assert ct.cfg.edit(ct.set_place("sales", "nowhere"), path).startswith("not saved: sharing.sales")
    assert ct.cfg.edit(ct.set_place("hiring", "local"), path).startswith("not saved: there is no call type")
    assert ct.cfg.edit(ct.set_place("personal", "ask"), path).startswith("not saved: personal calls can't ask")
    assert open(path).read() == before


def test_personal_row_and_its_place(ct, conf):
    path = conf({"notionCallsURL": TEAM, "privateNotionURL": PRIV, "sharingDefault": "shared"})
    s = ct.show(conf.read())
    assert s["personal"]["choice"] == "local" and s["personal"]["effective"]["place"] == "local"
    assert "ask" not in [o["value"] for o in s["personalOptions"]] and "private" in [o["value"] for o in s["personalOptions"]]
    assert "personal" not in rows(s)
    assert "personal" not in ct.summary(conf.read())["line"]
    assert ct.cfg.edit(ct.set_place("personal", "shared"), path) == "saved"
    assert conf.read()["personalCalls"] == "shared" and "personal" not in conf.read().get("sharing", {})
    s = ct.show(conf.read())
    assert s["personal"]["choice"] == "shared" and s["personal"]["effective"]["place"] == "shared"
    assert ct.summary(conf.read())["line"].endswith("; personal calls to your team database.")
    # This Mac only is the built-in rule: the entry goes.
    assert ct.cfg.edit(ct.set_place("personal", "local"), path) == "saved"
    assert "personalCalls" not in conf.read()
    # Personal stays out of what only real types have.
    assert ct.cfg.edit(ct.describe("personal", "x"), path).startswith("not saved")
    assert ct.cfg.edit(ct.remove("personal"), path).startswith("not saved")


def test_set_place_takes_named_databases_and_destinations(ct, conf):
    path = conf({"notionDatabases": {"board": BOARD}, "destinations": {"vault": {"type": "folder", "path": "/tmp/vault"}}})
    assert ct.cfg.edit(ct.set_place("investor", "board"), path) == "saved"
    assert ct.cfg.edit(ct.set_place("internal", "vault"), path) == "saved"
    r = rows(ct.show(conf.read()))
    assert r["investor"]["effective"]["label"] == "board" and r["investor"]["note"] == ""
    assert r["internal"]["effective"] == {"place": "local", "destinations": ["vault"], "label": "vault"}


def test_set_default(ct, conf):
    path = conf({"notionCallsURL": TEAM, "privateNotionURL": PRIV})
    assert ct.cfg.edit(ct.set_default("private"), path) == "saved"
    assert conf.read()["sharingDefault"] == "private"
    assert ct.show(conf.read())["defaultLabel"] == "Default (Private database)"
    assert ct.cfg.edit(ct.set_default("everyone"), path).startswith("not saved: sharingDefault")
    assert ct.cfg.edit(ct.set_default("default"), path).startswith("not saved")
    assert conf.read()["sharingDefault"] == "private"


def test_set_coaching(ct, conf):
    path = conf({})
    assert ct.cfg.edit(ct.set_coaching("investor", True), path) == "saved"
    assert conf.read()["feedbackCallTypes"] == ["sales", "investor"]   # sales was on by default
    assert ct.cfg.edit(ct.set_coaching("sales", False), path) == "saved"
    assert ct.cfg.edit(ct.set_coaching("investor", False), path) == "saved"
    assert conf.read()["feedbackCallTypes"] == []
    assert not any(x["coaching"] for x in ct.show(conf.read())["types"])
    assert ct.cfg.edit(ct.set_coaching("nope", True), path).startswith("not saved")


def test_set_coaching_already_so_changes_nothing(ct, conf):
    path = conf({})
    assert ct.cfg.edit(ct.set_coaching("sales", True), path) == "saved"
    assert conf.read() == {}


def test_describe(ct, conf):
    path = conf({"aboutUs": "x"})
    assert ct.cfg.edit(ct.describe("sales", "  a call with\n a customer  "), path) == "saved"
    c = conf.read()
    assert c["callTypes"]["sales"] == "a call with a customer"
    assert set(c["callTypes"]) == {"sales", "investor", "partner", "internal", "other_business"}
    assert ct.cfg.edit(ct.describe("sales", "   "), path).startswith("not saved")
    assert ct.cfg.edit(ct.describe("sales", "x" * 201), path).startswith("not saved")
    assert ct.cfg.edit(ct.describe("sales", "a {{CALL}} b"), path).startswith("not saved")
    assert ct.cfg.edit(ct.describe("hiring", "an interview"), path).startswith("not saved: there is no call type")
    assert conf.read()["callTypes"]["sales"] == "a call with a customer"


def test_add(ct, conf):
    path = conf({"callTypes": {"sales": "a sale", "personal": "family"}, "sharing": {"sales": "shared"}})
    assert ct.cfg.edit(ct.add(" Board Meeting ", "a meeting of the board"), path) == "saved"
    c = conf.read()
    assert c["callTypes"] == {"sales": "a sale", "personal": "family", "board_meeting": "a meeting of the board"}
    assert c["sharing"] == {"sales": "shared"}   # the new type goes where the default says
    assert rows(ct.show(c))["board_meeting"]["choice"] == "default"


@pytest.mark.parametrize("name", ["personal", "Empty", "sales", "Other Business", "1on1", "x", "naïve", "a" * 31, "bad!name", ""])
def test_add_refuses_a_bad_name(ct, conf, name):
    path = conf({})
    assert ct.cfg.edit(ct.add(name, "some kind of call"), path).startswith("not saved")
    assert conf.read() == {}


def test_add_needs_a_description(ct, conf):
    path = conf({})
    assert ct.cfg.edit(ct.add("hiring", " "), path).startswith("not saved")


def test_add_to_only_a_personal_entry_keeps_the_defaults(ct, conf):
    path = conf({"callTypes": {"personal": "family"}})
    assert ct.cfg.edit(ct.add("hiring", "an interview"), path) == "saved"
    assert set(conf.read()["callTypes"]) == {"sales", "investor", "partner", "internal", "other_business", "personal", "hiring"}


def test_normalise(ct):
    assert ct.normalise("  Board  Meeting ") == "board_meeting"
    assert ct.normalise("follow-up__call_") == "follow_up_call"


def test_remove_cleans_up_everything_that_names_the_type(ct, conf):
    import cfg
    path = conf({"notionCallsURL": TEAM, "callTypes": {"sales": "a sale", "hiring": "an interview", "other": "the rest"},
                 "sharing": {"sales": "shared", "hiring": "local"}, "feedbackCallTypes": ["sales", "hiring"],
                 "followUpCallTypes": ["hiring", "sales"], "sharingDefault": "ask"})
    assert ct.cfg.edit(ct.remove("hiring"), path) == "saved"
    c = conf.read()
    assert c["callTypes"] == {"sales": "a sale", "other": "the rest"}
    assert c["sharing"] == {"sales": "shared"} and c["feedbackCallTypes"] == ["sales"] and c["followUpCallTypes"] == ["sales"]
    assert cfg.check(c) == []
    assert ct.cfg.edit(ct.remove("hiring"), path).startswith("not saved: there is no call type")
    assert ct.cfg.edit(ct.remove("personal"), path).startswith("not saved")


def test_remove_from_the_defaults(ct, conf):
    path = conf({})
    assert ct.cfg.edit(ct.remove("investor"), path) == "saved"
    c = conf.read()
    assert set(c["callTypes"]) == {"sales", "partner", "internal", "other_business"} and "sharing" not in c
    assert "investor" not in rows(ct.show(c))


def test_remove_keeps_the_last_type(ct, conf):
    path = conf({"callTypes": {"sales": "a sale", "personal": "family"}})
    assert ct.cfg.edit(ct.remove("sales"), path) == "not saved: keep at least one call type"
    assert conf.read()["callTypes"] == {"sales": "a sale", "personal": "family"}


def test_an_old_problem_does_not_block_a_change_but_a_new_one_does(ct, conf):
    path = conf({"notionCallsURL": TEAM, "webLookup": "yes"})   # already wrong, and not ours
    assert ct.cfg.edit(ct.set_place("sales", "local"), path) == "saved"
    assert conf.read()["sharing"]["sales"] == "local" and conf.read()["webLookup"] == "yes"
    assert ct.cfg.edit(ct.set_place("sales", "nowhere"), path).startswith("not saved")
    assert conf.read()["sharing"]["sales"] == "local"


def test_a_file_that_is_not_json_is_left_alone(ct, conf, tmp_path):
    p = tmp_path / "config.json"
    p.write_text('{"aboutUs": "half')
    assert ct.cfg.edit(ct.add("hiring", "an interview"), str(p)).startswith("not saved: the settings file doesn't read as JSON")
    assert p.read_text() == '{"aboutUs": "half'
    p.write_text("[]")
    assert ct.cfg.edit(ct.add("hiring", "an interview"), str(p)).startswith("not saved")
    sharing = conf({"sharing": ["shared"]})
    assert ct.cfg.edit(ct.set_place("sales", "local"), sharing).startswith("not saved: sharing in the settings file")


def test_no_file_yet(ct, tmp_path):
    p = tmp_path / "new.json"
    assert ct.cfg.edit(ct.add("hiring", "an interview"), str(p)) == "saved"
    assert json.loads(p.read_text())["callTypes"]["hiring"] == "an interview"
    assert oct(p.stat().st_mode & 0o777) == "0o600"


def test_retries_when_the_file_changes_meanwhile(ct, conf, monkeypatch):
    path = conf({"aboutUs": "before"})
    real, edits = ct.cfg.check, []

    def check(d):   # another edit lands while this one is working, once
        if not edits:
            edits.append(1)
            conf({"aboutUs": "changed meanwhile"})
        return real(d)
    monkeypatch.setattr(ct.cfg, "check", check)
    assert ct.cfg.edit(ct.add("hiring", "an interview"), path) == "saved"
    c = conf.read()
    assert c["aboutUs"] == "changed meanwhile" and c["callTypes"]["hiring"] == "an interview"


def test_gives_up_when_the_file_never_stops_changing(ct, conf, monkeypatch):
    path = conf({"n": 0})
    real, n = ct.cfg.check, [0]

    def check(d):
        n[0] += 1
        conf({"n": n[0]})
        return real(d)
    monkeypatch.setattr(ct.cfg, "check", check)
    assert ct.cfg.edit(ct.add("hiring", "an interview"), path).startswith("not saved: the settings file is being changed")
    assert "callTypes" not in conf.read()


def test_no_temp_file_is_left(ct, conf, tmp_path):
    path = conf({})
    ct.cfg.edit(ct.add("hiring", "an interview"), path)
    ct.cfg.edit(ct.set_place("hiring", "nowhere"), path)
    assert sorted(p.name for p in tmp_path.iterdir()) == ["config.json", "config.lock"]   # the lock the app shares
    assert oct((tmp_path / "config.lock").stat().st_mode & 0o777) == "0o600"


def run(conf_path, *args):
    return subprocess.run([sys.executable, f"{PIPELINE}/calltypes.py", *args], capture_output=True, text=True,
                          env={"CALLREC_CONFIG": conf_path, "PATH": "/usr/bin:/bin", "HOME": "/nonexistent"})


def test_command_line(conf):
    path = conf({"notionCallsURL": TEAM, "privateNotionURL": PRIV})
    for args in (["add", "Hiring", "an interview with a candidate"], ["set-place", "hiring", "private"],
                 ["set-coaching", "hiring", "on"], ["describe", "hiring", "an interview"], ["set-default", "local"]):
        p = run(path, *args)
        assert (p.returncode, p.stdout.strip()) == (0, "saved"), p.stderr
    p = run(path, "show")
    assert p.returncode == 0
    s = json.loads(p.stdout)
    h = rows(s)["hiring"]
    assert (h["description"], h["coaching"], h["choice"], h["effective"]["label"]) == ("an interview", True, "private", "Private database")
    assert s["other"]["choice"] == "local" and s["defaultLabel"] == "Default (Only this Mac)"
    assert set(s) == {"types", "other", "personal", "options", "personalOptions", "defaultLabel"}
    assert set(h) == {"name", "description", "coaching", "rule", "effective", "choice", "choiceLabel", "several", "note", "asks"}
    p = run(path, "set-place", "hiring", "nowhere")
    assert p.returncode == 1 and p.stdout.startswith("not saved: ")
    assert run(path, "remove", "hiring").stdout.strip() == "saved"
    assert "hiring" not in conf.read()["callTypes"] and "hiring" not in conf.read()["sharing"]
    assert run(path, "set-coaching", "sales", "maybe").returncode != 0
    assert run(path).returncode != 0


# --- summary: the app's one line on where calls go ---

VAULT = {"notes": {"type": "folder", "path": "/tmp/notes"}}
BUILT_IN = ("sales", "investor", "partner", "internal", "other_business")


def test_summary_with_the_built_in_rules(ct):
    s = ct.summary({"notionCallsURL": TEAM, "privateNotionURL": PRIV})
    assert s["line"] == "Filed to your private database; sales and internal calls to your team database."
    assert s == {**s, "nowhere": False, "notion": True, "held": False, "unused": []}


def test_summary_nothing_set_up(ct):
    s = ct.summary({})
    assert s["nowhere"] is True and s["notion"] is False and s["held"] is True
    assert s["line"] == "Not set up yet: calls wait on this Mac until you choose where they go."


def test_summary_all_local_on_purpose_is_not_nowhere(ct):
    s = ct.summary({"sharingDefault": "local"})
    assert s["line"] == "Kept on this Mac only." and s["nowhere"] is False and s["notion"] is False
    s = ct.summary({"sharing": dict.fromkeys(BUILT_IN, "local")})
    assert s["line"] == "Kept on this Mac only." and s["nowhere"] is False
    # One type marked local, the rest left on rules that have nowhere to go: not asked for.
    s = ct.summary({"sharing": {"sales": "local"}})
    assert s["line"] == "Kept on this Mac only." and s["nowhere"] is True and s["held"] is False


def test_summary_folder_only(ct):
    s = ct.summary({"destinations": VAULT, "sharing": dict.fromkeys(BUILT_IN, "notes"), "sharingDefault": "notes"})
    assert s == {"line": "Sent to your folder 'notes'.", "nowhere": False, "notion": False, "held": False, "unused": []}


def test_summary_destination_only_the_default_names(ct):
    """The live finding: sharingDefault is the folder, every built-in type has its own rule, so
    nothing is delivered. The line and `nowhere` say so."""
    s = ct.summary({"destinations": VAULT, "sharingDefault": "notes"})
    assert s["nowhere"] is True and s["notion"] is False and s["unused"] == ["notes"]
    assert s["line"] == "Kept on this Mac only: no call type is sent to your folder 'notes' yet."


def test_summary_mixed_places(ct):
    c = {"notionCallsURL": TEAM, "notionDatabases": {"board": BOARD},
         "destinations": {**VAULT, "crm": {"type": "webhook", "url": "https://hooks.example.com/x"}},
         "callTypes": {"sales": "a", "board_meeting": "b", "hiring": "c", "internal": "d"},
         "sharing": {"sales": ["shared", "crm"], "board_meeting": "board", "hiring": "local", "internal": "notes"}}
    s = ct.summary(c)
    assert s["line"] == ("Filed to your team database and your webhook 'crm'; board meeting calls to your 'board' database; "
                         "hiring calls stay on this Mac; internal calls to your folder 'notes'.")
    assert s["notion"] is True and s["nowhere"] is False and s["unused"] == []


def test_summary_cli_and_the_check_say_where_calls_go(conf):
    path = conf({"destinations": VAULT, "sharingDefault": "notes"})
    p = subprocess.run([sys.executable, f"{PIPELINE}/calltypes.py", "summary"], capture_output=True, text=True,
                       env={"CALLREC_CONFIG": path, "PATH": "/usr/bin:/bin"})
    assert p.returncode == 0 and json.loads(p.stdout)["nowhere"] is True
    p = subprocess.run([sys.executable, f"{PIPELINE}/cfg.py", "check", path], capture_output=True, text=True)
    lines = p.stdout.splitlines()
    assert p.returncode == 0 and lines[0] == "settings OK"
    assert lines[1] == "Where calls go: Kept on this Mac only: no call type is sent to your folder 'notes' yet."
    assert lines[2].startswith("warning: no call type is sent to notes.")
    conf({"notionCallsURL": TEAM, "sharing": dict.fromkeys(BUILT_IN, "shared")})
    p = subprocess.run([sys.executable, f"{PIPELINE}/cfg.py", "check", path], capture_output=True, text=True)
    assert p.stdout.splitlines() == ["settings OK", "Where calls go: Filed to your team database."]


def test_automatic_turns_every_ask_into_private(ct, conf):
    path = conf({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                 "destinations": {"vault": {"type": "folder", "path": "/tmp/v"}},
                 "sharing": {"partner": "ask", "other_business": ["ask", "vault"], "sales": "shared"},
                 "sharingDefault": "ask"})
    assert ct.cfg.edit(ct.automatic(), path) == "saved"
    c = conf.read()
    assert c["sharing"] == {"partner": "private", "other_business": ["private", "vault"], "sales": "shared"}
    assert c["sharingDefault"] == "private"
    before = open(path).read()
    assert ct.cfg.edit(ct.automatic(), path) == "saved" and open(path).read() == before


def test_automatic_says_what_changed_from_the_resulting_state(ct, conf):
    # A private database: every type that asked is named, also the ones on Default.
    path = conf({"ownerName": "Alex", "notionCallsURL": TEAM, "privateNotionURL": PRIV,
                 "callTypes": {"sales": "a sale", "partner": "a partner", "intro_call": "an intro", "hiring": "an interview"},
                 "sharing": {"partner": "ask", "sales": "shared"}, "sharingDefault": "ask"})
    before = conf.read()
    assert [r["name"] for r in ct.show(before)["types"] if r["asks"]] == ["partner", "intro_call", "hiring"]
    assert ct.show(before)["other"]["asks"]
    assert ct.cfg.edit(ct.automatic(), path) == "saved"
    note = ct.automatic_note(before, conf.read())
    assert note == "Done: partner, intro call, hiring and all other calls are now filed to your private database by themselves."
    assert not any(r["asks"] for r in ct.show(conf.read())["types"])
    # No private database: "private" comes to this Mac only, and the note says so.
    path = conf({"ownerName": "Alex", "notionCallsURL": TEAM, "callTypes": {"sales": "a sale", "partner": "a partner"},
                 "sharing": {"partner": "ask", "sales": "shared"}})
    before = conf.read()
    assert ct.cfg.edit(ct.automatic(), path) == "saved"
    note = ct.automatic_note(before, conf.read())
    assert note == "Done: partner calls are now kept on this Mac only, by themselves (no private database is set up)."
    assert ct.automatic_note(conf.read(), conf.read()) == "Done: no call type asks after every call."


def test_automatic_also_fixes_a_list_default(ct, conf):
    path = conf({"ownerName": "Alex", "privateNotionURL": PRIV, "destinations": {"vault": {"type": "folder", "path": "/tmp/v"}},
                 "sharingDefault": ["Ask", "vault"]})
    assert ct.cfg.edit(ct.automatic(), path) == "saved"
    assert conf.read()["sharingDefault"] == ["private", "vault"]
