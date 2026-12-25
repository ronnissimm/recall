import json
import os
import signal
import subprocess
import sys
import time

import pytest

from conftest import PIPELINE, run_py
import cfg
import meeting_removal as removal
import merge_parts
import refile
import util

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
    "summary": ["summary.md", "analysis/summary.md", "linkedin-matches.json", ".gmail-draft.json", "notes.json", "feedback.md", "followup.json"],
    "brief": ["prep.md", "brief.json", "prep.md.tmp12.0123456789abcdef"],
}


@pytest.fixture
def call(tmp_path, write_config):
    root = tmp_path / "calls"
    write_config({"recordingsDir": str(root)})
    folder = root / "2026-01-01_1245_Zoom"
    folder.mkdir(parents=True)
    for name in [".recorded", ".filed", "meta.json", "result.json", "review.html", "personal.txt", "pipeline.log",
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
        assert json.loads((call / ".deleted-data.json").read_text()) == sorted(set(selection.split(",")) & {"transcript", "summary"})
        (call / ".deleted-data.json").unlink()
    assert snapshot(call) == before
    assert not (call / ".lock").exists()


def test_whole_cli(call):
    sibling = call.parent / "outside"
    sibling.write_text("keep")
    token = ""
    for _ in range(2):
        rc, stdout, stderr = run_py("meeting_removal.py", str(call), WHOLE, token)
        assert rc == 0 and not stderr and "private" not in stdout
        report = json.loads(stdout)
        assert report["lines"] and call.exists() == (not token)
        token = report["token"]
    assert sibling.read_text() == "keep"


@pytest.mark.parametrize("marker", [".lock", ".merged"])
def test_busy_or_later_part(call, marker):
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


def test_not_filed_yet_only_the_whole_call_goes(call):
    (call / ".filed").unlink()
    assert "error" in removal.main([call, "media"])
    assert "token" in removal.main([call, WHOLE])


def delete(call, choices=WHOLE):
    return removal.run(call, choices, removal.run(call, choices)["token"])


@pytest.mark.parametrize("marker", [".deliver-pending", ".asking", ".failed-3", ".waiting-1"])
def test_a_stuck_call_can_go_whole(call, marker):
    (call / marker).touch()
    delete(call)
    assert not call.exists()


@pytest.mark.parametrize("marker", [".deliver-pending", ".send-ask.json"])
def test_a_call_still_owed_to_a_place_gives_up_only_its_audio_and_video(call, marker):
    (call / marker).touch()
    assert "reach one of your other places" in removal.main([call, "summary"])["error"]
    delete(call, "media")
    assert not (call / "mic.m4a").exists() and (call / "summary.md").exists()


def part_of(call, name="2026-01-01_1300_Zoom"):
    part = call.parent / name
    part.mkdir()
    (part / "meta.json").write_text(json.dumps({"continues": call.name}))
    for n in (".recorded", "mic.m4a", "transcript.md"):
        (part / n).write_text("private")
    (part / ".merged").write_text(call.name + "\n")
    (call / ".parts.json").write_text(json.dumps([{"folder": name}, {"folder": "../outside"}, {"folder": "2026-01-01_1400_Zoom"}]))
    return part


def test_a_rejoined_call_goes_with_its_parts(call):
    part = part_of(call)
    other = call.parent / "2026-01-01_1500_Zoom"
    other.mkdir()
    assert "all 2 parts" in " ".join(delete(call, "media")["lines"])
    assert (part / "transcript.md").exists() and not (part / "mic.m4a").exists() and not (call / "mic.m4a").exists()
    delete(call)
    assert not call.exists() and not part.exists() and other.exists()


def test_a_folder_that_never_joined_stays(call):
    part = part_of(call)
    (part / ".merged").write_text("2026-01-01_0900_Zoom\n")
    delete(call)
    assert not call.exists() and (part / "mic.m4a").exists()


def test_a_part_still_on_its_way_is_waited_for(call):
    part = part_of(call)
    (part / ".merged").unlink()
    (call / ".continued").write_text(part.name + "\n")
    assert "rejoined" in removal.main([call, WHOLE])["error"]
    (part / ".merge-failed").touch()   # it isn't coming
    assert "token" in removal.main([call, WHOLE])


def test_a_recording_cut_off_by_a_crash(call):
    (call / ".recorded").unlink()
    assert "still being recorded" in removal.main([call, WHOLE])["error"]
    for p in call.rglob("*"):
        if p.name != "meta.json":
            os.utime(p, (time.time() - 600,) * 2)
    assert "still being recorded" in removal.main([call, WHOLE])["error"]
    os.utime(call / "meta.json", (time.time() - 600,) * 2)
    delete(call)
    assert not call.exists()


def test_a_recordings_folder_that_is_a_link(call, write_config):
    link = call.parent.parent / "link"
    link.symlink_to(call.parent)
    write_config({"recordingsDir": str(link)})
    delete(link / call.name)
    assert not call.exists() and link.exists()


def test_a_lock_left_by_a_run_that_died(call):
    (call / ".lock").mkdir()
    (call / ".lock" / "owner").write_text("999999 Mon Jan 1 00:00:00 2024")
    delete(call, "media")
    assert not (call / ".lock").exists()


DIES = """
import os, signal, sys
import meeting_removal as removal
step, nth = sys.argv[1], int(sys.argv[2])
real, seen = getattr(os, step), []
def dies(*a, **k):
    seen.append(a)
    if len(seen) == nth:
        os.kill(os.getpid(), signal.SIGKILL)
    return real(*a, **k)
setattr(os, step, dies)
removal.main(sys.argv[3:])
"""


@pytest.mark.parametrize("selection", ["media", WHOLE])
@pytest.mark.parametrize("step", ["rename", "unlink", "rmdir"])
@pytest.mark.parametrize("nth", [1, 3])
def test_a_deletion_cut_off_is_finished_by_the_next(call, selection, step, nth):
    part = part_of(call)
    token = removal.run(call, selection)["token"]
    p = subprocess.run([sys.executable, "-c", DIES, step, str(nth), str(call), selection, token], timeout=30,
                       env={**os.environ, "PYTHONPATH": PIPELINE})
    assert p.returncode == -signal.SIGKILL
    for d in (call, part):
        for p in d.rglob("*") if d.exists() else ():
            os.utime(p, (time.time() - 600,) * 2, follow_symlinks=False)
    if (call / "meta.json").exists():   # still listed, so it can be deleted again
        delete(call)
    assert not [p for d in (call, part) for p in d.rglob("*") if p.is_file() and p.parent.name != ".lock"]


def test_the_brief_recall_keeps_goes_too(call, tmp_path, monkeypatch):
    monkeypatch.setenv("CALLREC_CONFIG", cfg.config_path())
    monkeypatch.setattr(cfg, "SUPPORT", str(tmp_path / "support"))
    briefs = tmp_path / "support" / "briefs"
    briefs.mkdir(parents=True)
    for n in (call.name, "2026-01-02_1000_Zoom"):
        (briefs / f"{n}.md").write_text("private")
    delete(call, "media")
    assert (briefs / f"{call.name}.md").exists()
    delete(call, "brief")
    assert [p.name for p in briefs.iterdir()] == ["2026-01-02_1000_Zoom.md"]


def test_deleting_the_notes_never_files_the_call_twice(call, write_config):
    team, priv = ("https://www.notion.so/" + x * 32 for x in "ab")
    c = write_config({"recordingsDir": str(call.parent), "ownerName": "Alex", "notionCallsURL": team, "privateNotionURL": priv})
    (call / "result.json").write_text(json.dumps({"filed": True, "call_type": "sales", "destination": "shared",
                                                  "notion_url": "https://www.notion.so/" + "c" * 32}))
    delete(call, "summary")
    assert refile.now(str(call))["kind"] == "notion"
    (call / "result.json").write_text(json.dumps({"filed": False, "local": True, "call_type": "sales"}))
    p = refile.plan(c, str(call), "sales", "shared")
    assert not p["ok"] and "you deleted" in p["error"]


def test_a_note_deletion_cut_off_still_says_so(call):
    token = removal.run(call, "transcript")["token"]
    subprocess.run([sys.executable, "-c", DIES, "unlink", "2", str(call), "transcript", token], timeout=30,
                   env={**os.environ, "PYTHONPATH": PIPELINE})
    assert list(call.glob(".removing-*")) and util.deleted_data(str(call)) == {"transcript"}
    assert "didn't finish" in " ".join(delete(call, "media")["lines"])
    assert not list(call.glob(".removing-*"))


def test_a_file_written_meanwhile_leaves_the_call_to_delete_again(call, monkeypatch):
    token, unlink = removal.run(call, WHOLE)["token"], os.unlink

    def late(name, **k):
        (call / "pipeline.log").write_text("late")
        return unlink(name, **k)
    monkeypatch.setattr(os, "unlink", late)
    assert "again to finish" in removal.main([call, WHOLE, token])["error"]
    monkeypatch.undo()
    assert (call / "meta.json").exists()


def test_a_redo_copy_goes_with_the_notes(call, tmp_path, monkeypatch):
    monkeypatch.setenv("CALLREC_CONFIG", cfg.config_path())
    monkeypatch.setattr(cfg, "SUPPORT", str(tmp_path / "support"))
    for n in (call.name, "2026-01-02_1000_Zoom"):
        (tmp_path / "support" / "redo" / n / "frames").mkdir(parents=True)
    delete(call, "media")
    assert (tmp_path / "support" / "redo" / call.name).exists()
    assert "Redo with another AI" in " ".join(delete(call, "summary")["lines"])
    assert os.listdir(tmp_path / "support" / "redo") == ["2026-01-02_1000_Zoom"]


@pytest.mark.parametrize("gone, joins", [(["transcript"], False), (["summary"], True)])
def test_rejoining_a_call_with_files_deleted(call, gone, joins):
    part = part_of(call)
    (part / ".merged").unlink()
    (call / ".parts.json").unlink()
    (call / "meta.json").write_text(json.dumps({"startedAt": "2026-01-01T12:45:00Z", "endedAt": "2026-01-01T12:50:00Z"}))
    (part / "meta.json").write_text(json.dumps({"continues": call.name, "startedAt": "2026-01-01T13:00:00Z",
                                                "endedAt": "2026-01-01T13:10:00Z"}))
    (call / ".deleted-data.json").write_text(json.dumps(gone))
    assert (merge_parts.join(str(part)) == 0) == joins
    assert (call / ".filed").exists() != joins and (call / ".deleted-data.json").exists() != joins
