#!/usr/bin/env python3
"""PreToolUse hook on WebSearch for the analysis session (session_settings.py adds it only when
"webLookup" is on).

The analysis session reads the transcript and frames, which a guest controls, so a search query
is a way out for anything in them. This hook lets a query through only when every word in it
comes from who the call was with: the attendees' names, emails and companies in call.json (the
filing session writes it from the calendar invite), the guest line there, and the name and company
on the Contacts card in meta.json, and the domain of an attendee's email (never the part before the @;
the brief's call.json may add an "aka" name brief.py took from it or from its lookups, and a "place",
a city, both checked there).
Never numbers (phone numbers, or any word that is mostly digits), the meeting title or the rest of
the Contacts card. call.json is written by the filing session, which read the transcript, so this
bounds what a query can carry (a few names, at most MAX_WORDS words, rebuilt by this hook) rather
than proving where it came from. When meta.json has "invitees" (the app writes the calendar event's
own list there), the names and email domains come from that list instead, and call.json adds only
the company (a few words) of an attendee who is one of those invitees, and the name of one the
calendar knows by address only. Plus a few words a profile
search needs ("LinkedIn", "site:linkedin.com/in").
For the brief only (brief.py sets CALLREC_SEARCH_TOPICS=company in its own session's environment,
which no session can change), a few fixed words about a company too ("funding", "news", "acquired"…),
so it can look up what a guest's company does and its recent news. They are the same few words for
every call, so they carry nothing from what a session read.
Anything else is refused, and so is every query when there is no one to search for (no invitees or
Contacts card in meta.json, and no call.json for an older app version's call or the brief).
Who counts as on the call is people.py's rule, the same as for the follow-up draft.

A search may run only when this prints an explicit "allow" (WebSearch is not otherwise allowed),
so a guard that crashes or times out refuses it. Exit 2 refuses, with the reason on stderr.
"""
import fcntl
import json
import os
import re
import sys

WORD = re.compile(r"\w+", re.UNICODE)
ALWAYS = {"linkedin", "site", "com", "www", "in", "profile", "or", "and"}
MAX_QUERIES = 12   # a call has a few guests; one or two searches each
MAX_BRIEF_QUERIES = 16   # the brief: a few searches a guest, and two about each company
MAX_WORDS = 12
MODE = re.compile(r"[a-z]{1,20}")
COMPANY_WORDS = 4   # of a company name call.json gives for an invitee
NAME_WORDS = 4      # of the name call.json gives an invitee the calendar knows by address only
PLACE_WORDS = 3     # of the city the brief's call.json gives a guest
# The brief's company searches (CALLREC_SEARCH_TOPICS=company): fixed words, the same for every call.
COMPANY_TOPICS = frozenset({
    "funding", "raised", "raises", "series", "seed", "round", "news", "launch", "launches", "launched",
    "acquired", "acquires", "acquisition", "announces", "announced", "startup", "company", "product",
    "customers", "founder", "founders", "ceo", "investors", "crunchbase", "techcrunch", "about"})


def number_like(w):
    """A word that is a number or a piece of one: all digits ("42", "0544"), three digits or more
    ("555x1234"), or more digits than letters ("12a"). "3M", "Auth0" and "a16z" are names."""
    n = sum(ch.isdigit() for ch in w)
    return n > 0 and (n == len(w) or n >= 3 or n > len(w) - n)


def words(v):
    """Every word in a value from call.json or meta.json (strings, lists and objects)."""
    if isinstance(v, str):
        return {w.lower() for w in WORD.findall(v) if not number_like(w)}
    if isinstance(v, list):
        return set().union(*(words(x) for x in v)) if v else set()
    if isinstance(v, dict):
        return set().union(*(words(x) for x in v.values())) if v else set()
    return set()


def allowed(d):
    """Every word a query may hold for the call in folder d (people.py says who is on it)."""
    import people
    call = people._json(os.path.join(d, "call.json"))
    m = people.meta(d)
    ok = set(ALWAYS)
    attendees = people.attendees(d)
    if people.from_app(m):
        # The app's own list of who was invited (it writes the key on every call, an empty list when
        # it knows of none): names and domains come from it, not from call.json. Only a meta.json
        # without the key (an older app version) lets call.json's attendees count.
        mails, names, nameless = set(), set(), set()
        for a in people.invitees(d, m):
            email = a.get("email").strip().lower() if isinstance(a.get("email"), str) else ""
            name = " ".join(a.get("name").lower().split()) if isinstance(a.get("name"), str) else ""
            name = "" if "@" in name else name   # a calendar often gives the address as the name
            ok |= words(name) | words(email.rpartition("@")[2])
            mails |= {email} - {""}
            names |= {name} - {""}
            if email and not name:
                nameless.add(email)
        for a in attendees:
            email = a.get("email").strip().lower() if isinstance(a.get("email"), str) else ""
            name = " ".join(a.get("name").lower().split()) if isinstance(a.get("name"), str) else ""
            if not (email in mails or name in names):
                continue
            if isinstance(a.get("company"), str):
                ok |= {w.lower() for w in WORD.findall(a["company"])[:COMPANY_WORDS] if not number_like(w)}
            if email in nameless:   # invited by address only: the name call.json gives that address
                ok |= {w.lower() for w in WORD.findall(name)[:NAME_WORDS] if not number_like(w)}
    else:
        for a in attendees:
            email = a.get("email") if isinstance(a.get("email"), str) else ""
            # "aka": the longer names the brief found for a guest (brief.py, from their address or its lookups).
            ok |= words(a.get("name")) | words(a.get("aka")) | words(email.rpartition("@")[2]) | words(a.get("company"))
            # "place": the city brief.py has for a guest (their booking's time zone, or its lookups), checked there.
            if isinstance(a.get("place"), str):
                ok |= {w.lower() for w in WORD.findall(a["place"])[:PLACE_WORDS] if not number_like(w)}
        ok |= words(call.get("guest"))
    card = people.card(m)
    ok |= words(card.get("name")) | words(card.get("company")) | words(card.get("organization"))
    return ok


def rebuilt(ev):
    """The query as it runs: its words only, lower case, one space apart."""
    return " ".join(x.lower() for x in WORD.findall((ev.get("tool_input") or {}).get("query") or ""))


def updated(ev):
    """The search's input as it runs: the rebuilt query, and the mode when there was one (checked)."""
    inp = ev.get("tool_input") or {}
    return {"query": rebuilt(ev), **({"mode": inp["mode"]} if isinstance(inp.get("mode"), str) else {})}


def check(ev, d, count_file=None, topics=frozenset()):
    """None when the query may run, else why not. `topics`: fixed words also allowed (COMPANY_TOPICS
    for the brief)."""
    inp = ev.get("tool_input") or {}
    q = inp.get("query")
    if not isinstance(q, str) or not q.strip():
        return "Blocked: empty search."
    # Claude Code adds a search `mode` ("standard", "extended"): a bare word, so it carries nothing.
    mode = inp.get("mode")
    if "mode" in inp and not (isinstance(mode, str) and MODE.fullmatch(mode)):
        return "Blocked: the search mode must be a plain word like standard."
    extra = sorted(k for k in inp if k not in ("query", "mode"))
    if extra:
        return f"Blocked: only a plain query is allowed here, without {', '.join(extra)}."
    # Who the call was with: meta.json's invitees and Contacts card (the app's), or, for an older
    # app version's call or the brief, call.json's attendees.
    if not d or not (os.path.isfile(os.path.join(d, "call.json")) or os.path.isfile(os.path.join(d, "meta.json"))):
        return "Blocked: there is no list of who the call was with to search for. Skip the web lookup."
    try:
        ok = allowed(d)
    except Exception as e:
        return f"Blocked: the list of who the call was with could not be read ({type(e).__name__}). Skip the web lookup."
    if ok <= ALWAYS:
        return "Blocked: no one on this call is known by name (no calendar invitees or Contacts card). Skip the web lookup."
    toks = [x.lower() for x in WORD.findall(q)]
    bad = sorted({w for w in toks if w not in ok and w not in topics})
    if bad:
        also = (", or one of these words about their company: " + ", ".join(sorted(topics))) if topics else ""
        return ("Blocked: a search may contain only a name or email domain of the calendar invite's guests, or the name or "
                f"company on the Contacts card in meta.json, plus 'LinkedIn'{also}. Not allowed here: {', '.join(bad[:8])}.")
    if len(toks) > MAX_WORDS:
        return f"Blocked: at most {MAX_WORDS} words in a search."
    if count_file:
        # Locked: searches made in parallel must not both read the same count.
        with open(count_file, "a+") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            f.seek(0)
            try:
                n = int(f.read().strip() or 0)
            except ValueError:
                n = MAX_QUERIES
            most = MAX_BRIEF_QUERIES if topics else MAX_QUERIES
            if n >= most:
                return f"Blocked: this call already used its {most} searches."
            f.seek(0); f.truncate(); f.write(str(n + 1))
    return None


if __name__ == "__main__":
    try:
        ev = json.loads(sys.stdin.read())
        d = os.environ.get("CALLREC_CALL_DIR", "")
        state = os.environ.get("CALLREC_ANALYSIS_STATE", "")
        topics = COMPANY_TOPICS if os.environ.get("CALLREC_SEARCH_TOPICS") == "company" else frozenset()
        why = check(ev, d, state + ".searches" if state else None, topics)
    except Exception as e:
        why = f"Blocked: the recorder's search guard failed ({type(e).__name__}: {e})."
    if why:
        print(why, file=sys.stderr)
        sys.exit(2)
    # The query that runs is rebuilt from its checked words alone: punctuation and letter case
    # can't carry anything else.
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow",
                                             "permissionDecisionReason": "only words about who the call was with",
                                             "updatedInput": updated(ev)}}))
    sys.exit(0)
