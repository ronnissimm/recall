#!/usr/bin/env python3
"""PreToolUse hook on Claude in Chrome for the brief (brief.py adds it only with "briefLinkedIn" on).

The brief may look a guest up on LinkedIn in the owner's signed-in Chrome and read the page,
nothing else:
- `tabs_context_mcp` and `tabs_create_mcp`, with their input rebuilt (no URL of the model's own);
- `navigate`, in a tab given by id, only to LinkedIn's people search with keywords that
  search_guard.py would let through (the names, companies and email domains in call.json), or to
  https://www.linkedin.com/in/<profile> when that address holds a word of a guest's name; one search and one profile a guest, at most MOST_PROFILES;
- `get_page_text` and `tabs_close_mcp` only on a tab it navigated;
- `list_connected_browsers`, and `select_browser` with the browser chosen here, whichever one the
  model names (pick_browser): with several connected, Chrome opens nothing until one is selected,
  and a brief has nobody to ask.
`navigate` works only in a tab the extension handed this brief (tabs_create_mcp, or tabs_context_mcp
when its group holds just the one tab it made): run with --post as a PostToolUse hook, this records those tab ids, and
saves the text the brief read on a guest's own profile page (not a search) in the LinkedIn cache (CALLREC_LINKEDIN_CACHE, one
file a guest), so brief.py can reuse it for a few days instead of opening LinkedIn again.
A guest marked "cached" in call.json is not looked up again.
Every other Chrome tool (clicks, typing, forms, scripts, uploads) is denied in the brief's settings,
and refused here too. Counts and tabs are kept in the state file; without one, nothing opens.

A tool may run only when this prints an explicit "allow", so a guard that crashes or times out
refuses it. Exit 2 refuses, with the reason on stderr.
"""
import fcntl
import hashlib
import json
import os
import re
import sys
import unicodedata
from urllib.parse import quote, unquote_plus

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

PREFIX = "mcp__claude-in-chrome__"
PROFILE = re.compile(r"https://(?:[a-z]{2,3}\.|www\.)?linkedin\.com/in/([A-Za-z0-9_-]{2,60})/?")
SEARCH = re.compile(r"https://www\.linkedin\.com/search/results/people/\?keywords=([^&#]{1,200})")
MOST_PROFILES = 4
CACHE_CHARS = 12000   # what is kept of a guest's LinkedIn pages
# Shared mailboxes say nothing about whose profile it is ("info@", "sales@").
GENERIC = {"info", "sales", "hello", "contact", "team", "admin", "support", "office", "mail", "help", "billing",
           "accounts", "jobs", "careers", "noreply", "reply", "hr", "marketing", "press", "enquiries", "inquiries",
           "partners", "booking", "bookings", "service", "events", "media", "legal", "finance", "ops", "founders"}


def guest_key(p):
    """The cache file's name for a guest: a hash of their address; "" (nothing kept) without one,
    since a name alone can be two people."""
    v = p.get("email").strip().lower() if isinstance(p.get("email"), str) else ""
    return hashlib.sha256(v.encode()).hexdigest()[:24] if "@" in v else ""


def attendees(d):
    """The guests brief.py wrote into call.json in its own work folder (people.py reads it)."""
    import people
    return people.attendees(d)


def fold(v):
    """Lower case, accents dropped ("Peña" → "pena"), as LinkedIn writes addresses."""
    v = unicodedata.normalize("NFKD", v if isinstance(v, str) else "")
    return "".join(ch for ch in v if not unicodedata.combining(ch)).lower()


def name_words(p):
    """A guest's name words of three letters or more: name, longer names, and their address's
    words before the @."""
    mail = p.get("email") if isinstance(p.get("email"), str) else ""
    local = set(re.findall(r"[a-z]{3,}", fold(mail.rpartition("@")[0]))) - GENERIC
    return set(re.findall(r"[a-z]{3,}", " ".join([fold(p.get("name")), fold(p.get("aka"))]))) | local


def theirs(slug, d):
    """Whether a profile address can be a guest's: made only of that guest's name words (a part
    may join them and add up to three more letters, as "josepena" or "bmills"), initials, and at most
    one short id segment of digits or hex ("sam-park-1a2b3c4d"). Nothing else can ride in it.
    Returns that guest, or None."""
    parts = [x for x in re.split(r"[-_]", slug.lower()) if x]
    for p in attendees(d):
        words = name_words(p)
        if not words:
            continue
        named, ids, ok = False, 0, True
        for x in parts:
            rest = x
            for w in sorted(words, key=len, reverse=True):
                rest = rest.replace(w, "", 1)
            if rest != x and len(rest) <= 3 and (not rest or rest.isalpha()):
                named = True
            elif len(x) <= 3 and x.isalpha():
                pass
            elif len(x) <= 12 and re.fullmatch(r"[0-9a-f]+", x) and any(ch.isdigit() for ch in x):
                ids += 1
            else:
                ok = False
                break
        if ok and named and ids <= 1:
            return p
    return None


def searched_for(words, d):
    """The guest a people search is about: the one whose name words it holds the most of (two
    letters count here, for "Bo Li"). None when no guest's name is in it, or two guests tie (Noa
    Cohen and Dana Cohen, searched as "Cohen")."""
    ws = {fold(w) for w in words}
    def score(p):
        mine = name_words(p) | set(re.findall(r"[a-z]{2,}", " ".join([fold(p.get("name")), fold(p.get("aka"))])))
        return len(mine & ws)
    scored = sorted(((score(p), i) for i, p in enumerate(attendees(d))), reverse=True)
    if not scored or scored[0][0] == 0 or (len(scored) > 1 and scored[1][0] == scored[0][0]):
        return None
    return attendees(d)[scored[0][1]]


def read_state(path):
    try:
        with open(path) as f:
            return [x for x in f.read().split() if x]
    except OSError:
        return []


def is_tab(v):
    return isinstance(v, int) and not isinstance(v, bool)


def check(ev, d, count_file=None):
    """(None, input to run) when the tool may run, else (why not, None)."""
    name = ev.get("tool_name") or ""
    inp = ev.get("tool_input") if isinstance(ev.get("tool_input"), dict) else {}
    tool = name[len(PREFIX):] if name.startswith(PREFIX) else ""
    if tool == "tabs_context_mcp":
        return None, {"createIfEmpty": True}
    if tool == "tabs_create_mcp":
        return None, {}
    if tool == "list_connected_browsers":
        return None, {}
    if tool == "select_browser":
        chosen = [x[len("browser:"):] for x in read_state(count_file) if x.startswith("browser:")] if count_file else []
        if not chosen:
            return "Blocked: call list_connected_browsers first (and only a browser on this kind of computer is used).", None
        if any(x.startswith("made:") for x in read_state(count_file)):   # its tab ids belong to the browser in use
            return "Blocked: a browser is in use already; go on in the tab you made.", None
        return None, {"deviceId": chosen[-1]}
    if tool in ("get_page_text", "tabs_close_mcp"):
        tab = inp.get("tabId")
        if not is_tab(tab) or not count_file or f"tab:{tab}" not in read_state(count_file):
            return "Blocked: the brief may read or close only a tab it opened LinkedIn in.", None
        return None, {"tabId": tab}
    if tool != "navigate":
        return f"Blocked: the brief may only look a guest up on LinkedIn and read the page, not use {name or 'this tool'}.", None
    url = inp.get("url").strip() if isinstance(inp.get("url"), str) else ""
    m, q = PROFILE.fullmatch(url), SEARCH.fullmatch(url)
    if not (m or q):
        return ("Blocked: the brief may open only LinkedIn's people search "
                "(https://www.linkedin.com/search/results/people/?keywords=<name company>) or a guest's profile "
                "(https://www.linkedin.com/in/<name>)."), None
    extra = sorted(k for k in inp if k not in ("url", "tabId"))
    if extra:
        return f"Blocked: only a url and a tab here, not {', '.join(extra)}.", None
    tab = inp.get("tabId")
    if not d or not count_file:
        return "Blocked: there is no call folder or state file, so nothing may open.", None
    if not is_tab(tab) or f"made:{tab}" not in read_state(count_file):
        return "Blocked: open LinkedIn in the tab you made with tabs_create_mcp (give its tabId).", None
    most = min(MOST_PROFILES, len(attendees(d)))
    if most < 1:
        return "Blocked: there is no one on this call to look up.", None
    if q:
        import search_guard
        words = [w.lower() for w in search_guard.WORD.findall(unquote_plus(q.group(1)))]
        bad = sorted({w for w in words if w not in search_guard.allowed(d) - {"site", "com", "www", "in", "or", "and"}})
        if not words or bad or len(words) > 8:
            return ("Blocked: a LinkedIn search may contain only an attendee's name, company or email domain"
                    + (f"; not allowed: {', '.join(bad[:8])}." if bad else ".")), None
        who = searched_for(words, d)
        if not who:
            return "Blocked: a LinkedIn search needs one guest's full name in it.", None
        key = "search:" + "+".join(words)
        out = {"url": "https://www.linkedin.com/search/results/people/?keywords=" + quote(" ".join(words))}
    else:
        who = theirs(m.group(1), d)
        if not who:
            return ("Blocked: that profile's address doesn't match a guest's name. Open LinkedIn's people search "
                    "with their name and company instead."), None
        key, out = m.group(1).lower(), {"url": f"https://www.linkedin.com/in/{m.group(1)}/"}
    if who.get("cached") is True:
        return "Blocked: this guest's LinkedIn was read in the last few days; it is in the notes already.", None
    with open(count_file, "a+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.seek(0)
        seen = [x for x in f.read().split() if x]
        kind = [x for x in seen if not x.startswith(("tab:", "made:", "for:", "browser:")) and x.startswith("search:") == key.startswith("search:")]
        if key not in seen:
            if len(kind) >= most:
                return f"Blocked: this brief already opened {len(kind)} of these, one a guest.", None
            f.write(key + "\n")
        if f"tab:{tab}" not in seen:
            f.write(f"tab:{tab}\n")
        if guest_key(who):
            # The last guest opened in this tab, and whether it is their profile or a search.
            f.write(f"for:{tab}:{guest_key(who)}:{'search' if q else 'profile'}\n")
    out["tabId"] = tab
    return None, out


def texts(v):
    """Every string under "text" in a tool's response, however it is nested."""
    if isinstance(v, str):
        return [v]
    if isinstance(v, list):
        return [t for x in v for t in texts(x)]
    if isinstance(v, dict):
        return texts(v["text"]) if "text" in v else [t for x in v.values() for t in texts(x)]
    return []


def post(ev, count_file, cache_dir):
    """After a Chrome tool ran: note the tabs the extension made for this brief, and keep the text
    read on a guest's page."""
    if not count_file:
        return
    name = ev.get("tool_name") or ""
    tool = name[len(PREFIX):] if name.startswith(PREFIX) else ""
    body = "\n".join(texts(ev.get("tool_response")))
    if tool in ("tabs_create_mcp", "tabs_context_mcp"):
        ids = made_tabs(tool, ev.get("tool_response"))
        with open(count_file, "a") as f:
            for i in ids:
                f.write(f"made:{i}\n")
    elif tool == "list_connected_browsers":
        chosen = pick_browser(ev.get("tool_response"))
        if chosen:
            with open(count_file, "a") as f:
                f.write(f"browser:{chosen}\n")
    elif tool == "get_page_text" and cache_dir:
        tab = (ev.get("tool_input") or {}).get("tabId")
        last = [x.split(":") for x in read_state(count_file) if x.startswith(f"for:{tab}:")]
        # Only a guest's own profile page is kept: a search lists namesakes, and a sign-in wall
        # or a short page is no profile.
        if not last or len(last[-1]) != 4 or last[-1][3] != "profile" or not re.fullmatch(r"[0-9a-f]{24}", last[-1][2]):
            return
        text = body.strip()
        if len(text) < 400 or WALL.search(text[:2000]):
            return
        os.makedirs(cache_dir, mode=0o700, exist_ok=True)
        fd = os.open(os.path.join(cache_dir, last[-1][2] + ".txt"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(text[:CACHE_CHARS])


WALL = re.compile(r"authwall|sign in to view|join linkedin|page not found|this page doesn.t exist|profile is not available", re.I)


def first_text(resp):
    t = texts(resp)
    return t[0] if t else ""


OS_NAME = {"darwin": "macos", "win32": "windows"}.get(sys.platform, "linux")


def pick_browser(resp):
    """The connected browser the brief uses: on this kind of computer only, the one that connected
    last (the likeliest to be open now; the list doesn't say which computer each is on). "" when there
    is none or the list can't be read."""
    try:
        found = json.loads(first_text(resp))
    except ValueError:
        return ""
    found = [b for b in found if isinstance(b, dict) and isinstance(b.get("deviceId"), str)
             and re.fullmatch(r"[A-Za-z0-9-]{8,64}", b["deviceId"]) and str(b.get("osPlatform")).lower() == OS_NAME] if isinstance(found, list) else []

    def order(b):
        at = b.get("connectedAt")
        return (at, "") if isinstance(at, (int, float)) else (0, str(at or ""))   # a number, or a written date
    return max(found, key=order)["deviceId"] if found else ""


def made_tabs(tool, resp):
    """The tab ids the extension handed this brief, read from the response's own structure, never
    from anywhere in its text (a tab's title is the page's to choose): tabs_create_mcp's first line,
    "Created new tab. Tab ID: N"; tabs_context_mcp's JSON only when its group holds that one tab."""
    first = first_text(resp)
    if tool == "tabs_create_mcp":
        m = re.match(r"Created new tab\. Tab ID: (\d{1,15})\s*(?:\n|$)", first)
        return [m.group(1)] if m else []
    try:
        ctx = json.loads(first)
    except ValueError:
        return []
    tabs = ctx.get("availableTabs") if isinstance(ctx, dict) else None
    if isinstance(tabs, list) and len(tabs) == 1 and isinstance(tabs[0], dict) and is_tab(tabs[0].get("tabId")):
        return [str(tabs[0]["tabId"])]
    return []


if __name__ == "__main__" and sys.argv[1:] == ["--post"]:
    try:
        state = os.environ.get("CALLREC_ANALYSIS_STATE", "")
        post(json.loads(sys.stdin.read()), state + ".profiles" if state else None,
             os.environ.get("CALLREC_LINKEDIN_CACHE", ""))
    except Exception as e:
        print(f"LinkedIn cache: {type(e).__name__}: {e}", file=sys.stderr)
    sys.exit(0)


if __name__ == "__main__":
    try:
        ev = json.loads(sys.stdin.read())
        d = os.environ.get("CALLREC_CALL_DIR", "")
        state = os.environ.get("CALLREC_ANALYSIS_STATE", "")
        why, run = check(ev, d, state + ".profiles" if state else None)
    except Exception as e:
        why, run = f"Blocked: the recorder's LinkedIn guard failed ({type(e).__name__}: {e}).", None
    if why:
        print(why, file=sys.stderr)
        sys.exit(2)
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow",
                                             "permissionDecisionReason": "a LinkedIn lookup of a guest, read only",
                                             "updatedInput": run}}))
    sys.exit(0)
