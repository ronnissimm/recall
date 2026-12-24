"""Small helpers shared by the pipeline scripts."""
import json
import os
import re
import sys
import time


def trace(what, msg):
    """One step of a helper on stderr, for its log (brief.log, pipeline.log): local time with its
    offset, the helper, the step. Steps only: counts, names of sources, how a run ended. Never what a
    call or a lookup said."""
    t = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    print(f"{t[:-2]}:{t[-2:]} {what}[{os.getpid()}] {msg}", file=sys.stderr, flush=True)


def atomic_write_bytes(path, data, mode=0o600):
    """Write `data` to `path` so a reader sees either the old file or the whole new one.
    The file is created with `mode` (private by default). The temp file has a random name and is
    made new (never one already there, nor through a link planted at its name)."""
    import secrets
    tmp = f"{path}.tmp{os.getpid()}.{secrets.token_hex(8)}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def atomic_write_json(path, obj, mode=0o600, **dump_kw):
    """json.dump `obj` to `path` atomically (see atomic_write_bytes)."""
    atomic_write_bytes(path, json.dumps(obj, **dump_kw).encode(), mode)


# transcript.md as transcribe.py wrote it, with the voice labels ("Other side", "Speaker 2"), kept
# when deliver.py name-transcript writes the worked-out names into transcript.md. Whatever reads the
# transcript as the sessions' input (a rejoin's merge_parts.py, filing again from the start) reads
# this one: a name in it would read as a voice-print match no later filing could take back.
LABELS_MD = ".transcript-labels.md"


def labelled_transcript(d):
    """The path of the call's transcript with its voice labels: LABELS_MD while the names are in
    transcript.md, else transcript.md."""
    p = os.path.join(d, LABELS_MD)
    return p if os.path.isfile(p) and not os.path.islink(p) else os.path.join(d, "transcript.md")


# The owner's own names for a call's voices (label → name), set from Recent calls (Fix speaker
# names). They go over speakers.json wherever names are shown (deliver.speaker_names, review.py,
# transcript.md), and survive a filing again, which writes speakers.json anew. A name equal to its
# label means "no name": the label stays even where a session named the voice.
SPEAKER_FIXES = ".speaker-names.json"
# The owner's answer to the personal-remarks question (Filing.swift): "omit" or "keep", and the
# remarks the filing session found (its ask.json "personal", model output: data only).
PERSONAL_DECISION = ".personal-decision"
DELETED_DATA = ".deleted-data.json"   # what the owner deleted of a filed call (meeting_removal.py)
PERSONAL_REMARKS = ".personal-remarks.json"


def speaker_fixes(d):
    """The owner's fixes as {label: name}, each one line of plain text (at most 80 characters)."""
    p = os.path.join(d, SPEAKER_FIXES)
    if os.path.islink(p):
        return {}
    v = read_json(p, {}, dict)
    out = {}
    for k, name in v.items():
        if isinstance(k, str) and isinstance(name, str) and k.strip():
            name = re.sub(r"[\x00-\x1f\x7f*`\[\]<>|]", " ", name)
            name = re.sub(r"\s+", " ", name).strip()[:80]
            if name:
                out[k] = name
    return out


def with_fixes(names, d):
    """`names` (label → name, as a session wrote them) with the owner's fixes over them."""
    out = dict(names)
    for k, v in speaker_fixes(d).items():
        if v == k:
            out.pop(k, None)
        else:
            out[k] = v
    return out


def restore_labels(d):
    """Puts the labelled transcript back as transcript.md (the names go with speakers.json)."""
    p = os.path.join(d, LABELS_MD)
    if os.path.islink(p):
        os.remove(p)
    elif os.path.isfile(p):
        os.replace(p, os.path.join(d, "transcript.md"))


# macOS's own list of trusted certificates. python.org's Python looks for its own file, which is
# there only once its "Install Certificates" was run; without it every https request fails.
SYSTEM_CERTS = "/etc/ssl/cert.pem"


def https_handler():
    """An urllib handler for https that trusts what macOS trusts: Python's default certificates,
    and macOS's own list when Python has none of its own (python.org's Python, out of the box)."""
    import ssl
    import urllib.request
    ctx = ssl.create_default_context()
    paths = ssl.get_default_verify_paths()
    try:
        has_own = bool((paths.cafile and os.path.isfile(paths.cafile))
                       or (paths.capath and os.path.isdir(paths.capath) and any(os.scandir(paths.capath))))
    except OSError:
        has_own = False
    chosen = os.environ.get("SSL_CERT_FILE") or os.environ.get("SSL_CERT_DIR")
    if not has_own and not chosen and os.path.isfile(SYSTEM_CERTS):
        ctx.load_verify_locations(SYSTEM_CERTS)
    return urllib.request.HTTPSHandler(context=ctx)


def read_json(path, default, kind=None):
    """The JSON in `path`, or `default` when it is missing, doesn't parse or isn't of `kind` (a type
    or tuple of types; the type of `default` when not given)."""
    try:
        with open(path) as f:
            v = json.load(f)
    except Exception:
        return default
    return v if isinstance(v, kind or type(default)) else default


# What a call window's title is made of that says nothing about the call (the app, "meeting").
# The same lists and rules as CallTitle in the app (Routing.swift).
_GENERIC = {
    "meet", "google meet", "zoom", "zoom workplace", "zoom webinar", "microsoft teams", "teams",
    "meeting", "meetings", "call", "video call", "audio call", "webex", "cisco webex", "whereby", "jitsi", "jitsi meet",
    "facetime", "whatsapp", "slack", "huddle", "slack huddle", "discord", "skype", "riverside", "streamyard",
    "around", "tuple", "pop", "chime", "amazon chime", "gather", "livestorm", "meeting id", "personal meeting room",
    "manual recording",
    # The call app's own windows (Zoom's "Login", its home screen): not the call's name.
    "login", "log in", "sign in", "home", "zoom cloud meetings",
}
_BROWSERS = {
    "google chrome", "chrome", "chromium", "safari", "arc", "brave", "brave browser", "firefox", "microsoft edge",
    "edge", "opera", "vivaldi", "orion", "dia",
}
_TAB_STATES = {
    "audio playing", "camera recording", "microphone recording", "camera and microphone recording",
    "camera or microphone recording", "recording", "sharing your screen", "sharing screen", "screen sharing",
    "muted", "high memory usage",
}
_MEET_CODE = r"(?<![A-Za-z-])[a-z]{3}-[a-z]{4}-[a-z]{3}(?![A-Za-z-])"
_IDS = [
    r"\b[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\b",                      # uuids
    r"(?i)\b(meeting|webinar|room|conference|participant)\s*(id(?![A-Za-z])\s*[:#]?\s*(\d[\d \-]*\d|\d)?|(code|number|no\.?)\s*[:#]?\s*\d([\d \-]*\d)?)",
    r"(?<![\d:./-])\+?\d(?:[ .\-]?\d){8,}(?![\d:]|\s?[aApP][mM]\b)",                                  # Zoom ids, phone numbers (not dates)
    r"\b(?=(?:[A-Za-z]*\d){2})(?=[A-Za-z0-9]*[A-Za-z])[A-Za-z0-9]{12,}\b",             # random tokens
]


def _strip_title(t, n=200):
    import re
    t = re.sub(r"\s+", " ", t).strip(" -–—·|:,")
    return t[:n]


def call_name(title, app="", people=(), is_event=False):
    """What a call's title says once addresses, meeting codes, room numbers and the app's name are
    taken out ("Meet - Weekly sync" -> "Weekly sync", "Google Meet (abc-defg-hij)" -> ""), else
    "Call with <people>", else "<app> call" ("Google Meet call"), else ""."""
    import re
    title = str(title or "")
    a = str(app or "").replace(" (web)", "").strip()
    base = a.lower()
    meet = "meet" in base or re.search(r"(?i)\bmeet\b", title) is not None
    t = re.sub(r"(?i)(https?://|www\.)\S+", " ", title[:1000])
    for p in ([_MEET_CODE] if meet else []) + ([] if is_event else _IDS):  # an event keeps what its owner typed
        t = re.sub(p, " ", t)
    t = re.sub(r"[(\[]\s*[)\]]", " ", t)
    own = {str(app or "").lower(), base, base + " meeting", base + " call"}
    skip = own if is_event else (_GENERIC | _TAB_STATES | own)

    def says(n):
        if n in skip:
            return False
        return not any(n.endswith(e) and n[: -len(e)] in skip for e in (" meeting", " call"))

    parts = []
    for seg in re.split(r"[|·]| - | – | — ", t):
        p = seg.strip(" -–—·|:,#")
        n = re.sub(r"\s+", " ", p.strip(" -–—·|:,()[]#").lower())
        if not is_event and n in _BROWSERS:
            break  # "… - Google Chrome - Work": the rest is the profile
        if n and says(n) and any(ch.isalpha() or (is_event and ch.isdigit()) for ch in p):
            parts.append(p)
    out = _strip_title(" - ".join(parts))
    if out:
        return out
    seen, names = set(), []
    for x in people or ():
        x = str(x or "").strip()
        if x and len(x) <= 80 and "@" not in x and (any(c.isalpha() for c in x) or sum(c.isdigit() for c in x) >= 7) \
                and x.lower() not in seen:
            seen.add(x.lower())
            names.append(x)
    if names:
        if len(names) == 1:
            return f"Call with {names[0]}"
        if len(names) <= 3:
            return "Call with " + ", ".join(names[:-1]) + " and " + names[-1]
        return f"Call with {names[0]}, {names[1]} and {len(names) - 2} others"
    if not a or base == "manual recording":
        return ""
    return a if base.split()[-1] in ("meeting", "huddle", "call") else a + " call"


def meta_title(meta, default="Call"):
    """A call's name from meta.json, for a call the analysis hasn't named."""
    meta = meta if isinstance(meta, dict) else {}
    title = meta.get("title") if isinstance(meta.get("title"), str) else ""
    if "windowTitle" in meta and title.strip():
        return title[:200]  # written by this version (it keeps the window's title apart): already tidied
    import people as who   # who was on the call: the app's own word (people.py)
    people = []
    c = who.card(meta)
    if isinstance(meta.get("contact"), dict):
        phones = c.get("phones") if isinstance(c.get("phones"), list) else []
        name = c.get("name") if isinstance(c.get("name"), str) else ""
        people.append(name or (phones[0] if phones and isinstance(phones[0], str) else ""))
    for p in who.rows(meta.get("invitees")):
        if isinstance(p.get("name"), str):
            people.append(p["name"])
    app = meta.get("app") if isinstance(meta.get("app"), str) else ""
    return call_name(title, app, people) or default


def deleted_data(d):
    """What the owner deleted of this call: "transcript", "summary", both, or nothing."""
    v = read_json(os.path.join(d, DELETED_DATA), [])
    return {x for x in v if x in ("transcript", "summary")} if isinstance(v, list) else set()


def personal_decision(d):
    """The owner's answer to the personal-remarks question: "omit" (leave them out), "keep" (share as
    is), "private" (keep the call from where others read it) or ""."""
    try:
        with open(os.path.join(d, PERSONAL_DECISION), encoding="utf-8") as f:
            v = f.read(20).strip()
    except OSError:
        return ""
    return v if v in ("omit", "keep", "private") else ""


def left_out_remarks(d, c=None):
    """The remarks left out: the ones the owner asked to leave out (the answer "omit"), or, with
    personalCheck "omit" (settings `c`), the ones the filing session found and left out itself
    (personal.json)."""
    if personal_decision(d) == "omit":
        v = read_json(os.path.join(d, PERSONAL_REMARKS), [], list)
    elif isinstance(c, dict) and c.get("personalCheck") == "omit":
        v = read_json(os.path.join(d, "personal.json"), [], list)
    else:
        return []
    return [x for x in v if isinstance(x, dict) and isinstance(x.get("quote"), str)][:8]


def keep_omitted(c, d):
    """With personalCheck "omit", the remarks the filing session found (personal.json) are kept as
    the owner's answer, so a later delivery leaves them out whatever the setting is by then."""
    if not isinstance(c, dict) or c.get("personalCheck") != "omit" or personal_decision(d):
        return
    v = [x for x in read_json(os.path.join(d, "personal.json"), [], list) if isinstance(x, dict) and isinstance(x.get("quote"), str)][:8]
    if v:
        atomic_write_json(os.path.join(d, PERSONAL_REMARKS), v, mode=0o600)
        atomic_write_bytes(os.path.join(d, PERSONAL_DECISION), b"omit", 0o600)


def left_out_times(d, c=None):
    """The transcript times ("12:03") of the remarks left out."""
    out = set()
    for x in left_out_remarks(d, c):
        t = x.get("t")
        if isinstance(t, str) and re.fullmatch(r"\d{1,3}:\d{2}(:\d{2})?", t.strip()):
            out.add(t.strip())
    return out


def plain_http_ok(url):
    """Whether an http:// address (no TLS) is one a call's text may go to: this Mac, or a machine on
    the owner's own network (a private or link-local address, a .local name or a bare host name).
    Anything further away needs https: the transcript would cross the internet readable. An https
    address is always fine here."""
    import ipaddress
    import urllib.parse
    try:
        u = urllib.parse.urlsplit(url.strip())
        host = (u.hostname or "").lower()
    except (ValueError, AttributeError):
        return False
    if u.scheme == "https":
        return bool(host)
    if u.scheme != "http" or not host:
        return False
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        # A name: this Mac, one on the local network (Bonjour), or a bare name the local network resolves.
        return host == "localhost" or host.endswith(".local") or "." not in host
    ip = getattr(ip, "ipv4_mapped", None) or ip
    # (100.64.0.0/10: carrier-grade and VPN-mesh addresses, never routed on the internet)
    return ip.is_loopback or ip.is_private or ip.is_link_local or ip in ipaddress.ip_network("100.64.0.0/10")
