"""speakers.py: the labels for unknown voices, and learning voices from filed calls (learn_call:
other people after two agreeing calls, the owner's own print from the mic). Synthetic vectors
only: the speaker model is never loaded (embed() is replaced by a lookup on the audio)."""
import json
import os

import numpy as np
import pytest

from voice_lines import unnamed


@pytest.fixture
def sp(clean_support, write_config, tmp_path, monkeypatch):
    import speakers
    monkeypatch.setattr(speakers, "PEER_VOICES", str(tmp_path / "peer-voices.json"))
    monkeypatch.setattr(speakers, "VOICES", str(tmp_path / "voices.json"))
    monkeypatch.setattr(speakers, "KEY_FILE", str(tmp_path / "voice-key"))
    monkeypatch.setattr(speakers, "LEARNED", str(tmp_path / "learned-voices.json"))
    write_config({"ownerName": "Alex Stone"})
    speakers._test_tmp = tmp_path
    return speakers


def vec(seed):
    v = np.random.default_rng(seed).standard_normal(192)
    return v / np.linalg.norm(v)


def noisy(base, seed, n=0.2):
    v = base + n * np.random.default_rng(seed).standard_normal(192) / np.sqrt(192)
    return v / np.linalg.norm(v)


def toward(a, b, s):
    """A unit vector whose cosine with `a` is exactly `s`, in the plane of a and b."""
    a = np.asarray(a); b = np.asarray(b) - (np.asarray(b) @ a) * a
    b /= np.linalg.norm(b)
    return s * a + np.sqrt(1 - s * s) * b


# --- labels ----------------------------------------------------------------------------------

def track(sp, monkeypatch, voices, owner_print=None):
    """Segments of 5 s, one voice each (`voices`: a list of base vectors, one per line). embed()
    reads which line it is from the audio itself, so the real label() runs end to end."""
    SR = sp.SR
    audio = np.zeros(SR * 5 * len(voices), dtype=np.float32)
    table, segs = {}, []
    for i, base in enumerate(voices):
        audio[i * 5 * SR:(i + 1) * 5 * SR] = i + 1
        table[i + 1] = noisy(base, 100 + i)
        segs.append({"start": i * 5.0, "end": i * 5.0 + 5.0})
    monkeypatch.setattr(sp, "embed", lambda a: table.get(int(round(float(a[len(a) // 2])))) if len(a) else None)
    if owner_print is not None:
        sp._save_voices({sp.OWNER_KEY: {"print": list(owner_print)}})
    return segs, audio


def test_unnamed_labels():
    for l in ("Speaker 1", "Speaker 12", "Speaker in the room", "Speaker in the room 2", "In the room 3"):
        assert unnamed(l), l
    for l in ("Other side", "Dana", "Speaker", "Speaker in the room x", "In the room", "Speaker 1 ", "Speakers 1"):
        assert not unnamed(l), l


def test_one_room_voice_is_speaker_in_the_room(sp, monkeypatch):
    a, b = vec(1), vec(2)
    segs, audio = track(sp, monkeypatch, [a, a, b, a, b, a, b, a])
    out = sp.label(segs, audio, 0, "Alex Stone", room=True)
    assert {s["speaker"] for s in segs} == {"Alex Stone", "Speaker in the room"}
    assert set(out["labels"]) == {"Speaker in the room"}
    assert out["owner"]["seconds"] == 25 and not out["owner"]["printed"]
    assert float(np.asarray(out["owner"]["centroid"]) @ a) > 0.9


def test_several_room_voices_are_numbered(sp, monkeypatch):
    a, b, c = vec(1), vec(2), vec(3)
    segs, audio = track(sp, monkeypatch, [a, b, c, a, b, c, a, b, c, a])
    out = sp.label(segs, audio, 0, "Alex Stone", room=True)
    assert {s["speaker"] for s in segs} == {"Alex Stone", "Speaker in the room 1", "Speaker in the room 2"}
    assert set(out["labels"]) == {"Speaker in the room 1", "Speaker in the room 2"}


def test_call_audio_labels(sp, monkeypatch):
    a, b = vec(1), vec(2)
    segs, audio = track(sp, monkeypatch, [a, b, a, b, a, b])
    out = sp.label(segs, audio, 0, "Alex Stone", room=False)
    assert {s["speaker"] for s in segs} == {"Speaker 1", "Speaker 2"}
    assert set(out["labels"]) == {"Speaker 1", "Speaker 2"} and "owner" not in out
    segs, audio = track(sp, monkeypatch, [a, a, a, a])
    out = sp.label(segs, audio, 0, "Alex Stone", room=False)
    assert {s["speaker"] for s in segs} == {"Other side"}
    assert out["labels"] == {}          # "Other side" is never saved for learning


def test_only_exact_labels_collapse_into_other_side(sp, monkeypatch, write_config):
    # A print named like a label ("Speaker Ann", from settings) is a person, not an unknown voice.
    a, b = vec(1), vec(2)
    write_config({"ownerName": "Alex Stone", "voicePrints": {"Speaker Ann": list(b)}})
    segs, audio = track(sp, monkeypatch, [a, b, a, b, a, b])
    sp.label(segs, audio, 0, "Alex Stone", room=False)
    assert {s["speaker"] for s in segs} == {"Other side", "Speaker Ann"}


def test_room_voice_never_collapses_into_other_side(sp, monkeypatch):
    # The mic's single unknown is "Speaker in the room", never "Other side" (the two kinds stay apart).
    a, b = vec(1), vec(2)
    segs, audio = track(sp, monkeypatch, [a, b, a, b, a, b, a])
    sp.label(segs, audio, 0, "Alex Stone", room=True)
    assert "Other side" not in {s["speaker"] for s in segs}


def test_save_call_voices(sp, monkeypatch, tmp_path):
    a, b = vec(1), vec(2)
    segs, audio = track(sp, monkeypatch, [a, a, b, a, b, a, b, a])
    mic = sp.label(segs, audio, 0, "Alex Stone", room=True)
    sp.save_call_voices(str(tmp_path), {"mic": mic, "system": {}})
    got = json.loads((tmp_path / ".voices.json").read_text())
    assert set(got["labels"]) == {"Speaker in the room"} and got["labels"]["Speaker in the room"]["track"] == "mic"
    assert len(got["labels"]["Speaker in the room"]["centroid"]) == 192 and got["owner"]["seconds"] == 25


# --- learning from filed calls -----------------------------------------------------------------

DAYS = {}


def call(sp, name, labels=None, named=None, owner=None, call_type="sales", meta=None, day=None, mic_matched=None):
    """A filed call folder: .voices.json (label → (vector, seconds[, track])), speakers.json,
    result.json. Each folder name is its own day unless `day` says otherwise."""
    d = sp._test_tmp / name
    d.mkdir(exist_ok=True)
    day = day or DAYS.setdefault((str(sp._test_tmp), name), f"2026-01-{len(DAYS) % 28 + 1:02d}")
    (d / "meta.json").write_text(json.dumps(meta or {"ownerName": "Alex Stone", "startedAt": f"{day}T10:30:00+02:00"}))
    (d / "result.json").write_text(json.dumps({"filed": True, "call_type": call_type}))
    (d / ".voices.json").write_text(json.dumps({
        "v": 2,
        "labels": {k: {"centroid": list(v[0]), "seconds": v[1], "track": v[2] if len(v) > 2 else "system"}
                   for k, v in (labels or {}).items()},
        "owner": {"centroid": list(owner[0]), "seconds": owner[1], "printed": False} if owner else None,
        "matched": dict(mic_matched or {}), "mic_matched": dict(mic_matched or {})}))
    if named is not None:
        (d / "speakers.json").write_text(json.dumps(named))
    return str(d)


def learned(sp):
    return {v["name"] for v in sp._learned().get("people", {}).values()}


def test_learned_only_after_two_agreeing_calls(sp):
    d = vec(5)
    sp.learn_call(call(sp, "c1", {"Speaker 1": (noisy(d, 1), 30)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == set() and "Dana Cohen" not in sp.known()
    assert [x["call"] for x in sp._learned()["candidates"]["danacohen"]] == ["c1"]
    sp.learn_call(call(sp, "c1", {"Speaker 1": (noisy(d, 2), 30)}, {"Speaker 1": "Dana Cohen"}))   # the same call again
    assert learned(sp) == set()
    sp.learn_call(call(sp, "c2", {"Speaker in the room": (noisy(d, 3), 25)}, {"Speaker in the room": "Dana Cohen"}))
    assert learned(sp) == {"Dana Cohen"}
    p = sp._learned()["people"]["danacohen"]
    assert p["calls"] == ["c1", "c2"] and p["made"] and "danacohen" not in sp._learned()["candidates"]
    assert sp.best(noisy(d, 9), sp.known())[0] == "Dana Cohen"       # the next call names her by voice
    assert sp.my_lines() == []                                       # learned prints are never shared


def test_two_calls_that_disagree_learn_nothing(sp):
    sp.learn_call(call(sp, "c1", {"Speaker 1": (vec(5), 30)}, {"Speaker 1": "Dana Cohen"}))
    sp.learn_call(call(sp, "c2", {"Speaker 1": (toward(vec(5), vec(6), sp.AGREE - 0.05), 30)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == set()
    assert len(sp._learned()["candidates"]["danacohen"]) == 2
    sp.learn_call(call(sp, "c3", {"Speaker 1": (toward(vec(5), vec(7), sp.AGREE + 0.05), 30)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == {"Dana Cohen"}


def test_short_voices_and_unknown_labels_are_not_learned(sp):
    d = vec(5)
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (noisy(d, 1), sp.LEARN_MIN_S - 1)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == set() and not sp._learned().get("candidates")
    for c in ("c3", "c4"):   # a label the transcript never had, and "Other side", even with numbers planted
        sp.learn_call(call(sp, c, {"Other side": (d, 60), "Speaker 1": (vec(8), 60)}, {"Other side": "Dana Cohen", "Speaker 7": "Dana Cohen"}))
    assert learned(sp) == set() and not sp._learned().get("candidates")


@pytest.mark.parametrize("name", ["Alex Stone", "ALEX STONE", "Alex", "Stone", "Alеx Stone"])   # Cyrillic е last
def test_owner_name_is_never_learned(sp, name):
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(5), 60)}, {"Speaker 1": name}))
    assert learned(sp) == set() and not sp._learned().get("candidates")


def test_too_close_to_the_owner_is_refused(sp):
    me = vec(1)
    sp._save_voices({sp.OWNER_KEY: {"print": list(me)}})
    for s in (sp.SAME + 0.02, sp.OWNER_LIKE + 0.05):   # stricter than OWNER_LIKE: SAME already refuses
        for c in ("c1", "c2"):
            sp.learn_call(call(sp, c + str(s), {"Speaker 1": (toward(me, vec(2), s), 60)}, {"Speaker 1": "Dana Cohen"}))
        assert learned(sp) == set() and not sp._learned().get("candidates")
    for c in ("d1", "d2"):   # just under SAME: a different person
        sp.learn_call(call(sp, c, {"Speaker 1": (toward(me, vec(2), sp.SAME - 0.05), 60)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == {"Dana Cohen"}


def test_too_close_to_another_known_person_is_refused(sp, write_config):
    ben = vec(3)
    write_config({"ownerName": "Alex Stone", "voicePrints": {"Ben": list(ben)}})
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (toward(ben, vec(4), sp.SAME + 0.03), 60)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == set()


def test_too_close_to_the_owners_candidate_is_refused(sp):
    me = vec(1)
    sp.learn_call(call(sp, "c1", owner=(me, 90)))   # no print yet: the mic's main voice is a candidate
    for c in ("c2", "c3"):
        sp.learn_call(call(sp, c, {"Speaker in the room": (toward(me, vec(2), sp.SAME + 0.03), 60)}, {"Speaker in the room": "Dana Cohen"}))
    assert learned(sp) == set()


def test_a_name_with_a_print_is_never_learned_over(sp, write_config):
    write_config({"ownerName": "Alex Stone", "voicePrints": {"Dana Cohen": list(vec(3))}})
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(5), 60)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == set()
    assert float(sp.known()["Dana Cohen"][0] @ vec(3)) > 0.99


def test_two_voices_one_name_and_lookalikes(sp):
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(5), 60), "Speaker 2": (vec(6), 60)}, {"Speaker 1": "Dana Cohen", "Speaker 2": "Dana Cohen"}))
    assert learned(sp) == set()
    for c in ("c3", "c4"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(5), 60)}, {"Speaker 1": "Dаna Cohen"}))   # Cyrillic а
    assert learned(sp) == set()


def test_personal_and_test_calls_teach_no_one_else(sp):
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(5), 60)}, {"Speaker 1": "Dana Cohen"}, call_type="personal"))
    assert learned(sp) == set()
    for c in ("c3", "c4"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(5), 60)}, {"Speaker 1": "Dana Cohen"}, meta={"ownerName": "Alex Stone", "test": True, "startedAt": "2026-02-0" + c[1] + "T10:00:00+02:00"}))
    assert learned(sp) == set()


def test_learned_voices_are_capped_the_one_not_heard_longest_makes_room(sp, monkeypatch):
    monkeypatch.setattr(sp, "MAX_LEARNED", 2)
    for i, n in enumerate(["Dana Cohen", "Eli Levi", "Noa Bar"]):
        for c in ("a", "b"):
            sp.learn_call(call(sp, f"{n}{c}", {"Speaker 1": (noisy(vec(10 + i), ord(c)), 60)}, {"Speaker 1": n}))
        if n == "Eli Levi":   # Dana heard again after Eli was learned: Eli is now the one not heard for longest
            store = json.loads(open(sp.LEARNED).read())
            for v in store["people"].values():
                v["seen"] -= 1000 if v["name"] == "Eli Levi" else 0
            open(sp.LEARNED, "w").write(json.dumps(store))
    assert learned(sp) == {"Dana Cohen", "Noa Bar"}


def test_teammates_signed_print_wins_over_a_learned_one(sp):
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (noisy(vec(5), ord(c[1])), 60)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == {"Dana Cohen"}
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    line = "Voice print: " + sp.encode("Dana Cohen", 222222, vec(8), Ed25519PrivateKey.generate())
    (sp._test_tmp / "seen.json").write_text(json.dumps([line]))
    sp.learn(str(sp._test_tmp / "seen.json"))
    assert float(sp.known()["Dana Cohen"][0] @ vec(8)) > 0.99


def test_forget_a_learned_voice(sp):
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (noisy(vec(5), ord(c[1])), 60)}, {"Speaker 1": "Dana Cohen"}))
    sp.forget("dana cohen")
    assert learned(sp) == set() and "Dana Cohen" not in sp.known()


# --- the owner's own print, made by itself ------------------------------------------------------

def owner_print(sp):
    return sp._voices().get(sp.OWNER_KEY)


def test_owner_print_after_two_agreeing_calls(sp):
    me = vec(1)
    sp.learn_call(call(sp, "c1", owner=(noisy(me, 1), 90)))
    assert owner_print(sp) is None
    sp.learn_call(call(sp, "c1", owner=(noisy(me, 2), 90)))   # the same call again is not a second call
    assert owner_print(sp) is None
    sp.learn_call(call(sp, "c2", owner=(noisy(me, 3), 70)))
    p = owner_print(sp)
    assert p["auto"] is True and p["calls"] == ["c1", "c2"] and float(np.asarray(p["print"]) @ me) > 0.95
    assert "owner" not in sp._learned()
    assert list(sp.known()) == ["Alex Stone"]
    assert sp.my_lines() == []                                       # not shared until confirmed
    sp.learn_call(call(sp, "c3", owner=(vec(9), 90)))                # made: later calls don't change it
    assert owner_print(sp)["print"] == p["print"]


def test_owner_print_needs_enough_speech_and_agreement(sp):
    me = vec(1)
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, owner=(noisy(me, ord(c[1])), sp.OWNER_MIN_S - 1)))
    assert owner_print(sp) is None
    sp.learn_call(call(sp, "c3", owner=(me, 90)))
    sp.learn_call(call(sp, "c4", owner=(toward(me, vec(2), sp.OWNER_AGREE - 0.05), 90)))
    assert owner_print(sp) is None
    sp.learn_call(call(sp, "c5", owner=(toward(me, vec(3), sp.OWNER_AGREE + 0.05), 90)))
    assert owner_print(sp)["auto"] is True


def test_owner_print_refused_near_someone_elses(sp, write_config):
    ben = vec(3)
    write_config({"ownerName": "Alex Stone", "voicePrints": {"Ben": list(ben)}})
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, owner=(noisy(toward(ben, vec(4), sp.SAME + 0.05), ord(c[1]), 0.01), 90)))
    assert owner_print(sp) is None


def test_enrolled_print_is_never_replaced_by_an_auto_one(sp):
    sp._save_voices({sp.OWNER_KEY: {"print": list(vec(7)), "made": "2026-01-01"}})
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, owner=(noisy(vec(1), ord(c[1])), 90)))
    assert owner_print(sp) == {"print": list(vec(7)), "made": "2026-01-01"}
    assert "owner" not in sp._learned()


def fake_enroll(sp, monkeypatch, tmp_path, v):
    import transcribe
    monkeypatch.setattr(transcribe, "to_wav", lambda src, dst: True)
    monkeypatch.setattr(transcribe, "load_wav", lambda p: np.random.default_rng(0).standard_normal(sp.SR * 20).astype(np.float32) * 0.1)
    monkeypatch.setattr(sp, "print_from", lambda audio: v)
    sp.enroll("Alex Stone", str(tmp_path / "sample.m4a"))


def test_enroll_replaces_the_auto_print(sp, monkeypatch, tmp_path):
    sp.learn_call(call(sp, "c1", owner=(vec(1), 90)))
    sp.learn_call(call(sp, "c2", owner=(noisy(vec(1), 2), 90)))
    assert owner_print(sp)["auto"] is True
    fake_enroll(sp, monkeypatch, tmp_path, vec(7))
    p = owner_print(sp)
    assert "auto" not in p and float(np.asarray(p["print"]) @ vec(7)) > 0.99
    sp.learn_call(call(sp, "c3", owner=(vec(4), 90)))   # an enrolled print: no more candidates
    assert "owner" not in sp._learned()


def test_enroll_drops_the_owner_candidates(sp, monkeypatch, tmp_path):
    sp.learn_call(call(sp, "c1", owner=(vec(1), 90)))
    assert sp._learned()["owner"]
    fake_enroll(sp, monkeypatch, tmp_path, vec(7))
    assert "owner" not in sp._learned()


def test_adapt_builds_on_the_auto_print(sp):
    sp.learn_call(call(sp, "c1", owner=(vec(1), 90)))
    sp.learn_call(call(sp, "c2", owner=(noisy(vec(1), 2), 90)))
    base = np.asarray(owner_print(sp)["print"])
    room = toward(base, vec(5), 0.6)                    # the owner in a new room: fits, but below 0.85
    sp.adapt("Alex Stone", [(noisy(room, i, 0.05), 5.0) for i in range(8)], sp.known()["Alex Stone"])
    assert len(owner_print(sp).get("extra") or []) == 1


# --- review fixes: days, the owner's mic, sharing, forgetting, roles, the lock ---------------------

def test_one_meeting_split_in_two_folders_is_one_day(sp):
    d, me = vec(5), vec(1)
    for c in ("c1", "c2"):   # a stream failure split one meeting into two recordings
        sp.learn_call(call(sp, c, {"Speaker 1": (noisy(d, ord(c[1])), 60)}, {"Speaker 1": "Dana Cohen"}, day="2026-03-04"))
        sp.learn_call(call(sp, "o" + c, owner=(noisy(me, ord(c[1])), 90), day="2026-03-05"))
    assert learned(sp) == set() and owner_print(sp) is None
    assert len(sp._learned()["candidates"]["danacohen"]) == 1 and len(sp._learned()["owner"]) == 1
    sp.learn_call(call(sp, "c3", {"Speaker 1": (noisy(d, 3), 60)}, {"Speaker 1": "Dana Cohen"}, day="2026-03-06"))
    sp.learn_call(call(sp, "oc3", owner=(noisy(me, 3), 90), day="2026-03-06"))
    assert learned(sp) == {"Dana Cohen"} and owner_print(sp)["days"] == ["2026-03-05", "2026-03-06"]


def test_no_day_no_learning(sp):
    for c in ("x1", "x2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(5), 60)}, {"Speaker 1": "Dana Cohen"}, meta={"ownerName": "Alex Stone"}))
    assert not sp._learned()


@pytest.mark.parametrize("how", ["room voice", "teammate matched", "older file"])
def test_owner_candidate_only_when_nobody_else_spoke_on_the_mic(sp, how):
    me = vec(1)
    for c in ("c1", "c2"):
        d = call(sp, c, {"Speaker in the room": (vec(6), 30, "mic")} if how == "room voice" else None,
                 owner=(noisy(me, ord(c[1])), 90), mic_matched={"Ben Lee": 40} if how == "teammate matched" else None)
        if how == "older file":
            v = json.loads(open(os.path.join(d, ".voices.json")).read())
            del v["mic_matched"]
            open(os.path.join(d, ".voices.json"), "w").write(json.dumps(v))
        sp.learn_call(d)
    assert owner_print(sp) is None and not sp._learned().get("owner")


def test_a_call_voice_does_not_stop_the_owner_candidate(sp):
    me = vec(1)
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(6), 30, "system")}, owner=(noisy(me, ord(c[1])), 90)))
    assert owner_print(sp)["auto"] is True


@pytest.mark.parametrize("named", [{"Speaker 1": "Alex Stone"}, {"Alex Stone": "Ben Lee"}])
def test_filing_names_veto_the_owner_candidate(sp, named):
    me = vec(1)
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (vec(6), 30)}, named, owner=(noisy(me, ord(c[1])), 90)))
    assert owner_print(sp) is None and not sp._learned().get("owner")


def make_auto(sp, me=None):
    me = vec(1) if me is None else me
    sp.learn_call(call(sp, "a1", owner=(noisy(me, 1), 90)))
    sp.learn_call(call(sp, "a2", owner=(noisy(me, 2), 90)))
    assert owner_print(sp)["auto"] is True
    return me


def test_auto_print_is_shared_only_after_three_more_days(sp):
    make_auto(sp)
    a2 = DAYS[(str(sp._test_tmp), "a2")]
    sp.learn_call(call(sp, "k0", mic_matched={"Alex Stone": 90}, day=a2))          # a day it was made from
    sp.learn_call(call(sp, "k1", mic_matched={"Alex Stone": 90}, day="2026-05-01"))
    sp.learn_call(call(sp, "k2", mic_matched={"Alex Stone": 90}, day="2026-05-01"))  # the same day again
    sp.learn_call(call(sp, "k3", mic_matched={"Alex Stone": sp.CONFIRM_MIN_S - 1}, day="2026-05-02"))  # too little
    sp.learn_call(call(sp, "k4", mic_matched={"Alex Stone": 90}, day="2026-05-03"))
    assert owner_print(sp)["confirmed"] == ["2026-05-01", "2026-05-03"] and sp.my_lines() == []
    sp.learn_call(call(sp, "k5", mic_matched={"Alex Stone": 90}, day="2026-05-04"))
    assert len(sp.my_lines()) == 1


def test_enrolled_print_is_shared_at_once(sp):
    sp._save_voices({sp.OWNER_KEY: {"print": list(vec(7)), "made": "2026-01-01"}})
    assert len(sp.my_lines()) == 1


def test_forget_owner_deletes_the_auto_print_and_keeps_no_copy(sp):
    me = make_auto(sp)
    sp.learn_call(call(sp, "e3", owner=(noisy(me, 3), 90)))   # no candidate while a print exists
    sp.forget("Alex Stone")
    store = sp._learned()
    assert owner_print(sp) is None and "owner" not in store
    # Nothing that could serve as a print is left: only the mark that it isn't learned again.
    assert "owner_refused" not in store and isinstance(store["owner_off"], int)
    assert "print" not in json.dumps(store) and "print" not in open(sp.VOICES).read()
    assert sp.my_lines() == []
    for c in ("e4", "e5"):   # not made again from calls, the same voice or another
        sp.learn_call(call(sp, c, owner=(noisy(me, ord(c[1])), 90)))
    other = vec(9)
    for c in ("f1", "f2"):
        sp.learn_call(call(sp, c, owner=(noisy(other, ord(c[1])), 90)))
    assert owner_print(sp) is None and "owner" not in sp._learned()


def test_forget_owner_takes_the_owners_print_out_of_every_call_folder(sp, write_config):
    """"Deleted from this Mac": each call's .voices.json held the mic's main voice (the owner's)."""
    write_config({"ownerName": "Alex Stone", "recordingsDir": str(sp._test_tmp)})
    me = make_auto(sp)
    guest = vec(5)
    dirs = [call(sp, n, {"Speaker 1": (guest, 40)}, owner=(noisy(me, i), 90)) for i, n in enumerate(("h1", "h2"))]
    sp.forget_owner()
    for d in dirs:
        info = json.load(open(os.path.join(d, ".voices.json")))
        assert info["owner"] is None and info["labels"]["Speaker 1"]["seconds"] == 40   # the rest stays
    # And a call transcribed after Forget keeps none either, until a sample is enrolled.
    d = sp._test_tmp / "h3"
    d.mkdir()
    track = {"labels": {}, "matched": {}, "owner": {"centroid": list(me), "seconds": 90.0, "printed": False}}
    sp.save_call_voices(str(d), {"mic": track})
    assert json.load(open(d / ".voices.json"))["owner"] is None
    store = sp._learned()
    store.pop(sp.OWNER_OFF)
    sp._save_learned(store)
    sp.save_call_voices(str(d), {"mic": track})
    assert json.load(open(d / ".voices.json"))["owner"]["seconds"] == 90.0


def test_prints_an_older_version_kept_after_forget_are_dropped(sp):
    me = vec(1)
    sp._save_learned({"owner_refused": [{"print": list(me), "at": 1}]})
    sp.learn_call(call(sp, "g1", owner=(noisy(me, 1), 90)))
    store = sp._learned()
    assert "owner_refused" not in store and store["owner_off"] and "owner" not in store
    sp.learn_call(call(sp, "g2", owner=(noisy(me, 2), 90)))
    assert owner_print(sp) is None


def test_forget_owner_keeps_an_enrolled_print(sp):
    sp._save_voices({sp.OWNER_KEY: {"print": list(vec(7)), "made": "2026-01-01"}})
    with pytest.raises(SystemExit):
        sp.forget_owner()
    assert owner_print(sp)["print"] == list(vec(7))


def test_forget_drops_a_candidate_and_refuses_the_name(sp):
    sp.learn_call(call(sp, "c1", {"Speaker 1": (vec(5), 60)}, {"Speaker 1": "Dana Cohen"}))
    sp.forget("Dana Cohen")
    assert "danacohen" not in sp._learned().get("candidates", {})
    for c in ("c2", "c3"):
        sp.learn_call(call(sp, c, {"Speaker 1": (noisy(vec(5), ord(c[1])), 60)}, {"Speaker 1": "Dana Cohen"}))
    assert learned(sp) == set() and not sp._learned().get("candidates")


@pytest.mark.parametrize("name", ["Dana", "Guest 2", "Customer", "CFO", "Interviewer", "The CFO", "Guest Speaker", "Dana Cohen 2"])
def test_placeholders_and_roles_are_not_learned(sp, name):
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (noisy(vec(5), ord(c[1])), 60)}, {"Speaker 1": name}))
    assert learned(sp) == set() and not sp._learned().get("candidates")


def test_hebrew_full_names_are_learned(sp):
    for c in ("c1", "c2"):
        sp.learn_call(call(sp, c, {"Speaker 1": (noisy(vec(5), ord(c[1])), 60)}, {"Speaker 1": "דנה כהן"}))
    assert learned(sp) == {"דנה כהן"}


def test_learn_call_waits_for_the_lock(sp):
    import fcntl
    import threading
    import time
    d = call(sp, "c1", {"Speaker 1": (vec(5), 60)}, {"Speaker 1": "Dana Cohen"})
    fd = os.open(os.path.join(os.path.dirname(sp.VOICES), "voices.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)   # another process changing the voice files
    t = threading.Thread(target=sp.learn_call, args=(d,))
    t.start()
    time.sleep(0.4)
    assert t.is_alive() and not os.path.exists(sp.LEARNED)
    os.close(fd)
    t.join(5)
    assert not t.is_alive() and sp._learned()["candidates"]["danacohen"]


def test_names_that_share_a_word_with_a_role_are_still_names(sp):
    for n in ("Guy Levi", "An Nguyen", "Lead Belly", "Dana Head"):
        assert sp.learnable_name(n), n
    for n in ("The CFO", "Guest 2", "Customer", "Sales Director"):
        assert not sp.learnable_name(n), n


def test_in_a_meeting_room_a_colleague_is_not_taken_for_the_owner(sp, monkeypatch):
    # The owner has a print but sat muted in a meeting room: the mic's main voice is a colleague.
    me, colleague, other = vec(1), vec(2), vec(3)
    segs, audio = track(sp, monkeypatch, [colleague, other, colleague, other, colleague, colleague, other],
                        owner_print=me)
    out = sp.label(segs, audio, 0, "Alex Stone", room=True, in_room=True)
    assert "Alex Stone" not in {s["speaker"] for s in segs}
    assert "owner" not in out
    # The same call from the owner's desk: the main voice is still taken for the owner, as before.
    segs, audio = track(sp, monkeypatch, [colleague, other, colleague, other, colleague, colleague, other],
                        owner_print=me)
    out = sp.label(segs, audio, 0, "Alex Stone", room=True)
    assert "Alex Stone" in {s["speaker"] for s in segs} and "owner" in out


def test_in_a_meeting_room_the_owner_is_still_named_by_their_print(sp, monkeypatch):
    me, colleague = vec(1), vec(2)
    segs, audio = track(sp, monkeypatch, [me, colleague, me, colleague, me, colleague, me], owner_print=me)
    out = sp.label(segs, audio, 0, "Alex Stone", room=True, in_room=True)
    assert {s["speaker"] for s in segs} == {"Alex Stone", "Speaker in the room"}
    assert out["owner"]["printed"]


def test_in_a_meeting_room_without_a_print_the_call_teaches_nothing(sp, monkeypatch):
    a, b = vec(1), vec(2)
    segs, audio = track(sp, monkeypatch, [a, b, a, b, a, a])
    out = sp.label(segs, audio, 0, "Alex Stone", room=True, in_room=True)
    assert "owner" not in out           # learn_owner() never sees a room call's main voice
    assert "Alex Stone" not in {s["speaker"] for s in segs}   # nor is it taken for the owner


def test_one_voice_on_the_mic_is_no_meeting_room(sp, monkeypatch):
    # The far end's speaker sending the owner's voice back late looks like a room to the
    # transcript; with one voice on the mic, the owner is still the owner.
    a = vec(1)
    segs, audio = track(sp, monkeypatch, [a, a, a, a])
    sp.label(segs, audio, 0, "Alex Stone", room=True, in_room=True)
    assert {s["speaker"] for s in segs} == {"Alex Stone"}


def test_a_meeting_room_with_one_voice_on_the_mic_teaches_nothing(sp, monkeypatch):
    # One colleague talking in the room while the owner stays quiet: it may get the owner's name
    # (nothing tells them apart without a print), but the call never becomes the owner's print.
    a = vec(1)
    segs, audio = track(sp, monkeypatch, [a, a, a, a])
    out = sp.label(segs, audio, 0, "Alex Stone", room=True, in_room=True)
    assert "owner" not in out and out["voices"] == 1


def test_in_a_room_one_voice_the_owners_print_doesnt_match_is_not_the_owner(sp, monkeypatch):
    me, colleague = vec(1), vec(2)
    segs, audio = track(sp, monkeypatch, [colleague] * 5, owner_print=me)
    out = sp.label(segs, audio, 0, "Alex Stone", room=True, in_room=True)
    assert "Alex Stone" not in {s["speaker"] for s in segs} and not out["only_owner"]


def test_in_a_room_a_colleague_near_the_owners_print_is_neither_named_nor_learned(sp, monkeypatch):
    # One colleague talking in the room, whose voice is only somewhat like the owner's print:
    # not the owner, and never added to the owner's prints.
    me = vec(1)
    segs, audio = track(sp, monkeypatch, [toward(me, vec(9), 0.45)] * 10, owner_print=me)
    before = json.dumps(sp._voices(), sort_keys=True)
    out = sp.label(segs, audio, 0, "Alex Stone", room=True, in_room=True)
    assert "Alex Stone" not in {s["speaker"] for s in segs} and not out["only_owner"]
    assert json.dumps(sp._voices(), sort_keys=True) == before


def test_short_lines_alone_dont_say_the_mic_heard_only_the_owner(sp, monkeypatch):
    segs = [{"start": i * 2.0, "end": i * 2.0 + 1.0} for i in range(6)]   # all under LONG
    monkeypatch.setattr(sp, "embed", lambda a: None)
    out = sp.label(segs, np.zeros(sp.SR * 14, dtype=np.float32), 0, "Alex Stone", room=True, in_room=True)
    assert not out["only_owner"]
