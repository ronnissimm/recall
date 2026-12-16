import io
from pathlib import Path
import sys
import threading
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


def test_lag_and_close_discard_queued_work():
    blocked, release = threading.Event(), threading.Event()
    gate = Mock()
    events = []

    def consider(turn, *, cancelled):
        blocked.set()
        assert release.wait(5)
        return {"action": "retrieve"}

    gate.consider.side_effect = consider
    decisions = live.Decisions(gate, events.append)
    decisions.offer({"id": 1})
    assert blocked.wait(5)
    decisions.offer({"id": 2})
    decisions.offer({"id": 3})
    decisions.stop()
    release.set()
    decisions.thread.join(5)
    assert not decisions.thread.is_alive()
    assert events == [{"kind": "missed"}]
    gate.consider.assert_called_once_with({"id": 1}, cancelled=decisions.stopped.is_set)


def test_bad_model_disables_assessments_without_revealing_text():
    gate = Mock()
    gate.consider.side_effect = ValueError("sensitive text")
    events = []
    decisions = live.Decisions(gate, events.append)
    decisions.offer({"id": 1})
    decisions.thread.join(5)
    decisions.offer({"id": 2})
    assert events == [{"kind": "unavailable"}]
    assert gate.consider.call_count == 1


def test_close_during_model_check_prevents_transmission(monkeypatch):
    import live_decision as decision
    conn = Mock()
    monkeypatch.setattr(decision.http.client, "HTTPConnection", Mock(return_value=conn))
    events = []
    decisions = live.Decisions(decision.Gate("clef"), events.append)

    def model_list():
        decisions.stop()
        return Mock(status=200, read=lambda: b'{"models":[{"key":"cloudflare_clef-flash",'
                    b'"type":"decision","decision_type":"clef","format":"gguf","architecture":"clef"}]}')

    conn.getresponse.side_effect = model_list
    decisions.offer(dict(id=1, start=0, end=1, track="system", text="Check our agreement"))
    decisions.thread.join(5)
    assert not decisions.thread.is_alive()
    conn.request.assert_called_once_with("GET", "/api/v1/models")
    assert not events
