"""Live Explain / Summarize (pipeline/explain.py): how the stretch is named and how much room a
summary gets as presses double the lookback."""
import explain


def test_explain_cannot_switch_a_local_request_to_cli(tmp_path, monkeypatch, capsys):
    import ai
    import cfg
    import json
    import sys
    monkeypatch.setattr(ai, "stop_with_children", lambda: None)
    monkeypatch.setattr(cfg, "load", lambda: {"ownerName": "Alex", "aiProvider": "claude"})
    monkeypatch.setattr(cfg, "external_access_approved", lambda: True)
    monkeypatch.delenv("CALLREC_LOCAL_JOB", raising=False)
    monkeypatch.setattr(sys, "argv", ["explain.py", str(tmp_path), "Alex", "", ""])
    explain.main()
    assert "off" in json.loads(capsys.readouterr().out)["answer"]


def test_span_names_the_stretch():
    assert explain.span(30) == "30 seconds"
    assert explain.span(60) == "1 minute"
    assert explain.span(120) == "2 minutes"
    assert explain.span(960) == "16 minutes"


def test_summary_grows_with_the_lookback_but_stays_short():
    sizes = [explain.summary_size(s) for s in (60, 120, 240, 480, 960)]
    assert sizes[0] == (3, 100)
    assert [b for b, _ in sizes] == sorted(b for b, _ in sizes)
    assert max(w for _, w in sizes) <= 160


def test_prompts_fill_in():
    for p in (explain.SYSTEM, explain.SUMMARY):
        p.format(owner="Dana", about="x", language="Answer in English.", span="2 minutes", bullets=4, words=120)


def test_labels_only_start_lines():
    """Seen live: the card's "heard" text read "…so we Them: use it daily": segments were joined
    with spaces. Turns are merged per speaker and the label starts each line."""
    import explain
    segs = [{"speaker": "Them", "text": " We moved to"}, {"speaker": "Them", "text": "Istio last year. "},
            {"speaker": "Alex", "text": "Right."}, {"speaker": "Them", "text": "And it broke twice."}]
    lines = explain.turns(segs)
    assert lines == ["Them: We moved to Istio last year.", "Alex: Right.", "Them: And it broke twice."]
    heard = explain.heard_text(lines)
    assert heard.split("\n") == lines[-2:]
    assert all(l.count("Them: ") + l.count("Alex: ") == 1 for l in heard.split("\n"))


def test_heard_text_keeps_the_newest_and_stays_short():
    import explain
    long = "Them: " + "word " * 200
    out = explain.heard_text(["Alex: an old question", long.strip(), "Alex: sorry, what was that?"])
    assert out == "Alex: sorry, what was that?"
    one = explain.heard_text([long.strip()])
    assert one.startswith("Them: …") and len(one) < 240 and "\n" not in one


def test_prompts_keep_to_what_was_heard():
    import explain
    for p in (explain.SYSTEM, explain.SUMMARY):
        assert "Only what was heard" in p and "never add a detail it doesn't hold" in p
    assert '"Them:" lines are everyone else' in explain.SYSTEM


def test_the_answer_comes_from_the_json_result_and_its_tokens_are_counted_for_the_call(tmp_path, monkeypatch, capsys):
    import json
    import subprocess
    import ai
    import explain
    import usage
    import cfg
    settings = tmp_path / "config.json"
    settings.write_text(json.dumps({"externalAccessApproved": True, "ownerName": "Alex"}))
    monkeypatch.setattr(cfg, "config_path", lambda: str(settings))
    monkeypatch.setattr(cfg, "load", lambda: json.loads(settings.read_text()))
    monkeypatch.setattr(ai, "stop_with_children", lambda: None)
    monkeypatch.setattr(explain, "transcribe", lambda work, owner: ["Them: we use ICTO mesh"])
    seen = {}

    def run(args, **kw):
        seen["args"] = args
        out = {"type": "result", "result": "Istio mesh — a service mesh", "total_cost_usd": 0.01,
               "usage": {"input_tokens": 300, "output_tokens": 40}}
        return subprocess.CompletedProcess(args, 0, json.dumps(out), "")
    monkeypatch.setattr(explain.subprocess, "run", run)
    call = tmp_path / "call"
    call.mkdir()
    monkeypatch.setattr("sys.argv", ["explain.py", str(tmp_path), "Alex", "/bin/claude", "sonnet", "Meet", "explain", "30", str(call)])
    explain.main()
    assert json.loads(capsys.readouterr().out)["answer"] == "Istio mesh — a service mesh"
    assert seen["args"][seen["args"].index("--output-format") + 1] == "json"
    s = usage.summary(str(call))
    assert s["steps"][0]["step"] == "explain" and s["tokens"] == 340
    # Without a call folder (the command line's explain), nothing is written.
    monkeypatch.setattr("sys.argv", ["explain.py", str(tmp_path), "Alex", "/bin/claude", "sonnet", "Meet", "summarize", "30"])
    explain.main()
    assert usage.summary(str(call))["runs"] == 1
