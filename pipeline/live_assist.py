"""Transient audio from the open transcript panel. Nothing is written to the call."""
import json
import os
import queue
import signal
import struct
import sys
import threading

os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", TRANSFORMERS_OFFLINE="1")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np  # noqa: E402

HEADER = struct.Struct("<BQI")
RATE = 16000
TRACKS = ("mic", "system")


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


class Decisions:
    """Keep Whisper responsive. Only the newest waiting turn is worth assessing."""

    def __init__(self, gate, emit):
        self.gate = gate
        self.emit = emit
        self.pending = queue.Queue(maxsize=1)
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def offer(self, turn):
        if self.stopped.is_set():
            return
        try:
            self.pending.put_nowait(turn)
        except queue.Full:
            try:
                self.pending.get_nowait()
            except queue.Empty:
                pass
            else:
                self.emit({"kind": "missed"})
            self.pending.put_nowait(turn)

    def run(self):
        while not self.stopped.is_set():
            turn = self.pending.get()
            if turn is None or self.stopped.is_set():
                return
            try:
                answer = self.gate.consider(turn, cancelled=self.stopped.is_set)
                if answer["action"] not in ("capture", "clarify", "retrieve", "action", "ignore"):
                    raise ValueError("Unknown decision")
            except Exception:
                if self.stopped.is_set():
                    return
                self.stopped.set()
                self.emit({"kind": "unavailable"})
                return
            if not self.stopped.is_set():
                self.emit({"kind": "decision", "id": turn["id"], "action": answer["action"]})

    def stop(self):
        self.stopped.set()
        try:
            self.pending.put_nowait(None)
        except queue.Full:
            pass


def stream_audio(source, speech, emit, gate=None):
    decisions = Decisions(gate, emit) if gate else None
    expected = dict.fromkeys(TRACKS, 0)
    turn_id = 0
    try:
        emit({"kind": "ready"})
        for track, start, samples in frames(source):
            if start < expected[track]:
                raise ValueError("Overlapping audio")
            if start != expected[track]:
                emit({"kind": "gap", "track": track})
            expected[track] = start + len(samples)
            for turn in speech.feed(track, start, samples):
                turn_id += 1
                turn = dict(turn, id=turn_id)
                emit({**turn, "kind": "turn"})
                if decisions:
                    decisions.offer(turn)
    finally:
        # Closing the panel withdraws permission. Never analyse the trailing audio.
        if decisions:
            decisions.stop()


def main(mode):
    lock = threading.Lock()

    def emit(event):
        with lock:
            print(json.dumps(event, allow_nan=False), flush=True)

    try:
        from live_speech import Speech
        from live_decision import Gate
        if mode not in ("off", "rules", "clef"):
            raise ValueError("Invalid analysis mode")
        stream_audio(sys.stdin.buffer, Speech(), emit, None if mode == "off" else Gate(mode))
    except (BrokenPipeError, KeyboardInterrupt):
        return
    except Exception:
        emit({"kind": "error"})
        return 1


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    sys.exit(main(sys.argv[1]))
