#!/usr/bin/env python3
"""Transcribe a recorded call locally with Whisper (mlx-whisper, Apple silicon).

Usage: transcribe.py <session-dir>

Reads mic.m4a (the Mac owner's side) and system.m4a (everyone else) plus meta.json from the
session folder, writes transcript.md and transcript.json. Nothing leaves the Mac.
"""
import bisect
import contextlib
import dataclasses
import difflib
import json
import os
import re
import shutil
import subprocess
import sys
import time
import wave

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cfg  # noqa: E402
import util  # noqa: E402
import vad  # noqa: E402
import vocab  # noqa: E402

SR = 16000
NO_AUDIO = 3   # exit code: no audio track could be read (trying again can't help)

# whisperModel in settings can name another MLX Whisper model (e.g. one fine-tuned for a language).
MODEL = (os.environ.get("CALLREC_WHISPER_MODEL") or cfg.load().get("whisperModel")
         or "mlx-community/whisper-large-v3-turbo")

_model_ref = None


def model_ref():
    """What to give MLX as the model (model_pins.whisper_ref): the copy on this Mac, at the pinned
    revision for the model we choose. Looked up once a run."""
    global _model_ref
    if _model_ref is None:
        import model_pins
        _model_ref = model_pins.whisper_ref(MODEL)
    return _model_ref


def settings_language():
    """callLanguage in settings: "auto" (default) or a Whisper language code such as "he" or "en"."""
    v = os.environ.get("CALLREC_LANGUAGE") or cfg.load().get("callLanguage") or "auto"
    return None if not isinstance(v, str) or v.strip().lower() in ("", "auto") else v.strip().lower()


VOTE_MIN = 2.0   # s of speech (with the VAD's padding) a window needs to vote: a click or a cough has none


def detect_language(audio):
    """Whisper guesses a track's language from its first 30 seconds, so a call that opens with
    English small talk and then switches to Hebrew came out in English (translated or garbled).
    Vote over up to five 30 s windows spread through the track instead, each counting for as much
    speech as it holds. Only Whisper's language guess is run on them, not a whole transcription."""
    win = 30 * SR
    if audio.size <= win:
        return None
    starts = np.linspace(0, audio.size - win, num=min(5, max(2, audio.size // win)), dtype=int)
    votes = {}
    for st in starts:
        clip = audio[st:st + win]
        if float(np.abs(clip).max()) < 0.01:
            continue
        try:
            regions = vad.speech_regions(clip)
            if regions is None:   # no VAD to tell speech from noise: how much Whisper writes does
                lang, speech = transcribed_language(clip)
            else:
                speech = sum(b - a for a, b in regions)
                lang = guess_language(clip) if speech >= VOTE_MIN else None
        except Exception as e:   # one vote less, never a transcript less
            print(f"language guess skipped: {e!r}")
            continue
        if lang and speech:
            votes[lang] = votes.get(lang, 0) + speech
    return max(votes, key=votes.get) if votes else None


def transcribed_language(clip):
    """(Whisper's language for this clip, how many characters it wrote)."""
    import mlx_whisper
    r = mlx_whisper.transcribe(clip, path_or_hf_repo=model_ref(), language=None, verbose=None,
                               condition_on_previous_text=False, no_speech_threshold=0.6)
    return r.get("language"), sum(len(s["text"].strip()) for s in r.get("segments", []))


def guess_language(clip):
    """Whisper's guess for one 30 s window: the same guess mlx_whisper.transcribe(language=None)
    makes, without the transcription that follows it there."""
    import mlx.core as mx
    from mlx_whisper.audio import N_FRAMES, log_mel_spectrogram, pad_or_trim
    from mlx_whisper.transcribe import ModelHolder
    model = ModelHolder.get_model(model_ref(), mx.float16)
    if not model.is_multilingual:
        return "en"
    mel = pad_or_trim(log_mel_spectrogram(clip, n_mels=model.dims.n_mels), N_FRAMES, axis=-2).astype(mx.float16)
    _, probs = model.detect_language(mel)
    return max(probs, key=probs.get)


def to_wav(src: str, dst: str) -> bool:
    if not os.path.exists(src) or os.path.getsize(src) < 1024:
        return False
    subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", src, dst],
                   check=True, capture_output=True)
    return True


TRACKS = ("mic", "system")


def read_tracks(d: str):
    """The call's tracks as samples, and the names of those that couldn't be read. One damaged
    track (afconvert refuses it) counts as empty: the other side is still worth a transcript."""
    audio, unreadable = {}, []
    for name in TRACKS:
        wav = os.path.join(d, f".{name}.16k.wav")
        try:
            if to_wav(os.path.join(d, f"{name}.m4a"), wav):
                audio[name] = load_wav(wav)
        except (subprocess.CalledProcessError, OSError, EOFError, wave.Error) as e:
            err = getattr(e, "stderr", None)
            err = err.decode(errors="replace") if isinstance(err, bytes) else err
            print(f"{name}.m4a can't be read, left out: {(err or str(e)).strip()[:300]}")
            unreadable.append(name)
        finally:
            if os.path.exists(wav):
                os.remove(wav)
    return audio, unreadable


def load_wav(path: str) -> np.ndarray:
    with wave.open(path, "rb") as w:
        frames = w.readframes(w.getnframes())
    return np.frombuffer(frames, dtype=np.int16).astype(np.float32) / 32768.0


# The names and words of this call (vocab.py), as Whisper's prompt: set by main() and by the live
# transcription, "" for none.
HINT = ""


def set_hint(d):
    """Use this call's names and words (vocab.py) from now on. Best effort: none on any trouble."""
    global HINT
    try:
        HINT = vocab.prompt(vocab.terms(d))
    except Exception as e:
        print(f"name hints skipped: {e}")
        HINT = ""
    return HINT


# How long to rest after each stretch of Whisper's work, as a share of how long that took. 0: never.
# live_transcribe.py sets it, so that during a call the GPU is never kept busy for long at a time.
REST = 0.0
COMPRESSION = 2.4         # a window whose text compresses better than this is a loop to Whisper: tried again...
PLAIN_COMPRESSION = 2.8   # ... except the try without the names, up to this,
PLAIN_LOGPROB = -0.5      # when Whisper is this sure of it
FIRST_RETRY = 0.2     # the temperature of mlx-whisper's second try at a window
REST_MAX = 6.0        # s
pause = time.sleep    # how it rests, given the seconds (live_transcribe.py also lets others use Whisper then)


def looped(text):
    """Whether a text says one phrase (up to 20 words) three or more times in a row, 8 words or more in
    all: Whisper stuck, not someone's "no, no, no"."""
    w = _words(text)
    for n in range(1, 21):
        same = 0   # how many words in a row equal the one n before them
        for a, b in zip(w, w[n:]):
            same = same + 1 if a == b else 0
            if same >= 2 * n and same + n >= 8:
                return True
    return False


@contextlib.contextmanager
def every_window(text="", rest=0.0):
    """Give Whisper `text` as its prompt on every 30-second window (its first try at it), and `rest`
    before each one (see REST). Its own initial_prompt reaches only the first window when condition_on_previous_text is
    off (which it must be: on, Whisper loops on long silences), so each window's empty prompt is
    filled in instead (mlx-whisper 0.4.3, pinned in requirements.txt). Not for threads: each process
    runs one Whisper at a time (and the Mac-wide whisper lock keeps the live and final
    transcriptions apart)."""
    mod = sys.modules.get("mlx_whisper.transcribe")
    orig = getattr(mod, "DecodingOptions", None)
    if text and orig is None:
        print("name hints skipped: this mlx-whisper has no DecodingOptions to give them to")
    if not (text or rest) or orig is None:
        yield
        return
    worked_from = time.monotonic()
    plain = False   # the try now being made is the one again without the names
    whisper = getattr(sys.modules.get("mlx_whisper.whisper"), "Whisper", None)
    decode = getattr(whisper, "decode", None)

    def options(**kw):
        nonlocal worked_from, plain
        if rest and not kw.get("temperature"):   # not before Whisper's second tries at a window
            pause(min(REST_MAX, rest * (time.monotonic() - worked_from)))
            worked_from = time.monotonic()
        again = kw.get("temperature") or 0.0   # over 0: Whisper's second, third... try at a window it was unsure of
        if text and not again and not kw.get("prompt"):
            kw["prompt"] = text
        elif text and again and not decode:
            kw["prompt"] = text   # another mlx-whisper: a good try without them couldn't be kept (decoded)
        plain = bool(text and decode) and again == FIRST_RETRY
        if plain:
            # The names themselves can throw it off (a stretch came out as noise and was dropped, 23 s
            # of a real call): first the same try without them, and none of the later ones has them.
            kw["temperature"] = 0.0
        return orig(**kw)

    def decoded(self, *args, **kw):
        res = decode(self, *args, **kw)
        # Whisper is sure of it and it is only a little repetitive (Hebrew often is, by this measure):
        # speech, which mlx-whisper would throw away for a worse try.
        if (plain and COMPRESSION < res.compression_ratio <= PLAIN_COMPRESSION and res.avg_logprob > PLAIN_LOGPROB
                and not looped(res.text)):
            print(f"kept a window's try without the names (compression {res.compression_ratio:.2f}, "
                  f"logprob {res.avg_logprob:.2f})")
            res = dataclasses.replace(res, compression_ratio=COMPRESSION)
        return res

    mod.DecodingOptions = options
    if text and decode:
        whisper.decode = decoded
    try:
        yield
    finally:
        mod.DecodingOptions = orig
        if text and decode:
            whisper.decode = decode


def run_whisper(audio, language):
    """Whisper on this audio, with the call's names as its prompt. A hint never costs a transcript:
    if Whisper fails with it, it runs again without."""
    import mlx_whisper
    if HINT:
        try:
            with every_window(HINT, REST):
                return _whisper(mlx_whisper, audio, language)
        except Exception as e:
            print(f"transcription with name hints failed ({e!r}); trying again without them")
    with every_window(rest=REST):
        return _whisper(mlx_whisper, audio, language)


def _whisper(mlx_whisper, audio, language):
    return mlx_whisper.transcribe(
        audio,
        path_or_hf_repo=model_ref(),
        language=language,
        task="transcribe",  # never translate: Hebrew stays Hebrew, English terms inside it stay English
        condition_on_previous_text=False,  # stops whisper looping on long silences
        no_speech_threshold=0.6,
        logprob_threshold=-1.0,
        compression_ratio_threshold=COMPRESSION,
        word_timestamps=True,  # segment starts follow the first word, not leading silence
        verbose=None,
    )


FRAME = 0.1            # loudness is measured in frames this long (s)
PAD = 0.5              # a line's loudness counts this much audio either side of it (s)
UNDER_SPEECH = 25.0    # a line whose loudest frame is this far under the track's speech wasn't heard (dB)
STOCK_UNDER = 20.0     # the same for Whisper's stock lines ("Thank you."), which it invents on room noise (dB)
STOCK_QUIET = -45.0    # ...and a stock line whose loudest frame is under this was not said (dBFS)
NEAR_FLOOR = 6.0       # a line no louder than this over the track's noise floor wasn't heard (dB)...
FLOOR_GAP = 20.0       # ...when the floor is this far under the speech (else the "floor" is speech itself)
QUIET = -50.0          # no line whose loudest frame is under this was said (dBFS)


def frame_db(audio):
    """Loudness (dB) of each FRAME-long frame."""
    n = int(audio.size // (FRAME * SR))
    if n == 0:
        return np.zeros(0)
    f = audio[:int(n * FRAME * SR)].reshape(n, -1)
    return 20 * np.log10(np.sqrt((f ** 2).mean(axis=1)) + 1e-9)


def track_levels(audio):
    """(noise floor, speech level) of a track in dB: the 10th and 98th percentile of its frames'
    loudness. None when it is too short to tell."""
    f = frame_db(audio)
    if f.size < 10:
        return None
    return float(np.percentile(f, 10)), float(np.percentile(f, 98))


def unheard(text, start, end, frames, levels):
    """Whisper large-v3-turbo writes "Thank you." (and the odd "So, let's go.") over stretches of
    room noise, and gives them a no-speech probability of 0, so its own thresholds keep them.
    Drop a line when the audio under it is too quiet to hold speech: its loudest frame is far
    under the loud part of the track, barely over the track's noise floor, or near digital silence. `start`/`end` are
    seconds into `frames`' audio; `levels` comes from track_levels() over the whole track."""
    if levels is None or frames is None or frames.size == 0:
        return False
    lo, hi = max(0, int((start - PAD) / FRAME)), int((end + PAD) / FRAME) + 1
    window = frames[lo:hi]
    if window.size == 0:
        return False
    loudest = float(window.max())
    floor, speech = levels
    if loudest < QUIET or loudest < speech - UNDER_SPEECH:
        return True
    if speech - floor >= FLOOR_GAP and loudest < floor + NEAR_FLOOR:
        return True
    return stock(text) and (loudest < speech - STOCK_UNDER or loudest < STOCK_QUIET)


def clean_segments(res, offset=0.0, audio=None, levels=None, speech=None):
    """Whisper's segments, minus its hallucinations and loops, moved by `offset` seconds:
    [{"start", "end", "text", "words": [{"w", "s", "e"}]}]. With `audio` (what Whisper heard) and
    `levels` (track_levels() of the whole track), lines over audio too quiet for speech go too;
    with `speech` (vad.speech_regions() of `audio`), so do lines where the VAD heard no voice."""
    frames = frame_db(audio) if audio is not None and levels is not None else None
    segs = []
    for s in res.get("segments", []):
        text = s["text"].strip()
        if not text:
            continue
        words = s.get("words") or []
        if words:
            s["start"], s["end"] = words[0]["start"], words[-1]["end"]
        # classic whisper hallucinations on near-silence
        if s.get("no_speech_prob", 0) > 0.6 and s.get("avg_logprob", 0) < -0.8:
            continue
        if hallucination(text, s["end"] - s["start"], s.get("no_speech_prob", 0)):
            continue
        if unheard(text, s["start"], s["end"], frames, levels):
            continue
        if not vad.heard(s["start"], s["end"], speech):
            continue
        if stutter(text):
            continue
        seg = trim_loop({"start": s["start"] + offset, "end": s["end"] + offset, "text": text,
                         "words": [{"w": x["word"].strip(), "s": round(x["start"] + offset, 2),
                                    "e": round(x["end"] + offset, 2)} for x in words]})
        if seg is None:
            continue
        segs.append({"start": seg["start"], "end": seg["end"], "text": seg["text"], "words": seg["words"]})
    return drop_repeats(segs)


def drop_repeats(segs, gap=3.0, run=3):
    """Whisper stuck on one stock word across lines: "you", "you", "you"... Drop a run of `run` or
    more lines in a row that are the same stock phrase, each within `gap` seconds of the last."""
    out, i = [], 0
    while i < len(segs):
        key = " ".join(_words(segs[i]["text"]))
        j = i + 1
        while (stock(segs[i]["text"]) and j < len(segs) and " ".join(_words(segs[j]["text"])) == key
               and segs[j]["start"] - segs[j - 1]["end"] <= gap):
            j += 1
        if not stock(segs[i]["text"]) or j - i < run:
            out.extend(segs[i:j])
        i = j
    return out


ALONE = 20.0           # a stock line is alone when its track has no other speech this close to it (s)
AROUND = 10.0          # ...and what is around it is quiet when, this far either side of it (s),
LOUD_AROUND = 1.5      # less than this much audio (s) is louder than STOCK_QUIET (a join chime, a click)


def drop_lone_stock(segs, audio, offset=0.0):
    """A stock line ("Thank you.", "Bye.") standing alone on a track that is otherwise silent
    around it: Whisper writes one over a join chime or a click, at full loudness and with a
    no-speech probability of 0, so no loudness gate on the line itself catches it. Dropped only
    when BOTH hold: no other line of this track (stock lines aside) within ALONE seconds, and
    hardly any sound around it. A "thank you" in the middle of talk has neighbours, and one said
    alone on a live line has the line's own sound around it, so both stay.
    `segs` are one track's lines (times are `offset` + seconds into `audio`)."""
    if audio is None or not segs:
        return segs
    real = [s for s in segs if not stock(s["text"])]
    # Only a near-silent track: one with real talk keeps its short "Thanks." and "Bye.".
    if sum(r["end"] - r["start"] for r in real) > 5.0:
        return segs
    frames = frame_db(audio)
    out = []
    for s in segs:
        if stock(s["text"]) and s["end"] - s["start"] < 3.0 and frames.size and not any(
                r["start"] - s["end"] < ALONE and s["start"] - r["end"] < ALONE for r in real):
            lo, hi = max(0, int((s["start"] - offset - AROUND) / FRAME)), int((s["end"] - offset + AROUND) / FRAME) + 1
            if float((frames[lo:hi] > STOCK_QUIET).sum()) * FRAME < LOUD_AROUND:
                continue
        out.append(s)
    return out


def transcribe_audio(audio, language, offset=0.0, min_seconds=1.0, levels=None):
    """(segments, Whisper's language) for 16 kHz audio; times are offset + seconds into `audio`.
    Nothing for audio under `min_seconds` or silence. `levels` is track_levels() of the whole
    track when `audio` is only part of it (a live chunk, the rest after the live part); by
    default it is measured on `audio` itself."""
    if audio.size < int(min_seconds * SR) or audio.size == 0 or float(np.abs(audio).max()) < 0.003:
        return [], None
    if levels is None:
        levels = track_levels(audio)
    # Where the VAD hears no voice every line would be dropped below: no need to run Whisper on audio
    # without any. (Cutting shorter silences out was tried: with a name hint Whisper then left out
    # some 5% of the words.)
    regions = vad.speech_regions(audio)
    if regions == []:
        return [], language
    res = run_whisper(audio, language)
    if HINT:   # Whisper says its prompt back on near-silence: such a line was never said
        res = {**res, "segments": [s for s in res.get("segments", []) if not vocab.echo(s.get("text"), HINT)]}
    return clean_segments(res, offset, audio, levels, regions), res.get("language")


def label(segs, speaker, track):
    return [{"start": s["start"], "end": s["end"], "speaker": speaker, "track": track, "text": s["text"],
             "words": s["words"]} for s in segs]


def transcribe_track(path: str, offset: float, speaker: str, language):
    audio = load_wav(path)
    if audio.size < SR or float(np.abs(audio).max()) < 0.003:  # under 1 s, or silence
        return [], None
    if language is None:
        language = detect_language(audio)
    segs, lang = transcribe_audio(audio, language, offset)
    return label(segs, speaker, os.path.basename(path).split(".")[1]), lang


def transcribe_with_cache(d, name, audio, offset, language, started):
    """One track of the finished call. What live_transcribe.py already transcribed during the
    call is reused for the part of the track it covers (as long as it is still this recording,
    with the same model and language); only the rest goes through Whisper now. Anything wrong
    with that cache means transcribing the whole track, as before."""
    if audio.size < SR or float(np.abs(audio).max()) < 0.003:  # under 1 s, or silence
        return [], None
    if language is None:
        language = detect_language(audio)
    cached = None
    try:
        import live_transcribe
        cached = live_transcribe.usable(d, name, audio, language, started, MODEL)
    except Exception as e:
        print(f"{name}: live transcript not used ({e})")
    if cached is None:
        return transcribe_audio(audio, language, offset)
    kept, upto = cached
    rest, _ = transcribe_audio(audio[int(round(upto * SR)):], language, offset + upto, min_seconds=0.3,
                               levels=track_levels(audio))
    print(f"{name}: reused the live transcript for {upto:.0f} s of {audio.size / SR:.0f} s "
          f"({len(kept)} segments); transcribed the rest ({len(rest)} segments)")
    return [shift(s, offset) for s in kept] + rest, language


def shift(seg, by):
    return {"start": seg["start"] + by, "end": seg["end"] + by, "text": seg["text"],
            "words": [{"w": w["w"], "s": round(w["s"] + by, 2), "e": round(w["e"] + by, 2)} for w in seg["words"]]}


STOCK = {"thank you", "thanks", "thanks for watching", "so", "you", "bye", "bye bye", "thank you for watching",
         "thank you very much", "thank you so much for watching", "please subscribe", "",
         # Hebrew: Whisper's stock lines on silence ("thanks", "thanks for watching", subtitle credits)
         "תודה", "תודה רבה", "תודה שצפיתם", "תודה על הצפייה", "כתוביות", "תורגם על ידי", "ביי"}


def _words(text):
    return re.findall(r"[\w']+", text.lower())


# Credits Whisper learned from subtitle files: "Subtitles by the Amara.org community".
STOCK_START = re.compile(r"^(subtitles?|captions?|transcri(bed|ption)|translated) (by|provided by|made by)\b")


def stock(text):
    """Whether a line is one of Whisper's stock lines: what it writes when it hears no speech."""
    key = " ".join(_words(text))
    return key in STOCK or bool(STOCK_START.match(key))


def hallucination(text, dur, no_speech):
    """Whisper invents stock phrases on noise. Only drop one when it is short AND Whisper
    itself thought the audio was probably not speech."""
    return stock(text) and dur < 2.5 and no_speech > 0.2


def stutter(text):
    """A short line that is one word over and over ("you you you you", "and and and and"): Whisper
    gets stuck like this on join chimes and crosstalk. trim_loop() handles loops at the end of
    longer lines; this catches whole lines of at least 4 words where one word is 80% of them."""
    w = _words(text)
    if len(w) < 4 or len(w) >= 12:
        return False
    return max(w.count(x) for x in set(w)) >= 0.8 * len(w)


def _norm(w):
    return re.sub(r"[^\w']", "", w.lower())


def trim_loop(seg):
    """Whisper sometimes ends a segment by repeating a short phrase over and over. Cut such a
    loop when it runs to the end of the segment and keep the real speech before it; return
    None if nothing real is left. Works on Whisper's own word list (or the text's words)."""
    words = seg.get("words") or [{"w": w} for w in seg["text"].split()]
    toks = [_norm(w["w"]) for w in words]
    n_all = len(toks)
    if n_all < 12:
        return seg
    for n in range(1, 7):
        gram = toks[n_all - n:]
        reps, i = 1, n_all - 2 * n
        while i >= 0 and toks[i:i + n] == gram:
            reps += 1
            i -= n
        if reps >= 4:
            cut = i + n  # first word of the loop
            if cut < 3:
                return None
            kept = words[:cut]
            out = dict(seg)
            out["text"] = " ".join(w["w"] for w in kept)
            if seg.get("words"):
                out["words"] = kept
                out["end"] = kept[-1]["e"]
            return out
    return seg


def _repeats(words, window):
    """Whether a line's words (normalised) repeat what another track said around it: at least 80%
    of them in runs of 2+ words, or, for a line under 4 words, the whole line in a row while that
    track said little else."""
    if not words or not window:
        return False
    if len(words) >= 4:
        sm = difflib.SequenceMatcher(None, words, window, autojunk=False)
        return sum(b.size for b in sm.get_matching_blocks() if b.size >= 2) / len(words) >= 0.8
    return len(window) <= len(words) + 2 and any(window[k:k + len(words)] == words
                                                 for k in range(len(window) - len(words) + 1))


def word_times(source):
    """A track's words in time order, as (start times, normalised words), for drop_copies()."""
    src = sorted(((w["s"], _norm(w["w"])) for s in source for w in (s.get("words") or [])), key=lambda x: x[0])
    return [t for t, _ in src], [w for _, w in src]


def drop_copies(segs, source, delay=0.0, slack=1.5):
    """`segs` without the lines that repeat what `source` said `delay` seconds earlier (by word
    timestamps, give or take `slack`). `source`: lines, or word_times() of them."""
    times, words = source if isinstance(source, tuple) else word_times(source)
    kept = []
    for m in segs:
        mw = [_norm(w) for w in m["text"].split() if _norm(w)]
        lo, hi = m["start"] - delay - slack, m["end"] - delay + slack
        window = [w for w in words[bisect.bisect_left(times, lo): bisect.bisect_right(times, hi)] if w]
        if not _repeats(mw, window):
            kept.append(m)
    return kept


LEFTOVER_MIN = 3       # words in a row the room's copy didn't have that are kept even while the mic spoke
LEFTOVER_COPY = 5      # words in a row repeating the mic that make a longer line hold the room's copy
LEFTOVER_QUIET = 0.25  # s before a word, shifted by the delay, in which the mic started no word


def shares(seg, source, slack, run=None):
    """Whether a line is also on another track (word_times()) within `slack` s: as a whole (as
    drop_copies() judges it) or LEFTOVER_COPY words in a row (Whisper hears the two copies a
    little differently)."""
    if not drop_copies([seg], source, 0.0, slack):
        return True
    times, said = source
    window = [w for w in said[bisect.bisect_left(times, seg["start"] - slack): bisect.bisect_right(times, seg["end"] + slack)] if w]
    mine = [_norm(w) for w in seg["text"].split() if _norm(w)]
    return any(b.size >= (run or LEFTOVER_COPY)
               for b in difflib.SequenceMatcher(None, mine, window, autojunk=False).get_matching_blocks())


LEFTOVER_TIMING = 0.3  # s: a word of the room's copy comes about `delay` after the mic's (give or take)
LEFTOVER_ECHO = 0.25   # s: words this close to the mic's moment are the loudspeaker's echo, not a copy


def leftover(seg, source, delay, slack, whole=False):
    """What is left of a call-audio line once the room's copy of the mic (`source`, word_times(),
    `delay` s earlier) is taken out: someone else's words that came out in the same line, as
    lines of their own (one per stretch, so a line never spans the room's words); [] when nothing
    is left. A run of words the mic didn't say is someone else's when the mic was quiet at that
    moment (a reply of any length, before, after or between the room's words), or when it is
    LEFTOVER_MIN words or more (someone talking over the room); a word or two Whisper heard
    differently while the mic spoke is neither. Words count as the room's copy only when they come
    about `delay` after the mic's: the same words at about the same moment are the mic hearing
    the call audio (a loudspeaker), and then the call audio's line is the original and stays.
    `whole`: the line wasn't found to be a copy as a whole (under 80% of it repeats): then it is
    taken for one only with LEFTOVER_COPY words in a row from `source`, and is otherwise returned
    as it is. A line without Whisper's word list can't be split: a copy goes, anything else stays."""
    words = seg.get("words") or []
    if not words:
        return [seg] if whole else []
    times, said = source
    i, j = bisect.bisect_left(times, seg["start"] - delay - slack), bisect.bisect_right(times, seg["end"] - delay + slack)
    wt = [(t, w) for t, w in zip(times[i:j], said[i:j]) if w]
    window = [w for _, w in wt]
    mine = [_norm(w["w"]) for w in words]
    blocks = []
    for b in difflib.SequenceMatcher(None, mine, window, autojunk=False).get_matching_blocks():
        if b.size < 2:
            continue
        late = float(np.median([words[b.a + k]["s"] - wt[b.b + k][0] for k in range(b.size)]))
        # Loudspeaker echo sits at the mic's own moment: clearly nearer it than the room's delay,
        # or right at it. Otherwise (Whisper can time the two copies a little differently) it is
        # the room's copy.
        if not ((late < LEFTOVER_ECHO and delay - late > 2 * LEFTOVER_TIMING) or late < min(0.1, delay / 4)):
            blocks.append(b)
    if not blocks or (whole and not any(b.size >= LEFTOVER_COPY for b in blocks)):
        return [seg]                   # not the room's copy: a line of its own
    matched = {k for b in blocks for k in range(b.a, b.a + b.size)}

    def quiet(w):   # no word of the mic's starts while this one was said (give or take)
        lo_t, hi_t = w["s"] - delay - LEFTOVER_QUIET, max(w["s"], w.get("e", w["s"])) - delay
        return bisect.bisect_left(times, lo_t) == bisect.bisect_right(times, hi_t)

    out, run = [], []
    for k, w in enumerate(mine + [None]):
        if w is None or k in matched:
            if run and (len(run) >= LEFTOVER_MIN or all(quiet(words[x]) for x in run)):
                kept = [words[x] for x in range(run[0], run[-1] + 1)]   # with any punctuation between
                piece = dict(seg)
                piece.update(start=kept[0]["s"], end=kept[-1]["e"], text=" ".join(x["w"].strip() for x in kept),
                             words=kept)
                out.append(piece)
            run = []
        elif w:
            run.append(k)
    return out


ECHO_LIKE = 0.8         # two words this alike (difflib ratio, 3+ letters) are one word heard twice
ECHO_NEAR = 0.35        # s: a loudspeaker's echo comes at most this long after the call audio's words
ECHO_EARLY = 0.15       # ... or this little before them (Whisper times the two copies a little differently)


def _alike(a, b):
    return a == b or (min(len(a), len(b)) >= 3 and difflib.SequenceMatcher(None, a, b).ratio() >= ECHO_LIKE)


def _echo_alike(m, times, words, slack=1.5):
    """Whether a mic line is the call audio heard through the owner's loudspeaker, though Whisper
    spelled some words differently on the two tracks (Hebrew above all: עבורי/עבורים, הכל/הכול,
    הכראת/הכרת). Each mic word close to a word the call audio said ±slack s around it counts as
    that word; then the line must repeat it as drop_copies() asks (_repeats), and its matched
    words must sit at the call audio's own moment (ECHO_NEAR), which a reply that echoes the
    guest's words a moment later never does. Needs both tracks' word timestamps."""
    mw = m.get("words") or []
    toks = [(w.get("s"), _norm(w.get("w", ""))) for w in mw]
    toks = [(t, w) for t, w in toks if w and isinstance(t, (int, float))]
    if len(toks) < 4:
        return False      # short lines: only an exact copy goes (drop_copies), real replies stay
    i, j = bisect.bisect_left(times, m["start"] - slack), bisect.bisect_right(times, m["end"] + slack)
    win = [(t, w) for t, w in zip(times[i:j], words[i:j]) if w]
    if not win:
        return False
    mapped = []
    for _, w in toks:
        hit = next((x for _, x in win if x == w), None) or next((x for _, x in win if _alike(w, x)), None)
        mapped.append(hit or w)
    window = [w for _, w in win]
    if not _repeats(mapped, window):
        return False
    sm = difflib.SequenceMatcher(None, mapped, window, autojunk=False)
    lags = [toks[b.a + k][0] - win[b.b + k][0] for b in sm.get_matching_blocks() if b.size >= 2 for k in range(b.size)]
    # The mic hears the loudspeaker just after the call audio, never well before it (that is a
    # meeting room's pattern: drop_doubles() keeps the mic's copy there).
    return bool(lags) and -ECHO_EARLY <= float(np.median(lags)) <= ECHO_NEAR


def drop_echo(mic, system):
    """If the owner is on speakers the mic also hears the other side. Drop a mic segment only
    when at least 80% of its words repeat, in runs of 2+ words, what the call audio said at
    the same moment (by word timestamps). Short lines under 4 words are kept unless they are
    exactly the guest's words at that moment, so real replies said while the guest talks stay.
    A line of 4+ words whose copy Whisper spelled a little differently goes too when its words
    sit at the call audio's own moment (_echo_alike)."""
    kept = drop_copies(mic, system)
    times, words = word_times(system)

    def echo(m):
        try:
            return _echo_alike(m, times, words)
        except Exception:
            return False   # can't tell: the line stays
    return [m for m in kept if not echo(m)]


# In a meeting room that is itself on the call (a Zoom Room, a Meet room), with the owner's laptop
# joined too only so the call gets recorded, the laptop mic hears the room and the room's own feed
# brings the same voices back on the call audio a moment later: every line said in the room is in
# both tracks. Zoom's mute doesn't help, it only stops Zoom sending the mic. Speaker echo is the
# other way round (the call audio first, the mic a few ms later), so which copy is late tells the
# two apart, line by line: the room is the mic first and the call audio ROOM_MIN_LAG s or more later.
ROOM_WINDOW = 5.0      # how far apart (s) the two copies of a room line can be, either way
ROOM_MAX_LAG = 4.0     # the longest room-feed delay looked for (s)
ROOM_MIN_LAG = 0.3     # the call audio must be at least this late for the mic to be the source (s):
                       # above a misaligned track's error (the recorder leaves gaps up to 0.25 s)
ROOM_MIN_LINES = 4     # lines the mic said first, at one delay, before a call counts as from a room
ROOM_SHARE = 0.05      # ... and at least this share of the lines whose delay could be measured
ROOM_STEADY = 0.67     # ... and at least this share of the lines the call audio carried later
ROOM_SPREAD = 0.15     # a room feed's delay is steady: within this much of its neighbours' (s)
ROOM_ALL = 0.85        # ... and at least this share of the mic's longer lines are on the call audio too
ROOM_NEAR = 30.0       # ... judged within this many seconds of the room's lines
ROOM_SAME_WORDS = 3    # ... a line is on the call audio with this many of its words in a row there
ROOM_NEIGHBOURS = 4    # how many timed lines either side say what the delay is at that point
ROOM_FIT = 0.5         # how well the loudness of the two copies must line up for the lag to count
ROOM_PEAK = 0.1        # ... and by how much better than any lag ROOM_APART s away from it
ROOM_APART = 0.25
ROOM_MIN_LINE = 1.5    # lines shorter than this (s) are too short to time on their loudness
HOP = 0.01             # loudness envelope step (s)
FLOOR_DB = -100.0      # loudness of no signal (before a track starts, after it ends)


def _envelope(audio, start, end, offset):
    """The loudness (dB, one value per HOP) of a track between two call times; before the track
    starts and after it ends it is FLOOR_DB."""
    n = int(SR * HOP)
    a = int(round((start - offset) * SR))
    k = int(round((end - start) / HOP))
    out = np.full(max(k, 0), FLOOR_DB)
    # Step j covers samples a + j*n .. a + (j+1)*n: only the steps wholly inside the track.
    lo = min(k, -(a // n)) if a < 0 else 0                 # the first step that starts at 0 or later
    hi = min(k, (len(audio) - n - a) // n + 1)             # one past the last step that ends in it
    if hi > lo:
        x = audio[a + lo * n: a + hi * n].reshape(-1, n)
        out[lo:hi] = 10 * np.log10(np.mean(x * x, axis=1) + 1e-10)
    return out


def _lag(mic_env, sys_env, max_k):
    """The delay (in HOP steps; positive: the call audio is later) at which the call audio's
    loudness best follows the mic's, how well (Pearson), and how well the best lag at least
    ROOM_APART away fits. `sys_env` starts max_k steps before `mic_env` and runs max_k past it."""
    m = (mic_env - mic_env.mean()) / (mic_env.std() + 1e-9)
    n = len(m)
    win = np.lib.stride_tricks.sliding_window_view(sys_env, n)[: 2 * max_k + 1]
    sd = win.std(axis=1)
    r = np.where(sd > 1e-6, (win @ m - win.mean(axis=1) * m.sum()) / (n * np.maximum(sd, 1e-6)), -1.0)
    best = int(np.argmax(r))
    far = np.abs(np.arange(len(r)) - best) * HOP >= ROOM_APART
    side = float(r[far].max()) if far.any() else -1.0
    return best - max_k, float(r[best]), side


def line_lag(m, audio, offsets):
    """How much later (s) the call audio carries this mic line, or None if that can't be told:
    a short line, copies that don't line up, or no clear best delay."""
    if m["end"] - m["start"] < ROOM_MIN_LINE:
        return None
    max_k = int(ROOM_MAX_LAG / HOP)
    me = _envelope(audio["mic"], m["start"] - 0.3, m["end"] + 0.3, float(offsets.get("mic", 0.0)))
    se = _envelope(audio["system"], m["start"] - 0.3 - max_k * HOP, m["start"] - 0.3 - max_k * HOP
                   + (len(me) + 2 * max_k) * HOP, float(offsets.get("system", 0.0)))
    if me.std() < 1e-6 or len(se) < len(me) + 2 * max_k:
        return None
    k, fit, side = _lag(me, se, max_k)
    return k * HOP if fit >= ROOM_FIT and fit - side >= ROOM_PEAK else None


def room_lines(timed):
    """The mic lines a meeting room's feed repeated on the call audio, from (line, delay) for each
    line heard on both tracks; [] when the call isn't from a meeting room. A room feed's delay is
    steady (it may drift slowly over a long call): a line counts when its delay agrees with its
    neighbours' (theirs, not its own). Stray lags on a speaker call scatter and don't add up."""
    late = sorted(((m, lag) for m, lag in timed if lag >= ROOM_MIN_LAG), key=lambda x: x[0]["start"])
    first = []
    for i, (m, lag) in enumerate(late):
        near = [x for _, x in late[max(0, i - ROOM_NEIGHBOURS): i] + late[i + 1: i + ROOM_NEIGHBOURS + 1]]
        if near and abs(lag - float(np.median(near))) <= ROOM_SPREAD:
            first.append((m, lag))
    if (len(first) < ROOM_MIN_LINES or len(first) < ROOM_SHARE * len(timed)
            or len(first) < ROOM_STEADY * len(late)):
        return []
    return first


def drifting(first, timed):
    """Whether the delays look like two tracks drifting apart rather than a room's feed: the
    late lines' delays grow steadily over the call, and the lines before them, timed at smaller
    delays (speaker echo that hadn't yet drifted far enough), lie on the same slope. A room that
    only starts talking late in the call has no such run-up."""
    if len(first) < ROOM_MIN_LINES:
        return False
    t = np.array([m["start"] for m, _ in first])
    lag = np.array([x for _, x in first])
    if np.ptp(t) < 60:
        return False
    slope, at0 = np.polyfit(t, lag, 1)
    if slope <= 0 or slope * np.ptp(t) < ROOM_SPREAD / 2:
        return False
    early = [(m["start"], x) for m, x in timed if m["start"] < t.min() and 0 < x < ROOM_MIN_LAG]
    if len(early) < ROOM_MIN_LINES:
        return False
    return float(np.median([abs(x - (at0 + slope * u)) for u, x in early])) <= ROOM_SPREAD


def _fits_at(m, audio, offsets, lag):
    """Whether the call audio's loudness follows this mic line's at about `lag` s later."""
    if m["end"] - m["start"] < ROOM_MIN_LINE:
        return False
    k = int(ROOM_SPREAD / HOP)
    me = _envelope(audio["mic"], m["start"] - 0.3, m["end"] + 0.3, float(offsets.get("mic", 0.0)))
    start = m["start"] - 0.3 + lag - k * HOP
    se = _envelope(audio["system"], start, start + (len(me) + 2 * k) * HOP, float(offsets.get("system", 0.0)))
    if me.std() < 1e-6 or len(se) < len(me) + 2 * k:
        return False
    return _lag(me, se, k)[1] >= ROOM_FIT


def room_heard_all(mic, first, sys_words, audio, offsets):
    """Whether the mic's longer lines near the room's lines are nearly all on the call audio too.
    In a meeting room everything the mic hears is also in the room's feed, the owner's own lines
    included; on a speaker call the owner's lines are on the mic alone (Zoom doesn't send you your
    own voice back), so tracks misaligned enough to make speaker echo look late aren't a room. A
    line is on the call audio when its words are, or its loudness lines up with the call audio's
    at the room's delay (or at the mic's own moment: the room's loudspeaker), since Whisper can
    hear the two copies quite differently; any other delay proves nothing, as speech starts and
    stops line up somewhere by chance. Judged near the room's lines only: a stretch where the room
    was muted on the call is no evidence either way."""
    lags = sorted((m["start"], lag) for m, lag in first)
    starts = [t for t, _ in lags]

    def nearest(m):
        i = bisect.bisect_left(starts, m["start"])
        return min(lags[max(0, i - 1): i + 1], key=lambda x: abs(x[0] - m["start"]))

    longs = [m for m in mic if m["end"] - m["start"] >= ROOM_MIN_LINE and abs(nearest(m)[0] - m["start"]) <= ROOM_NEAR]
    firsts = {id(m) for m, _ in first}
    on = sum(1 for m in longs if id(m) in firsts or shares(m, sys_words, ROOM_WINDOW, run=ROOM_SAME_WORDS)
             or _fits_at(m, audio, offsets, nearest(m)[1]) or _fits_at(m, audio, offsets, -0.1))
    return on >= ROOM_ALL * len(longs)


def drop_doubles(mic, system, audio, offsets):
    """Each line heard on both tracks, kept once. The usual case is speaker echo: the mic repeats
    the call audio, and the mic's copy goes (drop_echo). In a meeting room that is on the call the
    call audio repeats the mic a moment later: then the call audio's copy goes and the mic's stays,
    where the owner's voice is named and the others are "in the room". Decided line by line on the
    audio, so the mic's echo of the people outside the room (on the room's loudspeaker) still goes.
    A call counts as from a room only when enough lines agree on one steady delay: a stray lag on
    a speaker call changes nothing. Returns (mic, system, in_room); without both tracks' audio
    it is drop_echo() alone."""
    if "mic" not in audio or "system" not in audio or not mic or not system:
        return drop_echo(mic, system), system, False
    sys_words = word_times(system)
    timed = []   # (mic line, how much later the call audio carries it) for lines on both tracks
    for m in mic:
        if not shares(m, sys_words, ROOM_WINDOW):
            continue                                   # not on the call audio at all
        lag = line_lag(m, audio, offsets)
        if lag is not None:
            timed.append((m, lag))
    first = room_lines(timed)
    if not first or drifting(first, timed) or not room_heard_all(mic, first, sys_words, audio, offsets):
        return drop_echo(mic, system), system, False
    # The call audio's copies of the lines the mic said first (by the lag of the nearest one: the
    # delay drifts a little over a long call). Only those: a line whose direction couldn't be
    # told is never what takes a line off the call audio.
    lags = sorted((m["start"], lag) for m, lag in first)
    starts = [t for t, _ in lags]
    src = word_times([m for m, _ in first])
    out = []
    for s in system:
        i = bisect.bisect_left(starts, s["start"])
        near = min(lags[max(0, i - 1): i + 1], key=lambda x: abs(x[0] - s["start"]))
        out += leftover(s, src, near[1], 1.0, whole=bool(drop_copies([s], src, near[1], 1.0)))
    # The rest as usual: the mic's echo of what is still on the call audio goes (the people
    # outside the room on its loudspeaker, and room lines too short to time, whose call-audio
    # copy then stands for them).
    # Room lines too short to time still come back on the call audio at the room's delay: there
    # the mic's copy goes too, so each is kept once (from the call audio).
    firsts = {id(m) for m, _ in first}
    out_words = word_times(out)

    def once(m):
        i = bisect.bisect_left(starts, m["start"])
        lag = min(lags[max(0, i - 1): i + 1], key=lambda x: abs(x[0] - m["start"]))[1]
        return bool(drop_copies([m], out_words)) and bool(drop_copies([m], out_words, -lag, 1.0))

    mic = [m for m in mic if id(m) in firsts or once(m)]
    return mic, out, True


def fmt(t: float) -> str:
    t = int(t)
    h, m, s = t // 3600, (t % 3600) // 60, t % 60
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m:02d}:{s:02d}"


def main():
    d = sys.argv[1]
    meta = json.load(open(os.path.join(d, "meta.json")))
    language = settings_language()
    offsets = meta.get("trackOffsets", {})
    # As written (speakers.py matches the same text), on one line: a line break would split a transcript line.
    me = " ".join(str(meta.get("ownerName") or "").split()) or "Me"
    if set_hint(d):
        print(f"name hints: {HINT}")

    tracks = {}
    langs = {}
    audio, unreadable = read_tracks(d)
    if unreadable and not audio:
        # Its own exit code: trying again can't help (merge_parts.py leaves such a part out at once).
        print("no audio track could be read", file=sys.stderr)
        sys.exit(NO_AUDIO)
    # One Whisper at a time on this Mac: a live transcription of the next call waits for this one.
    import live_transcribe
    lock = live_transcribe.whisper_lock(wait=True)
    for name, speaker in (("mic", me), ("system", "Other side")):
        if name in audio:
            segs, lang = transcribe_with_cache(d, name, audio[name], float(offsets.get(name, 0.0)), language,
                                               meta.get("startedAt"))
            # Whole-track check, after the live part and the rest are back together.
            segs = drop_lone_stock(segs, audio[name], float(offsets.get(name, 0.0)))
            tracks[name] = label(segs, speaker, name)
            langs[name] = lang
        else:
            tracks[name] = []
    os.close(lock)

    # Each line heard on both tracks kept once: the mic's echo of the call audio goes, or, in a
    # meeting room that is itself on the call, the room feed's repeat of the mic. Best effort.
    try:
        mic, tracks["system"], in_room = drop_doubles(tracks.get("mic", []), tracks.get("system", []), audio, offsets)
    except Exception as e:
        print(f"meeting-room check skipped: {e}")
        mic, in_room = drop_echo(tracks.get("mic", []), tracks.get("system", [])), False
    if in_room:
        print("in a meeting room on the call: kept the mic's copy of the room's lines")
    # Who said each line: voice prints for the people at this Mac (the owner and anyone beside
    # them), voice groups for the call audio ("Speaker 1", named later from the video). Best effort:
    # without the speaker model the old labels stay. The voices' numbers go to .voices.json, for
    # speakers.py learn-call once the call is filed.
    try:
        os.remove(os.path.join(d, ".voices.json"))
    except OSError:
        pass
    try:
        import speakers
        heard = {"mic": speakers.label(mic, audio.get("mic"), float(offsets.get("mic", 0.0)), me, room=True,
                                       in_room=in_room),
                 "system": speakers.label(tracks.get("system", []), audio.get("system"),
                                          float(offsets.get("system", 0.0)), me, room=False)}
    except Exception as e:
        heard = None
        print(f"speaker matching skipped: {e}")
        for s in mic:   # keep any label already set; fill only what's missing
            s["speaker"] = f"{me} or someone in the room" if in_room else (s.get("speaker") or me)
        for s in tracks.get("system", []):
            s["speaker"] = s.get("speaker") or "Other side"
    if in_room and heard and (heard.get("mic") or {}).get("only_owner"):
        in_room = False   # one voice on the mic: the far end sent the owner's voice back, no room
    if heard:
        try:
            speakers.save_call_voices(d, heard)
        except Exception as e:
            print(f"voices not saved for learning: {e}")
    allsegs = sorted(mic + tracks.get("system", []), key=lambda s: s["start"])

    # merge consecutive segments from the same speaker into turns
    turns = []
    for s in allsegs:
        if (turns and turns[-1]["speaker"] == s["speaker"] and turns[-1].get("track") == s.get("track")
                and s["start"] - turns[-1]["end"] < 4):
            turns[-1]["text"] += " " + s["text"]
            turns[-1]["end"] = s["end"]
        else:
            turns.append(dict(s))

    out = {"languages": langs, "segments": allsegs, "turns": turns}
    if in_room:
        out["inRoom"] = True
    json.dump(out,
              open(os.path.join(d, "transcript.json"), "w"), ensure_ascii=False, indent=1)
    try:
        os.remove(os.path.join(d, util.LABELS_MD))   # an earlier transcript's, with its names gone too (before the new one: never stale)
    except OSError:
        pass
    with open(os.path.join(d, "transcript.md"), "w") as f:
        f.write(f"# Transcript: {util.meta_title(meta)} ({meta.get('startedAt')})\n\n")
        names = sorted({t["speaker"] for t in turns})
        f.write(f"Speakers: {', '.join(names)}. Names are matched by voice print; \"Speaker in the room\" is an "
                f"unknown voice on {me}'s microphone (someone beside {me}; numbered when there are several); "
                f"\"Speaker N\" is an unknown voice on the call audio (one voice per number); \"Other side\" is "
                f"everyone on the call audio when their voices weren't told apart.\n\n")
        if in_room:
            f.write(f"The voices around {me} were heard twice, on {me}'s microphone and again on the call audio "
                    f"a moment later: {me} most likely sat in a meeting room that was itself on the call. Each such "
                    f"line is kept once, from the microphone. \"Speaker in the room\" is someone there with {me}, "
                    f"who may show on another tile (the meeting room's); \"Speaker N\" is someone joining from "
                    f"elsewhere.\n\n")
        for t in turns:
            f.write(f"[{fmt(t['start'])}] **{t['speaker']}:** {t['text']}\n\n")
    shutil.rmtree(os.path.join(d, ".live"), ignore_errors=True)   # used up; it holds nothing else
    print(f"transcribed {len(turns)} turns, languages={langs}")


if __name__ == "__main__":
    main()
