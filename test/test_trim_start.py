"""Leaving out the talk before the guest joined (trim_start.py): who counts as a guest, what of
the AI's answer is used, and what the transcript looks like after."""
import json
import os
import subprocess
import sys

import pytest

import trim_start as ts

OWNER = "Sam Lee"


def call(tmp_path, turns, invitees=None, md_extra=""):
    d = tmp_path / "2026-01-02_1030-meet"
    d.mkdir()
    m = {"ownerName": OWNER, "startedAt": "2026-01-02T10:30:00Z"}
    if invitees is not None:
        m["invitees"] = invitees
    (d / "meta.json").write_text(json.dumps(m))
    tj = {"languages": {"mic": "en"}, "segments": [dict(t) for t in turns], "turns": [dict(t) for t in turns]}
    (d / "transcript.json").write_text(json.dumps(tj))
    md = "# Transcript: Call (2026-01-02T10:30:00Z)\n\nSpeakers: x.\n\n" + md_extra
    md += "".join(f"[{ts.fmt(t['start'])}] **{t['speaker']}:** {t['text']}\n\n" for t in turns)
    (d / "transcript.md").write_text(md)
    return d


def turns(*rows):
    return [{"start": float(s), "end": float(s) + 5, "speaker": who, "text": text} for s, who, text in rows]


BANTER = turns((0, OWNER, "Did you see the game?"), (20, "Speaker 1", "Yes, terrible."),
               (95, "Speaker 1", "Should we wait for her?"), (130, "Speaker 2", "Hi everyone, sorry I'm late"),
               (140, OWNER, "Hi Dana, welcome"), (400, "Speaker 2", "So our pricing..."), (700, OWNER, "Thanks, bye"))
GUEST = [{"name": "Dana Cohen", "email": "dana@acme.com"}]


def asking(monkeypatch, line, seen=None):
    def ask(claude, owner, lines, gs, mates, d):
        if seen is not None:
            seen.append(lines)
        return line
    monkeypatch.setattr(ts, "ask", ask)


def test_guests_leave_out_owner_and_teammates():
    m = {"ownerName": OWNER, "invitees": [
        {"name": "Dana Cohen", "email": "dana@acme.com"}, {"name": "Alex Kim", "email": "alex@ours.io"},
        {"name": "Rina Bar", "email": "rina@ours.io"}, {"name": "Sam Lee", "email": "sam@x.com"},
        {"name": "Joe Public", "email": "joe@gmail.com"}]}
    c = {"teammates": ["Alex Kim <alex@ours.io>", "pat@gmail.com"]}
    got = [g["email"] for g in ts.guests(m, c)]
    assert got == ["dana@acme.com", "joe@gmail.com"]   # rina shares a teammate's company domain


def test_no_invite_or_only_teammates_cuts_nothing(tmp_path, monkeypatch):
    seen = []
    asking(monkeypatch, 4, seen)
    d = call(tmp_path, BANTER)   # no invitees (WhatsApp, no event)
    assert ts.decide(str(d), "/bin/true", {}, ts.people.meta(str(d)), json.loads((d / "transcript.json").read_text()))[0] is None
    m = {"ownerName": OWNER, "invitees": [{"name": "Alex Kim", "email": "alex@ours.io"}]}
    assert ts.decide(str(d), "/bin/true", {"teammates": ["alex@ours.io"]}, m, {"turns": BANTER})[0] is None
    assert seen == []   # the AI isn't asked


def test_cut_at_the_line_the_ai_names(tmp_path, monkeypatch):
    seen = []
    asking(monkeypatch, 4, seen)
    m = {"ownerName": OWNER, "invitees": GUEST}
    cut, why, final = ts.decide("", "/bin/true", {}, m, {"turns": BANTER})
    assert (cut, final) == (130.0, True)
    assert seen[0][0].startswith("1. [00:00] Sam Lee: Did you see the game?")


@pytest.mark.parametrize("line", [1, 0, -3, 99, "4", None])
def test_no_cut_for_first_line_or_a_bad_answer(monkeypatch, line):
    asking(monkeypatch, line if isinstance(line, int) else 1)
    cut, _, final = ts.decide("", "/bin/true", {}, {"ownerName": OWNER, "invitees": GUEST}, {"turns": BANTER})
    assert cut is None and final


def test_no_answer_is_not_final(monkeypatch):
    asking(monkeypatch, None)
    cut, _, final = ts.decide("", "/bin/true", {}, {"ownerName": OWNER, "invitees": GUEST}, {"turns": BANTER})
    assert cut is None and not final
    cut, _, final = ts.decide("", "", {}, {"ownerName": OWNER, "invitees": GUEST}, {"turns": BANTER})
    assert cut is None and not final   # no AI installed: asked again later


def test_never_past_a_line_the_guests_own_voice_said(monkeypatch):
    rows = [dict(t) for t in BANTER]
    rows[3]["speaker"] = "Dana Cohen"   # her voice print
    asking(monkeypatch, 6)               # a transcript that talks the AI into cutting more
    cut, _, _ = ts.decide("", "/bin/true", {}, {"ownerName": OWNER, "invitees": GUEST}, {"turns": rows})
    assert cut == 130.0
    rows[0]["speaker"] = "Dana"          # first name alone counts too
    assert ts.decide("", "/bin/true", {}, {"ownerName": OWNER, "invitees": GUEST}, {"turns": rows})[0] is None


def test_a_teammates_first_name_is_not_the_guest():
    side = {"dana"}
    assert not ts.guest_voice("Dana", [{"name": "dana cohen", "email": ""}], side)
    assert ts.guest_voice("Dana Cohen", [{"name": "dana cohen", "email": ""}], side)


def test_limits_on_the_cut(monkeypatch):
    m = {"ownerName": OWNER, "invitees": GUEST}
    asking(monkeypatch, 2)
    early = turns((0, OWNER, "hi"), (10, "Speaker 1", "hello"), (600, OWNER, "bye"))
    assert ts.decide("", "/bin/true", {}, m, {"turns": early})[0] is None          # under MIN_CUT
    short = turns((0, OWNER, "hi"), (60, "Speaker 1", "hello"), (90, OWNER, "bye"))
    assert ts.decide("", "/bin/true", {}, m, {"turns": short})[0] is None          # too little after
    late = turns((0, OWNER, "hi"), (ts.WINDOW + 5, "Speaker 1", "hello"), (ts.WINDOW + 600, OWNER, "bye"))
    asking(monkeypatch, 2)
    assert ts.decide("", "/bin/true", {}, m, {"turns": late})[0] is None           # past the window: not shown


def test_apply_cuts_md_and_json_once(tmp_path):
    d = call(tmp_path, BANTER, GUEST)
    before = (d / "transcript.md").read_text()
    assert ts.apply(str(d), 130.0)
    md = (d / "transcript.md").read_text()
    assert "Did you see the game" not in md and "Should we wait" not in md
    assert "[02:10] **Speaker 2:** Hi everyone" in md and md.startswith("# Transcript:")
    assert "(Left out: the first 2 min, 00:00 to 02:10, before the guest joined.)" in md
    tj = json.loads((d / "transcript.json").read_text())
    assert [t["start"] for t in tj["turns"]][0] == 130.0 and tj["trimmedUntil"] == 130.0
    assert [s["start"] for s in tj["segments"]][0] == 130.0
    assert (d / ts.FULL_MD).read_text() == before
    assert len(json.loads((d / ts.FULL_JSON).read_text())["turns"]) == len(BANTER)
    assert not ts.apply(str(d), 130.0)            # once
    assert (d / "transcript.md").read_text() == md
    assert (d / ts.FULL_MD).read_text() == before


def test_apply_stops_at_a_part_line_and_keeps_later_parts(tmp_path):
    d = call(tmp_path, BANTER[:2], GUEST)
    md = (d / "transcript.md").read_text() + "---\n\n[05:00] Sam Lee left the call and came back\n\n[06:00] **Speaker 2:** back\n\n"
    (d / "transcript.md").write_text(md)
    tj = json.loads((d / "transcript.json").read_text())
    tj["turns"].append({"start": 10.0, "speaker": "Speaker 2", "text": "x", "part": 2})
    (d / "transcript.json").write_text(json.dumps(tj))
    assert ts.apply(str(d), 400.0)
    out = (d / "transcript.md").read_text()
    assert "game" not in out and "left the call" in out and "**Speaker 2:** back" in out
    assert [t.get("part") for t in json.loads((d / "transcript.json").read_text())["turns"]] == [2]


def run_main(d, monkeypatch, capsys):
    monkeypatch.setattr(sys, "argv", ["trim_start.py", str(d)])
    ts.main()
    return capsys.readouterr().out


def test_main_decides_once_and_reapplies(tmp_path, monkeypatch, capsys, write_config):
    write_config({"ownerName": OWNER})
    d = call(tmp_path, BANTER, GUEST)
    monkeypatch.setattr(ts.ai, "path", lambda c: "/bin/true")
    asking(monkeypatch, 4)
    assert "until 02:10" in run_main(d, monkeypatch, capsys)
    assert json.loads((d / ts.DECISION).read_text())["cut"] == 130.0
    # transcribed again (the full transcript back): the same cut, without asking
    (d / "transcript.md").write_text((d / ts.FULL_MD).read_text())
    asking(monkeypatch, 1)
    assert "as decided before" in run_main(d, monkeypatch, capsys)
    assert "game" not in (d / "transcript.md").read_text()


def test_main_off_or_no_answer_keeps_nothing(tmp_path, monkeypatch, capsys, write_config):
    d = call(tmp_path, BANTER, GUEST)
    monkeypatch.setattr(ts.ai, "path", lambda c: "/bin/true")
    asking(monkeypatch, 4)
    write_config({"trimBeforeGuest": False})
    run_main(d, monkeypatch, capsys)
    assert not (d / ts.DECISION).exists() and "game" in (d / "transcript.md").read_text()
    write_config({})
    asking(monkeypatch, None)
    run_main(d, monkeypatch, capsys)
    assert not (d / ts.DECISION).exists() and "game" in (d / "transcript.md").read_text()


def test_ask_runs_with_no_tools_and_reads_the_json(tmp_path, monkeypatch):
    seen = {}

    def fake(args, **kw):
        seen["args"], seen["env"] = args, kw["env"]
        return subprocess.CompletedProcess(args, 0, json.dumps({"result": 'Sure: {"line": 4}'}), "")
    monkeypatch.setattr(ts.subprocess, "run", fake)
    n = ts.ask("/x/claude", OWNER, ["1. [00:00] a: b"], GUEST, [], str(tmp_path))
    assert n == 4
    a = seen["args"]
    assert a[a.index("--tools") + 1] == "" and "--strict-mcp-config" in a and a[a.index("--max-turns") + 1] == "1"
    assert seen["env"]["ENABLE_CLAUDEAI_MCP_SERVERS"] == "false"
    monkeypatch.setattr(ts.subprocess, "run", lambda args, **kw: subprocess.CompletedProcess(args, 1, "", "err"))
    assert ts.ask("/x/claude", OWNER, [], GUEST, [], str(tmp_path)) is None
    monkeypatch.setattr(ts.subprocess, "run", lambda args, **kw: subprocess.CompletedProcess(args, 0, '{"result": "line four"}', ""))
    assert ts.ask("/x/claude", OWNER, [], GUEST, [], str(tmp_path)) == 1


def test_sessions_may_not_read_the_untrimmed_transcript():
    import session_settings
    deny = session_settings.settings("/Users/x/Calls/c", "py", "guard")["permissions"]["deny"]
    assert "Read(//Users/x/Calls/c/.transcript-untrimmed.md)" in deny
    assert "Read(//Users/x/Calls/c/.transcript-untrimmed.json)" in deny


def test_process_runs_it_before_the_audio_analysis():
    src = open(os.path.join(os.path.dirname(ts.__file__), "process.sh")).read()
    assert src.index("trim_start.py") < src.index("audio_features.py") < src.index("analysis session")
