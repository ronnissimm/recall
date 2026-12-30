#!/usr/bin/env python3
"""The follow-up draft after a call: a recap with action items and next steps, opened where the
owner writes email (or WhatsApp, for a contact with only a phone number). Never sent: it only
opens a draft, and the owner presses Send.

  followup.py open <call dir> [where]   open the draft (where: see TARGETS; default from settings)
  followup.py links <call dir>          the draft and a link for each place, as JSON (review page)
  followup.py detect                    this Mac's default email app and what "auto" would use
  followup.py set <where>               save followUpOpenIn (the Settings page)

The analysis session writes followup.json (subject, body, a short chat version, and whom it is
for) from the call. The transcript is untrusted (a guest decides what is said), so the addresses
are not taken from the model: each one must be an invitee's address as the app read it from the
calendar event (meta.json's "invitees") or from the Contacts card in meta.json, and the WhatsApp
number only comes from that card. A call recorded by an app version that doesn't write "invitees"
falls back to call.json's attendees, which the filing session copied from the invite.
The owner reads every draft before sending it.
"""
import json
import os
import plistlib
import re
import subprocess
import sys
import unicodedata
from urllib.parse import quote, urlencode

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cfg  # noqa: E402
import people  # noqa: E402
import util  # noqa: E402

# Where the draft opens (settings: followUpOpenIn).
TARGETS = {
    "auto": "Automatic: your email app, or WhatsApp for a contact with only a phone number",
    "default": "This Mac's default email app",
    "mail": "Apple Mail",
    "outlook": "Microsoft Outlook (the app)",
    "gmail": "Gmail in the browser",
    "outlookWeb": "Outlook on the web",
    "copy": "Copy to the clipboard only",
    "off": "Off: no follow-up drafts",
}
APPS = {"mail": "com.apple.mail", "outlook": "com.microsoft.Outlook"}
GOOGLE = ("gmail.com", "googlemail.com")
MICROSOFT = ("outlook.com", "hotmail.com", "live.com", "msn.com")
EMAIL = people.EMAIL
# Above this a compose link may be cut off by the browser or the web app: the text goes on the
# clipboard and the link opens the draft with a line saying so.
WEB_LIMIT = 7000
MARKER = ".followup-opened"
LS_PLIST = os.path.expanduser("~/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist")


def open_in(c):
    v = c.get("followUpOpenIn", "auto")
    if not isinstance(v, str) or v not in TARGETS:   # a list or object here must not stop the filing
        if v is not None:
            print("warning: followUpOpenIn is not one of " + ", ".join(TARGETS) + "; using auto", file=sys.stderr)
        return "auto"
    return v


def enabled(c):
    return open_in(c) != "off"


def call_types(c, types):
    """The call types that get a draft: followUpCallTypes, or every type (never personal)."""
    want = c.get("followUpCallTypes")
    if isinstance(want, list):
        if any(not isinstance(x, str) for x in want):
            print("warning: followUpCallTypes: ignoring the items that are not text", file=sys.stderr)
        want = [x for x in want if isinstance(x, str)]
        return [t for t in types if t in want and t != "personal"]
    return [t for t in types if t != "personal"]


def account(c):
    a = c.get("followUpAccount")
    return a.strip() if isinstance(a, str) and EMAIL.fullmatch(a.strip()) else ""


def _clean(s, limit, lines=True):
    s = str(s or "")
    s = s.replace("\r\n", "\n").replace("\r", "\n")
    s = "".join(ch for ch in s if ch in "\n\t" or (ord(ch) >= 32 and ord(ch) != 127) and ch not in "  ‮‭")
    if not lines:
        s = " ".join(s.split())
    return s.strip()[:limit]


# A letter's own direction, from Unicode: right to left (Hebrew, Arabic, Syriac, Thaana, N'Ko…)
# or left to right (Latin, Cyrillic, Greek, CJK, Indic…). Digits and marks say nothing.
def _rtl_letter(ch):
    return unicodedata.bidirectional(ch) in ("R", "AL") and ch.isalpha()


def _ltr_letter(ch):
    return unicodedata.bidirectional(ch) == "L" and ch.isalpha()


RLE, PDF, RLM = "\u202b", "\u202c", "\u200f"
BIDI_CONTROLS = re.compile("[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]")
LINKISH = re.compile(r"(?:https?://|www\.)\S+|\S+@\S+", re.I)


def _words(line):
    """(right-to-left words, left-to-right words) in a line, links and addresses left out. A word with
    any right-to-left letter counts as one ("ה-API" is Hebrew with an English term in it)."""
    r = l = 0
    for w in LINKISH.sub(" ", line).split():
        if any(map(_rtl_letter, w)):
            r += 1
        elif any(map(_ltr_letter, w)):
            l += 1
    return r, l


def line_rtl(line):
    """A line is right to left when at least half its words are."""
    r, l = _words(line)
    return r > 0 and r >= l


def right_to_left(text):
    """Whether a draft is written in a right-to-left language (Hebrew, Arabic, Persian…): most of its
    words are (a word with any right-to-left letter counts as one, so "ה-API" is Hebrew). A Hebrew
    draft with English terms or an English sign-off stays Hebrew; an English one with a Hebrew name
    stays English."""
    rtl = ltr = 0
    for ln in text.split("\n"):
        r, l = _words(ln)
        rtl += r
        ltr += l
    return rtl > ltr


def rtl_lines(text):
    """Each line of a right-to-left draft marked as right-to-left. The drafts open as plain text
    (a link can't carry formatting), and Gmail and Outlook on the web lay plain text out left to
    right: a full stop jumps to the wrong end and an English word ("API") swaps the Hebrew on its
    two sides. A right-to-left embedding around each line (RLE … PDF) keeps its order right, and a
    right-to-left mark at its start makes an app that takes a line's direction from its first
    letter (Apple Mail, WhatsApp) align it to the right even when it starts with an English word.
    It can't right-align a line in Gmail or Outlook on the web: only formatting could.
    Lines that are mostly left to right ("Best,", a link alone) are left as they are, and a line
    ending in a link or address gets a space before the closing mark, so the link stays clickable."""
    out = []
    for ln in text.split("\n"):
        ln = BIDI_CONTROLS.sub("", ln)   # the model's own, which may not be closed
        if line_rtl(ln):
            end = " " if LINKISH.search(ln.split()[-1]) else ""
            ln = f"{RLE}{RLM}{ln}{end}{PDF}"
        out.append(ln)
    return "\n".join(out)


def known(d):
    """The addresses and phone numbers the recorder itself has for this call: the calendar
    event's invitees and the Contacts card, both written by the app (meta.json). Nothing said or
    shown in the call. call.json's attendees count only for a call whose meta.json has no
    "invitees" key at all (an older app version): people.py's rule."""
    return people.addresses(d)


def filed_type(d):
    """The type the call was filed as (result.json) or asked about as (ask.json), or None."""
    for name in ("result.json", "ask.json"):
        t = util.read_json(os.path.join(d, name), {}).get("call_type")
        if isinstance(t, str) and t.strip():
            return t.strip()
    return None


def type_gets_one(d, c):
    """Whether the call's filed type gets a draft (followUpCallTypes, never personal). The analysis
    session writes the draft without seeing the filed type (it can't read the filing session's
    files), so a draft for a type that gets none, `personal` above all, is not offered."""
    t = filed_type(d)
    if t is None:
        return True
    import build_prompt
    return t.casefold() in {x.casefold() for x in call_types(c, build_prompt.call_types(c))}


def load(d, c=None):
    """The draft as the owner will see it, or None. Addresses the recorder doesn't know for this
    call are dropped (and named in `dropped`); the owner's own account address is never a recipient."""
    c = cfg.load() if c is None else c
    raw = util.read_json(os.path.join(d, "followup.json"), {})
    body = _clean(raw.get("body"), 6000)
    if not body or not type_gets_one(d, c):
        return None
    emails, phones = known(d)
    mine = account(c).lower()
    out = {"to": [], "cc": [], "dropped": []}
    seen = set()
    for key in ("to", "cc"):
        got = raw.get(key)
        for e in (got if isinstance(got, list) else [got] if isinstance(got, str) else [])[:20]:
            k = str(e).strip().lower()
            if not k or k in seen or k == mine:
                continue
            seen.add(k)
            if k in emails:
                if len(out["to"]) + len(out["cc"]) < 10:
                    out[key].append(emails[k])
            else:
                out["dropped"].append(_clean(e, 80, lines=False))
    out["subject"] = _clean(raw.get("subject"), 200, lines=False) or "Follow-up"
    message = _clean(raw.get("message"), 1500) or body[:1500]
    if right_to_left(message):
        message = rtl_lines(message)
    if right_to_left(body):
        body = rtl_lines(body)
    out["body"] = body
    out["message"] = message
    # A chat draft goes only to the number on the Contacts card, and only when there is one person.
    out["phone"] = phones[0] if len(phones) == 1 else ""
    return out


def default_mail_app():
    """The bundle id of the app that opens mailto: links on this Mac ("" when never changed: Mail)."""
    try:
        with open(LS_PLIST, "rb") as f:
            p = plistlib.load(f)
    except Exception:
        return ""
    for h in p.get("LSHandlers") or []:
        if isinstance(h, dict) and str(h.get("LSHandlerURLScheme", "")).lower() == "mailto":
            return str(h.get("LSHandlerRoleAll") or "")
    return ""


def resolve(c, draft, where=None):
    """Where this draft opens. A contact reached only by phone gets a WhatsApp draft, unless the
    owner chose copy or off; "auto" picks the owner's email app."""
    where = where if where in TARGETS else open_in(c)
    if where in ("off", "copy"):
        return where
    if not draft["to"] and not draft["cc"] and draft["phone"]:
        return "whatsapp"
    if where != "auto":
        return where
    app = default_mail_app().lower()
    if app and app != "com.apple.mail":
        return "default"   # the owner chose an email app (Outlook, Spark, a browser for Gmail…)
    dom = account(c).lower().rpartition("@")[2]
    if dom in GOOGLE:
        return "gmail"
    if dom in MICROSOFT:
        return "outlookWeb"
    return "default"


def _q(s):
    return quote(s, safe="")


def mailto(draft, body=None):
    q = {}
    if draft["cc"]:
        q["cc"] = ",".join(draft["cc"])
    q["subject"] = draft["subject"]
    q["body"] = (draft["body"] if body is None else body).replace("\n", "\r\n")
    return "mailto:" + ",".join(_q(e) for e in draft["to"]) + "?" + urlencode(q, quote_via=quote)


def gmail(draft, acct="", body=None):
    q = {"authuser": acct} if acct else {}
    q.update({"view": "cm", "fs": "1", "to": ",".join(draft["to"])})
    if draft["cc"]:
        q["cc"] = ",".join(draft["cc"])
    q["su"] = draft["subject"]
    q["body"] = draft["body"] if body is None else body
    return "https://mail.google.com/mail/?" + urlencode(q, quote_via=quote)


def outlook_web(draft, acct="", body=None):
    host = "outlook.live.com" if acct.lower().rpartition("@")[2] in MICROSOFT else "outlook.office.com"
    q = {"to": ";".join(draft["to"])}
    if draft["cc"]:
        q["cc"] = ";".join(draft["cc"])
    q["subject"] = draft["subject"]
    q["body"] = draft["body"] if body is None else body
    return f"https://{host}/mail/deeplink/compose?" + urlencode(q, quote_via=quote)


def whatsapp(draft, app=None):
    app = os.path.isdir("/Applications/WhatsApp.app") if app is None else app
    if app:
        return "whatsapp://send?" + urlencode({"phone": draft["phone"], "text": draft["message"]}, quote_via=quote)
    return f"https://wa.me/{draft['phone']}?" + urlencode({"text": draft["message"]}, quote_via=quote)


def as_text(draft):
    head = []
    if draft["to"]:
        head.append("To: " + ", ".join(draft["to"]))
    if draft["cc"]:
        head.append("Cc: " + ", ".join(draft["cc"]))
    head.append("Subject: " + draft["subject"])
    return "\n".join(head) + "\n\n" + draft["body"] + "\n"


PASTE = "(The full draft is on your clipboard: paste it here.)"


def link(where, draft, acct=""):
    """(url, clipboard text or None). Web drafts too long for a link put the text on the clipboard."""
    if where == "gmail":
        u = gmail(draft, acct)
        return (u, None) if len(u) <= WEB_LIMIT else (gmail(draft, acct, PASTE), draft["body"])
    if where == "outlookWeb":
        u = outlook_web(draft, acct)
        return (u, None) if len(u) <= WEB_LIMIT else (outlook_web(draft, acct, PASTE), draft["body"])
    if where == "whatsapp":
        return whatsapp(draft), None
    if where in ("default", "mail", "outlook"):
        return mailto(draft), None
    return None, as_text(draft)


def links(d, c=None):
    """For the review page: the draft and a link to open it in each place (shown, never followed by itself)."""
    c = cfg.load() if c is None else c
    draft = load(d, c)
    if not draft or not enabled(c):
        return None
    acct = account(c)
    out = {k: draft[k] for k in ("to", "cc", "subject", "body", "message", "dropped")}
    out["text"] = as_text(draft)
    out["links"] = {"Email app": mailto(draft), "Gmail": link("gmail", draft, acct)[0], "Outlook on the web": link("outlookWeb", draft, acct)[0]}
    if draft["phone"]:
        out["links"]["WhatsApp"] = whatsapp(draft, app=False)
    return out


def _copy(text):
    subprocess.run(["/usr/bin/pbcopy"], input=text.encode(), check=True, timeout=10)


def _open(url, bundle=None):
    cmd = ["/usr/bin/open"] + (["-b", bundle] if bundle else []) + [url]
    return subprocess.run(cmd, capture_output=True, timeout=30).returncode == 0


def open_draft(d, where=None, c=None):
    """Open the draft. Returns a line saying what happened; raises SystemExit when there is none."""
    c = cfg.load() if c is None else c
    draft = load(d, c)
    if not draft:
        sys.exit("no follow-up draft for this call")
    if not enabled(c) and where in (None, "auto"):
        sys.exit("follow-up drafts are turned off (followUpOpenIn: off)")
    target = resolve(c, draft, where)
    done = open_at(d, draft, target, c)
    util.atomic_write_bytes(os.path.join(d, MARKER), target.encode())
    return done


def open_at(d, draft, target, c, what="follow-up"):
    """Opens a checked draft (load, late_guest.draft) at `target`; returns a line saying what happened."""
    acct = account(c)
    gmail_why = ""
    if target == "gmail" and c.get("followUpGmailDraft") is not False:
        # A real draft through the Gmail connector: formatted, right to left where it should be,
        # and saved in Drafts. On any trouble, the compose link below, as before.
        import gmail_draft
        try:
            view, why = gmail_draft.create(d, draft, c)
        except Exception as e:   # a folder that can't be locked or written: the link below
            view, why = "", type(e).__name__
        if view and acct:
            view = gmail_draft.for_account(view, acct)
        if view and _open(view):
            done = f"opened the {what} draft in Gmail (saved in your Drafts" + (f" of {acct})" if acct else ")")
            if draft["dropped"]:
                done += f"; left out {len(draft['dropped'])} address(es) that weren't on the invite"
            return done
        gmail_why = why or "could not open it"
        print(f"Gmail draft not made ({gmail_why}); opening a compose link instead", file=sys.stderr)
    url, clip = link(target, draft, acct)
    if clip is not None:
        _copy(clip)
    done = ""
    if url is None:
        done = f"copied the {what} to the clipboard"
    elif target in APPS and _open(url, APPS[target]):
        done = f"opened the {what} draft in {TARGETS[target]}"
    elif _open(url):
        done = f"opened the {what} draft" + (" in WhatsApp" if target == "whatsapp" else f" ({TARGETS.get(target, target)})")
    else:
        _copy(as_text(draft))
        done = f"couldn't open an email app; copied the {what} to the clipboard"
    if clip is not None and url is not None:
        done += " (the text is on the clipboard too: paste it in)"
    if draft["dropped"]:
        done += f"; left out {len(draft['dropped'])} address(es) that weren't on the invite"
    if gmail_why:
        done += f" (not as a Gmail draft: {gmail_why})"
    return done


def detect():
    app = default_mail_app()
    return {"defaultMailApp": app or "com.apple.mail (never changed)", "whatsappApp": os.path.isdir("/Applications/WhatsApp.app")}


def set_open_in(where):
    if where not in TARGETS:
        sys.exit(f"not saved: {where!r} is not one of {', '.join(TARGETS)}")
    msg = cfg.edit(lambda data: data.update(followUpOpenIn=where))
    if msg != "saved":
        sys.exit(msg)
    return msg


if __name__ == "__main__":
    a = sys.argv[1:]
    if len(a) in (2, 3) and a[0] == "open":
        if len(a) == 3 and a[2] not in TARGETS:
            sys.exit(f"unknown place {a[2]!r}")
        print(open_draft(os.path.abspath(a[1]), a[2] if len(a) == 3 else None))
    elif len(a) == 2 and a[0] == "links":
        print(json.dumps(links(os.path.abspath(a[1])), ensure_ascii=False))
    elif a == ["detect"]:
        print(json.dumps(detect()))
    elif len(a) == 2 and a[0] == "set":
        print(set_open_in(a[1]))
    else:
        sys.exit(__doc__)
