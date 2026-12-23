"""What keeps transcription light on the Mac: silence isn't given to Whisper (and times still come
out right), the language vote runs no transcription, and during a call Whisper rests between windows."""
import sys
import types

import numpy as np
import pytest

import live_transcribe
import transcribe
import vad

SR = 16000


def result(*segments):
    return {"language": "en", "segments": [
        {"text": "".join(f" {w}" for w, _, _ in ws), "start": ws[0][1], "end": ws[-1][2], "no_speech_prob": 0.0,
         "avg_logprob": -0.2, "words": [{"word": f" {w}", "start": s, "end": e} for w, s, e in ws]} for ws in segments]}


def test_spans_keep_short_silences_and_a_margin():
    spans = transcribe.speech_spans(60 * SR, [(0.1, 3.0), (9.0, 10.0), (20.0, 25.0), (59.0, 60.0)])
    assert [(round(a / SR, 2), round(b / SR, 2)) for a, b in spans] == [(0.0, 11.5), (18.5, 26.5), (57.5, 60.0)]
    assert transcribe.speech_spans(60 * SR, []) == []
    assert transcribe.speech_spans(60 * SR, None) == [(0, 60 * SR)]   # no VAD: everything, as before


def test_times_go_back_to_the_whole_track_and_a_line_never_spans_a_skipped_silence():
    spans = [(10 * SR, 15 * SR), (40 * SR, 45 * SR)]
    out = transcribe.unskip(result([("one", 1.0, 1.5), ("two", 4.5, 4.9), ("three", 5.2, 5.6)],
                                   [("four", 6.0, 6.5)]), spans)["segments"]
    assert [(s["text"], s["start"], s["end"]) for s in out] == [
        (" one two", 11.0, 14.9), (" three", pytest.approx(40.2), pytest.approx(40.6)), (" four", 41.0, 41.5)]


def test_a_word_across_a_join_stays_on_one_side():
    spans = [(0, 5 * SR), (100 * SR, 105 * SR)]
    (s,) = transcribe.unskip(result([("word", 4.0, 5.5)]), spans)["segments"]
    assert (s["start"], s["end"]) == (4.0, 5.0)


def test_segments_without_words_and_times_past_the_end():
    spans = [(10 * SR, 12 * SR)]
    (s,) = transcribe.unskip({"segments": [{"text": "hi", "start": 0.5, "end": 9.0}]}, spans)["segments"]
    assert (s["start"], s["end"]) == (10.5, 12.0)


def test_only_speech_reaches_whisper(monkeypatch):
    audio = np.zeros(120 * SR, dtype=np.float32)
    audio[50 * SR:52 * SR] = 0.5
    seen = []

    def whisper(a, lang):
        seen.append(a.size / SR)
        return result([("Hello", 0.5, 1.0), ("there.", 1.1, 2.0)])
    monkeypatch.setattr(transcribe, "run_whisper", whisper)
    monkeypatch.setattr(vad, "speech_regions", lambda a: [(50.0, 52.0)])
    segs, lang = transcribe.transcribe_audio(audio, "en", offset=1000.0)
    assert seen == [pytest.approx(5.0)] and lang == "en"
    assert [(s["text"], round(s["start"], 1)) for s in segs] == [("Hello there.", 1049.0)]
    monkeypatch.setattr(vad, "speech_regions", lambda a: [])
    assert transcribe.transcribe_audio(audio, "en") == ([], "en") and len(seen) == 1


def test_language_vote_counts_speech_not_windows(monkeypatch):
    audio = np.full(150 * SR, 0.1, dtype=np.float32)
    speech = iter([[(0, 3)], [(0, 3)], [(0, 25)], [], [(0, 1)]])
    guesses = iter(["en", "en", "he"])   # a window without speech, or with a blip, is not guessed at all
    monkeypatch.setattr(vad, "speech_regions", lambda a: next(speech))
    monkeypatch.setattr(transcribe, "guess_language", lambda a: next(guesses))
    assert transcribe.detect_language(audio) == "he"
    assert next(guesses, None) is None


def test_rests_between_windows_only_when_asked(monkeypatch):
    mod = types.ModuleType("mlx_whisper.transcribe")
    mod.DecodingOptions = dict
    monkeypatch.setitem(sys.modules, "mlx_whisper.transcribe", mod)
    clock, slept = [0.0], []
    monkeypatch.setattr(transcribe.time, "monotonic", lambda: clock[0])
    monkeypatch.setattr(transcribe, "pause", slept.append)
    with transcribe.every_window(rest=1.0):
        for work in (0.8, 60.0):
            clock[0] += work
            mod.DecodingOptions(temperature=0.0)
            mod.DecodingOptions(temperature=0.2)   # a second try at the same window: no rest
    assert slept == [0.8, transcribe.REST_MAX]
    assert mod.DecodingOptions is dict
    with transcribe.every_window():
        assert mod.DecodingOptions is dict


def test_whisper_is_free_for_others_during_a_rest(monkeypatch, tmp_path):
    monkeypatch.setattr(live_transcribe.cfg, "SUPPORT", str(tmp_path))
    lock = live_transcribe.whisper_lock(wait=False)
    explaining, took = iter([True, False]), []

    def sleep(seconds):
        other = live_transcribe.whisper_lock(wait=False)
        took.append((seconds, other is not None))
        live_transcribe.os.close(other)
    monkeypatch.setattr(live_transcribe.time, "sleep", sleep)
    monkeypatch.setattr(live_transcribe, "explain_running", lambda: next(explaining))
    live_transcribe.give_way(lock, 2.0)
    assert took == [(2.0, True), (0.5, True)]
    assert live_transcribe.whisper_lock(wait=False) is None   # and it has it again afterwards
    live_transcribe.os.close(lock)


def test_a_rest_ends_the_pass_when_the_call_is_over(monkeypatch, tmp_path):
    monkeypatch.setattr(live_transcribe.cfg, "SUPPORT", str(tmp_path))
    monkeypatch.setattr(live_transcribe.time, "sleep", lambda s: None)
    lock = live_transcribe.whisper_lock(wait=False)
    with pytest.raises(live_transcribe.Stopped):
        live_transcribe.give_way(lock, 1.0, lambda: True)
    live_transcribe.os.close(lock)


def test_without_the_vad_the_vote_counts_what_whisper_writes(monkeypatch):
    audio = np.full(90 * SR, 0.1, dtype=np.float32)
    heard = iter([("en", 0), ("he", 40), ("en", 0)])
    monkeypatch.setattr(vad, "speech_regions", lambda a: None)
    monkeypatch.setattr(transcribe, "transcribed_language", lambda a: next(heard))
    assert transcribe.detect_language(audio) == "he"


def test_a_failed_guess_costs_a_vote_not_the_transcript(monkeypatch):
    def broken(a):
        raise ValueError("no language tokens")
    monkeypatch.setattr(vad, "speech_regions", lambda a: [(0, 20)])
    monkeypatch.setattr(transcribe, "guess_language", broken)
    assert transcribe.detect_language(np.full(90 * SR, 0.1, dtype=np.float32)) is None


def test_an_english_only_model_is_english(monkeypatch):
    model = types.SimpleNamespace(is_multilingual=False)
    for name, attrs in {"mlx": {}, "mlx.core": {"float16": None}, "mlx_whisper": {},
                        "mlx_whisper.audio": {"N_FRAMES": 3000, "log_mel_spectrogram": None, "pad_or_trim": None},
                        "mlx_whisper.transcribe": {"ModelHolder": types.SimpleNamespace(get_model=lambda *a: model)}}.items():
        mod = types.ModuleType(name)
        mod.__dict__.update(attrs)
        monkeypatch.setitem(sys.modules, name, mod)
    sys.modules["mlx"].core = sys.modules["mlx.core"]
    monkeypatch.setattr(transcribe, "model_ref", lambda: "m")
    assert transcribe.guess_language(None) == "en"


def test_a_long_wait_is_worked_off_in_chunks(monkeypatch, tmp_path):
    sizes = []
    monkeypatch.setattr(transcribe, "transcribe_audio",
                        lambda a, lang, **kw: sizes.append(a.size / SR) or ([], lang))
    monkeypatch.setattr(transcribe, "set_hint", lambda d: "")
    (tmp_path / ".live").mkdir()
    audio = np.zeros(800 * SR, dtype=np.float32)
    while live_transcribe.advance(str(tmp_path), "mic", audio, "t", "m", "en"):
        pass
    assert sizes[:3] == [pytest.approx(240, abs=1)] * 3 and sum(sizes) > 670


def test_a_stop_during_a_rest_is_not_taken_for_a_failed_hint(monkeypatch):
    ran = []

    def whisper(*a):
        ran.append(1)
        raise live_transcribe.Stopped
    monkeypatch.setitem(sys.modules, "mlx_whisper", types.ModuleType("mlx_whisper"))
    monkeypatch.setattr(transcribe, "HINT", "Dana Cohen")
    monkeypatch.setattr(transcribe, "_whisper", whisper)
    with pytest.raises(live_transcribe.Stopped):
        transcribe.run_whisper(None, "en")
    assert len(ran) == 1
