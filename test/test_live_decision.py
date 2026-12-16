import json
from unittest.mock import Mock

import pytest

import live_decision as decision


def turn(text, at=0, track="system"):
    return {"start": at, "end": at + 1, "track": track, "text": text}


@pytest.fixture(autouse=True)
def http(monkeypatch):
    factory = Mock()
    monkeypatch.setattr(decision.http.client, "HTTPConnection", factory)
    return factory


@pytest.mark.parametrize("text, expected", [
    ("Our ARR is £3.4m.", "capture"),
    ("We signed the contract.", "capture"),
    ("What do you mean by retention?", "clarify"),
    ("Can you look up the signed agreement?", "retrieve"),
    ("I’ll send the deck tomorrow.", "action"),
    ("I will not send the deck.", "ignore"),
    ("Thank you.", "ignore"),
    ("Agreed.", "ignore"),
    ("", "ignore"),
])
def test_rules_are_offline(http, text, expected):
    assert decision.Gate("rules").consider(turn(text))["action"] == expected
    http.assert_not_called()


def test_recent_context_is_local_to_one_call_and_expires():
    gate = decision.Gate("rules", context_seconds=10)
    assert gate.consider(turn("We have 57 paying customers."))["action"] == "capture"
    assert gate.consider(turn("WE HAVE 57 PAYING CUSTOMERS!", 1, "mic"))["reason"] == "duplicate"
    assert gate.consider(turn("We have 58 paying customers.", 2))["action"] == "capture"
    question = "How many paying customers do you have?"
    assert gate.consider(turn(question, 3, "mic"))["reason"] == "answered"
    assert decision.Gate("rules").consider(turn(question))["action"] == "clarify"
    assert gate.consider(turn(question, 15, "mic"))["action"] == "clarify"


def test_invalid_turns_do_not_call_model(http):
    with pytest.raises(ValueError):
        decision.Gate("other")
    for bad in [None, {}, {"track": "other"}, {"start": -1}, {"end": False}, {"end": float("nan")}, {"text": []}]:
        with pytest.raises(ValueError):
            decision.Gate("clef").consider({**turn("test"), **bad} if bad else bad)
    http.assert_not_called()


def response(data, status=200):
    return Mock(status=status, read=lambda: json.dumps(data).encode())


MODEL = {"key": "cloudflare_clef-flash", "type": "decision", "decision_type": "clef", "format": "gguf", "architecture": "clef"}
TAGS = {"models": [MODEL]}


def result():
    return {"model": MODEL["key"], "usage": {"input_tokens": 100, "output_tokens": 1},
            "answers": {"decision": {
                "type": "choice", "choice": "capture", "explanation": "private text",
                "probabilities": {k: int(k == "capture") for k in decision.CRITERIA},
            }}}


def test_typed_protocol_and_minimal_context(http, monkeypatch):
    monkeypatch.setenv("HTTP_PROXY", "http://proxy.invalid")
    conn = http.return_value
    conn.getresponse.side_effect = [response(TAGS), response(result())] * 2
    gate = decision.Gate("clef", timeout=2)
    first = turn("One claim")
    assert gate.consider({**first, "unrelated": "private"}) == {"action": "capture", "reason": "clef_capture"}
    assert gate.consider(turn("One claim!", 1))["reason"] == "duplicate"
    second = turn("Second claim", 2, "mic")
    gate.consider(second)
    assert len(http.call_args_list) == 2
    for call in http.call_args_list:
        assert call.args == ("127.0.0.1", 1234) and call.kwargs == {"timeout": 2}
    calls = conn.request.call_args_list
    assert [call.args[:2] for call in calls] == [("GET", "/api/v1/models"), ("POST", "/v1/systemone")] * 2
    payload = json.loads(calls[-1].args[2])
    assert payload["model"] == MODEL["key"]
    assert json.loads(payload["state"]) == {"recent": [["system", "One claim"]], "current": ["mic", "Second claim"]}
    question = payload["questions"]["decision"]
    assert question["type"] == "choice"
    assert set(question["criteria"]) == {"ignore", "capture", "clarify", "retrieve", "action"}
    assert conn.close.call_count == 2


@pytest.mark.parametrize("models", [[], [MODEL, MODEL], [{"name": "another"}],
                                    [{**MODEL, "remote_host": "cloud.invalid"}], [{**MODEL, "type": "llm"}]])
def test_no_turn_sent_without_local_model(http, models):
    conn = http.return_value
    conn.getresponse.return_value = response({"models": models})
    with pytest.raises(ValueError, match="unavailable"):
        decision.Gate("clef").consider(turn("private"))
    conn.request.assert_called_once_with("GET", "/api/v1/models")


def test_rejects_bad_choices_and_invalid_responses(http):
    conn = http.return_value
    for field, value in [("choice", "private"), ("choice", "ignore"), ("type", "text"),
                         ("probabilities", {}), ("probabilities", dict.fromkeys(decision.CRITERIA, True)),
                         ("probabilities", dict.fromkeys(decision.CRITERIA, float("nan"))),
                         ("probabilities", dict.fromkeys(decision.CRITERIA, 1))]:
        bad = result()
        bad["answers"]["decision"][field] = value
        conn.getresponse.side_effect = [response(TAGS), response(bad)]
        with pytest.raises(ValueError, match="^Local decision unavailable$"):
            decision.Gate("clef").consider(turn("private"))
    for failed in [TimeoutError(), response({}, 302), response({**result(), "usage": None}),
                   response({**result(), "model": "other"}), Mock(status=200, read=lambda: b"{")]:
        conn.getresponse.side_effect = [response(TAGS), failed]
        with pytest.raises(ValueError, match="^Local decision unavailable$"):
            decision.Gate("clef").consider(turn("private"))


def test_batch_rejection_retries_without_history(http):
    conn = http.return_value
    failed = Mock(status=500, read=lambda: b"")
    conn.getresponse.side_effect = [response(TAGS), response(result()), response(TAGS), failed, response(result())]
    gate = decision.Gate("clef")
    gate.consider(turn("Prior statement"))
    assert gate.consider(turn("New statement", 3))["action"] == "capture"
    states = [json.loads(json.loads(call.args[2])["state"]) for call in conn.request.call_args_list[-2:]]
    assert states[0]["current"] == states[1]["current"] == ["system", "New statement"]
    assert states[0]["recent"] and not states[1]["recent"]
