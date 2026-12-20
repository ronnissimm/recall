#!/usr/bin/env python3
"""The models downloaded from Hugging Face, each at one fixed revision.

  model_pins.py warm    download the default Whisper model at its pinned revision (install.sh)

A model taken at "whatever is newest" changes whenever its repository does, without a release of
ours. The speaker model matters most: speechbrain builds it from a YAML file and PyTorch checkpoints,
and both can run code when loaded. So each is asked for by the commit the maintainers run. To move
one: put the new commit id here (the repository's page on huggingface.co → Files → History), test, release.
A whisperModel of the owner's own choosing (settings) is theirs: not pinned.
"""
import os
import sys

WHISPER = "mlx-community/whisper-large-v3-turbo"
REVISIONS = {
    WHISPER: "a4aaeec0636e6fef84abdcbe3544cb2bf7e9f6fb",
    "speechbrain/spkrec-ecapa-voxceleb": "0f99f2d0ebe89ac095bcc5903c4dd8f72b367286",
}
SPEAKER = "speechbrain/spkrec-ecapa-voxceleb"


def revision(repo):
    """The pinned commit of a model we choose, or None for any other (the owner's own)."""
    return REVISIONS.get(repo)


def _whole(path):
    return os.path.isfile(os.path.join(path, "config.json")) and any(
        os.path.isfile(os.path.join(path, n)) for n in ("weights.safetensors", "weights.npz"))


def whisper_ref(model, download=True):
    """What to give MLX for `model`: a folder on this Mac whenever there is one, so a call's
    transcription asks Hugging Face nothing. For the model we choose that is its pinned revision,
    downloaded once if it isn't here; if that can't be had (offline), a copy of it already on this
    Mac (its files are plain weights). The name itself only as a last resort, as before."""
    if os.path.isdir(os.path.expanduser(model)):
        return os.path.expanduser(model)
    try:
        from huggingface_hub import snapshot_download
    except Exception:
        return model
    rev = revision(model)
    tries = [dict(revision=rev, local_files_only=True)] if rev else []
    if rev and download:
        tries.append(dict(revision=rev))
    tries.append(dict(local_files_only=True))
    for kw in tries:
        try:
            path = snapshot_download(model, **kw)
        except Exception:
            continue
        if _whole(path):
            return path
    return model


if __name__ == "__main__":
    if sys.argv[1:] == ["warm"]:
        from huggingface_hub import snapshot_download
        snapshot_download(WHISPER, revision=REVISIONS[WHISPER])
        sys.exit(0)
    print(__doc__, file=sys.stderr)
    sys.exit(2)
