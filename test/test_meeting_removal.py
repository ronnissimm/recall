import json
import os

import pytest

from conftest import run_py
import meeting_removal as removal

WHOLE = "media,screens,transcript,summary,brief,forget"
FILES = {
    "media": ["mic.m4a", "system.m4a", "screen.mp4", "screen-2.mp4", "screen.part2.mp4",
              ".mic.16k.wav", ".system.feat.wav", ".live/mic.m4a", ".live/system.wav"],
    "screens": ["frames/01-00.jpg", "frames/who-speaker-2-01-00.jpg", "frames/who-speaker-in-the-room-1-23-45.jpg",
                 "frames/.stills.json", "keyframes/01-00.jpg", "frames/index.md",
                "analysis/keyframes.json", "keyframes.json"],
    "transcript": ["transcript.md", "transcript.json", ".transcript-own.json", ".transcript-own.md",
                   ".transcript-labels.md", ".transcript-untrimmed.md", ".transcript-untrimmed.json",
                   ".live/system.json", ".live/mic.json", ".voices.json", "explains.md", "analysis/speakers.json"],
    "summary": ["summary.md", "analysis/summary.md", "result.json", "notes.json", "feedback.md", "followup.json"],
    "brief": ["prep.md", "brief.json", "prep.md.tmp12.0123456789abcdef"],
}


@pytest.fixture
def call(tmp_path, write_config):
    root = tmp_path / "calls"
    write_config({"recordingsDir": str(root)})
    folder = root / "2026-01-01_1245_Zoom"
    folder.mkdir(parents=True)
    for name in [".recorded", ".filed", "meta.json", "review.html", "personal.txt", "pipeline.log",
                 "frames/personal.txt", ".live/personal.txt", "screen-personal.mp4", "prep.md.tmpnotes",
                 "frames/personal.jpg", "keyframes/personal.png", ".live/mic.json.tmpnotes",
                 *(p for names in FILES.values() for p in names)]:
        path = folder / name
        path.parent.mkdir(exist_ok=True)
        path.write_text("{}" if name == "meta.json" else "private")
    return folder


def snapshot(folder):
    return {str(p.relative_to(folder)): p.read_bytes() for p in folder.rglob("*") if p.is_file()}


@pytest.mark.parametrize("selection", [*FILES, "media,screens", "media,screens,transcript,brief"])
def test_only_selected(call, selection):
    before = snapshot(call)
    preview = removal.run(call, selection)
    assert snapshot(call) == before and "private" not in str(preview)
    result = removal.run(call, selection, preview["token"])
    assert "Permanently deleted" in result["lines"]
    for group in selection.split(","):
        for path in FILES[group]:
            before.pop(path)
    if set(selection.split(",")) & {"transcript", "summary"}:
        before.pop("review.html")
    assert snapshot(call) == before
    assert not (call / ".lock").exists()


def test_whole_cli(call):
    sibling = call.parent / "outside"
    sibling.write_text("keep")
    token = ""
    for _ in range(2):
        rc, stdout, stderr = run_py("meeting_removal.py", str(call), WHOLE, token, "")
        assert rc == 0 and not stderr and "private" not in stdout
        report = json.loads(stdout)
        assert report["lines"] and call.exists() == (not token)
        token = report["token"]
    assert sibling.read_text() == "keep"


@pytest.mark.parametrize("marker", [".lock", ".parts.json", ".continued", ".merged", ".deliver-pending", ".asking"])
def test_busy_or_multipart(call, marker):
    token = removal.run(call, WHOLE)["token"]
    (call / marker).touch()
    before = snapshot(call)
    assert "error" in removal.main([call, WHOLE])
    assert "error" in removal.main([call, WHOLE, token, ""])
    assert before == snapshot(call)


@pytest.mark.parametrize("kind", ["symlink", "directory", "hardlink", "fifo"])
def test_unsafe_entry(call, kind):
    target = call.parent / "outside"
    target.write_text("keep")
    entry = call / "frames" / "unsafe"
    if kind == "symlink":
        entry.symlink_to(target)
    elif kind == "directory":
        entry.symlink_to(call.parent)
    elif kind == "fifo":
        os.mkfifo(entry)
    else:
        os.link(target, entry)
    assert "error" in removal.main([call, WHOLE])
    assert target.read_text() == "keep"


def test_replay_and_paths(call):
    token = removal.run(call, "media")["token"]
    linked = call.parent / "2026-01-01_1250_Zoom"
    linked.symlink_to(call)
    for path, keys in [(linked, WHOLE), (call.parent / ".." / "calls" / call.name, WHOLE),
                       (call, "forget"), (call, "unknown"), (call, "screens"), (call, WHOLE)]:
        assert "error" in removal.main([path, keys, token])
    (call / "personal.txt").write_text("different")
    assert "error" in removal.main([call, "media", token])
    (call / ".recorded").unlink()
    assert "error" in removal.main([call, WHOLE])
    assert (call / "mic.m4a").exists()


def test_rolls_back_on_failed_move(call, monkeypatch):
    before = snapshot(call)
    token = removal.run(call, WHOLE)["token"]
    rename = os.rename

    def fail(src, dst, **kwargs):
        assert (call / ".lock/owner").read_text().strip() == str(os.getpid())
        if src == "review.html":
            raise OSError("private")
        rename(src, dst, **kwargs)

    monkeypatch.setattr(os, "rename", fail)
    error = removal.main([call, WHOLE, token])["error"]
    assert "private" not in error and str(call) not in error
    assert before == snapshot(call)
    assert not list(call.glob(".removing-*"))


def test_new_file_during_staging_rolls_back(call, monkeypatch):
    before = snapshot(call)
    token = removal.run(call, WHOLE)["token"]
    rename = os.rename

    def add_file(src, dst, **kwargs):
        rename(src, dst, **kwargs)
        if src == "review.html":
            (call / "late.txt").write_text("late")

    monkeypatch.setattr(os, "rename", add_file)
    assert "error" in removal.main([call, WHOLE, token])
    assert snapshot(call) == {**before, "late.txt": b"late"}


def test_incomplete_and_rejoined(call):
    (call / ".filed").unlink()
    assert "error" in removal.main([call, "media"])
    assert "token" in removal.main([call, WHOLE])
    (call / "meta.json").write_text('{"parts":["other"]}')
    assert "error" in removal.main([call, WHOLE])
    (call / "meta.json").write_text('{"continues":"other"}')
    assert "error" in removal.main([call, WHOLE])
