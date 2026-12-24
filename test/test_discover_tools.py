import json
import os

from conftest import SUPPORT, run_py

HUB = ["mcp__contacts_hub__get_person_summary", "mcp__contacts_hub__find_people", "mcp__contacts_hub__search_threads",
       "mcp__contacts_hub__log_note", "mcp__contacts_hub__list_expenses"]
CAL = ["mcp__claude_ai_Bookings__list_contacts", "mcp__claude_ai_Bookings__get_contact_history",
       "mcp__claude_ai_Bookings__create_booking", "mcp__claude_ai_Bookings__get_event_types",
       "mcp__claude_ai_Bookings__get_crm_sync_errors"]
INFRA = ["mcp__claude_ai_Hosting__list_deployments", "mcp__claude_ai_Hosting__get_contact_info_schema",
         "mcp__claude_ai_Hosting__list_board_threads", "mcp__claude_ai_Hosting__list_access_group_members",
         "mcp__claude_ai_Database__list_organizations", "mcp__payments__get_account_balance",
         "mcp__payments__list_customers"]
HANDLED = ["mcp__claude_ai_Gmail__search_threads", "mcp__claude_ai_Gmail_2__search_threads",
           "mcp__claude_ai_Notion__notion-search", "mcp__claude_ai_Google_Calendar__list_events",
           "mcp__claude-in-chrome__read_page", "mcp__callrec__read_file"]
PAID = ["mcp__claude_ai_Apollo_io__search_people", "mcp__crm__search_contacts", "mcp__crm__get_enriched_contact"]
ALL = HUB + CAL + INFRA + HANDLED + PAID
HUB_ON = {"mcp__contacts_hub__find_people", "mcp__contacts_hub__get_person_summary", "mcp__contacts_hub__search_threads"}
CAL_ON = {"mcp__claude_ai_Bookings__get_contact_history", "mcp__claude_ai_Bookings__list_contacts"}


def cfg_now():
    with open(os.path.join(SUPPORT, "config.json")) as f:
        return json.load(f)


def bt():
    return cfg_now().get("briefTools", [])


def test_offer_picks_only_useful_read_tools():
    import build_prompt as bp
    import discover_tools as d
    o = d.offer(ALL)
    assert set(o) == {"contacts_hub", "claude_ai_Bookings", "claude_ai_Apollo_io", "crm", "payments"}
    assert o["payments"] == ["mcp__payments__list_customers"]   # whether they're a customer: yes; the balance: no
    assert set(o["contacts_hub"]) == HUB_ON and set(o["claude_ai_Bookings"]) == CAL_ON
    assert all(not bp.WRITE.search(x.split("__")[-1]) for t in o.values() for x in t)


def test_offer_caps_each_server_and_odd_names():
    import discover_tools as d
    assert len(d.offer([f"mcp__people__get_person_{i}" for i in range(30)])["people"]) == d.PER_SERVER
    odd = ["mcp__bad server__get_person", "get_person", "mcp__x__get_person\n", 3, None,
           "mcp__x__get_contact_" + "a" * 80,       # too long to go into a prompt
           "mcp__x__delete_contact__get",           # writes, whatever its last part says
           "mcp__a__b__get_person"]                 # a server name with __ in it
    assert d.offer(odd) == {}


def test_paid_detection():
    import discover_tools as d
    for s in ("claude_ai_Clay_io", "clay_mcp", "pdl_x", "claude_ai_Apollo_io"):
        assert d.paid(s, [f"mcp__{s}__search_people"]), s
    assert d.paid("crm", ["mcp__crm__search_contacts", "mcp__crm__get_enriched_contact"])   # one spends credits: all wait
    assert not d.PAID_SERVER.search("claymore")
    # Data services sold by the lookup that an earlier list missed.
    for s in ("crustdata", "leadmagic", "icypeas", "dealroom", "tracxn", "predictleads", "owler", "cbinsights",
              "claude_ai_Dun_Bradstreet", "bettercontact", "ocean_io", "rb2b", "linkedin_api"):
        assert d.PAID_SERVER.search(s), s
        assert d.paid(s, [f"mcp__{s}__search_people", f"mcp__{s}__get_company"]), s


def test_an_unknown_server_that_only_looks_people_up_waits_for_use(write_config):
    """A list of vendors can't keep up: a server that offers nothing but people and company
    lookups may charge for each, so it asks first. One that keeps records (a deal, a thread), or a
    CRM or address book by name, is the owner's own and is turned on."""
    import discover_tools as d
    new = ["mcp__brandnewdata__search_people", "mcp__brandnewdata__get_company", "mcp__brandnewdata__get_usage"]
    assert d.paid("brandnewdata", new)
    assert not d.paid("claude_ai_HubSpot", ["mcp__claude_ai_HubSpot__search_contacts"])
    assert not d.paid("my-crm", ["mcp__my-crm__get_person"])
    assert not d.paid("apple_contacts", ["mcp__apple_contacts__search_contacts"])
    assert not d.paid("archive", ["mcp__archive__find_people", "mcp__archive__search_threads"])
    assert not d.paid("bookings", ["mcp__bookings__list_contacts", "mcp__bookings__get_contact_history"])
    # Words a data service uses for what it sells don't make it the owner's own records.
    for name, tools in (("acmedata", ["search_people", "get_person_work_history", "get_company"]),
                        ("talentgraph", ["search_candidates", "get_candidate_profile"]),
                        ("intelhub", ["search_accounts", "get_account", "search_people"]),
                        ("signalbase", ["search_people", "get_company", "get_company_activity"]),
                        ("orgchart", ["search_people", "list_company_members"])):
        assert d.paid(name, [f"mcp__{name}__{t}" for t in tools]), name
    write_config({})
    assert d.scan(tools=new + HUB) == sorted(HUB_ON)
    f = d.found()
    assert [r["server"] for r in f["ask"]] == ["brandnewdata"] and not any(x.startswith("mcp__brandnewdata__") for x in bt())
    assert d.switch("brandnewdata", True, is_paid=True) == "saved"
    assert "mcp__brandnewdata__search_people" in bt()


def test_a_lookup_only_server_turned_on_before_comes_out_until_use(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=["mcp__vendor__search_people", "mcp__vendor__search_threads"])
    assert "mcp__vendor__search_people" in bt()
    d.scan(tools=["mcp__vendor__search_people"])          # now nothing but a lookup
    assert bt() == [] and [r["server"] for r in d.found()["ask"]] == ["vendor"]


def test_a_server_the_owner_pressed_on_for_stays_on_when_it_is_only_guessed_to_cost_money(write_config):
    import discover_tools as d
    tools = ["mcp__rolodex__search_people", "mcp__rolodex__get_person"]
    write_config({"briefTools": []})
    # Found free by an earlier version, switched off and then on by hand.
    os.makedirs(os.path.dirname(d.FOUND), exist_ok=True)
    with open(d.FOUND, "w") as f:
        json.dump({"claude": {"checked": 1, "offer": {"rolodex": tools}, "paid": {}, "auto": [], "off": ["rolodex"]}}, f)
    assert d.switch("rolodex", True) == "saved" and set(bt()) == set(tools)
    d.scan(tools=tools)                                   # lookup only: may cost money, a guess
    f = d.found()
    assert set(bt()) == set(tools) and f["ask"] == [] and [(r["server"], r["on"]) for r in f["using"]] == [("rolodex", True)]
    d.scan(tools=tools + ["mcp__rolodex__enrich_person"])   # its own tool says it spends credits: asks
    assert bt() == [] and [r["server"] for r in d.found()["ask"]] == ["rolodex"]
    # Off by hand forgets the On.
    with open(d.FOUND, "w") as f:
        json.dump({"claude": {"checked": 1, "offer": {"rolodex": tools}, "paid": {}, "auto": [], "off": []}}, f)
    assert d.switch("rolodex", True) == "saved" and d.switch("rolodex", False) == "saved"
    assert d._state(d.read_found(), "claude")["hand"] == []


def test_secrets_money_and_health_tools_are_never_offered():
    import discover_tools as d
    bad = ["mcp__aws__get_account_credentials", "mcp__1password__get_account", "mcp__bank__list_account_transactions",
           "mcp__ehr__get_patient_history", "mcp__hr__get_candidate_salary_history", "mcp__ops__get_customer_password",
           "mcp__store__list_customer_transactions", "mcp__crm__get_contact_ssn", "mcp__crm__getAccountSecret",
           "mcp__my_vault__search_contacts", "mcp__payroll__list_members", "mcp__clinic__search_people",
           "mcp__idp__get_account_login_history", "mcp__crm__get_client_tax_history",
           # short and paired words for the same things
           "mcp__cloud__get_account_creds", "mcp__cloud__get_account_pwd", "mcp__ops__get_account_recovery_codes",
           "mcp__ops__get_customer_card_number", "mcp__ops__get_member_pin", "mcp__ops__get_account_seed_phrase",
           # password managers, banks, payroll and cloud accounts by brand
           "mcp__nordpass__list_accounts", "mcp__proton_pass__list_accounts", "mcp__passbolt__get_account",
           "mcp__enpass__list_accounts", "mcp__authy__list_accounts", "mcp__mercury__list_account_activity",
           "mcp__brex__get_account_history", "mcp__chase__get_account_history", "mcp__revolut__list_account_activity",
           "mcp__wise__get_account_history", "mcp__coinbase__list_account_history", "mcp__gcloud__get_account",
           "mcp__cloudflare__list_accounts", "mcp__deel__list_people"]
    assert d.offer(bad) == {}
    for x in bad:
        assert not d.useful(x), x
    for x in ("mcp__crm__get_contact_history", "mcp__crm__search_accounts", "mcp__crm__get_contact_card",
              "mcp__mail__get_message_author", "mcp__crm__get_pinned_contacts", "mcp__purchases__list_customers",
              "mcp__likewise__search_contacts", "mcp__compass__get_contact"):
        assert d.useful(x), x


def test_scan_turns_free_tools_on_and_paid_ones_wait(write_config):
    import discover_tools as d
    write_config({"briefTools": ["mcp__mine__get_contact"]})
    added = d.scan(tools=ALL)
    assert set(added) == HUB_ON | CAL_ON | {"mcp__payments__list_customers"}
    assert bt()[0] == "mcp__mine__get_contact" and set(bt()[1:]) == set(added)
    assert "extraTools" not in cfg_now()   # never what reaches the filed notes
    f = d.found()
    assert {s["server"] for s in f["using"]} == {"contacts_hub", "claude_ai_Bookings", "payments"} and all(s["on"] for s in f["using"])
    assert {s["server"] for s in f["ask"]} == {"claude_ai_Apollo_io", "crm"}
    assert d.scan(tools=ALL) == []


def test_off_stays_off_even_for_new_tools(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    assert d.switch("contacts_hub", False) == "saved"
    assert not HUB_ON & set(bt())
    d.scan(tools=ALL + ["mcp__contacts_hub__get_company_profile"])   # a new tool on that server
    assert not any(x.startswith("mcp__contacts_hub__") for x in bt())
    assert [s["on"] for s in d.found()["using"] if s["server"] == "contacts_hub"] == [False]
    assert d.switch("contacts_hub", True) == "saved"
    assert sum(x.startswith("mcp__contacts_hub__") for x in bt()) == 4


def test_off_survives_switching_ai_and_back(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    d.switch("contacts_hub", False)
    write_config({"aiProvider": "openai", "briefTools": bt()})
    assert d.found() == {"using": [], "ask": []}
    d.scan(tools=["mcp__notes__search_people"])
    write_config({"briefTools": bt()})
    d.scan(tools=ALL)
    assert not HUB_ON & set(bt())


def test_taken_out_by_hand_stays_out(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    write_config({"briefTools": [x for x in bt() if x != "mcp__contacts_hub__find_people"]})
    d.scan(tools=ALL)
    assert "mcp__contacts_hub__find_people" not in bt()
    assert "mcp__contacts_hub__get_person_summary" in bt()


def test_paid_needs_use_and_no_thanks_hides_it(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    assert d.switch("claude_ai_Apollo_io", True) == "not saved: nothing was found from Apollo io"   # it has no free tools
    assert d.switch("claude_ai_Apollo_io", True, is_paid=True) == "saved"
    assert "mcp__claude_ai_Apollo_io__search_people" in bt()
    assert [r["paid"] for r in d.found()["using"] if r["server"] == "claude_ai_Apollo_io"] == [True]
    assert d.switch("claude_ai_Apollo_io", False, is_paid=True) == "saved"
    f = d.found()
    assert "claude_ai_Apollo_io" not in {s["server"] for s in f["ask"]}
    assert "mcp__claude_ai_Apollo_io__search_people" not in bt()
    rc, out, _ = run_py("discover_tools.py", "set", "crm", "decline")
    assert rc == 0 and not d.found()["ask"]


def test_used_paid_tools_come_out_with_their_server(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    d.switch("crm", True, is_paid=True)
    assert "mcp__crm__search_contacts" in bt()
    for _ in range(d.GONE_AFTER):
        d.scan(tools=HUB)
    assert not any(x.startswith("mcp__crm__") for x in bt())


def test_removed_server_comes_out_only_after_two_scans(write_config):
    import discover_tools as d
    write_config({"briefTools": ["mcp__contacts_hub__get_relationship"]})
    d.scan(tools=ALL)
    d.scan(tools=CAL)                             # once: could be a blip
    assert HUB_ON <= set(bt())
    d.scan(tools=[])                              # an empty list says nothing
    assert HUB_ON <= set(bt())
    d.scan(tools=CAL)                             # twice in a row: removed
    assert not HUB_ON & set(bt())
    assert "mcp__contacts_hub__get_relationship" in bt()   # the owner's own entry
    assert CAL_ON <= set(bt())


def test_a_server_not_working_now_keeps_its_tools(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    for _ in range(3):
        d.scan(tools=CAL + ["mcp__contacts_hub__*"])   # there, but needs signing in again
    assert HUB_ON <= set(bt())


def test_unreadable_list_changes_nothing(write_config, monkeypatch):
    import discover_tools as d
    write_config({"briefTools": ["mcp__mine__get_contact"]})
    d.scan(tools=ALL)
    before = cfg_now()
    monkeypatch.setattr(d, "connected_tools", lambda c=None: None)
    assert d.scan() is None
    assert cfg_now() == before and d.found()["using"]
    assert not d.due({})


def test_respects_the_brief_tools_cap(write_config):
    import build_prompt as bp
    import discover_tools as d
    write_config({"briefTools": [f"mcp__own__get_contact_{i}" for i in range(bp.BRIEF_TOOLS_MOST - 1)]})
    assert len(d.scan(tools=ALL)) == 1 and len(bt()) == bp.BRIEF_TOOLS_MOST
    assert d.switch("claude_ai_Bookings", True).startswith("not saved")
    assert len(bt()) == bp.BRIEF_TOOLS_MOST


def test_summary_and_text(write_config):
    import discover_tools as d
    write_config({})
    s = d.summary(d.scan(tools=ALL))
    assert "contacts hub" in s and "Bookings" in s and "Apollo io" in s and "Settings" in s
    assert "✓ contacts hub" in d.text()
    assert "looks people up" in d.summary([])          # what is on now, though this scan added nothing
    write_config({})
    d.switch("contacts_hub", False), d.switch("claude_ai_Bookings", False), d.switch("payments", False)
    assert "looks people up" not in d.summary([])


def test_cli(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    rc, out, _ = run_py("discover_tools.py", "found")
    assert rc == 0 and json.loads(out)["using"]
    rc, out, _ = run_py("discover_tools.py", "set", "contacts_hub", "off")
    assert rc == 0 and out.strip() == "saved"
    assert run_py("discover_tools.py", "set", "bad server", "off")[0] == 2
    assert run_py("discover_tools.py", "set", "nothing", "on")[0] == 1


def test_claude_names():
    import discover_tools as d
    assert d.mcp_name("claude.ai Cal.com", "get_me") == "mcp__claude_ai_Cal_com__get_me"
    assert d.mcp_name("claude.ai HubSpot (EU)", "search") == "mcp__claude_ai_HubSpot_EU__search"
    assert d.mcp_name("my.server", "get") == "mcp__my_server__get"


CLAUDE = """#!/usr/bin/env python3
import json, sys, os
n = 0
signed_in = os.environ.get("FAKE_SIGNED_IN") == "1"
for line in sys.stdin:
    m = json.loads(line)
    sub = m["request"]["subtype"]
    if sub == "initialize":
        # As Claude Code 2.1 answers: signed in, an email and no tokenSource; signed out, tokenSource "none".
        body = {"account": {"email": "owner@example.com", "subscriptionType": "x"} if signed_in else {"tokenSource": "none"}}
    else:
        n += 1
        if not signed_in:
            body = {"mcpServers": []}
        elif n == 1:
            body = {"mcpServers": [], "connectorsPending": True}
        elif n == 2:
            body = {"mcpServers": [{"name": "claude.ai Contacts Hub", "status": "pending"}]}
        else:
            body = {"mcpServers": [
                {"name": "claude.ai Contacts Hub", "status": "connected", "tools": [
                    {"name": "get_person_summary", "annotations": {"readOnly": True}},
                    {"name": "find_people", "annotations": {"destructive": True}},
                    {"name": "list_people", "annotations": {}, "_meta": {"ui": {"visibility": ["app"]}}}]},
                {"name": "claude.ai Apollo.io", "status": "needs-auth"}]}
    print(json.dumps({"type": "control_response", "response": {"subtype": "success", "request_id": m["request_id"], "response": body}}), flush=True)
"""


def fake_cli(tmp_path, name, body):
    f = tmp_path / name
    f.write_text(body)
    f.chmod(0o755)
    return str(f)


def test_claude_probe(tmp_path, monkeypatch):
    import discover_tools as d
    fake = fake_cli(tmp_path, "claude", CLAUDE)
    monkeypatch.setattr(d.time, "sleep", lambda s: None)
    monkeypatch.setattr(d, "SETTLE", 0)
    assert d.claude_tools(fake, {**os.environ, "FAKE_SIGNED_IN": "1"}) == [
        "mcp__claude_ai_Apollo_io__*", "mcp__claude_ai_Contacts_Hub__get_person_summary",
        "mcp__claude_ai_Contacts_Hub__~find_people", "mcp__claude_ai_Contacts_Hub__~list_people"]
    assert d.claude_tools(fake, {**os.environ, "FAKE_SIGNED_IN": "0"}) is None


def test_connected_tools_runs_the_chosen_ai(tmp_path, monkeypatch, write_config):
    """connected_tools finds the CLI and passes its environment (a stand-in Claude Code here)."""
    import discover_tools as d
    import doctor
    fake = fake_cli(tmp_path, "claude", CLAUDE)
    monkeypatch.setattr(d.time, "sleep", lambda s: None)
    monkeypatch.setattr(d, "SETTLE", 0)
    monkeypatch.setattr(doctor, "claude_env", lambda c: {**os.environ, "FAKE_SIGNED_IN": "1"})
    c = write_config({"claudePath": fake})
    assert "mcp__claude_ai_Contacts_Hub__get_person_summary" in d.connected_tools(c)
    assert d.scan(c) == ["mcp__claude_ai_Contacts_Hub__get_person_summary"]


CODEX = """#!/usr/bin/env python3
import json, sys
assert sys.argv[1:] == ["app-server"]
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m:
        continue
    if m["method"] == "initialize":
        r = {"userAgent": "x"}
    elif not m["params"].get("cursor"):
        r = {"data": [{"name": "crm", "authStatus": "oAuth", "tools": {
                "search_contacts": {"name": "search_contacts", "annotations": {"readOnlyHint": True}},
                "get_deal": {"name": "get_deal", "annotations": {"readOnlyHint": False}}}}],
             "nextCursor": "p2"}
    else:
        r = {"data": [{"name": "notes", "authStatus": "notLoggedIn", "tools": {}},
                      {"name": "codex_apps", "authStatus": "bearerToken", "tools": {
                          "people_app.get_person": {"name": "people_app.get_person", "annotations": {"readOnlyHint": True},
                                                    "_meta": {"connector_id": "asdk_app_1", "connector_name": "People", "link_id": "link_1"}},
                          "people_app.delete_person": {"name": "people_app.delete_person", "annotations": {"readOnlyHint": False},
                                                       "_meta": {"connector_id": "asdk_app_1", "connector_name": "People", "link_id": "link_1"}},
                          "gmail.search_threads": {"name": "gmail.search_threads", "annotations": {"readOnlyHint": True},
                                                   "_meta": {"connector_id": "connector_g", "connector_name": "Gmail", "link_id": "link_2"}},
                          "pets.get_pet": {"name": "pets.get_pet", "_meta": {"connector_id": "connector_openai_chatgpt_pets",
                                                                            "link_id": "implicit_link::x"}}}}]}
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
"""


def test_codex_probe(tmp_path):
    import discover_tools as d
    got = d.codex_tools(fake_cli(tmp_path, "codex", CODEX))
    # The owner's ChatGPT apps, each a server of its own; OpenAI's built-in ones left out.
    assert got == ["mcp__crm__search_contacts", "mcp__crm__~get_deal", "mcp__notes__*", "mcp__codex_apps_people_app__get_person",
                   "mcp__codex_apps_people_app__~delete_person", "mcp__codex_apps_gmail__search_threads"]
    assert d.offer(got) == {"codex_apps_people_app": ["mcp__codex_apps_people_app__get_person"], "crm": ["mcp__crm__search_contacts"]}
    assert d.server_label("codex_apps_people_app") == "people app"
    # ... and what the runs need to turn an app on is kept.
    import codex_shim
    assert codex_shim.apps_index("", {}) == {"people_app": {"id": "asdk_app_1", "name": "People"},
                                            "gmail": {"id": "connector_g", "name": "Gmail"}}


def test_a_hung_cli_is_stopped(tmp_path):
    import time
    import discover_tools as d
    fake = fake_cli(tmp_path, "codex", "#!/bin/sh\nsleep 60\n")
    t = time.time()
    assert d.codex_tools(fake, timeout=1) is None
    assert time.time() - t < 10


def test_names_that_act_are_never_turned_on():
    import discover_tools as d
    for t in ("mark_read_messages", "toggle_read_conversation", "clear_search_history", "purge_list_contacts",
              "save_search_people", "block_list_contacts", "unsubscribe_list_member", "import_list_contacts",
              "run_search_contacts", "find_and_message_contact", "search_and_email_leads", "search_contacts_and_enroll",
              "search_people_start_sequence"):
        assert not d.useful("mcp__x__" + t), t
    for t in ("get_message", "search_email_threads", "get_call_history", "list_recently_met"):
        assert d.useful("mcp__x__" + t), t
    assert d.useful("mcp__hubspot__hubspot-search-contacts")      # the server's own name first


def test_paid_from_every_tool_of_the_server(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=["mcp__leads__search_people", "mcp__leads__get_credit_balance"])
    assert not bt() and [r["server"] for r in d.found()["ask"]] == ["leads"]


def test_declined_stays_declined_if_it_later_looks_free(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    d.switch("crm", False, is_paid=True)
    d.scan(tools=["mcp__crm__search_contacts"])   # its paid-looking tool is gone
    assert "mcp__crm__search_contacts" not in bt()


def test_a_server_that_starts_to_cost_waits_again(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=["mcp__crm__search_contacts"])
    assert bt() == ["mcp__crm__search_contacts"]
    d.scan(tools=["mcp__crm__search_contacts", "mcp__crm__get_enriched_contact"])
    assert bt() == [] and [r["server"] for r in d.found()["ask"]] == ["crm"]


def test_off_takes_out_tools_no_longer_listed(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=["mcp__hub__get_person_%02d" % i for i in range(10)])
    d.scan(tools=["mcp__hub__find_person_00"] + ["mcp__hub__get_person_%02d" % i for i in range(10)])
    d.switch("hub", False)
    assert not any(x.startswith("mcp__hub__") for x in bt())


def test_a_tool_the_server_dropped_comes_out(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    d.scan(tools=[x for x in ALL if x != "mcp__contacts_hub__find_people"])
    assert "mcp__contacts_hub__find_people" not in bt() and "mcp__contacts_hub__get_person_summary" in bt()


def test_switch_works_while_a_server_needs_signing_in(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    d.scan(tools=CAL + ["mcp__contacts_hub__*"])
    assert "contacts_hub" in {r["server"] for r in d.found()["using"]}
    assert d.switch("contacts_hub", False) == "saved"


def test_off_under_one_ai_is_off_under_the_other(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    d.switch("contacts_hub", False)
    write_config({"aiProvider": "openai"})
    d.scan(tools=HUB)
    assert not any(x.startswith("mcp__contacts_hub__") for x in bt())


def test_briefTools_that_isnt_a_list_is_left_alone(write_config):
    import discover_tools as d
    write_config({"briefTools": "oops"})
    assert d.scan(tools=ALL) == []
    assert cfg_now()["briefTools"] == "oops"


def test_tools_that_write_still_tell_a_server_costs(tmp_path, monkeypatch, write_config):
    """A probe passes on tools the server says write, marked so they are never offered, for the paid check."""
    import discover_tools as d
    fake = fake_cli(tmp_path, "claude", CLAUDE.replace('{"name": "find_people", "annotations": {"destructive": True}}',
                                                       '{"name": "reveal_phone", "annotations": {"destructive": True}}'))
    monkeypatch.setattr(d.time, "sleep", lambda s: None)
    monkeypatch.setattr(d, "SETTLE", 0)
    got = d.claude_tools(fake, {**os.environ, "FAKE_SIGNED_IN": "1"})
    assert "mcp__claude_ai_Contacts_Hub__~reveal_phone" in got
    write_config({})
    d.scan(tools=got)
    assert bt() == [] and [r["server"] for r in d.found()["ask"]] == ["claude_ai_Contacts_Hub"]


def test_camel_case_and_tightened_rules(write_config, monkeypatch):
    import discover_tools as d
    for t in ("get_contactAndNotify", "search_leadsThenEnroll", "list_messagesMarkRead", "get_contact_markread",
              "get_chat_completion"):
        assert not d.useful("mcp__x__" + t), t
    write_config({})
    d.scan(tools=HUB)
    monkeypatch.setattr(d, "USEFUL", d.re.compile("nothing-matches"))
    d.scan(tools=HUB)
    assert bt() == []


def test_on_under_one_ai_clears_off_under_the_other(write_config):
    import discover_tools as d
    write_config({"aiProvider": "openai"})
    d.scan(tools=HUB)
    d.switch("contacts_hub", False)
    write_config({})
    d.scan(tools=HUB)
    assert d.switch("contacts_hub", True) == "saved"
    d.scan(tools=HUB + ["mcp__contacts_hub__get_company_profile"])
    assert "mcp__contacts_hub__get_company_profile" in bt()


def test_row_stays_while_a_scan_misses_the_server(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    d.scan(tools=CAL)   # missed once
    assert "contacts_hub" in {r["server"] for r in d.found()["using"]}
    assert d.switch("contacts_hub", False) == "saved"


def test_taken_out_by_hand_then_a_scan_misses_the_server(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    write_config({"briefTools": [x for x in bt() if x != "mcp__contacts_hub__find_people"]})
    assert d.scan(tools=CAL) == []                       # contacts_hub not listed this time
    assert "mcp__contacts_hub__find_people" not in bt()
    d.scan(tools=ALL)                                    # back: the removal is recorded, not undone
    assert "mcp__contacts_hub__find_people" not in bt()
    auto = d._state(d.read_found(), "claude")["auto"]
    assert len(auto) == len(set(auto))


def test_taken_out_by_hand_survives_a_long_outage(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    write_config({"briefTools": [x for x in bt() if x != "mcp__contacts_hub__find_people"]})
    for _ in range(d.GONE_AFTER):
        d.scan(tools=CAL)
    d.scan(tools=ALL)
    assert "mcp__contacts_hub__find_people" not in bt() and "mcp__contacts_hub__get_person_summary" in bt()


def test_web_search_connectors_through_claude_ai_are_left_out():
    import discover_tools as d
    assert not d.useful("mcp__claude_ai_Exa__search_people")
    assert not d.useful("mcp__claude_ai_Tavily__search_people")


def test_use_survives_an_outage(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    d.switch("crm", True, is_paid=True)
    for _ in range(d.GONE_AFTER):
        d.scan(tools=HUB)
    assert not any(x.startswith("mcp__crm__") for x in bt())
    d.scan(tools=ALL)
    assert "mcp__crm__search_contacts" in bt()
    assert [r["on"] for r in d.found()["using"] if r["server"] == "crm"] == [True]


def test_settings_started_over_isnt_a_removal(write_config):
    import discover_tools as d
    write_config({})
    d.scan(tools=ALL)
    os.remove(os.path.join(SUPPORT, "config.json"))
    d.scan(tools=ALL)
    assert HUB_ON <= set(bt())


def test_tools_that_ask_a_model_are_left_out():
    import discover_tools as d
    assert not d.useful("mcp__openai__get_chat_response")


def test_leaderboards_are_not_leads():
    import discover_tools as d
    assert not d.useful("mcp__x__get_ai_gateway_leaderboard")
    assert d.useful("mcp__x__list_leads")


SLACK = [f"mcp__claude_ai_Slack__{t}" for t in (
    "slack_search_public", "slack_search_public_and_private", "slack_search_channels", "slack_search_users",
    "slack_read_channel", "slack_read_thread", "slack_read_user_profile")]


def test_a_messaging_apps_search_is_turned_on(write_config):
    """Slack's search and channel tools never say "message": without them the brief can't find a guest's chat."""
    import brief
    import discover_tools as d
    more = [f"mcp__claude_ai_Slack__{t}" for t in (
        "slack_send_message", "slack_send_message_draft", "slack_schedule_message", "slack_create_canvas",
        "slack_read_canvas", "slack_search_emojis", "slack_search_public_and_send", "slack_get_user_token",
        "slack_list_user_groups")]
    o = d.offer(SLACK + more)
    assert set(o["claude_ai_Slack"]) == set(SLACK)
    assert not d.paid("claude_ai_Slack", SLACK + more)
    assert "mcp__claude_ai_Slack__slack_search_public_and_private" in brief.chat_tools(o["claude_ai_Slack"])
    # One with only a way to find people and channels is the owner's own too, not a data service.
    assert not d.paid("slack", ["mcp__slack__search_users", "mcp__slack__read_channel"])


def test_those_words_count_only_on_a_messaging_app():
    import discover_tools as d
    for x in ("mcp__video__list_channels", "mcp__db__list_users", "mcp__files__search_public",
              "mcp__files__search_public_and_private", "mcp__slackline__list_users"):
        assert not d.useful(x), x


def test_a_lookup_service_named_after_a_messaging_app_waits_for_use():
    import discover_tools as d
    for s in ("discord_lookup", "telegram_osint"):
        assert d.paid(s, [f"mcp__{s}__get_user_profile", f"mcp__{s}__search_people", f"mcp__{s}__get_user"]), s


def test_messaging_tools_about_signing_in_or_opening_a_chat_stay_out():
    import discover_tools as d
    for t in ("list_user_sessions", "get_user_sign_ins", "get_or_open_dm", "find_or_open_dm"):
        assert not d.useful(f"mcp__slack__{t}"), t


def test_messaging_words_dont_reorder_other_servers():
    import discover_tools as d
    assert d.rank("get_user_activity", "crm") == 2 and d.rank("get_users", "slack") == 0
