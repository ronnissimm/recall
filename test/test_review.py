import json
import os
import sys

import pytest


@pytest.fixture
def call(tmp_path):
    d = tmp_path / "call"
    d.mkdir()
    (d / "meta.json").write_text(json.dumps({"title": "</script><script>alert(1)</script>", "startedAt": "2026-01-02T10:30"}))
    (d / "transcript.json").write_text(json.dumps({"turns": [
        {"start": 1, "end": 2, "speaker": "Speaker 1", "text": "</script><img src=x onerror=alert(1)>   {{DATA}}"}]}))
    (d / "speakers.json").write_text(json.dumps({"Speaker 1": "<b>Dana</b>"}))
    return d


def render(d, monkeypatch):
    import review
    monkeypatch.setattr(sys, "argv", ["review.py", str(d)])
    review.main()
    return (d / "review.html").read_text()


@pytest.mark.parametrize("url,shown", [
    ("https://www.notion.so/Call-" + "1a" * 16, True),
    ("https://attacker.example/notion.so/", False),
    ("javascript:alert(1)", False),
])
def test_notion_link_only(call, monkeypatch, url, shown):
    (call / "result.json").write_text(json.dumps({"filed": True, "notion_url": url, "title": "<i>t</i>"}))
    page = render(call, monkeypatch)
    assert (json.dumps(url)[1:-1].replace("&", "\\u0026") in page) == shown
    assert "<i>t</i>" not in page and "&lt;i&gt;t&lt;/i&gt;" in page


def test_escaping(call, monkeypatch):
    page = render(call, monkeypatch)
    assert "<script>alert(1)" not in page
    assert "<img src=x" not in page and "<b>Dana</b>" not in page
    assert " " not in page
    assert page.count("{{DATA}}") == 1   # the line's own text, not substituted a second time


@pytest.mark.parametrize("files,result,link,status", [
    ({}, None, "", "still being filed"),
    ({".asking": ""}, None, "", "File to team or Keep private"),
    ({"waiting.json": json.dumps({"notion_url": "https://www.notion.so/Call-" + "2b" * 16})}, None, "https://www.notion.so/Call-" + "2b" * 16, "still writing"),
    ({".other-mac.json": json.dumps({"waiting_for": "Dana's Mac", "notion_url": "https://app.notion.com/p/" + "3c" * 16}), ".was-waiting": ""},
     None, "https://app.notion.com/p/" + "3c" * 16, "Dana's Mac is still writing"),
    ({}, {"local": True}, "", "Kept on this Mac"),
    ({}, {"filed": True, "notion_url": "https://www.notion.so/Call-" + "1a" * 16}, "https://www.notion.so/Call-" + "1a" * 16, ""),
    ({}, {"filed": True}, "", "no Notion link"),
    ({".needs-setup": ""}, None, "", "no Notion database"),
    ({".failed-3": ""}, None, "", "Try filing again"),
])
def test_says_why_there_is_no_notion_link(call, files, result, link, status, monkeypatch):
    import cfg
    monkeypatch.setattr(cfg, "load", lambda: {"externalAccessApproved": True, "aiProvider": "claude"})
    import review
    for n, body in files.items():
        (call / n).write_text(body)
    got_link, got_status = review.notion_status(str(call), result or {})
    assert got_link == link
    assert status in got_status if status else got_status == ""


@pytest.mark.parametrize("body", ['[{"filed": true}]', '"filed"', "3", "null"])
def test_result_that_is_not_an_object_counts_as_none(call, monkeypatch, body):
    import review
    (call / "result.json").write_text(body)
    assert "<html" in render(call, monkeypatch).lower()
    assert review.notion_status(str(call), json.loads(body)) == review.notion_status(str(call), {})


def test_local_review_never_recommends_cli_setup(call, monkeypatch):
    import cfg
    import review
    monkeypatch.setattr(cfg, "load", lambda: {"llmBackend": "openai", "aiProvider": "claude"})
    (call / ".needs-setup").touch()
    _, status = review.notion_status(str(call), {})
    assert "model settings" in status and "Claude" not in status


def test_no_call_folder_prints_usage(tmp_path):
    from conftest import run_py
    for args in ((), (str(tmp_path / "nope"),), ("a", "b")):
        rc, out, err = run_py("review.py", *args)
        assert rc == 2 and "usage: review.py <call dir>" in err and "Traceback" not in err


def test_page_is_private(call, monkeypatch):
    render(call, monkeypatch)
    assert os.stat(call / "review.html").st_mode & 0o777 == 0o600
    os.chmod(call / "review.html", 0o644)      # one written by an older version
    render(call, monkeypatch)
    assert os.stat(call / "review.html").st_mode & 0o777 == 0o600
