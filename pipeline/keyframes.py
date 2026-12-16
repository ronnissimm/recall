#!/usr/bin/env python3
"""The call's key screenshots: the few frames of the screen recording worth keeping with the notes
(a slide, a product demo, a dashboard, a chart, a document), as the session that read the frames
chose them (settings: keyFrames, default on).

  keyframes.py <call dir>        make keyframes/<mm-ss>.jpg for each chosen frame (prints how many)
  keyframes.py list <call dir>   print the chosen frames as JSON

The session that reads frames/ (the analysis session, or the one session) writes `keyframes.json`:
a list of {"frame": "<mm-ss>.jpg", "caption": "...", "kind": "slide"}. It only names frames the
recorder already took (frames/), so it can choose but not make a picture; anything else in the file
is dropped here. The picture that leaves the Mac is taken again from screen.mp4 at that moment, at
the recording's full width (the stills are made smaller for reading), into keyframes/ (a folder
the sessions can't write).

Where they go: the filing session uploads each one to the call's Notion page with Notion's own
file upload; notion_guard.py lets it ask Notion only for these frames and does the upload itself
(the model never sends a file). deliver.py puts them beside a folder note and in a webhook's JSON.
"""
import json
import os
import re
import shutil
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import util  # noqa: E402

MOST = 20           # frames kept per call, at most (only the ones with important unique information)
WIDTH = 1920        # px: the widest the recorder records (maxVideoWidth's default)
QUALITY = 88
CAPTION = 200       # characters
FILE = "keyframes.json"
FOLDER = "keyframes"
# A frame's name as frames.py writes it: mm-ss.jpg, or h-mm-ss.jpg past the first hour.
NAME = re.compile(r"(?:([0-9]{1,2})-)?([0-9]{2})-([0-9]{2})\.jpg")
TIMES = ".times.json"   # in frames/: each still's exact time in the video (frames.py)
SAME = 3.0              # mean difference (0-255 grey, 64x36) under which a frame is the still's picture
KINDS = ("slide", "demo", "data", "chart", "document", "code", "whiteboard", "other")
CONTROL = re.compile("[\x00-\x1f\x7f-\x9f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff<>`]")


def enabled(c=None):
    """Whether key screenshots are kept (keyFrames, default on)."""
    if c is None:
        import cfg
        c = cfg.load()
    if isinstance(c, dict) and c.get("keyFrames") is False:
        return False
    # A local model that can't see images can't choose them (it would pick frames blind).
    try:
        import ai
        import codex_shim
        # Unless the sessions that read the frames (analysis, or one session doing both: filing) run
        # on OpenAI (localCloudTasks).
        cloud = set(codex_shim.cloud_tasks(c))
        if ai.openai(c) and codex_shim.local_requested(c) and c.get("localVision") is not True \
                and not {"analysis", "filing"} <= cloud:
            return False
    except Exception:
        pass
    return True


def seconds(name):
    """The time in the call a frame's name says, in seconds (None when it isn't a frame's name)."""
    m = NAME.fullmatch(name) if isinstance(name, str) else None
    if not m:
        return None
    h, mm, ss = m.groups()
    return int(h or 0) * 3600 + int(mm) * 60 + int(ss)


def clean(s, n=CAPTION):
    """A caption as plain one-line text: no control, direction or zero-width characters, and no
    < > or ` (a tag or code in it would only make Notion's guard refuse the line)."""
    if not isinstance(s, str):
        return ""
    s = " ".join(CONTROL.sub(" ", s).split())
    return s[:n].rstrip()


def _still(d, name):
    """frames/<name> when it is a plain file the recorder wrote (never a link)."""
    p = os.path.join(d, "frames", name)
    return p if os.path.isfile(p) and not os.path.islink(p) else ""


def chosen(d):
    """The chosen frames, checked: [{"frame", "caption", "kind", "t"}], in call order, at most MOST.
    From the call folder's keyframes.json, or the analysis session's while the call is filed."""
    raw = None
    for p in (os.path.join(d, FILE), os.path.join(d, "analysis", FILE)):
        if os.path.islink(p):
            continue
        raw = util.read_json(p, None, (list, dict))
        if raw is not None:
            break
    if isinstance(raw, dict):
        raw = raw.get("frames")
    if not isinstance(raw, list):
        return []
    out, seen = [], set()
    for x in raw[:50]:
        if not isinstance(x, dict):
            continue
        name = x.get("frame")
        t = seconds(name)
        if t is None or name in seen or not _still(d, name):
            continue
        seen.add(name)
        kind = x.get("kind") if x.get("kind") in KINDS else "other"
        out.append({"frame": name, "caption": clean(x.get("caption")) or "Screen", "kind": kind, "t": t})
    out.sort(key=lambda x: x["t"])
    return out[:MOST]


def caption_of(d, name):
    for x in chosen(d):
        if x["frame"] == name:
            return x["caption"]
    return ""


def _video_time(d, name):
    """Where in screen.mp4 the still `name` was taken: the exact time frames.py kept (None for
    stills of an older recorder: the name rounds down, so the still itself is used)."""
    times = util.read_json(os.path.join(d, "frames", TIMES), {})
    t = times.get(name) if isinstance(times, dict) else None
    if isinstance(t, (int, float)) and not isinstance(t, bool) and t >= 0:
        return float(t)
    return None


def _small(img):
    import numpy as np
    return np.asarray(img.convert("L").resize((64, 36)), dtype=np.float32)


def _grab(d, name):
    """The frame of screen.mp4 the still `name` shows, at full size, as a PIL image: None when it
    can't be read, or when it isn't the still's picture (the screen changed in between: then the
    still, which is what the session looked at, is used)."""
    src = os.path.join(d, "screen.mp4")
    t = _video_time(d, name)
    if t is None or not os.path.isfile(src) or os.path.islink(src):
        return None
    try:
        import av
        import frames
        from PIL import Image
        with av.open(src) as c:
            st = c.streams.video[0]
            f = frames.grab(c, st, t)
            img = f.to_image() if f is not None else None
        if img is None:
            return None
        with Image.open(_still(d, name)) as still:
            if abs(_small(img) - _small(still)).mean() > SAME:
                return None
        return img
    except Exception as e:
        print(f"key screenshot from the video failed ({type(e).__name__}); using the still", file=sys.stderr)
        return None


def render(d, name):
    """keyframes/<name> for a chosen frame, made once: from the video at full width, else the still.
    Returns its path ("" when `name` isn't a chosen frame or nothing could be made)."""
    if seconds(name) is None or not any(x["frame"] == name for x in chosen(d)):
        return ""
    out = os.path.join(d, FOLDER)
    path = os.path.join(out, name)
    if os.path.islink(out) or os.path.islink(path):
        return ""
    if os.path.isfile(path) and os.path.getsize(path) > 0:
        return path
    os.makedirs(out, mode=0o700, exist_ok=True)
    img = _grab(d, name)
    if img is not None:
        if img.width > WIDTH:
            img = img.resize((WIDTH, round(img.height * WIDTH / img.width)))
        import io
        buf = io.BytesIO()
        img.convert("RGB").save(buf, "JPEG", quality=QUALITY)
        util.atomic_write_bytes(path, buf.getvalue())
        return path
    still = _still(d, name)
    if not still:
        return ""
    with open(still, "rb") as f:
        util.atomic_write_bytes(path, f.read())
    return path


def render_all(d):
    """Every chosen frame's picture: [(entry, path)], the ones that could be made."""
    out = []
    for x in chosen(d):
        p = render(d, x["frame"])
        if p:
            out.append((x, p))
    return out


def clear(d):
    """Remove pictures of frames no longer chosen (keyframes.json written again)."""
    folder = os.path.join(d, FOLDER)
    if not os.path.isdir(folder) or os.path.islink(folder):
        return
    keep = {x["frame"] for x in chosen(d)}
    for f in os.listdir(folder):
        p = os.path.join(folder, f)
        if f not in keep and os.path.isfile(p) and not os.path.islink(p):
            os.remove(p)
    if not keep and not os.listdir(folder):
        shutil.rmtree(folder, ignore_errors=True)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "list":
        print(json.dumps(chosen(sys.argv[2])))
        return 0
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    d = sys.argv[1]
    if not enabled():
        return 0
    clear(d)
    print(f"{len(render_all(d))} key screenshots")
    return 0


if __name__ == "__main__":
    sys.exit(main())
