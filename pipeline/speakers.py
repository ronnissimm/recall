#!/usr/bin/env python3
"""Who said each line: voice prints, on this Mac.

The mic track is the Mac owner's side, but a teammate sitting next to them is heard on the same
mic, and the call audio can hold several people. Speaker embeddings (SpeechBrain ECAPA, local, CPU)
are made for the longer segments, the segments of the whole track are grouped into voices, and
each VOICE (not each line) is matched against the prints this Mac knows. Short lines ("yes",
"right") are too short to judge a voice, so they take the voice of the lines around them.

Robust to rooms and microphones:
  - levels are normalised and only voiced audio is used;
  - a person has several prints (up to 5): the main one (enrolled with `enroll`, or made by itself
    from two calls whose main mic voice agrees: learn_owner()), plus ones this Mac adds by itself
    when a call confidently matched the owner in a new room or on a new mic (adapt());
  - a voice is matched by the best of a person's prints, using the voice's average over the
    whole call, which is far steadier than one line;
  - on the mic, everything is the owner unless a voice is clearly someone else AND has real mass
    (several lines, ~12 s): a muffled owner is not turned into a stranger "in the room".

  speakers.py enroll <name> <audio file>   make the owner's voice print from a recording (≥ 10 s; optional:
                                           without it the print is made from the owner's own calls)
  speakers.py learn <file>                 keep teammates' signed prints the guard saw in the team database
  speakers.py learn-call <call dir>        after filing: learn voices the filing named, make the owner's print
  speakers.py forget <name>                drop a learned print (a teammate's, and the key bound to the name,
                                           or one this Mac learned from its calls: never learned again)
  speakers.py forget-owner                 undo an automatic owner print (an enrolled one stays)
  speakers.py print                        print the owner's voice print as JSON

A voice print is 192 numbers that describe a voice; it can't be turned back into audio.
"""
import contextlib
import fcntl
import json
import os
import re
import sys
import time
import unicodedata

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cfg  # noqa: E402
import util  # noqa: E402

SR = 16000
VOICES = os.environ.get("CALLREC_VOICES") or os.path.join(cfg.SUPPORT, "voices.json")   # env: tests
MODEL_DIR = os.path.join(cfg.SUPPORT, "models", "spkrec-ecapa-voxceleb")
SAME = 0.55        # a voice and a print this close are the same person (same mic: ~0.8-0.97, other people: ~0-0.3)
WEAK = 0.40        # ...or this close, when it is clearly the best fit both ways (another mic or the call's codec
MARGIN = 0.15      #    brings the same person down to ~0.45-0.65 while strangers stay under ~0.3)
GROUP = 0.50       # two groups of lines this close are one voice
MIN_SECONDS = 0.7  # nothing shorter gets an embedding at all
SHORT_FIT, SHORT_MARGIN = 0.35, 0.12   # a short line joins a voice it clearly fits; otherwise its neighbour's
LONG = 2.5         # lines this long decide the voices; shorter ones follow them
MASS_S, MASS_N = 12.0, 3   # a voice needs this much (seconds, lines) to be a separate person
OWNER_LOW = 0.35   # on the mic, a voice this close to the owner's best print is still the owner
MAX_PRINTS = 5

_model = None


def model():
    global _model
    if _model is None:
        import logging
        logging.getLogger("speechbrain").setLevel(logging.ERROR)
        from speechbrain.inference.speaker import EncoderClassifier
        from speechbrain.utils.fetching import FetchConfig
        import model_pins
        # At its pinned revision: its YAML and checkpoints can run code when loaded (model_pins.py).
        # (from_hparams takes the revision only inside fetch_config; a bare revision= is an error.)
        _model = EncoderClassifier.from_hparams(
            source=model_pins.SPEAKER, savedir=MODEL_DIR, run_opts={"device": "cpu"},
            fetch_config=FetchConfig(revision=model_pins.revision(model_pins.SPEAKER)))
    return _model


def normalise(audio):
    """Same level whatever the mic gain: remove DC, scale voiced audio to a fixed RMS."""
    a = np.asarray(audio, dtype=np.float32)
    if not a.size:
        return a
    a = a - a.mean()
    r = float(np.sqrt((a ** 2).mean()))
    return np.clip(a * (0.05 / r), -1, 1) if r > 1e-5 else a


def _encode(audio):
    import torch
    with torch.no_grad():
        e = model().encode_batch(torch.from_numpy(np.ascontiguousarray(audio, dtype=np.float32))[None, :])
    v = e.squeeze().numpy().astype(np.float64)
    n = np.linalg.norm(v)
    return v / n if n else None


def embed(audio):
    """One unit-length embedding for a stretch of 16 kHz mono audio (or None if too short).
    Long stretches are the mean of 4 s windows, which is steadier than one pass."""
    a = voiced(normalise(audio))
    if a.size < SR * MIN_SECONDS:
        return None
    win = 4 * SR
    if a.size <= 1.5 * win:
        return _encode(a)
    es = [e for e in (_encode(a[i:i + win]) for i in range(0, a.size - win + 1, win)) if e is not None]
    if not es:
        return None
    m = np.mean(es, axis=0)
    return m / np.linalg.norm(m)


def voiced(audio):
    """Drop silent 50 ms frames so a print isn't diluted by pauses (relative to the stretch's own
    level, so a quiet mic isn't all thrown away)."""
    f = SR // 20
    frames = audio[: audio.size // f * f].reshape(-1, f)
    if not frames.size:
        return audio
    rms = np.sqrt((frames ** 2).mean(axis=1))
    keep = rms > max(1e-4, 0.15 * float(np.percentile(rms, 90)), float(np.percentile(rms, 20)))
    return frames[keep].reshape(-1)


def print_from(audio):
    """A voice print from a longer recording: the mean of 3 s windows of speech."""
    a = voiced(normalise(audio))
    win = 3 * SR
    es = [_encode(a[i:i + win]) for i in range(0, max(1, a.size - win + 1), win // 2) if a[i:i + win].size >= SR]
    es = [e for e in es if e is not None]
    if not es:
        return None
    m = np.mean(es, axis=0)
    return m / np.linalg.norm(m)


# --- Sharing prints with the team -------------------------------------------------------------
# Each Mac puts its owner's print (enrolled, or made by learn_owner() from two agreeing calls;
# never an adapted one) on the pages it files in the TEAM database:
#     Voice print: <name> #<mac> v2 <print, base64> <public key> <signature>
# Each Mac has its own signing key (Support/voice-key, never leaves the Mac). A teammate's Mac
# keeps a print only if
#   - the line came back from Notion itself, from a page whose parent is the team database: the
#     guard hook (notion_guard.py) reads it out of the notion-fetch result, so the model, a guest's
#     shared screen or a calendar invite can't hand it a line;
#   - its signature checks out, and the key is the one first seen for that name (pinned), so
#     nobody can swap in another voice for a teammate it already knows;
#   - the name is a plain name, not the owner's and not a reserved label.
# A teammate's print not seen for 60 days is forgotten. "shareVoicePrint": false keeps them local.
from voice_lines import LINE, NAME, RESERVED, ROOM, find_lines, mixed_script, plain_name, skeleton, unnamed  # noqa: E402,F401

PEER_VOICES = os.environ.get("CALLREC_PEER_VOICES") or os.path.join(cfg.SUPPORT, "peer-voices.json")   # env: tests
KEY_FILE = os.environ.get("CALLREC_VOICE_KEY") or os.path.join(cfg.SUPPORT, "voice-key")
FORGET_AFTER = 60 * 86400
REFRESH_AFTER = 7 * 86400
MAX_PEERS = 30
OWNER_KEY = "__owner__"   # the owner's print in voices.json, whatever ownerName says (older files: keyed by name)
OWNER_LIKE = 0.80         # a teammate's print this close to the owner's is refused (it would take the owner's lines)
NEW_PER_RUN = 3           # at most this many names never seen before are learned from one call
ADAPT_EVERY = 7 * 86400   # at most one adapted print a week


def norm_name(name):
    """A name as compared: Unicode-folded, case-folded, letters and digits only ("Dana", "DANA", "D.ana" are one)."""
    import unicodedata
    return "".join(ch for ch in unicodedata.normalize("NFKC", str(name)).casefold() if ch.isalnum())


def _voices():
    try:
        v = json.load(open(VOICES))
        return v if isinstance(v, dict) else {}
    except Exception:
        return {}


def _mine(voices, owner):
    m = voices.get(OWNER_KEY) or voices.get(owner)
    return m if isinstance(m, dict) and isinstance(m.get("print"), list) else None


def _save_voices(voices):
    util.atomic_write_json(VOICES, voices)


_lock_depth = 0


@contextlib.contextmanager
def store_lock():
    """One process at a time changes the voice files (voices.json, learned-voices.json,
    peer-voices.json): a flock on Support/voices.lock around each read-modify-write. Re-entrant
    within a process (learn_call holds it while learn_owner and known() run)."""
    global _lock_depth
    if _lock_depth:
        _lock_depth += 1
        try:
            yield
        finally:
            _lock_depth -= 1
        return
    folder = os.path.dirname(os.path.abspath(VOICES))
    os.makedirs(folder, mode=0o700, exist_ok=True)
    fd = os.open(os.path.join(folder, "voices.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        _lock_depth = 1
        yield
    finally:
        _lock_depth = 0
        os.close(fd)   # releases the lock


def _unit(v):
    a = np.asarray(v, dtype=np.float64)
    n = np.linalg.norm(a)
    return a / n if a.shape == (192,) and n else None


def _b64u(b):
    import base64
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def _unb64u(s):
    import base64
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def _key():
    """This Mac's signing key, made once."""
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    try:
        raw = open(KEY_FILE, "rb").read()
        if len(raw) == 32:
            return Ed25519PrivateKey.from_private_bytes(raw)
    except OSError:
        pass
    k = Ed25519PrivateKey.generate()
    from cryptography.hazmat.primitives import serialization as s
    util.atomic_write_bytes(KEY_FILE, k.private_bytes(s.Encoding.Raw, s.PrivateFormat.Raw, s.NoEncryption()))
    return k


def _msg(name, mac, b64):
    return f"callrec-voice-v2|{name}|{mac}|{b64}".encode()


def encode(name, mac, vec, key=None):
    import base64
    from cryptography.hazmat.primitives import serialization as s
    v = np.asarray(vec, dtype=np.float64)
    q = np.clip(np.round(v / max(1e-9, np.abs(v).max()) * 127), -127, 127).astype(np.int8)
    b64 = base64.b64encode(q.tobytes()).decode()
    k = key or _key()
    pub = k.public_key().public_bytes(s.Encoding.Raw, s.PublicFormat.Raw)
    return f"{name} #{mac:06d} v2 {b64} {_b64u(pub)} {_b64u(k.sign(_msg(name, f'{mac:06d}', b64)))}"


def decode(line):
    """(name, mac, public key, unit vector) from a shared line, or None unless it is well-formed
    and its signature checks out."""
    import base64
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
    m = LINE.fullmatch(str(line).strip())
    if not m:
        return None
    name, mac, b64, pub, sig = plain_name(m.group(1)), m.group(2), m.group(3), m.group(4), m.group(5)
    if not name:
        return None
    try:
        Ed25519PublicKey.from_public_bytes(_unb64u(pub)).verify(_unb64u(sig), _msg(m.group(1).strip(), mac, b64))
        q = np.frombuffer(base64.b64decode(b64, validate=True), dtype=np.int8).astype(np.float64)
    except Exception:
        return None
    n = np.linalg.norm(q)
    return (name, int(mac), pub, q / n) if q.size == 192 and n else None


def _own(c=None):
    c = c if c is not None else cfg.load()
    return _mine(_voices(), c.get("ownerName") or "")


def my_lines(c=None):
    """The line this Mac shares: the owner's main print only, enrolled or made automatically from
    two agreeing calls and since confirmed ([] when there is no print yet, an automatic one isn't
    confirmed yet, or sharing is off). Adapted prints and
    learned prints of other people stay on this Mac, so a drifted one never reaches teammates."""
    c = c if c is not None else cfg.load()
    # NFKC: the guard compares lines as a reader would see them (a decomposed "José" must still match).
    owner = plain_name(unicodedata.normalize("NFKC", str(c.get("ownerName") or "")))
    me = _own(c)
    if c.get("shareVoicePrint") is False or not owner or not isinstance(me, dict) or not me.get("print"):
        return []
    if me.get("auto") and len(set(me.get("confirmed") or [])) < CONFIRM_DAYS:
        return []   # made from calls: stays on this Mac until it has matched the owner on CONFIRM_DAYS more days
    try:
        k = _key()
        return [encode(owner, cfg.mac_number(), me["print"], k)]
    except Exception:
        return []


def refresh_due():
    try:
        return time.time() - os.path.getmtime(PEER_VOICES) > REFRESH_AFTER
    except OSError:
        return True


def _peer_store():
    try:
        p = json.load(open(PEER_VOICES))
        return p if isinstance(p, dict) else {}
    except Exception:
        return {}


def learn(path):
    with store_lock():
        _learn_peers(path)


def _learn_peers(path):
    """Keep teammates' prints from the lines the guard hook read out of team-database pages
    (`path`: a JSON list of lines, newest last). Touches peer-voices.json either way: that marks
    the refresh. Trust: whoever can write pages in the team database. Within that, a name is
    bound to the key (and Mac) it was first seen with, a print too close to the owner's voice is
    refused, few new names are taken per call, and known teammates are never pushed out by new ones.
    A name that mixes writing systems, or looks like the owner's or another known name (a Cyrillic
    "о" for a Latin "o", "rn" for "m"), is refused: it could pass for that person on the page."""
    try:
        got = json.load(open(path))
    except Exception:
        got = []
    if not isinstance(got, list):
        got = []
    c = cfg.load()
    me, owner = cfg.mac_number(), norm_name(c.get("ownerName") or "")
    mine = _own(c)
    own_prints = [u for u in [_unit(mine["print"])] + [_unit(x.get("print")) for x in mine.get("extra") or [] if isinstance(x, dict)]
                  if u is not None] if mine else []
    hand = {norm_name(k) for k in (c.get("voicePrints") or {})}
    owner_look = skeleton(c.get("ownerName") or "")
    now = time.time()
    store = {k: v for k, v in _peer_store().items()
             if isinstance(v, dict) and k == norm_name(v.get("name", "")) and now - v.get("seen", 0) < FORGET_AFTER}
    new_names = 0
    for line in got[-60:]:
        d = decode(line)
        if not d:
            print(f"voice print ignored (not well-formed or not signed): {str(line)[:50]}")
            continue
        name, mac, pub, v = d
        key = norm_name(name)
        if mac == me or not key or key == owner or key in hand:
            continue
        if mixed_script(name):
            print(f"voice print for {name} ignored: the name mixes writing systems")
            continue
        look = skeleton(name)
        if look == owner_look or any(skeleton(n) == look and norm_name(n) != key
                                     for n in [*(c.get("voicePrints") or {}), *(v.get("name", "") for v in store.values())]):
            print(f"voice print for {name} ignored: the name looks like another person's name")
            continue
        old = store.get(key)
        if old and (old.get("key") != pub or old.get("mac") != mac):
            print(f"voice print for {name} ignored: signed by a different key or Mac than the one known for {name}")
            continue
        if any(o.get("key") == pub and k != key for k, o in store.items()):
            print(f"voice print for {name} ignored: that key already belongs to another name")
            continue
        if any(float(u @ v) >= OWNER_LIKE for u in own_prints):
            print(f"voice print for {name} ignored: it is too close to this Mac owner's own voice")
            continue
        if not old:
            if new_names >= NEW_PER_RUN or len(store) >= MAX_PEERS:
                print(f"voice print for {name} not kept: too many new names at once")
                continue
            new_names += 1
            old = {"key": pub, "mac": mac, "prints": []}
        prints = [p for p in old.get("prints", []) if float(np.array(p) @ v) < 0.97]
        prints.append([round(float(x), 5) for x in v])
        store[key] = {"name": name, "key": pub, "mac": mac, "prints": prints[-MAX_PRINTS:], "seen": now}
    util.atomic_write_json(PEER_VOICES, store)


def forget(name):
    """Drop a teammate's learned print (and the key bound to the name), e.g. after they reinstalled,
    or a voice this Mac learned from its own calls (learn_call) that turned out wrong: its print and
    candidates go, and the name is never learned from calls again. The owner's name: forget_owner()."""
    owner = cfg.load().get("ownerName") or ""
    if owner and norm_name(name) == norm_name(owner):
        return forget_owner()
    with store_lock():
        store, mine = _peer_store(), _learned()
        key = norm_name(name)
        peer = store.pop(key, None)
        own = (mine.get("people") or {}).pop(key, None)
        cand = (mine.get("candidates") or {}).pop(key, None)
        mine.setdefault("refused", {})[key] = {"name": str(name), "at": int(time.time())}
        if peer is not None:
            util.atomic_write_json(PEER_VOICES, store)
        _save_learned(mine)
    if peer is None and own is None and cand is None:
        print(f"no voice print for {name}; it won't be learned from calls")
    else:
        print(f"forgot {name}; it won't be learned from calls again")


def forget_owner():
    """Delete an automatic owner print (and its adapted prints and candidates) from this Mac. No
    copy of it is kept: only a mark (`owner_off`) that the owner's voice isn't learned from calls
    again, until the owner records a sample (`enroll`). An enrolled print stays: `enroll` replaces
    that one. Each call folder's own print of the owner's voice (.voices.json) goes too. Copies
    already on pages filed in the team database are not reached from here."""
    owner = cfg.load().get("ownerName") or ""
    with store_lock():
        voices, store = _voices(), _learned()
        me = _mine(voices, owner)
        if me and not me.get("auto"):
            sys.exit("the owner's print was enrolled; record a new one with: speakers.py enroll <name> <recording>")
        if me:
            voices.pop(OWNER_KEY, None)
            voices.pop(owner, None)
            _save_voices(voices)
        store.pop("owner", None)
        store.pop("owner_refused", None)   # older versions kept the forgotten prints themselves here
        store[OWNER_OFF] = int(time.time())
        _save_learned(store)
        forget_owner_in_calls()
    print("forgot the automatic owner print; it isn't learned from calls again" if me
          else "no automatic owner print; its candidates are dropped, and it isn't learned from calls")


def forget_owner_in_calls(root=None):
    """Take the owner's print out of each call folder's .voices.json (the mic's main voice of that
    call, kept there for learn_call): after Forget none is left on this Mac. The other voices'
    numbers stay. Returns how many files it changed."""
    root = os.path.expanduser(root or cfg.load().get("recordingsDir") or "~/CallRecordings")
    n = 0
    try:
        names = [x for x in os.listdir(root) if not x.startswith(".")]
    except OSError:
        return 0
    for name in names:
        path = os.path.join(root, name, ".voices.json")
        if os.path.islink(path) or not os.path.isfile(path):
            continue
        try:
            with open(path, encoding="utf-8") as f:
                info = json.load(f)
            if isinstance(info, dict) and info.get("owner") is not None:
                info["owner"] = None
                util.atomic_write_json(path, info)
                n += 1
        except (OSError, ValueError):
            continue
    return n


def known():
    """name → [unit vectors]: the owner's own prints (enrolled + adapted), then teammates' (settings,
    then learned from the team database). Names are compared folded, and the owner's own wins:
    no one else's print can carry the owner's name, or a name already taken."""
    c = cfg.load()
    owner = c.get("ownerName") or ""
    out, taken = {}, set()

    def put(name, vs):
        k = norm_name(name)
        if not isinstance(name, str) or not k or k in taken:
            return
        good = [u for u in (_unit(v) for v in vs if isinstance(v, list)) if u is not None]
        if good:
            out[name] = good
            taken.add(k)

    me = _mine(_voices(), owner)
    if me and owner:
        put(owner, [me["print"]] + [x.get("print") for x in me.get("extra") or [] if isinstance(x, dict)])
    for name, v in (c.get("voicePrints") or {}).items():
        put(name, [v])
    now = time.time()
    for v in _peer_store().values():
        if isinstance(v, dict) and now - v.get("seen", 0) < FORGET_AFTER:
            put(v.get("name"), v.get("prints") or [])
    # Last: voices this Mac learned from its own filed calls (learn_call). Never in place of a
    # name already taken above (the owner, settings, a teammate's signed print).
    for v in _learned().get("people", {}).values():
        if isinstance(v, dict) and now - v.get("seen", 0) < LEARNED_FORGET:
            put(v.get("name"), v.get("prints") or [])
    return out


def score(e, vs):
    return max(float(v @ e) for v in vs)


def best(e, prints):
    if not prints:
        return None, -1.0
    name = max(prints, key=lambda k: score(e, prints[k]))
    return name, score(e, prints[name])


def group(embs, durs):
    """Average-linkage grouping of line embeddings into voices: [[indexes]], biggest first."""
    E = np.array(embs)
    groups = [[i] for i in range(len(embs))]
    sums = E.copy()
    while len(groups) > 1:
        C = sums / np.linalg.norm(sums, axis=1, keepdims=True)
        S = C @ C.T
        np.fill_diagonal(S, -2)
        i, j = np.unravel_index(int(np.argmax(S)), S.shape)
        if S[i, j] < GROUP:
            break
        i, j = min(i, j), max(i, j)
        groups[i] += groups[j]
        sums[i] += sums[j]
        del groups[j]
        sums = np.delete(sums, j, axis=0)
    order = sorted(range(len(groups)), key=lambda k: -sum(durs[x] for x in groups[k]))
    return [groups[k] for k in order]


def name_voices(cents, prints):
    """{voice index: name} for the voices a print matches. A match is either close (≥ SAME) or
    the clear best fit both ways (≥ WEAK, MARGIN ahead of the other people's prints for this
    voice AND of the other voices for this print): that is what survives another room or mic."""
    out = {}
    if not prints:
        return out
    S = {(i, n): score(c, vs) for i, c in enumerate(cents) for n, vs in prints.items()}
    for i in range(len(cents)):
        n = max(prints, key=lambda k: S[(i, k)])
        s = S[(i, n)]
        others_n = max([S[(i, k)] for k in prints if k != n], default=-1.0)
        others_v = max([S[(j, n)] for j in range(len(cents)) if j != i], default=-1.0)
        # The weaker route needs something to be ahead OF: with one voice and one print, only SAME.
        alone = len(prints) == 1 and len(cents) == 1
        if s >= SAME or (not alone and s >= WEAK and s - others_n >= MARGIN and s - others_v >= MARGIN):
            out[i] = (n, s)
    return out


def label(segments, audio, offset, owner, room, in_room=False):
    """Set "speaker" on each segment of one track. `room`: True for the mic track (owner and people
    beside them), False for the call audio. Segments are dicts with start/end in call time.
    `in_room`: the owner sat in a meeting room that was on the call, joined muted only to record:
    the mic's main voice may well be someone else in that room, so it is the owner only when the
    owner's print says so, and the call never teaches this Mac the owner's voice.
    Unknown voices with mass are "Speaker N" on the call audio (a single one is "Other side") and
    "Speaker in the room" on the mic ("Speaker in the room 1", "... 2" when there are several).

    Returns what learn_call() needs from this track, numbers only (save_call_voices() writes it):
    {"labels": {unnamed label: {"centroid", "seconds"}}, "owner": {"centroid", "seconds", "printed"}
    (the mic's main voice labelled the owner), "matched": {name: seconds}}; {} without audio."""
    if not segments:
        return {}
    if audio is None:
        for s in segments:
            s["speaker"] = owner if room else "Other side"
        return {}
    prints = known()
    if not room:
        prints = {k: v for k, v in prints.items() if k != owner}   # the owner is never on the call audio
    clip = lambda s: audio[max(0, int((s["start"] - offset) * SR)): max(0, int((s["end"] - offset) * SR))]
    longs, embs, durs = [], [], []
    for i, s in enumerate(segments):
        if s["end"] - s["start"] >= LONG:
            e = embed(clip(s))
            if e is not None:
                longs.append(i); embs.append(e); durs.append(s["end"] - s["start"])
    names = {}   # segment index → label
    voices = []  # (label, centroid)
    out = {"labels": {}, "matched": {}}
    if longs:
        groups = group(embs, durs)
        cents = []
        for g in groups:
            c = np.mean([embs[k] for k in g], axis=0)
            cents.append(c / np.linalg.norm(c))
        matched = name_voices(cents, prints)
        # One voice on the mic and no print of the owner's: maybe no meeting room at all (the far
        # end's speaker can send the owner's own voice back late, which looks the same to
        # transcribe.drop_doubles()), so the owner is named as usual. A room call never teaches
        # the owner's voice either way.
        # With the owner's print, a voice it doesn't match is never taken for the owner in a room.
        out["voices"] = len(groups)
        learn_owner = not in_room
        in_room = in_room and (len(groups) > 1 or owner in prints)
        unknown, owner_done = 0, False
        for gi, g in enumerate(groups):
            secs = sum(durs[k] for k in g)
            big = secs >= MASS_S and len(g) >= MASS_N
            if gi in matched:
                who = matched[gi][0]
            elif room and not in_room and owner not in prints and not owner_done:
                who = owner          # no print yet: the main unmatched voice on the mic is the owner's
            elif room and not in_room and not owner_done and gi == 0 and not any(m[0] == owner for m in matched.values()):
                who = owner          # nothing matched the owner's print: the main voice on the mic is still theirs
            elif room and not in_room and owner in prints and score(cents[gi], prints[owner]) >= OWNER_LOW:
                who = owner          # muffled, but still nearer the owner than anyone
            elif big:
                unknown += 1
                who = f"{ROOM if room else 'Speaker'} {unknown}"
            else:
                who = None           # a small voice no print knows: joins the nearest voice below
            if who == owner and not owner_done and room and (learn_owner or gi in matched):
                out["owner"] = {"centroid": cents[gi], "seconds": secs, "printed": owner in prints}
            if gi in matched and who:
                out["matched"][who] = out["matched"].get(who, 0.0) + secs
            elif who and unnamed(who):
                out["labels"][who] = {"centroid": cents[gi], "seconds": secs}
            owner_done = owner_done or who == owner
            for k in g:
                names[longs[k]] = who
            if who:
                voices.append((who, cents[gi]))
        # A small unmatched group takes the nearest real voice (or, failing that, the main one).
        for k, i in enumerate(longs):
            if names[i] is None:
                names[i] = max(voices, key=lambda v: float(v[1] @ embs[k]))[0] if voices else (owner if room else "Other side")
        if room and owner in prints and learn_owner:   # never from a meeting room's mic
            adapt(owner, [(embs[k], durs[k]) for k, i in enumerate(longs) if names[i] == owner], prints[owner],
                  [v for n, v in prints.items() if n != owner])
    # Short lines: the voice they clearly fit, else the voice of the nearest decided line.
    decided = sorted((segments[i]["start"], n) for i, n in names.items())
    byname = {}
    for n, c in voices:
        byname.setdefault(n, []).append(c)
    for i, s in enumerate(segments):
        if i in names:
            continue
        if len(byname) > 1:
            e = embed(clip(s))
            if e is not None:
                fit = sorted(((score(e, cs), n) for n, cs in byname.items()), reverse=True)
                if fit[0][0] >= SHORT_FIT and fit[0][0] - fit[1][0] >= SHORT_MARGIN:
                    names[i] = fit[0][1]
                    continue
        names[i] = (min(decided, key=lambda d: abs(d[0] - s["start"]))[1] if decided
                    else owner if room else "Other side")
    # One unknown voice: on the call audio it is "Other side" (never learned: it can be several
    # people); on the mic it is "Speaker in the room", without a number. Matched by the exact
    # label pattern, so a name can never be taken for one (RESERVED keeps such names out anyway).
    pat = re.compile(r"Speaker \d+" if not room else re.escape(ROOM) + r" \d+")
    spk = {n for n in names.values() if pat.fullmatch(n)}
    if len(spk) == 1:
        (only,) = spk
        to = ROOM if room else "Other side"
        names = {i: (to if n == only else n) for i, n in names.items()}
        if only in out["labels"]:
            v = out["labels"].pop(only)
            if room:
                out["labels"][ROOM] = v
    for i, s in enumerate(segments):
        s["speaker"] = names[i]
    # The mic heard the owner and no one else (judged by voice: lines too short to judge say nothing).
    out["only_owner"] = bool(room and voices and {n for n, _ in voices} == {owner})
    return out


def save_call_voices(d, tracks):
    """Write .voices.json in the call folder: each unnamed voice's average print and seconds of
    speech, the mic's main voice (the owner's) and the names matched by print, from label()'s
    results per track ("mic", "system"). Numbers only, no audio. A dot file, so neither Claude
    session may write it; learn_call() reads it once the call is filed."""
    labels, matched, mic_matched, owner = {}, {}, {}, None
    for track, info in tracks.items():
        for k, v in (info or {}).get("labels", {}).items():
            labels[k] = {"centroid": [round(float(x), 5) for x in v["centroid"]], "seconds": round(float(v["seconds"]), 1),
                         "track": track}
        for k, v in (info or {}).get("matched", {}).items():
            matched[k] = round(matched.get(k, 0.0) + float(v), 1)
            if track == "mic":
                mic_matched[k] = round(float(v), 1)
        o = (info or {}).get("owner")
        if o and track == "mic":
            owner = {"centroid": [round(float(x), 5) for x in o["centroid"]], "seconds": round(float(o["seconds"]), 1),
                     "printed": bool(o.get("printed"))}
    if owner and _learned().get(OWNER_OFF):
        owner = None   # the owner said Forget: their print isn't learned from calls, so none is kept in them
    util.atomic_write_json(os.path.join(d, ".voices.json"), {"v": 2, "labels": labels, "owner": owner, "matched": matched,
                                                            "mic_matched": mic_matched})


def adapt(owner, lines, mine, others=()):
    """A call that clearly matched the owner in a room or on a mic their prints don't cover yet
    adds a print for it, so the next call there matches better. Only from the owner's own mic,
    only with ≥ 30 s of lines that fit the ENROLLED print (≥ WEAK; adapted prints can't vouch for
    more adapted prints, so they never drift away from the owner) and nobody else nearly as well;
    at most one a week, at most MAX_PRINTS in all, the oldest adapted one goes. Never shared."""
    with store_lock():
        _adapt(owner, lines, mine, others)


def _adapt(owner, lines, mine, others):
    voices = _voices()
    me = _mine(voices, owner)
    base = _unit(me["print"]) if me else None
    if base is None:
        return
    extra = me.get("extra") or []
    if extra and time.time() - float(extra[-1].get("at", 0)) < ADAPT_EVERY:
        return
    good = [(e, d) for e, d in lines
            if float(e @ base) >= WEAK and all(float(e @ base) - score(e, o) >= MARGIN for o in others)]
    if sum(d for _, d in good) < 30:
        return
    c = np.sum([e * d for e, d in good], axis=0); c /= np.linalg.norm(c)
    if score(c, mine) >= 0.85 or float(c @ base) < WEAK:
        return   # this room is already covered (or the lines don't add up to the owner's voice)
    me["extra"] = (extra + [{"print": [round(float(x), 5) for x in c], "made": time.strftime("%Y-%m-%d"),
                             "at": int(time.time())}])[-(MAX_PRINTS - 1):]
    _save_voices(voices)
    print(f"voice: added a print for {owner} from this call's room/mic ({len(me['extra'])} adapted)")


# --- Learning voices from this Mac's own filed calls ------------------------------------------
# Nobody is asked to label anything. After a call is filed, the voices the filing named in
# speakers.json ("Speaker 2" → "Dana Cohen") can teach this Mac those voices, and the owner's own
# print is made from the owner's mic when there is none. transcribe.py leaves the numbers for it
# in the call folder (.voices.json: each unnamed voice's average print and seconds of speech;
# neither Claude session may read or write it).
#
# A name the model gave is a claim, not proof, so one call only makes a *candidate*. It becomes a
# print when a call on another day names a voice the same way and the two agree (≥ AGREE: the
# "same person" bar SAME; the same person on another mic or codec can fall below it, and then it
# simply waits for another call). Different days, not just different folders: one meeting can be
# split into two recordings. That is also the scope rule: only people named on two days are ever
# learned, which keeps one-off guests out; teammates who run the recorder already have their
# signed print from the team database, and a name that has any print is never learned over.
# Refused: the owner's name (or part of it), a single word, digits or a role ("Guest 2", "the
# CFO"), a name that mixes scripts or looks like another known name, a name `forget` was told
# about, a voice ≥ SAME to anyone with a print (the owner included) or to the owner's candidate
# voice (stricter than OWNER_LIKE, which is for signed prints with a teammate's key behind them),
# and "Other side" (it can be several people). Learned prints stay on this Mac (never shared), are
# dated, at most MAX_LEARNED (when full, the one not heard for longest makes room), and forgotten
# a year after a call last matched them.
LEARNED = os.environ.get("CALLREC_LEARNED_VOICES") or os.path.join(cfg.SUPPORT, "learned-voices.json")   # env: tests
LEARN_MIN_S = 20.0       # a named voice needs this much speech in a call to be a candidate
OWNER_MIN_S = 60.0       # the mic's main voice needs this much to be a candidate for the owner's print
AGREE = SAME             # two days' candidates for one name this close are one voice
OWNER_AGREE = 0.70       # the owner's own mic is steadier (same mic ~0.8-0.97): a higher bar for a print that is shared
CONFIRM_DAYS = 3         # an automatic owner print is shared only after matching the owner on this many more days
CONFIRM_MIN_S = 30.0     # ...with this much of the owner's speech that day
MAX_LEARNED = 20
MAX_CANDIDATES = 3       # per name (and for the owner: 5), one per day
MAX_CANDIDATE_NAMES = 60
CANDIDATE_FORGET = 180 * 86400
LEARNED_FORGET = 365 * 86400
# Words that make a label a role, not a person's name ("Guest 2", "Customer", "The CFO"). Words that
# are also given names or surnames (Guy, An, Man, Head, Lead, Host...) are left out: they'd refuse real people.
ROLE_WORDS = frozenset("""
guest guests customer client prospect user caller cohost moderator interviewer interviewee candidate
recruiter participant attendee speaker unknown person someone woman colleague teammate coworker
partner investor founder cofounder advisor assistant manager engineer developer designer sales support team
ceo cfo cto coo cmo cro cpo vp director president owner boss the other side room mr mrs ms dr
""".split())


OWNER_OFF = "owner_off"   # in learned-voices.json: the owner said Forget (when), so no automatic print again


def _learned():
    try:
        v = json.load(open(LEARNED))
        return v if isinstance(v, dict) else {}
    except Exception:
        return {}


def _save_learned(store):
    util.atomic_write_json(LEARNED, store)


def _rounded(v):
    return [round(float(x), 5) for x in v]


def _owner_parts(owner):
    return {norm_name(w) for w in str(owner).split() if norm_name(w)}


def _is_owner_name(name, owner):
    """The owner's name, a lookalike of it, or a part of it ("Dana" for "Dana Cohen")."""
    if not owner:
        return False
    if norm_name(name) == norm_name(owner) or skeleton(name) == skeleton(owner):
        return True
    parts, mine = _owner_parts(name), _owner_parts(owner)
    return bool(parts) and (parts <= mine or mine <= parts)


def learnable_name(name):
    """A person's full name, not a placeholder or a role: two words or more, no digits, no role word."""
    words = [norm_name(w) for w in str(name).split()]
    return (len([w for w in words if w]) >= 2 and not any(ch.isdigit() for ch in str(name))
            and not any(w in ROLE_WORDS for w in words))


def call_day(d, meta):
    """The call's calendar day ("2026-01-02", as recorded: startedAt, else the folder name), or None."""
    for v in ((meta or {}).get("startedAt") if isinstance(meta, dict) else None, os.path.basename(d)):
        m = re.match(r"(\d{4}-\d{2}-\d{2})", str(v or ""))
        if m:
            return m.group(1)
    return None


def _mean(a, wa, b, wb):
    m = np.asarray(a) * wa + np.asarray(b) * wb
    return m / np.linalg.norm(m)


def learn_call(d):
    """After a call was filed: learn the voices its filing named (see above), make the owner's print
    from the mic when there is none (learn_owner), and count an automatic owner print's matches.
    Prints what it did, in a word. Holds the voice files' lock throughout."""
    with store_lock():
        _learn_call(os.path.abspath(d))


def _learn_call(d):
    try:
        info = json.load(open(os.path.join(d, ".voices.json")))
    except Exception:
        print("voices: nothing to learn from this call (no .voices.json)")
        return
    try:
        meta = json.load(open(os.path.join(d, "meta.json")))
    except Exception:
        meta = {}
    if not isinstance(info, dict) or (isinstance(meta, dict) and meta.get("test")):
        return   # a scripted test call: its voices are text-to-speech
    try:
        call_type = json.load(open(os.path.join(d, "result.json"))).get("call_type")
    except Exception:
        call_type = None
    if call_type == "empty":
        return
    day = call_day(d, meta)
    if not day:
        print("voices: the call's day is unknown; nothing learned")
        return
    try:
        named = json.load(open(os.path.join(d, "speakers.json")))
    except Exception:
        named = {}
    named = named if isinstance(named, dict) else {}
    # The owner's own names (Fix speaker names) over the session's: a wrong name they put right is
    # never learned, and theirs is.
    import util
    named = util.with_fixes({k: v for k, v in named.items() if isinstance(k, str) and isinstance(v, str)}, d)
    c = cfg.load()
    owner = c.get("ownerName") or ""
    call = os.path.basename(d)
    now = time.time()
    store = _learned()
    store["candidates"] = {k: [x for x in v if isinstance(x, dict) and now - x.get("at", 0) < CANDIDATE_FORGET]
                           for k, v in (store.get("candidates") or {}).items() if isinstance(v, list)}
    store["candidates"] = {k: v for k, v in store["candidates"].items() if v}
    store["people"] = {k: v for k, v in (store.get("people") or {}).items()
                       if isinstance(v, dict) and now - v.get("seen", 0) < LEARNED_FORGET}
    _confirm_owner(info, day, owner)
    learn_owner(store, info, named, call, day, owner)
    for name in (info.get("matched") or {}):    # a learned voice matched again: keep it
        p = store["people"].get(norm_name(name))
        if p:
            p["seen"] = now
    # A personal call teaches the owner's own print only: no prints of family or friends.
    if str(call_type or "").strip().casefold() != "personal":
        _learn_named(store, info, named, call, day, owner, now)
    _save_learned(store)


def _learn_named(store, info, named, call, day, owner, now):
    labels = info.get("labels") if isinstance(info.get("labels"), dict) else {}
    kn = known()
    known_keys = {norm_name(n) for n in kn}
    refused = store.get("refused") if isinstance(store.get("refused"), dict) else {}
    owner_cands = [u for u in (_unit(x.get("print")) for x in store.get("owner") or [] if isinstance(x, dict)) if u is not None]
    by_name = {}
    for lab, name in named.items():
        if not unnamed(lab) or lab not in labels:   # "Other side", made-up labels: never
            continue
        n = plain_name(unicodedata.normalize("NFKC", str(name)))
        if n:
            by_name.setdefault(norm_name(n), []).append((lab, n))
    for key, items in by_name.items():
        lab, name = items[0]
        if len(items) > 1:
            print(f"voices: {name} not learned: two voices in this call were given that name")
            continue
        if _is_owner_name(name, owner):
            print(f"voices: {name} not learned: that is the owner's name (the owner's print comes from the owner's mic)")
            continue
        if not learnable_name(name):
            print(f"voices: {name} not learned: not a full name (a single word, digits or a role)")
            continue
        if key in refused:
            print(f"voices: {name} not learned: it was forgotten on purpose")
            continue
        if mixed_script(name):
            print(f"voices: {name} not learned: the name mixes writing systems")
            continue
        if key in known_keys:
            continue   # has a print already (enrolled, settings, a teammate's, or learned): never replaced
        look = skeleton(name)
        if any(skeleton(n) == look and norm_name(n) != key
               for n in [*kn, *(x.get("name", "") for v in store["candidates"].values() for x in v)]):
            print(f"voices: {name} not learned: the name looks like another person's name")
            continue
        v, secs = _unit((labels[lab] or {}).get("centroid")), float((labels[lab] or {}).get("seconds") or 0)
        if v is None or secs < LEARN_MIN_S:
            continue
        near = [n for n, vs in kn.items() if score(v, vs) >= SAME] + (["the owner"] if any(float(u @ v) >= SAME for u in owner_cands) else [])
        if near:
            print(f"voices: {name} not learned: the voice is too close to {near[0]}'s")
            continue
        # One candidate per day: a meeting split into two recordings is still one day.
        cands = [x for x in store["candidates"].get(key, [])
                 if x.get("day") and x.get("day") != day and _unit(x.get("print")) is not None]
        agree = sorted(((float(_unit(x["print"]) @ v), x) for x in cands), key=lambda t: -t[0])
        if agree and agree[0][0] >= AGREE:
            # Full: the voice not heard for longest makes room, so the list follows who the owner
            # talks to now (a new weekly contact isn't refused for someone last heard months ago).
            while len(store["people"]) >= MAX_LEARNED:
                old = min(store["people"], key=lambda k: (store["people"][k] or {}).get("seen", 0) if isinstance(store["people"][k], dict) else 0)
                print(f"voices: forgot {(store['people'][old] or {}).get('name', old) if isinstance(store['people'][old], dict) else old}'s voice "
                      f"(not heard for longest) to make room: this Mac keeps {MAX_LEARNED} learned voices")
                store["people"].pop(old)
            x = agree[0][1]
            p = _mean(_unit(x["print"]), float(x.get("seconds") or 1), v, secs)
            store["people"][key] = {"name": name, "prints": [_rounded(p)], "made": time.strftime("%Y-%m-%d"),
                                    "at": int(now), "seen": now, "calls": [x.get("call"), call], "days": [x.get("day"), day]}
            store["candidates"].pop(key, None)
            print(f"voices: learned {name}'s voice (named on two days that agree, {agree[0][0]:.2f})")
            continue
        cands.append({"name": name, "print": _rounded(v), "seconds": round(secs, 1), "call": call, "day": day, "at": int(now)})
        store["candidates"][key] = cands[-MAX_CANDIDATES:]
        print(f"voices: {name} is a candidate ({len(store['candidates'][key])} day(s); learned once two days agree)")
    if len(store["candidates"]) > MAX_CANDIDATE_NAMES:
        keep = sorted(store["candidates"], key=lambda k: -max(x.get("at", 0) for x in store["candidates"][k]))[:MAX_CANDIDATE_NAMES]
        store["candidates"] = {k: store["candidates"][k] for k in keep}


def _confirm_owner(info, day, owner):
    """An automatic owner print that matched the owner on the mic again (≥ CONFIRM_MIN_S), on a day
    other than the ones it was made from, counts that day. my_lines() shares it from CONFIRM_DAYS."""
    voices = _voices()
    me = _mine(voices, owner)
    if not me or not me.get("auto"):
        return
    secs = float(((info.get("mic_matched") or {}) if isinstance(info.get("mic_matched"), dict) else {}).get(owner) or 0)
    seen = set(me.get("confirmed") or []) | set(me.get("days") or [])
    if secs >= CONFIRM_MIN_S and day not in seen:
        me["confirmed"] = sorted(set(me.get("confirmed") or []) | {day})
        _save_voices(voices)
        print(f"voices: {owner}'s automatic print matched again ({len(me['confirmed'])} of {CONFIRM_DAYS} days before it is shared)")


def learn_owner(store, info, named, call, day, owner):
    """No print for the owner yet (none enrolled, none made): the mic's main voice, the one
    labelled the owner, with ≥ OWNER_MIN_S of speech, is a candidate, but only from a call where
    nobody else spoke on the mic with real mass (no unnamed mic voice, no one else matched there)
    and the filing didn't name another voice as the owner or the owner's voice as someone else.
    Two candidates from different days that agree (≥ OWNER_AGREE) make the owner's print, marked
    "auto". It is used like an enrolled one (adapt() builds on it), shared only once confirmed
    (my_lines), deleted by `forget-owner` (after which none is made from calls again), and
    replaced by `enroll`."""
    if store.pop("owner_refused", None):
        # An older version kept each forgotten owner print whole, to compare with. They go; the
        # owner's choice stays as the mark alone.
        store[OWNER_OFF] = int(time.time())
    o = info.get("owner")
    if not owner or not isinstance(o, dict):
        return
    if store.get(OWNER_OFF):
        store.pop("owner", None)
        return   # the owner said Forget: no print of theirs from calls, only one they record (enroll)
    voices = _voices()
    if _mine(voices, owner):
        return   # enrolled, or already made: adapt() takes it from there
    v, secs = _unit(o.get("centroid")), float(o.get("seconds") or 0)
    if v is None or secs < OWNER_MIN_S or o.get("printed"):
        return
    labels = info.get("labels") if isinstance(info.get("labels"), dict) else {}
    mic_matched = info.get("mic_matched")
    if (any(isinstance(x, dict) and x.get("track") == "mic" for x in labels.values())
            or not isinstance(mic_matched, dict) or any(norm_name(n) != norm_name(owner) for n in mic_matched)):
        print("voices: someone else spoke on the mic in this call; not used for the owner's print")
        return
    for lab, name in named.items():
        if _is_owner_name(str(name), owner) and norm_name(lab) != norm_name(owner):
            print("voices: the filing named another voice as the owner; not used for the owner's print")
            return
        if norm_name(lab) == norm_name(owner) and not _is_owner_name(str(name), owner):
            print("voices: the filing named the owner's voice as someone else; not used for the owner's print")
            return
    others = {n: vs for n, vs in known().items() if norm_name(n) != norm_name(owner)}
    if any(score(v, vs) >= SAME for vs in others.values()):
        print("voices: this call's main mic voice is too close to someone else's print; not used for the owner's")
        return
    cands = [x for x in store.get("owner") or []
             if isinstance(x, dict) and x.get("day") and x.get("day") != day and _unit(x.get("print")) is not None]
    agree = sorted(((float(_unit(x["print"]) @ v), x) for x in cands), key=lambda t: -t[0])
    if agree and agree[0][0] >= OWNER_AGREE:
        x = agree[0][1]
        p = _mean(_unit(x["print"]), float(x.get("seconds") or 1), v, secs)
        voices[OWNER_KEY] = {"print": _rounded(p), "made": time.strftime("%Y-%m-%d"), "auto": True,
                             "calls": [x.get("call"), call], "days": [x.get("day"), day], "confirmed": []}
        _save_voices(voices)
        store.pop("owner", None)
        print(f"voices: made {owner}'s voice print from two days that agree ({agree[0][0]:.2f}); "
              f"shared once it matches on {CONFIRM_DAYS} more days")
        return
    cands.append({"print": _rounded(v), "seconds": round(secs, 1), "call": call, "day": day, "at": int(time.time())})
    store["owner"] = cands[-5:]
    print(f"voices: a candidate for {owner}'s print ({len(store['owner'])} day(s); made once two days agree)")


def enroll(name, path):
    import transcribe
    wav = path + ".16k.wav"
    transcribe.to_wav(path, wav)
    try:
        audio = transcribe.load_wav(wav)
    finally:
        if os.path.exists(wav):
            os.remove(wav)
    if voiced(audio).size < 8 * SR:
        sys.exit("not enough speech: read the whole sentence aloud, about 15 seconds")
    p = print_from(audio)
    if p is None:
        sys.exit("couldn't make a voice print from that recording")
    with store_lock():
        voices = _voices()
        voices.pop(name, None)   # older files keyed the owner's print by name
        # A new enrolment starts over: the adapted prints were relative to the old one.
        voices[OWNER_KEY] = {"print": [round(float(x), 5) for x in p], "made": time.strftime("%Y-%m-%d")}
        _save_voices(voices)
        store = _learned()
        # An enrolled print ends the automatic one's candidates, and a Forget before it.
        if any([store.pop("owner", None) is not None, store.pop(OWNER_OFF, None) is not None,
                store.pop("owner_refused", None) is not None]):
            _save_learned(store)
    print(f"voice print saved for {name}")


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "enroll":
        enroll(sys.argv[2], sys.argv[3])
    elif len(sys.argv) == 3 and sys.argv[1] == "learn":
        learn(sys.argv[2])
    elif len(sys.argv) == 3 and sys.argv[1] == "learn-call":
        learn_call(sys.argv[2])
    elif len(sys.argv) == 3 and sys.argv[1] == "forget":
        forget(sys.argv[2])
    elif len(sys.argv) == 2 and sys.argv[1] == "forget-owner":
        forget_owner()
    elif len(sys.argv) == 2 and sys.argv[1] == "print":
        name = cfg.load().get("ownerName", "")
        me = _mine(_voices(), name)
        if not me:
            sys.exit("no voice print on this Mac")
        print(json.dumps({name: me["print"]}))
    else:
        sys.exit(__doc__)
