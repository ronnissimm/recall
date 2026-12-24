"""Live transcription during the call (pipeline/live_transcribe.py) and its use at the end
(transcribe.py): where chunks are cut, that nothing is lost or doubled at a cut, that the tail
trimmed off after the call is dropped, and that anything doubtful falls back to a full run.
Whisper is replaced by a stand-in that "hears" one segment per loud burst of a synthetic track."""
import json
import os
import shutil
import sys
import wave

import numpy as np
import pytest

import live_transcribe as lt
import transcribe

SR = 16000
STARTED = "2026-01-02T10:30:00+02:00"
MODEL = transcribe.MODEL


def track(bursts, length, noise=0.0, seed=1):
    """Synthetic audio: a 0.5 sine during each (start, end) burst, optional steady noise."""
    rng = np.random.default_rng(seed)
    a = (rng.standard_normal(int(length * SR)) * noise).astype(np.float32)
    t = np.arange(a.size) / SR
    for st, en in bursts:
        i, j = int(st * SR), int(en * SR)
        a[i:j] += 0.5 * np.sin(2 * np.pi * 220 * t[i:j]).astype(np.float32)
    return a


class FakeWhisper:
    """One segment per loud burst it is given, cut short where the audio it got ends."""
    def __init__(self):
        self.calls = []

    def __call__(self, audio, language):
        self.calls.append((audio.size / SR, language))
        blk = int(0.05 * SR)
        n = audio.size // blk
        loud = np.abs(audio[:n * blk].reshape(n, blk)).max(axis=1) > 0.2
        segs, i = [], 0
        while i < n:
            if not loud[i]:
                i += 1
                continue
            j = i
            while j < n and loud[j]:
                j += 1
            st, en = i * blk / SR, j * blk / SR
            mid = (st + en) / 2
            segs.append({"text": " hello there", "start": st, "end": en, "no_speech_prob": 0.0, "avg_logprob": -0.2,
                         "words": [{"word": " hello", "start": st, "end": mid}, {"word": " there", "start": mid, "end": en}]})
            i = j
        return {"segments": segs, "language": language}


@pytest.fixture
def whisper(monkeypatch):
    w = FakeWhisper()
    monkeypatch.setattr(transcribe, "run_whisper", w)
    monkeypatch.setattr(transcribe, "detect_language", lambda audio: "he")
    return w


@pytest.fixture
def call(tmp_path):
    d = tmp_path / "2026-01-02_1030-meet"
    (d / ".live").mkdir(parents=True)
    (d / "meta.json").write_text(json.dumps({"startedAt": STARTED, "ownerName": "Alex"}))
    return str(d)


def grow(d, name, audio, step=30.0, start=30.0):
    """The worker's view of a growing file: everything readable so far, every `step` seconds."""
    t = start
    while t <= audio.size / SR:
        lt.advance(d, name, audio[:int(t * SR)], STARTED, MODEL, None)
        t += step


def final(d, name, audio, offset=0.0):
    segs, lang = transcribe.transcribe_with_cache(d, name, audio, offset, None, STARTED)
    return segs, lang


def assert_one_per_burst(segs, bursts, tol=0.11):
    assert len(segs) == len(bursts), (len(segs), len(bursts))
    for s, (st, en) in zip(sorted(segs, key=lambda s: s["start"]), bursts):
        assert abs(s["start"] - st) < tol and abs(s["end"] - en) < tol, (s["start"], s["end"], st, en)


# --- where a chunk is cut ---

def test_cut_goes_in_the_pause():
    a = track([(0, 10.0), (10.6, 20)], 20)
    t, rms = lt.choose_cut(a, 5, 19)
    assert 10.0 <= t <= 10.6 and rms < lt.QUIET


def test_cut_without_a_pause_is_not_quiet():
    a = track([(0, 20)], 20, noise=0.02)
    assert lt.choose_cut(a, 5, 19)[1] >= lt.QUIET


def seg(st, en):
    return {"start": st, "end": en, "text": "x", "words": []}


def test_commit_in_a_pause_keeps_everything():
    assert lt.commit([seg(1, 3), seg(4, 9.9)], 10.0, quiet=True) == ([seg(1, 3), seg(4, 9.9)], 10.0)


def test_commit_without_a_pause_redoes_the_cut_sentence():
    keep, nxt = lt.commit([seg(1, 3), seg(4, 9.5)], 10.0, quiet=False)
    assert keep == [seg(1, 3)] and abs(nxt - 3.95) < 1e-9


def test_commit_one_sentence_across_the_chunk_still_moves_on():
    assert lt.commit([seg(0.0, 10.0)], 10.0, quiet=False) == ([seg(0.0, 10.0)], 10.0)


# --- live chunks, merged at the end, match one run over the whole track ---

@pytest.mark.parametrize("bursts,noise", [
    ([(st, st + 2.5) for st in np.arange(1, 590, 4.0)], 0.0),      # pauses between lines
    ([(st, st + 2.5) for st in np.arange(1, 590, 4.0)], 0.02),     # room noise: no silent pause
    ([(st, st + 24.7) for st in np.arange(1, 575, 25.0)], 0.02),   # long lines, 0.3 s gaps: cuts land in words
])
def test_chunked_matches_whole(call, whisper, bursts, noise):
    audio = track(bursts, 600, noise)
    grow(call, "mic", audio)
    c = json.load(open(lt.cache_path(call, "mic")))
    assert c["covered"] > 400 and c["language"] == "he"
    whisper.calls.clear()
    segs, lang = final(call, "mic", audio)
    assert lang == "he"
    assert whisper.calls and whisper.calls[0][0] < 600 - 400   # only the rest went through Whisper
    assert_one_per_burst(segs, bursts)
    # the same as transcribing it whole
    whole, _ = transcribe.transcribe_audio(audio, "he")
    assert [(round(s["start"], 1), round(s["end"], 1)) for s in sorted(segs, key=lambda s: s["start"])] == \
           [(round(s["start"], 1), round(s["end"], 1)) for s in whole]


def test_track_offset_applied_at_the_end(call, whisper):
    bursts = [(st, st + 2.5) for st in np.arange(1, 290, 4.0)]
    audio = track(bursts, 300)
    grow(call, "system", audio)
    segs, _ = final(call, "system", audio, offset=0.5)
    assert_one_per_burst(segs, [(a + 0.5, b + 0.5) for a, b in bursts])
    assert all(abs(w["s"] - s["start"]) < 0.02 for s in segs for w in s["words"][:1])


# --- the end of the call cut off after the live run had transcribed it ---

def test_trimmed_tail_is_dropped(call, whisper):
    bursts = [(st, st + 2.5) for st in np.arange(1, 590, 4.0)]
    audio = track(bursts, 600)
    grow(call, "mic", audio)
    assert json.load(open(lt.cache_path(call, "mic")))["covered"] > 500
    cut = 401.0 + 1.2   # in the middle of the burst at 401-403.5
    trimmed = audio[:int(cut * SR)]
    segs, _ = final(call, "mic", trimmed)
    assert max(s["end"] for s in segs) <= cut + 0.01
    kept = [(a, min(b, cut)) for a, b in bursts if a < cut]
    assert_one_per_burst(segs, kept)


def test_trimmed_tail_with_no_whole_segment_left_after(call, whisper):
    bursts = [(st, st + 2.5) for st in np.arange(1, 290, 4.0)]
    audio = track(bursts, 300)
    grow(call, "mic", audio)
    segs, _ = final(call, "mic", audio[:int(2.0 * SR)])   # cut inside the very first line
    assert_one_per_burst(segs, [(1, 2.0)])


# --- anything doubtful: the whole track, as before ---

@pytest.mark.parametrize("spoil", ["garbage", "other_call", "other_model", "other_language", "other_audio", "bad_segment",
                                   "missing"])
def test_falls_back_to_full(call, whisper, spoil):
    bursts = [(st, st + 2.5) for st in np.arange(1, 290, 4.0)]
    audio = track(bursts, 300)
    grow(call, "mic", audio)
    p = lt.cache_path(call, "mic")
    c = json.load(open(p))
    started, model, lang = STARTED, MODEL, "he"
    if spoil == "garbage":
        open(p, "w").write('{"v": 1, "track": "mic", "cov')
    elif spoil == "other_call":
        started = "2026-01-03T09:00:00+02:00"
    elif spoil == "other_model":
        model = "someone/another-whisper"
    elif spoil == "other_language":
        lang = "en"
    elif spoil == "other_audio":
        audio = track([(st + 2, st + 4.5) for st in np.arange(1, 290, 4.0)], 300)
    elif spoil == "bad_segment":
        c["segments"][0]["start"] = "zero"
        json.dump(c, open(p, "w"))
    elif spoil == "missing":
        os.remove(p)
    assert lt.usable(call, "mic", audio, lang, started, model) is None
    if spoil not in ("other_model", "other_language"):
        whisper.calls.clear()
        segs, _ = transcribe.transcribe_with_cache(call, "mic", audio, 0.0, None, started)
        assert whisper.calls[0][0] == pytest.approx(300)


def test_worker_starts_over_when_the_language_vote_changes(call, whisper, monkeypatch):
    bursts = [(st, st + 2.5) for st in np.arange(1, 590, 4.0)]
    audio = track(bursts, 600)
    lt.advance(call, "mic", audio[:150 * SR], STARTED, MODEL, None)
    assert json.load(open(lt.cache_path(call, "mic")))["language"] == "he"
    monkeypatch.setattr(transcribe, "detect_language", lambda a: "en")
    lt.advance(call, "mic", audio[:280 * SR], STARTED, MODEL, None)   # still under twice the first vote: kept
    assert json.load(open(lt.cache_path(call, "mic")))["language"] == "he"
    lt.advance(call, "mic", audio[:420 * SR], STARTED, MODEL, None)   # doubled: voted again, started over
    c = json.load(open(lt.cache_path(call, "mic")))
    assert c["language"] == "en" and c["segments"][0]["start"] < 2


def test_setting_language_is_used_and_not_detected(call, whisper, monkeypatch):
    monkeypatch.setattr(transcribe, "detect_language", lambda a: pytest.fail("detected despite the setting"))
    audio = track([(1, 3)], 200)
    lt.advance(call, "mic", audio, STARTED, MODEL, "en")
    assert json.load(open(lt.cache_path(call, "mic")))["language"] == "en"


def test_nothing_before_a_chunk_is_there(call, whisper):
    assert not lt.advance(call, "mic", track([(1, 3)], lt.CHUNK), STARTED, MODEL, None)
    assert not os.path.exists(lt.cache_path(call, "mic"))


# --- the worker process around it ---

def test_worker_stops_when_the_call_is_over(call):
    import time
    parent, t0 = os.getppid(), time.time()
    assert not lt.finished(call, parent, t0)
    open(os.path.join(call, ".recorded"), "w").close()
    assert lt.finished(call, parent, t0)
    os.remove(os.path.join(call, ".recorded"))
    assert lt.finished(call, parent + 1, t0)            # the app is gone
    assert lt.finished(call, parent, t0 - 9 * 3600)     # far too long
    shutil.rmtree(call)
    assert lt.finished(call, parent, t0)


def test_one_whisper_at_a_time(call, whisper, monkeypatch):
    held = lt.whisper_lock(wait=True)
    try:
        monkeypatch.setattr(transcribe, "to_wav", lambda src, dst: pytest.fail("read while Whisper was busy"))
        assert lt.run_pass(call, STARTED, MODEL, None) is False
    finally:
        os.close(held)


def write_wav(path, audio):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes((np.clip(audio, -1, 1) * 32767).astype(np.int16).tobytes())


def test_run_pass_reads_the_growing_files(call, whisper, monkeypatch):
    shutil.rmtree(os.path.join(call, ".live"))   # the worker makes it
    audio = track([(st, st + 2.5) for st in np.arange(1, 290, 4.0)], 300)
    src = os.path.join(call, "src.wav")
    write_wav(src, audio)
    open(os.path.join(call, "mic.m4a"), "wb").write(box(b"ftyp") + box(b"moov") + box(b"moof") + box(b"mdat", b"a" * 99))
    monkeypatch.setattr(transcribe, "to_wav", lambda s, dst: s.endswith("mic.m4a") and (shutil.copy(src, dst) or True))
    assert lt.run_pass(call, STARTED, MODEL, None)
    # In chunks of at most MAX_CHUNK, until less than a chunk's worth is left for the next pass.
    assert 300 - json.load(open(lt.cache_path(call, "mic")))["covered"] - lt.SAFETY < lt.CHUNK
    assert not os.path.exists(lt.cache_path(call, "system"))
    assert not [f for f in os.listdir(os.path.join(call, ".live")) if f.endswith((".wav", ".m4a"))]


def test_main_uses_the_cache_and_clears_it(call, whisper, monkeypatch):
    """transcribe.py at the end: live part reused, rest transcribed, outputs as before, .live gone."""
    # apart in time, so neither is taken for the other's echo
    mic = track([(st, st + 2.5) for st in np.arange(1, 290, 8.0)], 300)
    system = track([(st, st + 1.5) for st in np.arange(5.5, 290, 8.0)], 300)
    grow(call, "mic", mic)
    grow(call, "system", system)
    meta = json.load(open(os.path.join(call, "meta.json")))
    meta["trackOffsets"] = {"mic": 0.25, "system": 0.0}
    json.dump(meta, open(os.path.join(call, "meta.json"), "w"))
    srcs = {}
    for name, a in (("mic", mic), ("system", system)):
        srcs[name] = os.path.join(call, f"src-{name}.wav")
        write_wav(srcs[name], a)
        open(os.path.join(call, f"{name}.m4a"), "wb").write(b"\0" * 2048)
    monkeypatch.setattr(transcribe, "to_wav",
                        lambda s, dst: shutil.copy(srcs[os.path.basename(s).split(".")[0]], dst) and True)
    whisper.calls.clear()
    monkeypatch.setattr("sys.argv", ["transcribe.py", call])
    transcribe.main()
    assert all(n < 100 for n, _ in whisper.calls), whisper.calls
    t = json.load(open(os.path.join(call, "transcript.json")))
    mics = [s for s in t["segments"] if s["track"] == "mic"]
    assert len(mics) == 37 and abs(mics[0]["start"] - 1.25) < 0.06
    assert len([s for s in t["segments"] if s["track"] == "system"]) == 36
    assert not os.path.exists(os.path.join(call, ".live"))
    assert os.path.exists(os.path.join(call, "transcript.md"))


def box(kind, payload=b""):
    return (8 + len(payload)).to_bytes(4, "big") + kind + payload


def test_only_whole_fragments_are_read(tmp_path):
    """A growing file is read only up to its last whole fragment (moof + mdat)."""
    head = box(b"ftyp", b"M4A ") + box(b"moov", b"x" * 40)
    frag = box(b"moof", b"m" * 20) + box(b"mdat", b"a" * 100)
    src, dst = tmp_path / "mic.m4a", tmp_path / "part.m4a"
    whole = head + frag + frag
    for cut, want in [(len(head) + 10, None), (len(head) + len(frag), len(head) + len(frag)),
                      (len(head) + len(frag) + 5, len(head) + len(frag)),        # inside the next moof's header
                      (len(head) + len(frag) + 40, len(head) + len(frag)),       # moof whole, its mdat not
                      (len(whole), len(whole))]:
        src.write_bytes(whole[:cut])
        assert lt.complete_part(str(src), str(dst)) is (want is not None)
        if want:
            assert dst.read_bytes() == whole[:want]
    # a finished, ordinary file (mdat to the end) is taken whole
    src.write_bytes(head + (0).to_bytes(4, "big") + b"mdat" + b"a" * 50)
    assert lt.complete_part(str(src), str(dst)) and dst.read_bytes() == src.read_bytes()


def test_an_explain_folder_left_by_a_crash_does_not_block_live_transcription(tmp_path, monkeypatch):
    monkeypatch.setattr(lt.cfg, "SUPPORT", str(tmp_path))
    e = tmp_path / "explain" / "abc"
    e.mkdir(parents=True)
    assert lt.explain_running()                       # a fresh one is an Explain that is running
    old = e.stat().st_mtime - lt.EXPLAIN_STALE - 1
    os.utime(e, (old, old))
    assert not lt.explain_running()                   # left behind long ago: ignored


def test_settings_check_flags_a_non_boolean_parallel_filing():
    import cfg
    assert any("parallelFiling" in x for x in cfg.check({"parallelFiling": "false"}))


def test_stop_during_cleanup_still_removes_every_copy(tmp_path, monkeypatch):
    # SIGTERM (the app stopping the live transcription) arrives while the first copy is removed:
    # the second must still go, and the stop happens after.
    import signal
    import threading
    import live_transcribe
    a, b = tmp_path / "mic.m4a", tmp_path / "mic.wav"
    a.write_bytes(b"x"); b.write_bytes(b"y")
    real = os.remove

    def remove(p):
        real(p)
        if p == str(a):   # to this thread: the test runner may have others that don't hold it off
            signal.pthread_kill(threading.get_ident(), signal.SIGTERM)
    monkeypatch.setattr(live_transcribe.os, "remove", remove)
    old = signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        with pytest.raises(SystemExit):
            live_transcribe.remove_copies(str(a), str(b))
    finally:
        signal.signal(signal.SIGTERM, old)
    assert not a.exists() and not b.exists()
