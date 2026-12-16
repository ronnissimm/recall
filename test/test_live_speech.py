import os
import sys
from types import SimpleNamespace

import numpy as np
import pytest

import live_speech as live


def audio(seconds, level=0.15):
    return np.full(round(seconds * live.SR), level, np.float32)


@pytest.fixture
def speech(monkeypatch):
    worker = live.Speech()

    def decode(samples):
        nz = np.flatnonzero(samples)
        assert 0 < nz.size <= samples.size <= live.WINDOW
        return [{"start": nz[0].item() / live.SR, "end": (nz[-1].item() + 1) / live.SR,
                 "text": "first" if samples[nz[0]] > 0 else "second"}]

    monkeypatch.setattr(worker, "_decode", decode)
    return worker


def test_irregular_audio_and_two_pauses(speech):
    samples = np.concatenate([audio(2, 0), audio(0.7), audio(0.5, 0), audio(1.2, -0.15), audio(0.5, 0)])
    rows = []
    for i in range(0, samples.size, 7313):
        rows.extend(speech.feed("mic", 5 * live.SR + i, samples[i:i + 7313]))
    assert [row["text"] for row in rows] == ["first", "second"]
    assert [row["start"] for row in rows] == pytest.approx([7, 8.2])
    assert [row["end"] for row in rows] == pytest.approx([7.7, 9.4])
    assert speech.flush() == []


def test_silence_and_repeated_audio_do_not_decode_twice(speech):
    assert speech.feed("system", 0, audio(35, 0)) == []
    assert speech.feed("system", 35 * live.SR, audio(1)) == []
    assert speech.feed("system", 35 * live.SR, audio(1)) == []
    assert speech.feed("system", 36 * live.SR, audio(0.5, 0)) == [
        {"track": "system", "start": 35.0, "end": 36.0, "text": "first"}]
    assert speech.flush() == []


def test_tracks_are_independent_and_jumps_never_splice_words(speech):
    assert speech.feed("system", 0, audio(1)) == []
    assert speech.feed("mic", 0, audio(0.8, -0.1)) == []
    assert speech.feed("mic", 4 * live.SR, audio(0.6)) == [
        {"track": "mic", "start": 0.0, "end": 0.8, "text": "second"}]
    assert speech.flush() == [{"track": "system", "start": 0.0, "end": 1.0, "text": "first"},
                              {"track": "mic", "start": 4.0, "end": 4.6, "text": "first"}]
    assert speech.flush() == []


def test_simultaneous_echo_and_later_reply(speech):
    for track in ("mic", "system"):
        speech.feed(track, 0, audio(0.5))
    assert len(speech.feed("system", live.SR // 2, audio(0.5, 0))) == 1
    assert not speech.feed("mic", live.SR // 2, audio(0.5, 0))
    speech.feed("mic", live.SR, audio(0.5))
    assert speech.flush()[0]["track"] == "mic"


def test_continuous_speech_is_bounded_and_emitted_before_flush(speech):
    samples = np.ones(3 * live.WINDOW + live.SR, np.float32)
    rows = speech.feed("system", 0, samples)
    assert len(rows) == 3
    rows.extend(speech.flush())
    assert [row["start"] for row in rows] == [i * live.WINDOW / live.SR for i in range(4)]
    assert rows[-1]["end"] == samples.size / live.SR


def test_utterance_crossing_window_is_deferred_once(speech, monkeypatch):
    def decode(samples):
        if len(samples) == live.WINDOW:
            return [{"start": 0, "end": 4.1, "text": "before"}, {"start": 4.3, "end": 6, "text": "par"}]
        return [{"start": 0.05, "end": samples.size / live.SR, "text": "partial sentence"}]

    monkeypatch.setattr(speech, "_decode", decode)
    rows = speech.feed("mic", 0, audio(7)) + speech.flush()
    assert [row["text"] for row in rows] == ["before", "partial sentence"]
    assert (rows[1]["start"], rows[1]["end"]) == pytest.approx((4.3, 7.0))


def test_cached_model_and_lock(monkeypatch, tmp_path):
    def snapshot(repo, *, local_files_only):
        assert repo == "test/whisper" and local_files_only is True
        return str(tmp_path)

    monkeypatch.setattr(live.transcribe, "MODEL", "test/whisper")
    monkeypatch.setitem(sys.modules, "huggingface_hub", SimpleNamespace(snapshot_download=snapshot))
    with pytest.raises(FileNotFoundError):
        live._cached_model()
    for file in ("config.json", "weights.safetensors"):
        (tmp_path / file).touch()
    fd = os.open(tmp_path, os.O_RDONLY)
    monkeypatch.setattr(live.live_transcribe, "whisper_lock", lambda wait: fd)

    def whisper(samples, **kwargs):
        os.fstat(fd)
        assert kwargs["path_or_hf_repo"] == str(tmp_path)
        assert kwargs["condition_on_previous_text"] is False
        return {"segments": [{"start": 0, "end": 1.0, "text": "  New   agenda.  "}]}

    monkeypatch.setitem(sys.modules, "mlx_whisper", SimpleNamespace(transcribe=whisper))
    worker = live.Speech()
    worker.feed("mic", 0, audio(1))
    assert worker.flush() == [{"track": "mic", "start": 0.0, "end": 1.0, "text": "New agenda."}]
    with pytest.raises(OSError):
        os.fstat(fd)


def test_no_vad_suppresses_stock_line_from_chime(monkeypatch):
    worker = live.Speech()
    worker.model = "fixture"
    result = {"segments": [{"start": 0.0, "end": 0.62, "text": "Thank you."}]}
    monkeypatch.setitem(sys.modules, "mlx_whisper", SimpleNamespace(transcribe=lambda *a, **kw: result))
    tone = (0.12 * np.sin(np.arange(live.SR, dtype=np.float32) * 0.04)).astype(np.float32)
    assert worker.feed("system", 0, np.concatenate([tone, audio(1, 0)])) == []
