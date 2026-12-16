#!/usr/bin/env python3
"""Rolling notes: what one call adds to notes that outlive it, whatever the destination.

Set on a folder or apple-notes destination, under "rollingNotes" (deliver.py writes them):

  "rollingNotes": {
    "actionItems": {"title": "Action items",   one note that collects action items from every call
                    "items": "mine"}            "mine" (default): yours, those nobody owns ("(no owner)")
                                                and those whose owner matches no one on the call;
                                                "all": every item, each with whose it is
    "people": {"who": "1:1",                    a note per person you have 1:1s with: a call with exactly
                                                one other person starts or adds to theirs; a group call
                                                adds only to notes that already exist. "everyone": every
                                                call adds to the note of everyone invited, starting one
                                                when needed (calls with at most EVERYONE_MAX others)
               "groupItems": "theirs",          a group call adds the items whose owner is that person;
                                                "all": every item of the call, with whose it is
               "title": "1:1 · {name}"},        a new note's title (default "{name}" with "everyone")
    "newest": "bottom",                         or "top" (a folder only): where each call's block goes
    "heading": "{date} {time} · {title}",       over each block. Fields: {date} (2026-01-02), {time}
                                                (10:30), {weekday} (Fri), {day} (2), {month} (Jan),
                                                {year}, {title}, {type} (the call type), {guest}
    "parts": ["summary", "subjects", "actions"],  what a block holds, in this order ("summary": the
                                                call's one line; only a 1:1 has subjects)
    "labels": {"actionItems": "Action items", "noOwner": "no owner", "groupCall": "From a group call",
               "due": "due"},                   the words the blocks use (in another language, say)
    "checklists": false                         Apple Notes: items as real checklists (notes_shortcut.py)
  }

A 1:1's block holds its one line, subjects and every action item; a group call's block its one line
and the items above. Each block ends with a marker naming the call folder, so a re-run never adds it
twice and a call that stops going to a destination (its type changed) has its blocks taken out.

Who a call was with is the recorder's own word (meta.json's invitees and Contacts card, people.py),
never notes.json's participants: the model read the call, and a guest steers what is said. So no
call starts a note for, or adds to the note of, someone who wasn't invited. Who owns an item is the
model's word (notes.json "owner"), matched only against those invited people and the owner's name.

This module decides what goes where (targets); deliver.py writes it in each destination's form.
"""
import hashlib
import os
import re

PEOPLE_MAX = 20      # people on one call looked at (the app keeps at most 20 invitees)
EVERYONE_MAX = 8     # "everyone": a call with more others than this starts no one's note
ACTION_ITEMS = ("mine", "all")
PEOPLE = ("1:1", "everyone")
GROUP_ITEMS = ("theirs", "all")
NEWEST = ("bottom", "top")
PARTS = ("summary", "subjects", "actions")
LABELS = {"actionItems": "Action items", "noOwner": "no owner", "groupCall": "From a group call", "due": "due"}
FIELDS = ("date", "time", "weekday", "day", "month", "year", "title", "type", "guest")
DEFAULT_HEADING = "{date} {time} · {title}"
NOT_OWNED = re.compile(r"^\s*(unassigned|not assigned|no one|nobody|not known|unknown|n/?a|none|tbd|-+|—|\?+)\s*\.?\s*$", re.I)
CONTROL = re.compile("[\x00-\x1f\x7f\x85\u2028\u2029]")


def _title_ok(t):
    return isinstance(t, str) and t.strip() and len(t) <= 100 and not CONTROL.search(t)


CALL_NOTE = re.compile(r"^\d{4}-\d{2}-\d{2}[ _]")   # how a call's own note's file name starts (deliver.file_name)
NOTE_KEYS = ("actionItems", "people", "newest", "heading", "parts", "labels", "checklists")


def settings(v):
    """A destination's "rollingNotes" object ({} when there is none)."""
    r = v.get("rollingNotes") if isinstance(v, dict) else None
    return r if isinstance(r, dict) else {}


def problem(name, v):
    """What is wrong with a destination's "rollingNotes", in plain words (None when fine)."""
    if "rollingNotes" not in v:
        return None
    w = f"destinations.{name}.rollingNotes"
    r = v["rollingNotes"]
    if not isinstance(r, dict):
        return f"{w} must be an object (like {{\"actionItems\": {{\"title\": \"Action items\"}}}})"
    extra = [k for k in r if k not in NOTE_KEYS]
    if extra:
        return f"{w} has {', '.join(map(repr, extra))}: it can hold {', '.join(NOTE_KEYS)}"
    a = r.get("actionItems")
    if a is not None:
        if not isinstance(a, dict) or any(k not in ("title", "items") for k in a):
            return f"{w}.actionItems must be an object with \"title\" and, if you like, \"items\""
        if not _title_ok(a.get("title")) or CALL_NOTE.match(a["title"].strip()):
            return f"{w}.actionItems.title must be the note's title (like \"Action items\"), not starting with a date"
        if a.get("items") is not None and a.get("items") not in ACTION_ITEMS:
            return f"{w}.actionItems.items must be \"mine\" or \"all\""
    pp = r.get("people")
    if pp is not None:
        if not isinstance(pp, dict) or any(k not in ("who", "groupItems", "title") for k in pp):
            return f"{w}.people must be an object with \"who\" and, if you like, \"groupItems\" and \"title\""
        if pp.get("who") not in PEOPLE:
            return f"{w}.people.who must be \"1:1\" or \"everyone\""
        if pp.get("groupItems") is not None and pp.get("groupItems") not in GROUP_ITEMS:
            return f"{w}.people.groupItems must be \"theirs\" or \"all\""
        pt = pp.get("title")
        if pt is not None and not (_title_ok(pt) and pt.count("{name}") == 1 and not re.search(r"\{(?!name\})|(?<!\{name)\}", pt)):
            return f"{w}.people.title must be a note title holding {{name}} once (like \"1:1 · {{name}}\")"
    if r.get("newest") is not None and r.get("newest") not in NEWEST:
        return f"{w}.newest must be \"bottom\" or \"top\""
    h = r.get("heading")
    if h is not None and not (_title_ok(h) and _fields_ok(h)):
        return (f"{w}.heading must be one line of up to 100 characters; its {{fields}} can be "
                + ", ".join("{" + f + "}" for f in FIELDS))
    bp = r.get("parts")
    if bp is not None and not (isinstance(bp, list) and bp and all(x in PARTS for x in bp) and len(set(bp)) == len(bp)):
        return f"{w}.parts must be a list of {', '.join(PARTS)} (each once)"
    lb = r.get("labels")
    if lb is not None and not (isinstance(lb, dict) and all(k in LABELS and isinstance(x, str) and len(x) <= 60
                                                            and not CONTROL.search(x) for k, x in lb.items())):
        return f"{w}.labels must map {', '.join(LABELS)} to short words"
    if r.get("checklists") is not None and not isinstance(r.get("checklists"), bool):
        return f"{w}.checklists must be true or false"
    if v.get("type") != "apple-notes" and r.get("checklists") is not None:
        return f"{w}.checklists is for Apple Notes (a folder's action items are always - [ ] checkboxes)"
    if v.get("type") == "apple-notes" and r.get("newest") == "top":
        # Notes only adds at the end of a note (Append to Note); anything else rewrites it whole.
        return f"{w}.newest: in Notes each call's block can only go at the bottom (leave it out)"
    return None


def _fields_ok(t):
    """Every {…} in a template is a known field, and no brace stands alone."""
    rest = re.sub(r"\{(" + "|".join(FIELDS) + r")\}", "", t)
    return "{" not in rest and "}" not in rest


def options(v):
    """A destination's rolling-notes settings, with defaults (None for a kind that is off)."""
    r = settings(v)
    a = r.get("actionItems") if isinstance(r.get("actionItems"), dict) else {}
    pp = r.get("people") if isinstance(r.get("people"), dict) else {}
    people = pp.get("who") if pp.get("who") in PEOPLE else None
    lb = r.get("labels") if isinstance(r.get("labels"), dict) else {}
    return {
        "actions_title": a["title"].strip() if _title_ok(a.get("title")) else None,
        "action_items": a.get("items") if a.get("items") in ACTION_ITEMS else "mine",
        "people": people,
        "group_items": pp.get("groupItems") if pp.get("groupItems") in GROUP_ITEMS else "theirs",
        "person_title": pp["title"].strip() if _title_ok(pp.get("title")) and "{name}" in pp["title"]
                        else ("{name}" if people == "everyone" else "1:1 · {name}"),
        "newest": r.get("newest") if r.get("newest") in NEWEST else "bottom",
        "heading": r["heading"].strip() if _title_ok(r.get("heading")) and _fields_ok(r["heading"]) else DEFAULT_HEADING,
        "parts": [x for x in r["parts"] if x in PARTS] if isinstance(r.get("parts"), list) else list(PARTS),
        "labels": {**LABELS, **{k: x for k, x in lb.items() if k in LABELS and isinstance(x, str)}},
        "checklists": r.get("checklists") is True,
    }


MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
DAYS = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")


def heading(p, o):
    """A block's heading from the destination's template (options()["heading"]): the call's own local
    date and time (as meta.json wrote them), its title, type and guest, each as one plain line."""
    import datetime
    s = p.get("started_at") or ""
    f = {"date": s[:10], "time": s[11:16], "weekday": "", "day": "", "month": "", "year": s[:4],
         "title": _plain(p.get("title"), 300), "type": _plain(p.get("call_type"), 60), "guest": _plain(p.get("guest"), 300)}
    try:
        t = datetime.date.fromisoformat(s[:10])
        f.update(weekday=DAYS[t.weekday()], day=str(t.day), month=MONTHS[t.month - 1])
    except ValueError:
        pass
    out = re.sub(r"\{(" + "|".join(FIELDS) + r")\}", lambda m: f[m.group(1)], o["heading"])
    # A field left empty leaves no stray separator at either end.
    return re.sub(r"\s+", " ", out).strip(" ·-—|,:") or f["title"] or "Call"


def on(v):
    o = options(v)
    return bool(o["actions_title"] or o["people"])


# ---------------------------------------------------------------- markers

ACTIONS_MARK = "Call Recorder: [action items f03a8741d620c815]"


def person_marker(key, scope=""):
    """The line that tells a person's note apart: a hash of their address (or "tel:<digits>"), so the
    note never shows the address and the same person finds the same note. The hash is a word no other
    note has (Shortcuts' search goes by words). `scope`: where the destination keeps its notes, when
    another of its kind could hold the same person's (deliver.notes_scope)."""
    k = key.strip().lower() + ("\n" + scope if scope else "")
    return "Call Recorder: [person " + hashlib.sha256(k.encode()).hexdigest()[:16] + "]"


def actions_marker(scope=""):
    """The action-items note's line: ACTIONS_MARK, or one of its own for `scope`."""
    if not scope:
        return ACTIONS_MARK
    return "Call Recorder: [action items " + hashlib.sha256(("actions\n" + scope).encode()).hexdigest()[:16] + "]"


def entry_marker(d):
    """The line that ends one call's block in a rolling note. Never a call note's marker: that ends
    with "[<folder>]", this with "[entry <folder>]"."""
    return "Call Recorder: [entry " + re.sub(r"[^\w.-]", "_", os.path.basename(d))[:120] + "]"


# ---------------------------------------------------------------- people

def _plain(v, n=100):
    """A name as one plain line."""
    return re.sub(r"\s+", " ", re.sub(r"[\x00-\x1f\x7f]", " ", v)).strip()[:n] if isinstance(v, str) else ""


def _person(name, address):
    """What to call someone on the invite: their name, or one made from their address when the invite
    has none or only repeats an address ("dana.cohen@example.com" → "Dana Cohen")."""
    name = _plain(name)
    if name and "@" not in name:
        return name
    words = re.sub(r"[._+\d-]+", " ", address.split("@")[0]).split()
    return " ".join(w.capitalize() for w in words) or address.split("@")[0]


def call_people(c, d):
    """The people on the call besides the owner, as the recorder knows them: [(key, name)], one per
    invited address and one for the Contacts card (key: its first address, else "tel:<digits>").
    The owner's own address (followUpAccount) is never one. Nothing a session wrote counts."""
    import deliver
    import people as who
    m = who.meta(d)
    own = who.email(c.get("followUpAccount") if isinstance(c.get("followUpAccount"), str) else "").lower()
    card = who.card(m)
    cmails = sorted({e.lower() for e in (who.email(x) for x in who.rows_of(card.get("emails"))) if e} - {own})
    phones = []
    for p in who.rows_of(card.get("phones")):
        digits = re.sub(r"\D", "", p)
        if 7 <= len(digits) <= 15 and digits not in phones:
            phones.append(digits)
    out, seen, card_name = [], set(), _plain(card.get("name"))
    card_name = "" if "@" in card_name else card_name
    for a in who.invitees(d, m, older=False):
        e = who.email(a.get("email")).lower()
        if not e or e == own or e in seen:
            continue
        seen.add(e)
        if e in cmails:
            card_name = card_name or _person(a.get("name"), e)
            continue
        out.append((e, _person(a.get("name"), e)))
    keys = cmails + ["tel:" + p for p in phones]
    if keys and not cmails and card_name and any(deliver._name_key(n) == deliver._name_key(card_name) for _, n in out):
        keys = []   # a phone-only card of someone on the invite (by the same name): the same person
    if keys:
        out.append((keys[0], card_name or (_person("", cmails[0]) if cmails else "+" + phones[0])))
    return out[:PEOPLE_MAX]


def whose(owner, me, people):
    """Whose an action item is, from its "owner" text: "me" (the recorder's owner), "none" (nobody's),
    one of `people`'s keys, or None (someone else, or a first name more than one person has)."""
    import deliver
    o = deliver._name_key(owner) if isinstance(owner, str) else ""
    if not o or NOT_OWNED.match(o) or deliver.UNKNOWN.match(o):
        return "none"
    named = [("me", deliver._name_key(me))] + [(k, deliver._name_key(n)) for k, n in people]
    named = [(k, n) for k, n in named if n]
    full = [k for k, n in named if n == o]
    if full:
        return full[0] if len(set(full)) == 1 else None
    if " " not in o:
        first = {k for k, n in named if n.split()[0] == o}
        if len(first) == 1:
            return first.pop()
    return None


# ---------------------------------------------------------------- what goes where

# A block is made of rows, (kind, text, words after it): kind "text", "small", "bold", "bullet" or
# "todo" (an action item). deliver.py writes them as HTML (Notes), Markdown for Notes' shortcut, or
# Markdown in a folder.

def _item(x, tail="", word="due"):
    import deliver
    due = deliver._s(x.get("due"), 100)
    return ("todo", deliver._s(x.get("text"), 1000), ((f" ({word} {due})" if word else f" ({due})") if due else "") + tail)


def targets(c, d, v, p, scope=""):
    """What this call adds to the rolling notes: [{"mark", "make" (start it when missing), "title"
    (a new note's), "kind" ("actions" or "person"), "head" (the block's heading), "rows"}]."""
    import build_prompt
    import deliver
    _s = deliver._s
    o = options(v)
    actions = [x for x in p["actions"] if _s(x.get("text"))]
    # Who was on the call, also for the action-items note alone: an item clearly someone else's
    # (an invited person's) stays out of "mine".
    people = call_people(c, d) if o["people"] or o["actions_title"] else []
    names = dict(people)
    me = p["owner"] or build_prompt.owner_name(c.get("ownerName"))   # meta.json's, else the settings'
    owned = [(x, whose(x.get("owner"), me, people)) for x in actions]

    lb, parts, head = o["labels"], o["parts"], heading(p, o)
    no_owner = f" ({lb['noOwner']})" if lb["noOwner"] else ""

    def item(x, tail=""):
        return _item(x, tail, lb["due"])

    def by(x, k):
        if k == "none":
            return no_owner
        return " — " + ((me or "you") if k == "me" else names.get(k) or _plain(x.get("owner")) or "someone")

    out = []
    if o["actions_title"]:
        if o["action_items"] == "all":
            rows = [item(x, by(x, k)) for x, k in owned]
        else:
            # Yours, nobody's, and those whose owner matches no one on the call ("Ron and Dana", "the
            # team", a first name two people have): never dropped for want of a clean name.
            rows = [item(x, "" if k == "me" else no_owner if k == "none" else by(x, k))
                    for x, k in owned if k in ("me", "none", None)]
        if rows:
            out.append({"mark": actions_marker(scope), "make": True, "title": o["actions_title"], "kind": "actions",
                        "head": head, "rows": rows})
    if not o["people"] or not people:
        return out
    one_line = [("text", _s(p["one_line"], 1000), "")] if _s(p["one_line"]) and "summary" in parts else []

    def ordered(got):   # the block's parts in the destination's order
        return [r for part in parts for r in got.get(part, [])]

    def title(name):
        return o["person_title"].replace("{name}", name)

    if len(people) == 1:
        key, name = people[0]
        subjects = [("bullet", _s(x.get("title"), 300), ": " + _s(x.get("detail"), 500) if _s(x.get("detail")) else "")
                    for x in p["subjects"] if _s(x.get("title"))]
        items = [item(x, by(x, k)) for x, k in owned]
        label = [("bold", lb["actionItems"], "")] if lb["actionItems"] else []
        rows = ordered({"summary": one_line, "subjects": subjects, "actions": label + items if items else []})
        if rows:
            out.append({"mark": person_marker(key, scope), "make": True, "title": title(name), "kind": "person",
                        "head": head, "rows": rows})
        return out
    make = o["people"] == "everyone" and len(people) <= EVERYONE_MAX
    for key, name in people:
        if "actions" not in parts:
            items = []
        elif o["group_items"] == "all":
            items = [item(x, by(x, k)) for x, k in owned]
        else:
            items = [item(x) for x, k in owned if k == key]
        if not items and not (make and one_line):
            continue   # nothing of theirs: their note is left alone
        small = [("small", lb["groupCall"], "")] if lb["groupCall"] else []
        out.append({"mark": person_marker(key, scope), "make": make, "title": title(name), "kind": "person", "head": head,
                    "rows": small + ordered({"summary": one_line, "actions": items})})
    return out
