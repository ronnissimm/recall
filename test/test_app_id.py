"""The app's bundle id, which is also its LaunchAgent's label, is named in three places: CALLREC_ID
in scripts/updater-lib.sh (for every shell script), resources/Info.plist and
AppController.agentLabel. They must agree, and nothing else in the repo may name an id of its own
(not an old one either: a Mac installed under an old id is moved without naming it; see
test/updater/rename.sh), so changing the id stays a three-line change."""
import pathlib
import plistlib
import re
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent


def shell_id():
    m = re.findall(r'^CALLREC_ID="([^"$]+)"$', (ROOT / "scripts/updater-lib.sh").read_text(), re.M)
    assert len(m) == 1, "one CALLREC_ID=\"…\" line in scripts/updater-lib.sh"
    return m[0]


def test_the_three_places_agree():
    app_id = shell_id()
    assert re.fullmatch(r"[a-z0-9]+(\.[a-z0-9]+){2,}", app_id)
    with open(ROOT / "resources/Info.plist", "rb") as f:
        assert plistlib.load(f)["CFBundleIdentifier"] == app_id
    swift = (ROOT / "Sources/CallRecorder/AppController.swift").read_text()
    assert re.findall(r'static let agentLabel = "([^"]+)"', swift) == [app_id]


def test_scripts_take_it_from_the_one_place():
    app_id = shell_id()
    for name in ("install.sh", "uninstall.sh", "auto-update.sh"):
        text = (ROOT / "scripts" / name).read_text()
        assert app_id not in text, f"scripts/{name} must use CALLREC_ID, not the id itself"
    assert 'LABEL="$CALLREC_ID"' in (ROOT / "scripts/install.sh").read_text()
    assert 'LABEL="${CALLREC_ID:-' in (ROOT / "scripts/uninstall.sh").read_text()


def test_nothing_names_another_id():
    """Every reverse-DNS name that looks like this app's (…callrecorder…) is today's id or its
    updater's, in code, tests and docs alike."""
    app_id = shell_id()
    files = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.split("\0")
    seen = set()
    for name in filter(None, files):
        try:
            text = (ROOT / name).read_text(encoding="utf-8")
        except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
            continue
        for m in re.finditer(r"(?<![\w.@/-])(?:[A-Za-z][\w-]*\.)+[\w-]*callrecorder[\w-]*(?:\.[A-Za-z][\w-]*)*", text, re.I):
            word = m.group(0)
            # (file names: the signing keychain, a Python module)
            if re.search(r"\.(keychain-db|keychain|py|sh|json|md|plist)$", word):
                word = word.rsplit(".", 1)[0]
                if "." not in word:
                    continue
            seen.add(word)
            assert word in (app_id, app_id + ".updater"), f"{name}: {m.group(0)!r} is not the app's id ({app_id})"
    assert app_id in seen and app_id + ".updater" in seen


def test_docs_name_todays_id():
    app_id = shell_id()
    assert f"tccutil reset All {app_id}; defaults delete {app_id}" in (ROOT / "docs" / "GUIDE.md").read_text()
    assert f"{app_id}.updater" in (ROOT / "docs/DETAILS.md").read_text()
