#!/usr/bin/env python3
"""Watch a call with its transcript: writes review.html in the call folder.

Usage: review.py <call dir>

The page plays the screen video (muted) with the microphone and call-audio tracks kept in step,
and shows the transcript beside it: click a line to jump there, the line being spoken is
highlighted. Speakers get a colour each, a talk-time share and a show/hide chip; search highlights
matches and steps through them; playback runs at 1-2x and can skip silences over 2 s; coaching
moments (moments.json) are timeline marks, a list grouped by kind and a chapter strip; each line
copies as a quote; ? lists the keyboard shortcuts. Everything stays in the call folder on this Mac,
and the page loads nothing from the network.
Speaker names the filing session worked out (speakers.json) replace "Speaker 1" and the like.
"""
import base64
from collections import Counter, defaultdict
import hashlib
import html
import json
import re
import os
import stat
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import notion_ids  # noqa: E402


def _ai_name():
    try:
        import ai
        import cfg
        return ai.name(cfg.load())
    except Exception:
        return "Claude"


def notion_status(d, result):
    """(Notion link, why there is none). The page is a snapshot made when it is opened: a call that
    isn't filed yet has no page to link to, so say why instead of leaving the corner empty."""
    def has(n):
        return os.path.exists(os.path.join(d, n))
    result = result if isinstance(result, dict) else {}
    link = notion_ids.link(result.get("notion_url") or result.get("url") or "")
    if link:
        return link, ""
    if result.get("local"):
        return "", "Kept on this Mac, not in Notion"
    if result.get("filed"):
        return "", "Filed, but no Notion link was saved"
    if has(".asking"):
        return "", "Not in Notion yet: choose File to team or Keep private in the Call Recorder menu"
    # Another Mac claimed the call and is still writing its page (process.sh keeps what it said
    # until the next attempt starts).
    for n in ("waiting.json", ".other-mac.json"):
        try:
            waiting = json.load(open(os.path.join(d, n)))
            w = notion_ids.link(waiting.get("notion_url") or "") if isinstance(waiting, dict) else ""
            if w:
                who = str(waiting.get("waiting_for") or "the other Mac")[:60]
                return w, f"{who} is still writing this call's page; this Mac adds its part once it's done"
        except Exception:
            pass
    if result:
        return "", "Not filed to Notion"
    if has(".needs-setup"):
        return "", "Not in Notion: no Notion database is set up yet (Call Recorder menu → Set up with " + _ai_name() + ")"
    if any(has(f".failed-{n}") for n in range(1, 10)):
        return "", "Not in Notion: filing failed. Recent calls → Try filing again"
    if has(".skipped"):
        return "", "Not filed (skipped)"
    return "", "Not in Notion yet: still being filed. Open this page again from Recent calls once it is"


def participant_names(d, turns, generated):
    """Apply local corrections using the same fingerprints as ParticipantNames.swift."""
    fallback = [generated.get(t["speaker"], t["speaker"]) for t in turns]
    try:
        fd = os.open(os.path.join(d, "participant-names.json"), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as f:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return fallback
            edits = json.load(f)
        if not isinstance(edits, dict) or edits.get("version") != 1:
            return fallback
        defaults, individual = edits["speakers"], edits["individual"]
        for mapping in (defaults, individual):
            if not isinstance(mapping, dict) or any(not isinstance(v, str) for v in mapping.values()):
                return fallback
            for value in mapping.values():
                value.encode("utf-8")
    except (OSError, ValueError, KeyError, RecursionError):
        return fallback

    def digest(data):
        return base64.b64encode(hashlib.sha256(data).digest()).decode("ascii")

    groups = defaultdict(list)
    keys = []
    for turn in turns:
        speaker = turn["speaker"].encode("utf-8")
        header = struct.pack(">ddQ", turn["start"], turn["end"], len(speaker))
        key = digest(header + speaker + turn["text"].encode("utf-8"))
        keys.append(key)
        groups[turn["speaker"]].append(key)
    counts = Counter(keys)
    labels = {label: defaults.get(digest("".join(sorted(group)).encode("ascii")), "").strip()
              for label, group in groups.items()}
    return [(individual.get(key, "").strip() if counts[key] == 1 else "") or labels[t["speaker"]] or original
            for t, key, original in zip(turns, keys, fallback)]


def main():
    if len(sys.argv) != 2 or sys.argv[1] in ("-h", "--help") or not os.path.isdir(sys.argv[1]):
        print("usage: review.py <call dir>   (writes review.html in that call folder)", file=sys.stderr)
        sys.exit(2)
    d = os.path.abspath(sys.argv[1])
    meta = json.load(open(os.path.join(d, "meta.json")))
    try:
        tr = json.load(open(os.path.join(d, "transcript.json")))
    except Exception:
        tr = {"turns": []}
    try:
        names = json.load(open(os.path.join(d, "speakers.json")))
        names = {k: v for k, v in names.items() if isinstance(k, str) and isinstance(v, str) and v.strip()}
    except Exception:
        names = {}
    try:
        result = json.load(open(os.path.join(d, "result.json")))
    except Exception:
        result = {}
    if not isinstance(result, dict):   # the session wrote a list or a string: same as no result
        result = {}
    off = {k: float(v) for k, v in (meta.get("trackOffsets") or {}).items() if isinstance(v, (int, float))}
    media = {}
    for key, f in (("video", "screen.mp4"), ("mic", "mic.m4a"), ("system", "system.m4a")):
        p = os.path.join(d, f)
        if os.path.exists(p) and os.path.getsize(p) > 1024:
            media[key] = {"src": f, "offset": off.get(key, 0.0)}
    turns = tr.get("turns", [])
    lines = [{"t": round(t["start"], 2), "e": round(t["end"], 2), "who": who, "text": t["text"]}
             for t, who in zip(turns, participant_names(d, turns, names))]
    # Coaching moments the filing session anchored to the call (moments.json): shown as marks on the
    # timeline, notes beside the transcript, and a list that jumps to each one.
    moments = []
    try:
        for m in json.load(open(os.path.join(d, "moments.json"))):
            if isinstance(m, dict) and isinstance(m.get("t"), (int, float)) and isinstance(m.get("title"), str):
                moments.append({"t": max(0.0, float(m["t"])), "kind": m.get("kind") if m.get("kind") in ("good", "improve", "note") else "note",
                                "title": m["title"][:200], "detail": str(m.get("detail") or "")[:1200]})
    except Exception:
        pass
    moments.sort(key=lambda m: m["t"])
    # The summary's core subjects, action items and follow-ups (notes.json), each with its moment.
    notes = {"participants": [], "subjects": [], "actions": [], "followups": []}
    try:
        raw = json.load(open(os.path.join(d, "notes.json")))
        t_of = lambda v: max(0.0, float(v)) if isinstance(v, (int, float)) and not isinstance(v, bool) else None
        for key, fields in (("participants", ("name", "role", "email", "phone", "notes")), ("subjects", ("title", "detail")), ("actions", ("text", "owner", "due")), ("followups", ("text",))):
            for x in (raw.get(key) or [])[:40] if isinstance(raw, dict) else []:
                if isinstance(x, dict) and isinstance(x.get(fields[0]), str) and x[fields[0]].strip():
                    item = {f: str(x.get(f) or "")[:600] for f in fields}
                    item["t"] = t_of(x.get("t"))
                    notes[key].append(item)
    except Exception:
        pass
    link, status = notion_status(d, result)
    # The follow-up draft (followup.py): shown with links that open it in an email app; nothing is sent.
    try:
        import followup
        fu = followup.links(d)
    except Exception:
        fu = None
    data = {"media": media, "lines": lines, "moments": moments, "notes": notes, "followup": fu, "notion": link, "notionStatus": status,
            "duration": meta.get("durationSeconds") or 0}
    import util
    title = result.get("title") or util.meta_title(meta)
    # One pass, so text that contains "{{DATA}}" (a call title, a name) is never substituted again;
    # inside <script> the JSON carries no < > & at all, so nothing in it can end or bend the script.
    js = (json.dumps(data, ensure_ascii=False).replace("<", "\\u003c").replace(">", "\\u003e")
          .replace("&", "\\u0026").replace("\u2028", "\\u2028").replace("\u2029", "\\u2029"))
    # What the AI runs for this call used (usage.py): hover for each step.
    try:
        import usage
        u = usage.summary(d)
        tokens = (f'<span class="when" id="tokens" title="{html.escape(usage.help_text(u))}">{html.escape(usage.label(u))}</span>'
                  if u["tokens"] else "")
    except Exception:
        tokens = ""
    vals = {"TITLE": html.escape(str(title)), "WHEN": html.escape(str(meta.get("startedAt", ""))[:16].replace("T", " ")),
            "TOKENS": tokens, "DATA": js}
    page = re.sub(r"\{\{(TITLE|WHEN|TOKENS|DATA)\}\}", lambda m: vals[m.group(1)], TEMPLATE)
    out = os.path.join(d, "review.html")
    # Private like the rest of the call folder: the page holds the whole transcript.
    import util
    util.atomic_write_bytes(out, page.encode("utf-8"))
    print(out)


TEMPLATE = r"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<title>{{TITLE}}</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="icon" href="data:,">
<style>
  :root { color-scheme: light dark;
    --bg:#fff; --panel:#f6f6f8; --fg:#1d1d1f; --muted:#6e6e73; --line:#e5e5ea; --hi:#e8f0fe; --acc:#0a66d8;
    --mark:#ffe58a; --markcur:#ffab2e; --good:#1f9d55; --improve:#c96f12; --note:#7d7d85;
    --s0:#0a66d8; --s1:#c2410c; --s2:#7c3aed; --s3:#0f766e; --s4:#be185d; --s5:#4d7c0f; --s6:#a16207; --s7:#475569; }
  @media (prefers-color-scheme: dark) { :root {
    --bg:#1c1c1e; --panel:#242426; --fg:#f5f5f7; --muted:#a1a1a6; --line:#38383a; --hi:#16325c; --acc:#4d9cff;
    --mark:#6e5a10; --markcur:#b9770e; --good:#3ccf7a; --improve:#f0a050; --note:#a1a1a6;
    --s0:#5aa2ff; --s1:#fb8a4c; --s2:#b18cff; --s3:#3cc8b4; --s4:#f472b6; --s5:#9bd35a; --s6:#f2c14e; --s7:#a5b4c8; } }
  * { box-sizing: border-box; }
  body { margin:0; font:14px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background:var(--bg); color:var(--fg); height:100vh; display:flex; flex-direction:column; }
  button { font:inherit; color:inherit; }
  header { padding:12px 18px; border-bottom:1px solid var(--line); display:flex; gap:14px; align-items:baseline; flex-wrap:wrap; }
  header h1 { font-size:17px; margin:0; } header .when { color:var(--muted); }
  header .sp { flex:1; } header a { color:var(--acc); text-decoration:none; }
  .ghost { border:1px solid var(--line); background:transparent; border-radius:6px; padding:3px 10px; cursor:pointer; color:var(--muted); }
  .ghost:hover { color:var(--fg); }
  main { flex:1; display:flex; min-height:0; }
  .player { flex:3; display:flex; flex-direction:column; padding:14px; gap:10px; min-width:0; }
  video { width:100%; flex:1; min-height:0; background:#000; border-radius:8px; object-fit:contain; }
  .novideo { flex:1; display:grid; place-items:center; color:var(--muted); border:1px dashed var(--line); border-radius:8px; }
  .chap { display:flex; gap:8px; align-items:center; min-height:28px; }
  .chap .lbl { flex:1; min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; border:0; background:transparent; text-align:start; cursor:pointer; padding:4px 6px; border-radius:6px; }
  .chap .lbl:hover { background:var(--panel); }
  .chap .lbl b { color:var(--k, var(--muted)); font-weight:600; }
  .controls { display:flex; gap:10px; align-items:center; flex-wrap:wrap; }
  .controls button, .seg button, .toggle { padding:5px 12px; border-radius:6px; border:1px solid var(--line); background:transparent; cursor:pointer; }
  .controls button:hover, .toggle:hover { background:var(--panel); }
  #play { min-width:92px; font-weight:600; }
  .time { font-variant-numeric:tabular-nums; color:var(--muted); min-width:110px; text-align:right; }
  .bar { position:relative; flex:1; min-width:160px; display:flex; align-items:center; }
  .bar input { width:100%; accent-color:var(--acc); }
  .marks { position:absolute; left:0; right:0; top:-9px; height:8px; pointer-events:none; }
  .mark { position:absolute; width:4px; height:10px; border-radius:2px; margin-left:-2px; pointer-events:auto; cursor:pointer; background:var(--k); opacity:.75; }
  .mark.on { opacity:1; width:6px; margin-left:-3px; height:12px; top:-1px; box-shadow:0 0 0 2px var(--bg); }
  .row2 { display:flex; gap:14px; align-items:center; flex-wrap:wrap; color:var(--muted); font-size:13px; }
  .seg { display:inline-flex; } .seg button { border-radius:0; margin-left:-1px; padding:3px 9px; font-variant-numeric:tabular-nums; }
  .seg button:first-child { border-radius:6px 0 0 6px; margin-left:0; } .seg button:last-child { border-radius:0 6px 6px 0; }
  .seg button[aria-pressed=true], .toggle[aria-pressed=true] { background:var(--hi); color:var(--fg); font-weight:600; border-color:color-mix(in srgb, var(--acc) 45%, var(--line)); }
  .toggle { padding:3px 10px; }
  .good { --k:var(--good); } .improve { --k:var(--improve); } .note { --k:var(--note); }
  aside { flex:2; display:flex; flex-direction:column; border-left:1px solid var(--line); min-width:340px; max-width:540px; }
  .tabs { display:flex; gap:4px; padding:10px 12px 0; }
  .tabs button { border:0; background:transparent; color:var(--muted); padding:5px 10px; border-radius:6px; cursor:pointer; }
  .tabs button.on { color:var(--fg); background:var(--hi); font-weight:600; }
  .pane { display:flex; flex-direction:column; flex:1; min-height:0; }
  .who-box { padding:10px 12px 0; }
  .talk { display:flex; height:8px; border-radius:4px; overflow:hidden; background:var(--line); gap:1px; }
  .talk span { background:var(--c); min-width:2px; }
  .chips { display:flex; flex-wrap:wrap; gap:6px; margin-top:8px; }
  .chip { display:inline-flex; gap:6px; align-items:center; border:1px solid var(--line); background:transparent; border-radius:999px; padding:2px 10px 2px 8px; cursor:pointer; font-size:13px; }
  .chip i { width:9px; height:9px; border-radius:50%; background:var(--c); display:inline-block; }
  .chip small { color:var(--muted); font-variant-numeric:tabular-nums; }
  .chip[aria-pressed=false] { opacity:.45; text-decoration:line-through; } .chip[aria-pressed=false] i { background:transparent; border:1px solid var(--c); }
  .search { display:flex; gap:6px; align-items:center; margin:10px 12px 4px; }
  .search input { flex:1; min-width:0; padding:7px 10px; border-radius:6px; border:1px solid var(--line); background:transparent; color:var(--fg); font:inherit; }
  .search .count { color:var(--muted); font-size:12px; font-variant-numeric:tabular-nums; min-width:62px; text-align:center; }
  .search button { border:1px solid var(--line); background:transparent; border-radius:6px; width:28px; height:28px; cursor:pointer; padding:0; }
  .hint { color:var(--muted); font-size:12px; padding:0 14px 8px; }
  ol { list-style:none; margin:0; padding:0 6px 40vh; overflow-y:auto; flex:1; }
  #lines li { padding:6px 10px 7px 9px; border-radius:6px; cursor:pointer; display:grid; grid-template-columns:52px 1fr auto; gap:1px 8px; border-left:3px solid color-mix(in srgb, var(--sp) 55%, transparent); margin-bottom:1px; }
  #lines li:hover { background:color-mix(in srgb, var(--hi) 50%, transparent); }
  #lines li.now { background:var(--hi); border-left-color:var(--sp); }
  #lines li.off { display:none; }
  body.searching #lines li:not(.match) { opacity:.45; }
  li .t { color:var(--acc); font-variant-numeric:tabular-nums; font-size:12px; padding-top:2px; }
  li .who { font-weight:600; color:var(--sp); }
  li .text { grid-column:2 / 4; unicode-bidi:plaintext; text-align:start; overflow-wrap:anywhere; }
  .copy { border:0; background:transparent; color:var(--muted); font-size:12px; padding:0 4px; border-radius:4px; cursor:pointer; opacity:0; }
  li:hover .copy, .copy:focus-visible, .copy.done { opacity:1; } .copy:hover { color:var(--fg); background:var(--panel); }
  mark { background:var(--mark); color:inherit; border-radius:2px; padding:0 1px; }
  mark.cur { background:var(--markcur); box-shadow:0 0 0 2px var(--markcur); }
  li .tag { grid-column:2 / 4; font-size:12px; color:var(--k); font-weight:600; cursor:pointer; }
  #coach, #notes { padding:6px 6px 40vh; }
  #notes h3 { font-size:12px; text-transform:uppercase; letter-spacing:.04em; color:var(--muted); margin:14px 10px 6px; }
  #notes li { padding:7px 10px; border-radius:6px; display:grid; grid-template-columns:52px 1fr auto; gap:2px 8px; margin-bottom:6px; background:color-mix(in srgb, var(--panel) 60%, transparent); }
  #notes li.timed { cursor:pointer; } #notes li.timed:hover { background:var(--panel); }
  #notes .title { font-weight:600; unicode-bidi:plaintext; } #notes .detail { grid-column:2 / 4; color:var(--muted); unicode-bidi:plaintext; }
  #notes .who { font-weight:600; color:var(--acc); }
  #notes li.fu { display:block; } #notes .fu .head { color:var(--muted); unicode-bidi:plaintext; }
  #notes .fu pre { white-space:pre-wrap; font:inherit; margin:8px 0; unicode-bidi:plaintext; }
  #notes .fu a, #notes .fu button { display:inline-block; margin:2px 6px 2px 0; padding:3px 9px; border:1px solid var(--line); border-radius:6px; background:transparent; color:inherit; text-decoration:none; cursor:pointer; }
  #coach h3 { font-size:12px; text-transform:uppercase; letter-spacing:.04em; color:var(--k); margin:14px 10px 6px; }
  #coach li { padding:7px 10px; border-radius:6px; cursor:pointer; display:grid; grid-template-columns:52px 1fr auto; gap:2px 8px; border-left:3px solid var(--k); margin-bottom:6px; background:color-mix(in srgb, var(--panel) 60%, transparent); }
  #coach li:hover { background:var(--panel); }
  #coach li.on { background:var(--hi); box-shadow:inset 0 0 0 1px color-mix(in srgb, var(--k) 60%, transparent); }
  #coach .title { font-weight:600; unicode-bidi:plaintext; } #coach .detail { grid-column:2 / 4; color:var(--muted); unicode-bidi:plaintext; white-space:pre-line; }
  #coach .jump { border:1px solid var(--line); background:transparent; border-radius:6px; font-size:12px; padding:1px 8px; cursor:pointer; align-self:start; }
  #coach .jump:hover { background:var(--bg); }
  .empty { color:var(--muted); padding:20px 14px; }
  #toast { position:fixed; left:50%; bottom:22px; transform:translateX(-50%); background:var(--fg); color:var(--bg); padding:7px 14px; border-radius:8px; font-size:13px; opacity:0; transition:opacity .2s; pointer-events:none; }
  #toast.show { opacity:.92; }
  #help { position:fixed; inset:0; background:rgba(0,0,0,.35); display:grid; place-items:center; z-index:5; }
  #help .card { background:var(--bg); color:var(--fg); border:1px solid var(--line); border-radius:12px; padding:18px 22px; min-width:300px; box-shadow:0 10px 40px rgba(0,0,0,.25); }
  #help h2 { font-size:15px; margin:0 0 10px; } #help table { border-collapse:collapse; } #help td { padding:4px 14px 4px 0; }
  kbd { font:12px ui-monospace, SFMono-Regular, Menlo, monospace; border:1px solid var(--line); border-bottom-width:2px; border-radius:4px; padding:1px 6px; background:var(--panel); }
  [hidden] { display:none !important; }
  @media (max-width: 860px) { main { flex-direction:column; overflow:auto; } .player { flex:none; } video, .novideo { flex:none; height:40vh; }
    aside { border-left:0; border-top:1px solid var(--line); max-width:none; min-width:0; min-height:70vh; } }
</style></head>
<body>
<header><h1>{{TITLE}}</h1><span class="when">{{WHEN}}</span>{{TOKENS}}<span class="sp"></span>
  <a id="notion" hidden target="_blank" rel="noopener">Open in Notion ↗</a><span class="when" id="notionStatus" hidden></span>
  <button class="ghost" id="helpBtn" type="button" title="Keyboard shortcuts (?)">?</button></header>
<main>
  <section class="player">
    <video id="video" playsinline muted preload="auto" hidden></video>
    <div class="novideo" id="novideo" hidden>No video for this call: audio only.</div>
    <div class="chap" id="chap" hidden>
      <button class="ghost" id="chPrev" type="button" title="Previous coaching moment">‹</button>
      <button class="lbl" id="chLbl" type="button" title="Show in the coaching list"></button>
      <button class="ghost" id="chNext" type="button" title="Next coaching moment">›</button>
    </div>
    <div class="controls">
      <button id="play" type="button">▶︎ Play</button>
      <button id="back" type="button" title="Back 10 s">−10 s</button><button id="fwd" type="button" title="Forward 10 s">+10 s</button>
      <div class="bar"><div class="marks" id="marks"></div><input id="seek" type="range" min="0" step="0.1" value="0" aria-label="Position"></div>
      <span class="time" id="time">0:00</span>
    </div>
    <div class="row2">
      <span>Speed</span><span class="seg" id="rates"></span>
      <button class="toggle" id="skip" type="button" aria-pressed="false">Skip silences</button>
      <span id="skipInfo"></span>
    </div>
  </section>
  <aside>
    <div class="tabs"><button id="tabT" class="on" type="button">Transcript</button><button id="tabN" type="button" hidden>Notes</button><button id="tabC" type="button" hidden>Coaching</button></div>
    <div id="paneT" class="pane">
      <div class="who-box" id="whoBox" hidden><div class="talk" id="talk" title="Share of talk time"></div><div class="chips" id="chips"></div></div>
      <div class="search">
        <input id="q" type="search" placeholder="Search the transcript  ( / )" aria-label="Search the transcript">
        <span class="count" id="count"></span>
        <button id="qPrev" type="button" title="Previous match (Shift+Enter)">↑</button><button id="qNext" type="button" title="Next match (Enter)">↓</button>
      </div>
      <div class="hint">Click a line to jump there. Press <kbd>?</kbd> for shortcuts.</div>
      <ol id="lines"></ol>
    </div>
    <div id="paneN" class="pane" hidden><ol id="notes"></ol></div>
    <div id="paneC" class="pane" hidden><ol id="coach"></ol></div>
  </aside>
</main>
<div id="toast" role="status" aria-live="polite"></div>
<div id="help" hidden><div class="card" role="dialog" aria-label="Keyboard shortcuts"><h2>Keyboard shortcuts</h2><table>
  <tr><td><kbd>Space</kbd></td><td>Play / pause</td></tr>
  <tr><td><kbd>←</kbd> <kbd>→</kbd></td><td>Back / forward 5 s</td></tr>
  <tr><td><kbd>J</kbd> <kbd>L</kbd></td><td>Previous / next line</td></tr>
  <tr><td><kbd>/</kbd></td><td>Search</td></tr>
  <tr><td><kbd>Enter</kbd> <kbd>Shift</kbd>+<kbd>Enter</kbd></td><td>Next / previous match</td></tr>
  <tr><td><kbd>[</kbd> <kbd>]</kbd></td><td>Slower / faster</td></tr>
  <tr><td><kbd>?</kbd></td><td>This help (Esc closes)</td></tr>
</table></div></div>
<script>
const DATA = {{DATA}};
const $ = id => document.getElementById(id);
// Every piece of text from the call goes in through textContent, never as markup.
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
const fmt = s => { s = Math.max(0, Math.floor(s)); const h = Math.floor(s/3600), m = Math.floor(s%3600/60), x = s%60;
  return (h ? h + ":" + String(m).padStart(2,"0") : m) + ":" + String(x).padStart(2,"0"); };
const stamp = s => { s = Math.max(0, Math.floor(s)); const h = Math.floor(s/3600), m = String(Math.floor(s%3600/60)).padStart(2,"0"), x = String(s%60).padStart(2,"0");
  return (h ? h + ":" : "") + m + ":" + x; };
let prefs = {}; try { prefs = JSON.parse(localStorage.getItem("call-review-prefs") || "{}") || {}; } catch (e) {}
const savePrefs = () => { try { localStorage.setItem("call-review-prefs", JSON.stringify(prefs)); } catch (e) {} };
let toastTimer = 0;
const toast = msg => { const t = $("toast"); t.textContent = msg; t.classList.add("show"); clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove("show"), 1600); };
// Every track started at its own moment: call time = track time + its offset.
const tracks = [];
if (DATA.media.video) { const v = $("video"); v.src = DATA.media.video.src; v.hidden = false; tracks.push({el: v, off: DATA.media.video.offset}); }
else { $("novideo").hidden = false; }
for (const k of ["mic", "system"]) if (DATA.media[k]) { const a = new Audio(DATA.media[k].src); a.preload = "auto"; tracks.push({el: a, off: DATA.media[k].offset}); }
// The call's clock: a playing track while one is in range (they don't stall), else the wall clock,
// so stretches before a track starts or after it ends play on too.
const RATES = [1, 1.25, 1.5, 2];
let playing = false, rate = RATES.includes(prefs.rate) ? prefs.rate : 1, base = 0, at = performance.now();
const inRange = (t, T) => T - t.off >= 0 && (!isFinite(t.el.duration) || T - t.off < t.el.duration);
const live = () => tracks.find(t => !t.el.paused && !t.el.ended && !t.el.seeking && t.el.readyState >= 3);
const now = () => { if (!playing) return base; const l = live(); return l ? l.el.currentTime + l.off : base + (performance.now() - at) / 1000 * rate; };
const anchor = T => { base = T; at = performance.now(); };
const length = () => Math.max(DATA.duration || 0, ...tracks.map(t => (isFinite(t.el.duration) ? t.el.duration : 0) + t.off));
function seek(T) {
  T = Math.min(Math.max(0, T), length() || T);
  anchor(T);
  for (const t of tracks) {
    t.el.currentTime = Math.max(0, Math.min(T - t.off, isFinite(t.el.duration) ? t.el.duration : Infinity));
    if (!(playing && inRange(t, T))) t.el.pause(); else t.el.play().catch(() => {});
  }
  tick(true);
}
function play(on) {
  const T = now(); anchor(on && T >= length() - 0.1 ? 0 : T);
  playing = on; $("play").textContent = on ? "❚❚ Pause" : "▶︎ Play";
  if (on && base === 0 && T > 0) { seek(0); }
  for (const t of tracks) { t.el.playbackRate = rate; if (on && inRange(t, base)) t.el.play().catch(() => {}); else t.el.pause(); }
}
// Keep every track on the call's clock (they drift apart by a few ms a minute), starting and
// stopping each as the clock enters and leaves its stretch.
function sync() {
  if (!playing) return;
  const T = now(); anchor(T);
  for (const t of tracks) {
    const want = T - t.off;
    if (!inRange(t, T)) { if (!t.el.paused) t.el.pause(); continue; }
    if (t.el.paused) { t.el.currentTime = want; t.el.play().catch(() => {}); }
    else if (Math.abs(t.el.currentTime - want) > 0.25) t.el.currentTime = want;
  }
  if (T >= length() - 0.05 && length() > 0) { play(false); anchor(length()); tick(false); }
}

// Playback speed: one rate for every track (and the wall clock), so they stay in step.
function setRate(r) {
  anchor(now()); rate = r;
  for (const t of tracks) t.el.playbackRate = r;
  for (const b of $("rates").children) b.setAttribute("aria-pressed", String(+b.dataset.r === r));
  prefs.rate = r; savePrefs();
}
for (const r of RATES) { const b = el("button", null, r + "×"); b.type = "button"; b.dataset.r = r; b.onclick = () => setRate(r); $("rates").append(b); }
const nudgeRate = d => { const i = RATES.indexOf(rate) + d; if (i >= 0 && i < RATES.length) { setRate(RATES[i]); toast("Speed " + rate + "×"); } };

// Speakers: a stable colour each (order of first appearance), their share of talk time, a filter.
const speakers = [], spIndex = new Map();
for (const l of DATA.lines) {
  if (!spIndex.has(l.who)) { spIndex.set(l.who, speakers.length); speakers.push({name: l.who, secs: 0, on: true}); }
  speakers[spIndex.get(l.who)].secs += Math.max(0, l.e - l.t);
}
const colour = i => "var(--s" + (i % 8) + ")";
const talkTotal = speakers.reduce((a, s) => a + s.secs, 0) || 1;
speakers.forEach((s, i) => {
  const pct = Math.round(100 * s.secs / talkTotal);
  const seg = el("span"); seg.style.setProperty("--c", colour(i)); seg.style.flexGrow = String(s.secs || 0.001);
  seg.title = s.name + ": " + fmt(s.secs) + " (" + pct + "%)"; $("talk").append(seg);
  const chip = el("button", "chip"); chip.type = "button"; chip.style.setProperty("--c", colour(i));
  chip.setAttribute("aria-pressed", "true"); chip.title = "Show or hide " + s.name + "'s lines";
  const nm = el("span", null, s.name); nm.dir = "auto";
  chip.append(el("i"), nm, el("small", null, pct + "%"));
  chip.onclick = () => { s.on = !s.on; chip.setAttribute("aria-pressed", String(s.on)); applyFilter(); };
  $("chips").append(chip);
});
$("whoBox").hidden = !speakers.length;

const list = $("lines");
const items = DATA.lines.map(l => {
  const li = el("li"); li.style.setProperty("--sp", colour(spIndex.get(l.who)));
  const who = el("span", "who", l.who); who.dir = "auto";
  const cp = el("button", "copy", "Copy"); cp.type = "button"; cp.title = "Copy this line as a quote";
  const tx = el("span", "text", l.text); tx.dir = "auto";
  li.append(el("span", "t", fmt(l.t)), who, cp, tx);
  li.onclick = () => { seek(l.t); play(true); };
  cp.onclick = e => { e.stopPropagation(); copyQuote(l, cp); };
  list.append(li); return li;
});
if (!items.length) list.append(el("li", "empty", "No transcript for this call."));
const shown = i => !items[i].classList.contains("off");

// Copy a quote: "[mm:ss] Speaker: text".
async function copyText(s) {
  try { await navigator.clipboard.writeText(s); return true; } catch (e) {}
  const ta = el("textarea"); ta.value = s; ta.style.position = "fixed"; ta.style.opacity = "0"; document.body.append(ta); ta.select();
  let ok = false; try { ok = document.execCommand("copy"); } catch (e) {} ta.remove(); return ok;
}
async function copyQuote(l, btn) {
  const ok = await copyText("[" + stamp(l.t) + "] " + l.who + ": " + l.text);
  btn.textContent = ok ? "Copied" : "Copy failed"; btn.classList.add("done"); toast(ok ? "Quote copied" : "Could not copy");
  setTimeout(() => { btn.textContent = "Copy"; btn.classList.remove("done"); }, 1400);
}

// Search: highlight every match, step through them with Enter / Shift+Enter.
let hits = [], hit = -1;
const reEsc = s => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
function paint(i, re) {
  const span = items[i].querySelector(".text"), text = DATA.lines[i].text, marks = [];
  if (!re) { if (span.childElementCount || span.textContent !== text) span.textContent = text; return marks; }
  span.replaceChildren(); let last = 0, m; re.lastIndex = 0;
  while ((m = re.exec(text)) && m[0].length) {
    if (m.index > last) span.append(text.slice(last, m.index));
    const mk = el("mark", null, m[0]); span.append(mk); marks.push(mk); last = m.index + m[0].length;
  }
  if (last < text.length) span.append(text.slice(last));
  return marks;
}
function showHit(scroll) {
  hits.forEach((h, k) => h.mk.classList.toggle("cur", k === hit));
  const q = $("q").value.trim();
  $("count").textContent = !q ? "" : !hits.length ? "No matches" : (hit + 1) + " of " + hits.length;
  if (scroll && hits[hit]) hits[hit].mk.scrollIntoView({block: "center"});
}
function runSearch() {
  const q = $("q").value.trim(), re = q ? new RegExp(reEsc(q), "giu") : null;
  hits = [];
  DATA.lines.forEach((l, i) => {
    const marks = paint(i, re && shown(i) ? re : null);
    items[i].classList.toggle("match", marks.length > 0);
    for (const mk of marks) hits.push({i, mk});
  });
  document.body.classList.toggle("searching", !!q);
  // Start from the first match at or after the line being played.
  hit = hits.length ? Math.max(0, hits.findIndex(h => h.i >= Math.max(0, current))) : -1;
  if (q) followUntil = performance.now() + 8000;
  showHit(true);
}
function step(d) {
  if (!hits.length) return;
  hit = (hit + d + hits.length) % hits.length; showHit(false);
  seek(DATA.lines[hits[hit].i].t); hits[hit].mk.scrollIntoView({block: "center"});
  followUntil = performance.now() + 8000;
}
function applyFilter() {
  items.forEach((li, i) => li.classList.toggle("off", !speakers[spIndex.get(DATA.lines[i].who)].on));
  runSearch();
}
$("q").oninput = runSearch;
$("qPrev").onclick = () => step(-1); $("qNext").onclick = () => step(1);

// Skip silences: jump over stretches longer than 2 s that no transcript line covers.
const GAP = 2, gaps = [];
{ let end = 0; for (const [s, e] of DATA.lines.map(l => [l.t, Math.max(l.t, l.e)]).sort((a, b) => a[0] - b[0])) {
    if (s - end > GAP) gaps.push([end, s]); end = Math.max(end, e); } }
let skipOn = !!prefs.skip;
function setSkip(on) { skipOn = on; $("skip").setAttribute("aria-pressed", String(on)); prefs.skip = on; savePrefs(); }
$("skip").onclick = () => setSkip(!skipOn);
$("skip").title = gaps.length ? gaps.length + " silent stretch" + (gaps.length > 1 ? "es" : "") + " over " + GAP + " s, " + fmt(gaps.reduce((a, g) => a + g[1] - g[0], 0)) + " in all" : "No silences over " + GAP + " s";
function skipSilence() {
  if (!skipOn || !playing) return;
  const T = now(), g = gaps.find(g => T >= g[0] + 0.2 && T < g[1] - 0.6);
  if (g) { seek(g[1] - 0.25); toast("Skipped " + Math.round(g[1] - g[0]) + " s of silence"); }
}

// Coaching moments: marks on the timeline, a note under the line they're about, a list grouped by
// kind, and a chapter strip that follows playback.
const KIND = {good: "✓ Went well", improve: "↑ To improve", note: "• Note"};
const GROUP = {good: "Went well", improve: "To improve", note: "Notes"};
const coach = $("coach"); const moItems = []; let markEls = [];
// The line being spoken at t, else the line starting closest to it.
const lineAt = t => { let i = DATA.lines.findIndex(l => l.t <= t && t < l.e);
  if (i < 0) DATA.lines.forEach((l, k) => { if (i < 0 || Math.abs(l.t - t) < Math.abs(DATA.lines[i].t - t)) i = k; }); return i; };
const jumpTo = m => { seek(m.t); play(true); };
function placeMarks() {
  const L = length() || 1; $("marks").replaceChildren();
  markEls = DATA.moments.map((m, k) => {
    const d = el("div", "mark " + m.kind + (k === curMo ? " on" : "")); d.style.left = (100 * Math.min(m.t, L) / L) + "%";
    d.title = fmt(m.t) + " " + KIND[m.kind] + ": " + m.title; d.onclick = () => jumpTo(m);
    $("marks").append(d); return d;
  });
}
for (const kind of ["good", "improve", "note"]) {
  const ms = DATA.moments.map((m, k) => [m, k]).filter(([m]) => m.kind === kind);
  if (!ms.length) continue;
  const h = el("h3", kind, GROUP[kind] + " · " + ms.length); coach.append(h);
  for (const [m, k] of ms) {
    const li = el("li", kind);
    const ti = el("span", "title", m.title); ti.dir = "auto";
    const jb = el("button", "jump", "Jump ▸"); jb.type = "button"; jb.onclick = e => { e.stopPropagation(); jumpTo(m); };
    li.append(el("span", "t", fmt(m.t)), ti, jb);
    if (m.detail) { const de = el("span", "detail", m.detail); de.dir = "auto"; li.append(de); }
    li.onclick = () => jumpTo(m); coach.append(li); moItems[k] = li;
  }
}
DATA.moments.forEach((m, k) => {
  const host = items[lineAt(m.t)];
  if (host) { const tag = el("span", "tag " + m.kind, KIND[m.kind] + ": " + m.title); tag.dir = "auto";
    tag.onclick = e => { e.stopPropagation(); showTab("C"); moItems[k].scrollIntoView({block: "center"}); }; host.append(tag); }
});
function showTab(w) {
  for (const k of ["T", "N", "C"]) { $("tab" + k).classList.toggle("on", w === k); $("pane" + k).hidden = w !== k; }
}
// Notes: the summary's core subjects, action items and follow-ups; a timed one jumps to its moment.
{
  const N = DATA.notes || {}; const box = $("notes"); let n = 0;
  const add = (head, list, build) => {
    if (!list || !list.length) return;
    box.append(el("h3", "", head + " · " + list.length));
    for (const x of list) {
      const li = el("li", x.t == null ? "" : "timed");
      li.append(el("span", "t", x.t == null ? "" : fmt(x.t)));
      build(li, x);
      if (x.t != null) li.onclick = () => { seek(x.t); play(true); };
      box.append(li); n++;
    }
  };
  const F = DATA.followup;
  if (F) {
    box.append(el("h3", "", "Follow-up draft · not sent"));
    const li = el("li", "fu");
    const head = [F.to.length ? "To: " + F.to.join(", ") : "To: (no address on the invite: add one)"];
    if (F.cc.length) head.push("Cc: " + F.cc.join(", "));
    head.push("Subject: " + F.subject);
    for (const h of head) { const p = el("div", "head", h); p.dir = "auto"; li.append(p); }
    const pre = el("pre", "", F.body); pre.dir = "auto"; li.append(pre);
    if (F.dropped && F.dropped.length) li.append(el("div", "head", "Left out (not on the invite): " + F.dropped.join(", ")));
    for (const [name, url] of Object.entries(F.links || {})) {
      if (!/^(mailto:|https:\/\/(mail\.google\.com|outlook\.office\.com|outlook\.live\.com|wa\.me)\/)/.test(url)) continue;
      const a = el("a", "", "Open in " + name); a.href = url; a.target = "_blank"; a.rel = "noopener"; li.append(a);
    }
    const cp = el("button", "", "Copy"); cp.type = "button";
    cp.onclick = () => {
      const done = ok => { cp.textContent = ok ? "Copied" : "Couldn't copy"; };
      const old = () => { const t = el("textarea"); t.value = F.text; document.body.append(t); t.select();
        let ok = false; try { ok = document.execCommand("copy"); } catch (e) {} t.remove(); done(ok); };
      if (navigator.clipboard && window.isSecureContext) navigator.clipboard.writeText(F.text).then(() => done(true), old); else old();
    };
    li.append(cp);
    box.append(li); n++;
  }
  add("Participants", N.participants, (li, x) => {
    const ti = el("span", "title", x.name); ti.dir = "auto"; li.append(ti, el("span", "", ""));
    const bits = [x.role, x.email, x.phone, x.notes].filter(Boolean);
    if (bits.length) { const de = el("span", "detail", bits.join(" · ")); de.dir = "auto"; li.append(de); }
  });
  add("Core subjects", N.subjects, (li, x) => {
    const ti = el("span", "title", x.title); ti.dir = "auto"; li.append(ti, el("span", "", ""));
    if (x.detail) { const de = el("span", "detail", x.detail); de.dir = "auto"; li.append(de); }
  });
  add("Action items", N.actions, (li, x) => {
    const ti = el("span", "title", "☐ " + x.text); ti.dir = "auto"; li.append(ti, el("span", "", ""));
    const de = el("span", "detail", ""); de.dir = "auto";
    de.append(el("span", "who", x.owner || "unassigned")); if (x.due) de.append(document.createTextNode(" · due " + x.due));
    li.append(de);
  });
  add("Follow-ups", N.followups, (li, x) => { const ti = el("span", "", x.text); ti.dir = "auto"; li.append(ti); });
  if (n) { $("tabN").hidden = false; $("tabN").textContent = "Notes (" + n + ")"; }
  $("tabN").onclick = () => showTab("N");
}
if (DATA.moments.length) { $("tabC").hidden = false; $("tabC").textContent = "Coaching (" + DATA.moments.length + ")"; $("chap").hidden = false; }
$("tabT").onclick = () => showTab("T"); $("tabC").onclick = () => showTab("C");
let curMo = -2;
function markMoment(T) {
  let k = -1; DATA.moments.forEach((m, j) => { if (m.t <= T + 0.2) k = j; });
  if (k === curMo) return;
  curMo = k;
  moItems.forEach((li, j) => li && li.classList.toggle("on", j === k));
  markEls.forEach((d, j) => d.classList.toggle("on", j === k));
  const lbl = $("chLbl"); lbl.replaceChildren(); lbl.className = "lbl";
  if (k < 0) { lbl.textContent = "Before the first coaching moment (" + fmt(DATA.moments[0] ? DATA.moments[0].t : 0) + ")"; }
  else { const m = DATA.moments[k]; lbl.classList.add(m.kind);
    lbl.append(el("b", null, KIND[m.kind]), " · " + (k + 1) + "/" + DATA.moments.length + " · " + m.title); }
  $("chPrev").disabled = k < 0; $("chNext").disabled = k >= DATA.moments.length - 1;
}
$("chLbl").onclick = () => { showTab("C"); if (moItems[curMo]) moItems[curMo].scrollIntoView({block: "center"}); };
$("chNext").onclick = () => { const m = DATA.moments[curMo + 1]; if (m) jumpTo(m); };
$("chPrev").onclick = () => { const T = now(); let k = -1; DATA.moments.forEach((m, j) => { if (m.t < T - 2) k = j; }); if (k >= 0) jumpTo(DATA.moments[k]); };
for (const t of tracks) t.el.addEventListener("loadedmetadata", placeMarks);

// The line being played is highlighted and followed, unless you scrolled the list yourself lately.
let current = -1, dragging = false, followUntil = 0;
for (const ev of ["wheel", "touchmove"]) list.addEventListener(ev, () => { followUntil = performance.now() + 5000; }, {passive: true});
function tick(jumped) {
  const T = now(), L = length();
  $("seek").max = L || 1; if (!dragging) $("seek").value = T;
  $("time").textContent = fmt(T) + " / " + fmt(L);
  let i = -1; for (let k = 0; k < DATA.lines.length && DATA.lines[k].t <= T + 0.2; k++) i = k;
  if (i !== current) {
    if (items[current]) items[current].classList.remove("now");
    current = i;
    if (items[i]) { items[i].classList.add("now");
      if (jumped || (playing && performance.now() > followUntil)) items[i].scrollIntoView({block: "center", behavior: jumped ? "auto" : "smooth"}); }
  }
  if (DATA.moments.length) markMoment(T);
}
setInterval(() => { sync(); skipSilence(); tick(false); }, 250);
$("play").onclick = () => play(!playing);
$("back").onclick = () => seek(now() - 10);
$("fwd").onclick = () => seek(now() + 10);
$("seek").oninput = () => { dragging = true; $("time").textContent = fmt(+$("seek").value) + " / " + fmt(length()); };
$("seek").onchange = () => { dragging = false; seek(+$("seek").value); };

// Line by line (J / L), skipping speakers that are filtered out.
function nextLine() { const T = now(); const i = DATA.lines.findIndex((l, k) => l.t > T + 0.25 && shown(k)); if (i >= 0) seek(DATA.lines[i].t); }
function prevLine() { const T = now(); let i = -1; DATA.lines.forEach((l, k) => { if (l.t < T - 1.5 && shown(k)) i = k; }); seek(i >= 0 ? DATA.lines[i].t : 0); }
const help = on => { $("help").hidden = !on; };
$("helpBtn").onclick = () => help($("help").hidden);
$("help").onclick = e => { if (e.target === $("help")) help(false); };
document.addEventListener("keydown", e => {
  if (e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.target === $("q")) {
    if (e.key === "Enter") { e.preventDefault(); step(e.shiftKey ? -1 : 1); }
    else if (e.key === "Escape") { if ($("q").value) { $("q").value = ""; runSearch(); } else $("q").blur(); }
    return;
  }
  if (e.target.matches && e.target.matches("input:not([type=range]), textarea, select")) return;
  const isHelp = e.key === "?" || (e.code === "Slash" && e.shiftKey);
  if (!$("help").hidden) { if (isHelp || e.key === "Escape") { e.preventDefault(); help(false); } return; }
  if (isHelp) { e.preventDefault(); help(true); }
  else if (e.code === "Space") { e.preventDefault(); play(!playing); }
  else if (e.code === "ArrowLeft") { e.preventDefault(); seek(now() - 5); }
  else if (e.code === "ArrowRight") { e.preventDefault(); seek(now() + 5); }
  else if (e.code === "KeyJ") { e.preventDefault(); prevLine(); }
  else if (e.code === "KeyL") { e.preventDefault(); nextLine(); }
  else if (e.code === "Slash") { e.preventDefault(); showTab("T"); $("q").focus(); $("q").select(); }
  else if (e.code === "BracketLeft") { e.preventDefault(); nudgeRate(-1); }
  else if (e.code === "BracketRight") { e.preventDefault(); nudgeRate(1); }
});
if (DATA.notion) { $("notion").href = DATA.notion; $("notion").hidden = false; }
if (DATA.notionStatus) { $("notionStatus").textContent = DATA.notionStatus; $("notionStatus").hidden = false; }
setRate(rate); setSkip(skipOn); placeMarks();
const m = location.hash.match(/t=(\d+)/); if (m) seek(+m[1]);
tick(true);
</script>
</body></html>
"""

if __name__ == "__main__":
    main()
