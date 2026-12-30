"""Preview, then permanently delete, chosen files of one recorded call (Delete call data… on Home).

  meeting_removal.py <call folder> <categories, comma separated> [<token of the preview>]

Without a token: what would be deleted, and a token for exactly that. With it: deleted, if nothing
changed since. Prints one JSON object: {"token", "lines"} or {"error"}.

A call the owner rejoined is one call in several folders (merge_parts.py): its first part and the
later ones go together. Files are moved into a hidden folder first and only then deleted, so a call
that changed meanwhile is put back whole. A run cut off in between leaves that hidden folder
(.removing-…): the owner had confirmed those files, and the next deletion of the call takes them too.

What the call was filed as and its Notion page (result.json) stay unless the whole call goes: without
them the recorder would file it a second time. .deleted-data.json says what was deleted, for
refile.py: a call without its transcript or notes can't be filed again.
"""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cfg  # noqa: E402
import merge_parts  # noqa: E402
import prep  # noqa: E402
import redo  # noqa: E402
import refile  # noqa: E402
import util  # noqa: E402

LABELS = {
    "media": "Audio and video",
    "screens": "Screenshots and frame indexes",
    "transcript": "Transcripts, speaker labels, local voice samples and review",
    "summary": "Notes, summary, coaching, email draft and review",
    "brief": "Meeting brief",
}
ALL = set(LABELS) | {"forget"}
TRANSCRIPT = {"transcript.json", "transcript.md", "transcript.txt", ".transcript-labels.md",
              ".transcript-own.md", ".transcript-own.json", ".transcript-untrimmed.md",
              ".transcript-untrimmed.json", "speakers.json", ".speaker-names.json", "explains.md",
              ".voices.json", "audio_analysis.md", ".trim.json"}
SUMMARY = {"summary.md", "notes.json", "feedback.md", "moments.json", "followup.json", "call.json", "personal.json", ".personal-remarks.json", "ask.json", "analysis_output.json",
           "claude_output.json", "analysis/done.json", "earlier.md", "linkedin-matches.json",
           ".gmail-draft.json", ".late-guest.json"}
AUDIO = re.compile(r"[.]?(?:mic|system)(?:[-.](?:part)?[0-9]+|[.](?:16k|feat))?[.](?:wav|m4a)")
TEMP = r"[.]tmp[0-9]+[.][a-f0-9]{16}"
FRAME = r"(?:who-(?:speaker-|(?:speaker-)?in-the-room-)(?:[0-9]+-)?)?(?:[0-9]+-)?[0-9]{2}-[0-9]{2}[.]jpg"
LEFT = re.compile(r"[.]removing-[0-9a-f]{24}/[0-9]+")   # set aside by a deletion that was cut off
# Deleted last when the whole call goes, in this order: cut off before that, the call is still listed
# and its parts are still found, so it can be deleted again.
LAST = (".parts.json", ".merged", "meta.json")
STILL_WRITING = 120   # seconds: a call without .recorded whose files changed this lately is being recorded
DIRECTORY = os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW


class Refused(Exception):
    """Only fixed messages may reach the UI."""


AGAIN = "Not everything could be deleted. Delete it again to finish."
CHANGED = "The call changed, so nothing was deleted. Preview it again."


def category(path, choices):
    if LEFT.fullmatch(path):
        return "left"
    if "forget" in choices:
        return "forget"
    if path.startswith(".analysis-redo/"):   # a new version of the notes being kept (redo.py)
        return "summary"
    if path.startswith(".trim-"):   # a recording being shortened (TailTrim)
        return "media"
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


class Folder:
    """One folder of the call, held open: a folder moved or replaced by a link meanwhile can't send a
    later rename or delete through a different parent."""

    def __init__(self, stack, base, root, name):
        self.name, self.path = name, os.path.join(root, name)
        self.stack, self.base = stack, base
        self.fd = stack.enter_context(_directory(name, base))
        held = refile.lock(self.path)
        if not held:
            raise Refused("This call is busy. Try again when it is done.")
        stack.callback(refile.unlock, held)
        self.parents, self.items, self.targets = {"": self.fd}, {}, {}
        self.stage, self.moved = "", []
        self._scan("", os.fstat(self.fd).st_dev)

    def _scan(self, prefix, device):
        fd = self.parents[prefix]
        for name in sorted(os.listdir(fd)):
            path = prefix + name
            if path == ".lock":
                continue
            info = _stat(fd, name)
            if info.st_dev != device:
                raise Refused("The folder contains another volume.")
            self.items[path] = _signature(info)
            if stat.S_ISDIR(info.st_mode):
                child = self.stack.enter_context(_directory(name, fd))
                if not os.path.samestat(info, os.fstat(child)):
                    raise Refused(CHANGED)
                self.parents[path + "/"] = child
                self._scan(path + "/", device)
            elif not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise Refused("The folder contains a link or special file. Nothing can be removed safely.")

    def files(self):
        return [p for p, sig in self.items.items() if stat.S_ISREG(sig[2])]

    def json(self, name, default):
        if name not in self.items:
            return default
        with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=self.fd)) as f:
            return json.load(f)

    def _at(self, path):
        folder, _, name = path.rpartition("/")
        return self.parents[folder + "/" if folder else ""], name

    def choose(self, choices):
        for path in sorted(self.files()):
            key = category(path, choices)
            if key == "left" or key in choices:
                self.targets[path] = key

    def last(self):
        return [n for n in LAST if self.targets.get(n) == "forget"]

    def set_aside(self):
        """Moves the chosen files into a new hidden folder. .recorded goes first: a call cut off here
        is never taken for one still to be filed."""
        stage = ".removing-" + secrets.token_hex(12)
        os.mkdir(stage, 0o700, dir_fd=self.fd)
        self.temp = self.stack.enter_context(_directory(stage, self.fd))
        self.stage = stage
        for path in sorted(set(self.targets) - set(self.last()), key=lambda p: (p != ".recorded", p)):
            parent, name = self._at(path)
            if _signature(_stat(parent, name)) != self.items[path]:
                raise Refused(CHANGED)
            os.rename(name, str(len(self.moved)), src_dir_fd=parent, dst_dir_fd=self.temp)
            self.moved.append(path)

    def put_back(self):
        """Every file where it was, except one that something wrote anew meanwhile: the new one stays."""
        for slot, path in reversed(list(enumerate(self.moved))):
            parent, name = self._at(path)
            if name not in os.listdir(parent):
                os.rename(str(slot), name, src_dir_fd=self.temp, dst_dir_fd=parent)
        if self.stage and not os.listdir(self.temp):
            os.rmdir(self.stage, dir_fd=self.fd)

    def verify(self):
        """Nothing else in the folder changed, and what was set aside is what was previewed."""
        # The marker this run itself wrote (_remember) aside.
        expected, there = set(self.items) - set(self.moved) - {util.DELETED_DATA}, set()
        for prefix, fd in self.parents.items():
            for name in os.listdir(fd):
                path = prefix + name
                if path in (".lock", self.stage, util.DELETED_DATA):
                    continue
                now, then = _signature(_stat(fd, name)), self.items.get(path)
                if path not in expected or (now != then and not (stat.S_ISDIR(now[2]) and now[:3] == then[:3])):
                    raise Refused(CHANGED)
                there.add(path)
        if there != expected:
            raise Refused(CHANGED)
        for slot, path in enumerate(self.moved):
            info = _stat(self.temp, str(slot))
            # Without the change time, which the move itself sets.
            if info.st_nlink != 1 or _signature(info)[:-1] != self.items[path][:-1]:
                raise Refused(CHANGED)

    def delete(self, whole):
        """Deletes what was set aside, one listed file at a time (never a whole path), then the
        folders that emptied."""
        for slot in range(len(self.moved)):
            os.unlink(str(slot), dir_fd=self.temp)
        os.rmdir(self.stage, dir_fd=self.fd)
        for prefix in reversed(list(self.parents)):
            ours = prefix in ("frames/", "keyframes/", ".live/", "analysis/", ".analysis-redo/") or prefix.startswith(".removing-")
            if prefix and (whole or (ours and any(p.startswith(prefix) for p in self.targets))) \
                    and not os.listdir(self.parents[prefix]):
                parent, name = self._at(prefix[:-1])
                if os.path.samestat(_stat(parent, name), os.fstat(self.parents[prefix])):
                    os.rmdir(name, dir_fd=parent)
        # Something written here meanwhile (a log line, Finder): the call stays listed, to delete again.
        if self.last() and set(os.listdir(self.fd)) - set(self.last()) - {".lock"}:
            raise Refused(AGAIN)
        for name in self.last():
            os.unlink(name, dir_fd=self.fd)

    def remove_folder(self):
        refile.unlock(os.path.join(self.path, ".lock"))
        if not os.path.samestat(_stat(self.base, self.name), os.fstat(self.fd)):
            raise Refused("The folder changed during removal. Check the recordings folder.")
        os.rmdir(self.name, dir_fd=self.base)


def _check(head, choices):
    """Why this call can't be deleted now, as Refused."""
    files = set(head.files())
    meta = head.json("meta.json", None)
    if not isinstance(meta, dict):
        raise Refused("Choose a recording with valid call details.")
    if ".merged" in files:
        raise Refused("This is a later part of a call you rejoined. Delete that call instead.")
    if ".continued" in files:
        part = merge_parts.sibling(head.path, merge_parts._read(head.path, ".continued"))
        if part and merge_parts.coming(head.path, part):
            raise Refused("You rejoined this meeting: wait until that part is filed with it.")
    if "forget" in choices:
        # Cut off by a crash (no .recorded) it can go too, but not while it is being recorded.
        # Its details count too: right at the start there is no audio file yet. Not after a deletion
        # that was cut off, which is finished here.
        left = any(LEFT.fullmatch(p) for p in files)
        newest = max((head.items[p][4] for p in files
                      if category(p, {"media"}) == "media" or (p == "meta.json" and not left)), default=0) / 1e9
        if ".recorded" not in files and time.time() - newest < STILL_WRITING:
            raise Refused("This call was still being recorded a moment ago. Try again in two minutes.")
        return
    if not {".recorded", ".filed"} <= files:
        raise Refused("Wait until this call is filed, or delete the whole call.")
    if files & {".deliver-pending", ".send-ask.json"} and choices != {"media"}:
        raise Refused("This call still has to reach one of your other places. Delete only its audio and "
                      "video, wait until it is sent, or delete the whole call.")


def _parts(head):
    """The folders of the call's later parts that are here and joined it (or were emptied by a
    deletion that was cut off)."""
    parts = head.json(".parts.json", [])
    out = []
    for x in parts if isinstance(parts, list) else []:
        d = merge_parts.sibling(head.path, x.get("folder")) if isinstance(x, dict) else None
        if d and d != head.path and os.path.isdir(d) and not os.path.islink(d) \
                and (merge_parts._read(d, ".merged") == head.name or not set(os.listdir(d)) - {".lock"}) and os.path.basename(d) not in out:
            out.append(os.path.basename(d))
    return out


STAYS = ("Its notes in Notion or your other places stay, and so do Claude Code's or Codex's own session "
         "records and what Recall learned from the call.")


def _lines(folders, choices, saved, done):
    lines = ["Permanently deleted" if done else "Selected for permanent deletion"]
    found = [key for f in folders for key in f.targets.values()]
    if len(folders) > 1:
        lines.append(f"You rejoined this call: all {len(folders)} parts are included.")
    if "forget" in choices:
        lines.append(f"The entire call folder, including all {len(found)} files and any personal additions.")
        if saved:
            lines.append("The copies of its brief or notes that Recall keeps elsewhere on this Mac.")
        lines.append(STAYS)
        return lines
    for key, label in LABELS.items():
        if key in choices:
            n = found.count(key) + (sum(p.endswith(".md") for p in saved) if key == "brief" else 0)
            lines.append(f"{label}: {n} file{'' if n == 1 else 's'}")
    if any(os.path.dirname(p) == redo.root() for p in saved):
        lines.append("The copy that an unfinished Redo with another AI was working on.")
    if "left" in found:
        lines.append(f"Left over from a deletion that didn't finish: {found.count('left')} files")
    lines.append("The call stays in the list, with its title and where it was filed. Its logs may contain excerpts.")
    if choices & {"transcript", "summary"}:
        lines.append("It can't be filed again after this.")
    lines.append(STAYS)
    return lines


def _remember(head, gone):
    path = os.path.join(head.path, util.DELETED_DATA)
    if gone:
        util.atomic_write_json(path, sorted(gone))
    elif os.path.lexists(path):
        os.remove(path)


def _kept(folders, choices):
    """What Recall itself keeps of the call outside its folder: the brief of each part, and the
    copy an unfinished Redo with another AI works on."""
    out = [prep.brief_file(f.path) for f in folders] if "brief" in choices else []
    if choices & {"transcript", "summary"}:
        out += [redo.work(f.path) for f in folders]
    return [p for p in out if os.path.lexists(p)]


def run(folder, selections, token=""):
    choices = set(selections.split(","))
    if not choices <= ALL or ("forget" in choices and choices != ALL):
        raise Refused("Choose valid categories to delete.")
    path = Path(folder)
    with open(cfg.config_path()) as f:
        config = json.load(f)
    root = Path(config.get("recordingsDir") or "~/CallRecordings").expanduser()
    if not root.is_absolute() or ".." in root.parts or path.parent != root or not merge_parts.FOLDER.fullmatch(path.name):
        raise Refused("Choose a call directly inside the recordings folder.")
    whole = "forget" in choices
    with contextlib.ExitStack() as stack:
        # The recordings folder itself may be a link (kept on another drive); a call folder may not.
        base = os.open(root, os.O_DIRECTORY | os.O_RDONLY)
        stack.callback(os.close, base)
        head = Folder(stack, base, str(root), path.name)
        _check(head, choices)
        # Later parts first: a part left without its first part would be filed as a call of its own.
        folders = [Folder(stack, base, str(root), n) for n in _parts(head)] + [head]
        for f in folders:
            f.choose(choices)
        saved = _kept(folders, choices)
        identity = [str(path), sorted(choices), saved,
                    [[f.name, _signature(os.fstat(f.fd))[:2], f.items, f.targets] for f in folders]]
        digest = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
        if token and token != digest:
            raise Refused("The call or selection changed. Preview it again.")
        if not saved and not any(f.targets for f in folders):
            raise Refused("This call has no such files.")
        report = {"token": digest, "lines": _lines(folders, choices, saved, bool(token))}
        if not token:
            return report
        before = util.deleted_data(head.path)
        try:
            # Before any file goes, so a run cut off after this still leaves it said.
            if not whole:
                _remember(head, before | (choices & {"transcript", "summary"}))
            for f in folders:
                f.set_aside()
            for f in folders:
                f.verify()
        except BaseException:
            for f in reversed(folders):
                f.put_back()
            if not whole:
                _remember(head, before)
            raise
        try:
            for p in saved:
                shutil.rmtree(p) if os.path.isdir(p) and not os.path.islink(p) else os.unlink(p)
            for f in folders:
                f.delete(whole)
                if whole:
                    f.remove_folder()
        except OSError:
            raise Refused(AGAIN)
        return report


def main(args):
    try:
        return run(*args)
    except Refused as exc:
        return {"error": str(exc)}
    except Exception:
        return {"error": "Could not read or change this call's files. Check its folder, then try again."}


if __name__ == "__main__":
    print(json.dumps(main(sys.argv[1:])))
