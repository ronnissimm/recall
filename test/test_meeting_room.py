"""transcribe.drop_doubles(): a line heard on both tracks is kept once.

Speaker echo (the mic hears the call audio a few ms later) loses the mic's copy, as before. In a
meeting room that is itself on the call (a Zoom Room) with the owner's laptop joined too, muted,
the laptop mic hears the room and the room's feed brings the same voices back on the call audio
a moment later: then the call audio's copy goes and the mic's stays. Synthetic audio: each line
is noise shaped like speech (random syllables), the same shape on both tracks for a copy."""
import numpy as np

import transcribe

SR = transcribe.SR


def speech(seed, dur):
    """Noise switched on and off in syllable-sized pieces: a loudness shape unique to the seed."""
    rng = np.random.default_rng(seed)
    out, t = np.zeros(int(dur * SR), dtype=np.float32), 0
    while t < len(out):
        n = int(rng.uniform(0.08, 0.3) * SR)
        if rng.random() < 0.65:
            out[t:t + n] = rng.normal(0, rng.uniform(0.05, 0.3), len(out[t:t + n]))
        t += n
    return out


def line(start, text, dur=None):
    words = text.split()
    dur = dur or 0.4 * len(words)
    step = dur / len(words)
    return {"start": start, "end": start + dur, "text": text,
            "words": [{"w": w, "s": round(start + i * step, 2), "e": round(start + (i + 1) * step, 2)}
                      for i, w in enumerate(words)]}


TEXTS = ["we can start with the numbers from last quarter", "I think the pilot went better than we hoped",
         "let me share my screen for a second please", "the budget question is still open on our side",
         "can you send the deck after the call today", "we need an answer from legal before friday",
         "remote one says the contract is almost ready", "remote one asks who owns the next step"]


class Call:
    """Two tracks of `length` s and their transcripts, in call time (offsets 0)."""

    def __init__(self, length=120.0):
        self.audio = {"mic": np.random.default_rng(1).normal(0, 1e-4, int(length * SR)).astype(np.float32),
                      "system": np.random.default_rng(2).normal(0, 1e-4, int(length * SR)).astype(np.float32)}
        self.mic, self.system = [], []

    def put(self, track, at, seed, dur, gain=1.0):
        a = int(at * SR)
        clip = (speech(seed, dur) * gain)[: len(self.audio[track]) - a]   # a line can run off the end
        self.audio[track][a:a + len(clip)] += clip

    def room_line(self, at, text, seed, delay, heard_as=None):
        """Said in the room: on the mic at `at`, on the call audio `delay` s later."""
        ln = line(at, text)
        dur = ln["end"] - ln["start"]
        self.put("mic", at, seed, dur)
        self.put("system", at + delay, seed, dur, gain=0.6)
        self.mic.append(ln)
        self.system.append(line(at + delay, heard_as or text, dur))

    def remote_line(self, at, text, seed, echo=None):
        """Said by someone joining from elsewhere: on the call audio; with `echo`, on the mic too
        (a loudspeaker) that many seconds later."""
        ln = line(at, text)
        dur = ln["end"] - ln["start"]
        self.put("system", at, seed, dur)
        self.system.append(ln)
        if echo is not None:
            self.put("mic", at + echo, seed, dur, gain=0.3)
            self.mic.append(line(at + echo, text, dur))

    def run(self):
        return transcribe.drop_doubles(sorted(self.mic, key=lambda s: s["start"]),
                                       sorted(self.system, key=lambda s: s["start"]), self.audio, {})


def texts(segs):
    return sorted(s["text"] for s in segs)


def test_in_a_meeting_room_the_call_audio_copy_goes_and_the_mic_copy_stays():
    c = Call()
    for i in range(5):
        c.room_line(5 + 12 * i, TEXTS[i], seed=10 + i, delay=0.6)
    mic, system, in_room = c.run()
    assert in_room
    assert texts(mic) == sorted(TEXTS[:5]) and system == []


def test_a_long_room_feed_delay_is_found_too():
    c = Call()
    for i in range(4):
        c.room_line(6 + 15 * i, TEXTS[i], seed=20 + i, delay=2.6)
    mic, system, in_room = c.run()
    assert in_room and texts(mic) == sorted(TEXTS[:4]) and system == []


def test_speaker_echo_still_loses_the_mic_copy():
    c = Call()
    for i in range(5):
        c.remote_line(5 + 12 * i, TEXTS[i], seed=30 + i, echo=0.04)
    c.mic.append(line(100, "my own answer that nobody else said"))
    c.put("mic", 100, 99, 2.8)
    mic, system, in_room = c.run()
    assert not in_room
    assert texts(system) == sorted(TEXTS[:5]) and texts(mic) == ["my own answer that nobody else said"]


def test_in_a_room_the_remote_people_on_the_loudspeaker_stay_on_the_call_audio():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=40 + i, delay=0.7)
    c.remote_line(60, TEXTS[6], seed=50, echo=0.05)
    c.remote_line(75, TEXTS[7], seed=51, echo=0.05)
    mic, system, in_room = c.run()
    assert in_room
    assert texts(mic) == sorted(TEXTS[:4]) and texts(system) == sorted(TEXTS[6:8])


def test_a_room_line_whisper_heard_a_little_differently_still_goes():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=60 + i, delay=0.5,
                    heard_as=("so " + TEXTS[i]) if i == 2 else None)
    mic, system, in_room = c.run()
    assert in_room and system == []


def test_a_room_line_split_in_two_on_the_call_audio_still_goes():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=70 + i, delay=0.5)
    # The call audio's copy of the last line came out as two lines.
    last = c.system.pop()
    words = last["words"]
    half = len(words) // 2
    for part in (words[:half], words[half:]):
        c.system.append({"start": part[0]["s"], "end": part[-1]["e"], "text": " ".join(w["w"] for w in part),
                         "words": part})
    mic, system, in_room = c.run()
    assert in_room and system == []


def test_a_few_repeated_lines_are_not_a_meeting_room():
    c = Call()
    for i in range(3):                          # fewer than ROOM_MIN_LINES
        c.room_line(5 + 12 * i, TEXTS[i], seed=80 + i, delay=0.6)
    c.remote_line(50, TEXTS[6], seed=90)
    mic, system, in_room = c.run()
    assert not in_room
    assert len(system) == 4                     # nothing taken from the call audio


def test_without_both_tracks_audio_it_is_drop_echo():
    mic = [line(5, TEXTS[0])]
    system = [line(5.02, TEXTS[0])]
    assert transcribe.drop_doubles(mic, system, {"system": np.zeros(SR)}, {}) == ([], system, False)
    assert transcribe.drop_doubles(mic, [], {}, {}) == (mic, [], False)


def test_a_headphones_call_is_left_alone():
    c = Call()
    for i in range(3):
        c.remote_line(5 + 12 * i, TEXTS[i], seed=100 + i)
    for i in range(3):
        c.mic.append(line(10 + 12 * i, TEXTS[3 + i]))
        c.put("mic", 10 + 12 * i, 110 + i, 3.0)
    mic, system, in_room = c.run()
    assert not in_room and len(mic) == 3 and len(system) == 3


def test_lines_at_the_very_start_and_end_of_the_tracks_do_not_break_it():
    c = Call(length=30.0)
    c.room_line(0.0, TEXTS[0], seed=120, delay=0.5)
    for i in range(1, 4):
        c.room_line(4 + 5 * i, TEXTS[i], seed=120 + i, delay=0.5)
    c.room_line(26.0, TEXTS[4], seed=125, delay=0.5)
    mic, system, in_room = c.run()
    assert in_room and texts(mic) == sorted(TEXTS[:5])
    assert system == []          # the edges of the tracks count as silence, so those lines are timed too


def test_a_line_whose_delay_is_off_is_kept_once_from_the_call_audio():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=190 + i, delay=0.6)
    c.room_line(70, TEXTS[4], seed=195, delay=0.2)      # not the room feed's steady delay
    mic, system, in_room = c.run()
    assert in_room and texts(mic) == sorted(TEXTS[:4]) and texts(system) == [TEXTS[4]]


def test_track_offsets_are_used():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=130 + i, delay=0.6)
    # The call audio started 1.5 s into the call: its samples move 1.5 s earlier in the file.
    c.audio["system"] = np.concatenate([c.audio["system"][int(1.5 * SR):], np.zeros(int(1.5 * SR), np.float32)])
    mic, system, in_room = transcribe.drop_doubles(c.mic, c.system, c.audio, {"system": 1.5})
    assert in_room and system == []


def test_a_noisy_room_feed_is_still_recognised():
    c = Call()
    for i in range(5):
        c.room_line(5 + 12 * i, TEXTS[i], seed=140 + i, delay=0.9)
    # The room's feed is quieter and noisier than the laptop mic (another mic, a codec, the network).
    c.audio["system"] = c.audio["system"] * 0.3 + np.random.default_rng(3).normal(0, 0.02, len(c.audio["system"])).astype(np.float32)
    mic, system, in_room = c.run()
    assert in_room and texts(mic) == sorted(TEXTS[:5]) and system == []


def test_a_real_reply_that_repeats_the_room_is_kept_when_it_is_not_a_copy():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=150 + i, delay=0.6)
    # Someone remote reads back what was said in the room, much later: not the room feed's copy.
    c.remote_line(5 + 12 * 1 + 20, TEXTS[1], seed=160)
    mic, system, in_room = c.run()
    assert in_room and texts(system) == [TEXTS[1]]


def test_the_transcript_says_the_call_was_from_a_meeting_room(tmp_path, monkeypatch):
    import json
    import os

    import live_transcribe
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=170 + i, delay=0.6)
    c.remote_line(60, TEXTS[6], seed=180)
    (tmp_path / "meta.json").write_text(json.dumps({"ownerName": "Alex", "trackOffsets": {"mic": 0, "system": 0}}))
    monkeypatch.setattr(transcribe.sys, "argv", ["transcribe.py", str(tmp_path)])
    monkeypatch.setattr(transcribe, "read_tracks", lambda d: (c.audio, []))
    segs = {"mic": c.mic, "system": c.system}
    monkeypatch.setattr(transcribe, "transcribe_with_cache", lambda d, name, *a: ([dict(s) for s in segs[name]], "en"))
    monkeypatch.setattr(transcribe, "drop_lone_stock", lambda s, *a: s)
    # Voices aren't what this test is about: without this, a Mac with the voice model installed
    # matches the made-up room voices as one and decides the mic heard only the owner.
    import speakers

    def no_voices(*a, **k):
        raise RuntimeError("voice matching is not part of this test")
    monkeypatch.setattr(speakers, "label", no_voices)
    monkeypatch.setattr(live_transcribe, "whisper_lock", lambda wait: os.open(str(tmp_path / ".lock"), os.O_CREAT | os.O_RDWR))
    transcribe.main()
    out = json.loads((tmp_path / "transcript.json").read_text())
    assert out["inRoom"] is True
    said = sorted(s["text"] for s in out["segments"])
    assert said == sorted(TEXTS[:4] + [TEXTS[6]])                     # each line once
    assert "most likely sat in a meeting room that was itself on the call" in (tmp_path / "transcript.md").read_text()


def test_a_long_speaker_call_with_reverb_and_crosstalk_is_not_a_meeting_room():
    """Speaker echo through a real room: reverb, noise, and the owner talking over the guest. Stray
    lags on a few of many lines must not make it a meeting-room call."""
    length, n = 1500.0, 150
    c = Call(length)
    rng = np.random.default_rng(7)
    words = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike".split()
    for i in range(n):
        at = 3 + i * 9.8
        text = " ".join(rng.choice(words, 8))
        c.remote_line(at, text, seed=1000 + i, echo=0.03)
        if i % 3 == 0:                                       # the owner talks over the guest
            c.put("mic", at + 0.5, 5000 + i, 2.0, gain=0.8)
    room = np.exp(-np.arange(int(0.3 * SR)) / (0.06 * SR)) * rng.normal(0, 1, int(0.3 * SR))
    x = c.audio["mic"]
    size = 1 << int(np.ceil(np.log2(len(x) + len(room))))
    wet = np.fft.irfft(np.fft.rfft(x, size) * np.fft.rfft(room / np.abs(room).sum() * 8, size), size)[: len(x)]
    c.audio["mic"] = (wet + rng.normal(0, 0.01, len(x))).astype(np.float32)
    mic, system, in_room = c.run()
    assert not in_room and mic == [] and len(system) == n


def test_a_long_call_is_quick():
    import time
    length, n = 3600.0, 400
    c = Call(length)
    for i in range(n):
        c.room_line(4 + i * 8.9, TEXTS[i % 6] + f" number {i}", seed=2000 + i, delay=0.7)
    t = time.time()
    mic, system, in_room = c.run()
    assert in_room and len(mic) == n and system == []
    assert time.time() - t < 20


def test_an_early_line_with_a_real_track_offset_is_timed():
    # Real offsets aren't whole envelope steps: a line near the call audio's start used to raise.
    c = Call()
    for i, at in enumerate((2.0, 14, 26, 38)):
        c.room_line(at, TEXTS[i], seed=210 + i, delay=0.6)
    off = 0.137
    c.audio["system"] = np.concatenate([c.audio["system"][int(off * SR):], np.zeros(int(off * SR), np.float32)])
    for o in (0.137, 0.0031, 3.9):
        env = transcribe._envelope(c.audio["system"], 0.5, 3.0, o)
        assert len(env) == 250
    mic, system, in_room = transcribe.drop_doubles(c.mic, c.system, c.audio, {"system": off})
    assert in_room and system == [] and texts(mic) == sorted(TEXTS[:4])


def test_envelope_matches_a_plain_loop():
    rng = np.random.default_rng(5)
    audio = rng.normal(0, 0.1, SR * 3).astype(np.float32)
    n = int(SR * transcribe.HOP)
    for _ in range(300):
        start, dur, off = rng.uniform(-2, 4), rng.uniform(0.5, 2), rng.uniform(-1, 1)
        env = transcribe._envelope(audio, start, start + dur, off)
        a = int(round((start - off) * SR))
        for j in range(0, len(env), 17):
            lo = a + j * n
            want = (10 * np.log10(np.mean(audio[lo:lo + n] ** 2) + 1e-10)
                    if lo >= 0 and lo + n <= len(audio) else transcribe.FLOOR_DB)
            assert abs(env[j] - want) < 1e-6


def test_a_room_delay_that_drifts_over_the_call_is_followed():
    c = Call(length=520)
    for i in range(40):
        c.room_line(4 + 12.5 * i, TEXTS[i % 6] + f" part {i}", seed=300 + i, delay=2.0 + i / 40)
    mic, system, in_room = c.run()
    assert in_room and system == [] and len(mic) == 40


def test_a_room_call_where_the_remote_people_talk_most_is_still_found():
    c = Call(length=260)
    for i in range(13):
        c.remote_line(4 + 15 * i, TEXTS[6 + i % 2] + f" point {i}", seed=400 + i, echo=0.04)
    for i in range(4):
        c.room_line(11 + 60 * i, TEXTS[i], seed=450 + i, delay=2.6)
    mic, system, in_room = c.run()
    assert in_room
    assert texts(mic) == sorted(TEXTS[:4]) and len(system) == 13


def test_someone_elses_words_merged_into_the_rooms_copy_are_kept():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=500 + i, delay=0.6)
    s = c.system[-1]
    extra = [{"w": w, "s": s["end"] + 0.4 * k, "e": s["end"] + 0.4 * (k + 1)}
             for k, w in enumerate(["no", "wait", "sorry"])]
    s["words"] = s["words"] + extra
    s["text"] += " no wait sorry"
    s["end"] = extra[-1]["e"]
    mic, system, in_room = c.run()
    assert in_room and [x["text"] for x in system] == ["no wait sorry"]
    assert system[0]["start"] == extra[0]["s"]


def test_a_short_remote_line_near_the_rooms_words_is_left_alone():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=530 + i, delay=0.6)
    said = "yes start with the numbers and then pricing"   # 4 of the room's words in a row, no more
    c.system.append(line(c.system[0]["end"] + 0.1, said))     # right after the copy, within its slack
    mic, system, in_room = c.run()
    assert in_room and texts(system) == [said]


def test_two_words_heard_differently_on_the_room_feed_are_not_kept_as_a_line():
    c = Call()
    for i in range(5):
        c.room_line(5 + 12 * i, TEXTS[i], seed=520 + i, delay=0.6)
    s = c.system[3]                     # "... on our side" heard as "... on hour site"
    for w, new in zip(s["words"][-2:], ["hour", "site"]):
        w["w"] = new
    s["text"] = " ".join(w["w"] for w in s["words"])
    mic, system, in_room = c.run()
    assert in_room and system == []


def test_stray_late_lags_on_a_speaker_call_are_not_a_room():
    """A few speaker-echo lines timed wrongly, at scattered delays, on a long call: almost never a
    meeting room (and when one is, no line is lost, only its label changes)."""
    rng = np.random.default_rng(11)
    false = 0
    for trial in range(1000):
        n_late = int(rng.integers(3, 13))
        timed = [({"start": float(t)}, float(lag)) for t, lag in
                 zip(sorted(rng.uniform(0, 3000, n_late)), rng.uniform(0.15, 1.5, n_late))]
        timed += [({"start": float(t)}, -0.03) for t in rng.uniform(0, 3000, 60)]
        false += bool(transcribe.room_lines(timed))
    assert false < 20


def _merge(c, parts):
    """One call-audio line made of the given lines (in time order), as Whisper sometimes writes it."""
    words = [w for p in parts for w in p["words"]]
    return {"start": parts[0]["start"], "end": parts[-1]["end"], "text": " ".join(p["text"] for p in parts),
            "words": words}


def test_a_line_without_words_is_never_lost():
    c = Call()
    for i in range(5):
        c.room_line(5 + 12 * i, TEXTS[i], seed=700 + i, delay=0.6)
    c.system.append({"start": 70.0, "end": 72.0, "text": "a remote line with no word list", "words": []})
    c.system[0]["words"] = []          # the room's copy of a line, without its word list: can't be
    mic, system, in_room = c.run()     # matched, so it stays (twice, never lost)
    assert in_room and "a remote line with no word list" in texts(system)
    assert TEXTS[0] in texts(mic) and all(TEXTS[i] not in texts(system) for i in range(1, 5))


def test_someone_elses_words_between_two_room_copies_are_kept():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=710 + i, delay=0.6)
    a, b = c.system[1], c.system[2]
    mid = line(a["end"] + 0.5, "hang on what about the rollout plan")
    c.system[1:3] = [_merge(c, [a, mid, b])]
    mic, system, in_room = c.run()
    assert in_room and texts(system) == ["hang on what about the rollout plan"]


def test_a_short_reply_right_after_the_rooms_copy_is_kept():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=720 + i, delay=0.6)
    s = c.system[3]
    c.system[3] = _merge(c, [s, line(s["end"] + 0.6, "yes please")])
    mic, system, in_room = c.run()
    assert in_room and texts(system) == ["yes please"]


def test_explain_does_not_put_the_rooms_lines_in_the_owners_mouth(tmp_path, monkeypatch):
    import explain
    import transcribe as t
    c = Call(length=60)
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=600 + i, delay=0.6)
    segs = {"mic": c.mic, "system": c.system}
    for name in segs:
        (tmp_path / f"{name}.wav").write_bytes(b"")
    monkeypatch.setattr(t, "transcribe_track", lambda p, off, speaker, lang: (
        [dict(s, speaker=speaker) for s in segs["mic" if p.endswith("mic.wav") else "system"]], "en"))
    monkeypatch.setattr(t, "load_wav", lambda p: c.audio["mic" if p.endswith("mic.wav") else "system"])
    lines = explain.transcribe(str(tmp_path), "Alex")
    assert lines and all(not l.startswith("Alex:") for l in lines)
    assert sum(l.count(TEXTS[0]) for l in lines) == 1


def test_short_room_lines_are_kept_once_with_a_long_room_delay():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=800 + i, delay=2.6)
    for at, said in ((54.0, "yes"), (60.0, "okay sounds good")):   # too short to time
        c.room_line(at, said, seed=int(at), delay=2.6)
    mic, system, in_room = c.run()
    assert in_room
    everything = texts(mic) + texts(system)
    assert everything.count("yes") == 1 and everything.count("okay sounds good") == 1


def test_a_one_word_reply_right_after_the_rooms_copy_is_kept():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=820 + i, delay=0.6)
    s = c.system[3]
    c.system[3] = _merge(c, [s, line(s["end"], "okay")])
    mic, system, in_room = c.run()
    assert in_room and texts(system) == ["okay"]


def test_a_speaker_call_whose_tracks_drifted_apart_is_not_a_room():
    """The call audio running 0.4 s late against the mic makes speaker echo look like a room feed;
    but the owner's own lines are on the mic alone, which never happens in a meeting room."""
    c = Call(length=200)
    for i in range(10):
        c.remote_line(4 + 18 * i, TEXTS[i % 8] + f" item {i}", seed=900 + i, echo=-0.4)
        c.mic.append(line(13 + 18 * i, f"my own answer number {i} about the plan"))
        c.put("mic", 13 + 18 * i, 950 + i, 3.2)
    mic, system, in_room = c.run()
    assert not in_room and len(system) == 10


def test_the_rooms_loudspeaker_echo_merged_into_a_room_line_does_not_delete_the_remote_line():
    c = Call()
    for i in range(5):
        c.room_line(5 + 12 * i, TEXTS[i], seed=960 + i, delay=0.8)
    # Whisper wrote the last room line and the loudspeaker's echo of a remote reply as one mic line.
    reply = line(c.mic[3]["end"] + 0.3, "remote one says yes we can do that")
    c.remote_line(reply["start"], reply["text"], seed=970)
    c.mic[3] = _merge(c, [c.mic[3], reply])
    mic, system, in_room = c.run()
    assert in_room and "remote one says yes we can do that" in texts(system)


def test_someone_elses_words_either_side_of_the_rooms_copy_are_two_lines():
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=980 + i, delay=0.6)
    s = c.system[2]
    before = line(s["start"] - 1.6, "okay go ahead")
    after = line(s["end"] + 0.3, "that sounds right to me")
    c.system[2] = _merge(c, [before, s, after])
    mic, system, in_room = c.run()
    assert in_room and texts(system) == sorted(["okay go ahead", "that sounds right to me"])
    for x in system:            # neither spans the room's words
        assert x["end"] - x["start"] < 2.5


def test_without_the_speaker_model_room_lines_are_not_all_the_owners(tmp_path, monkeypatch):
    import json
    import os
    import sys

    import live_transcribe
    c = Call()
    for i in range(4):
        c.room_line(5 + 12 * i, TEXTS[i], seed=990 + i, delay=0.6)
    (tmp_path / "meta.json").write_text(json.dumps({"ownerName": "Alex", "trackOffsets": {"mic": 0, "system": 0}}))
    monkeypatch.setattr(transcribe.sys, "argv", ["transcribe.py", str(tmp_path)])
    monkeypatch.setattr(transcribe, "read_tracks", lambda d: (c.audio, []))
    segs = {"mic": c.mic, "system": c.system}
    monkeypatch.setattr(transcribe, "transcribe_with_cache", lambda d, name, *a: ([dict(s) for s in segs[name]], "en"))
    monkeypatch.setattr(transcribe, "drop_lone_stock", lambda s, *a: s)
    monkeypatch.setattr(live_transcribe, "whisper_lock", lambda wait: os.open(str(tmp_path / ".lock"), os.O_CREAT | os.O_RDWR))
    monkeypatch.setitem(sys.modules, "speakers", None)          # the speaker model can't load
    transcribe.main()
    out = json.loads((tmp_path / "transcript.json").read_text())
    assert out["inRoom"] and {s["speaker"] for s in out["segments"]} == {"Alex or someone in the room"}


def test_delays_growing_from_nothing_are_tracks_drifting_apart():
    drift = [({"start": float(t)}, 0.004 * t / 10) for t in range(20, 1200, 20)]   # 0 -> 0.48 s
    late = [(m, lag) for m, lag in drift if lag >= transcribe.ROOM_MIN_LAG]
    assert transcribe.drifting(late, drift)
    # A room that starts talking 20 minutes in, its delay creeping up: no run-up, not drift.
    echo = [({"start": float(t)}, -0.03) for t in range(20, 1200, 40)]
    room = [({"start": float(t)}, 0.35 + 0.0002 * (t - 1200)) for t in range(1200, 2400, 20)]
    assert not transcribe.drifting(room, echo + room)
    flat = [({"start": float(t)}, 0.8) for t in range(0, 1200, 20)]
    assert not transcribe.drifting(flat, flat)


def test_a_room_line_whose_words_are_timed_a_little_differently_is_still_one_copy():
    c = Call()
    for i in range(5):
        c.room_line(5 + 12 * i, TEXTS[i], seed=1100 + i, delay=0.8)
    for s, skew in zip(c.system, (-0.5, 0.45, -0.3, 0.5, -0.45)):   # Whisper's word times, per line
        for w in s["words"]:
            w["s"] = round(w["s"] + skew, 2)
            w["e"] = round(w["e"] + skew, 2)
    mic, system, in_room = c.run()
    assert in_room and system == []


def test_a_short_room_delay_with_words_timed_early_is_still_one_copy():
    c = Call()
    for i in range(5):
        c.room_line(5 + 12 * i, TEXTS[i], seed=1200 + i, delay=0.5)
    for s in c.system:                      # Whisper timed the call audio's words 0.35 s early
        for w in s["words"]:
            w["s"] = round(w["s"] - 0.35, 2)
            w["e"] = round(w["e"] - 0.35, 2)
    mic, system, in_room = c.run()
    assert in_room and system == [] and len(mic) == 5


# ---------------------------------------------------------------- echo spelled differently (seen on a live run)

def test_echo_whisper_spelled_differently_goes():
    """A Hebrew call on laptop speakers: the mic's copy of the guest's lines stayed as "Speaker in
    the room", as Whisper spelled a few words differently on each track (עבורי/עבורים, הכל/הכול)."""
    system = [line(46.0, "כן כשהקרת אותה כבר למדע דואלינגו בעברית"),
              line(51.2, "היא הייתה לפרקים יותר דתייה ממני יותר הכול ממני")]
    mic = [line(46.05, "כן כשהקראת אותה כבר למדת דואלינגו בעברית"),
           line(51.28, "היא הייתה לפרקים יותר דעתייה ממני יותר הכל ממני")]
    assert transcribe.drop_echo(mic, system) == []


def test_a_reply_that_repeats_the_guest_later_stays():
    """The owner saying the guest's words back a moment later is not echo: it isn't at the call
    audio's own moment, though within drop_copies' slack."""
    system = [line(10.0, "we land in warsaw on the twentieth of december")]
    mic = [line(11.2, "we land in warszawa on the twentieth of decembre")]
    assert transcribe.drop_echo(mic, system) == mic


def test_short_or_different_lines_stay():
    system = [line(5.0, "how are the kids doing these days")]
    mic = [line(5.05, "sorry what"), line(5.1, "fine thanks they are great and busy")]
    assert transcribe.drop_echo(mic, system) == mic
