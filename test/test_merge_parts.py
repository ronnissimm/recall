"""A call the owner left and rejoined, recorded in parts (pipeline/merge_parts.py and its steps in
process.sh): a later part joins the first part, the first part waits while a later part is being
recorded, the transcript of the whole call, and the page filed before going to the Notion trash."""
import json
import os
import subprocess

import pytest

from conftest import PIPELINE
import merge_parts as mp

HEAD, PART, PART3 = "2026-12-14_1000_Google-Meet", "2026-12-14_1031_Google-Meet", "2026-12-14_1050_Google-Meet"
PAGE = "6f" * 16


def call(root, name, started, ended, dur, **meta):
    d = root / name
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"ownerName": "Alex", "title": "Weekly", "startedAt": started, "endedAt": ended,
                                             "durationSeconds": dur, "meetingURL": "https://meet.google.com/abc-defg-hij",
                                             **meta}))
    (d / ".recorded").touch()
    return d


def transcript(d, turns, text="Hello", who="Alex", langs=None):
    (d / "transcript.md").write_text("# Transcript: Weekly\n\nSpeakers: Alex.\n\n"
                                     + "".join(f"[00:{int(t):02d}] **{who}:** {text} {i}\n\n" for i, t in enumerate(turns)))
    (d / "transcript.json").write_text(json.dumps({"languages": langs or {"mic": "en", "system": "en"},
                                                   "segments": [{"start": t, "end": t + 2, "speaker": who, "text": text} for t in turns],
                                                   "turns": [{"start": t, "end": t + 2, "speaker": who, "text": f"{text} {i}"} for i, t in enumerate(turns)]}))
    (d / ".transcribed").touch()


@pytest.fixture
def two(tmp_path):
    h = call(tmp_path, HEAD, "2026-12-14T10:00:00+02:00", "2026-12-14T10:30:00+02:00", 1800)
    p = call(tmp_path, PART, "2026-12-14T10:31:00+02:00", "2026-12-14T10:45:00+02:00", 840, continues=HEAD)
    return h, p


def test_join_a_filed_call(two):
    h, p = two
    for f in (".filed", "result.json", "summary.md", "notes.json", ".claude_started", ".failed-1", "ask.json", "review.html",
              ".deliver-failed-2", ".pages-left.json"):
        (h / f).write_text("x")
    (h / ".notion-page").write_text(PAGE + "\n")
    (h / "analysis").mkdir()
    (h / "analysis" / "done.json").write_text("{}")
    (h / ".delivered.json").write_text(json.dumps({"vault": {"ok": True, "type": "folder", "where": "/v/a.md"}}))
    (h / ".continued").write_text(PART + "\n")
    assert mp.join(str(p)) == 0
    assert (p / ".merged").read_text().strip() == HEAD
    assert (h / ".superseded-page").read_text().strip() == PAGE
    for f in (".filed", "result.json", "summary.md", "notes.json", ".claude_started", ".failed-1", "ask.json", ".notion-page",
              "analysis", ".continued", "review.html", ".deliver-failed-2"):
        assert not (h / f).exists(), f
    assert (h / ".pages-left.json").exists()   # the owner's note of pages left in Notion stays
    assert (h / ".recorded").exists() and (h / ".deferred").read_text().strip() == "0"
    assert json.loads((h / ".delivered.json").read_text()) == {"vault": {"ok": False, "sent": True, "type": "folder", "where": "/v/a.md"}}
    meta = json.loads((h / "meta.json").read_text())
    assert meta["parts"] == [PART] and meta["durationSeconds"] == 1800 + 840 and meta["ownDurationSeconds"] == 1800
    assert meta["endedAt"] == "2026-12-14T10:45:00+02:00" and meta["ownEndedAt"] == "2026-12-14T10:30:00+02:00"
    assert [x["folder"] for x in json.loads((h / ".parts.json").read_text())] == [PART]


def test_a_third_part_adds_up_and_keeps_the_first_page_to_retire(two, tmp_path):
    h, p = two
    (h / ".filed").touch()
    (h / ".notion-page").write_text(PAGE)
    assert mp.join(str(p)) == 0
    p3 = call(tmp_path, PART3, "2026-12-14T10:50:00+02:00", "2026-12-14T11:00:00+02:00", 600, continues=HEAD)
    (h / ".filed").touch()   # filed again with part 2, on a new page
    (h / ".notion-page").write_text("7a" * 16)
    assert mp.join(str(p3)) == 0
    # The page of part 1 alone is still owed to the trash (process.sh retires it before filing again,
    # so a second page can't be filed meanwhile): it stays the one to retire.
    assert (h / ".superseded-page").read_text().strip() == PAGE
    meta = json.loads((h / "meta.json").read_text())
    assert meta["parts"] == [PART, PART3] and meta["durationSeconds"] == 1800 + 840 + 600
    assert mp.join(str(p)) == 0   # joined again (a run cut short): no part twice
    assert [x["folder"] for x in json.loads((h / ".parts.json").read_text())] == [PART, PART3]


@pytest.mark.parametrize("why", ["missing", "bad-name", "itself", "skipped", "merged", "not-recorded", "later", "too-early"])
def test_no_head_to_join(two, why):
    h, p = two
    meta = json.loads((p / "meta.json").read_text())
    if why == "missing":
        meta["continues"] = "2026-12-14_0900_Google-Meet"
    elif why == "bad-name":
        meta["continues"] = "../" + HEAD
    elif why == "itself":
        meta["continues"] = PART
    elif why == "skipped":
        (h / ".skipped").touch()
    elif why == "merged":
        (h / ".merged").write_text(PART3)
    elif why == "later":
        meta["startedAt"] = "2026-12-14T09:00:00+02:00"    # before the call it says it continues
    elif why == "too-early":
        meta["startedAt"] = "2026-12-15T10:31:00+02:00"    # the next day
    else:
        (h / ".recorded").unlink()
    (p / "meta.json").write_text(json.dumps(meta))
    assert mp.join(str(p)) == mp.EXIT_NO_HEAD
    assert not (p / ".merged").exists() and not (h / ".parts.json").exists()


def test_join_waits_for_a_run_on_the_head(two):
    h, p = two
    (h / ".lock").mkdir()
    (h / ".lock" / "owner").write_text(str(os.getpid()))
    assert mp.join(str(p)) == mp.EXIT_BUSY
    assert not (p / ".merged").exists()


def test_waits(two):
    h, p = two
    assert not mp.waits(str(h))
    (h / ".continued").write_text(PART + "\n")
    assert mp.waits(str(h))                    # being recorded, or recorded and not joined yet
    (p / ".skipped").touch()
    assert not mp.waits(str(h)) and not (h / ".continued").exists()   # no sound: filed without it
    (h / ".continued").write_text("2026-12-14_1100_Zoom")
    assert not mp.waits(str(h)) and not (h / ".continued").exists()   # gone
    (h / ".continued").write_text("../x")
    assert not mp.waits(str(h))
    (p / ".skipped").unlink()
    for gone in (".merge-failed", ".filed", ".failed-3"):   # filed on its own, or failed for good: not coming
        (p / gone).touch()
        (h / ".continued").write_text(PART)
        assert not mp.waits(str(h)) and not (h / ".continued").exists(), gone
        (p / gone).unlink()


def test_assemble(two):
    h, p = two
    transcript(h, [1, 30], "first")
    transcript(p, [2, 10], "second")
    (h / ".parts.json").write_text(json.dumps([{"folder": PART}]))
    m = json.loads((h / "meta.json").read_text())
    m["ownDurationSeconds"] = 1800
    (h / "meta.json").write_text(json.dumps(m))
    assert mp.assemble(str(h)) == 0
    md = (h / "transcript.md").read_text()
    assert md.startswith("# Transcript: Weekly") and "first 0" in md and "second 1" in md
    # Part 2 started 31 min after part 1: its times move on by that; the owner was away ~1 min.
    assert "[31:02] **Alex:** second 0" in md and "[31:10] **Alex:** second 1" in md
    assert "[31:00] Alex left the call and came back about 1 min later (part 2" in md
    assert "cover the first part only" in md
    tj = json.loads((h / "transcript.json").read_text())
    assert [t["start"] for t in tj["turns"]] == [1, 30, 1862, 1870] and tj["parts"] == 2
    assert tj["languages"] == {"mic": "en", "system": "en"}
    # Again (a later try): from the head's own transcript, never from the whole call's.
    assert mp.assemble(str(h)) == 0
    assert (h / "transcript.md").read_text() == md
    assert (h / ".transcript-own.md").read_text().count("first") == 2


def test_assemble_transcribes_a_part_first(two, monkeypatch):
    h, p = two
    transcript(h, [1])
    (p / ".transcribed").unlink(missing_ok=True)
    (h / ".parts.json").write_text(json.dumps([{"folder": PART}]))
    ran = []

    def fake(cmd, **kw):
        ran.append(cmd)
        transcript(p, [5], "late")
        (p / ".transcribed").unlink()
        return subprocess.CompletedProcess(cmd, 0)
    monkeypatch.setattr(mp.subprocess, "run", fake)
    assert mp.assemble(str(h)) == 0
    assert ran and ran[0][-1] == str(p) and (p / ".transcribed").exists()
    assert "late 0" in (h / "transcript.md").read_text()


def test_retire(two, monkeypatch):
    h, _ = two
    import refile
    seen = {}

    def change(c, d, p, r, pid=None):
        seen.update(d=d, pid=pid, action=p["action"], why=p["why"])
        return seen.get("answer", ("trashed", ""))
    monkeypatch.setattr(refile, "notion_change", change)
    assert mp.retire(str(h)) == 0 and not seen   # nothing to retire
    (h / ".superseded-page").write_text(PAGE + "\n")
    assert mp.retire(str(h)) == 0 and not (h / ".superseded-page").exists()
    assert seen["pid"] == PAGE and seen["action"] == "trash" and seen["d"] == str(h) and "rejoined" in seen["why"]


def test_the_trash_session_says_why(two):
    import refile
    p = {"action": "trash", "from": {"type": ""}, "to": {"type": "", "place": ""}, "why": "The call was recorded in parts"}
    text = refile.session_prompt({"ownerName": "Alex"}, p, {}, PAGE)
    assert "recorded in parts" in text and "changed this call's type" not in text and "notion-delete-pages" in text


def test_folder_names_match_the_apps():
    swift = open(os.path.join(os.path.dirname(PIPELINE), "Sources", "CallRecorder", "CallParts.swift")).read()
    assert mp.FOLDER.pattern.strip("^$") in swift
    assert mp.FOLDER.fullmatch(HEAD) and mp.FOLDER.fullmatch(HEAD + "-2") and not mp.FOLDER.fullmatch("../" + HEAD)


# ---------------------------------------------------------------- in process.sh

from test_process import proc, FILED  # noqa: E402,F401  (the fixture: process.sh against a stub claude)


def as_part(proc, head):  # noqa: F811  (the fixture imported above)
    m = json.loads((proc.dir / "meta.json").read_text())
    (proc.dir / "meta.json").write_text(json.dumps({**m, "continues": head.name}))


def test_a_later_part_joins_and_isnt_filed_itself(proc):  # noqa: F811  (the fixture imported above)
    head = call(proc.dir.parent, HEAD, "2026-01-02T10:00:00+02:00", "2026-01-02T10:29:00+02:00", 1740)
    as_part(proc, head)
    assert proc(FILED) == 25
    assert (proc.dir / ".merged").read_text().strip() == HEAD and not (proc.dir / ".filed").exists()
    assert not os.listdir(proc.out)   # no session ran for the part
    assert proc(FILED) == 25          # again: still that call's part


def test_a_join_that_fails_is_tried_again_not_split(proc, monkeypatch):  # noqa: F811  (the fixture imported above)
    head = call(proc.dir.parent, HEAD, "2026-01-02T10:00:00+02:00", "2026-01-02T10:29:00+02:00", 1740)
    as_part(proc, head)
    (head / ".parts.json").mkdir()   # join can't write it: an error, not "no head"
    (head / ".parts.json" / "x").touch()
    assert proc(FILED) == 14 and not (proc.dir / ".merge-failed").exists() and not (proc.dir / ".filed").exists()


def test_a_joined_part_whose_call_was_deleted_is_filed_on_its_own(proc):  # noqa: F811  (the fixture imported above)
    (proc.dir / ".merged").write_text(HEAD)
    assert proc(FILED) == 0
    assert (proc.dir / ".filed").exists() and not (proc.dir / ".merged").exists()


def test_a_part_without_its_head_is_filed_on_its_own(proc):  # noqa: F811  (the fixture imported above)
    as_part(proc, proc.dir.parent / HEAD)
    assert proc(FILED) == 0
    assert (proc.dir / ".merge-failed").exists() and (proc.dir / ".filed").exists()


def test_the_first_part_waits_for_a_part_being_recorded(proc):  # noqa: F811  (the fixture imported above)
    part = call(proc.dir.parent, PART, "2026-01-02T11:00:00+02:00", None, None, continues=proc.dir.name)
    (proc.dir / ".continued").write_text(part.name)
    assert proc(FILED) == 26
    assert not (proc.dir / ".filed").exists() and not os.listdir(proc.out)
    (part / ".skipped").touch()        # it ended without sound: filed without it
    assert proc(FILED) == 0 and not (proc.dir / ".continued").exists()


def test_a_page_filed_before_is_retired_before_filing_again(proc, monkeypatch):  # noqa: F811  (the fixture imported above)
    (proc.dir / ".superseded-page").write_text("zz")   # not an id: dropped, never sent anywhere
    assert proc(FILED) == 0
    assert not (proc.dir / ".superseded-page").exists()


def test_unknown_voices_of_a_later_part_are_numbered_on(two):
    h, p = two
    transcript(h, [1], who="Speaker 2")
    j = json.loads((h / "transcript.json").read_text())
    j["turns"].append({"start": 5, "end": 6, "speaker": "Speaker in the room", "text": "hi"})
    (h / "transcript.json").write_text(json.dumps(j))
    transcript(p, [2, 4], who="Speaker 1")
    j = json.loads((p / "transcript.json").read_text())
    j["turns"] += [{"start": 8, "end": 9, "speaker": "Speaker in the room 2", "text": "yo"},
                   {"start": 9, "end": 9.5, "speaker": "Dana Cohen", "text": "named"},
                   {"start": 9.6, "end": 9.9, "speaker": "Other side", "text": "all"}]
    (p / "transcript.json").write_text(json.dumps(j))
    (h / ".parts.json").write_text(json.dumps([{"folder": PART}]))
    assert mp.assemble(str(h)) == 0
    tj = json.loads((h / "transcript.json").read_text())
    later = [t["speaker"] for t in tj["turns"] if t.get("part") == 2]
    assert later == ["Speaker 3", "Speaker 3", "Speaker in the room 3", "Dana Cohen", "Other side"]
    assert "**Speaker 3:**" in (h / "transcript.md").read_text()


def test_a_part_that_cant_be_transcribed_is_left_out_not_blocking(two, monkeypatch):
    h, p = two
    transcript(h, [1])
    (h / ".parts.json").write_text(json.dumps([{"folder": PART}]))
    monkeypatch.setattr(mp.subprocess, "run", lambda cmd, **kw: subprocess.CompletedProcess(cmd, 1))
    # Tried again with the call's next tries, as the first part's own transcription is…
    assert mp.assemble(str(h)) == 1
    (h / ".failed-1").touch()
    assert mp.assemble(str(h)) == 1
    # …and on its last try left out, said where it goes.
    (h / ".failed-2").touch()
    assert mp.assemble(str(h)) == 0
    assert "(Part 2 couldn't be transcribed.)" in (h / "transcript.md").read_text()

    def never(cmd, **kw):
        raise AssertionError("a part left out for good is not transcribed again")
    monkeypatch.setattr(mp.subprocess, "run", never)
    assert mp.assemble(str(h)) == 0                       # the call filed again (a type change, another part)
    assert "(Part 2 couldn't be transcribed.)" in (h / "transcript.md").read_text()


def test_a_part_that_failed_three_times_is_not_transcribed_again(two, monkeypatch):
    h, p = two
    transcript(h, [1])
    (h / ".parts.json").write_text(json.dumps([{"folder": PART}]))
    (p / ".transcribe-tries").write_text(f"{mp.MAX_FAILURES}\n")
    ran = []
    monkeypatch.setattr(mp.subprocess, "run", lambda cmd, **kw: ran.append(cmd) or subprocess.CompletedProcess(cmd, 1))
    assert mp.assemble(str(h)) == 0 and ran == []
    assert "(Part 2 couldn't be transcribed.)" in (h / "transcript.md").read_text()


def test_a_part_gone_since_it_joined_is_said_in_the_transcript(two):
    h, p = two
    transcript(h, [1])
    (h / ".parts.json").write_text(json.dumps([{"folder": "2026-12-14_1031_Zoom"}]))
    assert mp.assemble(str(h)) == 0
    assert "(Part 2 isn't on this Mac any more: left out.)" in (h / "transcript.md").read_text()


def test_a_part_whose_folder_name_isnt_a_call_folders_files_alone(two, tmp_path):
    h, p = two
    q = tmp_path / "renamed part"
    p.rename(q)
    assert mp.join(str(q)) == mp.EXIT_NO_HEAD and not (q / ".merged").exists()


def test_retire_tries_once_then_lists_the_page_or_leaves_another_macs(two, monkeypatch):
    h, _ = two
    import refile
    monkeypatch.setattr(refile, "notion_change", lambda *a, **k: ("", "Notion is down"))
    (h / ".superseded-page").write_text(PAGE)
    assert mp.retire(str(h)) == 0   # filed anyway: no filing try spent on it
    assert not (h / ".superseded-page").exists()
    assert json.loads((h / ".pages-left.json").read_text())["pages"][0]["id"] == PAGE
    # No longer this Mac's page (another Mac took it over): left alone, not listed.
    (h / ".pages-left.json").unlink()
    monkeypatch.setattr(refile, "notion_change", lambda *a, **k: ("", "the page isn't this Mac's page for this call in one of your call databases"))
    (h / ".superseded-page").write_text(PAGE)
    assert mp.retire(str(h)) == 0
    assert not (h / ".superseded-page").exists() and not (h / ".pages-left.json").exists()


def test_a_short_first_part_kept_for_a_rejoin_becomes_a_call_to_file(two):
    h, p = two
    (h / ".short").touch()   # under a minute: kept only in case the meeting is rejoined
    assert mp.join(str(p)) == 0
    assert not (h / ".short").exists() and (h / ".recorded").exists()


def test_a_part_with_no_readable_audio_is_left_out_at_once(two, monkeypatch):
    h, p = two
    transcript(h, [1])
    (h / ".parts.json").write_text(json.dumps([{"folder": PART}]))
    monkeypatch.setattr(mp.subprocess, "run", lambda cmd, **kw: subprocess.CompletedProcess(cmd, mp.NO_AUDIO))
    assert mp.assemble(str(h)) == 0
    assert "(Part 2 couldn't be transcribed.)" in (h / "transcript.md").read_text()

    def never(cmd, **kw):
        raise AssertionError("a part left out for good is not transcribed again")
    monkeypatch.setattr(mp.subprocess, "run", never)
    assert mp.assemble(str(h)) == 0                       # the call filed again (a type change, another part)
    assert "(Part 2 couldn't be transcribed.)" in (h / "transcript.md").read_text()


def test_a_rejoin_after_names_were_written_starts_from_the_labels(two, write_config):
    """Once filed, the names go into transcript.md (deliver.py name-transcript). A part that joins
    later must not carry them into the whole call's transcript as if heard by voice print."""
    import deliver
    write_config({"ownerName": "Alex"})
    h, p = two
    transcript(h, [1, 30], "first", who="Other side")
    transcript(p, [2, 10], "second", who="Other side")
    (h / "speakers.json").write_text(json.dumps({"Other side": "Dana Cohen"}))
    (h / ".filed").write_text("")
    assert deliver.name_transcript(str(h)) and "**Dana Cohen:** first 0" in (h / "transcript.md").read_text()
    assert mp.join(str(p)) == 0 and not (h / "speakers.json").exists()
    m = json.loads((h / "meta.json").read_text())
    m["ownDurationSeconds"] = 1800
    (h / "meta.json").write_text(json.dumps(m))
    assert mp.assemble(str(h)) == 0
    md = (h / "transcript.md").read_text()
    assert "Dana Cohen" not in md and "**Other side:** first 0" in md and "**Other side:** second 1" in md
    assert not (h / ".transcript-labels.md").exists()
