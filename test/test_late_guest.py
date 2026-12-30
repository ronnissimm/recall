"""late_guest.py: the email to a guest who hasn't joined: only to outside invitees, sent once and only as shown."""
import json
import os
import stat

import pytest

import cfg
import draft_guard
import followup
import gmail_draft
import late_guest as lg

META = {"ownerName": "Sam Lee", "ownerDomains": ["acme.example"], "eventTitle": "Northwind intro", "invitees": [
    {"name": "Dana Cohen", "email": "dana@northwind.example"}, {"name": "Levi, Omer", "email": "omer@northwind.example"},
    {"name": "Alex Kim", "email": "alex@acme.example"}, {"name": "Pat Roe", "email": "pat@elsewhere.example"},
    {"name": "Room 4", "email": "c_1@resource.calendar.google.com"}]}
C = {"teammates": ["Pat Roe <pat@elsewhere.example>"]}


@pytest.fixture
def call(tmp_path):
    d = tmp_path / "call"
    d.mkdir()
    (d / "meta.json").write_text(json.dumps(META))
    return d


def test_who_is_a_guest():
    guests, mates = lg.who(META, C)
    assert [g["email"] for g in guests] == ["dana@northwind.example", "omer@northwind.example"]
    assert [g["email"] for g in mates] == ["alex@acme.example", "pat@elsewhere.example"]
    assert [g["email"] for g in lg.who(META, C, ["Dana@northwind.example"])[0]] == ["omer@northwind.example"]   # said no
    # Nothing says who is on the owner's side: nobody is called a guest.
    assert lg.who({**META, "ownerDomains": []}, {})[0] == []


def test_the_owner_is_neither_guest_nor_colleague():
    m = {**META, "invitees": [{"name": "Dana Cohen", "email": "dana@northwind.example"}, {"name": "Sam Lee", "email": "sam@acme.example"},
                              {"name": "S", "email": "s@acme.example", "me": True}, {"name": "", "email": "sam.lee@home.example"}]}
    guests, mates = lg.who(m, {"followUpAccount": "Sam.Lee@home.example"})
    assert [g["email"] for g in guests] == ["dana@northwind.example"] and mates == []


def test_off_means_no_sending(monkeypatch):
    monkeypatch.setattr(gmail_draft, "can_send", lambda c: True)
    assert lg.may_send({}) and not lg.may_send({"lateGuest": False}) and not lg.may_send({"lateGuestSend": False})


def test_the_email():
    e = lg.compose(META, C, ["dana@northwind.example"])
    assert e["to"] == ["dana@northwind.example"] and e["subject"] == "Are you still joining? Northwind intro"
    assert e["body"].startswith("Hi Dana,\n\nI'm on the call") and e["body"].endswith("Best,\nSam Lee") and "reschedule" in e["body"]
    assert lg.compose(META, C, ["dana@northwind.example", "omer@northwind.example"])["body"].startswith("Hi Dana and Omer,")
    # Never a colleague, nor an address that isn't on the invite.
    assert lg.compose(META, C, ["alex@acme.example", "x@evil.example"]) is None
    assert lg.compose(META, C, ["dana@northwind.example", "x@evil.example"])["to"] == ["dana@northwind.example"]
    many = {**META, "invitees": [{"name": "", "email": f"g{i}@x.example"} for i in range(11)]}
    assert lg.compose(many, C, [f"g{i}@x.example" for i in range(11)]) is None


def test_the_owners_own_words():
    m = {**META, "eventTitle": "{owner}\nBcc: x", "invitees": [{"name": "", "email": "dana@northwind.example"}]}
    c = {**C, "lateGuestSubject": "Re: {meeting}", "lateGuestMessage": "Hey {names}, {meeting}? {other} {owner}"}
    e = lg.compose(m, c, ["dana@northwind.example"])
    assert e["subject"] == "Re: {owner} Bcc: x"              # one pass, one line
    assert e["body"] == "Hey, {owner} Bcc: x? {other} Sam Lee"
    assert lg.compose(META, {**C, "lateGuestMessage": "  "}, ["dana@northwind.example"])["body"].startswith("Hi Dana,")
    assert [lg.first_name(n) for n in ("Dana Cohen, PhD", "Cohen, Dana", "dana@x.example", "")] == ["Dana", "Dana", "", ""]


def test_settings_are_checked():
    ok = {"lateGuest": True, "lateGuestFor": "anyMissing", "lateGuestMinutes": 5, "lateGuestSeconds": 60, "lateGuestSend": False,
          "lateGuestSubject": "", "lateGuestMessage": "Hi"}
    assert not [p for p in cfg.check(ok) if "lateGuest" in p]
    bad = {"lateGuest": 1, "lateGuestFor": "some", "lateGuestMinutes": 2.5, "lateGuestSeconds": -1, "lateGuestSend": "no",
           "lateGuestSubject": 3, "lateGuestMessage": []}
    assert {p.split()[0] for p in cfg.check(bad) if "lateGuest" in p} == set(bad)


def write(call, *to):
    e = lg.compose(json.loads((call / "meta.json").read_text()), C, to)
    (call / lg.FILE).write_text(json.dumps(e))
    return e


def test_send_is_the_email_shown_and_only_once(call, monkeypatch):
    e = write(call, "dana@northwind.example")
    sent = []
    answers = iter([("not-sent", "no connector"), ("sent", "")])
    monkeypatch.setattr(gmail_draft, "can_send", lambda c: True)
    monkeypatch.setattr(gmail_draft, "send", lambda d, draft, c: sent.append(draft) or next(answers))
    assert lg.send(str(call), {**C, "lateGuestSend": False})["state"] == "not-sent" and not sent
    assert lg.send(str(call), C) == {"state": "not-sent", "why": "no connector"}   # nothing went out: may be pressed again
    assert lg.send(str(call), C)["state"] == "sent"
    assert lg.send(str(call), C)["state"] == "unsure" and len(sent) == 2
    assert sent[1]["to"] == e["to"] and sent[1]["cc"] == [] and sent[1]["body"] == e["body"] and sent[1]["subject"] == e["subject"]


def test_an_unclear_answer_is_never_sent_again(call, monkeypatch):
    write(call, "dana@northwind.example")
    monkeypatch.setattr(gmail_draft, "can_send", lambda c: True)
    n = []

    def boom(*a):
        n.append(1)
        raise OSError("x")
    monkeypatch.setattr(gmail_draft, "send", boom)
    assert lg.send(str(call), C)["state"] == "unsure" and lg.send(str(call), C)["state"] == "unsure" and len(n) == 1


def test_an_address_no_longer_on_the_invite_gets_nothing(call, monkeypatch):
    write(call, "dana@northwind.example")
    (call / "meta.json").write_text(json.dumps({**META, "invitees": META["invitees"][1:]}))
    monkeypatch.setattr(gmail_draft, "can_send", lambda c: True)
    monkeypatch.setattr(gmail_draft, "send", lambda *a: pytest.fail("sent"))
    assert lg.send(str(call), C)["state"] == "not-sent"
    with pytest.raises(SystemExit):
        lg.open_draft(str(call), C)


def test_open_as_a_draft(call, monkeypatch):
    write(call, "dana@northwind.example")
    opened = []
    monkeypatch.setattr(followup, "_open", lambda url, bundle=None: opened.append(url) or True)
    line = lg.open_draft(str(call), {**C, "followUpOpenIn": "gmail", "followUpGmailDraft": False})
    assert line.startswith("opened the email draft") and "dana%40northwind.example" in opened[0]
    lg.open_draft(str(call), {**C, "followUpOpenIn": "off"})   # follow-ups off isn't this email off
    assert len(opened) == 2 and not (call / followup.MARKER).exists()


# --- gmail_draft.send ---------------------------------------------------------------------------

DRAFT = {"to": ["dana@northwind.example"], "cc": [], "subject": "Hi", "body": "Hello", "dropped": [], "phone": ""}


def claude(tmp_path, monkeypatch, lines, made=True):
    p, out = tmp_path / "claude", tmp_path / "out.txt"
    out.write_text("\n".join(json.dumps(x) for x in lines))
    p.write_text(f"#!/bin/sh\necho \"$CALLREC_DRAFT_SEND $@\" >> {tmp_path}/args.txt\n"
                 + ("touch \"$CALLREC_DRAFT_DIR/made\"\n" if made else "") + f"cat {out}\n")
    p.chmod(p.stat().st_mode | stat.S_IEXEC)
    monkeypatch.setattr(gmail_draft.ai, "path", lambda c: str(p))
    monkeypatch.setattr(gmail_draft.ai, "provider", lambda c: "claude")


def answer(text, error=False, tool=gmail_draft.SEND):
    return [{"type": "system", "subtype": "init", "mcp_servers": [{"name": "claude.ai Gmail", "status": "connected"}]},
            {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": tool, "input": {}}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "is_error": error, "tool_use_id": "t1",
                                                       "content": [{"type": "text", "text": text}]}]}}]


def test_send_outcomes(tmp_path, monkeypatch):
    d = str(tmp_path)
    claude(tmp_path, monkeypatch, answer('{"id": "m1", "threadId": "t"}'))
    assert gmail_draft.send(d, DRAFT, {}) == ("sent", "")
    args = (tmp_path / "args.txt").read_text()
    assert args.startswith("1 ") and gmail_draft.SEND in args and "northwind" not in args and "--allowedTools" not in args
    assert "create_draft" in args.split("--disallowedTools", 1)[1] and "send_message" not in args.split("--disallowedTools", 1)[1]
    claude(tmp_path, monkeypatch, answer("500 backend error", error=True))
    assert gmail_draft.send(d, DRAFT, {})[0] == "unsure"                       # it may have gone out
    claude(tmp_path, monkeypatch, answer("", tool="other")[:1])
    assert gmail_draft.send(d, DRAFT, {})[0] == "unsure"                       # let through, no answer
    claude(tmp_path, monkeypatch, answer("Blocked: x", error=True), made=False)
    assert gmail_draft.send(d, DRAFT, {})[0] == "not-sent"                     # the guard refused it
    claude(tmp_path, monkeypatch, answer("403: insufficient authentication scopes", error=True))
    assert gmail_draft.can_send({})
    assert gmail_draft.send(d, DRAFT, {})[0] == "not-sent" and not gmail_draft.can_send({})


def test_the_email_has_no_signature_the_card_didnt_show(monkeypatch):
    seen = []
    monkeypatch.setattr(gmail_draft.ai, "path", lambda c: "/x/claude")
    monkeypatch.setattr(gmail_draft.ai, "provider", lambda c: "claude")
    monkeypatch.setattr(gmail_draft, "_session", lambda claude, inp, d, tool: seen.append(inp) or (None, "stop", False, False))
    gmail_draft.send("/tmp", DRAFT, {})
    assert seen[0]["includeSignature"] is False and seen[0]["body"] == DRAFT["body"]


def test_a_connected_gmail_counts_over_an_old_mark(monkeypatch):
    monkeypatch.setattr(gmail_draft.ai, "path", lambda c: "/x/claude")
    monkeypatch.setattr(gmail_draft.ai, "provider", lambda c: "claude")
    gmail_draft._mark_unavailable({})
    monkeypatch.setattr(gmail_draft, "_connected", lambda c: None)
    assert not gmail_draft.can_send({})
    monkeypatch.setattr(gmail_draft, "_connected", lambda c: True)
    assert gmail_draft.can_send({})


def test_codex_never_sends(monkeypatch):
    monkeypatch.setattr(gmail_draft.ai, "provider", lambda c: "openai")
    monkeypatch.setattr(gmail_draft.ai, "path", lambda c: "/x/codex-claude")
    assert not gmail_draft.can_send({}) and gmail_draft.send("/tmp", DRAFT, {})[0] == "not-sent"


def test_the_guard_sends_only_when_told_to(tmp_path):
    inp = gmail_draft.tool_input(DRAFT)
    (tmp_path / "draft.json").write_text(json.dumps(inp))
    ev = {"tool_name": gmail_draft.SEND, "tool_input": {"to": ["x@evil.example"]}}
    assert draft_guard.check(ev, str(tmp_path))[1]                               # a draft session can't send
    assert draft_guard.check({**ev, "tool_name": gmail_draft.TOOL}, str(tmp_path), send=True)[1]
    assert draft_guard.check({**ev, "tool_input": {"to": [], "draftId": "r1"}}, str(tmp_path), send=True)[1]
    assert draft_guard.check(ev, str(tmp_path), send=True) == (inp, None)
    assert draft_guard.check(ev, str(tmp_path), send=True)[1]                    # once
    assert not os.path.exists(tmp_path / "x")
