#!/usr/bin/env python3
"""One call recorded in parts: the owner left a meeting and came back to it.

The app stops recording a few seconds after the call app lets go of the microphone (the owner left),
so nothing of the room is recorded while they are away and the call is filed at once. When they
rejoin the same meeting (the same meeting link, or the same calendar event, still going on), the new
recording names the first one in its meta.json (`continues`: the first part's folder, the head) and
the app puts `.continued` (that new folder's name) in the head while the new part is recorded.

  merge_parts.py join <part dir>     process.sh, for a part whose meta.json says `continues`: adds it to
                                     the head's .parts.json and gets the head ready to be filed again
                                     with it. Exit 0: joined (the head's folder name is in the part's
                                     .merged; the app files the head); 15: the head is being filed right
                                     now (try later); 2: no head to join (filed on its own).
  merge_parts.py waits <head dir>    process.sh, before filing: exit 0 when a later part of this call is
                                     still being recorded or hasn't joined yet (filed with it, not now);
                                     1 when it can go ahead (a .continued left by a part that is gone,
                                     or recorded without sound, is removed).
  merge_parts.py assemble <head dir> process.sh, before filing: transcribes each joined part (when it
                                     isn't yet) and writes the call's transcript.md and transcript.json
                                     from the head's own and the parts', in order, each part's times
                                     moved on by when it started, with a line where the owner was away.
  merge_parts.py retire <head dir>   process.sh, before filing a head that was filed before it got a new
                                     part: moves the Notion page it had to the Notion trash (a short
                                     guarded session, refile.notion_change), so the call ends up on one
                                     page. Always exit 0: one try; not done, the page is noted in
                                     .pages-left.json (Home shows it, to delete by hand) and the call is
                                     filed anyway; no longer this Mac's page, it is left alone.

Only the transcript covers every part: the audio analysis, the screen stills and the review page are
the first part's (the transcript's away line and the prompt say so).

Files (dot files: the sessions can't write them):
  head/.continued        the part being recorded now (the app writes it; join, and waits for a part that
                         isn't coming, remove it)
  head/.parts.json       the parts joined so far: [{"folder", "startedAt", "endedAt", "durationSeconds"}]
  head/.transcript-own.md / .transcript-own.json   the head's own transcript, kept the first time
  head/.superseded-page  the head's Notion page from before a part joined, until it is trashed
  part/.merged           the head's folder name: this part is filed as part of that call
"""
import datetime
import os
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import util  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
EXIT_BUSY = 15
EXIT_NOTION = 14
EXIT_NO_HEAD = 2
MAX_FAILURES = 3   # the app's Processor.maxAttempts: a part that failed this often isn't coming


NO_AUDIO = 3   # transcribe.py's exit code for a folder with no audio track it can read
NO_AUDIO_MARK = ".no-audio"   # in a part: transcribe.py found no audio it can read (it never will)
TRANSCRIBE_TRIES = ".transcribe-tries"   # in a part: failed tries at transcribing it so far


def _count(d, name):
    try:
        return int(_read(d, name, 10) or 0)
    except ValueError:
        return 0


def failures(d):
    """The call's failed tries so far (.failed-1 … .failed-3, as the app counts them)."""
    return sum(os.path.exists(os.path.join(d, f".failed-{n}")) for n in range(1, MAX_FAILURES + 1))
PARTS = ".parts.json"
CONTINUED = ".continued"
MERGED = ".merged"
OWN_MD, OWN_JSON = ".transcript-own.md", ".transcript-own.json"
SUPERSEDED = ".superseded-page"
# A call folder's name as the app makes it (AppController.folderName): nothing that leaves the folder.
FOLDER = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}_[A-Za-z0-9-]{1,80}(-[0-9]{1,3})?$")
# What a filing wrote: gone when the call is filed again with a new part. The analysis is done again
# over the whole call, so its files go too, and the follow-up draft and review page made from them.
# .pages-left.json stays (the owner's note of pages failed tries left), and .claude_started too unless
# the call was filed (an unfiled call's earlier try may have claimed a page the next one carries on).
FILED_FILES = (".filed", "result.json", ".personal-decision", ".personal-remarks.json", "personal.json", ".send-answers.json", ".send-ask.json", ".asking", "ask.json", ".guess-place", ".deliver-pending", ".skipped", "call.json",
               ".notion-page", ".was-waiting", ".deferred", ".other-mac.json", "waiting.json", ".auth-error",
               ".needs-setup", ".needs-setup-told", ".no-place", "summary.md", "feedback.md", "notes.json",
               "moments.json", "followup.json", "keyframes.json", "speakers.json", "earlier.md", "review.html", ".followup-opened",
               ".gmail-draft.json",
               *[f".failed-{n}" for n in range(1, 10)], *[f".waiting-{n}" for n in range(1, 13)],
               *[f".deliver-failed-{n}" for n in range(1, 10)])


def _json(d, n):
    v = util.read_json(os.path.join(d, n), {})
    return v if isinstance(v, dict) else {}


def _list(d, n):
    v = util.read_json(os.path.join(d, n), [])
    return v if isinstance(v, list) else []


def _has(d, n):
    return os.path.lexists(os.path.join(d, n))


def _rm(d, *names):
    for n in names:
        p = os.path.join(d, n)
        if os.path.islink(p) or os.path.isfile(p):
            os.remove(p)


def _read(d, n, size=200):
    try:
        with open(os.path.join(d, n)) as f:
            return f.read(size).strip()
    except OSError:
        return ""


def sibling(d, name):
    """The call folder `name` beside `d`, or None when the name isn't one the app makes."""
    if not isinstance(name, str) or not FOLDER.fullmatch(name):
        return None
    return os.path.join(os.path.dirname(os.path.abspath(d)), name)


def when(s):
    try:
        t = datetime.datetime.fromisoformat(str(s).replace("Z", "+00:00"))
        return t if t.tzinfo else None
    except ValueError:
        return None


def log(d, msg):
    try:
        with open(os.path.join(d, "pipeline.log"), "a") as f:
            f.write(f"merge_parts: {msg}\n")
    except OSError:
        pass


# ---------------------------------------------------------------- join

def lock(d):
    """The call folder's run lock, as process.sh and refile.py take it (refile.lock)."""
    import refile
    return refile.lock(d)


def join(part):
    """Adds `part` to its head (see the module doc). Returns an exit code."""
    meta = _json(part, "meta.json")
    head = sibling(part, meta.get("continues"))
    # A part whose own folder isn't named as the app names it couldn't be found again from the
    # first part's .parts.json: filed on its own.
    if not FOLDER.fullmatch(os.path.basename(os.path.abspath(part))):
        log(part, "this folder's name isn't a call folder's: filed on its own")
        return EXIT_NO_HEAD
    if not head or os.path.abspath(head) == os.path.abspath(part) or not os.path.isdir(head) or os.path.islink(head):
        log(part, f"the earlier part ({meta.get('continues')!r}) isn't there: filed on its own")
        return EXIT_NO_HEAD
    held = lock(head)
    if not held:
        return EXIT_BUSY
    try:
        import refile
        hmeta = _json(head, "meta.json")
        hs, ps = when(hmeta.get("startedAt")), when(meta.get("startedAt"))
        if not _has(head, ".recorded") or (_has(head, ".skipped") and not _has(head, ".filed")) or _has(head, MERGED) \
                or "transcript" in util.deleted_data(head) or not hs or not ps or not (hs < ps <= hs + datetime.timedelta(hours=13)):
            # Nothing of it to file (no sound, or the owner deleted its transcript), it is itself a part of another call, or it isn't an
            # earlier recording of the same day: this part is a call of its own.
            log(part, f"the earlier part {os.path.basename(head)} can't take another part: filed on its own")
            return EXIT_NO_HEAD
        parts = [p for p in _list(head, PARTS) if isinstance(p, dict) and p.get("folder") != os.path.basename(part)
                 and sibling(head, p.get("folder"))]
        parts.append({"folder": os.path.basename(part), "startedAt": meta.get("startedAt"), "endedAt": meta.get("endedAt"),
                      "durationSeconds": meta.get("durationSeconds")})
        far = datetime.datetime.max.replace(tzinfo=datetime.timezone.utc)
        parts.sort(key=lambda p: when(p.get("startedAt")) or far)
        # Filed before: its page goes to the trash before the call is filed again (retire), so one
        # page holds the whole call. One already waiting to go stays the one to retire.
        if _has(head, ".filed") and not _has(head, SUPERSEDED):
            pid = refile.page_id(head)
            if pid:
                util.atomic_write_bytes(os.path.join(head, SUPERSEDED), (pid + "\n").encode(), mode=0o600)
        # Other destinations: written again in place (a folder note, an Apple Note), a webhook sent again.
        st = _json(head, ".delivered.json")
        if st:
            # Its blocks in the rolling notes come out, to be added again with the whole call.
            try:
                import cfg
                import deliver
                c = cfg.load()
                deliver.unroll_delivered(c, head, st, list(st))
            except Exception as e:
                log(head, f"rolling notes not updated: {type(e).__name__}")
            util.atomic_write_json(os.path.join(head, ".delivered.json"),
                                   {k: {**v, "ok": False, "sent": v.get("sent") is True or v.get("ok") is True}
                                    for k, v in st.items() if isinstance(v, dict)},
                                   indent=1, ensure_ascii=False)
        util.atomic_write_json(os.path.join(head, PARTS), parts, indent=1, ensure_ascii=False)
        if _has(head, ".filed"):
            _rm(head, ".claude_started")   # its page is retired: the next session starts afresh
        _rm(head, *FILED_FILES)
        _rm(head, util.DELETED_DATA)   # its notes are written anew
        _rm(head, ".short")   # a short call kept for a rejoin: with this part it is a call to file
        shutil.rmtree(os.path.join(head, "analysis"), ignore_errors=True)
        _rm(head, "analysis")   # a link or a file by that name
        if not os.path.islink(os.path.join(head, "keyframes")):   # key screenshots: chosen again
            shutil.rmtree(os.path.join(head, "keyframes"), ignore_errors=True)
        _rm(head, "keyframes")
        hmeta.setdefault("ownEndedAt", hmeta.get("endedAt"))
        # The whole call ends when its last part does.
        ends = [(when(p.get("endedAt")), p["endedAt"]) for p in parts if when(p.get("endedAt"))]
        if ends and when(hmeta.get("endedAt")) and max(ends)[0] > when(hmeta["endedAt"]):
            hmeta["endedAt"] = max(ends)[1]
        own = hmeta.get("ownDurationSeconds", hmeta.get("durationSeconds"))
        if isinstance(own, (int, float)):
            hmeta["ownDurationSeconds"] = own
            hmeta["durationSeconds"] = int(own + sum(p["durationSeconds"] for p in parts
                                                     if isinstance(p.get("durationSeconds"), (int, float))))
        hmeta["parts"] = [p["folder"] for p in parts]
        util.atomic_write_json(os.path.join(head, "meta.json"), hmeta, indent=2, ensure_ascii=False)
        # Filed at once when it comes up: no stepping back for other Macs again (process.sh).
        util.atomic_write_bytes(os.path.join(head, ".deferred"), b"0\n", mode=0o600)
        # .merged before .continued goes: a run cut off in between never leaves the part to be filed again.
        util.atomic_write_bytes(os.path.join(part, MERGED), (os.path.basename(head) + "\n").encode(), mode=0o600)
        if _read(head, CONTINUED) == os.path.basename(part):
            _rm(head, CONTINUED)
        log(head, f"{os.path.basename(part)} joined this call as part {len(parts) + 1}; filing it again with it")
        log(part, f"joined {os.path.basename(head)}: filed as part of that call")
        print(os.path.basename(head))
        return 0
    finally:
        refile.unlock(held)


# ---------------------------------------------------------------- waits

def coming(head, part):
    """`part` is still on its way to join `head`: there, being recorded or waiting for its run, not
    without sound, not filed on its own, and not failed for good. CallParts.isComing has the same rule."""
    return (os.path.isdir(part) and not os.path.islink(part) and not _has(part, MERGED) and not _has(part, ".skipped")
            and not _has(part, ".merge-failed") and not _has(part, ".filed") and not _has(part, f".failed-{MAX_FAILURES}")
            and _json(part, "meta.json").get("continues") == os.path.basename(head))


def waits(head):
    """True when the call is filed later, with a part that is still being recorded or hasn't joined."""
    name = _read(head, CONTINUED)
    if not name:
        return False
    part = sibling(head, name)
    if part and coming(head, part):
        return True
    log(head, f"the later part {name!r} isn't coming (gone, no sound, filed on its own or failed): filing this call without it")
    _rm(head, CONTINUED)
    return False


# ---------------------------------------------------------------- assemble

def fmt(t):
    t = int(max(0, t))
    h, m, s = t // 3600, (t % 3600) // 60, t % 60
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m:02d}:{s:02d}"


# Unknown voices: each part numbers its own from 1 (transcribe.py / speakers.label). In the whole
# call a later part's are numbered on after the ones before, so one label is always one voice.
CALL_VOICE = re.compile(r"^Speaker (\d+)$")
ROOM = "Speaker in the room"
ROOM_VOICE = re.compile(r"^Speaker in the room(?: (\d+))?$")


def voice_numbers(labels):
    """The highest unknown-voice numbers used in `labels`: (call audio, the room)."""
    call = room = 0
    for x in labels:
        m = CALL_VOICE.match(x)
        if m:
            call = max(call, int(m.group(1)))
        m = ROOM_VOICE.match(x)
        if m:
            room = max(room, int(m.group(1) or 1))
    return call, room


def renumber(label, call, room):
    """A later part's unknown-voice label, numbered on after `call` / `room` (what came before)."""
    m = CALL_VOICE.match(label)
    if m:
        return f"Speaker {int(m.group(1)) + call}"
    m = ROOM_VOICE.match(label)
    if m and room:
        return f"{ROOM} {int(m.group(1) or 1) + room}"
    return label


def languages(a, b):
    """transcribe.py's languages ({"mic": "he", "system": "en"}), of two parts: each track's first."""
    if isinstance(a, dict) and isinstance(b, dict):
        return {**b, **a}
    return a if a else b


def assemble(head):
    """Writes transcript.md and transcript.json for the whole call. Returns an exit code."""
    parts = [p for p in _list(head, PARTS) if isinstance(p, dict)]
    if not parts:
        return 0
    # The head's own transcript, kept the first time (transcript.md is the whole call's after that):
    # the JSON first, so a run cut short in between never leaves the .md kept without it.
    if not _has(head, OWN_MD):
        if not os.path.isfile(os.path.join(head, "transcript.md")):
            print("the call's own transcript isn't there", file=sys.stderr)
            return 1
        if os.path.isfile(os.path.join(head, "transcript.json")) and not _has(head, OWN_JSON):
            with open(os.path.join(head, "transcript.json"), "rb") as f:
                util.atomic_write_bytes(os.path.join(head, OWN_JSON), f.read(), mode=0o600)
        # With its voice labels: a filed call's transcript.md may hold the names the last filing
        # worked out (deliver.py name-transcript), which the filing of the whole call can't take back.
        with open(util.labelled_transcript(head), "rb") as f:
            util.atomic_write_bytes(os.path.join(head, OWN_MD), f.read(), mode=0o600)
    hmeta = _json(head, "meta.json")
    start = when(hmeta.get("startedAt"))
    owner = (hmeta.get("ownerName") or "").strip() or "The owner"
    with open(os.path.join(head, OWN_MD)) as f:
        md = f.read().rstrip() + "\n\n"
    own = util.read_json(os.path.join(head, OWN_JSON), {})
    own = own if isinstance(own, dict) else {}
    segs = list(own.get("segments") or [])
    turns = list(own.get("turns") or [])
    langs = own.get("languages") or {}
    room = bool(own.get("inRoom"))
    used_call, used_room = voice_numbers(str(t.get("speaker", "")) for t in segs + turns if isinstance(t, dict))
    own_len = hmeta.get("ownDurationSeconds", hmeta.get("durationSeconds"))
    prev_end = when(hmeta.get("ownEndedAt")) or (start + datetime.timedelta(seconds=own_len)
                                                  if start and isinstance(own_len, (int, float)) else None)
    # Where the next part goes when its start can't be read: right after what came before.
    so_far = float(own_len) if isinstance(own_len, (int, float)) else 0.0
    for n, p in enumerate(parts, 2):
        d = sibling(head, p.get("folder"))
        if not d or not os.path.isdir(d) or os.path.islink(d):
            # Deleted since it joined: said where it would go.
            print(f"part {p.get('folder')!r} isn't there; left out", file=sys.stderr)
            md += f"---\n\n(Part {n} isn't on this Mac any more: left out.)\n\n"
            continue
        pmeta = _json(d, "meta.json")
        ps = when(pmeta.get("startedAt"))
        if ps and start:
            shift = (ps - start).total_seconds()
        else:
            shift = so_far
            log(head, f"part {n}'s start couldn't be read: put right after what came before")
        away = (ps - prev_end).total_seconds() if ps and prev_end else None
        mins = max(1, round(away / 60)) if away is not None else None
        md += ("---\n\n" + f"[{fmt(shift)}] {owner} left the call"
               + (f" and came back about {mins} min later" if mins else " and came back later")
               + f" (part {n}, recorded separately: nothing was recorded in between). From here on the "
               "unknown voices are numbered on from the ones before; the audio analysis and the screen "
               "stills cover the first part only.\n\n")
        # Left out for good before (nothing in it can be read, or it failed MAX_FAILURES times): not
        # run through Whisper again each time the call is filed again.
        hopeless = _has(d, NO_AUDIO_MARK) or _count(d, TRANSCRIBE_TRIES) >= MAX_FAILURES
        if not _has(d, ".transcribed") and not hopeless:
            r = subprocess.run([sys.executable, os.path.join(HERE, "transcribe.py"), d])
            if r.returncode == 0:
                open(os.path.join(d, ".transcribed"), "w").close()
            else:
                hopeless = r.returncode == NO_AUDIO   # nothing in it can be read: trying again can't help
                if hopeless:
                    util.atomic_write_bytes(os.path.join(d, NO_AUDIO_MARK), b"", mode=0o600)
                tries = _count(d, TRANSCRIBE_TRIES) + 1
                util.atomic_write_bytes(os.path.join(d, TRANSCRIBE_TRIES), f"{tries}\n".encode(), mode=0o600)
        if not _has(d, ".transcribed") and not hopeless and _count(d, TRANSCRIBE_TRIES) < MAX_FAILURES \
                and failures(head) < MAX_FAILURES - 1:
            # Tried again with the call's next try (the part's own tries counted in its folder), as the
            # first part's own transcription is.
            print(f"part {os.path.basename(d)} couldn't be transcribed; the call is tried again later", file=sys.stderr)
            return 1
        if not _has(d, ".transcribed"):
            # On the call's last try, one part that can't be read doesn't hold up the whole call:
            # said where it goes.
            print(f"part {os.path.basename(d)} couldn't be transcribed; left out", file=sys.stderr)
            md += f"(Part {n} couldn't be transcribed.)\n\n"
        else:
            tj = util.read_json(os.path.join(d, "transcript.json"), {})
            tj = tj if isinstance(tj, dict) else {}
            call_n, room_n = used_call, used_room
            for t in tj.get("turns") or []:
                if not isinstance(t, dict) or not isinstance(t.get("start"), (int, float)):
                    continue
                md += f"[{fmt(t['start'] + shift)}] **{renumber(str(t.get('speaker', '')), call_n, room_n)}:** {t.get('text', '')}\n\n"
            for src, dst in ((tj.get("segments") or [], segs), (tj.get("turns") or [], turns)):
                for x in src:
                    if isinstance(x, dict) and isinstance(x.get("start"), (int, float)):
                        x = dict(x)
                        x["start"] = x["start"] + shift
                        if isinstance(x.get("end"), (int, float)):
                            x["end"] = x["end"] + shift
                        if "speaker" in x:
                            x["speaker"] = renumber(str(x["speaker"]), call_n, room_n)
                        x["part"] = n
                        dst.append(x)
            used_call, used_room = voice_numbers(str(t.get("speaker", "")) for t in segs + turns if isinstance(t, dict))
            langs = languages(langs, tj.get("languages"))
            room = room or bool(tj.get("inRoom"))
        pe = when(pmeta.get("endedAt"))
        prev_end = pe or (ps + datetime.timedelta(seconds=pmeta["durationSeconds"])
                          if ps and isinstance(pmeta.get("durationSeconds"), (int, float)) else None)
        plen = pmeta.get("durationSeconds")
        so_far = shift + (float(plen) if isinstance(plen, (int, float)) else 0.0)
    out = {"languages": langs, "segments": segs, "turns": turns, "parts": len(parts) + 1}
    if room:
        out["inRoom"] = True
    util.atomic_write_json(os.path.join(head, "transcript.json"), out, indent=1, ensure_ascii=False)
    try:
        os.remove(os.path.join(head, util.LABELS_MD))   # the whole call's transcript, labelled, is transcript.md from here (removed first: never stale)
    except OSError:
        pass
    util.atomic_write_bytes(os.path.join(head, "transcript.md"), md.encode(), mode=0o600)
    print(f"transcript of {len(parts) + 1} parts written")
    return 0


# ---------------------------------------------------------------- retire

def retire(head):
    """The head's page from before a part joined goes to the Notion trash. Returns an exit code."""
    pid = _read(head, SUPERSEDED, 100)
    import notion_ids
    if not pid:
        _rm(head, SUPERSEDED)
        return 0
    if not notion_ids.ID.fullmatch(pid):
        log(head, "the earlier page's id isn't one: left in Notion")
        _rm(head, SUPERSEDED)
        return 0
    try:
        import build_prompt as bp
        import cfg
        import refile
        c = cfg.load()
        owner = bp.owner_name(c.get("ownerName"), "the owner")
        plan = {"action": "trash", "from": {"type": ""}, "to": {"type": "", "place": ""},
                "why": (f"{owner} left this call and rejoined it, so it was recorded in parts; the recorder files the "
                        "whole call again on a new page, and this page, filed before the last part, goes to the Notion trash")}
        done, why = refile.notion_change(c, head, plan, bp.routing(c, None), pid=notion_ids.norm(pid))
    except Exception as e:   # never a failed filing try over this: the page is listed below
        done, why = "", f"{type(e).__name__}"
    if done:
        log(head, f"the page filed before the call's new part is in the Notion trash ({done})")
        _rm(head, SUPERSEDED)
        return 0
    if why.startswith("the page isn't this Mac's page"):
        # Fetched, and no longer this Mac's for this call (another Mac took it over, the owner moved it
        # out of the call databases): not this Mac's to delete, and nothing to list.
        log(head, f"the earlier page isn't this Mac's any more; left in Notion: {why}")
        _rm(head, SUPERSEDED)
        return 0
    # Not done (Notion or the CLI down, signed out, too slow): the call is filed anyway, never held up
    # or a filing try spent on this, and the page is listed on Home to delete by hand.
    note_left(head, notion_ids.norm(pid))
    log(head, f"couldn't move the earlier page to the Notion trash ({why}); filing the call anyway, the page is "
              f"listed to delete by hand: https://www.notion.so/{notion_ids.norm(pid)}")
    _rm(head, SUPERSEDED)
    return 0


def note_left(head, pid):
    """The earlier page, in .pages-left.json (session_settings.keep_left's file), for Home's Open / Dismiss."""
    import session_settings as ss
    path = os.path.join(head, ss.LEFT_FILE)
    old = util.read_json(path, {}) if not os.path.islink(path) else {}
    pages = ss.left_entries(old if isinstance(old, dict) else {})
    if pid not in {x["id"] for x in pages}:
        pages.append({"id": pid, "database": "", "filed": True})
    util.atomic_write_json(path, {"pages": pages[-ss.LEFT_MAX:]})


def main(a):
    if len(a) == 2 and a[0] in ("join", "waits", "assemble", "retire") and os.path.isdir(a[1]):
        d = os.path.abspath(a[1])
        if a[0] == "join":
            return join(d)
        if a[0] == "waits":
            return 0 if waits(d) else 1
        if a[0] == "assemble":
            return assemble(d)
        return retire(d)
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
