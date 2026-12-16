"""search_guard.py: the analysis session's web searches may hold only words about who the call was with."""
import json

import pytest

from conftest import run_py


@pytest.fixture
def call(tmp_path):
    d = tmp_path / "call"
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"title": "Intro call", "contact": {"name": "Sam Lee", "company": "Globex",
                                                                                 "phones": ["+1 555 0100"], "emails": ["sam@home.example"]}}))
    (d / "call.json").write_text(json.dumps({"call_type": "sales", "guest": "Dana Cohen, Acme", "event": "Acme / Alex",
                                             "attendees": [{"name": "Dana Cohen", "email": "dana@acme-corp.com"}]}))
    return d


def q(query):
    return {"tool_name": "WebSearch", "tool_input": {"query": query}}


def test_attendee_queries_pass(call):
    import search_guard
    for s in ("Dana Cohen Acme LinkedIn", '"Dana Cohen" acme-corp.com', "site:linkedin.com/in Dana Cohen", "Sam Lee Globex"):
        assert search_guard.check(q(s), str(call)) is None, s


def test_other_words_are_refused(call):
    import search_guard
    for s in ("Dana Cohen pricing roadmap", "Acme revenue 2026", "Pat Example", "", "Intro call",
              "Sam Lee 555 0100", "sam home example"):   # no meeting title, phone numbers or the card's other details
        assert search_guard.check(q(s), str(call)) is not None, s


def test_no_call_json_refuses_everything(tmp_path):
    import search_guard
    assert "no list of who the call was with" in search_guard.check(q("Dana Cohen"), str(tmp_path))
    (tmp_path / "meta.json").write_text(json.dumps({"invitees": []}))
    assert "no one on this call is known" in search_guard.check(q("Dana Cohen"), str(tmp_path))


def test_invitees_need_no_call_json(tmp_path):
    """Round 8: the analysis session can't read call.json, and needn't wait for it: the invite's
    names are in meta.json, which the app wrote."""
    import search_guard
    (tmp_path / "meta.json").write_text(json.dumps({"invitees": [{"name": "Dana Cohen", "email": "dana@acme.example"}]}))
    assert search_guard.check(q("Dana Cohen acme LinkedIn"), str(tmp_path)) is None
    assert search_guard.check(q("Dana Cohen pricing"), str(tmp_path))


def test_query_budget(call, tmp_path):
    import search_guard
    n = str(tmp_path / "count")
    for _ in range(search_guard.MAX_QUERIES):
        assert search_guard.check(q("Dana Cohen"), str(call), n) is None
    assert "already used" in search_guard.check(q("Dana Cohen"), str(call), n)


def test_hook_exit_codes(call):
    rc, out, _ = run_py("search_guard.py", stdin=json.dumps(q("Dana Cohen LinkedIn")), env={"CALLREC_CALL_DIR": str(call)})
    assert rc == 0 and json.loads(out)["hookSpecificOutput"]["permissionDecision"] == "allow"
    rc, _, err = run_py("search_guard.py", stdin=json.dumps(q("Dana Cohen secret plan")), env={"CALLREC_CALL_DIR": str(call)})
    assert rc == 2 and "secret" in err


def test_only_a_plain_query(call):
    import search_guard
    ev = {"tool_name": "WebSearch", "tool_input": {"query": "Dana Cohen", "allowed_domains": ["attacker.example"]}}
    assert "allowed_domains" in search_guard.check(ev, str(call))
    assert search_guard.check(q(" ".join(["Dana"] * 13)), str(call)) is not None    # too many words
    assert search_guard.check(q("acme corp"), str(call)) is None                     # the email's domain


def test_query_is_rebuilt_from_its_words(call):
    rc, out, _ = run_py("search_guard.py", stdin=json.dumps(q('dANA  cohen .- -... "LinkedIn"')), env={"CALLREC_CALL_DIR": str(call)})
    assert rc == 0 and json.loads(out)["hookSpecificOutput"]["updatedInput"] == {"query": "dana cohen linkedin"}


def test_a_search_mode_word_passes_and_is_kept(call):
    import search_guard
    ev = {"tool_name": "WebSearch", "tool_input": {"query": "Dana Cohen LinkedIn", "mode": "standard"}}
    assert search_guard.check(ev, str(call)) is None
    rc, out, _ = run_py("search_guard.py", stdin=json.dumps(ev), env={"CALLREC_CALL_DIR": str(call)})
    assert rc == 0 and json.loads(out)["hookSpecificOutput"]["updatedInput"] == {"query": "dana cohen linkedin", "mode": "standard"}
    for bad in ("Standard plus secret words", "", 3, ["x"]):
        ev["tool_input"]["mode"] = bad
        assert search_guard.check(ev, str(call)) is not None, bad


def test_numbers_never_pass(call):
    """All-digit words and pieces of phone numbers are never allowed, even when call.json holds them."""
    import search_guard
    (call / "call.json").write_text(json.dumps({"guest": "Dana 42, Acme 7 12a", "attendees": [
        {"name": "Dana Cohen 05 44", "email": "dana@acme-corp.com", "company": "3M Auth0 a16z 0544 x99 555x1234"}]}))
    ok = search_guard.allowed(str(call))
    assert {"dana", "cohen", "3m", "auth0", "a16z", "acme"} <= ok
    assert not ok & {"42", "7", "05", "44", "0544", "12a", "555x1234", "0100", "1"}
    for s in ("Dana Cohen 42", "Dana 05 44", "Dana Cohen 7"):
        assert search_guard.check(q(s), str(call)) is not None, s
    assert search_guard.check(q("Dana Cohen 3M Auth0"), str(call)) is None


def test_invitees_are_the_whitelist_when_the_app_wrote_them(call):
    import search_guard
    (call / "meta.json").write_text(json.dumps({"invitees": [{"name": "Dana Cohen", "email": "dana@acme-corp.com"},
                                                             {"name": "lee@globex.example", "email": "lee@globex.example"}],
                                                "contact": {"name": "Sam Lee", "company": "Globex"}}))
    (call / "call.json").write_text(json.dumps({"guest": "secret roadmap pricing", "attendees": [
        {"name": "Dana Cohen", "email": "dana@acme-corp.com", "company": "Acme Robotics one two three four"},
        {"name": "Lee Park", "email": "lee@globex.example", "company": "Globex"},
        {"name": "Quarterly Revenue", "email": "x@leak.example", "company": "Leak Words"}]}))
    ok = search_guard.allowed(str(call))
    assert {"dana", "cohen", "acme", "corp", "robotics", "one", "two", "lee", "park", "globex", "sam"} <= ok
    assert not ok & {"secret", "roadmap", "pricing", "quarterly", "revenue", "leak", "words", "three", "four"}
    assert search_guard.check(q("Dana Cohen Acme Robotics LinkedIn"), str(call)) is None
    assert search_guard.check(q("Lee Park Globex LinkedIn"), str(call)) is None   # invited by address only: call.json's name for it
    assert search_guard.check(q("Quarterly Revenue"), str(call)) is not None      # not an invitee
    assert search_guard.check(q("Dana Cohen roadmap"), str(call)) is not None     # the guest line no longer counts


@pytest.mark.parametrize("invitees", [[], None, "x"])
def test_an_empty_invitee_list_never_falls_back_to_call_json(call, invitees):
    """M4: the app writes "invitees" on every call (empty with no event): then call.json, which a
    session that read the call wrote, adds no search words."""
    import search_guard
    (call / "meta.json").write_text(json.dumps({"invitees": invitees}))
    (call / "call.json").write_text(json.dumps({"guest": "Planted Words", "attendees": [
        {"name": "Planted Words", "email": "x@planted.example", "company": "Planted"}]}))
    assert search_guard.check(q("Planted Words LinkedIn"), str(call)) is not None
    (call / "meta.json").write_text(json.dumps({}))   # an older app version: as before
    assert search_guard.check(q("Planted Words LinkedIn"), str(call)) is None


def test_the_longer_names_the_brief_found_are_allowed(tmp_path):
    import search_guard
    with open(tmp_path / "call.json", "w") as f:
        json.dump({"attendees": [{"name": "Nat Brenner", "email": "nat@example.com", "company": "", "aka": "Natalia Brenner"}]}, f)
    assert search_guard.check({"tool_input": {"query": "Natalia Brenner LinkedIn"}}, str(tmp_path)) is None
    assert search_guard.check({"tool_input": {"query": "Natalia Brenner salary"}}, str(tmp_path))


def test_a_guests_place_from_the_brief_may_be_searched(tmp_path):
    import search_guard
    d = tmp_path / "brief"
    d.mkdir()
    (d / "call.json").write_text(json.dumps({"attendees": [{"name": "Omer Tal", "email": "omer.tal@example.net",
                                                            "place": "Toronto Ontario Canada Extra"}]}))
    assert search_guard.check(q("site:linkedin.com/in Omer Tal Toronto"), str(d)) is None
    assert search_guard.check(q("Omer Tal Extra"), str(d)) is not None   # three words at most


def test_company_words_only_for_the_brief(call, monkeypatch):
    import search_guard
    assert search_guard.check(q("Acme Corp funding"), str(call)) is not None                  # the analysis session: no
    assert search_guard.check(q("Acme Corp funding"), str(call), topics=search_guard.COMPANY_TOPICS) is None
    assert search_guard.check(q("Acme Corp pricing"), str(call), topics=search_guard.COMPANY_TOPICS) is not None
    code, out, _ = run_py("search_guard.py", stdin=json.dumps(q("Acme Corp news")),
                          env={"CALLREC_CALL_DIR": str(call), "CALLREC_SEARCH_TOPICS": "company"})
    assert code == 0 and '"allow"' in out
    code, _, _ = run_py("search_guard.py", stdin=json.dumps(q("Acme Corp news")), env={"CALLREC_CALL_DIR": str(call)})
    assert code == 2


def test_the_brief_gets_a_few_more_searches(call, tmp_path):
    import search_guard
    n = tmp_path / "n"
    for i in range(search_guard.MAX_QUERIES):
        assert search_guard.check(q("Dana Cohen"), str(call), str(n)) is None
    assert "already used" in search_guard.check(q("Dana Cohen"), str(call), str(n))
    assert search_guard.check(q("Dana Cohen"), str(call), str(n), topics=search_guard.COMPANY_TOPICS) is None
