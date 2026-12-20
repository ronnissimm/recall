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
    """Once downloaded, MLX gets the model's folder: no request to Hugging Face for every call, and a
    model changed there is never taken by itself. Not downloaded yet: the name, so the first use fetches it."""
    import sys
    import types
    snap = tmp_path / "snap"
    snap.mkdir()
    (snap / "config.json").write_text("{}")
    (snap / "weights.safetensors").write_bytes(b"x")
    asked = []

    def snapshot_download(repo, local_files_only=False):
        asked.append((repo, local_files_only))
        if not snap.exists():
            raise FileNotFoundError(repo)
        return str(snap)
    monkeypatch.setitem(sys.modules, "huggingface_hub", types.SimpleNamespace(snapshot_download=snapshot_download))
    monkeypatch.setattr(transcribe, "MODEL", "acme/whisper")
    monkeypatch.setattr(transcribe, "_model_ref", None)
    assert transcribe.model_ref() == str(snap) and asked == [("acme/whisper", True)]
    assert transcribe.model_ref() == str(snap) and len(asked) == 1          # looked up once a run
    monkeypatch.setattr(transcribe, "_model_ref", None)
    (snap / "weights.safetensors").unlink()                                 # a download cut short
    assert transcribe.model_ref() == "acme/whisper"
    monkeypatch.setattr(transcribe, "_model_ref", None)
    monkeypatch.setattr(transcribe, "MODEL", str(tmp_path))                  # a folder of the owner's own
    assert transcribe.model_ref() == str(tmp_path)
