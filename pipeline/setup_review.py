#!/usr/bin/env python3
"""Takes Set up with Claude's edited copy of the settings into the live settings file
(scripts/setup-with-claude.sh runs this at the end of every setup run).

  setup_review.py <mode> <text> <copy> <config.json> <snapshot> <work folder> [hangup]

The copy is compared with the snapshot taken when the run started; only what Claude changed is
taken, over the settings file as it is now (a key the owner changed meanwhile stays theirs), and
only if the result adds no problem cfg.check finds.
  auto <mcp list>   no one there: only a few keys, each checked and cleaned; nothing that runs a
                    program or sends calls anywhere, and aboutUs and the call types' descriptions
                    short (the prompts quote them as data, build_prompt.as_data).
  ask               a conversation: a few keys that only change wording or timing (ALLOW) are taken
                    as they are; every other change is shown in full, old and new, and taken only
                    after a yes typed in this Terminal.
  request <text>    one request, no conversation: a key outside ALLOW is taken without asking only
                    when the request itself names it and every value its new value changes
                    (request_names); otherwise it is asked about here when there is a Terminal, else
                    left out.
  pending           the changes a closed Terminal window left unreviewed (config.pending.json,
                    written by a hangup run), asked about one by one.
With `hangup` (the Terminal window was closed, so nobody can be asked), or after Ctrl-C at a
question, what would have been asked is saved to config.pending.json beside the settings, and the
next setup run offers it.
"""
import json
import os
import re
import signal
import sys
import unicodedata
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cfg as cfgmod  # noqa: E402
import util  # noqa: E402

GONE = object()   # a key that isn't there (or was removed)
# Keys taken without asking: they only change wording the prompts quote as data (aboutUs, a call
# type's description: build_prompt.as_data), or how long a card stays on screen. Not keyboard
# shortcuts: a key the recorder holds is taken from every other app, so the owner sees it first. Never what is recorded or kept, where calls and their data go, what runs or is looked
# up, or anything that goes into a prompt as instructions. Every other key, unknown ones too, is
# shown to the owner first. callTypes is here only while no type name is added or removed (review).
ALLOW = {"aboutUs", "callTypes", "readyPopupSeconds", "joinPopupSeconds", "joinPopupMinutesBefore", "briefSeconds"}
# A one-line request can't give these: where calls go (a place word), which AI company, and any
# switch. Always asked (left out with no Terminal).
ALWAYS_ASK = {"sharing", "sharingDefault", "personalCalls", "aiProvider"}
# Names the owner picks for these entries are labels, not values: what counts is the entry itself.
NAMED = {"destinations", "notionDatabases"}
# Phrases that name a key in a request, besides the key itself ("briefCommand" or "brief command").
# Only phrases that mean that setting: never a word any request could use for something else
# ("folder", "video", "seconds", "tool", "name", "app", "type"), so a request about one thing
# can't carry a value into another key.
LABELS = {
    "briefCommand": ("brief command",), "destinations": ("destination", "webhook", "obsidian", "notes folder", "apple notes"),
    "notionCallsURL": ("calls database", "team database", "shared database"),
    "notionCallsDatabase": ("calls database", "team database", "shared database"),
    "privateNotionURL": ("private database", "private calls database"), "privateNotionDatabase": ("private database", "private calls database"),
    "notionDatabases": ("notion database", "database"),
    "extraTools": ("extra tool", "filing tool", "lookup tool"), "briefTools": ("brief tool", "brief lookup tool"),
    "claudePath": ("claude path",), "codexPath": ("codex path",),
    "recordingsDir": ("recordings folder", "recordings directory"), "linkedinConnections": ("linkedin connections", "linkedin export"),
    "briefLinkedIn": ("linkedin",),
    "followUpAccount": ("follow-up account", "followup account"), "followUpGmailDraft": ("gmail draft",), "followUpStyle": ("follow-up style", "followup style"), "followUpLearnStyle": ("learn style", "learned style", "email style", "writing style", "learns your style"),
    "calendarLinks": ("calendar link",), "calendarConnector": ("calendar connector",), "outputLanguage": ("language",),
    "feedbackHeading": ("feedback heading",), "callTypes": ("call type", "category", "categories"),
    "minimumCallSeconds": ("minimum call", "shortest call", "calls shorter than"),
    "deleteVideoAfterDays": ("delete video", "delete the video", "keep video", "keep the video"),
    "callApps": ("call app",), "ignoredApps": ("ignored app", "ignore app"), "ownerName": ("my name", "owner name"),
    "feedbackCallTypes": ("feedback", "coaching"), "followUpCallTypes": ("follow-up", "followup"),
    "followUpOpenIn": ("follow-up", "followup", "drafts open", "open drafts"), "teammates": ("teammate", "colleague"),
    "shortcuts": ("shortcut", "hotkey", "keyboard shortcut"),
}
LONG = 300   # a value longer than this (as JSON) is shown as a list of what changes, never cut


def review(k, old, new):
    """Whether a change of key k is shown to the owner first: every key outside ALLOW, and
    callTypes when a type name is added or removed (that decides where calls go)."""
    if k == "callTypes":
        return not (isinstance(old, dict) and isinstance(new, dict) and set(old) == set(new))
    return k not in ALLOW


def shown(v):
    """A value as one line of JSON, with every invisible, control or direction-changing character
    written out (\\u202e), so what is read on screen is what is saved."""
    def plain(ch):
        cat = unicodedata.category(ch)
        if ch == " " or cat[0] not in "CZ":
            return ch
        return f"\\u{ord(ch):04x}" if ord(ch) < 0x10000 else f"\\U{ord(ch):08x}"
    return "".join(map(plain, json.dumps(v, ensure_ascii=False)))


def name(k):
    """A key name as it is printed: written out like a value, so it can't change the screen."""
    return shown(k)[1:-1]


def flat(v, path=()):
    """Every value under v by its path, a tuple of key names and list positions: ("destinations",
    "crm", "url"), ("briefCommand", 0). A key named "include[0]" is never the path of a list item."""
    if isinstance(v, dict) and v:
        out = {}
        for k, x in v.items():
            out.update(flat(x, path + (k,)))
        return out
    if isinstance(v, list) and v:
        out = {}
        for i, x in enumerate(v):
            out.update(flat(x, path + (i,)))
        return out
    return {path: v}


def label(path):
    """A path as it is printed: destinations.crm.url, briefCommand[0]."""
    out = ""
    for p in path:
        out += f"[{p}]" if isinstance(p, int) else ("." if out else "") + name(p)
    return out


def diff_lines(k, old, new):
    """What a change of key k does, every part of it in full: a short value as now / new, a long
    one as one line per value it adds (+), changes (~) or removes (-)."""
    if (old is GONE or len(shown(old)) <= LONG) and (new is GONE or len(shown(new)) <= LONG):
        return [f"  now: {UNSET if old is GONE else shown(old)}",
                f"  new: {'(removed)' if new is GONE else shown(new)}"]
    a = {} if old is GONE else flat(old, (k,))
    b = {} if new is GONE else flat(new, (k,))
    lines = [f"  + {label(p)}: {shown(x)}" for p, x in b.items() if p not in a]
    lines += [f"  ~ {label(p)}: {shown(a[p])} → {shown(x)}" for p, x in b.items() if p in a and a[p] != x]
    lines += [f"  - {label(p)}: {shown(x)}" for p, x in a.items() if p not in b]
    return ([f"  (the whole of {name(k)} is removed)"] if new is GONE else []) + lines


def lookalike_lines(new):
    """An address or email in the new value with letters outside plain a-z (a Cyrillic "о" reads as
    an "o"): said on its own line, with the host as it really is (punycode, xn--…)."""
    out = []
    for x in flat(new).values() if new is not GONE else ():
        if not (isinstance(x, str) and ("://" in x or "@" in x) and not x.isascii()):
            continue
        host = urllib.parse.urlsplit(x).hostname if "://" in x else x.rsplit("@", 1)[-1]
        try:
            real = (host or "").encode("idna").decode("ascii")
        except (UnicodeError, ValueError):
            real = (host or "").encode("ascii", "backslashreplace").decode("ascii")
        out.append(f"  ! {shown(x)} has letters that aren't plain a-z: its host is really {real}")
    return out


def added(k, old, new):
    """What a one-line request has to give word for word for this change: every value that differs
    from the old value at the same path (so a link moved from one entry to another counts), and,
    outside NAMED, every entry name that is new."""
    if new is GONE:
        return set()
    if k == "callTypes":   # only the names: the descriptions are quoted as data
        return set(new if isinstance(new, dict) else ()) - set(old if isinstance(old, dict) else ())
    a = {} if old is GONE else flat(old)
    seen = {p[:i] for p in a for i in range(len(p) + 1)}
    out = set()
    for p, x in flat(new).items():
        if p in a and a[p] == x and type(a[p]) is type(x):
            continue
        if not (isinstance(x, (dict, list)) and not x):   # an empty object or list adds no value
            out.add(x if isinstance(x, str) else json.dumps(x))
        if k not in NAMED:
            out |= {seg for i, seg in enumerate(p) if isinstance(seg, str) and p[:i + 1] not in seen}
    return out


# Around a value in the request: white space, quotes and brackets, or punctuation that ends a
# sentence (followed by white space or the end), never a character that could go on with a link,
# an address or a path ("…co" is not "…co.il", "/bin/brief" is not "/bin/brief.sh").
BEFORE = r"(?:^|(?<=[\s\"'(<\[{,]))"
AFTER = r"(?=$|[\s\"')>\]}]|[.,;:!?](?:$|[\s\"')>\]}]))"


def said(word, request):
    """word is in the request as a whole word (or phrase): not a piece of a longer one."""
    return bool(word.strip()) and re.search(BEFORE + re.escape(word) + AFTER, request) is not None


def request_names(k, old, new, request):
    """A one-line request gave this change itself: it names the key, and every word the new value
    adds is in it whole. Never a removal, a switch, or a key in ALWAYS_ASK."""
    if new is GONE or k in ALWAYS_ASK:
        return False
    if old is not GONE and set(flat(old)) - set(flat(new)):   # something in it removed
        return False
    if any(isinstance(x, bool) or x is None or x == "" for x in flat(new).values()):
        return False
    low = request.lower()
    spaced = re.sub(r"(?<=[a-z])(?=[A-Z])", " ", k).lower()
    if not any(said(w, low) or said(w + "s", low) for w in (k.lower(), spaced, *LABELS.get(k, ()))):
        return False
    return all(said(w, request) for w in added(k, old, new))


class NoTerminal(Exception):
    pass


def say(*a):
    """print, which never fails: after the Terminal window closes there is nowhere to print to."""
    try:
        print(*a, flush=True)
    except (OSError, ValueError):
        pass


HANGUP = False    # the Terminal window was closed, or Ctrl-C: nobody is asked now, what needs an OK is kept
STOPPED = False   # it was Ctrl-C (the owner is still there to read what happened)
ASKABLE = True    # False once there turned out to be no Terminal to ask in
READING = False   # waiting for the owner's answer
NO_TERMINAL = "it needs your OK, and there was no Terminal to ask in"
STOPPED_AT = "it needs your OK, and you pressed Ctrl-C"
CTRL_D = "you pressed Ctrl-D, which counts as no"
UNSET = "(not set)"   # how a key that isn't in the settings reads at the question


def hung_up(sig, _):
    """The Terminal window closed, the run was stopped, or Ctrl-C was pressed while this ran: nobody
    is asked any more, and what still needs an OK is kept for the next run (main). Outside a
    question it only sets the flag, so a Ctrl-C never stops a save halfway."""
    global HANGUP, STOPPED
    HANGUP = True
    STOPPED = STOPPED or sig == signal.SIGINT
    if READING:
        raise NoTerminal()


def confirm(k, old, new):
    """Shows the whole change and asks for a yes typed in the Terminal: True, False, or None for
    Ctrl-D; NoTerminal when nobody can answer. The change and the question go to the Terminal
    itself, so sending the output to a file can't hide what is asked about."""
    global READING, ASKABLE
    if HANGUP or not ASKABLE:
        raise NoTerminal()
    try:
        tty_in, tty_out = open("/dev/tty"), open("/dev/tty", "w")
    except OSError:
        ASKABLE = False   # nobody to ask: not for the keys after this one either
        raise NoTerminal() from None
    with tty_in, tty_out:
        lines = diff_lines(k, old, new)
        text = [f"\n{name(k)} would change. Check it is what you asked for: settings like this decide what is recorded, "
                "what runs on this Mac, where your calls go, or what every later call is told:", *lines, *lookalike_lines(new)]
        links = sorted({shown(w) for w in added(k, old, new) if not re.fullmatch(r"[\w .-]{0,40}", w)})
        if len(lines) > 6 and links:
            # A long list scrolls: the addresses, paths and commands again, right above the question.
            text.append("  Links, addresses, paths and commands it adds (all of them):\n" + "\n".join("    " + w for w in links))
        try:
            tty_out.write("\n".join(text) + "\nTake this change? [y/N] ")
            tty_out.flush()
            READING = True
            try:
                a = tty_in.readline()
            finally:
                READING = False
        except OSError:
            raise NoTerminal() from None
    if HANGUP:   # the signal came between the answer and here
        raise NoTerminal()
    if not a:   # Ctrl-D: the owner is there, and gave no yes
        return None
    return a.strip().lower() in ("y", "yes")


def clean(t, limit):
    t = re.sub(r"https?://\S+|\b[\w-]+(\.[\w-]+)*\.[a-z]{2,}(/\S*)?", "", t, flags=re.I)   # no links or bare domains
    t = t.replace("`", "'").replace("{{", "").replace("}}", "")
    return " ".join(t.split())[:limit].strip()


def auto_taken(new, live, mcp_list):
    """The few keys an unattended run may set, each checked and cleaned."""
    taken = {}
    a = new.get("aboutUs")
    if isinstance(a, str) and clean(a, 600):
        taken["aboutUs"] = clean(a, 600)
    ct = new.get("callTypes")
    if isinstance(ct, dict) and 0 < len(ct) <= 10 and all(
            isinstance(k, str) and re.fullmatch(r"[a-z][a-z0-9_]{0,29}", k) and isinstance(v, str) for k, v in ct.items()):
        taken["callTypes"] = {k: clean(v, 200) for k, v in ct.items()}
    fb = new.get("feedbackCallTypes")
    if isinstance(fb, list) and all(isinstance(x, str) and x in taken.get("callTypes", live.get("callTypes", {})) for x in fb):
        taken["feedbackCallTypes"] = fb
    fh = new.get("feedbackHeading")
    if isinstance(fh, str) and clean(fh, 60):
        taken["feedbackHeading"] = clean(fh, 60)
    cl = new.get("callLanguage")
    if isinstance(cl, str) and re.fullmatch(r"auto|[a-z]{2,3}", cl):
        taken["callLanguage"] = cl
    ol = new.get("outputLanguage")
    if isinstance(ol, str) and re.fullmatch(r"[A-Za-z][A-Za-z ]{1,29}", ol):
        taken["outputLanguage"] = ol
    # Where follow-up drafts open: never "off" from here (turning the feature off is the owner's call).
    import followup
    fo = new.get("followUpOpenIn")
    if isinstance(fo, str) and fo in followup.TARGETS and fo != "off":
        taken["followUpOpenIn"] = fo
    fa = new.get("followUpAccount")
    if isinstance(fa, str) and followup.EMAIL.fullmatch(fa.strip()):
        taken["followUpAccount"] = fa.strip()
    # Brief sources: shown on the owner's screen when a call starts; the brief itself reaches the call's
    # page only as prep.py cuts it (briefInNotes). Notion and
    # email from whether the connector is connected now (never from Claude's word). Never lookup tools
    # (briefTools) from Claude's copy: discover_tools.py picks those by their names after this.
    import integrations
    servers = integrations.parse_mcp_list(mcp_list)
    if servers:
        integrations.save_connectors(mcp_list)
        for key, server in (("briefNotion", "Notion"), ("briefEmail", "Gmail")):
            if key not in live and servers.get("claude.ai " + server):
                taken[key] = True
    return taken


def reviewed(mode, request, new, before, live, broken):
    """Every key Claude changed in its copy, those that need it reviewed as described above:
    (taken, left out and why, left out for want of a Terminal)."""
    taken, left, unasked = {}, {}, {}
    for k in sorted(set(new) | set(before)):
        old, value = before.get(k, GONE), new.get(k, GONE)
        if old == value:
            continue
        if not broken and live.get(k, GONE) != old:
            left[k] = "changed elsewhere while this ran"
            continue
        if mode != "pending" and not review(k, old, value):
            taken[k] = value
            continue
        if mode == "request" and request_names(k, old, value, request):
            taken[k] = value
            continue
        try:
            a = confirm(k, old, value)
        except NoTerminal:
            unasked[k] = value
            left[k] = STOPPED_AT if STOPPED else NO_TERMINAL
            continue
        if a:
            taken[k] = value
        else:
            left[k] = CTRL_D if a is None else "you said no"
    return taken, left, unasked


def save(taken, before, mode, declined, start_over, path):
    """Writes the taken keys over the settings file as it is now (cfg.edit: config.lock held,
    written only if nothing changed it meanwhile, and only if this adds no problem cfg.check finds).
    When something was left out, a key that needs it (a `sharing` rule naming a destination you
    said no to) is left out too, with the problem it would have made: (cfg.edit's answer, kept
    keys, {left-out dependent: why}).
    start_over: the settings file didn't read; it is replaced by these settings (the last ones that
    read, or {}) with the taken keys over them."""
    kept, dropped = [], {}

    def merge(data):
        if start_over is not None and not data:
            data.update(json.loads(json.dumps(start_over)))
        now = dict(data)
        # A key the owner changed while this ran: theirs stays.
        kept[:] = [k for k in taken if start_over is None and now.get(k, GONE) != before.get(k, GONE)]
        dropped.clear()
        for k, v in taken.items():
            if k in kept:
                continue
            if v is GONE:
                data.pop(k, None)
            else:
                data[k] = v
        if mode == "auto" and [p for p in cfgmod.check(data) if p not in cfgmod.check(now)]:
            # Most often new call types that the existing `sharing` doesn't name: keep the old types then.
            for k in ("callTypes", "feedbackCallTypes"):
                if k in now:
                    data[k] = now[k]
                else:
                    data.pop(k, None)
                if k in taken and k not in kept:
                    kept.append(k)
        elif declined:
            fix_dependents(data, now, [k for k in taken if k not in kept], dropped)

    return cfgmod.edit(merge, path, start_over=start_over is not None), kept, dropped


def fix_dependents(data, now, keys, dropped):
    """Puts back, one key at a time, the taken keys whose change makes a problem cfg.check finds
    (most often one that names something the owner said no to), until there is none left."""
    def new_problems():
        base = cfgmod.check(now)
        return [p for p in cfgmod.check(data) if p not in base]

    def undo(k):
        if k in now:
            data[k] = now[k]
        else:
            data.pop(k, None)

    probs = new_problems()
    while probs:
        # The keys a problem names first.
        order = sorted((k for k in keys if k not in dropped), key=lambda k: not any(k in p for p in probs))
        for k in order:
            saved = data.get(k, GONE)
            undo(k)
            after = new_problems()
            if len(after) < len(probs):
                dropped[k] = probs[0] if len(probs) == 1 else "; ".join(p for p in probs if p not in after)[:200] or probs[0]
                probs = after
                break
            if saved is GONE:
                data.pop(k, None)
            else:
                data[k] = saved
        else:
            return


def save_pending(unasked, before, path, only=False):
    """Keeps what nobody could be asked about for the next setup run (config.pending.json, 0600).
    only: the file holds exactly these keys afterwards (a pending review: what was answered, yes or
    no, is gone from it, so the next run doesn't ask it again)."""
    pend = {} if only else util.read_json(path, {})
    b, a = pend.get("before", {}) if isinstance(pend.get("before"), dict) else {}, \
        pend.get("after", {}) if isinstance(pend.get("after"), dict) else {}
    for k, v in unasked.items():
        b.pop(k, None)
        a.pop(k, None)
        if before.get(k, GONE) is not GONE:
            b[k] = before[k]
        if v is not GONE:
            a[k] = v
    util.atomic_write_json(path, {"before": b, "after": a}, indent=2, ensure_ascii=False)


def auto_summary(taken, out, work):
    # The app shows auto-summary.txt to the owner: say plainly which brief sources were turned on
    # for them (nobody was asked), and how to turn them off. Only what really went into the settings.
    names = {"briefNotion": "Notion search", "briefEmail": "Email history (Gmail)"}
    on = [names[k] for k in names if taken.get(k) is True and out.get(k) is True]
    if on:
        keys = [k for k in names if k in taken and out.get(k)]
        with open(os.path.join(work, "auto-summary.txt"), "a") as f:
            f.write("\n\nTurned on for the brief when a call starts: " + ", ".join(on) + ". These are connected on your Claude "
                    "account, so the brief now looks up the people on a call there; what it finds is shown only on your screen, "
                    "and on the call's page only as the brief's Before the call section (all of it only when the page stays yours; "
                    "briefInNotes turns that off). To turn one off: Settings → Before a call → its Change… button, or tell Set up with "
                    "Claude (for example \"turn off email lookups in the brief\"); in the settings file "
                    + " and ".join(keys) + (" are" if len(keys) > 1 else " is") + " what to change (briefNotion / briefEmail to false).\n")


def main(argv):
    global HANGUP, UNSET
    mode, arg, edit, cfg, snap, work = argv[:6]
    HANGUP = len(argv) > 6 and argv[6] == "hangup"
    for s in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
        signal.signal(s, hung_up)
    pending = os.path.join(os.path.dirname(cfg), "config.pending.json")
    live = util.read_json(cfg, None, dict)
    if mode == "pending":
        if live is None:
            # The waiting changes were made against settings that read: they wait until the file does again.
            say("Your settings file doesn't read as JSON, so the changes waiting for your OK wait a little longer: "
                "nothing was changed. Fix the file (Set up with Claude can), and they are asked about at the next run.")
            return 1
        p = util.read_json(edit, {})
        new, before = p.get("after", {}), p.get("before", {})
        if not (isinstance(new, dict) and isinstance(before, dict)):
            os.remove(edit)
            return 0
    else:
        try:
            new = json.load(open(edit))
            assert isinstance(new, dict)
        except Exception:
            say("Settings not changed: the edited copy doesn't read as one JSON object.")
            return 1
        before = util.read_json(snap, None, dict)
    # A settings file that didn't read when this started (the owner asked Claude to fix it): Claude's
    # repaired copy is compared with the last settings that read (config.last-good.json, the ones the
    # app has been using meanwhile), and replaces the file once every change from those is OK'd.
    broken = mode != "auto" and (before is None or live is None)
    base = None
    if broken:
        base = util.read_json(os.path.join(os.path.dirname(cfg), "config.last-good.json"), {}, dict) or {}
        before, live = base, base
        if HANGUP:
            say("Settings not changed: the settings file doesn't read as JSON, and nobody is here to review the repaired copy.")
            return 1
        if base:
            say("Your settings file doesn't read as JSON. Claude's repaired copy is compared with the last settings that read "
                "(the ones the app has been using): only what differs from them is asked about below.")
        else:
            UNSET = "(your settings file doesn't read, so nothing is known about this key)"
            say("Your settings file doesn't read as JSON, and there is no earlier copy that does: "
                "everything in Claude's repaired copy counts as new below.")
    if mode == "auto":
        before, live = before or {}, live or {}
        taken, left, unasked = auto_taken(new, live, arg), {}, {}
    else:
        taken, left, unasked = reviewed(mode, arg, new, before, live, broken)
    if STOPPED:
        say("\nStopped (Ctrl-C): nothing more is asked. What needs no OK, and what you already said yes to, is saved now.")
    if broken and unasked:
        say("Settings not changed: the settings file doesn't read as JSON, and the repaired copy needs your OK in Terminal. "
            "Run Set up with Claude again in Terminal, or fix the file by hand (Settings → AI and updates → Edit settings file…).")
        return 1
    declined = [k for k, why in left.items() if why in ("you said no", CTRL_D, NO_TERMINAL, STOPPED_AT)]
    if broken:
        try:
            raw = open(cfg, "rb").read()
            util.atomic_write_bytes(os.path.join(work, "config-unreadable.json"), raw, 0o600)
            say("The old file is kept as " + os.path.join(work, "config-unreadable.json") + ".")
        except OSError:
            pass
    msg, kept, dropped = save(taken, before, mode, declined, base, cfg)
    if msg != "saved":
        say("Settings not changed: " + msg.split("not saved: ", 1)[-1])
        if mode == "pending":   # what was said no to is gone; a yes that didn't save waits with the rest
            save_pending({**taken, **unasked}, before, edit, only=True)
        elif unasked:
            save_pending(unasked, before, pending)
        return 1
    out = util.read_json(cfg, {})
    for k in kept:
        taken.pop(k)
        left[k] = "changed elsewhere while this ran"
    for k, why in dropped.items():
        taken.pop(k)
        left[k] = "it needs a change that was left out: " + why
    if mode == "auto":
        with open(os.path.join(work, "auto-taken.txt"), "w") as f:
            f.write(", ".join(taken))
        auto_summary(taken, out, work)
        return 0
    for k, why in sorted(left.items()):
        say(f"Left out: {name(k)} (unchanged: {why}).")
    other = sorted(name(k) for k in taken if not review(k, before.get(k, GONE), taken[k]))
    if mode == "request":
        # Every key taken on the request's word, with its new value: the owner sees what it was read as.
        other = sorted(other + [f"{name(k)} = {'(removed)' if v is GONE else shown(v)}" for k, v in taken.items()
                                if review(k, before.get(k, GONE), v)])
    if other and mode != "pending":
        say("Also changed: " + ", ".join(other) + ".")
    if mode == "pending":
        if unasked:
            say("Still waiting for your OK: run Set up with Claude again in Terminal.")
            save_pending(unasked, before, edit, only=True)
        else:
            os.remove(edit)
    elif unasked and HANGUP:
        save_pending(unasked, before, pending)
        say(f"Kept for your OK: {', '.join(sorted(map(name, unasked)))}. The next Set up with Claude asks about them first.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
