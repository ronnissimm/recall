"""transcribe.read_tracks(): one track afconvert can't read doesn't cost the call its transcript."""
import json
import subprocess

import numpy as np
import pytest

import transcribe


def broken(*names):
    def to_wav(src, dst):
        if any(src.endswith(f"{n}.m4a") for n in names):
            raise subprocess.CalledProcessError(1, "afconvert", stderr=b"Error: ExtAudioFileOpenURL failed ('dta?')")
        open(dst, "w").close()
        return True
    return to_wav


def test_one_unreadable_track_is_left_out(tmp_path, monkeypatch, capsys):
    monkeypatch.setattr(transcribe, "to_wav", broken("mic"))
    monkeypatch.setattr(transcribe, "load_wav", lambda path: np.zeros(16000, dtype=np.float32))
    audio, unreadable = transcribe.read_tracks(str(tmp_path))
    assert list(audio) == ["system"] and unreadable == ["mic"]
    assert "mic.m4a can't be read" in capsys.readouterr().out
    assert not list(tmp_path.glob(".*.wav"))          # the temporary wav is gone either way


def test_a_missing_track_is_not_an_error(tmp_path, monkeypatch):
    monkeypatch.setattr(transcribe, "to_wav", lambda src, dst: False)
    assert transcribe.read_tracks(str(tmp_path)) == ({}, [])


def test_a_wav_that_cannot_be_loaded_counts_as_unreadable(tmp_path, monkeypatch):
    monkeypatch.setattr(transcribe, "to_wav", broken())
    audio, unreadable = transcribe.read_tracks(str(tmp_path))    # the real load_wav on an empty file
    assert audio == {} and unreadable == ["mic", "system"]


def test_main_fails_only_when_no_track_could_be_read(tmp_path, monkeypatch):
    (tmp_path / "meta.json").write_text(json.dumps({"ownerName": "Alex"}))
    monkeypatch.setattr(transcribe.sys, "argv", ["transcribe.py", str(tmp_path)])
    monkeypatch.setattr(transcribe, "to_wav", broken("mic", "system"))
    with pytest.raises(SystemExit) as e:
        transcribe.main()
    assert e.value.code == transcribe.NO_AUDIO
    assert not (tmp_path / "transcript.md").exists()


def test_the_model_on_this_mac_is_used_without_asking_hugging_face(tmp_path, monkeypatch):
    """Once downloaded, MLX gets the model's folder: no request to Hugging Face for every call. The
    model we choose is asked for at its pinned revision only; the owner's own model isn't pinned."""
    import sys
    import types
    import model_pins
    snap = tmp_path / "snap"
    snap.mkdir()
    (snap / "config.json").write_text("{}")
    (snap / "weights.safetensors").write_bytes(b"x")
    asked, have = [], {"pinned": True, "other": True, "online": True}

    def snapshot_download(repo, revision=None, local_files_only=False):
        asked.append((repo, revision, local_files_only))
        if not local_files_only and not have["online"]:
            raise OSError("offline")
        if local_files_only and not have["pinned" if revision else "other"]:
            raise FileNotFoundError(repo)
        return str(snap)
    monkeypatch.setitem(sys.modules, "huggingface_hub", types.SimpleNamespace(snapshot_download=snapshot_download))
    pin = model_pins.REVISIONS[model_pins.WHISPER]
    assert all(len(v) == 40 and set(v) <= set("0123456789abcdef") for v in model_pins.REVISIONS.values())
    assert model_pins.revision(model_pins.SPEAKER) and model_pins.revision("acme/whisper") is None
    # The pinned copy is here: one local lookup, nothing over the network.
    assert model_pins.whisper_ref(model_pins.WHISPER) == str(snap) and asked == [(model_pins.WHISPER, pin, True)]
    # Not here: downloaded at the pinned revision, never "the newest".
    asked.clear(); have["pinned"] = False
    assert model_pins.whisper_ref(model_pins.WHISPER) == str(snap)
    assert asked == [(model_pins.WHISPER, pin, True), (model_pins.WHISPER, pin, False)]
    # Offline with another copy on the Mac: that copy (plain weights), still no unpinned download.
    asked.clear(); have["online"] = False
    assert model_pins.whisper_ref(model_pins.WHISPER) == str(snap) and all(r == pin or local for _, r, local in asked)
    have["other"] = False
    assert model_pins.whisper_ref(model_pins.WHISPER) == model_pins.WHISPER
    # The owner's own model: the copy on this Mac, else its name (the first use fetches it).
    asked.clear(); have.update(other=True)
    assert model_pins.whisper_ref("acme/whisper") == str(snap) and asked == [("acme/whisper", None, True)]
    assert model_pins.whisper_ref(str(tmp_path)) == str(tmp_path)          # a folder of the owner's own
    # transcribe.py looks it up once a run.
    monkeypatch.setattr(transcribe, "MODEL", "acme/whisper")
    monkeypatch.setattr(transcribe, "_model_ref", None)
    asked.clear()
    assert transcribe.model_ref() == str(snap) and transcribe.model_ref() == str(snap) and len(asked) == 1


def test_the_speaker_model_and_the_installer_use_the_pinned_revisions():
    import os
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    sp = open(os.path.join(root, "pipeline", "speakers.py")).read()
    assert "fetch_config=FetchConfig(revision=model_pins.revision(model_pins.SPEAKER))" in sp
    assert 'source="speechbrain/' not in sp and ", revision=" not in sp.split("def model()")[1].split("return _model")[0]
    sh = open(os.path.join(root, "scripts", "install.sh")).read()
    assert 'model_pins.py" warm' in sh and "snapshot_download('mlx-community" not in sh


def test_speechbrain_takes_the_revision_the_way_speakers_passes_it():
    """Where speechbrain is installed (a Mac's own environment): its loader has fetch_config and
    no revision of its own, and FetchConfig has revision. A bare revision= fails only at load."""
    import inspect
    pytest = __import__("pytest")
    pytest.importorskip("speechbrain")
    from speechbrain.inference.interfaces import pretrained_from_hparams
    from speechbrain.utils.fetching import FetchConfig
    # (EncoderClassifier.from_hparams hands its keyword arguments to this one.)
    takes = inspect.signature(pretrained_from_hparams).parameters
    assert "fetch_config" in takes and "revision" not in takes
    assert FetchConfig(revision="0" * 40).revision == "0" * 40
