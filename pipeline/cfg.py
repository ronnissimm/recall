#!/usr/bin/env python3
"""Settings and per-Mac state for the pipeline scripts.

  cfg.py get <key>        print one setting ("" when unset)
  cfg.py mac              print this Mac's number (made once, at random)
  cfg.py delay [dir]      seconds to hold a call's first filing attempt (see defer_seconds)
  cfg.py learn <call dir> remember the other Macs that call's session saw in the database
  cfg.py check [file]     check a settings file; prints each problem, exit 1 if any
  cfg.py set-notion <link>  file calls into this Notion database (the welcome window's "Use this")
"""
import copy
import json
import os
import re
import secrets
import sys
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import notion_ids  # noqa: E402
import util  # noqa: E402

SUPPORT = os.path.expanduser("~/Library/Application Support/CallRecorder")
PEERS = os.path.join(SUPPORT, "peers.json")
FORGET_AFTER = 60 * 86400   # a Mac not seen for two months no longer counts


def config_path():
    """The settings file to change: CALLREC_CONFIG (tests), else config.json."""
    return os.environ.get("CALLREC_CONFIG") or os.path.join(SUPPORT, "config.json")


def load():
    """config.json; if someone left it half-edited, the last copy the app could read."""
    override = os.environ.get("CALLREC_CONFIG")   # tests
    for p in ([override] if override else [os.path.join(SUPPORT, n) for n in ("config.json", "config.last-good.json")]):
        try:
            with open(p) as f:
                c = json.load(f)
            if isinstance(c, dict):
                return c
        except Exception:
            continue
    return {}


_hw = None


def hardware_uuid():
    """This Mac's IOPlatformUUID ("" when it can't be read). CALLREC_HW_UUID: tests."""
    global _hw
    if _hw is None:
        v = os.environ.get("CALLREC_HW_UUID")
        if v is None:
            import subprocess
            try:
                out = subprocess.run(["/usr/sbin/ioreg", "-rd1", "-c", "IOPlatformExpertDevice"],
                                     capture_output=True, text=True, timeout=10).stdout
                m = re.search(r'"IOPlatformUUID"\s*=\s*"([0-9A-Fa-f-]{36})"', out)
                v = m.group(1) if m else ""
            except Exception:
                v = ""
        _hw = v.strip().upper()
    return _hw


def mac_number():
    """Six digits that tell this Mac from every other one filing into the same database.
    Owner names can repeat (two Danas, a shared settings file); this cannot be set by mistake.
    The number is bound to this Mac's hardware id (mac-number.machine): a copy of the support
    folder on another Mac (Migration Assistant) gets a new number there, while this Mac keeps
    its own. A number made before the binding existed is kept and bound on first use."""
    if os.environ.get("CALLREC_MAC_NUMBER", "").isdigit():   # tests: pretend to be another Mac
        return int(os.environ["CALLREC_MAC_NUMBER"])
    import fcntl
    path = os.path.join(SUPPORT, "mac-number")
    bound = path + ".machine"
    hw = hardware_uuid()
    os.makedirs(SUPPORT, exist_ok=True)
    fd = os.open(path + ".lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            n = int(open(path).read().strip())
        except Exception:
            n = 0
        try:
            was = open(bound).read().strip().upper()
        except OSError:
            was = ""
        if 100000 <= n <= 999999 and not (hw and was and was != hw):
            if hw and not was:
                util.atomic_write_bytes(bound, hw.encode())
            return n
        # None yet, unreadable, or copied from another Mac: make this Mac's own.
        n = 100000 + secrets.randbelow(900000)
        util.atomic_write_bytes(path, str(n).encode())
        if hw:
            util.atomic_write_bytes(bound, hw.encode())
        return n
    finally:
        os.close(fd)


def _peer_entries():
    """peers.json: {number: {"seen": last time, "day": first day, "call": first call folder,
    "confirmed": bool}}. An older file's bare times were learned before the rule below: they count."""
    try:
        p = json.load(open(PEERS))
    except Exception:
        return {}
    now, out = time.time(), {}
    for k, v in (p.items() if isinstance(p, dict) else ()):
        try:
            e = {"seen": float(v), "confirmed": True} if isinstance(v, (int, float)) else dict(v, seen=float(v["seen"]))
            if now - e["seen"] < FORGET_AFTER:
                out[int(k)] = e
        except Exception:
            continue
    return out


def peers():
    """The other Macs that count: {number: last seen}."""
    return {n: e["seen"] for n, e in _peer_entries().items() if e.get("confirmed") is True}


def learn(call_dir):
    """The session reports the Mac numbers it saw on other pages (result.json / waiting.json).
    That text comes from a model that read the call, so only well-formed numbers are kept, and
    all they can ever do is delay a first filing attempt by a few minutes. A number counts only
    once two different calls on two different days have named it: one call steered into naming
    made-up low numbers can't slow every later call for two months."""
    me, seen = mac_number(), set()
    for name in ("result.json", "waiting.json", "ask.json"):
        try:
            got = json.load(open(os.path.join(call_dir, name))).get("other_macs", [])
        except Exception:
            continue
        for n in got if isinstance(got, list) else []:
            try:
                n = int(str(n).lstrip("#"))
            except ValueError:
                continue
            if 100000 <= n <= 999999 and n != me:
                seen.add(n)
    if not seen:
        return
    p, now = _peer_entries(), time.time()
    day, call = time.strftime("%Y-%m-%d", time.localtime(now)), os.path.basename(os.path.abspath(call_dir))
    for n in sorted(seen)[:20]:
        e = p.get(n) or {"day": day, "call": call, "confirmed": False}
        if not e.get("confirmed") and e.get("day") != day and e.get("call") != call:
            e["confirmed"] = True
        p[n] = {**e, "seen": now}
    p = dict(sorted(p.items(), key=lambda kv: -kv[1]["seen"])[:50])
    util.atomic_write_json(PEERS, {str(k): v for k, v in p.items()})


def defer_seconds(call_dir=None):
    """When other Macs file into the same database, the same call reaches several of them at
    about the same time. Each waits 5 minutes for every known Mac with a lower number, so the
    first claim is usually on the page before the next Mac looks. Alone: no wait. Nor for a call
    (`call_dir`) no teammate was on (teammate_maybe_on): no other Mac has it."""
    me = mac_number()
    wait = min(300 * sum(1 for n in peers() if n < me), 900)
    if wait and call_dir and not teammate_maybe_on(call_dir, load()):
        return 0
    return wait


# Mailbox providers anyone can sign up to: sharing one says nothing about being a teammate.
PUBLIC_MAIL = {"gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "icloud.com", "me.com",
               "mac.com", "yahoo.com", "proton.me", "protonmail.com", "aol.com", "gmx.com", "mail.com", "fastmail.com"}


def teammate_maybe_on(call_dir, c):
    """Whether a teammate's Mac may have recorded this call too. Only a call whose guest list is
    known (meta.json `invitees`, from the calendar invite) and that names none of the `teammates`
    is known to be this Mac's alone. Unsure is "may be", and the call waits as before: no
    `teammates` setting or no guest list (a WhatsApp call, a meeting without an invite), a list
    that may be cut short (20 guests), a guest with no name when a teammate is known by name
    only, or with no address when one is known by address only."""
    import unicodedata

    def words(s):
        s = unicodedata.normalize("NFKD", str(s or ""))
        s = "".join(ch for ch in s if not unicodedata.combining(ch)).casefold()
        return frozenset(re.findall(r"[^\W_]+", s))

    tm = [t.strip() for t in (c.get("teammates") if isinstance(c.get("teammates"), list) else [])
          if isinstance(t, str) and t.strip()]
    mails = {t.casefold() for t in tm if "@" in t}
    names = [w for w in (words(t) for t in tm if "@" not in t) if w]
    # A company's own domain (not a public mailbox): anyone else on it may be a teammate too.
    domains = {m.rpartition("@")[2] for m in mails} - PUBLIC_MAIL
    inv = util.read_json(os.path.join(call_dir, "meta.json"), {}).get("invitees")
    # The app keeps at most 20 people of an invite, the owner among them: a longer list is cut.
    if not (mails or names) or not isinstance(inv, list) or not inv or len(inv) >= 18:
        return True
    addr = r"[^\s<>,;]+@[^\s<>,;]+"
    for i in inv:
        if not isinstance(i, dict):
            return True
        name, mail = str(i.get("name") or ""), str(i.get("email") or "")
        found = {m.casefold() for m in re.findall(addr, f"{name} {mail}")}
        said = words(re.sub(addr, " ", re.sub(r"<[^>]*>", " ", name)))
        if found & mails or any(n <= said for n in names) or any(m.rpartition("@")[2] in domains for m in found):
            return True
        # Known only one way and this guest can't be checked that way: may be them.
        if (names and not said) or (mails and not found):
            return True
    return False


SHORTCUT_NAMES = ("explain", "summarize", "menu")


def _shortcut(text):
    """(modifiers, key) of a shortcut written any way ("ctrl+E", "⌃e", "Control + E"), the same
    grammar as the app (Hotkey.swift); None when a part before the key isn't a modifier."""
    s = text.strip()
    mods = set()
    sym = {"⌃": "ctrl", "⌥": "opt", "⌘": "cmd", "⇧": "shift"}
    while s and s[0] in sym:
        mods.add(sym[s[0]])
        s = s[1:]
    *parts, key = [p.strip() for p in s.split("+")]
    names = {"ctrl": "ctrl", "control": "ctrl", "opt": "opt", "option": "opt", "alt": "opt",
             "cmd": "cmd", "command": "cmd", "shift": "shift", **sym}
    for p in parts:
        if p == "":
            continue
        if p.lower() not in names:
            return None
        mods.add(names[p.lower()])
    return frozenset(mods), key.upper()


def shortcut_ok(text):
    """Modifiers (ctrl/opt/cmd/shift, or ⌃⌥⌘⇧) and a letter, digit or F1–F20; a letter or digit
    needs a modifier other than shift."""
    k = _shortcut(text)
    if k is None:
        return False
    mods, key = k
    if re.fullmatch(r"F([1-9]|1[0-9]|20)", key):
        return True
    return bool(re.fullmatch(r"[A-Z0-9]", key)) and bool(mods - {"shift"})


def shortcut_standard(text):
    """True for the Mac's own shortcuts, which a recorder's shortcut would take from every app:
    cmd and a letter or digit (copy, paste, quit), cmd+shift and a letter (redo, new folder), and
    the screenshot keys cmd+shift+3 to 6."""
    k = _shortcut(text)
    if k is None or "cmd" not in k[0] or not k[0] <= {"cmd", "shift"}:
        return False
    return bool(re.fullmatch(r"[A-Z]", k[1]) or re.fullmatch(r"[0-9]", k[1]) and (
        "shift" not in k[0] or k[1] in "3456"))


def shortcut_key(text):
    """A shortcut as one comparable value (only for one shortcut_ok accepts)."""
    return _shortcut(text)


def owner_name_cut(on):
    """ownerName holds more than the name the sessions are given: a letter or digit of it is left
    out ("Dana Levi (sales)", "2nd Floor"). A leading emoji or a final full stop is not worth a red row."""
    import build_prompt as bp
    import unicodedata

    def n(s):
        return sum(ch.isalnum() for ch in unicodedata.normalize("NFC", s))
    return not bp.owner_name(on) or n(bp.owner_name(on)) < n(on)


def warnings(c):
    """Things worth knowing about valid settings: never a reason to refuse them."""
    out = []
    vc = c.get("vocabulary")
    if isinstance(vc, list) and all(isinstance(x, str) for x in vc):
        if any(len(x) > 60 for x in vc):
            out.append("vocabulary: words or names over 60 characters are left out")
        if sum(len(x) + 2 for x in vc) > 160:
            out.append("vocabulary: only part of a list this long fits in what transcription is given (after the call's people)")
    return out


def _provider(c):
    try:
        import ai
        return ai.provider(c)
    except Exception:
        return c.get("aiProvider")


def check(c):
    """Problems with a settings dict, in plain words (what the app and pipeline would ignore)."""
    import build_prompt as bp
    out = []
    if not isinstance(c, dict):
        return ["the file must be one JSON object"]
    strs = ("ownerName", "recordingsDir", "notionCallsURL", "notionCallsDatabase", "privateNotionURL",
            "privateNotionDatabase", "aboutUs", "feedbackHeading", "explainModel", "claudePath",
            "callLanguage", "outputLanguage", "whisperModel", "codexPath", "openaiModel", "openaiFastModel",
            "filingModel", "openaiFilingModel", "localModel", "localServer", "feedbackRepo", "liveFeedCommand", "lateGuestSubject", "lateGuestMessage")
    for k in strs:
        if k in c and not isinstance(c[k], str):
            out.append(f"{k} must be text")
    fr = c.get("feedbackRepo")
    if isinstance(fr, str) and fr.strip() and not re.match(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$", fr.strip()):
        out.append('feedbackRepo must be a GitHub repo as "owner/name"')
    lf = c.get("liveFeedCommand")
    if isinstance(lf, str) and lf.strip() and not os.path.isabs(os.path.expanduser(lf.strip())):
        out.append("liveFeedCommand must be the full path of a program on this Mac (like ~/bin/on-live-line)")
    if "lateGuestFor" in c and c["lateGuestFor"] not in ("noneJoined", "anyMissing"):
        out.append('lateGuestFor must be "noneJoined" (one guest on the call is enough) or "anyMissing" (each guest who isn\'t there)')
    ls = c.get("localServer")
    if isinstance(ls, str) and ls.strip() and ls.strip().lower() not in ("ollama", "lmstudio") \
            and not re.match(r"^https?://[^\s/@]+(/\S*)?$", ls.strip()):
        out.append('localServer must be "ollama", "lmstudio" or the server\'s http:// address (like http://localhost:8080/v1, no user:password@)')
    elif isinstance(ls, str) and ls.strip().lower().startswith("http://") and not util.plain_http_ok(ls):
        out.append("localServer: an http:// address is only for a server on this Mac or your own network; "
                   "one further away needs https:// (the call's text would cross the internet unencrypted)")
    tm = c.get("localTaskModels") or None   # null or {}: none
    if tm is not None and not (isinstance(tm, dict) and all(
            k in ("analysis", "filing", "refile", "explain", "summarize") and isinstance(v, str)
            and not v.strip().startswith("-") and "\x00" not in v for k, v in tm.items())):
        out.append("localTaskModels must be an object of task (analysis, filing, refile, explain, summarize) → model id")
    elif tm and not (isinstance(c.get("localModel"), str) and c["localModel"].strip()):
        out.append("localTaskModels needs a default localModel: without one no call is filed")
    ct = c.get("localCloudTasks")
    if ct is not None and not (isinstance(ct, list) and all(t in ("analysis", "filing", "refile", "explain", "summarize") for t in ct)):
        out.append("localCloudTasks must be a list of tasks (analysis, filing, refile, explain, summarize) sent to OpenAI")
    if "personalCheck" in c and c["personalCheck"] not in (True, False, "ask", "omit"):
        out.append('personalCheck must be "ask" (the default), "omit" (always leave them out) or false (off)')
    if "personalTopics" in c and not (isinstance(c["personalTopics"], str) and len(c["personalTopics"]) <= 400):
        out.append("personalTopics must be a short text (what counts as personal; empty for the default)")
    if isinstance(c.get("localModel"), str) and c["localModel"].strip() and _provider(c) != "openai":
        out.append("localModel runs through Codex: set aiProvider to \"openai\" (Codex) to use it")
    if "aiProvider" in c and c["aiProvider"] not in ("claude", "openai"):
        out.append('aiProvider must be "claude" (Claude Code) or "openai" (OpenAI\'s Codex)')
    for k in ("notionCallsURL", "privateNotionURL"):
        v = c.get(k)
        if isinstance(v, str) and v and not notion_ids.NOTION.match(v):
            out.append(f"{k} must be a Notion https:// link")
    if c.get("notionCallsURL") and c.get("notionCallsURL") == c.get("privateNotionURL"):
        out.append("privateNotionURL is the same database as notionCallsURL: private calls would be shared")
    t = c.get("callTypes")
    if t is not None and not (isinstance(t, dict) and t and all(isinstance(k, str) and isinstance(v, str) for k, v in t.items())):
        out.append("callTypes must be an object of type name → description")
    for k in t if isinstance(t, dict) else ():
        if isinstance(k, str) and not bp.type_name_usable(k):
            out.append(f"callTypes: {k!r} can't be a call type name, so no call is classified as it "
                       "(at most 60 characters, no back-ticks, «», line breaks or double spaces)")
        elif isinstance(k, str) and not bp.type_name_ok(k):
            out.append(f"callTypes: {k!r} works, but is better without brackets, #, *, | or \\ and at most 40 characters "
                       "(the sessions are given it quoted, as data)")
    on = c.get("ownerName")
    if isinstance(on, str) and on.strip() and owner_name_cut(on):
        out.append(f"ownerName: {on[:60]!r} must be just your name (at most 60 characters and 6 words, no line breaks, "
                   f"commas, brackets, quotes, colons or digits): the sessions are told {bp.owner_name(on, 'the owner')!r}")
    types = bp.call_types(c)
    sh = c.get("sharing")
    if sh is not None and not isinstance(sh, dict):
        out.append("sharing must be an object of call type → place")
    nd = c.get("notionDatabases")
    if nd is not None and not isinstance(nd, dict):
        out.append("notionDatabases must be an object of name → Notion database link")
    names = set()
    for k, v in (nd if isinstance(nd, dict) else {}).items():
        if not re.match(r"^[A-Za-z0-9_-]{1,40}$", str(k)) or k in bp.PLACES:
            out.append(f"notionDatabases: {k!r} must be a short name (letters, digits, - or _) other than {', '.join(bp.PLACES)}")
        elif not bp.link(v):
            out.append(f"notionDatabases.{k} must be a Notion https:// link")
        else:
            names.add(k)
        if bp.link(v) and bp.link(v) in (bp.link(c.get("privateNotionURL")),):
            out.append(f"notionDatabases.{k} is your private database: use \"private\" instead")
    import deliver
    out += deliver.check(c)
    dests = set(deliver.configured(c))
    ok_places = ", ".join([*bp.PLACES, *sorted(names), *sorted(dests)]) + ", or a Notion database link"

    def place_problem(v):
        """What is wrong with one sharing value: a place, or a list of at most one Notion place
        and any destinations."""
        def notion(x):
            return isinstance(x, str) and (x in bp.PLACES or x in names or bool(bp.link(x)))
        vals = v if isinstance(v, list) else [v]
        if isinstance(v, list) and not v:
            return "is an empty list"
        bad = [x for x in vals if not (notion(x) or (isinstance(x, str) and x in dests))]
        if bad:
            # The pipeline reads another letter case as the place it means; the app doesn't.
            low = bad[0].strip().lower() if isinstance(bad[0], str) else None
            meant = [n for n in (*bp.PLACES, *sorted(names), *sorted(dests)) if n.lower() == low]
            if len(meant) == 1:
                return f"{bad[0]!r} must be written {meant[0]!r}"
            return (f"{bad[0]!r} is not one of {ok_places} (until it is fixed, those calls are kept private, "
                    "or on this Mac when there is no private database)")
        if sum(notion(x) for x in vals) > 1:
            return "names more than one Notion place (a list holds at most one, plus any destinations)"
        return None

    for k, v in (sh if isinstance(sh, dict) else {}).items():
        p = place_problem(v)
        if p:
            out.append(f"sharing.{k}: {p}")
        if k not in types and k != "personal":
            out.append(f"sharing.{k}: no call type with that name")
    if c.get("personalCalls") is not None:
        pc = c["personalCalls"]
        p = place_problem(pc)
        if p:
            out.append(f"personalCalls: {p.split(' (until')[0]} (until it is fixed, personal calls stay on this Mac)")
        elif any(isinstance(x, str) and x.strip().lower() == "ask" for x in (pc if isinstance(pc, list) else [pc])):
            out.append("personalCalls: personal calls can't ask after the call (until it is fixed, they go to the private database)")
    if "sharingDefault" in c and place_problem(c["sharingDefault"]):
        out.append(f"sharingDefault: {place_problem(c['sharingDefault'])}")
    fb = c.get("feedbackCallTypes")
    if fb is not None and not (isinstance(fb, list) and all(isinstance(x, str) for x in fb)):
        out.append("feedbackCallTypes must be a list of call type names")
    for x in fb if isinstance(fb, list) else []:
        if isinstance(x, str) and x not in types:
            out.append(f"feedbackCallTypes: no call type {x!r}")
    et = c.get("extraTools")
    if et is not None:
        ok = set(bp.extra_tools(c, 10 ** 6))
        for x in et if isinstance(et, list) else [et]:
            if not isinstance(x, str) or x not in ok:
                out.append(f"extraTools: {x!r} is not allowed (only read-only lookup tools named mcp__<server>__<get|list|search|find|fetch|read|query|lookup…>, never Notion and never a web search or page fetch)")
        if len(ok) > bp.EXTRA_TOOLS_MOST:
            out.append(f"extraTools: only the first {bp.EXTRA_TOOLS_MOST} are used; you have {len(ok)}")
    bt = c.get("briefTools")
    if bt is not None:
        ok = set(bp.extra_tools({"extraTools": bt}, 10 ** 6))
        for x in bt if isinstance(bt, list) else [bt]:
            if not isinstance(x, str) or x not in ok:
                out.append(f"briefTools: {x!r} is not allowed (the same rule as extraTools: only read-only lookup tools, never Notion or the web)")
        if len(ok) > bp.BRIEF_TOOLS_MOST:
            out.append(f"briefTools: only the first {bp.BRIEF_TOOLS_MOST} are used; you have {len(ok)}")
    vc = c.get("vocabulary")
    if vc is not None and not (isinstance(vc, list) and all(isinstance(x, str) and x.strip() for x in vc)):
        out.append('vocabulary must be a list of words or names, like ["Acme", "Kubernetes"]')
    tm = c.get("teammates")
    if tm is not None and not (isinstance(tm, list) and all(isinstance(x, str) and x.strip() for x in tm)):
        out.append('teammates must be a list of names or emails, like ["Alex Kim", "alex@yourco.com"]')
    bc = c.get("briefCommand")
    if bc is not None and not (isinstance(bc, str) or (isinstance(bc, list) and bc and all(isinstance(x, str) and x for x in bc))):
        out.append('briefCommand must be the path of a program, or a list like ["/path/to/program", "--flag"]')
    else:
        prog = (bc if isinstance(bc, str) else bc[0] if isinstance(bc, list) else "").strip()
        if prog and not os.path.isabs(os.path.expanduser(prog)):
            out.append("briefCommand: give the program's full path (like ~/bin/brief-notes or /usr/local/bin/brief-notes)")
    bs = c.get("briefCommandSeconds")
    if bs is not None and not (isinstance(bs, (int, float)) and not isinstance(bs, bool) and 1 <= bs <= 120):
        out.append("briefCommandSeconds must be a number of seconds from 1 to 120")
    fm = c.get("filingModel")
    if isinstance(fm, str) and fm.strip() and c.get("aiProvider") != "openai" and not re.search(
            r"^(sonnet|opus|haiku|fable|default|best|opusplan)(\[.*\])?$|claude", fm.strip(), re.I):
        # Claude Code would refuse it, and every filing with it: an OpenAI name goes in openaiFilingModel.
        # A full id counts wherever "claude" sits in it: Bedrock ("us.anthropic.claude-…") and Vertex
        # ("claude-…@20250929") ids, and an inference profile's ARN.
        out.append('filingModel must be a Claude model, like "sonnet", "opus" or "default"')
    if "briefModel" in c and not isinstance(c["briefModel"], str):
        out.append("briefModel must be text")
    lc = c.get("linkedinConnections")
    if lc is not None and not isinstance(lc, str):
        out.append("linkedinConnections must be the path of LinkedIn's Connections.csv (or the unzipped export folder)")
    elif isinstance(lc, str) and lc.strip() and os.path.isfile(os.path.expanduser(lc.strip())) and not bp.connections_file(c):
        # Only a file named Connections.csv (or a folder holding it). A file that is missing, say
        # moved, isn't an error: the lookup just has nothing to read until it's back.
        out.append(f"linkedinConnections: {lc!r} isn't LinkedIn's Connections.csv (download it from LinkedIn: Settings, Data privacy, Get a copy of your data, Connections)")
    vp = c.get("voicePrints")
    if vp is not None and not (isinstance(vp, dict) and all(
            isinstance(k, str) and isinstance(v, list) and len(v) == 192 and all(isinstance(x, (int, float)) for x in v)
            for k, v in vp.items())):
        out.append("voicePrints must be an object of name → voice print (192 numbers)")
    for k in ("callApps", "askApps", "ignoredApps", "browsers", "browserMeetingTitles", "browserMeetingURLs"):
        v = c.get(k)
        # callApps: "" or null takes a built-in app out.
        if v is not None and not (isinstance(v, dict) and all(
                isinstance(a, str) and (isinstance(b, str) or (b is None and k == "callApps")) for a, b in v.items())):
            out.append(f"{k} must be an object of text → text")
    am = c.get("appModes")
    if am is not None and not (isinstance(am, dict) and all(
            isinstance(k, str) and v in ("record", "ask", "off") for k, v in am.items())):
        out.append('appModes must be an object of app name → "record", "ask" or "off"')
    mt = c.get("extraMeetingTitles")
    if mt is not None and not (isinstance(mt, dict) and all(
            isinstance(k, str) and k.strip() and isinstance(v, str) for k, v in mt.items())):
        out.append('extraMeetingTitles must be an object of a piece of a browser window title → service name, like {"Riverside": "Riverside"}')
    cw = c.get("callWindowTitles")
    if cw is not None and not (isinstance(cw, dict) and all(
            isinstance(k, str) and isinstance(v, list) and all(isinstance(x, str) and x.strip() for x in v)
            for k, v in cw.items())):
        out.append('callWindowTitles must be an object of bundle id → list of title pieces, like {"us.zoom": ["Zoom Meeting"]}')
    for k in ("stopGraceSeconds", "unknownStopGraceSeconds", "askStopGraceSeconds", "askTimeoutSeconds", "minimumCallSeconds", "videoFPS", "maxVideoWidth", "deleteVideoAfterDays", "readyPopupSeconds",
              "joinPopupMinutesBefore", "joinPopupSeconds", "briefSeconds", "briefAheadMinutes",
              "lowSpaceWarnMB", "lowSpaceStopMB", "lateGuestMinutes", "lateGuestSeconds"):
        if k in c and (not isinstance(c[k], (int, float)) or isinstance(c[k], bool) or c[k] < 0):
            out.append(f"{k} must be a number ≥ 0")
    for k in ("readyPopupSeconds", "joinPopupMinutesBefore", "joinPopupSeconds", "briefSeconds", "briefAheadMinutes", "lateGuestMinutes", "lateGuestSeconds"):
        if k in c and isinstance(c[k], float) and not c[k].is_integer():
            out.append(f"{k} must be a whole number")
    sc = c.get("shortcuts")
    if sc is not None and not isinstance(sc, dict):
        out.append('shortcuts must be an object like {"explain": "ctrl+E", "summarize": "ctrl+S", "menu": "ctrl+opt+R"}')
    seen = {}
    for k, v in (sc if isinstance(sc, dict) else {}).items():
        if isinstance(v, str) and shortcut_ok(v):
            key = shortcut_key(v)
            if key in seen:
                out.append(f"shortcuts.{k} is the same key as shortcuts.{seen[key]}")
            seen.setdefault(key, k)
        if k not in SHORTCUT_NAMES:
            out.append(f"shortcuts.{k}: no such shortcut (only {', '.join(SHORTCUT_NAMES)})")
        elif not (isinstance(v, str) and (v.strip().lower() in ("", "off", "none") or shortcut_ok(v))):
            out.append(f"shortcuts.{k}: {v!r} is not a shortcut (like \"ctrl+E\", \"ctrl+opt+R\", \"⌃S\" or \"F5\"; a letter or digit needs ctrl, opt or cmd; \"\" turns it off)")
        elif isinstance(v, str) and shortcut_standard(v):
            out.append(f"shortcuts.{k}: {v!r} is one of the Mac's own shortcuts (copy, paste, undo, quit…); add ctrl or opt to it")
    import followup
    fo = c.get("followUpOpenIn")
    if fo is not None and not (isinstance(fo, str) and fo in followup.TARGETS):
        out.append(f"followUpOpenIn must be one of {', '.join(followup.TARGETS)}")
    fa = c.get("followUpAccount")
    if fa is not None and not (isinstance(fa, str) and (fa.strip() == "" or followup.EMAIL.fullmatch(fa.strip()))):
        out.append("followUpAccount must be your email address (it picks the Gmail or Outlook account), or \"\"")
    ft = c.get("followUpCallTypes")
    if ft is not None and not (isinstance(ft, list) and all(isinstance(x, str) for x in ft)):
        out.append("followUpCallTypes must be a list of call type names")
    for x in ft if isinstance(ft, list) else []:
        if isinstance(x, str) and x not in types:
            out.append(f"followUpCallTypes: no call type {x!r}")
    if "followUpStyle" in c and not isinstance(c["followUpStyle"], str):
        out.append("followUpStyle must be text")
    cl = c.get("calendarLinks")
    if cl is not None and not isinstance(cl, list):
        out.append('calendarLinks must be a list of calendar addresses, like ["https://calendar.google.com/calendar/ical/…/basic.ics"]')
    for i, v in enumerate(cl if isinstance(cl, list) else [], 1):
        # Never print the address itself: it is a secret that reads the whole calendar.
        # A stray bracket or an odd character makes the parser raise: that is a bad address too.
        try:
            u = urllib.parse.urlsplit(v.strip()) if isinstance(v, str) else None
            u and u.hostname
        except ValueError:
            u = None
        try:
            port = u.port if u else None
        except ValueError:
            port = "bad"
        if not (u and u.scheme.lower() in ("https", "webcal") and u.hostname and not u.username and not u.password
                and port is None and not re.search(r"\s", v.strip())):
            out.append(f"calendarLinks item {i} is not an https:// or webcal:// calendar address (the secret iCal or ICS link)")
    for k in ("recordScreen", "recordOnlyCallApp", "autoProcess", "shareVoicePrint", "liveTranscription", "recordingBadge", "parallelFiling", "webLookup", "joinPopup", "calendarConnector", "brief", "briefNotion", "briefEmail", "briefLinkedIn", "briefNoLink", "hideBriefDetails", "followUpLearnStyle", "rememberEarlierCalls", "briefInNotes", "trimBeforeGuest", "followUpGmailDraft", "transcriptionHints", "recordAskedCallsFromStart", "keyFrames", "localVision", "autoUpdate", "liveFeed", "allowUntestedCodex", "lateGuest", "lateGuestSend"):
        if k in c and not isinstance(c[k], bool):
            out.append(f"{k} must be true or false")
    return out


def _lock(path):
    """config.lock beside the settings file, held (a flock) while a change is read, checked and
    written, as the app does in Config.set. Waits at most about 2 s: past that, or when the lock
    file can't be made, the change goes ahead without it (the compare-and-swap in edit still holds).
    Returns the descriptor to close, or None."""
    import fcntl
    try:
        fd = os.open(os.path.join(os.path.dirname(os.path.abspath(path)), "config.lock"), os.O_RDWR | os.O_CREAT, 0o600)
    except OSError:
        return None
    for _ in range(40):
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except OSError:
            time.sleep(0.05)
    return fd


def edit(change, path=None, start_over=False):
    """Apply `change` (a function that changes the settings dict it is given in place and returns
    None, or returns why not) to the settings file: "saved", or "not saved: <why>" with the file
    untouched. Only problems the change adds block it (cfg.check before and after): one already in
    the file, which the owner may be fixing, doesn't. Every Python edit of the file goes through here.
    start_over: a file that doesn't read as JSON is replaced (the change starts from {}): only for
    Set up with Claude's repaired copy, after the owner reviewed it."""
    path = path or config_path()
    # The app (Config.set) and Set up with Claude may be changing the same file: hold config.lock,
    # and write only if the file is still what was read, else read it again (a few tries), so
    # neither change is lost.
    fd = _lock(path)
    try:
        for _ in range(5):
            try:
                with open(path, "rb") as f:
                    raw = f.read()
            except FileNotFoundError:
                raw = b"{}"
            except OSError:
                return "not saved: the settings file can't be read"
            try:
                data = json.loads(raw)
                why = None if isinstance(data, dict) else "the settings file isn't a settings object"
            except Exception:
                why = "the settings file doesn't read as JSON right now; fix it first"
            if why and not start_over:
                return "not saved: " + why
            if why:
                data = {}
            new = copy.deepcopy(data)
            err = change(new)
            if err:
                return "not saved: " + err
            if new == data and not why:
                return "saved"
            if why and not new:
                # Never replace the owner's file, unreadable or not, with nothing.
                return "not saved: " + why
            before = check(data)
            probs = [p for p in check(new) if p not in before]
            if probs:
                return "not saved: " + "; ".join(probs[:2])
            try:
                with open(path, "rb") as f:
                    now = f.read()
            except FileNotFoundError:
                now = b"{}"
            except OSError:
                return "not saved: the settings file can't be read"
            if now != raw:
                time.sleep(0.2)
                continue
            util.atomic_write_json(path, new, indent=2, sort_keys=True, ensure_ascii=False)
            return "saved"
        return "not saved: the settings file is being changed right now; try again in a moment"
    finally:
        if fd is not None:
            os.close(fd)   # lets go of the lock


def filing_model(c):
    """The model for the filing session (calendar, Notion, copying in what the analysis session
    wrote): "filingModel", Sonnet by default. "" (or "default") is the owner's own default model,
    the one the analysis session always runs on."""
    v = c.get("filingModel", "sonnet") if isinstance(c, dict) else "sonnet"
    v = v.strip() if isinstance(v, str) else "sonnet"
    return "" if v.lower() in ("", "default") else v


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "get":
        v = load().get(sys.argv[2])
        print("" if v is None else (json.dumps(v) if isinstance(v, (dict, list, bool)) else v))
    elif cmd == "mac":
        print(mac_number())
    elif cmd == "delay":
        print(defer_seconds(sys.argv[2] if len(sys.argv) > 2 else None))
    elif cmd == "filing-model":
        print(filing_model(load()))
    elif cmd == "check":
        file = sys.argv[2] if len(sys.argv) > 2 else os.path.join(SUPPORT, "config.json")
        try:
            data = json.load(open(file))
        except Exception as e:
            print(f"not valid JSON: {e}")
            sys.exit(1)
        probs = check(data)
        print("\n".join(probs) if probs else "settings OK")
        if not probs:
            for w in warnings(data):
                print("warning: " + w)
        if not probs:
            # What the pipeline will really do with these settings, type by type: valid settings can
            # still send nothing anywhere (a destination only sharingDefault names, while every type
            # has a rule of its own). Said here so whoever just edited the file sees it.
            try:
                import calltypes
                w = calltypes.summary(data)
                print("Where calls go: " + w["line"])
                if w["unused"] or w["nowhere"]:
                    print("warning: " + ("no call type is sent to " + ", ".join(w["unused"]) + ". " if w["unused"] else "")
                          + ("No call leaves this Mac. " if w["nowhere"] else "")
                          + "Each call type's own entry in `sharing` decides where it goes (types without one follow "
                          "sharingDefault; with no `sharing` key at all the built-in rules cover the built-in types).")
            except Exception:
                pass
        sys.exit(1 if probs else 0)
    elif cmd == "learn":
        learn(sys.argv[2])
    elif cmd == "set-notion" and len(sys.argv) == 3:
        # Only this one key, and only a Notion database link.
        link = sys.argv[2].strip()
        if not notion_ids.DATABASE_LINK.fullmatch(link):
            sys.exit("not saved: that isn't a link to a Notion database")

        def use(data):
            data["notionCallsURL"] = link
            data.pop("notionCallsDatabase", None)
        msg = edit(use)
        if msg != "saved":
            sys.exit(msg)
        print(msg)
    else:
        sys.exit(__doc__)
