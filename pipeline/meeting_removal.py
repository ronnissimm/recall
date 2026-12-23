"""Preview or permanently remove selected files inside one recorded call folder."""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cfg  # noqa: E402
from merge_parts import FOLDER  # noqa: E402

LABELS = {
    "media": "Audio and video",
    "screens": "Screenshots and frame indexes",
    "transcript": "Transcripts, speaker labels, local voice samples and review",
    "summary": "Notes, summary, coaching, draft, results and review",
    "brief": "Brief copies inside the call folder",
}
ALL = set(LABELS) | {"forget"}
TRANSCRIPT = {"transcript.json", "transcript.md", "transcript.txt", ".transcript-labels.md",
              ".transcript-own.md", ".transcript-own.json", ".transcript-untrimmed.md",
              ".transcript-untrimmed.json", "speakers.json", ".speaker-names.json", "explains.md",
              ".voices.json", "audio_analysis.md", ".trim.json"}
SUMMARY = {"summary.md", "notes.json", "feedback.md", "moments.json", "followup.json", "result.json",
           "call.json", "personal.json", ".personal-remarks.json", "ask.json", "analysis_output.json",
           "claude_output.json", "analysis/done.json"}
AUDIO = re.compile(r"[.]?(?:mic|system)(?:[-.](?:part)?[0-9]+|[.](?:16k|feat))?[.](?:wav|m4a)")
TEMP = r"[.]tmp[0-9]+[.][a-f0-9]{16}"
FRAME = r"(?:who-(?:speaker-|(?:speaker-)?in-the-room-)(?:[0-9]+-)?)?(?:[0-9]+-)?[0-9]{2}-[0-9]{2}[.]jpg"
DIRECTORY = os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW


class Refused(Exception):
    """Only fixed messages may reach the UI."""


def category(path, choices):
    if "forget" in choices:
        return "forget"
    name = path.removeprefix("analysis/").removesuffix(".copying")
    if name == "keyframes.json" or re.fullmatch(
            rf"(?:frames|keyframes)/(?:{FRAME}|index[.]md|[.](?:times|stills)[.]json)", path):
        return "screens"
    if path.startswith(".live/"):
        if AUDIO.fullmatch(path[6:]):
            return "media"
        if re.fullmatch(rf"(?:mic|system)[.]json(?:{TEMP})?", path[6:]):
            return "transcript"
        return None
    if AUDIO.fullmatch(name) or re.fullmatch(r"screen(?:[-.](?:part)?[0-9]+)?[.]mp4", name):
        return "media"
    if name in TRANSCRIPT or (name == "review.html" and "transcript" in choices):
        return "transcript"
    if name in SUMMARY or path in SUMMARY or name == "review.html":
        return "summary"
    if name in {"brief.md", "brief.json", "prep.md"} or re.fullmatch(r"prep[.]md" + TEMP, name):
        return "brief"
    return None


def _stat(fd, name):
    return os.stat(name, dir_fd=fd, follow_symlinks=False)


def _signature(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


@contextlib.contextmanager
def _directory(name, parent=None):
    fd = os.open(name, DIRECTORY, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


@contextlib.contextmanager
def _lock(call):
    try:
        os.mkdir(".lock", 0o700, dir_fd=call)
    except FileExistsError:
        raise Refused("This call is busy. Try again when processing finishes.")
    try:
        with _directory(".lock", call) as lock:
            owner = os.open("owner", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=lock)
            try:
                with os.fdopen(owner, "w") as f:
                    f.write(f"{os.getpid()}\n")
                yield
            finally:
                os.unlink("owner", dir_fd=lock)
    finally:
        os.rmdir(".lock", dir_fd=call)


def _inventory(stack, call, locked):
    # Hold each parent open so that moving a directory or replacing it with a link
    # cannot redirect a later rename through a different parent.
    parents = {"": call}
    items = {}
    device = os.fstat(call).st_dev

    def scan(prefix):
        fd = parents[prefix]
        for name in sorted(os.listdir(fd)):
            path = prefix + name
            if path == ".lock" and locked:
                continue
            if path == ".lock" or path.startswith((".lock.", ".removing-")):
                raise Refused("This call is busy or an earlier removal needs attention.")
            info = _stat(fd, name)
            if info.st_dev != device:
                raise Refused("The folder contains another volume.")
            items[path] = _signature(info)
            if stat.S_ISDIR(info.st_mode):
                child = stack.enter_context(_directory(name, fd))
                if not os.path.samestat(info, os.fstat(child)):
                    raise Refused("The call changed. Preview it again.")
                parents[path + "/"] = child
                scan(path + "/")
            elif not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise Refused("The folder contains a link or special file. Nothing can be removed safely.")

    scan("")
    return parents, items


def _check(call, items, choices):
    files = {p for p, sig in items.items() if stat.S_ISREG(sig[2])}
    if not {"meta.json", ".recorded"} <= files:
        raise Refused("Choose a finished recording.")
    if {".merged", ".parts.json", ".continued"} & items.keys():
        raise Refused("Calls recorded in several parts cannot be deleted here.")
    with os.fdopen(os.open("meta.json", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=call)) as f:
        meta = json.load(f)
    if not isinstance(meta, dict) or meta.get("continues") or meta.get("parts"):
        raise Refused("Choose a single recording with valid call details.")
    if ({".deliver-pending", ".short", ".asking"} & items.keys() or any(p.startswith(".waiting-") for p in items)
            or ("forget" not in choices and ".filed" not in files)):
        raise Refused("Wait for filing and delivery to finish before removing these files.")
    return sorted(files)


def _location(parents, path):
    folder, _, name = path.rpartition("/")
    return parents[folder + "/" if folder else ""], name


def _verify_staged(parents, items, targets, stage, temp):
    expected = set(items) - set(targets)
    remaining = set()
    for prefix, fd in parents.items():
        for name in os.listdir(fd):
            path = prefix + name
            if path in {".lock", stage}:
                continue
            current = _signature(_stat(fd, name))
            original = items.get(path)
            if path not in expected or (current != original and
                                        not (stat.S_ISDIR(current[2]) and current[:3] == original[:3])):
                raise Refused("The call changed. Preview it again.")
            remaining.add(path)
    if remaining != expected:
        raise Refused("The call changed. Preview it again.")
    for slot, path in enumerate(targets):
        info = _stat(temp, str(slot))
        if info.st_nlink != 1 or _signature(info)[:-1] != items[path][:-1]:
            raise Refused("The call changed. Preview it again.")


def _remove(call, parents, items, targets, whole):
    # Never recursively delete a path. Only unlink entries that were in the preview.
    stage = ".removing-" + secrets.token_hex(12)
    os.mkdir(stage, 0o700, dir_fd=call)
    moved = []
    try:
        with _directory(stage, call) as temp:
            try:
                for path in targets:
                    parent, name = _location(parents, path)
                    if _signature(_stat(parent, name)) != items[path]:
                        raise Refused("The call changed. Preview it again.")
                    slot = str(len(moved))
                    os.rename(name, slot, src_dir_fd=parent, dst_dir_fd=temp)
                    moved.append((parent, name, slot))
                _verify_staged(parents, items, targets, stage, temp)
            except BaseException:
                for parent, name, slot in reversed(moved):
                    if name in os.listdir(parent):
                        raise Refused("A file changed during removal. Check the hidden staging folder.")
                    os.rename(slot, name, src_dir_fd=temp, dst_dir_fd=parent)
                raise
            for _, _, slot in moved:
                os.unlink(slot, dir_fd=temp)
    finally:
        os.rmdir(stage, dir_fd=call)
    for prefix in reversed(parents):
        if prefix and (whole or prefix in {"frames/", "keyframes/", ".live/", "analysis/"}):
            if not os.listdir(parents[prefix]) and (whole or any(p.startswith(prefix) for p in targets)):
                parent, name = _location(parents, prefix[:-1])
                if os.path.samestat(_stat(parent, name), os.fstat(parents[prefix])):
                    os.rmdir(name, dir_fd=parent)


def run(folder, selections, token="", reserved=""):
    choices = set(selections.split(","))
    if reserved or not choices <= ALL or ("forget" in choices and choices != ALL):
        raise Refused("Choose valid categories to delete.")
    path = Path(folder)
    with open(cfg.config_path()) as f:
        config = json.load(f)
    root = Path(config.get("recordingsDir", "~/CallRecordings")).expanduser()
    if not root.is_absolute() or ".." in root.parts or path.parent != root or not FOLDER.fullmatch(path.name):
        raise Refused("Choose a call directly inside the recordings folder.")
    whole = "forget" in choices
    with _directory(root) as base, _directory(path.name, base) as call, contextlib.ExitStack() as stack:
        with _lock(call) if token else contextlib.nullcontext():
            parents, items = _inventory(stack, call, bool(token))
            files = _check(call, items, choices)
            targets = {p: key for p in files if (key := category(p, choices)) in choices}
            identity = [str(path), _signature(os.fstat(call))[:2], sorted(choices), items, targets]
            digest = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
            if token and token != digest:
                raise Refused("The call or selection changed. Preview it again.")
            if not targets:
                raise Refused("No matching files in this folder. Briefs saved separately are outside its scope.")
            lines = ["Permanently deleted" if token else "Selected for permanent deletion"]
            if whole:
                lines.append(f"The entire call folder, including all {len(files)} files and any personal additions.")
            else:
                for key, label in LABELS.items():
                    if key in choices:
                        lines.append(f"{label}: {list(targets.values()).count(key)} files")
                lines.append("Other files remain. Logs and retained notes may contain excerpts.")
            lines.append("Learned data, separately saved briefs and all copies outside this folder remain.")
            if token:
                if not os.path.samestat(_stat(base, path.name), os.fstat(call)):
                    raise Refused("The call changed. Preview it again.")
                _remove(call, parents, items, targets, whole)
        if token and whole:
            if not os.path.samestat(_stat(base, path.name), os.fstat(call)):
                raise Refused("The folder changed during removal. Check the recordings folder.")
            os.rmdir(path.name, dir_fd=base)
    return {"token": digest, "lines": lines}


def main(args):
    try:
        return run(*args)
    except Refused as exc:
        return {"error": str(exc)}
    except Exception:
        return {"error": "Could not finish safely. Check the call folder for partial changes before retrying."}


if __name__ == "__main__":
    print(json.dumps(main(sys.argv[1:])))
