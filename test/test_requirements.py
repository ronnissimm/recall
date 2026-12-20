"""The Python packages the installer puts in the venv: requirements.txt names the ones we choose,
requirements.lock pins those and everything they depend on by hash, and install.sh installs only
from the lock, hashes required."""
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def read(name):
    with open(os.path.join(ROOT, name), encoding="utf-8") as f:
        return f.read()


def norm(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def entries(text):
    """{package: (version, number of hashes)} of a pip requirements file with hashes."""
    out = {}
    for block in re.split(r"\n(?=[A-Za-z0-9])", "\n" + "\n".join(l for l in text.splitlines() if not l.startswith("#"))):
        m = re.match(r"\s*([A-Za-z0-9_.-]+)==([^\s;\\]+)", block)
        if m:
            out[norm(m.group(1))] = (m.group(2), len(re.findall(r"--hash=sha256:[0-9a-f]{64}\b", block)))
    return out


def test_the_lock_pins_what_requirements_txt_names():
    lock = entries(read("requirements.lock"))
    chosen = [l.strip() for l in read("requirements.txt").splitlines() if l.strip() and not l.startswith("#")]
    assert chosen
    for line in chosen:
        name, version = line.split("==")
        assert lock.get(norm(name), ("", 0))[0] == version, f"{line}: make requirements.lock again (see its first lines)"


def test_every_locked_package_has_a_hash():
    for name in ("requirements.lock", "requirements-pip.lock"):
        got = entries(read(name))
        assert got, name
        for pkg, (version, hashes) in got.items():
            assert hashes >= 1, f"{name}: {pkg}=={version} has no hash"
    assert list(entries(read("requirements-pip.lock"))) == ["pip"]
    assert len(entries(read("requirements.lock"))) > 30   # the packages ours depend on are in it too


def test_the_installer_installs_only_with_hashes():
    sh = read("scripts/install.sh")
    body = sh[sh.index("setup_venv() {"):sh.index("swap_venv() {")]
    installs = [l for l in body.splitlines() if "pip install" in l and not l.lstrip().startswith(("#", "die", "elif", "else"))]
    assert installs and all("--require-hashes" in l for l in installs), installs
    assert "--upgrade pip" not in body and "requirements.txt" not in body
    assert body.count('pip_locked "$PY" "$REQ"') == 1 and 'pip_locked "$V.new/bin/python" "$REQ"' in body
