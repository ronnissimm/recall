import io
import json
from pathlib import Path
import sys
from unittest.mock import Mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pipeline"))
import live_assist as live


def frame(channel, start, count=0):
    return live.HEADER.pack(channel, start, count) + b"\x00\x40" * count


def test_stream_from_open_and_signal_gap():
    wire = frame(0, 16000) + frame(1, 400)
    wire += frame(0, 16000, 5) + frame(1, 400, 7) + frame(0, 18000, 2)
    speech = Mock()
    speech.feed.side_effect = lambda track, start, data: [{"track": track, "text": "Hello"}]
    events = []
    live.stream_audio(io.BytesIO(wire), speech, events.append)
    assert [(c.args[0], c.args[1]) for c in speech.feed.call_args_list] == [
        ("mic", 0), ("system", 0), ("mic", 2000)]
    assert list(speech.feed.call_args.args[2]) == [0.5, 0.5]
    assert [e["kind"] for e in events] == ["ready", "turn", "turn", "gap", "turn"]
    assert [e["id"] for e in events if e["kind"] == "turn"] == [1, 2, 3]
    speech.flush.assert_not_called()


@pytest.mark.parametrize("wire", [
    b"\x00", frame(2, 0), frame(0, 8, 1), frame(0, 8) + frame(0, 7, 1),
    frame(0, 0) + frame(0, 0), frame(0, 0) + frame(0, 0, 2)[:-1],
    frame(0, 0) + frame(0, 0, live.RATE + 1),
    frame(0, 0) + frame(0, 0, 2) + frame(0, 1, 1),
])
def test_invalid_frame_stops(wire):
    speech = Mock()
    speech.feed.return_value = []
    with pytest.raises(ValueError):
        live.stream_audio(io.BytesIO(wire), speech, lambda event: None)


def test_feed_file_gets_lines_and_gaps(tmp_path):
    path = tmp_path / "live" / "feed.jsonl"
    path.parent.mkdir()
    path.write_text("old call\n")
    feed = live.Feed("2026-12-17_1000-meet", path=str(path))
    wire = frame(0, 0) + frame(1, 0) + frame(0, 0, 3) + frame(0, 10, 2)
    speech = Mock()
    speech.feed.side_effect = lambda track, start, data: [{"track": track, "start": 1.0, "end": 2.5, "text": "Hi"}]
    live.stream_audio(io.BytesIO(wire), speech, lambda e: None, feed)
    feed.close()
    rows = [json.loads(x) for x in path.read_text().splitlines()]
    assert [r["kind"] for r in rows] == ["start", "line", "gap", "line", "end"]
    assert rows[0]["call"] == "2026-12-17_1000-meet"
    assert rows[1] == {**rows[1], "track": "mic", "start": 1.0, "end": 2.5, "text": "Hi"}
    assert oct(path.stat().st_mode & 0o777) == "0o600"
    assert oct(path.parent.stat().st_mode & 0o777) == "0o700"


def test_feed_never_writes_through_a_link(tmp_path):
    target = tmp_path / "elsewhere.txt"
    target.write_text("keep")
    (tmp_path / "live").mkdir()
    (tmp_path / "live" / "feed.jsonl").symlink_to(target)
    events = []
    feed = live.Feed("c", path=str(tmp_path / "live" / "feed.jsonl"), emit=events.append)
    feed.close()
    assert target.read_text() == "keep"   # the link itself was replaced, never written through
    assert not (tmp_path / "live" / "feed.jsonl").is_symlink()
    assert events == []


def test_feed_command_gets_the_same_lines(tmp_path):
    out = tmp_path / "got.jsonl"
    script = tmp_path / "on-line"
    script.write_text(f"#!{sys.executable}\nimport sys\nopen({str(out)!r}, 'w').write(sys.stdin.read())\n")
    script.chmod(0o755)
    assert live.feed_command({"liveFeedCommand": str(script)}) == str(script)
    feed = live.Feed("c", str(script), path=str(tmp_path / "live" / "feed.jsonl"))
    feed.line({"track": "system", "start": 0.5, "end": 1.0, "text": "שלום"})
    feed.close()
    rows = [json.loads(x) for x in out.read_text().splitlines()]
    assert [r["kind"] for r in rows] == ["start", "line", "end"]
    assert rows[1]["text"] == "שלום"


@pytest.mark.parametrize("value", [None, "", "relative/script", "/no/such/file", 5])
def test_feed_command_needs_an_absolute_executable(value, tmp_path):
    assert live.feed_command({"liveFeedCommand": value}) is None
    plain = tmp_path / "plain"
    plain.write_text("x")
    assert live.feed_command({"liveFeedCommand": str(plain)}) is None


def test_slow_command_skips_lines_without_blocking(tmp_path, monkeypatch):
    monkeypatch.setattr(live, "QUEUE", 2)
    feed = live.Feed("c", path=str(tmp_path / "f.jsonl"))
    feed.proc = Mock()   # a command that never reads: nothing drains the queue
    feed.lines = live.queue.Queue(maxsize=2)
    for i in range(5):
        feed.line({"track": "mic", "start": i, "end": i + 1, "text": str(i)})
    assert feed.skipped == 3
    assert [json.loads(feed.lines.get())["text"] for _ in range(2)] == ["3", "4"]
    feed.proc = None
    feed.close()


def test_bad_arguments_report_an_error(capsys):
    assert live.main(["--feed"]) == 1
    assert json.loads(capsys.readouterr().out) == {"kind": "error"}


def test_an_old_worker_never_writes_into_a_new_feed(tmp_path):
    path = str(tmp_path / "live" / "feed.jsonl")
    old = live.Feed("one", path=path)
    new = live.Feed("two", path=path)
    old.close()   # an earlier worker finishing after the next one started
    new.close()
    rows = [json.loads(x) for x in open(path).read().splitlines()]
    assert [(r["kind"], r.get("call")) for r in rows] == [("start", "two"), ("end", None)]


def test_unwritable_feed_and_bad_program_are_reported(tmp_path):
    blocked = tmp_path / "live"
    blocked.write_text("not a folder")
    events = []
    feed = live.Feed("c", str(tmp_path / "missing"), path=str(blocked / "feed.jsonl"), emit=events.append)
    feed.line({"track": "mic", "start": 0, "end": 1, "text": "x"})
    feed.close()
    assert events == [{"kind": "feed-failed"}, {"kind": "program-failed"}]


def test_sigterm_during_close_keeps_the_end_line(tmp_path):
    import os
    import signal
    import subprocess
    import textwrap
    home = tmp_path / "home"
    (home / "Library" / "Application Support" / "CallRecorder").mkdir(parents=True)
    stub = tmp_path / "stub"
    stub.mkdir()
    (stub / "live_speech.py").write_text("class Speech:\n    def feed(self, *a):\n        return []\n")
    script = textwrap.dedent(f"""
        import sys; sys.path.insert(0, {str(stub)!r}); sys.argv = ['live_assist.py', '--feed', 'c']
        import runpy; runpy.run_path({str(Path(live.__file__))!r}, run_name='__main__')
    """)
    env = dict(os.environ, HOME=str(home), CALLREC_CONFIG=str(tmp_path / "none.json"))
    import time
    for delay in (0, 0.00002, 0.00005) * 8:
        p = subprocess.Popen([sys.executable, "-c", script], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
        assert p.stdout.readline()   # ready
        p.stdin.close()
        if delay:
            time.sleep(delay)
        p.send_signal(signal.SIGTERM)
        p.wait(20)
        feed = home / "Library" / "Application Support" / "CallRecorder" / "live" / "feed.jsonl"
        kinds = [json.loads(x)["kind"] for x in feed.read_text().splitlines()]
        assert kinds == ["start", "end"]
