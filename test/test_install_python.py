"""install.sh on a Mac with no new enough Python: it fetches one pinned file for the app, and takes
nothing else in its place. And it asks the owner to sign in only when that is needed."""
import hashlib
import os
import re
import subprocess
import tarfile

import pytest

from conftest import HERE

SH = open(os.path.join(os.path.dirname(HERE), "scripts", "install.sh"), encoding="utf-8").read()


def function(name):
    return re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", SH, re.S | re.M).group(0)


@pytest.fixture
def mac(tmp_path):
    """own_python() with a `curl` that hands over tmp_path/served.tar.gz."""
    (tmp_path / "bin").mkdir()
    curl = tmp_path / "bin" / "curl"
    curl.write_text('#!/bin/sh\necho x >> "$T/fetched"\nwhile [ $# -gt 1 ]; do [ "$1" = -o ] && out="$2"; shift; done\n'
                    '[ -f "$T/served.tar.gz" ] && cp "$T/served.tar.gz" "$out"\n')
    curl.chmod(0o755)
    sha = tmp_path / "bin" / "shasum"   # (not on every Linux)
    sha.write_text('#!/bin/sh\nexec sha256sum "$3"\n')
    sha.chmod(0o755)

    def serve(script="#!/bin/sh\nexit 0\n"):
        d = tmp_path / "make" / "python" / "bin"
        d.mkdir(parents=True, exist_ok=True)
        (d / "python3.12").write_text(script)
        (d / "python3.12").chmod(0o755)
        with tarfile.open(tmp_path / "served.tar.gz", "w:gz") as t:
            t.add(tmp_path / "make" / "python", "python")
        return hashlib.sha256((tmp_path / "served.tar.gz").read_bytes()).hexdigest()

    def run(sha256):
        code = f'set -euo pipefail\nSUPPORT="$T/Support Dir"; PY_URL=https://example.invalid/x; PY_SHA={sha256}\n{function("own_python")}\nif own_python; then echo GOT; else echo NONE; fi\n'
        r = subprocess.run(["/bin/bash", "-c", code], capture_output=True, text=True,
                           env={**os.environ, "T": str(tmp_path), "PATH": f"{tmp_path}/bin:{os.environ['PATH']}"})
        return r.stdout.split()[-1], r.stderr
    run.serve, run.support, run.fetched = serve, tmp_path / "Support Dir", tmp_path / "fetched"
    return run


def test_the_pinned_python_is_put_in_place_and_used_again(mac):
    sha = mac.serve()
    assert mac(sha)[0] == "GOT"
    assert os.listdir(mac.support) == ["python"]   # no leftovers
    assert mac(sha)[0] == "GOT" and mac.fetched.read_text().count("x") == 1


def test_another_file_is_refused(mac):
    mac.serve()
    got, err = mac("0" * 64)
    assert got == "NONE" and "hash differs" in err and os.listdir(mac.support) == []


def test_no_download_or_a_python_that_does_not_run_is_said(mac):
    got, err = mac("0" * 64)
    assert got == "NONE" and "could not download" in err
    got, err = mac(mac.serve("#!/bin/sh\nexit 1\n"))
    assert got == "NONE" and "does not run" in err and os.listdir(mac.support) == []


def test_the_download_is_one_pinned_release_file():
    url = re.search(r'^PY_URL="(.*)"$', SH, re.M).group(1)
    assert re.fullmatch(r"https://github\.com/astral-sh/python-build-standalone/releases/download/\d{8}/cpython-3\.12\.\d+%2B\d{8}-aarch64-apple-darwin-install_only_stripped\.tar\.gz", url)
    assert re.search(r"^PY_SHA=[0-9a-f]{64}$", SH, re.M)


@pytest.mark.parametrize("claude, codex, used, asked", [
    ("out", None, "", "claude auth login"),
    ("in", None, "", ""),
    (None, "out", "", "codex login"),
    (None, "in", "", ""),
    ("out", "in", "", ""),               # one that works is enough
    ("in", "out", "", ""),
    ("out", "out", "", "claude auth login"),
    ("out", "in", "claude", "claude auth login"),   # the one the owner chose
    ("in", "out", "openai", "codex login"),
])
def test_sign_in_is_asked_only_when_needed(tmp_path, claude, codex, used, asked):
    paths = {}
    for name, state in (("claude", claude), ("codex", codex)):
        if state:
            f = tmp_path / name
            f.write_text(f'#!/bin/sh\ncase "$*" in *status*) [ {state} = in ] ;; *) echo "{name} $*" >> "{tmp_path}/asked" ;; esac\n')
            f.chmod(0o755)
        paths[name] = str(tmp_path / name) if state else ""
    # (no terminal and no plutil here: both are stood in for)
    body = function("sign_in").replace("[ -t 0 ]", "true").replace("/usr/bin/plutil", "plutil")
    code = (f'set -euo pipefail\nUPDATE=0; SUPPORT=/nonexistent; CLAUDE="{paths["claude"]}"; CODEX="{paths["codex"]}"\n'
            f'plutil() {{ if [ "$2" = aiProvider ] && [ -n "{used}" ]; then printf %s "{used}"; else echo "no value at that key path"; return 1; fi; }}\n{body}\nsign_in\n')
    r = subprocess.run(["/bin/bash", "-c", code], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    log = tmp_path / "asked"
    assert (log.read_text().strip() if log.exists() else "") == asked


def test_signing_in_comes_before_the_long_steps():
    order = [SH.rindex(f"\n{s}\n") for s in ("check_prereqs", "sign_in", "take_lock")]
    assert order == sorted(order)
