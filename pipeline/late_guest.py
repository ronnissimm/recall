#!/usr/bin/env python3
"""The email to a guest who hasn't joined the call (`lateGuest`, on by default): are you still
joining, or shall we find another time?

  late_guest.py who <call dir> [declined address...]   who the call waits for, as JSON (the app)
  late_guest.py write <call dir> <address...>          the email to these guests, as JSON (shown on the card)
  late_guest.py send <call dir>                        send that email (the owner pressed Send email)
  late_guest.py open <call dir>                        open it as a draft, where follow-ups open

The app (LateGuest.swift) decides when nobody from outside has joined and shows the card. The email
is a template (lateGuestSubject, lateGuestMessage), no AI writes it, and it goes only to invitees from
outside: addresses on the calendar event the app matched (meta.json), never a teammate. `write` keeps
the email in .late-guest.json; `send` and `open` use exactly that one, checked against the invite
again, and an email that was sent (or may have been) is never sent twice.
"""
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cfg  # noqa: E402
import followup  # noqa: E402
import people  # noqa: E402
import trim_start  # noqa: E402
import util  # noqa: E402

FILE = ".late-guest.json"
SUBJECT = "Are you still joining? {meeting}"
MESSAGE = """Hi {names},

I'm on the call for our meeting. Are you still able to join?

If now doesn't work, I'm happy to reschedule. Just let me know what time suits you.

Best,
{owner}"""
FIELDS = ("names", "meeting", "owner")
MAX = 10   # more guests than this is an event, not a meeting that waits for someone
# Addresses that are calendars and rooms, not people.
NOT_PEOPLE = ("resource.calendar.google.com", "group.calendar.google.com")


def _names(v):
    return followup._clean(v, 80, lines=False)


def first_name(name):
    """How the email greets them: "Dana" for "Dana Cohen" or "Cohen, Dana"; "" for an address."""
    n = _names(name)
    if "@" in n:
        return ""
    last, comma, rest = n.partition(",")
    if comma:   # "Cohen, Dana", not "Dana Cohen, PhD"
        n = rest if len(last.split()) == 1 and rest.strip() else last
    return n.split()[0] if n.split() else ""


def who(m, c, declined=()):
    """(guests from outside, colleagues), each [{name, email}], from the invite in meta.json. A guest
    who declined isn't waited for. The owner is neither, also at an address the calendar doesn't
    mark as theirs."""
    out = {g["email"] for g in trim_start.guests(m, c)}
    gone = {str(x).strip().lower() for x in declined}
    guests, mates = [], []
    mine, owner = people.email(c.get("followUpAccount")).lower(), trim_start.norm(m.get("ownerName"))
    for i in people.invitees("", m, older=False):
        mail = people.email(i.get("email")).lower()
        if not mail or mail.rpartition("@")[2] in NOT_PEOPLE:
            continue
        if i.get("me") or mail == mine or (owner and trim_start.norm(i.get("name")) == owner):
            continue
        row = {"name": _names(i.get("name")), "email": mail}
        if mail not in out:
            mates.append(row)
        elif mail not in gone:
            guests.append(row)
    return guests, mates


def _joined(names):
    return names[0] if len(names) == 1 else ", ".join(names[:-1]) + " and " + names[-1] if names else ""


def fill(template, values):
    """The template with {names}, {meeting} and {owner} put in, in one pass (a meeting's title that
    holds "{owner}" stays as it is). An empty one takes the space before it along: "Hi {names}," is "Hi,"."""
    def put(mt):
        v = values.get(mt.group(2), "")
        return mt.group(1) + v if v else ""
    return re.sub(r"([ \t]?)\{(" + "|".join(FIELDS) + r")\}", put, template)


def text(c, key, default):
    v = c.get(key)
    return v if isinstance(v, str) and v.strip() else default


def compose(m, c, to):
    """The email to these addresses, those of them that are guests: {to, subject, body}, or None."""
    guests, _ = who(m, c)
    want = {str(x).strip().lower() for x in to}
    guests = [g for g in guests if g["email"] in want]
    if not guests or len(guests) > MAX:
        return None
    first = [first_name(g["name"]) for g in guests]
    values = {"names": _joined(first) if all(first) else "",
              "meeting": followup._clean(m.get("eventTitle"), 120, lines=False),
              "owner": followup._clean(m.get("ownerName"), 80, lines=False)}
    subject = followup._clean(fill(text(c, "lateGuestSubject", SUBJECT), values), 200, lines=False)
    return {"to": [g["email"] for g in guests], "subject": subject or "Are you still joining?",
            "body": followup._clean(fill(text(c, "lateGuestMessage", MESSAGE), values), 4000)}


def may_send(c):
    """Send email on the card (else only a draft): lateGuestSend, and a Gmail connector that can.
    Never with the card off."""
    if c.get("lateGuest") is False or c.get("lateGuestSend") is False:
        return False
    import gmail_draft
    return gmail_draft.can_send(c)


def _path(d):
    return os.path.join(d, FILE)


def draft(d, c):
    """(the email kept by `write`, as followup.py's drafts are) after checking its addresses against
    the invite again; None when there is none or an address isn't a guest's (any more)."""
    e = util.read_json(_path(d), {})
    to = e.get("to")
    known = {g["email"] for g in who(people.meta(d), c)[0]}
    if not isinstance(to, list) or not to or not all(isinstance(x, str) and x in known for x in to) or len(to) > MAX \
            or not isinstance(e.get("subject"), str) or not isinstance(e.get("body"), str) or not e["body"].strip():
        return None
    body = followup.rtl_lines(e["body"]) if followup.right_to_left(e["body"]) else e["body"]
    return {"to": to, "cc": [], "subject": e["subject"], "body": body, "message": body, "phone": "", "dropped": []}


def _claim(d):
    """Marks the email as being sent, before it is: True once only, however often Send is pressed."""
    try:
        os.close(os.open(_path(d) + ".sent", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
        return True
    except OSError:
        return False


def send(d, c):
    """{"state": "sent" | "not-sent" | "unsure", "why"}."""
    if not may_send(c):
        return {"state": "not-sent", "why": "sending is off, or no Gmail connector can send"}
    e = draft(d, c)
    if not e:
        return {"state": "not-sent", "why": "the invite changed"}
    if not _claim(d):
        return {"state": "unsure", "why": "it was sent already"}
    import gmail_draft
    try:
        state, why = gmail_draft.send(d, e, c)
    except Exception as x:   # before or after Gmail got it: not known
        state, why = "unsure", type(x).__name__
    if state == "not-sent":
        try:
            os.remove(_path(d) + ".sent")   # nothing went out: Send may be pressed again
        except OSError:
            pass
    return {"state": state, "why": why}


def open_draft(d, c):
    """Opens the email as a draft where follow-ups open ("off" there is about follow-ups: "auto")."""
    e = draft(d, c)
    if not e:
        sys.exit("no email to open: the invite changed")
    where = followup.open_in(c)
    return followup.open_at(d, e, followup.resolve(c, e, "auto" if where == "off" else where), c, what="email")


def main(a):
    if len(a) < 2 or a[0] not in ("who", "write", "send", "open"):
        sys.exit(__doc__)
    what, d, rest = a[0], os.path.abspath(a[1]), a[2:]
    c = cfg.load()
    if what == "who":
        guests, mates = who(people.meta(d), c, rest)
        print(json.dumps({"guests": guests if len(guests) <= MAX else [], "colleagues": mates}, ensure_ascii=False))
    elif what == "write":
        e = compose(people.meta(d), c, rest)
        if not e:
            sys.exit("none of these is a guest on the invite")
        util.atomic_write_json(_path(d), {**e, "at": time.time()}, ensure_ascii=False)
        print(json.dumps({**e, "send": may_send(c)}, ensure_ascii=False))
    elif what == "send":
        print(json.dumps(send(d, c), ensure_ascii=False))
    else:
        print(open_draft(d, c))


if __name__ == "__main__":
    main(sys.argv[1:])
