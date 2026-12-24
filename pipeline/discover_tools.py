#!/usr/bin/env python3
"""Finds the read-only tools the owner has already connected to Claude (or Codex) that would help
the call-start brief, and turns them on: each server has its off switch in the app, and one turned
off stays off. Lookups that may cost money (a paid data service, a tool that spends credits, a
server not known here that only looks people and companies up) wait for the owner's OK instead.

  discover_tools.py scan        ask the AI's CLI which MCP servers are connected and what tools each
                                has, turn the useful free ones on for the brief (briefTools), keep what
                                was found in setup/tools-found.json, and print it (run by the unattended
                                first setup and by the setup check)
  discover_tools.py found       what was found, as JSON, for the app's Settings (Before a call):
                                {"using": [{"server", "name", "paid", "on", "tools": [{"name", "label"}]}],
                                 "ask": [the same, for tools that may cost money]}
  discover_tools.py set <server> on|off   the owner's switch for that server's found free tools
  discover_tools.py set <server> use|decline   the same for its tools that may cost money
  discover_tools.py --text      the same for a person (and for Set up with Claude's guide)

Which tools are offered is decided here, by their names, never by the AI: a tool must say it reads
(the same rule as briefTools and extraTools: build_prompt.extra_tools) and be about people, companies,
deals, conversations or meetings (USEFUL), not about the server's own machinery (MACHINERY) and not
about secrets, money movements or health records (SENSITIVE, SENSITIVE_SERVER). Servers
the brief already uses another way (Notion, Gmail, Google Calendar) and the tools Call Recorder or
the AI's own apps bring are left out. What a server says about its tools is never read (its MCP
annotations can only keep a tool out, never put one in): a connected server can't talk its way into
the brief. Names are short and plain (TOOL_PART), as they go into the brief's prompt. Only the brief uses them (shown on the owner's
screen; the brief reaches the call's page only as prep.py cuts it: whole only when the page stays the
owner's): extraTools, whose results reach the filing session itself, are never set here.

How the list is read (neither asks the model anything, so no tokens are used):
  Claude  `claude -p` in stream-json mode, spoken to with the SDK's control messages: initialize,
          then mcp_status again every half second until no connector is still connecting (about 3
          seconds); each connected server comes with its tools. (Its first output line, system init,
          comes before the claude.ai connectors are connected, so it has none of their tools.)
  Codex   `codex app-server` (JSON-RPC on stdin and stdout): mcpServerStatus/list gives each server
          with its tools, without starting a conversation (about a second). Only the owner's own
          servers (`codex mcp add`) and, signed in with ChatGPT, the owner's ChatGPT apps (one server
          of Codex's, codex_apps), each app named as a server of its own: codex_apps_<namespace>
          (codex_shim.py turns on only the apps a run uses). Gmail, Google Calendar and Notion are
          left out as with Claude (SKIP).
"""
import contextlib
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ai  # noqa: E402
import build_prompt as bp  # noqa: E402
import codex_shim  # noqa: E402
import cfg  # noqa: E402
import util  # noqa: E402

WORK = os.path.join(cfg.SUPPORT, "setup")
FOUND = os.path.join(WORK, "tools-found.json")
PER_SERVER = 10   # tools offered from one server
RESCAN = 3600     # the setup check looks again at most this often (seconds)
SETTLE = 2        # seconds before two equal answers from Claude Code count as its list
GONE_AFTER = 2    # scans in a row without a server before what was turned on from it comes out
SERVER_NAME = re.compile(r"^(?!.*__)[A-Za-z0-9_-]{1,64}$")
TOOL_PART = re.compile(r"^(?!.*__)[A-Za-z0-9_-]{1,64}$")

# Servers the brief reads another way (briefNotion, briefEmail, the invite and the Mac's Calendar),
# and the AI's and Call Recorder's own: never offered. Matched against the server's name with
# claude.ai's "claude_ai_" taken off (a second copy, "Gmail_2", too).
SKIP = re.compile(r"^(notion|gmail|google[-_ ]?calendar|callrec|codex[-_]?\w*|claude[-_]?in[-_]?chrome|"
                  r"claude[-_]?code[-_]?\w*|computer[-_]?use|remote[-_]?devices|ide|memory|"
                  r"claude[-_]?(docs|artifacts|browser|preview)\w*)([-_]\d+)?$", re.I)
# A tool is about the people on a call: who they are, their company, the deal, what was said or met.
USEFUL = re.compile(r"person|people|contact|compan|account|deal|lead(?!er)|opportunit|crm|customer|client|candidate|"
                    r"prospect|relationship|conversation|thread|message|chat|email|mail|meeting|"
                    r"call|interaction|activit|history|profile|recently[-_]?met|member", re.I)
# A messaging app's own words for where its messages are and who wrote them: useful only on a server
# named after one (chat_server), as "slack_search_public" and "slack_read_channel" never say "message".
CHAT_USEFUL = re.compile(r"^(channels?|users?|public|private|dms?)$", re.I)
CHAT_PLACE = re.compile(r"^(channels?|public|private|dms?)$", re.I)   # those that say where messages are
# ... unless another word is about signing in, or opens or leaves something ("list_user_sessions",
# "get_or_open_dm").
CHAT_NOT = re.compile(r"^(sessions?|sign\w*|devices?|or|open|join|leave|kick|ban)$", re.I)
# Words that make it about the server's own machinery (or money), whatever else the name says: any
# word of the tool's name (split at _ and -) that starts with one of these ("deployments", not "profile").
MACHINERY = re.compile(r"^(schema|deploy|domain|dns|cert|env|branch|repo|commit|pull|build|sandbox|flag|firewall|"
                       r"drain|alias|edge|kms|bucket|table|migration|function|webhook|token|key|secret|billing|"
                       r"usage|config|setting|log|metric|trace|status|health|version|permission|label|"
                       r"template|draft|spam|trash|attachment|download|file|upload|calendar|schedule|availab|event|"
                       r"board|toolbar|comment|error|sync|access|group|balance|payment|invoice|charge|payout|"
                       r"subscription|price|product|refund|dispute|"
                       r"slot|routing|invite|tag|attribute|organization|org|team|workspace|project|skill)", re.I)
# Words that make a tool about secrets, money movements or health records, whatever else its name
# says ("get_account_credentials", "list_account_transactions", "get_patient_history"): never
# offered. Any word of the tool's name that starts with one of these.
SENSITIVE = re.compile(r"^(credential|creds?$|password|passwd|pwd|passphrase|passcode|pin$|secret|otp|totp|mfa|2fa|login|"
                       r"auth(?!or)|oauth|recovery|seed$|mnemonic|cvv|"
                       r"cookie|apikey|ssh|vault|wallet|bank|iban|transaction|payroll|salar|"
                       r"compensation|wage|tax|ssn|passport|patient|medical|health|diagnos|prescription|clinical|"
                       r"insurance)", re.I)
# Two words that say it together ("get_customer_card_number", "get_account_recovery_codes").
SENSITIVE_PAIR = re.compile(r"card[-_]?(number|no|detail|data)|(backup|recovery|security)[-_]?(code|key|phrase)|"
                            r"seed[-_]?phrase|private[-_]?key|account[-_]?(number|session)", re.I)
# Servers that hold those: a password manager, a cloud account, a bank, health or payroll records.
# None of their tools is offered, whatever the tool is called ("mcp__1password__get_account").
SENSITIVE_SERVER = re.compile(r"1password|onepassword|bitwarden|lastpass|dashlane|keepass|keeper|vault|keychain|"
                              r"nordpass|proton[-_]?pass|passbolt|enpass|roboform|authy|authenticator|passkey|"
                              r"(?<![a-z])(pass|creds?|pwd|totp|otp|2fa|mfa)(?![a-z])|"
                              r"secret|credential|password|(?<![a-z])(aws|gcp|azure|iam|okta|auth0|ehr|emr|fhir|hr|hris)"
                              + r"(?![a-z])" + r"|gcloud|google[-_]?cloud|amazon[-_]?web|cloudflare|digitalocean|"
                              r"bank|plaid|brokerage|payroll|gusto|rippling|bamboo|workday|"
                              r"mercury|brex|revolut|monzo|coinbase|binance|robinhood|schwab|fidelity|barclays|hsbc|"
                              r"wells[-_]?fargo|paypal|venmo|"
                              r"(?<![a-z])(chase|wise|n26|citi|ramp|sofi|kraken|amex|adp|deel)(?![a-z])|"
                              r"personio|justworks|paychex|hibob|"
                              r"patient|medical|health|clinic|epic(?![a-z])|cerner|athena", re.I)


def machinery(tool):
    return bool(SENSITIVE_PAIR.search(re.sub(r"(?<=[a-z0-9])(?=[A-Z])", "_", tool))) or any(
        MACHINERY.match(w) or SENSITIVE.match(w) for w in re.split(r"[-_]+|(?<=[a-z0-9])(?=[A-Z])", tool))


# The most telling first, so the cap per server keeps the best.
RANK = (re.compile(r"person|people|contact|relationship|profile|recently[-_]?met", re.I),
        re.compile(r"compan|account|deal|lead(?!er)|opportunit|crm|customer|client|candidate|prospect", re.I),
        re.compile(r"conversation|thread|message|chat|email|mail|history|interaction|activit|call", re.I))

# Lookups that may cost money: a paid data service, a server with a tool whose name says it spends
# credits (every tool of that server then), or a server not known here that only looks people and
# companies up (LOOKUP_ONLY below): that is what a data service sold by the lookup looks like, and a
# list of vendors can't keep up with new ones. They wait for the owner's OK.
NOT_A = r"(?![a-z])"
PAID_SERVER = re.compile(r"apollo|clearbit|zoominfo|hunter|lusha|people[-_]?data|pdl" + NOT_A + r"|proxycurl|rocketreach|"
                         r"crunchbase|pitchbook|cognism|seamless|snov|kaspr|contactout|signalhire|clay" + NOT_A + r"|"
                         r"dropcontact|datagma|coresignal|builtwith|similarweb|explorium|prospeo|leadiq|"
                         r"findymail|anymail|kendo|surfe|uplead|swordfish|nymeria|enrich|fullcontact|wiza|"
                         r"lead411|harmonic|diffbot|apify|phantombuster|brightdata|bright[-_]data|pipl|zerobounce|"
                         r"neverbounce|datanyze|salesintel|sales[-_]?nav|linkedin|scrap|"
                         r"crustdata|leadmagic|icypeas|dealroom|tracxn|predictleads|owler|cb[-_]?insights|"
                         r"dun[-_]?(and[-_]?)?bradstreet|dnb" + NOT_A + r"|bettercontact|ocean[-_]?io|rb2b|"
                         r"fullenrich|lemlist|amplemarket|zeliq|getprospect|norbert|skrapp|slintel|6sense|"
                         r"demandbase|bombora|leadfeeder|albacross|clearout|kickbox|emailable|bouncer|"
                         r"mattermark|preqin|sourcescrub|grata" + NOT_A + r"|specter|the[-_]?org" + NOT_A + r"|"
                         r"companies[-_]?api|opencorporates|northdata|creditsafe|experian|equifax|transunion|"
                         r"lexisnexis|spokeo|beenverified|whitepages|intelius|trestle|ekata|numverify|"
                         r"wappalyzer|hg[-_]?insights|waterfall|data[-_]?provider|people[-_]?search|"
                         r"contact[-_]?finder|email[-_]?finder|lead[-_]?gen|prospecting|firmographic", re.I)
# Servers that hold the owner's own records (a CRM, an address book): looking a person up there is
# free, also when that is all their offered tools do.
OWN_RECORDS_SERVER = re.compile(r"hubspot|salesforce|pipedrive|attio|affinity|copper(?![a-z])|zoho|freshsales|"
                                r"freshworks|dynamics|(?<![a-z])(crm|close|folk)(?![a-z])|contacts|address[-_]?book", re.I)
# A tool about the owner's own dealings (a deal, a conversation, a meeting, a customer): a server
# with one of these among its offered tools keeps records, it doesn't sell lookups. Not the words a
# data service uses as much for what it sells ("search_accounts", "search_candidates",
# "list_members"), and not as a detail of a person or company it looks up (ABOUT before the word:
# "get_person_work_history", "get_company_activity").
OWN_RECORDS = re.compile(r"deal|opportunit|crm|customer|client|relationship|conversation|thread|"
                         r"message|chat|email|mail|meeting|call|interaction|activit|history|recently[-_]?met", re.I)
ABOUT = re.compile(r"person|people|compan|employee|organi[sz]ation|org$|profile", re.I)


def own_records(tool):
    """Whether a tool's name says it reads the owner's own dealings (OWN_RECORDS)."""
    words = [w for w in re.split(r"[-_]+|(?<=[a-z0-9])(?=[A-Z])", tool) if w]
    if re.search(r"recently[-_]?met", tool, re.I):
        return True
    return any(OWN_RECORDS.search(w) and not any(ABOUT.match(x) for x in words[:i]) for i, w in enumerate(words))
PAID_TOOL = re.compile(r"enrich|reveal|credit|unlock|purchase|buy|bulk|export|verify|premium|paid|skip[-_]?trace|"
                       r"(find|lookup|get|search)[-_]?(\w+[-_])?(email|phone)", re.I)
# A tool's name says it reads: it starts with one of these (or with a word of its server's own name,
# then one of these: hubspot-search-objects) ...
READ_FIRST = ("get", "list", "search", "find", "fetch", "read", "query", "lookup")
# ... and has none of these words anywhere: they change something, start something or send something.
DOES = re.compile(r"^(and|then|mark|clear|save|block|run|execute|start|trigger|toggle|subscribe|unsubscribe|mute|"
                  r"pin|star|dismiss|empty|purge|flush|close|import|share|sync|enroll|sequence|notify|dial|sms|"
                  r"assign|convert|qualify|submit|pay|charge|send|create|update|delete|remove|write|post|edit|"
                  r"move|archive|insert|upsert|apply|add|set|merge|draft|reply|forward|upload|book|cancel|invite|"
                  r"approve|follow|connect|accept|reject|unlock|reveal|completion|complete|generate|prompt|"
                  r"markread|response|answer|ask)$", re.I)


def split(name):
    """("server", "tool") of a full tool name mcp__server__tool."""
    return tuple(name[5:].split("__", 1))


def plain(server):
    """A server's name without claude.ai's "claude_ai_" or a ChatGPT app's "codex_apps_" (codex_shim)."""
    return re.sub(r"^(claude_ai_|codex_apps_)", "", server)


def server_label(server):
    """How the owner knows a server: "claude_ai_Cal_com" → "Cal com", "codex_apps_notes_app" → "notes app"."""
    s = plain(server)
    return re.sub(r"[_-]+", " ", s).strip()[:40] or server[:40]


def tool_label(tool):
    """"get_person_summary" → "get person summary"."""
    return re.sub(r"[_-]+", " ", tool).strip()[:60]


def chat_server(server):
    """Whether a server is a messaging app's, by its name (Slack, WhatsApp…: build_prompt.CHAT_APP)."""
    return bool(bp.CHAT_APP.search(re.sub(r"[-_]+", " ", plain(server))))


def useful(name):
    """Whether a full tool name (mcp__server__tool) is offered for the brief: it reads (the briefTools
    rule, and no word that writes anywhere in its own name), it is about people, and it is short."""
    if not isinstance(name, str) or not bp.extra_tools({"extraTools": [name]}, 1):   # reads only, never Notion or the web
        return False
    server, tool = split(name)
    if not (SERVER_NAME.match(server) and TOOL_PART.match(tool)) or bp.WRITE.search(tool):
        return False
    # Words split at _ and - and at camelCase ("get_contactAndNotify" → get, contact, and, notify).
    words = [w.lower() for w in re.split(r"[-_]+|(?<=[a-z0-9])(?=[A-Z])", tool) if w]
    own = {w.lower() for w in re.split(r"[-_]+", plain(server)) if w}
    if words and words[0] in own and len(words) > 1:
        words = words[1:]
    chat = chat_server(server)
    if chat and "public_and_private" in tool.lower():   # where it searches, not a second thing it does
        words.remove("and")
    # Its first word reads; nothing after it acts ("search_and_email_leads", "mark_read_messages").
    if not words or words[0] not in READ_FIRST or any(DOES.match(w) for w in words[1:]):
        return False
    bare = plain(server)
    if SENSITIVE_SERVER.search(bare):
        return False
    if SKIP.match(bare) or bp.WEB.search(f"mcp__{bare}__{tool}"):   # a web search connector, through claude.ai or ChatGPT too
        return False
    if not USEFUL.search(tool) and not (chat and any(CHAT_USEFUL.match(w) for w in words[1:])
                                        and not any(CHAT_NOT.match(w) for w in words)):
        return False
    return not machinery(tool)


def rank(tool, server=""):
    if chat_server(server):   # finding the person, then reading and searching the messages
        words = re.split(r"[-_]+", tool)
        if any(re.match(r"users?$", w, re.I) for w in words):
            return 0
        if any(CHAT_PLACE.match(w) for w in words):
            return 2
    return next((i for i, r in enumerate(RANK) if r.search(tool)), len(RANK))


def offer(tools):
    """{server: [tool names to offer]} from every connected tool's full name, at most PER_SERVER a
    server, the most telling first; servers with none left out."""
    by = {}
    for name in tools:
        if useful(name):
            by.setdefault(split(name)[0], []).append(name)
    return {s: sorted(set(ts), key=lambda n: (rank(split(n)[1], s), n))[:PER_SERVER] for s, ts in sorted(by.items())}


def lookup_only(server, tools):
    """Whether a server not known here offers nothing but people and company lookups (no deal,
    conversation, meeting or customer tool): it may be a data service that charges for each one."""
    if OWN_RECORDS_SERVER.search(plain(server)):
        return False
    offered = [split(x)[1] for x in tools if useful(x)]
    if chat_server(server) and any(CHAT_PLACE.match(w) for t in offered for w in re.split(r"[-_]+", t)):
        return False   # it reads the owner's own channels and messages
    return bool(offered) and not any(own_records(t) for t in offered)


def named_paid(server, tools):
    """Whether the server's own name or one of its tools' names says it costs money."""
    return bool(PAID_SERVER.search(server) or any(PAID_TOOL.search(split(x)[1]) for x in tools))


def paid(server, tools):
    """Whether a server's tools may cost money: a paid data service, one of its tools says so, or
    all it offers is looking people and companies up (lookup_only)."""
    return named_paid(server, tools) or lookup_only(server, tools)


# ---- reading what is connected -----------------------------------------------------------------

def server_part(server):
    """A server's name as Claude Code puts it in its tools' names: every character outside letters,
    digits, _ and - as _; for a claude.ai connector also no runs of _ and none at either end
    ("claude.ai Cal.com" → claude_ai_Cal_com, "claude.ai HubSpot (EU)" → claude_ai_HubSpot_EU)."""
    s = re.sub(r"[^A-Za-z0-9_-]", "_", server)
    if server.startswith("claude.ai "):
        s = re.sub(r"_+", "_", s).strip("_")
    return s


def mcp_name(server, tool):
    return f"mcp__{server_part(server)}__{re.sub(r'[^A-Za-z0-9_-]', '_', tool)}"


RUNNING = None   # the probe running now, so a script stopped meanwhile (doctor.py) can stop it too


def kill_running():
    p = RUNNING
    if p is not None and p.poll() is None:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass


def stop(p, grace=3):
    """Ends a probe: its input closed first (its stdio servers then stop cleanly), then the whole
    process group it started, if it is still there after `grace` seconds."""
    try:
        p.stdin.close()
    except (OSError, ValueError):
        pass
    try:
        p.wait(grace)
    except subprocess.TimeoutExpired:
        pass
    if p.poll() is None:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
        p.wait()
    try:
        p.stdout.close()
    except (OSError, ValueError):
        pass


def writes(annotations):
    """The server itself says the tool changes something (MCP annotations: Codex passes them on as
    readOnlyHint / destructiveHint, Claude Code as readOnly / destructive): never offered, whatever its
    name. (A server saying a tool only reads is never taken as a reason to offer it.)"""
    a = annotations if isinstance(annotations, dict) else {}
    return any(a.get(k) is False for k in ("readOnlyHint", "readOnly")) or any(a.get(k) is True for k in ("destructiveHint", "destructive"))


def app_only(tool):
    """A tool its server marks as only for its app's own screens (_meta.ui.visibility ["app"])."""
    ui = ((tool.get("_meta") or {}).get("ui") or {}) if isinstance(tool.get("_meta"), dict) else {}
    v = ui.get("visibility") if isinstance(ui, dict) else None
    return isinstance(v, list) and "app" in v and "model" not in v


def claude_tools(claude, env=None, timeout=25):
    """Every connected MCP tool's full name, from Claude Code's own status of its MCP servers (the
    SDK control protocol: initialize, then mcp_status until no connector is still connecting), or
    None when it couldn't tell. No message is sent, so the model is never asked anything."""
    args = [claude, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--no-session-persistence", "--settings", '{"disableAllHooks": true}']   # the owner's hooks don't run for this
    os.makedirs(WORK, mode=0o700, exist_ok=True)   # run there, never in a project folder (its .mcp.json)
    try:
        p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             text=True, env=env, cwd=WORK, start_new_session=True)
    except OSError:
        return None
    global RUNNING
    RUNNING = p
    timer = threading.Timer(timeout, lambda: stop(p, 0))
    timer.start()

    def send(i, subtype):
        p.stdin.write(json.dumps({"type": "control_request", "request_id": i, "request": {"subtype": subtype}}) + "\n")
        p.stdin.flush()

    def answer(i):
        for line in p.stdout:
            try:
                m = json.loads(line)
            except ValueError:
                continue
            r = m.get("response") if isinstance(m, dict) and m.get("type") == "control_response" else None
            if isinstance(r, dict) and r.get("request_id") == i:
                return r.get("response") if r.get("subtype") == "success" else None
        return None
    try:
        send("init", "initialize")
        init = answer("init")
        acct = init.get("account") if isinstance(init, dict) else None
        # Signed out (or it can't reach its sign-in: run with a LOGNAME it doesn't expect, say), Claude
        # Code lists no servers at all, which is not the same as none connected.
        # Signed in, the account has an email (and no tokenSource); signed out, tokenSource is "none".
        if not isinstance(acct, dict) or acct.get("tokenSource") == "none" or not (acct.get("email") or acct.get("tokenSource")):
            return None
        start, last = time.time(), None
        for n in range(30):   # at most 15 seconds
            send(f"s{n}", "mcp_status")
            r = answer(f"s{n}")
            if not isinstance(r, dict) or not isinstance(r.get("mcpServers"), list):
                return None
            servers = [x for x in r["mcpServers"] if isinstance(x, dict)]
            settled = not r.get("connectorsPending") and not any(x.get("status") == "pending" for x in servers)
            # An answer straight away may come before the claude.ai connectors are even being connected:
            # taken once it is the same twice in a row, or after 3 seconds.
            same = r == last
            last = r
            took = time.time() - start
            # One server that never connects (unreachable, slow to start) mustn't hold up the rest: once
            # the claude.ai connectors are listed, after 8 seconds it counts as not working now.
            late = took > 8 and not r.get("connectorsPending")
            if (settled and ((same and took >= SETTLE) or took > 3)) or late:
                named = [x for x in servers if isinstance(x.get("name"), str)]
                # A server that is there but not working now (failed, needs signing in): "<server>__*",
                # so what was turned on from it stays on until it is really removed.
                # A tool the server says writes (or is for its app only): "<server>__~<tool>", never
                # offered, but still read for whether the server may cost money (paid).
                return [f"mcp__{server_part(x['name'])}__*" for x in named if x.get("status") != "connected"] + [
                    f"mcp__{server_part(x['name'])}__" + ("~" if writes(t.get("annotations")) or app_only(t) else "")
                    + re.sub(r"[^A-Za-z0-9_-]", "_", t["name"])
                    for x in named if x.get("status") == "connected"
                    for t in x.get("tools") or [] if isinstance(t, dict) and isinstance(t.get("name"), str) and t["name"]]
            time.sleep(0.5)
        return None
    except (OSError, ValueError):
        return None
    finally:
        timer.cancel()
        stop(p)


def codex_tools(codex, env=None, timeout=25):
    """Every connected Codex MCP tool as mcp__<server>__<tool>, from `codex app-server`'s
    mcpServerStatus/list, or None when it couldn't tell. Servers that need signing in are left out."""
    os.makedirs(WORK, mode=0o700, exist_ok=True)
    try:
        p = subprocess.Popen([codex, "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, text=True, env=env, cwd=WORK, start_new_session=True)
    except OSError:
        return None
    global RUNNING
    RUNNING = p
    deadline = time.time() + timeout

    def send(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    def answer(i):
        for line in p.stdout:
            if time.time() > deadline:
                return None
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if isinstance(m, dict) and m.get("id") == i:
                return m.get("result") if "result" in m else None
        return None

    timer = threading.Timer(timeout, lambda: stop(p, 0))
    timer.start()
    try:
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"clientInfo": {"name": "call-recorder", "version": "1"}}})
        if answer(1) is None:
            return None
        send({"jsonrpc": "2.0", "method": "initialized"})
        out, cursor, seen = [], None, []
        for n in range(2, 12):   # pages
            send({"jsonrpc": "2.0", "id": n, "method": "mcpServerStatus/list",
                  "params": {"detail": "toolsAndAuthOnly", **({"cursor": cursor} if cursor else {})}})
            r = answer(n)
            if not isinstance(r, dict) or not isinstance(r.get("data"), list):
                return None   # a page that didn't read: a part of the list would look like servers removed
            seen += r["data"]
            for s in r["data"]:
                if not isinstance(s, dict) or not isinstance(s.get("name"), str):
                    continue
                if s["name"] == codex_shim.APPS:
                    if codex_shim.apps_allowed():   # none with a local model
                        out += app_tools(s)
                    continue
                if str(s.get("authStatus") or "").lower() in ("notloggedin", "not_logged_in") or s.get("toolsError"):
                    out.append(f"mcp__{s['name']}__*")   # there, but not working now (see claude_tools)
                    continue
                tools = s.get("tools")
                items = tools.values() if isinstance(tools, dict) else tools if isinstance(tools, list) else []
                out += [f"mcp__{s['name']}__{'~' if writes(t.get('annotations')) or app_only(t) else ''}{t['name']}"
                        for t in items if isinstance(t, dict) and isinstance(t.get("name"), str)]
            cursor = r.get("nextCursor")
            if not cursor:
                codex_shim.update_apps(seen, codex_shim.saved_apps())   # for the runs that use them
                return out
        return None
    except (OSError, ValueError):
        return None
    finally:
        timer.cancel()
        stop(p)


def app_tools(srv):
    """The owner's ChatGPT apps' tools (Codex's codex_apps server) as Call Recorder names them: each
    app a server of its own, mcp__codex_apps_<namespace>__<tool> (codex_shim.py). OpenAI's own
    built-in apps are left out."""
    apps = codex_shim.apps_from_status([srv])
    tools = srv.get("tools")
    out = []
    for t in (tools.values() if isinstance(tools, dict) else tools if isinstance(tools, list) else []):
        if not isinstance(t, dict) or not isinstance(t.get("name"), str) or "." not in t["name"]:
            continue
        ns, tool = t["name"].split(".", 1)
        if ns not in apps or not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", tool):
            continue
        out.append(f"mcp__{codex_shim.APP_PREFIX}{ns}__" + ("~" if writes(t.get("annotations")) or app_only(t) else "") + tool)
    return out


def connected_tools(c=None):
    """Every connected MCP tool's full name for the AI in use, or None when it couldn't tell."""
    c = cfg.load() if c is None else c
    if ai.openai(c):
        import codex_shim
        codex = codex_shim.codex_path(c)
        return codex_tools(codex, codex_shim.codex_env(codex)) if codex else None
    claude = ai.claude_code(c)
    if not claude:
        return None
    import doctor
    return claude_tools(claude, doctor.claude_env(claude))


# ---- what is used ------------------------------------------------------------------------------
# tools-found.json: {"tried-claude" / "tried-openai": <time of the last scan>, "claude": state, "openai": state}, each AI's state being
#   "checked"   when its last scan read the list
#   "offer"     {server: [tools]}  found useful, free: turned on unless the owner said otherwise
#   "paid"      {server: [tools]}  found useful, may cost money: used only once the owner says Use
#   "auto"      [tools]            turned on from here (scans or a switch), so they can come out again
#   "off"       [server, server#paid]  switched off (or No thanks) by the owner: never turned on here
#   "removed"   [tools]            turned on here, then taken out of briefTools another way: left out
#   "used"      [server]           the owner said Use to its tools that may cost money
#   "hand"      [server]           the owner pressed On for its free tools: a later scan that only
#                                  guesses it may cost money (lookup_only) leaves them on
#   "missing"   {server: n}        scans in a row that didn't see a server that tools came from
# Every change holds tools-found.lock, so a switch and a scan can't undo each other.

def read_found():
    return util.read_json(FOUND, {}, dict)


def due(c):
    """Whether the setup check should scan now: not within RESCAN of the last try for this AI."""
    try:
        return time.time() - float(read_found().get("tried-" + ai.provider(c)) or 0) >= RESCAN
    except (TypeError, ValueError):
        return True


def _state(data, provider):
    st = data.get(provider)
    st = st if isinstance(st, dict) else {}

    def m(k):
        v = st.get(k)
        return {s: [x for x in t if isinstance(x, str)] for s, t in v.items()
                if isinstance(s, str) and SERVER_NAME.match(s) and isinstance(t, list)} if isinstance(v, dict) else {}

    def ls(k):
        v = st.get(k)
        return [x for x in v if isinstance(x, str)] if isinstance(v, list) else []
    miss = st.get("missing") if isinstance(st.get("missing"), dict) else {}
    return {"checked": st.get("checked"), "offer": m("offer"), "paid": m("paid"), "auto": ls("auto"), "off": ls("off"),
            "removed": ls("removed"), "used": ls("used"), "hand": ls("hand"), "missing": {k: v for k, v in miss.items() if isinstance(k, str) and isinstance(v, int)}}


@contextlib.contextmanager
def locked():
    os.makedirs(WORK, mode=0o700, exist_ok=True)
    fd = os.open(os.path.join(WORK, "tools-found.lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def _save(data, provider, st):
    data = dict(data)
    data[provider] = st
    os.makedirs(WORK, mode=0o700, exist_ok=True)
    util.atomic_write_json(FOUND, data, indent=1)


def _all(data, key):
    """A list kept for each AI, for both together: a server switched off (or a tool taken out) under
    one stays off under the other."""
    return {x for p in ("claude", "openai") for x in _state(data, p)[key]}


def _brief_tools(data):
    return [x for x in data.get("briefTools") or [] if isinstance(x, str)] if isinstance(data.get("briefTools"), list) else []


def _fits(tools):
    return len(bp.extra_tools({"extraTools": tools}, bp.BRIEF_TOOLS_MOST + 1)) <= bp.BRIEF_TOOLS_MOST


def scan(c=None, tools=None):
    """Reads what is connected (or takes `tools`) and, for the brief (briefTools): turns on every free
    tool found that the owner hasn't switched off or taken out, and takes out what was turned on here
    from a server that two scans in a row didn't see. Returns what it turned on ([] when nothing),
    or None when it couldn't tell (nothing changes then)."""
    c = cfg.load() if c is None else c
    tools = connected_tools(c) if tools is None else tools
    prov = ai.provider(c)
    with locked():
        data = read_found()
        if tools is None:
            data["tried-" + prov] = time.time()   # the check doesn't try again for a while
            os.makedirs(WORK, mode=0o700, exist_ok=True)
            util.atomic_write_json(FOUND, data, indent=1)
            return None
        st = _state(data, prov)
        off, ever_removed = _all(data, "off"), _all(data, "removed")
        names = [x for x in tools if isinstance(x, str) and x.startswith("mcp__") and "__" in x[5:]]
        every = {}
        for x in names:
            every.setdefault(split(x)[0], []).append(x)
        unsure = {s_ for s_, t in every.items() if all(x.endswith("__*") for x in t)}
        found_ = offer(names)
        # Whether a server may cost money: from all its tools, not only the ones offered.
        free = {s_: t for s_, t in found_.items() if not paid(s_, every[s_])}
        costly = {s_: t for s_, t in found_.items() if paid(s_, every[s_])}
        # A server there but not working now (needs signing in): what was found on it before stays, with its switch.
        for s_ in unsure:
            if s_ in st["offer"]:
                free[s_] = st["offer"][s_]
            if s_ in st["paid"]:
                costly[s_] = st["paid"][s_]
        connected = set(names)
        missing = {}
        for s_ in {split(x)[0] for x in st["auto"]}:
            # An empty list (offline, signed out of every connector) says nothing about any one server.
            missing[s_] = 0 if s_ in every else st["missing"].get(s_, 0) + (1 if every else 0)
        gone = {x for x in st["auto"] if missing.get(split(x)[0], 0) >= GONE_AFTER
                # a tool its server, there and working, no longer has (or now says writes)
                or (split(x)[0] in every and split(x)[0] not in unsure and x not in connected)
                # a server that now may cost money, and the owner hasn't said Use (nor pressed On
                # themselves for a server that is only guessed to: nothing names it or its tools as paid)
                or (split(x)[0] in costly and split(x)[0] not in st["used"]
                    and not (split(x)[0] in st["hand"] and not named_paid(split(x)[0], every.get(split(x)[0], []))))
                # one that no longer passes the rules (they were tightened in an update)
                or not useful(x)}
        # A server still holding tools turned on from here keeps its row and switch, though this scan missed it.
        for x in st["auto"]:
            s_ = split(x)[0]
            if x not in gone and s_ not in found_:
                if s_ in st["offer"]:
                    free.setdefault(s_, st["offer"][s_])
                if s_ in st["paid"]:
                    costly.setdefault(s_, st["paid"][s_])
        added, removed = [], set(st["removed"])

        def change(cdata):
            added.clear()
            removed.clear()
            removed.update(st["removed"])
            if "briefTools" in cdata and not isinstance(cdata["briefTools"], list):
                return "briefTools isn't a list: fix the settings file first"
            now = _brief_tools(cdata)
            # Turned on here, still connected, and not in briefTools now: taken out another way
            # (by hand, or Set up with Claude): never put back.
            if "briefTools" in cdata:   # (no briefTools at all: a settings file started over, not a choice)
                removed.update(x for x in st["auto"] if (x in connected or x in gone) and x not in now)
            keep = [x for x in now if x not in gone]
            # The free ones, and the paid ones of a server the owner said Use to (back after an outage).
            usable = list(free.items()) + [(s_, t) for s_, t in costly.items() if s_ in st["used"]]
            for s_, t in usable:
                # Only from servers this scan listed and that work now: one kept from an earlier scan
                # (to keep its switch) may hold a tool the owner took out that isn't recorded yet.
                if s_ in off or s_ + "#paid" in off or s_ in unsure or s_ not in every:
                    continue
                for x in t:
                    if x in keep or x in removed or x in ever_removed:
                        continue
                    if not _fits(keep + [x]):
                        break
                    keep.append(x)
                    added.append(x)
            if keep != now:
                cdata["briefTools"] = keep
        msg = cfg.edit(change)
        if msg != "saved":
            added.clear()
            removed = set(st["removed"])
            gone = set()
        auto = [x for x in st["auto"] if x not in gone and x not in removed] + added
        st = {"checked": time.time(), "offer": free, "paid": costly, "auto": auto, "off": st["off"], "used": st["used"], "hand": st["hand"],
              "removed": sorted(removed), "missing": {s: n for s, n in missing.items() if n and s in {split(x)[0] for x in auto}}}
        data["tried-" + prov] = time.time()
        _save(data, prov, st)
        return added


def found(c=None, data=None):
    """For the app: {"using": [row], "ask": [row]}, a row being {"server", "name", "paid", "on",
    "tools": [{"name", "label"}]}. using: each server's free tools that were found (on when any of
    them is in briefTools now), and its paid ones once the owner said Use; ask: paid ones the owner
    hasn't answered about yet."""
    c = cfg.load() if c is None else c
    st = _state(read_found() if data is None else data, ai.provider(c))
    have = set(_brief_tools(c))

    def row(s, t, is_paid, on):
        return {"server": s, "name": server_label(s), "paid": is_paid, "on": on,
                "tools": [{"name": x, "label": tool_label(split(x)[1])} for x in t]}
    using, ask = [], []
    for s in sorted(set(st["offer"]) | set(st["paid"])):
        t = [x for x in st["offer"].get(s, []) if useful(x) and split(x)[0] == s]
        if t:
            using.append(row(s, t, False, any(x in have for x in t)))
        t = [x for x in st["paid"].get(s, []) if useful(x) and split(x)[0] == s]
        if t and any(x in have for x in t):
            using.append(row(s, t, True, True))
        elif t and s + "#paid" not in st["off"]:
            ask.append(row(s, t, True, False))
    return {"using": using, "ask": ask}


def switch(server, on, is_paid=False, c=None):
    """The owner's switch for one server's found tools, its free ones or (is_paid) the ones that may
    cost money: "saved" or "not saved: …". Off (or No thanks) is remembered for the whole server:
    a scan never turns any of its tools on again, new ones included."""
    c = cfg.load() if c is None else c
    prov = ai.provider(c)
    with locked():
        data = read_found()
        st = _state(data, prov)
        t = [x for x in st["paid" if is_paid else "offer"].get(server, []) if useful(x) and split(x)[0] == server]
        if not t:
            return "not saved: nothing was found from " + server_label(server)

        # Off: also what was turned on from that server before and isn't in today's list (it had more
        # tools then, or they were renamed).
        extra = {x for x in st["auto"] if split(x)[0] == server and x not in t}   # a server is wholly free or wholly paid

        def change(cdata):
            if "briefTools" in cdata and not isinstance(cdata["briefTools"], list):
                return "briefTools isn't a list: fix the settings file first"
            now = _brief_tools(cdata)
            if on:
                new = now + [x for x in t if x not in now]
                if not _fits(new):
                    return f"the brief takes at most {bp.BRIEF_TOOLS_MOST} lookup tools: turn some others off first"
            else:
                new = [x for x in now if x not in t and x not in extra]
            if new != now:
                cdata["briefTools"] = new
        msg = cfg.edit(change)
        if msg == "saved":
            key = server + ("#paid" if is_paid else "")
            if on:
                # On is on under both AIs (a scan reads both one's and the other's off and removed lists).
                for p_ in ("claude", "openai"):
                    if p_ != prov and isinstance(data.get(p_), dict):
                        other = _state(data, p_)
                        other["off"] = [k for k in other["off"] if k not in (server, server + "#paid")]
                        other["removed"] = [x for x in other["removed"] if split(x)[0] != server]
                        data[p_] = {**data[p_], "off": other["off"], "removed": other["removed"]}
                st["off"] = [k for k in st["off"] if k not in (server, server + "#paid")]
                st["removed"] = [x for x in st["removed"] if split(x)[0] != server]
                st["auto"] = st["auto"] + [x for x in t if x not in st["auto"]]
                if is_paid:
                    st["used"] = sorted(set(st["used"]) | {server})
                else:
                    st["hand"] = sorted(set(st["hand"]) | {server})
            else:
                st["off"] = sorted(set(st["off"]) | {key})
                st["auto"] = [x for x in st["auto"] if x not in t and x not in extra]
                if is_paid:
                    st["used"] = [x for x in st["used"] if x != server]
                else:
                    st["hand"] = [x for x in st["hand"] if x != server]
            _save(data, prov, st)
        return msg


def summary(added, c=None):
    """What a scan turned on and what waits for the owner, in a few plain lines ("" when nothing)."""
    c = cfg.load() if c is None else c
    f = found(c)
    # Everything on now, not only what this scan added: the setup check may have turned some on first.
    on = sorted({server_label(split(x)[0]) for x in added} | {r["name"] for r in f["using"] if r["on"]})
    out = []
    if on:
        out.append(f"The brief now also looks people up in {', '.join(on)} (read only, shown only to you). "
                   "Turn any off in Settings → Before a call.")
    if f["ask"]:
        out.append("Waiting for your OK as they may cost money: " + ", ".join(s["name"] for s in f["ask"]) + ".")
    return " ".join(out)


def text(c=None):
    f = found(c)
    lines = [f"  {'✓' if s['on'] else '○'} {s['name']} [{s['server']}]{' (may cost money)' if s['paid'] else ''}: "
             + ", ".join(t["label"] for t in s["tools"]) for s in f["using"]]
    lines += [f"  ? {s['name']} [{s['server']}] (may cost money, waiting for the owner's OK): "
              + ", ".join(t["label"] for t in s["tools"]) for s in f["ask"]]
    return "\n".join(lines) or "  (nothing found in the connected tools yet)"


def main(argv):
    if argv == ["scan"]:
        added = scan()
        if added is None:
            print("couldn't read the connected tools this time", file=sys.stderr)
            return 1
        print(json.dumps({"added": added, **found()}, ensure_ascii=False))
        return 0
    if argv == ["summary"]:
        # The unattended first setup: scan, then a few words for the owner (auto-summary.txt).
        added = scan()
        if added is None:
            return 1
        print(summary(added))
        return 0
    if argv == ["found"]:
        print(json.dumps(found(), ensure_ascii=False))
        return 0
    if argv == ["--text"]:
        print(text())
        return 0
    # set <server> on|off: its free tools; use|decline: the ones that may cost money.
    if len(argv) == 3 and argv[0] == "set" and SERVER_NAME.match(argv[1]) and argv[2] in ("on", "off", "use", "decline"):
        msg = switch(argv[1], argv[2] in ("on", "use"), is_paid=argv[2] in ("use", "decline"))
        print(msg)
        return 0 if msg == "saved" else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
