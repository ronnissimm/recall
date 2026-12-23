#!/usr/bin/env python3
"""Transcribe a call while it is being recorded, so little is left to do when it ends.

Usage: live_transcribe.py <call folder>

The app starts this when a recording starts and stops it (SIGTERM) when the recording stops.
Every ~2 minutes it reads what is written so far of mic.m4a and system.m4a (the files are
fragmented: readable up to the last ~10 s fragment), cuts the new audio at a quiet moment near
its end so no word is split, and runs Whisper on it. What it found is kept per track in
.live/<track>.json, in the track's own time (seconds from the file's first sample; trackOffsets
are only known at the end):

  {"v": 1, "track": "mic", "model": ..., "startedAt": ..., "language": "he",
   "langAt": <seconds of audio the language was decided on>, "covered": <seconds transcribed>,
   "env": [loudness in dB of each second of the covered part], "segments": [...]}

transcribe.py uses that for the covered part (usable() below) and transcribes only the rest.
It runs gently: lowered priority, one Whisper at a time on the Mac (whisper.lock), and it waits
while a live "Explain that" is running. It exits by itself when the call is over (.recorded or
.skipped in the folder, the folder gone, .live/stop) or the app is gone. Killing it at any
moment is safe: the cache is replaced whole, after each chunk.
"""
import fcntl
import json
import os
import sys
import time

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cfg  # noqa: E402
import util  # noqa: E402

SR = 16000
VERSION = 1
CHUNK = 120.0       # transcribe once this much new audio is there (s)
MAX_CHUNK = 240.0   # but no more than this at a time, so what is done is kept often (s)
SAFETY = 2.0        # the last bit of a growing file may not decode the same way yet (s)
CUT_SEARCH = 20.0   # look for the quiet moment to cut at in this last stretch (s)
CUT_WIN = 0.4       # length of that quiet moment (s)
QUIET = 0.01        # RMS under this is a pause: nothing is said across the cut
TOUCH = 1.0         # a segment ending this close to a cut that isn't a pause may be cut short (s)
POLL = 5.0
CACHE_LIMIT = 1 << 30   # working memory MLX may keep between steps (bytes)
MAX_HOURS = 8
REST = 3.0          # rest three times as long as each window took: a pass has two minutes, and the call needs the GPU too
REST_FOR = 100.0    # ... but not once a pass has taken this long: a slow Mac must keep up with the call (s)


def live_dir(d):
    return os.path.join(d, ".live")


def cache_path(d, track):
    return os.path.join(live_dir(d), f"{track}.json")


def whisper_lock(wait):
    """The Mac-wide Whisper lock: an open fd holding it (close it to release), or None if `wait`
    is False and someone else has it."""
    os.makedirs(cfg.SUPPORT, exist_ok=True)
    fd = os.open(os.path.join(cfg.SUPPORT, "whisper.lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


def envelope(audio):
    """Loudness (dB) of each whole second."""
    n = audio.size // SR
    if n == 0:
        return []
    blocks = audio[:n * SR].reshape(n, SR)
    return [round(float(x), 1) for x in 20 * np.log10(np.sqrt((blocks ** 2).mean(axis=1)) + 1e-6)]


def same_audio(env, audio, upto):
    """The cached loudness matches this audio over the first `upto` seconds: same recording."""
    n = min(len(env), int(upto))
    if n == 0:
        return True
    now = envelope(audio[:n * SR])
    a, b = np.array(env[:n]), np.array(now[:n])
    loud = np.maximum(a, b) > -60
    if not loud.any():
        return True
    bad = (np.abs(a - b) > 3) & loud
    return bad.sum() <= 0.05 * loud.sum()


def choose_cut(audio, lo, hi):
    """(time, rms) of the quietest CUT_WIN-long moment whose centre is in [lo, hi] (seconds);
    the latest one on a tie, so as much as possible is covered."""
    w, hop = int(CUT_WIN * SR), int(0.1 * SR)
    a, b = max(0, int(lo * SR) - w // 2), min(audio.size, int(hi * SR) + w // 2)
    best = None
    for st in range(a, max(a, b - w) + 1, hop):
        r = float(np.sqrt((audio[st:st + w] ** 2).mean())) if st + w <= audio.size else 1.0
        if best is None or r <= best[1]:
            best = ((st + w // 2) / SR, r)
    return best if best else (hi, 1.0)


def commit(segs, length, quiet):
    """Which of a chunk's segments to keep, and where the next chunk starts (seconds into this
    one). Cut in a pause: all of them, next starts at the cut. Otherwise the segments running
    up to the cut may have lost their last words: they are transcribed again with the next chunk,
    from the first one's start."""
    if quiet or not segs:
        return list(segs), length
    keep = [s for s in segs if s["end"] <= length - TOUCH]
    redo = [s for s in segs if s["end"] > length - TOUCH]
    if not redo:
        # Nothing heard right at the cut, but it isn't a pause either: start the next chunk a
        # little before it, in case a word there was too cut off to be heard.
        return list(segs), min(length, max(max(s["end"] for s in segs) + 0.05, length - TOUCH))
    nxt = max(0.0, min(s["start"] for s in redo) - 0.05)
    if nxt <= 0.0 or not keep:   # one sentence across the whole chunk: take it, or nothing moves on
        return list(segs), length
    keep = [s for s in keep if s["end"] <= nxt + 0.05]
    return keep, nxt


def valid_segment(s):
    return (isinstance(s, dict) and isinstance(s.get("text"), str) and isinstance(s.get("words"), list)
            and all(isinstance(s.get(k), (int, float)) and not isinstance(s.get(k), bool) for k in ("start", "end"))
            and 0 <= s["start"] <= s["end"]
            and all(isinstance(w, dict) and isinstance(w.get("w"), str) and isinstance(w.get("s"), (int, float))
                    and isinstance(w.get("e"), (int, float)) for w in s["words"]))


def load(d, track, started, model):
    """The track's cache if it is whole and from this recording, else None."""
    try:
        with open(cache_path(d, track)) as f:
            c = json.load(f)
    except Exception:
        return None
    if not (isinstance(c, dict) and c.get("v") == VERSION and c.get("track") == track and c.get("model") == model
            and isinstance(started, str) and c.get("startedAt") == started
            and isinstance(c.get("language"), str) and c["language"]
            and isinstance(c.get("covered"), (int, float)) and not isinstance(c.get("covered"), bool)
            and c["covered"] >= 0 and isinstance(c.get("langAt"), (int, float))
            and isinstance(c.get("env"), list) and all(isinstance(x, (int, float)) for x in c["env"])
            and isinstance(c.get("segments"), list) and all(valid_segment(s) for s in c["segments"])):
        return None
    return c


def usable(d, track, audio, language, started, model):
    """For transcribe.py at the end of the call: (segments, seconds covered) to reuse from the live
    transcript of this track, or None to transcribe it all. The track may be shorter than what was
    transcribed live (the wait after the call is cut off every track): what lies past its end, and
    a segment running across it, is dropped and transcribed again from the final file."""
    c = load(d, track, started, model)
    if c is None or not language or c["language"] != language:
        return None
    upto = min(float(c["covered"]), audio.size / SR)
    if upto <= 0 or not same_audio(c["env"], audio, upto):
        return None
    segs = sorted(c["segments"], key=lambda s: s["start"])
    while True:
        over = [s["start"] for s in segs if s["end"] > upto]
        if not over:
            break
        upto = max(0.0, min(min(over) - 0.05, upto))
        segs = [s for s in segs if s["end"] <= upto]
    if upto <= 0:
        return None
    return segs, upto


def advance(d, track, audio, started, model, settings_lang):
    """One step of the live transcription of a track, given all of it that can be read now.
    Returns True when it transcribed something."""
    import transcribe
    c = load(d, track, started, model)
    if c is not None and not same_audio(c["env"], audio, c["covered"]):
        c = None
    avail = audio.size / SR - SAFETY
    covered = c["covered"] if c else 0.0
    if avail - covered < CHUNK:
        return False
    # The language, as transcribe.py would pick it: the setting, or a vote over the track so far.
    # The vote is taken again each time the track has doubled; a different answer starts over.
    lang, lang_at = (settings_lang, avail) if settings_lang else (None, None)
    if lang is None:
        if c and avail < 2 * c["langAt"]:
            lang, lang_at = c["language"], c["langAt"]
        else:
            lang, lang_at = transcribe.detect_language(audio[:int(avail * SR)]), avail
            if lang is None:
                return False
    if c is None or c["language"] != lang:
        c = {"segments": [], "covered": 0.0}
        covered = 0.0
    end = min(avail, covered + MAX_CHUNK)
    cut, rms = choose_cut(audio, max(covered + CHUNK / 2, end - CUT_SEARCH), end)
    chunk = audio[int(round(covered * SR)):int(round(cut * SR))]
    transcribe.set_hint(d)   # each time: the invite's people can arrive after the call started
    segs, _ = transcribe.transcribe_audio(chunk, lang, levels=transcribe.track_levels(audio[:int(avail * SR)]))
    keep, nxt = commit(segs, chunk.size / SR, rms < QUIET)
    log(d, f"{track}: {covered:.1f}-{cut:.1f} s, cut {'in a pause' if rms < QUIET else 'without a pause'}, "
           f"{len(keep)} of {len(segs)} lines kept, next from {covered + nxt:.1f} s ({lang})")
    covered = covered + nxt
    c = {"v": VERSION, "track": track, "model": model, "startedAt": started, "language": lang, "langAt": lang_at,
         "covered": covered, "env": envelope(audio[:int(covered) * SR]),
         "segments": c["segments"] + [transcribe.shift(s, covered - nxt) for s in keep]}
    util.atomic_write_json(cache_path(d, track), c, ensure_ascii=False)
    return True


def complete_part(src, dst):
    """Copy the part of a growing fragmented MP4/M4A that is whole (its top-level boxes up to the
    last complete fragment) to `dst`: the writer may be half-way through a fragment, and a
    decoder can fail on that. False when there is no whole fragment yet."""
    with open(src, "rb") as f:
        data = f.read()
    pos, end, last_media = 0, 0, False
    while pos + 8 <= len(data):
        size, kind = int.from_bytes(data[pos:pos + 4], "big"), data[pos + 4:pos + 8]
        head = 8
        if size == 1:
            if pos + 16 > len(data):
                break
            size, head = int.from_bytes(data[pos + 8:pos + 16], "big"), 16
        elif size == 0:          # runs to the end of the file: not a fragmented file being written
            end, last_media = len(data), True
            break
        if size < head or pos + size > len(data):
            break
        pos += size
        if kind == b"moof":
            continue             # only counts once its mdat is there too
        end, last_media = pos, kind == b"mdat" or last_media
    if end == 0 or not last_media:
        return False
    util.atomic_write_bytes(dst, data[:end])
    return True


def finished(d, parent, t0):
    return (not os.path.isdir(d) or any(os.path.exists(os.path.join(d, m)) for m in (".recorded", ".skipped"))
            or os.path.exists(os.path.join(live_dir(d), "stop"))
            or os.getppid() != parent or time.time() - t0 > MAX_HOURS * 3600)


EXPLAIN_STALE = 300   # an "Explain that" folder older than this was left by a crash: not running


def explain_running(now=None):
    now = time.time() if now is None else now
    try:
        return any(e.is_dir() and now - e.stat().st_mtime < EXPLAIN_STALE
                   for e in os.scandir(os.path.join(cfg.SUPPORT, "explain")))
    except OSError:
        return False


def log(d, msg):
    try:
        with open(os.path.join(live_dir(d), "worker.log"), "a") as f:
            f.write(f"{time.strftime('%H:%M:%S')} {msg}\n")
    except OSError:
        pass


def run_pass(d, started, model, settings_lang, stop=lambda: False):
    """Both tracks, up to now. The Whisper lock is taken without waiting: busy means try later."""
    import transcribe
    lock = whisper_lock(wait=False)
    if lock is None:
        return False
    began = time.monotonic()
    transcribe.pause = lambda seconds: time.monotonic() - began < REST_FOR and give_way(lock, seconds, stop)
    try:
        os.makedirs(live_dir(d), mode=0o700, exist_ok=True)
        while one_round(d, started, model, settings_lang, stop):
            pass
        return not stop()
    except Stopped:
        return False
    finally:
        transcribe.pause = time.sleep
        os.close(lock)
        free_memory()


def one_round(d, started, model, settings_lang, stop):
    """The next chunk of each track. True when a track still has a chunk's worth waiting."""
    import transcribe
    behind = False
    for track in ("mic", "system"):
        if stop():
            return False
        part, wav = (os.path.join(live_dir(d), f"{track}.{x}") for x in ("m4a", "wav"))
        try:
            src = os.path.join(d, f"{track}.m4a")
            if not os.path.exists(src) or not complete_part(src, part) or not transcribe.to_wav(part, wav):
                continue
            audio = transcribe.load_wav(wav)
        except Exception as e:
            log(d, f"{track}: not readable yet ({e})")
            continue
        finally:
            remove_copies(part, wav)
        t = time.time()
        if advance(d, track, audio, started, model, settings_lang):
            log(d, f"{track}: covered {load(d, track, started, model)['covered']:.0f} s "
                   f"of {audio.size / SR:.0f} s in {time.time() - t:.0f} s")
            behind = behind or audio.size / SR - SAFETY - load(d, track, started, model)["covered"] >= CHUNK
    return behind


class Stopped(BaseException):
    """The call is over: what is left is transcribe.py's. Not an Exception: run_whisper() would take
    it for a failed hint and start the chunk again."""


def give_way(lock, seconds, stop=lambda: False):
    """A rest between two windows: Whisper is free for whoever else wants it (the live transcript,
    the call before this one), and it lasts until an "Explain that" is done."""
    fcntl.flock(lock, fcntl.LOCK_UN)
    time.sleep(seconds)
    while explain_running() and not stop():
        time.sleep(0.5)
    while True:
        if stop():
            raise Stopped
        try:
            return fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            time.sleep(0.5)


def limit_memory():
    """MLX keeps freed working memory for reuse, several GB of it unless told otherwise: less for the
    call and everything open beside it."""
    try:
        import mlx.core as mx
        mx.set_cache_limit(CACHE_LIMIT)
    except Exception:
        pass


def free_memory():
    """Give back the working memory MLX keeps for its next run (the model stays loaded): the next
    pass is two minutes away."""
    try:
        import mlx.core as mx
        mx.clear_cache()
    except Exception:
        pass


def remove_copies(*paths):
    """Delete the audio copies in .live/. The app stops this script with SIGTERM, whose handler
    exits: it is held off until every copy is gone (then delivered), so a stop in the middle of
    the cleanup can't leave one behind."""
    import signal
    old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGINT})
    try:
        for f in paths:
            try:
                os.remove(f)
            except FileNotFoundError:
                pass
            except OSError as e:
                print(f"could not remove {f}: {e}")
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, old)


def main():
    d = os.path.abspath(sys.argv[1])
    os.umask(0o077)
    try:
        os.nice(10)
    except OSError:
        pass
    parent, t0 = os.getppid(), time.time()
    try:
        started = json.load(open(os.path.join(d, "meta.json"))).get("startedAt")
    except Exception:
        return
    os.makedirs(live_dir(d), mode=0o700, exist_ok=True)
    import transcribe
    transcribe.REST = REST
    limit_memory()
    model, settings_lang = transcribe.MODEL, transcribe.settings_language()
    last, fails = time.time(), 0
    stop = lambda: finished(d, parent, t0)  # noqa: E731
    while not stop():
        if time.time() - last >= CHUNK and not explain_running():
            try:
                if run_pass(d, started, model, settings_lang, stop):
                    last = time.time()
                fails = 0
            except Exception as e:
                fails += 1
                log(d, f"pass failed: {e!r}")
                last = time.time()
                if fails >= 3:
                    log(d, "giving up; the call is transcribed when it ends")
                    return
        time.sleep(POLL)


if __name__ == "__main__":
    # The app stops this with SIGTERM: exit through the finally blocks, so no audio copy is left in .live/.
    import signal
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    main()
