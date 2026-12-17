"""Live lines while a call is recorded: for the Live transcript panel, and for the live feed.

Usage: live_assist.py [--feed <call folder name>]

The app writes the two audio rings' new samples to stdin (frames: track byte, absolute start,
sample count, 16-bit PCM) and reads JSON lines from stdout: ready, turn, gap, error. Nothing is
written to the call folder.

With --feed (Settings → Recording → Live feed, the liveFeed key), each line is also given to
the owner's own tools on this Mac, and never sent anywhere by this app:
  - FEED_FILE (~/Library/Application Support/CallRecorder/live/feed.jsonl), owner-only, emptied
    when a feed starts; the app deletes it a little after the recording stops;
  - the liveFeedCommand program, if set: started once, without a shell, the same JSON lines on
    its stdin. A slow program misses lines (a "skipped" count is sent next) and never holds up
    transcription.
Feed lines: {"kind": "start", "call", "at"}, {"kind": "line", "track", "start", "end", "text",
"at"}, {"kind": "gap", "track"}, {"kind": "end", "at"}. start/end are seconds since the feed began.
"""
import datetime
import json
import os
import queue
import signal
import struct
import subprocess
import sys
import threading

os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", TRANSFORMERS_OFFLINE="1")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np  # noqa: E402

import cfg  # noqa: E402

HEADER = struct.Struct("<BQI")
RATE = 16000
TRACKS = ("mic", "system")
FEED_DIR = os.path.join(cfg.SUPPORT, "live")
FEED_FILE = os.path.join(FEED_DIR, "feed.jsonl")
QUEUE = 200          # lines waiting for a slow liveFeedCommand before the oldest are skipped
END_WAIT = 5.0       # seconds the command gets to finish after the feed ends


def frames(stream):
    origin = {}
    while header := stream.read(HEADER.size):
        if len(header) != HEADER.size:
            raise ValueError("Incomplete audio header")
        channel, offset, size = HEADER.unpack(header)
        if channel >= len(TRACKS) or size > RATE:
            raise ValueError("Invalid audio frame")
        track = TRACKS[channel]
        if size == 0:
            if track in origin:
                raise ValueError("Unexpected track reset")
            origin[track] = offset
            continue
        pcm = stream.read(size * 2)
        if len(pcm) != size * 2 or track not in origin or offset < origin[track]:
            raise ValueError("Invalid audio payload")
        yield track, offset - origin[track], np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")


def feed_command(c):
    """The liveFeedCommand to start, or None. An absolute path to an executable file only."""
    v = c.get("liveFeedCommand")
    if not isinstance(v, str) or not v.strip():
        return None
    p = os.path.expanduser(v.strip())
    return p if os.path.isabs(p) and os.path.isfile(p) and os.access(p, os.X_OK) else None


class Feed:
    """The owner's live feed: FEED_FILE plus their liveFeedCommand. Never raises into the
    transcription: a feed that breaks stops feeding and transcription goes on."""

    def __init__(self, call, command=None, path=FEED_FILE):
        self.path = path
        self.file = None
        self.proc = None
        self.lines = queue.Queue(maxsize=QUEUE)
        self.skipped = 0
        self.writer = None
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        os.chmod(os.path.dirname(path), 0o700)
        # O_NOFOLLOW: never write through a link someone left in the feed folder.
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        os.fchmod(fd, 0o600)
        self.file = os.fdopen(fd, "w", encoding="utf-8")
        if command:
            try:
                self.proc = subprocess.Popen([command], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                             stderr=subprocess.DEVNULL, cwd=os.path.dirname(path),
                                             start_new_session=True)
                self.writer = threading.Thread(target=self._pipe, daemon=True)
                self.writer.start()
            except OSError:
                self.proc = None
        self.send({"kind": "start", "call": call, "at": now()})

    def send(self, event):
        line = json.dumps(event, ensure_ascii=False, allow_nan=False) + "\n"
        if self.file:
            try:
                self.file.write(line)
                self.file.flush()
            except (OSError, ValueError):
                self.file = None
        if self.proc:
            try:
                self.lines.put_nowait(line)
            except queue.Full:
                try:
                    self.lines.get_nowait()
                except queue.Empty:
                    pass
                self.skipped += 1
                try:
                    self.lines.put_nowait(line)
                except queue.Full:
                    pass

    def _pipe(self):
        while True:
            line = self.lines.get()
            if line is None:
                break
            try:
                if self.skipped:
                    n, self.skipped = self.skipped, 0
                    self.proc.stdin.write(json.dumps({"kind": "skipped", "lines": n}).encode() + b"\n")
                self.proc.stdin.write(line.encode())
                self.proc.stdin.flush()
            except (OSError, ValueError):
                break
        try:
            self.proc.stdin.close()
        except (OSError, ValueError):
            pass

    def line(self, turn):
        self.send({"kind": "line", "track": turn["track"], "start": round(turn["start"], 2),
                   "end": round(turn["end"], 2), "text": turn["text"], "at": now()})

    def close(self):
        self.send({"kind": "end", "at": now()})
        if self.file:
            try:
                self.file.close()
            except OSError:
                pass
            self.file = None
        if self.proc:
            try:
                self.lines.put(None, timeout=END_WAIT)
            except queue.Full:
                pass
            if self.writer:
                self.writer.join(END_WAIT)
            try:
                self.proc.wait(END_WAIT)
            except subprocess.TimeoutExpired:
                self.proc.terminate()
            self.proc = None


def stream_audio(source, speech, emit, feed=None):
    expected = dict.fromkeys(TRACKS, 0)
    turn_id = 0
    emit({"kind": "ready"})
    for track, start, samples in frames(source):
        if start < expected[track]:
            raise ValueError("Overlapping audio")
        if start != expected[track]:
            emit({"kind": "gap", "track": track})
            if feed:
                feed.send({"kind": "gap", "track": track})
        expected[track] = start + len(samples)
        for turn in speech.feed(track, start, samples):
            turn_id += 1
            emit({**turn, "id": turn_id, "kind": "turn"})
            if feed:
                feed.line(turn)


def main(argv):
    lock = threading.Lock()

    def emit(event):
        with lock:
            print(json.dumps(event, allow_nan=False), flush=True)

    feed = None
    try:
        if argv[:1] == ["--feed"] and len(argv) == 2:
            feed = Feed(os.path.basename(argv[1]), feed_command(cfg.load()))
        elif argv:
            raise ValueError("Usage: live_assist.py [--feed <call folder name>]")
        from live_speech import Speech
        stream_audio(sys.stdin.buffer, Speech(), emit, feed)
    except (BrokenPipeError, KeyboardInterrupt, SystemExit):
        return 0
    except Exception:
        try:
            emit({"kind": "error"})
        except BrokenPipeError:
            pass
        return 1
    finally:
        if feed:
            feed.close()
    return 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    sys.exit(main(sys.argv[1:]))
