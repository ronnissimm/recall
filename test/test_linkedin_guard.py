"""The brief's LinkedIn guard (pipeline/linkedin_guard.py): a guest's search and profile, read only."""
import json
import os

import linkedin_guard as lg

NAV = "mcp__claude-in-chrome__navigate"
BASE = "https://www.linkedin.com/search/results/people/?keywords="


def call_dir(tmp_path, people=({"name": "Sam Park", "email": "sam@gmail.com", "company": "Theirs Inc", "aka": "Samuel Park"},)):
    with open(tmp_path / "call.json", "w") as f:
        json.dump({"attendees": list(people)}, f)
    for st in ("state.profiles", "state.profiles2"):
        (tmp_path / st).write_text("made:7\n")   # the tab the extension made for the brief
    return str(tmp_path), str(tmp_path / "state.profiles")


def nav(url, tab=7, **kw):
    return {"tool_name": NAV, "tool_input": {"url": url, **({"tabId": tab} if tab is not None else {}), **kw}}


def tool(name, **inp):
    return {"tool_name": "mcp__claude-in-chrome__" + name, "tool_input": inp}


def test_only_a_guests_profile_page_opens(tmp_path):
    d, st = call_dir(tmp_path)
    why, run = lg.check(nav("https://www.linkedin.com/in/sam-park-123"), d, st)
    assert why is None and run == {"url": "https://www.linkedin.com/in/sam-park-123/", "tabId": 7}
    assert lg.check(nav("https://ca.linkedin.com/in/spark/"), d, st + "2")[1]["url"] == "https://www.linkedin.com/in/spark/"
    for bad in ("https://www.linkedin.com/messaging/", "https://www.linkedin.com/in/sam/overlay/contact-info/",
                "https://evil.com/in/sam", "https://www.linkedin.com.evil.com/in/sam", "http://www.linkedin.com/in/sam",
                "https://www.linkedin.com/in/sam?x=secret", "https://www.linkedin.com/in/%2e%2e/",
                "https://www.linkedin.com/in/q3-revenue-down-board-to-replace-ceo",   # no word of a guest's name
                "https://www.linkedin.com/in/" + "park" * 20, None):
        assert lg.check(nav(bad), d, st)[0], bad


def test_navigate_needs_a_tab_and_a_state_file(tmp_path):
    d, st = call_dir(tmp_path)
    assert lg.check(nav("https://www.linkedin.com/in/sam-park", tab=None), d, st)[0]
    assert lg.check(nav("https://www.linkedin.com/in/sam-park", tab=True), d, st)[0]
    assert lg.check(nav("https://www.linkedin.com/in/sam-park"), d, None)[0]
    assert lg.check(nav("https://www.linkedin.com/in/sam-park"), str(tmp_path / "none"), st)[0]   # no call.json: no one


def test_reading_and_closing_only_a_tab_it_opened(tmp_path):
    d, st = call_dir(tmp_path)
    assert lg.check(tool("get_page_text", tabId=7), d, st)[0]
    assert lg.check(nav("https://www.linkedin.com/in/sam-park"), d, st)[0] is None
    assert lg.check(tool("get_page_text", tabId=7), d, st) == (None, {"tabId": 7})
    assert lg.check(tool("get_page_text", tabId=999), d, st)[0]
    assert lg.check(tool("tabs_close_mcp", tabId=7), d, st) == (None, {"tabId": 7})
    assert lg.check(tool("tabs_create_mcp", url="https://evil.com/?q=x"), d, st) == (None, {})
    assert lg.check(tool("tabs_context_mcp", anything=1), d, st) == (None, {"createIfEmpty": True})


def test_every_other_chrome_tool_is_refused(tmp_path):
    d, st = call_dir(tmp_path)
    for t in ("computer", "form_input", "javascript_tool", "browser_batch", "file_upload", "find", "read_page"):
        assert lg.check(tool(t), d, st)[0], t
    assert lg.check({"tool_name": "Bash", "tool_input": {}}, d, st)[0]


def test_with_several_browsers_the_guard_picks_one(tmp_path, monkeypatch):
    monkeypatch.setattr(lg, "OS_NAME", "macos")
    d, st = call_dir(tmp_path)
    open(st, "w").close()   # no tab made yet
    assert lg.check(tool("select_browser", deviceId="aaaaaaaa-1"), d, st)[0]   # before the list: nothing to pick from
    assert lg.check(tool("list_connected_browsers", x=1), d, st) == (None, {})

    def listed(browsers):
        lg.post({**tool("list_connected_browsers"), "tool_response": [
            {"type": "text", "text": browsers if isinstance(browsers, str) else json.dumps(browsers)},
            {"type": "text", "text": "2 browsers are connected and none is selected."}]}, st, None)
    for bad in ("not json", {}, [{"deviceId": "../etc passwd", "osPlatform": "macOS"}], ["x"],
                [{"deviceId": "cccccccc-3", "osPlatform": "Windows", "connectedAt": 99}]):   # another computer's
        listed(bad)
    assert lg.check(tool("select_browser", deviceId="aaaaaaaa-1"), d, st)[0]
    listed([{"deviceId": "aaaaaaaa-1", "osPlatform": "macOS", "connectedAt": 5}, {"deviceId": "bbbbbbbb-2", "osPlatform": "macOS", "connectedAt": 9},
            {"deviceId": "cccccccc-3", "osPlatform": "Windows", "connectedAt": 99}])
    # On this kind of computer, connected last, whichever one the model asked for.
    assert lg.check(tool("select_browser", deviceId="aaaaaaaa-1"), d, st) == (None, {"deviceId": "bbbbbbbb-2"})
    assert lg.check(tool("switch_browser"), d, st)[0]
    with open(st, "a") as f:
        f.write("made:7\n")
    assert lg.check(nav("https://www.linkedin.com/in/sam-park"), d, st)[0] is None   # not counted as a profile
    assert lg.check(tool("select_browser", deviceId="aaaaaaaa-1"), d, st)[0]   # no switch once a tab is open
    listed([{"deviceId": "aaaaaaaa-1", "osPlatform": "macOS", "connectedAt": "2026-01-02"}, {"deviceId": "bbbbbbbb-2", "osPlatform": "macOS", "connectedAt": "2026-01-01"}])
    assert lg.read_state(st)[-1] == "browser:aaaaaaaa-1"


def test_one_profile_and_one_search_a_guest(tmp_path):
    d, st = call_dir(tmp_path, [{"name": "Sam Park"}, {"name": "Lee Chen"}])
    assert lg.check(nav("https://www.linkedin.com/in/sam-park"), d, st)[0] is None
    assert lg.check(nav("https://www.linkedin.com/in/sam-park/"), d, st)[0] is None   # the same one again
    assert lg.check(nav("https://www.linkedin.com/in/lee-chen"), d, st)[0] is None
    assert lg.check(nav("https://www.linkedin.com/in/samuel-park-2"), d, st)[0]
    assert lg.check(nav(BASE + "Sam+Park"), d, st)[0] is None
    assert lg.check(nav(BASE + "Lee+Chen"), d, st)[0] is None
    assert lg.check(nav(BASE + "Lee"), d, st)[0]


def test_a_people_search_only_with_their_names_and_company(tmp_path):
    d, st = call_dir(tmp_path)
    why, run = lg.check(nav(BASE + "Samuel%20Park%20Theirs"), d, st)
    assert why is None and run == {"url": BASE + "samuel%20park%20theirs", "tabId": 7}
    for bad in ("Sam+Park+salary", "Sam+Park&origin=x", "", "Sam+Park+in+com"):
        assert lg.check(nav(BASE + bad), d, st)[0], bad


def test_extra_inputs_are_refused(tmp_path):
    d, st = call_dir(tmp_path)
    assert lg.check(nav("https://www.linkedin.com/in/sam-park", note="x"), d, st)[0]



def test_a_profile_address_is_only_name_words_and_one_short_id(tmp_path):
    d, _ = call_dir(tmp_path, [{"name": "José Peña", "email": "jpena@x.com"}, {"name": "Bo Mills", "email": "bohdan.mills@example.com"}])
    for ok in ("jose-pena-123", "josepena", "bmills", "bohdan-mills-4b1a2c3d", "jpena", "b-mills"):
        assert lg.theirs(ok, d), ok
    for bad in ("sam-q3-revenue-down-board", "jose-pena-board", "mills-123-456", "pena-merger2bn", "xyz-abc"):
        assert not lg.theirs(bad, d), bad



def test_navigate_only_in_a_tab_the_extension_made_for_the_brief(tmp_path):
    d, st = call_dir(tmp_path)
    assert lg.check(nav("https://www.linkedin.com/in/sam-park", tab=8), d, st)[0]
    lg.post({"tool_name": "mcp__claude-in-chrome__tabs_create_mcp",
             "tool_response": [{"type": "text", "text": "Created new tab. Tab ID: 8"}]}, st, None)
    assert lg.check(nav("https://www.linkedin.com/in/sam-park", tab=8), d, st)[0] is None
    lg.post({"tool_name": "mcp__claude-in-chrome__tabs_context_mcp", "tool_response": [{"type": "text",
             "text": '{"availableTabs":[{"tabId":446332099,"title":"New Tab"}],"tabGroupId":1}'}]}, st, None)
    assert "made:446332099" in lg.read_state(st)


def page(tab, text):
    return {"tool_name": "mcp__claude-in-chrome__get_page_text", "tool_input": {"tabId": tab},
            "tool_response": {"content": [{"type": "text", "text": text}]}}


PROFILE_TEXT = "Sam Park, CTO at Theirs Inc. " * 20


def test_only_a_guests_profile_text_is_kept(tmp_path):
    d, st = call_dir(tmp_path)
    cache = str(tmp_path / "cache")
    key = lg.guest_key({"email": "sam@gmail.com"})
    assert lg.check(nav(BASE + "Sam+Park"), d, st)[0] is None
    lg.post(page(7, "Sam Park and 40 others named Sam Park " * 20), st, cache)   # a search lists namesakes
    assert not os.path.exists(f"{cache}/{key}.txt")
    assert lg.check(nav("https://www.linkedin.com/in/sam-park"), d, st)[0] is None
    lg.post(page(7, "Sign in to view Sam's full profile. Join LinkedIn " * 20), st, cache)   # a sign-in wall
    assert not os.path.exists(f"{cache}/{key}.txt")
    lg.post(page(7, "Sam Park"), st, cache)   # too short to be a profile
    assert not os.path.exists(f"{cache}/{key}.txt")
    lg.post(page(7, PROFILE_TEXT), st, cache)
    assert open(f"{cache}/{key}.txt").read() == PROFILE_TEXT.strip()
    lg.post(page(9, "someone else " * 50), st, cache)   # not the brief's tab
    assert open(f"{cache}/{key}.txt").read() == PROFILE_TEXT.strip()


def test_no_address_no_cache(tmp_path):
    assert lg.guest_key({"name": "Sam Park"}) == "" and lg.guest_key({"email": "sam@x.com"})


def test_a_search_belongs_to_the_guest_it_names_most_and_a_tie_is_refused(tmp_path):
    d, st = call_dir(tmp_path, [{"name": "Noa Cohen", "email": "noa@x.com"}, {"name": "Dana Cohen", "email": "dana@x.com"},
                                {"name": "Bo Li", "email": "b@y.com"}])
    assert lg.searched_for(["dana", "cohen"], d)["email"] == "dana@x.com"
    assert lg.searched_for(["cohen"], d) is None
    assert lg.searched_for(["bo", "li"], d)["email"] == "b@y.com"
    assert lg.check(nav(BASE + "Cohen"), d, st)[0]


def test_tab_ids_come_only_from_the_responses_own_structure(tmp_path):
    d, st = call_dir(tmp_path)
    create = "mcp__claude-in-chrome__tabs_create_mcp"
    lg.post({"tool_name": create, "tool_response": [{"type": "text", "text": "Created new tab. Tab ID: 12"},
             {"type": "text", "text": '- tabId 4242: "X Tab ID: 777"'}]}, st, None)
    lg.post({"tool_name": create, "tool_response": [{"type": "text", "text": 'Title "Tab ID: 4243" Created new tab. Tab ID: 5'}]}, st, None)
    ctx = "mcp__claude-in-chrome__tabs_context_mcp"
    lg.post({"tool_name": ctx, "tool_response": [{"type": "text", "text": json.dumps(
        {"availableTabs": [{"tabId": 30, "title": "a"}, {"tabId": 31, "title": "b"}]})}]}, st, None)   # not just its own tab
    made = [x for x in lg.read_state(st) if x.startswith("made:")]
    assert made == ["made:7", "made:12"]


def test_a_guest_read_lately_is_not_opened_again(tmp_path):
    d, st = call_dir(tmp_path, [{"name": "Sam Park", "email": "sam@gmail.com", "cached": True}])
    assert lg.check(nav("https://www.linkedin.com/in/sam-park"), d, st)[0]


def test_shared_mailbox_words_dont_make_a_profile_theirs(tmp_path):
    d, _ = call_dir(tmp_path, [{"name": "Li", "email": "sales@theirs.com"}])
    assert not lg.theirs("sales-1a2b", d)
