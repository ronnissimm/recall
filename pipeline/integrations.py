#!/usr/bin/env python3
"""Every integration Call Recorder can use, in one place: what each does, whether it is connected on
this Mac, and what its Connect button does. The connections in Settings, the first run and
the setup conversation (setup-with-claude.sh) all read this list, so a new integration is one entry
in ITEMS below and shows up everywhere.

  integrations.py              one JSON object per integration, in order:
                               {"id", "group", "name", "what", "state", "detail", "action", "button"}
                               "builtin": true marks a feature of the recorder itself that is on by
                               default (Brief, Web lookup, Follow-up email): it is shown with its
                               state, but it is not something the owner connected, so it is left out
                               of "N of M connected" and of the "Connected: …" line
                               state: "on" (connected), "off" (not connected), "problem" (set up but
                               not working) or "unknown" (couldn't tell yet)
                               action: "claude" (Set up with Claude, about this one), "connectors"
                               (claude.ai connector settings) or "" (nothing to do); "app_check": the
                               id of the app's own check (a Mac permission) that decides an "unknown" state
  integrations.py --text       the same for a person (and for the setup conversation's guide)
  integrations.py ask <id>     what Set up with Claude is asked when its Connect button is pressed
  integrations.py summary      JSON for the one-line summary, built-in features left out:
                               {"connected": n, "of": m, "names": [...], "problems": [...], "unknown": [...]}

Fast and offline: it reads only the settings and files on this Mac. Whether a claude.ai connector
is connected comes from the last setup check (doctor.py writes setup/connectors.json), so it says
"unknown" until the check has run once.
"""
import glob
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ai  # noqa: E402
import build_prompt as bp  # noqa: E402
import cfg  # noqa: E402

CONNECTORS = os.path.join(cfg.SUPPORT, "setup", "connectors.json")
STALE = 7 * 86400   # a connector state older than a week isn't trusted


# ---- what this Mac knows ----------------------------------------------------------------------

def connectors(c=None):
    """{server name: True | False} from the last setup check, or None when there is none (or it is
    old, or was made for the other AI: Claude's connectors and Codex's servers are not the same)."""
    try:
        with open(CONNECTORS) as f:
            d = json.load(f)
        if time.time() - float(d.get("checked", 0)) > STALE:
            return None
        if d.get("provider", "claude") != ai.provider(cfg.load() if c is None else c):
            return None
        s = d.get("servers")
        return {k: v for k, v in s.items() if isinstance(k, str) and isinstance(v, bool)} if isinstance(s, dict) else None
    except Exception:
        return None


def save_connectors(listing):
    """Written by doctor.py from `claude mcp list`: which servers are connected now."""
    servers = parse_mcp_list(listing)
    if not any(k.startswith("claude.ai ") for k in servers):
        return   # no claude.ai lines at all (offline, signed out): that says nothing about them
    os.makedirs(os.path.dirname(CONNECTORS), mode=0o700, exist_ok=True)
    import util
    util.atomic_write_json(CONNECTORS, {"checked": time.time(), "servers": servers, "provider": ai.provider(cfg.load())})


def parse_mcp_list(text):
    """`claude mcp list` lines like "claude.ai Notion: https://… - ✓ Connected" → {"claude.ai Notion": True}."""
    out = {}
    for line in (text or "").splitlines():
        m = re.match(r"^([^:\n]{1,80}?): .* - (.+)$", line.strip())
        if m:
            status = m.group(2)
            out[m.group(1).strip()] = "✓" in status or bool(re.search(r"\bConnected\b", status))
    return out


def connector(ctx, name):
    """True / False / None (unknown) for a claude.ai connector, e.g. "Notion"."""
    s = ctx["connectors"]
    if s is None:
        return None
    if "claude.ai " + name not in s and ctx.get("openai"):
        return None   # Codex lists every connector, so a missing line is a state it couldn't tell
    return bool(s.get("claude.ai " + name, False))


def codex_words(t):
    """The same text for an owner who uses OpenAI's Codex instead of Claude."""
    t = t.replace("claude.ai → Settings → Connectors", "its Connect button in Settings")
    t = t.replace("Claude connectors", "Codex MCP servers").replace("other connectors", "other MCP servers")
    t = t.replace("Set up with Claude", "Set up with Codex")
    return re.sub(r"\bClaude\b", "Codex", t)


def ai_row(c, ctx):
    if c.get("llmBackend") == "openai":
        try:
            cfg.processing_backend(c)
        except ValueError:
            return "problem", "local model settings are incomplete"
        return "unknown", "local model selected; server not checked"
    have = ai.installed(c)
    p = ai.provider(c)
    other = {"claude": "openai", "openai": "claude"}[p]
    label = {"claude": "Claude Code (Anthropic)", "openai": "Codex (OpenAI)"}
    if not have[p]:
        return "problem", label[p] + " isn't installed"
    return "on", label[p] + ("; " + label[other] + " is installed too: switch in Settings" if have[other] else "")


def linkedin_found():
    """A LinkedIn Connections.csv in Downloads (the export arrives as a zip people unpack there), or ""."""
    home = os.path.expanduser("~")
    for pat in ("Downloads/Connections.csv", "Downloads/*/Connections.csv", "Downloads/*/*/Connections.csv"):
        # Folder names in Downloads are anyone's: only a plain path goes into Claude's first message.
        hits = sorted((p for p in glob.glob(os.path.join(home, pat)) if re.fullmatch(r"[\w .()/~+-]{1,300}", p)),
                      key=lambda p: -os.path.getmtime(p))
        if hits:
            return hits[0]
    return ""


def tilde(p):
    home = os.path.expanduser("~")
    return "~" + p[len(home):] if p.startswith(home + os.sep) else p


# ---- the integrations -------------------------------------------------------------------------
# Each status function gets the settings and ctx and returns (state, detail). Keep the detail to a
# few plain words for the Settings page; no links, names or other personal data in it.

def notion(c, ctx):
    dbs = []
    if bp.link(c.get("notionCallsURL")) or bp.text(c.get("notionCallsDatabase")):
        dbs.append("team database")
    if bp.link(c.get("privateNotionURL")) or bp.text(c.get("privateNotionDatabase")):
        dbs.append("private database")
    named = c.get("notionDatabases") if isinstance(c.get("notionDatabases"), dict) else {}
    n = sum(1 for v in named.values() if bp.link(v))
    if n:
        dbs.append(f"{n} more database" + ("s" if n > 1 else ""))
    on = connector(ctx, "Notion")
    if dbs:
        where = "files to your " + ", ".join(dbs)
        if on is False:
            return "problem", where + ", but the Notion connector isn't connected"
        if on is None:
            # A database in the settings says nothing about the connector: not "connected" until the check has looked.
            return "unknown", where + "; the Notion connector isn't checked yet"
        return "on", where
    import deliver
    if on:
        if deliver.configured(c):
            return "off", "connected, not used: calls go to your other places"
        return "off", "connected, but no database chosen yet: calls wait until you choose one"
    return "off", "not connected"


def destination(kind, what):
    def status(c, ctx):
        import deliver
        good = [k for k, v in deliver.configured(c).items() if v.get("type") == kind]
        d = c.get("destinations") if isinstance(c.get("destinations"), dict) else {}
        bad = [k for k, v in d.items() if isinstance(v, dict) and v.get("type") == kind and k not in good]
        # Names only (the owner's own labels): never a path or an address, which can be a secret.
        if bad:
            return "problem", "settings need fixing: " + ", ".join(x[:30] for x in bad[:3])
        if good:
            return "on", what + " " + ", ".join(f"“{x[:30]}”" for x in good[:3]) + (f" and {len(good) - 3} more" if len(good) > 3 else "")
        return "off", "not connected"
    return status


def google_calendar(c, ctx):
    on = connector(ctx, "Google Calendar")
    if on is None:
        return "unknown", "not checked yet"
    return ("on", "names each call's guests from the invite") if on else ("off", "not connected: guests are named from the call alone")


def linkedin(c, ctx):
    if bp.connections_file(c):
        return "on", "your connections' roles and companies"
    v = c.get("linkedinConnections")
    if isinstance(v, str) and v.strip():
        return "problem", "the export file isn't there any more"
    return "off", "not connected"


def web_lookup(c, ctx):
    if bp.web_lookup(c):
        return "on", "Claude searches each guest's name and company"
    return "off", "off: guests' names stay out of web searches"


def brief_linkedin(c, ctx):
    if ai.openai(c):
        # brief.py opens Chrome only through Claude in Chrome (Claude Code): with Codex nothing reads
        # a profile, whatever briefLinkedIn says, so the row never shows as on.
        return "off", "only with Claude Code: Codex can't read pages in your Chrome"
    if c.get("briefLinkedIn") is not True:
        return "off", "off"
    if not bp.web_lookup(c):
        return "problem", "needs web lookup on, to find the profile"
    return "on", "reads each guest's profile in your Chrome"


def join_card(c, ctx):
    if c.get("joinPopup", True) is False or c.get("joinPopupSeconds", 180) == 0:
        return "off", "off"
    links = c.get("calendarLinks")
    n = len([x for x in links if isinstance(x, str) and x.strip()]) if isinstance(links, list) else 0
    # Never the links themselves: each is a secret address of a calendar.
    if n:
        return "on", f"reads {n} calendar link" + ("s" if n > 1 else "") + " and the Mac's Calendar"
    # Whether the Mac's Calendar is allowed is known only to the app (app_check "calendar").
    if c.get("calendarConnector", True) is False:
        return "unknown", "reads the Mac's Calendar app"
    # The app decides: the connector is read when the Mac's Calendar has no meetings.
    return "unknown", "reads the Mac's Calendar app, or Google Calendar through your connector when it has no meetings with a link"


def brief(c, ctx):
    if c.get("brief", True) is False or c.get("briefSeconds", 240) == 0:
        return "off", "off"
    ahead = c.get("briefAheadMinutes", 10)
    ahead = ahead if isinstance(ahead, int) and not isinstance(ahead, bool) and ahead >= 0 else 10
    when = f", ready {ahead} min before calendar meetings" if ahead else ""
    return "on", "who it is with, last time, open items" + when


def brief_no_link(c, ctx):
    if c.get("brief", True) is False or c.get("briefSeconds", 240) == 0:
        return "off", "off: the brief is off"
    if c.get("briefNoLink") is not True:
        return "off", "off: briefs only for meetings with a video link"
    return "on", "in-person and phone meetings get a brief too"


def brief_connector(key, name):
    def status(c, ctx):
        on = connector(ctx, name)
        if c.get(key) is True:
            if on is False:
                return "problem", f"on, but the {name} connector isn't connected"
            return "on", "Claude looks them up in your " + ("Notion" if name == "Notion" else "email")
        if on:
            return "off", f"{name} is connected: turn this on to use it"
        return "off", "not connected"
    return status


def other_sources(c, ctx):
    """Every other source in one row: read-only tools from the owner's connectors, for the brief
    (briefTools) and for the notes (extraTools), and their own program (briefCommand). All are set
    up from the same conversation."""
    import brief as br
    parts = []
    n = len(set(br.brief_tools(c)) | set(bp.extra_tools(c)))
    if n:
        parts.append(f"{n} read-only tool" + ("s" if n > 1 else "") + " from your other connectors")
    # Found in the connectors by themselves (discover_tools.py): turned on, or waiting for an OK.
    try:
        import discover_tools
        f = discover_tools.found(c)
    except Exception:
        f = {"using": [], "ask": []}
    waiting = f"{len(f['ask'])} that may cost money waiting for your OK" if f["ask"] else ""
    v = c.get("briefCommand")
    if br.command(c):
        parts.append("your own program")
    elif (isinstance(v, str) and v.strip()) or (isinstance(v, list) and v):
        return "problem", "; ".join(parts + ["your own program isn't there or can't run"])
    if parts:
        return "on", " and ".join(parts) + ("; " + waiting if waiting else "")
    if waiting:
        return "off", "found " + waiting
    return "off", "none yet: a CRM, contacts, a messages archive or your own notes"


def follow_up(c, ctx):
    import followup
    where = followup.open_in(c)
    if where == "off":
        return "off", "off: no drafts after calls"
    where_words = {"auto": "your email app", "default": "your default email app", "mail": "Apple Mail",
                   "outlook": "the Outlook app", "gmail": "Gmail in the browser", "outlookWeb": "Outlook on the web"}
    if where == "copy":
        return "on", "drafts are copied to the clipboard"
    return "on", "drafts open in " + where_words.get(where, "your email app")


def linkedin_ask(c, ctx):
    # Looked for only here, from Terminal: the app's list never opens Downloads (macOS would ask).
    found = linkedin_found()
    if found:
        return (f"Use my LinkedIn connections export for guest background: set linkedinConnections to {json.dumps(tilde(found))} "
                "(found in my Downloads folder), run the check, and tell me in one line what it does.")
    return ("Help me connect my LinkedIn connections export for guest background: tell me how to download it "
            "(LinkedIn → Settings → Data privacy → Get a copy of your data → Connections), then ask me where it is and set linkedinConnections.")


GUESTS = "What Claude checks about guests"
AROUND = "Before and after the call"

ITEMS = [
    {"id": "ai", "group": "Your AI", "name": "Call note processing", "status": ai_row, "connect": "",
     "what": "The selected local model or CLI writes call notes. Cloud briefs and connector filing use the CLI."},
    {"id": "notion", "group": "Where calls go", "name": "Notion", "status": notion, "connect": "claude",
     "what": "Each call's notes and coaching, filed in your Notion databases by your rules.",
     "ask": "Help me connect Notion: check the Notion connector works, then choose (or create) the database(s) my calls are filed in, and which call types go where."},
    {"id": "folder", "group": "Where calls go", "name": "Notes folder", "status": destination("folder", "notes go to"),
     "connect": "claude",
     "what": "One Markdown note per call in a folder: Obsidian, Logseq, iA Writer, or a synced folder.",
     "ask": "Help me file my calls as Markdown notes in a folder (a destinations entry of type folder): ask which app or folder I use (for Obsidian, find my vault), which call types should go there, and what to include, then set it and the sharing rules."},
    {"id": "apple-notes", "group": "Where calls go", "name": "Apple Notes", "status": destination("apple-notes", "notes go to"),
     "connect": "claude",
     "what": "One note per call in the Notes app, in a folder you choose (synced by iCloud to your iPhone).",
     "ask": "Help me file my calls in Apple Notes (a destinations entry of type apple-notes): ask which Notes folder (default Calls) and account (default: Notes' default account), which call types should go there (as well as Notion or instead), and what to include, then set it and the sharing rules. Tell me macOS asks once to let Call Recorder control Notes."},
    {"id": "webhook", "group": "Where calls go", "name": "Webhook", "status": destination("webhook", "sends to"),
     "connect": "claude",
     "what": "One JSON post per call to Zapier, Make, n8n or your own server (and from there Google Docs, a CRM…).",
     "ask": "Help me send my calls to a webhook (a destinations entry of type webhook): ask where it should go (Zapier, Make, n8n, my own server) and which call types, explain the signature or bearer token option, then set it and the sharing rules."},

    # The recorder's own features, each with its switch here (the app shows the control in place of a button).
    {"id": "join-card", "group": AROUND, "name": "Join card", "status": join_card, "connect": "claude", "builtin": True,
     "app_check": "calendar",
     "what": "Before a meeting with a Meet, Zoom or Teams link, a card joins it in one click.",
     "ask": "Help me get my work meetings into the Join card: check whether they show up in the Mac's Calendar app, and if not, help me add my calendar's secret link (step 12 in your guide)."},
    {"id": "brief", "group": AROUND, "name": "Brief", "status": brief, "connect": "", "builtin": True,
     "what": "When a call starts: who it is with, last time, what is still open. Only you see it."},
    {"id": "brief-no-link", "group": AROUND, "name": "Meetings with no video link", "status": brief_no_link, "connect": "",
     "builtin": True,
     "what": "A brief for calendar meetings with no video link too (in person, a phone call), shown a minute before they start. Meetings with only teammates never get one."},
    {"id": "follow-up", "group": AROUND, "name": "Follow-up email", "status": follow_up,
     "connect": "claude", "builtin": True,
     "what": "After a work call, a recap email drafted for you to check and send. Never sent by itself.",
     "ask": "Help me set up follow-up email drafts: tell me in two lines what they do, work out where I write email (the guide says how), then confirm with me and set followUpOpenIn and followUpAccount."},

    # For the brief and the notes alike.
    {"id": "google-calendar", "group": GUESTS, "name": "Google Calendar", "status": google_calendar,
     "connect": "connectors",
     "what": "Names each call's guests and their companies from the invite.",
     "ask_codex": "I just connected Google Calendar to Codex. Check it works by listing my calendars (nothing else), then tell me in one line what Call Recorder uses it for."},
    {"id": "web-lookup", "group": GUESTS, "name": "Web lookup", "status": web_lookup, "connect": "claude", "builtin": True,
     "what": "Each guest's public role and background. Only words from the invite are searched.",
     "ask": "Explain in two lines what web lookup of guests does (webLookup), then ask me whether to turn it on or off and set it."},
    {"id": "brief-linkedin", "group": GUESTS, "name": "LinkedIn profile", "status": brief_linkedin, "connect": "",
     "builtin": True,
     "what": "For the brief, looks each guest up on LinkedIn in your signed-in Chrome and reads the page (Claude in Chrome). Read only, never clicks or messages; they may see you viewed their profile, and the tab shows if you share your screen.",
     # Said as it is for Codex (not through codex_words: "Claude Code" is the point here).
     "what_codex": "Reads each guest's LinkedIn page in your signed-in Chrome for the brief. This needs Claude in Chrome, which only Claude Code has: with Codex the brief leaves LinkedIn profiles out.",
     },
    {"id": "brief-notion", "group": GUESTS, "name": "Notion search", "status": brief_connector("briefNotion", "Notion"),
     "connect": "claude",
     "what": "Searches your Notion for the people on the call (read only).",
     "ask": "Explain in two lines what Notion lookups in the call-start brief do (briefNotion), check my Notion connector is there, then ask me whether to turn it on and set it."},
    {"id": "brief-email", "group": GUESTS, "name": "Email history", "status": brief_connector("briefEmail", "Gmail"),
     "connect": "claude",
     "what": "Reads your latest email threads with the people on the call, and about once a week your sent mail to learn how you write follow-ups (Gmail connector, read only).",
     "ask": "Explain in two lines what email lookups in the call-start brief do (briefEmail), check my Gmail connector is there (if not, send me to claude.ai → Settings → Connectors), then ask me whether to turn it on and set it."},
    {"id": "brief-more", "group": GUESTS, "name": "Other sources", "status": other_sources, "connect": "claude",
     "what": "A CRM, contacts or your own notes, for the brief (only you see it). The read-only lookups in the tools you "
             "connected to Claude are found and turned on by themselves; switch each off below. A CRM can also feed the filed notes.",
     # briefTools results are shown only on the owner's screen; extraTools results go onto filed pages
     # the team may see. So a tool goes into extraTools only for professional background, and only
     # once the owner says yes to that (setup.md, steps 9 and the brief).
     "ask": "Help me add another source Claude checks about the people on my calls. Ask me what I'd like it to draw on (a CRM, "
            "contacts, a messages archive, a notes folder, a home-grown database), then pick the way that fits: if one of my other "
            "connectors has read-only tools for it, list the ones that would help, ask me which to use and set them in briefTools "
            "(the call-start brief, shown only to me). Only for professional background such as a CRM, also ask whether what it "
            "finds may go into the filed notes, which my team may see; only if I say yes, add those tools to extraTools too. Never "
            "put a personal source (contacts, messages) in extraTools. If it lives on this Mac or in a system of my own, help me "
            "with a program for briefCommand (explain the JSON it gets and what it should print, then ask for its full path and "
            "set it). If it can't be used, say so in one line."},
    # Listed only once it is set up (or broken): nobody makes a LinkedIn export for this.
    {"id": "linkedin", "group": GUESTS, "name": "LinkedIn connections", "status": linkedin, "connect": "claude",
     "only_when_set": True,
     "what": "Your own LinkedIn data export: guests' roles and companies, read on this Mac.",
     "ask": linkedin_ask},
]

OTHER_ASK = ("I want to connect another tool to Call Recorder. Ask me which tool and what I want from it, then tell me plainly "
             "whether Call Recorder can use it today and how (see the Integrations list in your guide), set it up if it can, "
             "and if it can't, say so in one line.")


def context(c=None):
    return {"connectors": connectors(c), "openai": ai.provider(c) == "openai"}


def rows(c=None, ctx=None, hidden=False):
    """hidden: also the rows the app leaves out until they are set up (for the setup conversation's guide)."""
    c = cfg.load() if c is None else c
    if c.get("llmBackend") == "openai":
        state, detail = join_card({**c, "calendarConnector": False}, {})
        return [{"id": "join-card", "group": AROUND, "name": "Join card", "builtin": True,
                 "state": state, "detail": detail, "action": "", "button": "", "app_check": "calendar",
                 "what": "Show a join button for an upcoming meeting with a supported link."}]
    ctx = context(c) if ctx is None else ctx
    out = []
    for it in ITEMS:
        try:
            state, detail = it["status"](c, ctx)
        except Exception:
            state, detail = "unknown", "couldn't tell"
        if it.get("only_when_set") and state == "off" and not hidden:
            continue
        action = it["connect"]
        connected = action == "connectors" and state == "on"   # connected: nothing to change from here
        if action == "connectors" and ai.openai(c):
            action = "claude"   # Codex: the Connect conversation adds the server and signs in (setup-with-claude.sh)
        button = ("Change…" if state == "on" else "Connect…") if action else ""
        if connected:
            action, button = "", ""
        what = it["what"]
        if ai.openai(c) and it.get("what_codex"):
            what = it["what_codex"]   # its status wrote the detail for Codex itself
        elif ai.openai(c) and it["id"] != "ai":
            what, detail = codex_words(what), codex_words(detail)
        group = codex_words(it["group"]) if ai.openai(c) else it["group"]
        row = {"id": it["id"], "group": group, "name": it["name"], "what": what,
               "state": state, "detail": detail, "action": action, "button": button}
        if it.get("builtin"):
            row["builtin"] = True
        if it.get("app_check"):
            # A check only the app can make (a Mac permission): it fills in the state when this can't tell.
            row["app_check"] = it["app_check"]
        out.append(row)
    return out


def summary(c=None, ctx=None):
    """What is connected, for the one-line summary: only what the owner connected or set up, never
    the recorder's own features that are on by default. "unknown" rows (not checked yet) are not
    counted as connected."""
    # The AI that writes the notes is what the app runs on, not a tool the owner connected.
    mine = [r for r in rows(c, ctx) if not r.get("builtin") and r["id"] != "ai"]
    names = lambda state: [r["name"] for r in mine if r["state"] == state]   # noqa: E731
    on = names("on")
    return {"connected": len(on), "of": len(mine), "names": on, "problems": names("problem"), "unknown": names("unknown")}


# Ids of rows since merged into another, so an older app's button still opens the right conversation.
RENAMED = {"brief-tools": "brief-more", "brief-command": "brief-more", "lookup-tools": "brief-more"}


def ask(id, c=None, ctx=None):
    """The first thing Set up with Claude is asked for this integration ("" when it has none)."""
    id = RENAMED.get(id, id)
    if id == "other":
        return OTHER_ASK
    c = cfg.load() if c is None else c
    it = next((x for x in ITEMS if x["id"] == id), None)
    if not it or (it["connect"] != "claude" and not (it["connect"] == "connectors" and ai.openai(c))):
        return ""
    a = it.get("ask", "") or it.get("ask_codex", "")
    if callable(a):
        a = a(c, context(c) if ctx is None else ctx)
    if ai.openai(c):
        a = it.get("ask_codex", a)
        a = codex_words(a)
    return a


def text(c=None, ctx=None):
    mark = {"on": "✓", "off": "○", "problem": "✗", "unknown": "?"}
    lines, group = [], None
    for r in rows(c, ctx, hidden=True):
        if r["group"] != group:
            group = r["group"]
            lines.append(f"{group}:")
        lines.append(f"  {mark.get(r['state'], '?')} {r['name']} [{r['id']}]: {r['detail']}. {r['what']}")
    return "\n".join(lines)


def main(argv):
    if argv[:1] == ["ask"] and len(argv) == 2:
        a = ask(argv[1])
        if not a:
            print(f"no integration {argv[1]!r} to set up with Claude", file=sys.stderr)
            return 2
        print(a)
        return 0
    if argv == ["summary"]:
        print(json.dumps(summary(), ensure_ascii=False))
        return 0
    if argv == ["--text"]:
        print(text())
        return 0
    if argv:
        print(__doc__, file=sys.stderr)
        return 2
    for r in rows():
        print(json.dumps(r, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
