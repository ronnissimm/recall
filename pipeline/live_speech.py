"""In-memory utterances for the live assistant. One Speech instance per call, on one worker."""
import os
from pathlib import Path

import numpy as np

import live_transcribe
import transcribe
import vad

SR = transcribe.SR
FRAME = round(transcribe.FRAME * SR)
PAUSE = round(live_transcribe.CUT_WIN * SR)
PREROLL = PAUSE // 2
WINDOW = 6 * SR  # Keep continuous speech responsive between pauses.


def _cached_model():
    """Give MLX a directory, never a repository name that it might try to download."""
    path = Path(transcribe.MODEL).expanduser()
    if not path.is_dir():
        from huggingface_hub import snapshot_download
        path = Path(snapshot_download(transcribe.MODEL, local_files_only=True))
    if not (path / "config.json").is_file() or not any(
            (path / name).is_file() for name in ("weights.safetensors", "weights.npz")):
        raise FileNotFoundError("The selected Whisper model is not installed locally")
    return str(path.absolute())


class _Track:
    def __init__(self):
        self.start = 0
        self.audio = np.empty(0, dtype=np.float32)

    def advance(self, count):
        self.start += count
        self.audio = self.audio[count:].copy()


class Speech:
    def __init__(self):
        self.tracks = {name: _Track() for name in transcribe.TRACKS}
        self.language = transcribe.settings_language()
        self.model = None
        self.recent = []

    def _decode(self, audio):
        regions = vad.speech_regions(audio)
        if regions == []:
            return []
        if self.model is None:
            self.model = _cached_model()
        import mlx_whisper
        lock = live_transcribe.whisper_lock(wait=True)
        try:
            result = mlx_whisper.transcribe(
                audio, path_or_hf_repo=self.model, language=self.language, task="transcribe",
                temperature=0.0, condition_on_previous_text=False, word_timestamps=True, verbose=None)
        finally:
            os.close(lock)
        segments = transcribe.clean_segments(result, audio=audio, levels=transcribe.track_levels(audio), speech=regions)
        # Older installs without Silero can transcribe a join chime as "Thank you."
        return transcribe.drop_lone_stock(segments, audio) if regions is None else segments

    def feed(self, track, start, samples):
        """Accept any number of mono float32 samples at an absolute 16 kHz position."""
        state = self.tracks[track]
        expected = state.start + state.audio.size
        out = []
        if start > expected:
            out.extend(self._drain(track, final=True))
            state.start = start
        elif start < expected:
            samples = samples[expected - start:]  # ignore replayed or overlapping input
        for i in range(0, samples.size, WINDOW):
            state.audio = np.concatenate((state.audio, samples[i:i + WINDOW]))
            out.extend(self._drain(track, final=False))
        return out

    def flush(self):
        rows = [row for track in ("system", "mic") for row in self._drain(track, final=True)]
        self.recent.clear()
        return sorted(rows, key=lambda row: row["start"])

    def _drain(self, track, final):
        state = self.tracks[track]
        out = []
        while state.audio.size:
            loud = np.flatnonzero(transcribe.frame_db(state.audio) >= transcribe.QUIET)
            if not loud.size:
                keep = 0 if final else min(state.audio.size, PREROLL + state.audio.size % FRAME)
                state.advance(state.audio.size - keep)
                break
            lead = max(0, int(loud[0]) * FRAME - PREROLL)
            if lead:
                state.advance(lead)
                loud -= lead // FRAME
            ends = (loud + 1) * FRAME
            gaps = np.diff(loud * FRAME, append=state.audio.size) - FRAME
            pauses = ends[gaps >= PAUSE]
            if pauses.size and pauses[0] + PREROLL <= WINDOW:
                cut = int(pauses[0]) + PREROLL
                forced = False
            elif state.audio.size >= WINDOW:
                cut = WINDOW
                forced = True
            elif final:
                cut = state.audio.size
                forced = False
            else:
                break

            segments = self._decode(state.audio[:cut])
            if forced:
                # Defer a sentence crossing a continuous-speech cut to the next window.
                segments, next_start = live_transcribe.commit(segments, cut / SR, quiet=False)
                cut = max(1, min(cut, round(next_start * SR)))
            offset = state.start / SR
            for segment in segments:
                start = float(offset + max(0.0, segment["start"]))
                end = float(offset + min(cut / SR, segment["end"]))
                text = " ".join(segment["text"].split())
                if text and end > start and not self._duplicate(start, end, text):
                    out.append({"track": track, "start": start, "end": end, "text": text})
            state.advance(cut)
        return out

    def _duplicate(self, start, end, text):
        # Suppress identical overlapping decodes, including speaker audio heard on the mic.
        # A later reply with the same words is a distinct utterance.
        key = text.casefold().rstrip(".,!?")
        self.recent = [row for row in self.recent if row[1] >= start - WINDOW / SR]
        if any(key == words and start < b and end > a for a, b, words in self.recent):
            return True
        self.recent.append((start, end, key))
        return False
