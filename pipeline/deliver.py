#!/usr/bin/env python3
"""Deliver a filed call's notes to the owner's other destinations (settings: destinations).

  deliver.py <call dir>     deliver to every destination this call's type goes to; exit 0 when
                            nothing is left to try (or there are none), 21 when one failed and is
                            tried again later
  deliver.py <call dir> --again   the same, also trying again those that failed for good
  deliver.py name-transcript <call dir>   write the names in speakers.json into transcript.md
  deliver.py owed           exit 0 when the settings name any destination (process.sh)
  deliver.py check-config   print each problem with the destinations settings (exit 1 if any)

Notion is filed by the filing session under notion_guard.py. Everything else is delivered here, by
the recorder itself, after the sessions have finished: from the files they wrote in the call
folder (result.json, summary.md, feedback.md, notes.json, moments.json) and meta.json. The model
never gets a tool for these places, and which places a call goes to is decided by its type and the
settings (build_prompt.routing), never by anything in the call. So nothing a guest says or shows
can send the notes anywhere else.

Destination types:
  folder   {"type": "folder", "path": "~/Obsidian/Work/Calls", "include": ["summary", "feedback"]}
           One Markdown note per call, with YAML front matter (Obsidian, Logseq, iA Writer, a
           synced folder, a git repository of notes). A re-run rewrites the same note.
  webhook  {"type": "webhook", "url": "https://…", "include": ["summary", "feedback"], "auth": "signature"}
           One JSON POST per call (Zapier, Make, n8n, your own server). https only (http only to
           this Mac). The secret, if any, is a Keychain item named "CallRecorder: <name>"; "auth":
           "signature" (default) sends an HMAC-SHA256 of the body, "bearer" sends it as a token.
  apple-notes {"type": "apple-notes", "folder": "Calls", "account": "iCloud", "include": ["summary", "feedback"]}
           One note per call in the Notes app, through AppleScript (osascript): in that folder ("Work/Calls"
           for a folder inside another; made when missing; default "Calls") of that account (default:
           Notes' default account). A re-run rewrites the same note. macOS asks once to let Call Recorder
           control Notes. The note is plain formatted text: no links or anything that loads; the key
           screenshots, if any, are inside the note itself (data: pictures, never an address).

A folder or apple-notes destination can also keep rolling notes ("rollingNotes", rollup.py): one note
collecting action items and one per person, each call adding a block. In a
folder they are "<title>.md" and "People/<title>.md"; in Notes, notes in the same Notes folder.

include: what goes besides the participants, subjects, action items and follow-ups: "summary"
(summary.md), "feedback" (feedback.md and moments.json, where the call got coaching), "transcript"
(transcript.md), "screens" (the key screenshots, keyframes.py: a slide, a demo, a chart shown on the
call, when keyFrames is on; beside a folder note, inside an Apple Note, in a webhook's JSON).
Default: summary, feedback and screens (a webhook: summary and feedback; "screens" only when its
include names it). Audio and video themselves never leave the Mac.

A webhook that answers 4xx (other than 408 and 429) refused the call itself: sending the same
thing again gets the same answer, so it is recorded as failed for good ("final": true) and not
tried again until its settings (or its Keychain secret) change or `--again` is used.

State, in the call folder (dot files: the sessions can't write them): .delivered.json (per
destination: ok, link, where, when, error, final) and .deliver-pending (while one is still owed:
process.sh makes it before .filed, and it goes once nothing is left to try).
"""
import datetime
import hashlib
import hmac
import json
import os
import re
import subprocess
import stat
import sys
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import util  # noqa: E402
import rollup  # noqa: E402
import voice_lines  # noqa: E402

TYPES = ("folder", "webhook", "apple-notes")
INCLUDE = ("summary", "feedback", "transcript", "screens")
DEFAULT_INCLUDE = ("summary", "feedback", "screens")
# A webhook gets the screenshots only when its include asks: they make its body several MB, and
# its receiver is someone else's server.
WEBHOOK_INCLUDE = ("summary", "feedback")
NAME = re.compile(r"^[A-Za-z0-9_-]{1,40}$")
STATE = ".delivered.json"
PENDING = ".deliver-pending"
# A destination with "when": "ask" gets a call only once the owner says so (Filing.swift's card):
# deliver.py lists the ones waiting in SEND_ASK, the app writes the answers (name → true/false) in
# SEND_ANSWERS. No answer in a day is "no".
SEND_ASK = ".send-ask.json"
SEND_ANSWERS = ".send-answers.json"
EXIT_FAILED = 21
TIMEOUT = 20
RUN_LIMIT = 900   # s: one run of deliver.py, every destination together
LOOPBACK = ("localhost", "127.0.0.1", "::1")
NAME_BYTES = 200   # a note's file name in UTF-8 (file systems stop at 255; room left for " (2)")
# Characters that change the direction text is shown in: in a file name they can make
# "…gpj.exe" read as "…exe.jpg", and no title needs them.
BIDI = re.compile("[\u202a-\u202e\u2066-\u2069\u200e\u200f]")


class Permanent(RuntimeError):
    """A destination refused this call in a way that trying again won't change."""


# ---------------------------------------------------------------- settings

def problem(name, v):
    """What is wrong with one destination's settings, in plain words (None when it is fine)."""
    if not isinstance(v, dict):
        return f"destinations.{name} must be an object with a \"type\" ({' or '.join(TYPES)})"
    t = v.get("type")
    if t not in TYPES:
        return f"destinations.{name}.type must be one of {', '.join(TYPES)}"
    inc = v.get("include")
    if inc is not None and not (isinstance(inc, list) and all(x in INCLUDE for x in inc)):
        return f"destinations.{name}.include must be a list of {', '.join(INCLUDE)}"
    if v.get("when", "every") not in ("every", "ask"):
        return f"destinations.{name}.when must be \"every\" (every call) or \"ask\" (ask every time)"
    if "shared" in v and not isinstance(v["shared"], bool):
        return f"destinations.{name}.shared must be true (others can read it) or false"
    if t == "folder":
        p = v.get("path")
        if not isinstance(p, str) or not p.strip():
            return f"destinations.{name}.path must be the folder the notes go in (like \"~/Obsidian/Work/Calls\")"
        if not os.path.isabs(os.path.expanduser(p.strip())):
            return f"destinations.{name}.path must be a full path (starting with / or ~)"
    if t == "webhook":
        u = v.get("url")
        if not isinstance(u, str) or not webhook_url(u):
            return f"destinations.{name}.url must be an https:// address (http:// only to localhost)"
        if v.get("auth", "signature") not in ("signature", "bearer"):
            return f"destinations.{name}.auth must be \"signature\" or \"bearer\""
    if t == "apple-notes":
        f, a = v.get("folder"), v.get("account")
        if f is not None and notes_folder(f) is None:
            return f"destinations.{name}.folder must be a Notes folder's name (like \"Calls\", or \"Work/Calls\" for one inside another)"
        if a is not None and not (isinstance(a, str) and a.strip() and len(a) <= 100 and not CONTROL.search(a)):
            return f"destinations.{name}.account must be the name of an account in Notes (like \"iCloud\"), or left out for the default"
    if t in ("folder", "apple-notes"):
        return rollup.problem(name, v)
    if "rollingNotes" in v:
        return f"destinations.{name}.rollingNotes is for a folder or Apple Notes, not a {t}"
    return None


def configured(c):
    """The well-formed destinations in the settings: name → settings. Names that clash with a
    Notion place are left out (cfg.check reports them)."""
    import build_prompt
    d = c.get("destinations")
    nd = c.get("notionDatabases") if isinstance(c.get("notionDatabases"), dict) else {}
    if not isinstance(d, dict):
        return {}
    return {k: v for k, v in d.items() if isinstance(k, str) and NAME.match(k) and k not in build_prompt.PLACES
            and k not in nd and problem(k, v) is None}


def check(c):
    """Problems with the destinations settings (cfg.check adds these to its own)."""
    import build_prompt
    d = c.get("destinations")
    if d is None:
        return []
    if not isinstance(d, dict):
        return ["destinations must be an object of name → destination"]
    nd = c.get("notionDatabases") if isinstance(c.get("notionDatabases"), dict) else {}
    out = []
    for k, v in d.items():
        if not (isinstance(k, str) and NAME.match(k)) or k in build_prompt.PLACES:
            out.append(f"destinations: {k!r} must be a short name (letters, digits, - or _) other than {', '.join(build_prompt.PLACES)}")
        elif k in nd:
            out.append(f"destinations: {k!r} is also the name of a Notion database in notionDatabases: use another name")
        p = problem(k, v)
        if p:
            out.append(p)
    return out


CONTROL = re.compile(r"[\x00-\x1f\x7f]")


def notes_folder(f):
    """The Notes folder path as its parts ("Work/Calls" → ["Work", "Calls"]), None when it isn't one."""
    if not isinstance(f, str) or CONTROL.search(f) or len(f) > 300:
        return None
    parts = [x.strip() for x in f.split("/")]
    if not parts or any(not x or len(x) > 100 for x in parts) or len(parts) > 5:
        return None
    return parts


def notes_folder_of(v):
    """An apple-notes destination's folder as its parts (default "Calls")."""
    f = v.get("folder")
    return notes_folder("Calls" if f is None else f) or ["Calls"]


def webhook_url(u):
    """`u` if it is an address a call's notes may be posted to: https, or http to this Mac."""
    if not isinstance(u, str) or re.search(r"[\s\x00-\x1f\x7f]", u.strip()):
        return ""   # a space or control character: never a real address, and http.client would choke on it
    try:
        p = urllib.parse.urlsplit(u.strip())
        p.port
    except ValueError:
        return ""
    if p.username or p.password or not p.hostname:
        return ""
    if p.scheme == "https" or (p.scheme == "http" and p.hostname in LOOPBACK):
        return u.strip()
    return ""


def includes(v):
    inc = v.get("include")
    if isinstance(inc, list):
        return tuple(inc)
    return WEBHOOK_INCLUDE if v.get("type") == "webhook" else DEFAULT_INCLUDE


# ---------------------------------------------------------------- the call

def _json(d, name):
    return util.read_json(os.path.join(d, name), None, (dict, list))


def _text(d, name, limit=2_000_000):
    try:
        with open(os.path.join(d, name), encoding="utf-8", errors="replace") as f:
            return f.read(limit)
    except OSError:
        return ""


def _s(v, n=500):
    return v.strip()[:n] if isinstance(v, str) else ""


def _by_type(table, t):
    """A call type's entry, matched as session_settings.result_problem does (letter case and
    spaces aside), so "Sales" goes where "sales" goes."""
    if t in table:
        return table[t]
    key = t.strip().casefold()
    return next((v for k, v in table.items() if k.casefold() == key), None)


def due(c, d):
    """(call type, the destinations this filed call goes to: name → settings). None when the call
    isn't filed or doesn't leave the Mac (empty, personal unless the owner sent personal calls
    somewhere, not yet decided)."""
    import build_prompt
    if not os.path.exists(os.path.join(d, ".filed")):
        return None
    r = _json(d, "result.json")
    if not isinstance(r, dict):
        return None
    t = r.get("call_type")
    if t == "empty" or not isinstance(t, str):
        return None
    if r.get("filed") is not True and r.get("local") is not True:
        return None
    route = build_prompt.routing(c, d, hold=False)
    if t.strip().casefold() == "personal" and build_prompt.personal_kept(route):
        return None
    names = _by_type(route["dest"], t)
    if names is None:   # a type the settings don't name (the model's own word): where the default goes
        names = route["dest_default"]
    dests = route["destinations"]
    return t, {n: dests[n] for n in names if n in dests}


def call_id(m, r):
    """What another Mac's delivery of the same call shares (the Notion ID line's parts)."""
    import build_prompt
    key = build_prompt.call_key(m)
    return {"meeting": "" if key == "none" else key, "started_at": _s(m.get("startedAt"), 40),
            "ended_at": _s(m.get("endedAt"), 40)}


def sharing(c, d, t):
    """Who the call was for, as the routing says: "shared" (the team), "private" (the owner only),
    "local" (no Notion), or the name of another Notion database. After an "ask" answer, that answer."""
    import build_prompt
    route = build_prompt.routing(c, d, hold=False)
    return (_by_type(route["place"], t) if isinstance(t, str) else None) or route["place_default"]


TURN = re.compile(r"^(\[\d+:\d+(?::\d+)?\] \*\*)(.+?)(:\*\* )")
UNKNOWN = re.compile(r"^\s*(not known|unknown|n/?a|none|-+|—|\?+)\s*\.?\s*$", re.I)
UNKNOWN_BRACKET = re.compile(r"\s*\((?:not known|unknown|n/?a)\)", re.I)


def speaker_names(d):
    """The names the sessions worked out for the transcript's voices (speakers.json: label → name),
    as plain one-line text, with the owner's own fixes over them (util.SPEAKER_FIXES). The same map
    review.py shows the transcript with."""
    v = _json(d, "speakers.json")
    out = {}
    for k, name in (v.items() if isinstance(v, dict) else []):
        if isinstance(k, str) and isinstance(name, str):
            name = re.sub(r"[\x00-\x1f\x7f*`\[\]<>|]", " ", name)
            name = re.sub(r"\s+", " ", name).strip()[:80]
            if name and name != k:
                out[k] = name
    return util.with_fixes(out, d)


def named_transcript(text, names):
    """transcript.md with each turn's label replaced by its name ("Other side" → "Dana Cohen"), in
    the turn lines and in the "Speakers:" line at the top. Nothing else in a line is touched."""
    if not names or not text:
        return text
    out = []
    for i, line in enumerate(text.split("\n")):
        m = TURN.match(line)
        if m and m.group(2) in names:
            line = m.group(1) + names[m.group(2)] + m.group(3) + line[m.end():]
        elif i < 6 and line.startswith("Speakers: ") and ". " in line:
            head, rest = line[len("Speakers: "):].split(". ", 1)
            line = "Speakers: " + ", ".join(dict.fromkeys(names.get(x, x) for x in head.split(", "))) + ". " + rest
        out.append(line)
    return "\n".join(out)


def name_transcript(d):
    """Writes the names the sessions worked out (speakers.json) into the call folder's transcript.md
    itself, so the file reads "Dana Cohen" where it said "Other side" or "Speaker 2". Every page
    made from it already showed the names; a call kept on this Mac (personal, local) has no page,
    and its transcript.md was the only one there is. transcript.json keeps the voice labels (the
    review page and learning read those), and so does util.LABELS_MD, the file as it was (a rejoin
    or filing again starts from it). True when the file changed."""
    path = os.path.join(d, "transcript.md")
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    import cfg
    owner = " ".join(str(cfg.load().get("ownerName") or "").split()).casefold()
    # Only the labels transcribe.py gives voices it couldn't name, and never the owner's name for
    # one: the file is the call's own record, and speakers.json is what a session wrote.
    names = {k: v for k, v in speaker_names(d).items()
             if (k == "Other side" or voice_lines.unnamed(k)) and v.casefold() != owner
             and v != "Other side" and not voice_lines.unnamed(v)}
    # The owner's own fixes stand as given (their own name, or a voice print's name put right).
    fixes = util.speaker_fixes(d)
    names = {k: v for k, v in names.items() if k not in fixes}
    names.update({k: v for k, v in fixes.items() if v != k})
    def read(p):
        with open(p, "rb") as f:
            return f.read().decode("utf-8")   # whole and exact: never a cut or mended copy written back
    src = util.labelled_transcript(d)
    try:
        text, now = read(src), read(path)
    except (OSError, UnicodeDecodeError):
        return False
    named = named_transcript(text, names)   # with no names left: the labelled file back
    if not text or named == now:
        return False
    labels = os.path.join(d, util.LABELS_MD)
    if src == path:
        if os.path.islink(labels):
            os.remove(labels)
        util.atomic_write_bytes(labels, text.encode(), mode=0o600)   # first: never names without it
    util.atomic_write_bytes(path, named.encode(), mode=0o600)
    return True


def _name_key(v):
    """A name as compared: NFC, white space collapsed, case aside."""
    return " ".join(unicodedata.normalize("NFC", v).split()).casefold()


def participants(rows, owner, emails=()):
    """notes.json's participants, tidied: a field the model filled with "not known" is empty, and
    the recorder's owner is never an unknown: their name is the settings' own, and "not known" in
    their notes goes too. (prompt.md asks for this; here it holds whatever the model wrote.)
    A row named by the owner's first name alone is the owner only when no row has their full name
    and it carries no email but the owner's (`emails`): a guest who shares the first name stays a guest.
    `owner` is the setting as written: the sessions were told its cleaned form (owner_name: "Dana
    Levi." is "Dana Levi"), so a row with either is the owner, and the owner's row says the cleaned one."""
    import build_prompt
    shown = build_prompt.owner_name(owner, owner)
    fulls = {_name_key(owner), _name_key(shown)} - {""}
    first = (_name_key(shown).split() or [""])[0]
    mine_addr = {e.strip().lower() for e in emails if isinstance(e, str) and e.strip()}
    named = lambda x: _name_key(_s(x.get("name"), 200))   # noqa: E731
    has_full = bool(fulls) and any(named(x) in fulls for x in rows)
    out = []
    for x in rows:
        x = dict(x)
        for k in ("role", "email", "phone", "notes"):
            if isinstance(x.get(k), str) and UNKNOWN.match(x[k]):
                x[k] = ""
        name, email = named(x), _s(x.get("email"), 300).strip().lower()
        mine = bool(fulls) and (name in fulls or (name == first and not has_full and (not email or email in mine_addr)))
        if isinstance(x.get("name"), str):
            x["name"] = shown if mine else UNKNOWN_BRACKET.sub("", x["name"]).strip()
        if mine:
            x["owner"] = True
        out.append(x)
    return out


def known_participants(md):
    """summary.md without "(not known)" after a name on its `Participants:` line."""
    return re.sub(r"(?m)^(\**Participants:\**.*)$", lambda m: UNKNOWN_BRACKET.sub("", m.group(1)), md)


def screens(c, d, include):
    """The key screenshots for a destination: [(entry, path)], none unless it includes "screens"
    and keyFrames is on. Made from the recording here when the filing didn't (keyframes.py)."""
    import keyframes
    if "screens" not in include or not keyframes.enabled(c):
        return []
    try:
        return keyframes.render_all(d)
    except Exception as e:   # never what stops the notes going out
        print(f"key screenshots left out: {type(e).__name__}", file=sys.stderr)
        return []


def clock(t):
    t = int(t)
    return f"{t // 3600}:{(t % 3600) // 60:02d}:{t % 60:02d}" if t >= 3600 else f"{t // 60:02d}:{t % 60:02d}"


def payload(c, d, include, event="call.filed", pictures=False):
    """The call as one JSON object: what a webhook gets, and what a folder note is made from.
    `pictures`: each key screenshot's JPEG too (base64), for a webhook."""
    import build_prompt
    import cfg
    m = _json(d, "meta.json") or {}
    r = _json(d, "result.json") or {}
    n = _json(d, "notes.json")
    n = n if isinstance(n, dict) else {}
    call = _json(d, "call.json")
    call = call if isinstance(call, dict) else {}

    # What the session should have kept out of the notes, as a check: any line still quoting one goes.
    gone = [" ".join(str(x.get("quote", "")).split()).casefold() for x in util.left_out_remarks(d, c)]
    gone = [q for q in gone if len(q) >= 12]

    def items(k):
        v = n.get(k)
        return [x for x in v if isinstance(x, dict) and not quoting(x, gone)][:200] if isinstance(v, list) else []

    out = {
        "version": 1,
        "event": event,
        "call_id": call_id(m, r),
        "ical_uid": _s(call.get("ical_uid"), 300),
        "mac": cfg.mac_number(),
        # The name the sessions were told (owner_name), so it matches the owner's participant row.
        "owner": build_prompt.owner_name(_s(m.get("ownerName"), 100), _s(m.get("ownerName"), 100)),
        "call_type": _s(r.get("call_type"), 60),
        # Who it was for: a receiver can keep a "private" call out of what teammates see.
        "sharing": sharing(c, d, r.get("call_type")),
        "title": _s(r.get("title"), 300) or _s(util.meta_title(m, ""), 300) or os.path.basename(d),
        "guest": _s(r.get("guest"), 300),
        "one_line": _s(r.get("one_line"), 1000),
        "started_at": _s(m.get("startedAt"), 40),
        "ended_at": _s(m.get("endedAt"), 40),
        "time_zone": _s(m.get("timeZone"), 60),
        "app": _s(m.get("app"), 100),
        "folder": d,
        "notion_url": _s(r.get("notion_url"), 500) if r.get("filed") is True else "",
        "participants": participants(items("participants"), _s(m.get("ownerName"), 100), [c.get("followUpAccount")]),
        "subjects": items("subjects"),
        "actions": items("actions"),
        "followups": items("followups"),
    }
    if "summary" in include:
        out["summary_md"] = without_quotes(known_participants(_text(d, "summary.md")), gone)
    if "feedback" in include and str(r.get("call_type") or "").strip().casefold() != "personal":
        # Personal calls get no coaching: none travels with one (an analysis that took it for a
        # work call, or a call changed to personal afterwards, can leave these files behind).
        out["feedback_md"] = without_quotes(_text(d, "feedback.md"), gone)
        mo = _json(d, "moments.json")
        out["moments"] = [x for x in mo if isinstance(x, dict) and not quoting(x, gone)][:200] if isinstance(mo, list) else []
    shots = screens(c, d, include)
    if shots:
        import base64
        out["screens"] = []
        for x, path in shots:
            row = {"time": clock(x["t"]), "t": x["t"], "caption": x["caption"], "kind": x["kind"], "file": path}
            if pictures:
                try:
                    with open(path, "rb") as f:
                        row["jpeg_base64"] = base64.b64encode(f.read()).decode()
                except OSError:
                    row["jpeg_omitted"] = True
            out["screens"].append(row)
    if "transcript" in include:
        # From the labelled file: once name-transcript has run, transcript.md holds names already.
        kept = leave_out(named_transcript(_text(d, os.path.basename(util.labelled_transcript(d))), speaker_names(d)),
                         util.left_out_remarks(d, c))
        if kept is None:
            print("a personal remark left out couldn't be found in the transcript: it isn't sent", file=sys.stderr)
        else:
            out["transcript_md"] = mark_screens(kept, out.get("screens", []))
    return out


TURN_TIME = re.compile(r"^\[(\d+):(\d+)(?::(\d+))?\] ")


def quoting(item, quotes):
    """A notes item (a dict of texts) that still quotes a remark left out."""
    return bool(quotes) and any(q in " ".join(str(v).split()).casefold() for v in item.values() if isinstance(v, str) for q in quotes)


def without_quotes(text, quotes):
    """`text` without the lines that still quote a remark left out (util.left_out_remarks)."""
    if not quotes or not text:
        return text
    return "\n".join(l for l in text.split("\n") if not any(q in " ".join(l.split()).casefold() for q in quotes))


def _plain(t):
    """Letters and digits only, lower case: a quote the model tidied still matches."""
    return re.sub(r"[\W_]+", "", t.casefold())


def _secs(t):
    p = [int(x) for x in t.split(":")]
    return p[0] * 3600 + p[1] * 60 + p[2] if len(p) == 3 else p[0] * 60 + p[1]


def leave_out(text, remarks):
    """The transcript with the words of each remark's turn replaced by "[left out]" (`remarks`: the
    ones the owner left out, util.left_out_remarks; "t" "12:03", "quote"). The turn within half a
    minute of its time that holds the quote's first words; else the turn its time falls in. The
    speaker and time stay."""
    if not remarks or not text:
        return text
    lines = text.split("\n")
    starts = []   # (seconds, line index) of each turn
    for i, line in enumerate(lines):
        m = TURN_TIME.match(line)
        if m:
            starts.append((_secs(line[1:m.end() - 2]), i))
    hit = set()
    for x in remarks:
        t = x.get("t") if isinstance(x.get("t"), str) else ""
        s = _secs(t.strip()) if re.fullmatch(r"\d{1,3}:\d{2}(:\d{2})?", t.strip()) else None
        words = _plain(" ".join(str(x.get("quote", "")).split()[:5]))
        turns = [i for _, i in starts if words and words in _plain(lines[i])]
        near = [i for at, i in starts if i in turns and (s is None or abs(at - s) <= 30)]
        if near or turns:
            hit.update(near or turns[:1])
        elif s is not None and [i for at, i in starts if at <= s]:
            hit.add([i for at, i in starts if at <= s][-1])
        else:
            return None   # can't be placed: no transcript goes, rather than one that may hold it
    for i in hit:
        line = lines[i]
        m = TURN.match(line) or TURN_TIME.match(line)
        lines[i] = line[:m.end()] + "[left out]"
    return "\n".join(lines)


def mark_screens(text, shots):
    """The transcript with a line for each key screenshot, before the first turn at or after its
    time: "📷 Screenshot (12:30): <caption>"."""
    if not shots or not text:
        return text
    todo = sorted(shots, key=lambda x: x["t"])
    out = []
    for line in text.split("\n"):
        m = TURN_TIME.match(line)
        if m and todo:
            a, b, c3 = m.groups()
            t = int(a) * 3600 + int(b) * 60 + int(c3) if c3 is not None else int(a) * 60 + int(b)
            while todo and todo[0]["t"] <= t:
                x = todo.pop(0)
                out += [f"📷 Screenshot ({x['time']}): {x['caption']}", ""]
        out.append(line)
    for x in todo:
        out += ["", f"📷 Screenshot ({x['time']}): {x['caption']}"]
    return "\n".join(out)


# ---------------------------------------------------------------- folder

# The notes were written by a model that read the call: in a note app they must not load anything
# from the internet when opened (an image or embed would tell a guest's server the note was read,
# with whatever it put in the address). Images become plain links; HTML tags show as text.
# Every `![` goes (inline, reference-style and ![[…]] embeds alike), so no image syntax survives.
# Nor may they run anything: Obsidian's Dataview plugin runs a ```dataviewjs block (and an inline
# `$= …` or `= …`) as code, Templater runs what is between <% and %>, and Logseq runs {{macros}}
# (an iframe to any address), [:hiccup] (anywhere in a line) and #+BEGIN_QUERY blocks (whose :view
# is hiccup too; every #+BEGIN_ block is broken alike). So a fenced block keeps its
# language only when it is a plain one (anything else becomes "text <language>": shown as code),
# wherever the fence is (in a list item or a quote too), and the rest are broken with an invisible
# space. Those show as text instead. Hiccup is broken only where it can load something: `[:`, a
# tag name (div, img, a, div.x#y) and then its attribute map ([:img {:src "…"}], HICCUP), and
# `[:style` or `[:script` whatever follows (their text is CSS or code, and CSS loads addresses:
# [:style "@import url(…)"]); any other element without a map loads nothing. So arr[:n],
# s[:i + 1], [[:space:]] and [:smile:] are left alone, in code and out of it, and no Markdown
# parser is needed to tell code from text (a slice by a variable named style or script is broken).
TAG = re.compile(r"<(?=[A-Za-z/!?%])")
# Before a fence or a line's first text: blockquote marks, spaces and list markers, in any order.
LEAD = r"(?:[ \t>]|(?:[-*+]|\d{1,9}[.)])(?=[ \t]))*"
FENCE = re.compile(r"(?m)^(" + LEAD + r"(?:`{3,}|~{3,})[ \t]*)([^\s`~]+)")
PLAIN_LANGS = {"text", "txt", "plain", "plaintext", "markdown", "md", "json", "yaml", "yml", "csv", "python", "py",
               "javascript", "js", "typescript", "ts", "bash", "sh", "shell", "sql", "diff"}
# From the first backtick of a run only, so a long run of backticks is read once, not once per backtick.
INLINE_QUERY = re.compile(r"(?<!`)(`+\s*)(?=\$?=)")
# Logseq hiccup that can carry an address: `[:` and a tag name, then its attribute map (EDN: commas
# are white space, and a #_ discard, a ; comment or ^metadata may come first); or a style or
# script element, in any case, whatever follows.
HICCUP = re.compile(r"\[(?=:(?:(?:style|script)(?![\w-])|[A-Za-z][\w.#-]*[\s,]*[{#^;]))", re.I)
ORG_BLOCK = re.compile(r"#\+(?=begin_)", re.I)
ZWSP = "\u200b"


# Every pass here reads the text once (a line of a million "!" or "{" is no slower than prose).
IMAGE = re.compile(r"!+\[")
BRACES = re.compile(r"\{(?=\{)")


def safe_markdown(s):
    s = IMAGE.sub("[", s)   # "!![" too: none is left to make "![" again
    s = FENCE.sub(lambda m: m.group(0) if m.group(2).lower() in PLAIN_LANGS else f"{m.group(1)}text {m.group(2)}", s)
    s = INLINE_QUERY.sub(lambda m: m.group(1) + ZWSP, s)
    s = BRACES.sub("{" + ZWSP, s)
    s = HICCUP.sub("[" + ZWSP, s)
    s = ORG_BLOCK.sub("#+" + ZWSP, s)
    return TAG.sub("&lt;", s)


def safe_property(v):
    """A front matter value made safe the same way, for what reads front matter: Templater runs
    <% … %> anywhere in the file, Dataview shows a property as Markdown (an image would load) and
    runs `= …` in it, Logseq runs {{macros}} and hiccup in page properties. Unlike the body, a
    "<" stays a "<" (front matter isn't HTML): only "<%" is broken. Lists item by item."""
    if isinstance(v, list):
        return [safe_property(x) for x in v]
    if not isinstance(v, str):
        return v
    v = IMAGE.sub("[", v)
    v = INLINE_QUERY.sub(lambda m: m.group(1) + ZWSP, v)
    v = BRACES.sub("{" + ZWSP, v)
    v = HICCUP.sub("[" + ZWSP, v)
    return v.replace("<%", "<" + ZWSP + "%")


def _cut(s, n):
    """`s` in at most n UTF-8 bytes, never ending inside a character."""
    return s.encode("utf-8")[:n].decode("utf-8", "ignore")


def file_name(p):
    """A note's file name: date, time and title, without characters note apps or Finder choke on."""
    title = BIDI.sub("", unicodedata.normalize("NFC", p["title"]))
    title = re.sub(r"[\x00-\x1f\x7f/\\:*?\"<>|#^\[\]{}]", " ", title)
    when = p["started_at"][:16].replace("T", " ").replace(":", "") if p["started_at"] else ""
    when = re.sub(r"[^0-9 -]", "", when)
    # 90 characters, and few enough bytes for the whole name (Hebrew is 2 bytes a letter, Chinese 3).
    room = NAME_BYTES - len(".md") - (len(when) + 1 if when else 0)
    title = _cut(re.sub(r"\s+", " ", title).strip(" .")[:90], room).strip(" .") or "Call"
    return (f"{when} {title}" if when else title) + ".md"


# What YAML doesn't allow as it is in a quoted string (control characters, lone surrogates, the
# byte order mark, the non-characters) or reads as a line break (NEL, the Unicode line and
# paragraph separators): written as a \u escape, which YAML's double-quoted strings read back
# (half of a surrogate pair, which no file can hold, as U+FFFD).
YAML_UNSAFE = re.compile("[\x7f-\x9f\u2028\u2029\ud800-\udfff\ufeff\ufffe\uffff]")


def _yaml(v):
    # JSON strings and lists are valid YAML (flow style), and quote everything that needs it.
    def esc(m):
        n = ord(m.group(0))
        return "\\ufffd" if 0xd800 <= n <= 0xdfff else f"\\u{n:04x}"   # half a character: no character
    return YAML_UNSAFE.sub(esc, json.dumps(v, ensure_ascii=False))


def note(p, screens_md=""):
    """The Markdown note for one call: front matter, then the notes as filed. `screens_md`: the
    key screenshots' section, made safe by the caller (it holds the note's only images)."""
    names = [_s(x.get("name"), 200) for x in p["participants"] if _s(x.get("name"), 200)]
    fm = [("title", p["title"]), ("date", p["started_at"]), ("end", p["ended_at"]), ("type", p["call_type"]), ("sharing", p["sharing"]),
          ("guest", p["guest"]), ("participants", names), ("summary", p["one_line"]),
          ("tags", ["call"] + ([re.sub(r"[^\w-]", "-", p["call_type"])] if p["call_type"] else [])),
          ("app", p["app"]), ("meeting", p["call_id"]["meeting"]), ("notion", p["notion_url"]),
          ("recording", p["folder"])]
    # Every value but "recording" (same_call compares it as written; the recorder makes it) is the
    # model's or the meeting's text: made safe like the body.
    head = "\n".join(["---"] + [f"{k}: {_yaml(v if k == 'recording' else safe_property(v))}" for k, v in fm if v]
                     + ["---", ""])
    if not screens_md:
        return head + "\n" + safe_markdown(body(p))
    main, rest = body_parts(p)
    out = head + "\n" + safe_markdown(_join(main)) + "\n" + screens_md.rstrip() + "\n"
    return out + "\n" + safe_markdown(_join(rest)) if rest else out


def _join(lines):
    return "\n".join(lines).rstrip() + "\n"


def screens_lines(p):
    """The key screenshots as text: a "## On screen" section listing each one's time and caption."""
    rows = p.get("screens") or []
    if not rows:
        return []
    return ["## On screen", ""] + [f"- ({x['time']}) {x['caption']}" for x in rows] + [""]


def body(p):
    """The notes as filed, in Markdown (a title, the summary or notes.json's lists, the key
    screenshots' captions, the feedback, the transcript), as the model wrote them: each destination
    makes them safe its own way."""
    main, rest = body_parts(p)
    return _join(main + screens_lines(p) + rest)


def body_parts(p):
    """body()'s lines in two parts, before and after where the key screenshots go."""
    out = []
    body = p.get("summary_md", "").strip()
    if not body.startswith("# "):
        out += [f"# {p['title']}", ""]
    if body:
        out += [body, ""]
    else:   # no summary.md (left out by `include`, or not written): what notes.json has
        out += [p["one_line"], ""]
        for heading, key, field in (("Action items", "actions", "text"), ("Follow-ups", "followups", "text")):
            rows = [x for x in p[key] if _s(x.get(field))]
            if rows:
                out += [f"## {heading}", ""] + [("- [ ] " if key == "actions" else "- ") + _s(x.get(field), 1000) for x in rows] + [""]
    main, out = out, []
    fb = p.get("feedback_md", "").strip()
    if fb:
        out += [fb, ""]
    tr = p.get("transcript_md", "").strip()
    if tr:
        out += ["## Transcript", "", tr, ""]
    return main, out


def obsidian_link(folder, path):
    """An obsidian:// link to the note when the folder is inside an Obsidian vault, else ""."""
    home = os.path.realpath(os.path.expanduser("~"))
    cur = folder
    while True:
        if os.path.isdir(os.path.join(cur, ".obsidian")):
            rel = os.path.relpath(path, cur)
            return ("obsidian://open?vault=" + urllib.parse.quote(os.path.basename(cur), safe="")
                    + "&file=" + urllib.parse.quote(rel[:-3] if rel.endswith(".md") else rel, safe=""))
        parent = os.path.dirname(cur)
        if cur in (home, "/") or parent == cur:
            return ""
        cur = parent


def same_call(path, p):
    """Whether the note at `path` is one this recorder wrote for this call: its front matter names
    the same call folder (the "recording" line, which only note() writes, as one JSON string)."""
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            head = f.read(16384)
    except OSError:
        return False
    if not head.startswith("---\n"):
        return False
    return f"recording: {_yaml(p['folder'])}" in head[4:].split("\n---\n", 1)[0].split("\n")


FIND_MAX = 2000   # notes looked at, at most, for one that was renamed or moved
# macOS: a file whose content is in the cloud only (iCloud Drive, Dropbox, ...); reading it would
# download it.
SF_DATALESS = getattr(stat, "SF_DATALESS", 0x40000000)


def on_this_mac(path):
    """Whether the file's content is on this Mac (not a cloud-only file a read would download)."""
    try:
        return not (getattr(os.lstat(path), "st_flags", 0) & SF_DATALESS)
    except OSError:
        return False


def find_note(root, p):
    """This call's note anywhere under `root` (renamed, or moved into a folder inside it): the first
    whose front matter names this call (same_call). "" when there is none. Hidden folders (such as
    Obsidian's .trash, where a deleted note goes), links to other folders and files that are only
    in the cloud (not downloaded to this Mac) aren't looked in."""
    seen = 0
    for top, dirs, files in os.walk(root):
        dirs[:] = sorted(x for x in dirs if not x.startswith("."))
        for f in sorted(files):
            if f.startswith(".") or not f.endswith(".md"):
                continue
            seen += 1
            if seen > FIND_MAX:
                return ""
            path = os.path.join(top, f)
            if on_this_mac(path) and same_call(path, p):
                return path
    return ""


def folder_screens(root, path, p):
    """The key screenshots beside the note, in "<note's name> screenshots/", and the note's "On screen"
    section showing them (relative links to those files: nothing that loads from elsewhere). "" when
    there are none or the folder for them can't be made safely (the note then lists their captions)."""
    import keyframes
    rows = p.get("screens") or []
    if not rows:
        return ""
    stem = os.path.basename(path)[:-3]
    sub = os.path.join(os.path.dirname(path), f"{stem} screenshots")
    if os.path.islink(sub) or (os.path.lexists(sub) and not os.path.isdir(sub)):
        return ""
    os.makedirs(sub, mode=0o700, exist_ok=True)
    real = os.path.realpath(sub)
    if os.path.commonpath([real, root]) != root or real == root:
        return ""
    out, kept = ["## On screen", ""], set()
    for x in rows:
        name = os.path.basename(x["file"])
        dst = os.path.join(sub, name)
        if keyframes.seconds(name) is None or os.path.islink(dst):
            continue
        with open(x["file"], "rb") as f:
            util.atomic_write_bytes(dst, f.read())
        kept.add(name)
        cap = safe_markdown(x["caption"]).replace("[", "(").replace("]", ")").replace("\n", " ")
        alt = re.sub(r"[\[\]()<>`{}$=%!]", " ", cap)   # an image's own text: nothing a reader could take for markup
        out += [f"![{' '.join(alt.split())}]({urllib.parse.quote(f'{stem} screenshots/{name}')})", f"*{cap} ({x['time']})*", ""]
    for f in os.listdir(sub):   # screenshots no longer chosen (the call filed again)
        q = os.path.join(sub, f)
        if f not in kept and keyframes.seconds(f) is not None and os.path.isfile(q) and not os.path.islink(q):
            os.remove(q)
    if not kept:
        try:
            os.rmdir(sub)   # only when empty
        except OSError:
            pass
        return ""
    return "\n".join(out)


def to_folder(c, d, name, v, before):
    root = os.path.normpath(os.path.expanduser(v["path"].strip()))
    if not os.path.isdir(root):
        if not os.path.isdir(os.path.dirname(root)):
            raise RuntimeError(f"folder not found: {root}")
        os.mkdir(root, 0o700)   # only the last level: a missing vault or drive is an error, not a new tree
    root = os.path.realpath(root)
    p = payload(c, d, includes(v))
    # A re-run rewrites the note it wrote before (when it is still in this folder), never another file.
    # One the owner renamed or moved into a folder inside this one is found by its front matter and
    # written there (not a second note beside it).
    path = ""
    old = before.get("where") if isinstance(before, dict) else ""
    if isinstance(old, str) and old:
        real = os.path.realpath(old)
        if os.path.lexists(old) and not os.path.islink(old):
            if os.path.dirname(real) == root:
                path = old
            elif real != root and os.path.commonpath([real, root]) == root and same_call(old, p):
                path = old   # the note the owner moved into a folder inside this one, found last time
        elif not os.path.lexists(old):
            path = find_note(root, p)
    if not path:
        base = file_name(p)
        stem, n = base[:-3], 1
        path = os.path.join(root, base)
        # A note of this same call that is already there (a run that stopped after writing it,
        # before .delivered.json was saved) is written again, not joined by a "… (2).md".
        while os.path.lexists(path) and not same_call(path, p):
            n += 1
            path = os.path.join(root, f"{stem} ({n}).md")
    real = os.path.realpath(path)
    if real == root or os.path.commonpath([real, root]) != root:
        raise RuntimeError("note path left the folder")
    try:
        shots = folder_screens(root, path, p)
    except OSError as e:   # never what stops the note: it lists their captions instead
        print(f"screenshots left out of the note: {type(e).__name__}", file=sys.stderr)
        shots = ""
    data = note(p, shots).encode("utf-8", "replace")   # half a surrogate pair (from a JSON "\ud800") as "?"
    util.atomic_write_bytes(path, data)   # private, like everything else the recorder keeps (0600)
    # After the call's own note: a failure here is tried again with it (a block a note already holds
    # is not added twice).
    roll_folder(c, d, v, p, root)
    return {"where": path, "link": obsidian_link(root, path)}


# ---------------------------------------------------------------- webhook

def keychain_secret(name):
    """The destination's secret from the login Keychain ("" when there is none)."""
    try:
        p = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", f"CallRecorder: {name}", "-w"],
                           capture_output=True, text=True, timeout=10)
        return p.stdout.strip() if p.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        return ""


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    # A redirect would re-send the call's notes to an address the owner didn't choose (or drop the
    # body): treat it as a failure instead.
    def redirect_request(self, *a, **k):
        return None


def _reason(e, url):
    """Why a webhook could not be reached, without anything from its address but the host."""
    r = getattr(e, "reason", e)
    msg = (getattr(r, "strerror", None) or str(r)) if isinstance(r, OSError) else str(r)
    u = urllib.parse.urlsplit(url)
    if any(part and len(part) > 1 and part in msg for part in (url, u.path, u.query)) or re.search(r"https?://", msg):
        return type(r).__name__
    return " ".join(msg.split())[:120] or type(r).__name__


def settings_mark(v, secret=""):
    """What a destination's settings were when it failed for good: a change means try again. A
    webhook's Keychain secret counts too (mixed into the hash, never kept itself), so fixing a wrong
    token sends the calls it refused (401, 403) again."""
    mark = json.dumps(v, sort_keys=True, default=str)
    if secret:
        mark += "|" + hashlib.sha256(secret.encode()).hexdigest()
    return hashlib.sha256(mark.encode()).hexdigest()[:16]


def target_mark(v):
    """Where a destination sends, as a short hash: its type and address (a folder's path, a
    webhook's address, a Notes folder and account). Kept with each delivery ("to"), so history.py
    can tell a call delivered here from one delivered where this name pointed before."""
    v = v if isinstance(v, dict) else {}
    where = [str(v.get(k) or "").strip() for k in ("type", "path", "url", "folder", "account")]
    return hashlib.sha256(json.dumps(where).encode()).hexdigest()[:16]


def _mark(name, v):
    return settings_mark(v, keychain_secret(name) if v.get("type") == "webhook" else "")


REDONE = ".redone"   # how many times this call's notes were redone and kept (redo.py keep)


def redone(d):
    """How many times the owner kept notes redone with another AI for this call (0: never)."""
    try:
        if os.path.islink(os.path.join(d, REDONE)):
            return 0
        with open(os.path.join(d, REDONE), encoding="utf-8") as f:
            n = int(f.read(20).strip() or 0)
        return n if 0 < n < 10000 else 0
    except (OSError, ValueError):
        return 0


def to_webhook(c, d, name, v, before):
    url = webhook_url(v["url"])
    if not url:
        raise RuntimeError("not an https address")
    # A call filed again with a part the owner rejoined for (merge_parts.py), that this destination
    # had before ("sent"): "call.updated", a new delivery that replaces the first one, by the same folder.
    # Or its notes redone with another AI and kept (redo.py keep counts them in .redone).
    parts = _json(d, "meta.json").get("parts")
    n = len(parts) if isinstance(parts, list) else 0
    r = redone(d)
    again = (n > 0 or r > 0) and isinstance(before, dict) and before.get("sent") is True
    event = "call.updated" if again else "call.filed"
    body = json.dumps(payload(c, d, includes(v), event, pictures=True), ensure_ascii=False).encode("utf-8")
    headers = {"Content-Type": "application/json", "User-Agent": "CallRecorder",
               "X-CallRecorder-Event": event,
               # The same for every attempt of this call (and of its parts so far) to this destination: receivers can drop repeats.
               "X-CallRecorder-Delivery": hashlib.sha256(f"{os.path.basename(d)}|{name}{f'|{n}' if n else ''}{f'|r{r}' if r else ''}".encode()).hexdigest()[:32]}
    secret = keychain_secret(name)
    if secret and v.get("auth") == "bearer":
        headers["Authorization"] = f"Bearer {secret}"
    elif secret:
        headers["X-CallRecorder-Signature"] = "sha256=" + hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    # One on this Mac never goes through a proxy (http_proxy, the system's web proxy): the notes
    # and the token would go to the proxy in plain text, and it can't reach this Mac's localhost anyway.
    local = urllib.parse.urlsplit(url).hostname in LOOPBACK
    opener = urllib.request.build_opener(*([urllib.request.ProxyHandler({})] if local else []), util.https_handler(), _NoRedirect)
    try:
        with opener.open(req, timeout=TIMEOUT) as resp:
            status, reply = resp.status, resp.read(65536)
    except urllib.error.HTTPError as e:
        # 4xx: the receiver refused this request itself (gone, not allowed, bad address), so the
        # same request again gets the same answer. 408 and 429 only mean "later".
        if 400 <= e.code < 500 and e.code not in (408, 429):
            raise Permanent(f"HTTP {e.code}") from None
        raise RuntimeError(f"HTTP {e.code}") from None
    except (urllib.error.URLError, OSError) as e:
        raise RuntimeError(f"could not reach it: {_reason(e, url)}") from None
    except Exception as e:
        # Anything unexpected (http.client.InvalidURL and the like puts the address in its text):
        # the address's path is often the secret itself, so only what kind of error it was.
        raise RuntimeError(f"could not send it ({type(e).__name__})") from None
    if not 200 <= status < 300:
        raise RuntimeError(f"HTTP {status}")
    link = ""
    try:
        j = json.loads(reply)
        u = j.get("url") if isinstance(j, dict) else None
        if isinstance(u, str) and u.startswith("https://") and len(u) < 2000 and not re.search(r"\s", u):
            link = u
    except Exception:
        pass
    return {"where": urllib.parse.urlsplit(url).hostname or "", "link": link}


# ---------------------------------------------------------------- Apple Notes

# The note is HTML (what Notes keeps), made here from the Markdown: every character of the notes is
# escaped first, then only headings, list items, bold and line breaks become tags. So nothing the
# model wrote can become an image, a link, a style or anything else Notes would load or follow;
# a link shows as its text and address.
# Neither looks past the next "[" (a link) or "**" (bold): a line of a million "[" or "**a " is
# read once, not once from each of them.
MD_LINK = re.compile(r"!?\[([^\[\]\n]*)\]\(([^)\[\s]*)\)")
BOLD = re.compile(r"\*\*(?=\S)((?:[^*]|\*(?!\*))+?)(?<=\S)\*\*")
LIST = re.compile(r"^(\s*)([-*+]|\d{1,3}[.)])\s+(.*)$")
TASK = re.compile(r"^\[( |x|X)\]\s+")
NOTES_TIMEOUT = 90
MARKER_WORDS = re.compile(r"(call\s*recorder)([\s*_]*:)", re.I)   # also "Call Recorder**:**", made bold later
# Characters AppleScript ignores when it compares text (seen on a Mac: "a" & ZWSP & "b" = "ab"): taken
# out of the model's text first, so none can hide a marker from break_markers.
IGNORABLE = re.compile("[\u00ad\u180e\u200b-\u200f\u202a-\u202e\u2060-\u2064\u2066-\u2069\ufeff]")


def break_markers(s):
    """The model's (or a guest's) "Call Recorder:" made into "Call-Recorder:", so no line of theirs
    can pass for one of the recorder's marker lines, in Python or in AppleScript's comparisons
    (which ignore an invisible character, so one of those is no guard)."""
    return MARKER_WORDS.sub(lambda m: re.sub(r"\s+", "-", m.group(1)) + m.group(2), IGNORABLE.sub("", s))
NOTE_ID = re.compile(r"^x-coredata://[\w./-]{1,280}$")


def _inline(s):
    import html
    s = MD_LINK.sub(_link_words, s)
    s = html.escape(s, quote=True)
    # Broken before "**" becomes <b>: "Call Recorder**:**" would else read as a marker line in Notes.
    s = break_markers(s)
    return BOLD.sub(r"<b>\1</b>", s)


def notes_html(p, pictures=()):
    """The note's body for Notes: the title first (Notes names a note by its first line), a line on
    when and with whom, then the notes. `pictures`: the key screenshots [(entry, path)], put in the
    note itself (data: pictures: nothing for Notes to fetch), in place of their captions' list."""
    import base64
    import html
    import secrets
    here = ""
    if pictures:
        here = "callrec-screens-" + secrets.token_hex(16)   # where they go: no text of the notes can be this line
        main, rest = body_parts(p)
        md = _join(main + [here, ""] + rest)
    else:
        md = body(p)
    lines = md.split("\n")
    title = p["title"]
    if lines and lines[0].startswith("# "):
        title, lines = lines[0][2:].strip() or title, lines[1:]
    names = [_s(x.get("name"), 200) for x in p["participants"] if _s(x.get("name"), 200)]
    when = p["started_at"][:16].replace("T", " ") if p["started_at"] else ""
    about = " · ".join(x for x in (when, p["call_type"].replace("_", " "), ", ".join(names[:12])) if x)
    out = [f"<div><h1>{_inline(title)}</h1></div>"]
    if about:
        out.append(f"<div><i>{html.escape(about)}</i></div>")
    if p["notion_url"]:
        out.append(f"<div>Notion: {html.escape(p['notion_url'])}</div>")
    out.append("<div><br></div>")
    in_list, fence = False, False
    for line in lines:
        if here and line == here:
            if in_list:
                out.append("</ul>")
                in_list = False
            out.append("<div><h2>On screen</h2></div>")
            for x, path in pictures:
                try:
                    with open(path, "rb") as f:
                        data = base64.b64encode(f.read()).decode()
                except OSError:
                    continue
                out.append(f'<div><img src="data:image/jpeg;base64,{data}"></div>')
                out.append(f"<div><i>{html.escape(x['caption'])} ({clock(x['t'])})</i></div>")
            out.append("<div><br></div>")
            continue
        if line.strip().startswith(("```", "~~~")):
            fence = not fence
            continue
        m = None if fence else LIST.match(line)
        if m:
            if not in_list:
                out.append("<ul>")
                in_list = True
            item = m.group(3) if m.group(2) in "-*+" else m.group(2) + " " + m.group(3)
            t = TASK.match(item)
            if t:
                item = ("☑ " if t.group(1) in "xX" else "☐ ") + item[t.end():]
            out.append(f"<li>{_inline(item)}</li>")
            continue
        if in_list:
            out.append("</ul>")
            in_list = False
        h = None if fence else re.match(r"^(#{1,6})\s+(.*)$", line)
        if h:
            tag = "h2" if len(h.group(1)) <= 2 else "h3"
            out.append(f"<div><{tag}>{_inline(h.group(2).strip())}</{tag}></div>")
        elif not line.strip():
            out.append("<div><br></div>")
        else:
            text = line.lstrip("> ") if not fence else line
            out.append(f"<div>{html.escape(text) if fence else _inline(text)}</div>")
    if in_list:
        out.append("</ul>")
    while out and out[-1] == "<div><br></div>":
        out.pop()
    # Only the marker line to_apple_notes adds may tell Notes which call a note is: one in the
    # notes (a guest's "Call Recorder: [<tomorrow's call>]") is broken, in any letter case.
    return break_markers("\n".join(out)) + "\n"


# Run by /usr/bin/osascript with the values as arguments, never pasted into the script: a folder's
# or account's name can't become AppleScript. The body is read from a file (a long transcript is
# more than a command line holds). Prints the note's id.
# Which note is this call's: the one it wrote before (by id) while it is still in the destination's
# folder, else one in that folder whose last line is this call's marker (a run that timed out after
# Notes made the note; or the marker older versions wrote: see notes_marker), else a new one. The
# marker anywhere else in a note is not enough: that is the notes' own text, which a guest can
# steer. So a note the owner deleted (in Recently Deleted, whatever that folder is called in their
# language) or moved elsewhere is never written into.
NOTES_SCRIPT = r"""
on run argv
	set bodyPath to item 1 of argv
	set accountName to item 2 of argv
	set noteId to item 3 of argv
	set marker to item 4 of argv
	set oldMarker to item 5 of argv
	set folderPath to items 6 thru -1 of argv
	set noteBody to read (POSIX file bodyPath) as «class utf8»
	set wasRunning to application "Notes" is running
	try
		tell application "Notes"
			if accountName is "" then
				set acc to default account
			else
				if not (exists account accountName) then error "no account named " & accountName & " in Notes" number 1001
				set acc to account accountName
			end if
			set f to missing value
			repeat with seg in folderPath
				set segName to seg as text
				if f is missing value then
					if not (exists folder segName of acc) then make new folder at acc with properties {name:segName}
					set f to folder segName of acc
				else
					if not (exists folder segName of f) then make new folder at f with properties {name:segName}
					set f to folder segName of f
				end if
			end repeat
			set theNote to missing value
			if noteId is not "" then
				try
					set n to note id noteId
					if id of container of n is id of f then set theNote to n
				end try
			end if
			if theNote is missing value then
				repeat with oneMarker in {marker, oldMarker}
					set m to contents of oneMarker
					repeat with n in (notes of f whose body contains m)
						set t to plaintext of n
						if t ends with m or t ends with (m & linefeed) or t ends with (m & return) then
							set theNote to contents of n
							exit repeat
						end if
					end repeat
					if theNote is not missing value then exit repeat
				end repeat
			end if
			if theNote is not missing value then
				set body of theNote to noteBody
			else
				set theNote to make new note at f with properties {body:noteBody}
			end if
			set theId to id of theNote
		end tell
	on error msg number num
		if not wasRunning then tell application "Notes" to quit
		error msg number num
	end try
	if not wasRunning then
		try
			tell application "Notes" to quit
		end try
	end if
	return theId
end run
"""


def _notes_error(err):
    """Why Notes didn't take the note, in plain words, from osascript's message."""
    if "(1001)" in err:
        return "no such account in Notes: fix this destination's \"account\" (or leave it out for Notes' default account)"
    if "-1743" in err:
        return ("Call Recorder isn't allowed to control Notes: turn it on in System Settings → Privacy & Security "
                "→ Automation → Call Recorder → Notes")
    if "-600" in err or "-609" in err:
        return "Notes didn't answer (is it installed and able to open?)"
    if "-1712" in err:
        return "Notes took too long to answer"
    m = re.search(r"execution error: (.*?)(?: \(-?\d+\))?\s*$", err.strip().splitlines()[-1] if err.strip() else "")
    return " ".join((m.group(1) if m else "osascript failed").split())[:200]


def notes_marker(d, old=False):
    """The line at the foot of a call's note that tells it apart from every other note. The name
    ends with "]", which no folder name holds: "…_1340_Zoom]" is not part of "…_1340_Zoom-2]".
    old: the marker versions before 2026-12-13 wrote, without the brackets. Either is found only as
    the note's last line."""
    name = re.sub(r"[^\w.-]", "_", os.path.basename(d))[:120]
    return "Call Recorder: " + name if old else "Call Recorder: [" + name + "]"


def to_apple_notes(c, d, name, v, before):
    import tempfile
    folder = notes_folder_of(v)
    account = v["account"].strip() if isinstance(v.get("account"), str) else ""
    p = payload(c, d, includes(v))
    old = before.get("id") if isinstance(before, dict) else ""
    # Only an id this recorder got back from Notes: "x-coredata://…/ICNote/p123".
    old = old if isinstance(old, str) and NOTE_ID.match(old) else ""
    fd, path = tempfile.mkstemp(prefix="callrec-note-", suffix=".html")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(notes_html(p, screens(c, d, includes(v))) + f"<div><br></div>\n<div>{notes_marker(d)}</div>\n")
        try:
            r = subprocess.run(["/usr/bin/osascript", "-e", NOTES_SCRIPT, path, account, old, notes_marker(d),
                                notes_marker(d, old=True), *folder],
                               capture_output=True, text=True, timeout=NOTES_TIMEOUT)
        except subprocess.TimeoutExpired:
            raise RuntimeError("Notes took too long to answer") from None
        except OSError as e:
            raise RuntimeError(f"could not run osascript: {e.strerror or type(e).__name__}") from None
    finally:
        try:
            os.remove(path)
        except OSError:
            pass
    nid = r.stdout.strip()
    if r.returncode != 0 or not nid:
        if "(1001)" in (r.stderr or ""):
            raise Permanent(_notes_error(r.stderr))   # a settings mistake: not tried again until they change
        raise RuntimeError(_notes_error(r.stderr or ""))
    where = "Notes › " + " › ".join(([account] if account else []) + folder)
    if not NOTE_ID.match(nid):
        raise RuntimeError("Notes answered with something that isn't a note's id")
    # After the call's own note: a failure here is tried again with it (that note is found again by
    # its marker; a block a note already holds is not added twice).
    roll(c, d, v, p, account, folder)
    return {"where": where, "id": nid}


DELETE_SCRIPT = r"""
on run argv
	set noteId to item 1 of argv
	set accountName to item 2 of argv
	set folderPath to items 3 thru -1 of argv
	set wasRunning to application "Notes" is running
	set gone to false
	try
		tell application "Notes"
			if accountName is "" then
				set f to default account
			else
				set f to account accountName
			end if
			repeat with seg in folderPath
				set f to folder (seg as text) of f
			end repeat
			try
				set n to note id noteId
			on error
				set gone to true
			end try
			-- only where the recorder put it: one the owner moved, or deleted already, is left alone
			if not gone and id of container of n is id of f then delete n
		end tell
	on error msg number num
		if not wasRunning then tell application "Notes" to quit
		error msg number num
	end try
	if not wasRunning then
		try
			tell application "Notes" to quit
		end try
	end if
end run
"""


def remove_apple_note(v, dest=None):
    """Moves a note this recorder made (its .delivered.json entry `v`) to Notes' Recently Deleted
    (restorable there for 30 days), only from the folder it was put in: the destination's settings
    `dest` when they are still there. True when it went, was gone already or was moved elsewhere."""
    nid = v.get("id") if isinstance(v, dict) else None
    if not (isinstance(nid, str) and NOTE_ID.match(nid)):
        return False
    dest = dest if isinstance(dest, dict) else {}
    account = dest["account"].strip() if isinstance(dest.get("account"), str) else ""
    try:
        r = subprocess.run(["/usr/bin/osascript", "-e", DELETE_SCRIPT, nid, account, *notes_folder_of(dest)],
                           capture_output=True, text=True, timeout=NOTES_TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return False
    return r.returncode == 0


# ---------------------------------------------------------------- rolling notes (rollup.py): Notes and folders

# What a call adds to the rolling notes (an action-items note, a note per person) is decided in
# rollup.py, the same for every destination; here it is written in each one's form. A note is found by
# its marker line (rollup.ACTIONS_MARK, rollup.person_marker), as a whole line: the model's text never
# holds one, since "Call Recorder:" in it is broken (MARKER_WORDS), as in the calls' own notes. Each
# block ends with rollup.entry_marker, so a re-run adds nothing twice and unroll() can take it out.
SHORTCUT_WAITS = (1, 3, 6)   # s: between looks for a note the shortcut didn't find
ROLL_TIMEOUT = 300  # s: the one osascript run for all of a call's rolling notes, at most
PEOPLE_DIR = "People"   # a folder destination's people notes, inside its folder
ROLL_FIND_MAX = 2000    # files looked at, at most, for a rolling note in a folder


def _esc(s):
    import html
    return html.escape(s, quote=True)


def _broken(s):
    """The model's "Call Recorder:" broken (break_markers), as in notes_html: no text can pass for a marker."""
    return break_markers(s)


def _entry(d, head, rows):
    """One call's block for a rolling note, as HTML: a heading with when and what the call was, the
    rows, and the block's marker."""
    out, in_list = [f"<div><h2>{_esc(head)}</h2></div>"], False
    for kind, text, tail in rows:
        if (kind in ("bullet", "todo")) != in_list:
            in_list = not in_list
            out.append("<ul>" if in_list else "</ul>")
        words = _inline(text) + _esc(tail)
        out.append({"text": f"<div>{words}</div>", "small": f"<div><i>{words}</i></div>", "bold": f"<div><b>{words}</b></div>",
                    "bullet": f"<li>{words}</li>", "todo": f"<li>☐ {words}</li>"}[kind])
    if in_list:
        out.append("</ul>")
    return "<div><br></div>\n" + _broken("\n".join(out)) + f"\n<div>{rollup.entry_marker(d)}</div>\n"


MD_SPECIAL = re.compile(r"([!-/:-@\[-`{-~])")   # every ASCII punctuation mark: Markdown takes \ before any of them


def _md(s):
    """Text as Markdown that shows as that text: one line, nothing in it a mark (no image to load, no
    link, no item or heading of its own)."""
    return MD_SPECIAL.sub(r"\\\1", " ".join(_broken(s).split()))


MD_FORM = {"text": "{}", "small": "*{}*", "bold": "**{}**", "bullet": "- {}", "todo": "- [ ] {}"}


def _entry_md(d, head, rows, ticks=True):
    """The same block as Markdown for Notes' shortcut: an action item is "- [ ]", which Notes makes a
    checklist item (with `ticks`), else a "☐" bullet as in the HTML block."""
    form = MD_FORM if ticks else {**MD_FORM, "todo": "- ☐ {}"}
    out, last = ["", "## " + _md(head)], ""
    for kind, text, tail in rows:
        if not (kind == last and kind in ("bullet", "todo")):
            out.append("")
        out.append(form[kind].format(_md(MD_LINK.sub(_link_words, text).replace("**", "") + tail)))
        last = kind
    return "\n".join(out + ["", _md_marker(rollup.entry_marker(d)), ""])


def _md_marker(mark):
    return MD_SPECIAL.sub(r"\\\1", mark)


def _link_words(m):
    return m.group(1) + (f" ({m.group(2)})" if m.group(2) and m.group(2) != m.group(1) else "")


def _new_note(title, mark):
    # A person's name is the invite's (its sender chose it): "Call Recorder:" in it is broken too.
    return f"<div><h1>{_broken(_esc(title))}</h1></div>\n<div>{mark}</div>\n"


def roll_targets(c, d, v, p, shortcut=False):
    """What this call adds to a Notes destination's rolling notes: [(marker, make it when missing,
    new note's body, block)]. The block is Markdown for the shortcut (`shortcut`), else HTML."""
    ticks = rollup.options(v)["checklists"]

    def entry(head, rows):
        return _entry_md(d, head, rows, ticks) if shortcut else _entry(d, head, rows)
    return [(t["mark"], t["make"], _new_note(t["title"], t["mark"]) if t["make"] else "", entry(t["head"], t["rows"]))
            for t in rollup.targets(c, d, v, p, notes_scope(v))]


def notes_scope(v):
    """Where a Notes destination keeps its rolling notes, as rollup's markers take it: "" for Notes'
    default account and the default "Calls" folder, else "<account>/<folder>/…". Notes' shortcut
    searches every folder, so two destinations each keep their own note of one person."""
    account = v["account"].strip() if isinstance(v.get("account"), str) else ""
    folder = notes_folder_of(v)
    return "" if not account and folder == ["Calls"] else account + "/" + "/".join(folder)


# Run by /usr/bin/osascript with every value as an argument (never pasted into the script): the account,
# the folder (its number of parts, then the parts), then five per note: its marker, "1" to make it when
# missing, the file with a new note's body, the file with this call's block, the block's marker. A note
# is the one in that folder with the marker as a whole line. Prints one answer per note: added, had, none;
# with no block's file ("": the shortcut will add it), "ready " and the note's title instead of adding.
# Adding here sets the note's whole body (AppleScript has no way to add to one): only when the shortcut
# isn't on this Mac.
ROLL_SCRIPT = r"""
-- callrec-roll
on run argv
	set accountName to item 1 of argv
	set nf to (item 2 of argv) as integer
	set folderPath to items 3 thru (2 + nf) of argv
	set todo to {}
	set i to 3 + nf
	repeat while i + 4 ≤ (count of argv)
		set newBody to ""
		if item (i + 1) of argv is "1" then set newBody to read (POSIX file (item (i + 2) of argv)) as «class utf8»
		set entryBody to ""
		if item (i + 3) of argv is not "" then set entryBody to read (POSIX file (item (i + 3) of argv)) as «class utf8»
		set end of todo to {item i of argv, item (i + 1) of argv, newBody, entryBody, item (i + 4) of argv}
		set i to i + 5
	end repeat
	set answers to {}
	set wasRunning to application "Notes" is running
	try
		tell application "Notes"
			if accountName is "" then
				set acc to default account
			else
				if not (exists account accountName) then error "no account named " & accountName & " in Notes" number 1001
				set acc to account accountName
			end if
			set f to missing value
			repeat with seg in folderPath
				set segName to seg as text
				if f is missing value then
					if not (exists folder segName of acc) then make new folder at acc with properties {name:segName}
					set f to folder segName of acc
				else
					if not (exists folder segName of f) then make new folder at f with properties {name:segName}
					set f to folder segName of f
				end if
			end repeat
			repeat with job in todo
				set {marker, makeIt, newBody, entryBody, entryMarker} to contents of job
				set theNote to missing value
				repeat with n in (notes of f whose body contains marker)
					set t to plaintext of n   -- a copy first: Notes can't give a note's paragraphs itself
					if paragraphs of t contains {marker} then
						set theNote to contents of n
						exit repeat
					end if
				end repeat
				if theNote is missing value and makeIt is "1" then set theNote to make new note at f with properties {body:newBody}
				if theNote is missing value then
					set end of answers to "none"
				else if body of theNote contains entryMarker then
					set end of answers to "had"
				else if entryBody is "" then
					set end of answers to "ready " & (name of theNote)
				else
					set body of theNote to (body of theNote) & entryBody
					set end of answers to "added"
				end if
			end repeat
		end tell
	on error msg number num
		if not wasRunning then tell application "Notes" to quit
		error msg number num
	end try
	if not wasRunning then
		try
			tell application "Notes" to quit
		end try
	end if
	set AppleScript's text item delimiters to linefeed
	return answers as text
end run
"""


def roll(c, d, v, p, account, folder):
    """Adds this call's blocks to a Notes destination's rolling notes: one osascript run finds (or
    makes) every note, then the shortcut appends each block with Notes' own Append to Note, so a note
    is never rewritten. Without the shortcut, and only with checklists off, the osascript run adds the
    blocks itself (which sets each note's whole body). Raises when Notes didn't take them; a later try
    adds only what is still missing."""
    import shutil
    import tempfile
    import notes_shortcut
    if not rollup.targets(c, d, v, p, notes_scope(v)):
        return 0
    wrong = notes_shortcut.problem()
    if wrong and rollup.options(v)["checklists"]:
        # Never the AppleScript way instead: it would turn the note's checklists into plain bullets.
        raise RuntimeError(wrong)
    ticks = not wrong   # the shortcut adds the blocks
    if wrong:
        print(f"rolling notes rewritten whole through AppleScript; add the shortcut to only add to them ({wrong})",
              file=sys.stderr)
    todo = roll_targets(c, d, v, p, shortcut=ticks)
    tmp = tempfile.mkdtemp(prefix="callrec-roll-")
    try:
        args = []
        for i, (mark, make, new, entry) in enumerate(todo):
            paths = []
            for kind, text in (("new", new), ("entry", entry)):
                path = os.path.join(tmp, f"{i}-{kind}.html")
                with open(path, "w", encoding="utf-8") as f:
                    f.write(text)
                paths.append(path)
            args += [mark, "1" if make else "0", paths[0], "" if ticks else paths[1], rollup.entry_marker(d)]
        try:
            # Each note is a search of the folder: more time for more of them, within one run's limit.
            r = subprocess.run(["/usr/bin/osascript", "-e", ROLL_SCRIPT, account, str(len(folder)), *folder, *args],
                               capture_output=True, text=True, timeout=min(NOTES_TIMEOUT + 15 * len(todo), ROLL_TIMEOUT))
        except subprocess.TimeoutExpired:
            raise RuntimeError("Notes took too long to answer (action items and people notes)") from None
        except OSError as e:
            raise RuntimeError(f"could not run osascript: {e.strerror or type(e).__name__}") from None
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if r.returncode != 0:
        raise RuntimeError(_notes_error(r.stderr or "") + " (action items and people notes)")
    answers = r.stdout.rstrip("\n").split("\n")
    if not ticks:
        return answers.count("added")
    if len(answers) != len(todo):
        raise RuntimeError("Notes gave an answer that wasn't expected (action items and people notes)")
    ready = [(a[len("ready "):], mark, block) for a, (mark, _, _, block) in zip(answers, todo) if a.startswith("ready ")]
    refused = 0
    for title, mark, block in ready:   # each note in turn: one refused doesn't keep the others waiting
        for wait in (*SHORTCUT_WAITS, None):   # a note just made takes a moment to be found
            if notes_shortcut.add(title, mark, block):
                break
            if wait is None:
                refused += 1
                break
            time.sleep(wait)
    if refused:
        raise RuntimeError(f"the checklists shortcut found no note, or several, with Call Recorder's line for {refused} "
                           "of this call's rolling notes (a copy, or one moved to another folder?)")
    return len(ready)


# Taking a call's blocks out of a Notes destination's rolling notes (its type changed, so it no longer
# goes there, or its block is to be written again): "find" prints the ids of the notes in the folder
# that hold the block's marker as a whole line; "get" prints one note's body; "set" replaces it.
UNROLL_SCRIPT = r"""
-- callrec-unroll
on run argv
	set mode to item 1 of argv
	set wasRunning to application "Notes" is running
	set answer to ""
	try
		tell application "Notes"
			if mode is "find" then
				set accountName to item 2 of argv
				set entryMarker to item 3 of argv
				set folderPath to items 4 thru -1 of argv
				if accountName is "" then
					set f to default account
				else
					set f to account accountName
				end if
				repeat with seg in folderPath
					set f to folder (seg as text) of f
				end repeat
				set found to {}
				repeat with n in (notes of f whose body contains entryMarker)
					set t to plaintext of n
					if paragraphs of t contains {entryMarker} then set end of found to id of n
				end repeat
				set AppleScript's text item delimiters to linefeed
				set answer to found as text
			else if mode is "get" then
				set answer to body of note id (item 2 of argv)
			else if mode is "set" then
				set body of note id (item 2 of argv) to (read (POSIX file (item 3 of argv)) as «class utf8»)
			end if
		end tell
	on error msg number num
		if not wasRunning then tell application "Notes" to quit
		error msg number num
	end try
	if not wasRunning then
		try
			tell application "Notes" to quit
		end try
	end if
	return answer
end run
"""


# A block's heading as Notes keeps it: it turns the <h2> it was given into a bold 18px line (seen on a
# Mac: <div><b><span style="font-size: 18px">…). Either form, and Notes' own Heading / Subheading.
NOTES_HEADING = re.compile(r"<h[1-3][\s>]|<b>\s*<span style=\"font-size:\s*(?:1[6-9]|[2-9]\d)px", re.I)


def cut_block(body, mark):
    """`body` (a rolling note's HTML, as Notes gives it back) without the block that ends with `mark`:
    from the block's heading (the last heading line before the mark, with no other Call Recorder
    line between them, and the empty line before it) to the end of the mark's line. None when the
    block isn't there as expected: nothing is cut then, so the owner's own lines never go with it.
    An owner's own heading inside the block makes it cut from there (less, never more)."""
    i = body.find(mark)
    if i < 0:
        return None
    heads = [m.start() for m in NOTES_HEADING.finditer(body, 0, i)]
    if not heads or "Call Recorder: [" in body[heads[-1]:i]:
        return None
    start = heads[-1]
    end = body.find("</div>", i)
    end = end + len("</div>") if end >= 0 else i + len(mark)
    if body[end:end + 1] == "\n":
        end += 1
    div = body.rfind("<div", 0, start)
    if div >= 0 and re.fullmatch(r"(?:<div[^>]*>\s*)+", body[div:start] if body[div:start] else "x"):
        start = div   # the heading's own line
    spacer = re.search(r"<div[^>]*>\s*<br\s*/?>\s*</div>\s*$", body[:start])
    if spacer:
        start = spacer.start()
    return body[:start] + body[end:]


def unroll_notes(v, d):
    """Takes this call's blocks out of the rolling notes in a Notes destination's folder (settings `v`).
    True when none is left there. With checklists on, the notes it changes lose their ticks."""
    import tempfile
    folder = notes_folder_of(v)
    account = v["account"].strip() if isinstance(v.get("account"), str) else ""
    mark = rollup.entry_marker(d)

    def run(*args):
        return subprocess.run(["/usr/bin/osascript", "-e", UNROLL_SCRIPT, *args], capture_output=True, text=True,
                              timeout=NOTES_TIMEOUT)
    try:
        r = run("find", account, mark, *folder)
        if r.returncode != 0:
            return False
        ok = True
        for nid in [x.strip() for x in r.stdout.split("\n") if x.strip()]:
            if not NOTE_ID.match(nid):
                ok = False
                continue
            g = run("get", nid)
            if g.returncode != 0:
                ok = False
                continue
            new = cut_block(g.stdout, mark)
            if new is None:
                # Not where it should be (the owner changed it): never guessed at, and not tried
                # again either, as another try finds the same.
                print(f"a block of this call in a rolling note couldn't be told apart from the rest: remove the one "
                      f"ending with \"{mark}\" by hand", file=sys.stderr)
                continue
            fd, path = tempfile.mkstemp(prefix="callrec-unroll-", suffix=".html")
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    f.write(new)
                ok = run("set", nid, path).returncode == 0 and ok
            finally:
                try:
                    os.remove(path)
                except OSError:
                    pass
        return ok
    except (OSError, subprocess.SubprocessError):
        return False


# A folder destination: the action-items note is "<title>.md" in its folder, each person's note
# "People/<title>.md" in it. Markers are HTML comments (hidden when the note is shown); a block starts
# with "<!-- <entry marker> -->" and ends with "<!-- end <entry marker> -->". The model's text can't
# hold a comment: safe_markdown shows every "<" before a tag or "!" as text.

def _comment(mark):
    return f"<!-- {mark} -->"


def _md_line(text):
    """One row's words as one line of Markdown in a folder note: nothing that loads or runs
    (safe_markdown), no marker, and no heading, list or quote of its own."""
    s = " ".join(safe_markdown(_broken(text)).split())
    # Nothing that opens a block for the lines after it either: a code fence, an Obsidian comment
    # (%%), a math block ($$), a front matter or a table.
    s = s.replace("%%", "%\\%").replace("$$", "$\\$")   # an Obsidian comment or math block anywhere in the line
    return re.sub(r"^([#>+*`~%$=|-]|\d{1,9}[.)])", r"\\\1", s)


def _entry_folder(d, head, rows):
    mark = rollup.entry_marker(d)
    out, last = ["", _comment(mark), "## " + _md_line(head)], ""
    for kind, text, tail in rows:
        if not (kind == last and kind in ("bullet", "todo")):
            out.append("")
        out.append(MD_FORM[kind].format(_md_line(text.replace("**", "") + tail)))
        last = kind
    return "\n".join(out + [_comment("end " + mark), ""])


def _rolling_name(title):
    t = BIDI.sub("", unicodedata.normalize("NFC", title)).replace(":", "-")   # "1:1 · Dana" → "1-1 · Dana"
    t = re.sub(r"[\x00-\x1f\x7f/\\:*?\"<>|#^\[\]{}]", " ", t)
    return (_cut(re.sub(r"\s+", " ", t).strip(" ."), NAME_BYTES - 10).strip(" .") or "Notes")


CALL_NOTE = re.compile(r"^\d{4}-\d{2}-\d{2}[ _]")   # a call's own note ("2026-01-02 1030 …"): never a rolling one
ROLL_MAX_BYTES = 5_000_000


class Unsure(Exception):
    """A rolling note can't be looked at as a whole (only in the cloud, too big, not UTF-8)."""


def _rolling_files(root):
    """The Markdown files a folder destination's rolling notes can be: People's, then the folder's own
    other than the calls' notes (named by date). Past ROLL_FIND_MAX it stops, yielding None."""
    seen = 0
    for top in (os.path.join(root, PEOPLE_DIR), root):
        try:
            names = sorted(os.listdir(top))
        except OSError:
            continue
        for f in names:
            path = os.path.join(top, f)
            if f.startswith(".") or not f.endswith(".md") or (top == root and CALL_NOTE.match(f)) \
                    or os.path.islink(path) or not os.path.isfile(path):
                continue
            seen += 1
            if seen > ROLL_FIND_MAX:
                yield None
                return
            yield path


def _read(path):
    """A rolling note's whole text (line ends as "\n"). Raises Unsure when its content isn't on this
    Mac, it is too big, or it isn't UTF-8."""
    name = os.path.basename(path)
    if not on_this_mac(path):
        raise Unsure(f"{name} is only in the cloud: open it once so it is on this Mac")
    try:
        if os.path.getsize(path) > ROLL_MAX_BYTES:
            raise Unsure(f"{name} is over {ROLL_MAX_BYTES // 1_000_000} MB: rename it, and a new one is started")
        with open(path, "rb") as f:
            return f.read().decode("utf-8").replace("\r\n", "\n")
    except UnicodeDecodeError:
        raise Unsure(f"{name} isn't UTF-8 text") from None


def _scan(root, marks):
    """Which file holds each marker line in `marks`: ({mark: path}, [why a file couldn't be looked at]).
    Stops once every one is found, so a file it can't read only matters while one is missing."""
    found, unsure = {}, []
    for path in _rolling_files(root):
        if path is None:
            unsure.append(f"over {ROLL_FIND_MAX} notes to look through for the rolling notes")
            break
        try:
            lines = _read(path).split("\n")
        except (Unsure, OSError) as e:
            unsure.append(str(e) if isinstance(e, Unsure) else f"could not read {os.path.basename(path)}")
            continue
        for m in marks:
            if m not in found and _comment(m) in lines:
                found[m] = path
        if len(found) == len(marks):
            break
    return found, unsure


def _block_span(lines, mark):
    """Where this call's block is in a note's lines: (first, last) line, the empty line before it
    included; None when it isn't there. Raises RuntimeError for a block without its end line that
    another marker doesn't bound (cut short, or edited): nothing of the owner's is ever guessed at."""
    start, end = _comment(mark), _comment("end " + mark)
    if start not in lines:
        return None
    i = lines.index(start)
    if end in lines[i:]:
        j = lines.index(end, i)
    else:
        nxt = next((k for k in range(i + 1, len(lines))
                    if lines[k].startswith("<!-- Call Recorder: [entry ") or lines[k].startswith("<!-- end Call Recorder: [entry ")), None)
        if nxt is None:
            raise RuntimeError("a call's block in the rolling notes has lost its end line: remove that block by hand")
        j = nxt - 1
        while j > i and not lines[j].strip():
            j -= 1
    if i > 0 and not lines[i - 1].strip():
        i -= 1
    return i, j


def roll_folder(c, d, v, p, root):
    """Adds this call's blocks to a folder destination's rolling notes. Returns how many it added.
    Raises (the delivery is tried again) when one may be in a note it couldn't look at."""
    try:
        return _roll_folder(c, d, v, p, root)
    except Unsure as e:
        raise RuntimeError(f"rolling notes not added: {e}") from None


def _roll_folder(c, d, v, p, root):
    todo = rollup.targets(c, d, v, p)
    if not todo:
        return 0
    top = rollup.options(v)["newest"] == "top"
    mark_of, unsure = _scan(root, [t["mark"] for t in todo])
    if unsure and any(t["mark"] not in mark_of for t in todo):
        # One not found may be in a note it couldn't read: never a second note beside it.
        raise Unsure(unsure[0])
    added = 0
    mark = rollup.entry_marker(d)
    for t in todo:
        path = mark_of.get(t["mark"])
        if not path:
            if not t["make"]:
                continue
            where = root if t["kind"] == "actions" else os.path.join(root, PEOPLE_DIR)
            if not os.path.isdir(where):
                os.mkdir(where, 0o700)
            stem, n = _rolling_name(t["title"]), 1
            path = os.path.join(where, stem + ".md")
            while os.path.lexists(path):
                n += 1
                path = os.path.join(where, f"{stem} ({n}).md")
            real = os.path.realpath(path)
            if os.path.commonpath([os.path.realpath(where), root]) != root or os.path.dirname(real) != os.path.realpath(where):
                raise RuntimeError("rolling note path left the folder")
            util.atomic_write_bytes(path, f"# {_md_line(t['title'])}\n{_comment(t['mark'])}\n".encode("utf-8", "replace"))
        text = _read(path)
        lines = text.split("\n")
        span = _block_span(lines, mark)
        if span and _comment("end " + mark) in lines[span[0]:span[1] + 1]:
            continue   # already there, whole
        if span:
            # Cut short (the run stopped while adding it): it goes, and is added again whole.
            text = "\n".join(lines[:span[0]] + lines[span[1] + 1:])
            util.atomic_write_bytes(path, text.encode("utf-8"))
        block = _entry_folder(d, t["head"], t["rows"])
        lines = text.split("\n")
        if top and _comment(t["mark"]) in lines:
            # At the top: the file is written again whole (a file can only grow at its end).
            at = lines.index(_comment(t["mark"])) + 1
            text = "\n".join(lines[:at]) + "\n" + block + "\n".join(lines[at:])
            util.atomic_write_bytes(path, text.encode("utf-8"))
        else:
            # At the bottom: only added to the end of the file (one write), never written again.
            with open(path, "ab") as f:
                f.write((("" if text.endswith("\n") or not text else "\n") + block).encode("utf-8", "replace"))
        added += 1
    return added


def unroll_folder(root, d):
    """Takes this call's blocks out of the rolling notes in a folder. True when none is left."""
    mark = rollup.entry_marker(d)
    ok = True
    for path in _rolling_files(root):
        if path is None:
            return False
        try:
            lines = _read(path).split("\n")
        except (Unsure, OSError):
            ok = False
            continue
        try:
            span = _block_span(lines, mark)
        except RuntimeError as e:   # edited by hand: the same next time, so not tried again
            print(f"{os.path.basename(path)}: {e}", file=sys.stderr)
            continue
        if not span:
            continue
        try:
            util.atomic_write_bytes(path, "\n".join(lines[:span[0]] + lines[span[1] + 1:]).encode("utf-8"))
        except OSError:
            ok = False
    return ok


def unroll(c, d, before, dest=None):
    """Takes a call's blocks out of the rolling notes of one destination it was delivered to (its
    .delivered.json entry `before`; `dest`: the destination's settings when they are still there).
    True when there is nothing left of it (or nothing was there)."""
    dest = dest if isinstance(dest, dict) else {}
    if before.get("type") == "folder":
        roots = []
        if isinstance(dest.get("path"), str) and dest["path"].strip():
            roots.append(os.path.realpath(os.path.expanduser(dest["path"].strip())))
        w = before.get("where")
        if isinstance(w, str) and w:
            roots.append(os.path.dirname(os.path.realpath(w)))   # where it went: the path may have changed since
        ok = True
        for root in dict.fromkeys(roots):
            if os.path.isdir(root):
                ok = unroll_folder(root, d) and ok
        return ok
    if before.get("type") == "apple-notes":
        if not rollup.on(dest):
            return True   # off for that destination (or it is gone): nothing was rolled that can be found
        return unroll_notes(dest, d)
    return True


UNROLL_PENDING = ".unroll-pending.json"
UNROLL_TRIES = 6   # the first try and the app's five retries of a delivery (20, 40, 60, 80 min, a start)


def unroll_delivered(c, d, state, dests):
    """Before a call goes out again (its type changed, or a rejoined part joined it): its blocks come
    out of the rolling notes of the folder and Notes destinations in `state` (.delivered.json): from
    a place it no longer goes to (not in `dests`), so nothing of it stays there; from a folder it
    still goes to, so they are written again with what the call holds now. A Notes destination it
    still goes to keeps the block as first written: taking it out sets the note's whole body
    through AppleScript (turning its checklists into bullets). One that fails is kept in
    UNROLL_PENDING and tried again by deliver(), before that destination gets anything new."""
    pending = _json(d, UNROLL_PENDING)
    pending = pending if isinstance(pending, dict) else {}
    for n, v in state.items():
        if not isinstance(v, dict) or v.get("type") not in ("folder", "apple-notes"):
            continue
        if n in dests and v.get("type") == "apple-notes":
            continue
        pending[n] = {k: v[k] for k in ("type", "where") if k in v}
    _unroll_pending(c, d, pending)


def _unroll_pending(c, d, pending):
    """Tries each pending removal (name → its .delivered.json entry); keeps the ones that failed.
    Returns their names."""
    settings = c.get("destinations") if isinstance(c.get("destinations"), dict) else {}
    left = {}
    for n, v in pending.items():
        if not isinstance(v, dict):
            continue
        try:
            gone = unroll(c, d, v, settings.get(n))
        except Exception as e:
            gone = False
            print(f"could not take the call's blocks out of the rolling notes in {n}: {type(e).__name__}", file=sys.stderr)
        if gone:
            continue
        tries = (v.get("tries") if isinstance(v.get("tries"), int) else 0) + 1
        if tries >= UNROLL_TRIES:
            # Never a call retried for good over it: said once, and left to the owner.
            print(f"gave up taking the call's blocks out of the rolling notes in {n} after {tries} tries: remove the "
                  f"ones ending with \"{rollup.entry_marker(d)}\" by hand", file=sys.stderr)
            continue
        left[n] = {**v, "tries": tries}
        print(f"could not take the call's blocks out of the rolling notes in {n} (action items, people): "
              "tried again later", file=sys.stderr)
    path = os.path.join(d, UNROLL_PENDING)
    if left:
        util.atomic_write_json(path, left, indent=1, ensure_ascii=False)
    elif os.path.exists(path):
        os.remove(path)
    return set(left)


SEND = {"folder": to_folder, "webhook": to_webhook, "apple-notes": to_apple_notes}


# ---------------------------------------------------------------- run

def deliver(c, d, again=False):
    """Deliver the call to each destination not done yet. Returns True when nothing is left to try
    (every one went through, or failed for good; `again` tries those once more)."""
    pend = os.path.join(d, PENDING)
    # Blocks still to be taken out of rolling notes (a type change or a rejoin that couldn't): first,
    # and that destination gets nothing new until they are.
    blocked = set()
    if os.path.exists(os.path.join(d, UNROLL_PENDING)):
        p = _json(d, UNROLL_PENDING)
        blocked = _unroll_pending(c, d, p if isinstance(p, dict) else {})
    util.keep_omitted(c, d)
    got = due(c, d)
    state = _json(d, STATE)
    state = state if isinstance(state, dict) else {}
    if not got or not got[1]:
        if any(not (isinstance(v, dict) and v.get("ok") is True) for v in state.values()):
            # Failures for places it no longer goes to: forget them, so nothing says "trying again".
            util.atomic_write_json(os.path.join(d, STATE), {k: v for k, v in state.items()
                                                            if isinstance(v, dict) and v.get("ok") is True},
                                   indent=1, ensure_ascii=False)
        if os.path.exists(os.path.join(d, SEND_ASK)):
            os.remove(os.path.join(d, SEND_ASK))   # nothing goes anywhere now: nothing to ask
        if blocked:
            open(pend, "w").close()   # tried again later, like a failed delivery
            return False
        if os.path.exists(pend):
            os.remove(pend)
        return True
    _, dests = got
    # A destination no longer in the settings is dropped, with any failure it had.
    state = {k: v for k, v in state.items() if k in dests}
    # Marked first: if anything below crashes, the app still knows a delivery is owed.
    open(pend, "w").close()
    ok = not blocked   # a removal still owed, even for a place it no longer goes to: tried again later
    answers = util.read_json(os.path.join(d, SEND_ANSWERS), {}, dict)
    asking = []
    for name, v in dests.items():
        before = state.get(name) if isinstance(state.get(name), dict) else {}
        if before.get("ok") is True:
            continue
        if v.get("shared") is True and util.personal_decision(d) == "private":
            state.pop(name, None)   # the owner kept this call from where others read it
            continue
        if v.get("when") == "ask":
            if answers.get(name) is not True:
                if answers.get(name) is not False:
                    asking.append(name)   # not owed until answered: neither sent nor a failure
                state.pop(name, None)   # no old failure shown for it
                continue
        if before.get("final") is True and not again and before.get("settings") == _mark(name, v):
            continue   # refused for good with these same settings: still shown as failed, not tried again
        now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
        if name in blocked:
            ok = False
            state[name] = {"ok": False, "type": v["type"], "at": now,
                           "error": "this call's old blocks are still in the rolling notes (tried again later)",
                           **{k: before[k] for k in ("where", "id", "sent") if before.get(k)}}
            continue
        try:
            res = SEND[v["type"]](c, d, name, v, before)
            state[name] = {"ok": True, "type": v["type"], "at": now, **res, "to": target_mark(v)}
            print(f"delivered to {name} ({v['type']}): {res.get('where', '')}")
        except Permanent as e:
            state[name] = {"ok": False, "final": True, "settings": _mark(name, v), "type": v["type"], "at": now,
                           "error": str(e)[:300]}
            print(f"could not deliver to {name} ({v['type']}): {e}; it refused the call, so this is not tried again "
                  f"(fix the destination, then run: deliver.py <call folder> --again)", file=sys.stderr)
        except Exception as e:
            ok = False
            state[name] = {"ok": False, "type": v["type"], "at": now, "error": str(e)[:300],
                           **{k: before[k] for k in ("where", "id", "sent") if before.get(k)}}
            print(f"could not deliver to {name} ({v['type']}): {e}", file=sys.stderr)
        util.atomic_write_json(os.path.join(d, STATE), state, indent=1, ensure_ascii=False)
    util.atomic_write_json(os.path.join(d, STATE), state, indent=1, ensure_ascii=False)
    if asking:
        # Rewritten only when it changes: its time is when the day without an answer started.
        if util.read_json(os.path.join(d, SEND_ASK), None, list) != asking:
            util.atomic_write_json(os.path.join(d, SEND_ASK), asking, mode=0o600)
        print("waiting for the owner's answer for " + ", ".join(asking))
    elif os.path.exists(os.path.join(d, SEND_ASK)):
        os.remove(os.path.join(d, SEND_ASK))
    if ok:
        os.remove(pend)
    return ok


def asks_for(c, d, t):
    """The destinations that ask every time where a call of type `t` goes (for the card the app shows
    before filing, when it asks about personal remarks too)."""
    import build_prompt
    route = build_prompt.routing(c, d, hold=False)
    names = _by_type(route["dest"], t) if isinstance(t, str) else None
    if names is None:
        names = route["dest_default"]
    return [n for n in names if n in route["destinations"] and route["destinations"][n].get("when") == "ask"]


if __name__ == "__main__":
    import cfg
    if len(sys.argv) == 2 and sys.argv[1] == "check-config":
        probs = check(cfg.load())
        for x in probs:
            print(x)
        sys.exit(1 if probs else 0)
    if len(sys.argv) == 4 and sys.argv[1] == "asks" and os.path.isdir(sys.argv[2]):
        print(json.dumps(asks_for(cfg.load(), os.path.abspath(sys.argv[2]), sys.argv[3])))
        sys.exit(0)
    if len(sys.argv) == 2 and sys.argv[1] == "owed":
        sys.exit(0 if configured(cfg.load()) else 1)
    if len(sys.argv) == 3 and sys.argv[1] == "name-transcript" and os.path.isdir(sys.argv[2]):
        if name_transcript(os.path.abspath(sys.argv[2])):
            print("names written into transcript.md")
        sys.exit(0)
    again = len(sys.argv) == 3 and sys.argv[2] == "--again"
    if not (len(sys.argv) == 2 or again) or not os.path.isdir(sys.argv[1]):
        sys.exit(__doc__)
    # Never holds the app's one processing slot for long (a destination that doesn't answer, text that
    # is slow to convert): stopped, it is a failed delivery, tried again later (.deliver-pending stays).
    import signal

    def _too_long(*_):
        print(f"delivery took over {RUN_LIMIT // 60} min; stopped (tried again later)", file=sys.stderr)
        raise SystemExit(EXIT_FAILED)
    signal.signal(signal.SIGALRM, _too_long)
    signal.alarm(RUN_LIMIT)
    sys.exit(0 if deliver(cfg.load(), os.path.abspath(sys.argv[1]), again) else EXIT_FAILED)
