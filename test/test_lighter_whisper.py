"""What keeps transcription light on the Mac: audio without a voice isn't given to Whisper, the language vote runs no transcription, and during a call Whisper rests between windows."""
import dataclasses
import sys
import types

import numpy as np
import pytest

import live_transcribe
import transcribe
import vad

SR = 16000


def test_audio_without_a_voice_never_reaches_whisper_the_rest_does_whole(monkeypatch):
    audio = np.zeros(120 * SR, dtype=np.float32)
    audio[50 * SR:52 * SR] = 0.5
    seen = []

    def whisper(a, lang):
        seen.append(a.size / SR)
        return {"language": lang, "segments": []}
    monkeypatch.setattr(transcribe, "run_whisper", whisper)
    monkeypatch.setattr(vad, "speech_regions", lambda a: [])
    assert transcribe.transcribe_audio(audio, "en") == ([], "en") and seen == []
    for regions in ([(50.0, 52.0)], None):   # None: no VAD to tell
        monkeypatch.setattr(vad, "speech_regions", lambda a: regions)
        transcribe.transcribe_audio(audio, "en")
    assert seen == [120.0, 120.0]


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


def test_a_window_whisper_is_unsure_of_is_tried_again_without_the_names(monkeypatch):
    mod = types.ModuleType("mlx_whisper.transcribe")
    mod.DecodingOptions = dict
    model = types.ModuleType("mlx_whisper.whisper")
    model.Whisper = type("Whisper", (), {"decode": lambda self, options: None})
    monkeypatch.setitem(sys.modules, "mlx_whisper.transcribe", mod)
    monkeypatch.setitem(sys.modules, "mlx_whisper.whisper", model)
    with transcribe.every_window("Dana Cohen"):
        tries = [mod.DecodingOptions(temperature=t, prompt=[]) for t in (0.0, 0.2, 0.4, 1.0, 0.0)]
    assert [(t["temperature"], t["prompt"]) for t in tries] == [
        (0.0, "Dana Cohen"), (0.0, []), (0.4, []), (1.0, []), (0.0, "Dana Cohen")]
    with transcribe.every_window(rest=1.0):   # no names: the tries stay Whisper's own
        assert mod.DecodingOptions(temperature=0.2)["temperature"] == 0.2


@dataclasses.dataclass(frozen=True)
class Decoded:
    compression_ratio: float
    avg_logprob: float
    text: str = "one thing and then another"


def test_a_good_try_without_the_names_is_not_thrown_away_as_a_loop(monkeypatch):
    """The real case: with the names one bad word, without them good text at compression 2.6."""
    class Whisper:
        def decode(self, options):
            return self.result
    mod, model = types.ModuleType("mlx_whisper.transcribe"), types.ModuleType("mlx_whisper.whisper")
    mod.DecodingOptions, model.Whisper = dict, Whisper
    monkeypatch.setitem(sys.modules, "mlx_whisper.transcribe", mod)
    monkeypatch.setitem(sys.modules, "mlx_whisper.whisper", model)
    real, w = Whisper.decode, Whisper()

    def accepted(temperature, ratio, logprob, text="one thing and then another"):
        w.result = Decoded(ratio, logprob, text)
        return w.decode(mod.DecodingOptions(temperature=temperature)).compression_ratio <= transcribe.COMPRESSION
    with transcribe.every_window("Dana Cohen"):
        assert accepted(0.2, 2.6, -0.22)
        assert not accepted(0.2, 3.5, -0.1)    # a real loop
        assert not accepted(0.2, 2.6, -0.1, "So we agreed. " + "I think so. " * 10)
        assert not accepted(0.2, 2.6, -0.8)    # Whisper isn't sure
        assert not accepted(0.0, 2.6, -0.22)   # with the names
        assert not accepted(0.4, 2.6, -0.22)
    assert Whisper.decode is real
    with transcribe.every_window(rest=1.0):
        assert not accepted(0.2, 2.6, -0.22)


def test_what_counts_as_a_loop():
    for text in ("yeah " * 20, "אני חושב שכן. " * 6, "ok then " + "we should look at the numbers again next week " * 3):
        assert transcribe.looped(text)
    for text in ("no, no, no, that is fine", "I think so, I think so, but let me check the numbers", "", "bye"):
        assert not transcribe.looped(text)
