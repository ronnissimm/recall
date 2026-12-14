#!/usr/bin/env python3
"""The call types and where each one goes, for the Settings page's "Call types" card.

  calltypes.py show                          JSON: each type, its description, coaching, its rule and
                                             the place it really goes to, and the places to pick from
  calltypes.py summary                       JSON: {"line": where calls go in one plain sentence,
                                             "nowhere": true when no call leaves this Mac and the
                                             settings didn't ask for that, "notion": whether any
                                             type goes to Notion, "held", "unused": destinations
                                             no call type is sent to}
  calltypes.py set-place <type> <place|default>   where that type goes ("default": no rule of its own);
                                             also `personal` (personalCalls; never "ask"; "local"
                                             or "default": on this Mac only, the built-in rule)
  calltypes.py set-default <place>           where calls of every other type go (sharingDefault)
  calltypes.py automatic                     every type (and the default) set to ask goes private; also prints
                                             "note: …" saying which types changed and where they go now
                                             instead: filed by itself, still asked when unsure
  calltypes.py set-coaching <type> on|off    full coaching feedback for that type (feedbackCallTypes)
  calltypes.py describe <type> <text>        what that kind of call is
  calltypes.py add <name> <description>      a new type (it goes where sharingDefault says)
  calltypes.py remove <type>                 remove it, and its rule, coaching and follow-up entries

Where a type really goes is build_prompt.routing()'s answer, the same one the filing session and
the guard get, so the page never shows a place the pipeline wouldn't use. Every change is written
only if the settings file is still what was read and the result adds no problem (cfg.check).
"""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_prompt as bp  # noqa: E402
import cfg  # noqa: E402

NAME = re.compile(r"^[a-z][a-z0-9_]{1,29}$")   # the same rule as suggest_types.py
RESERVED = ("empty", "personal")
PERSONAL = "family, friends, dating, doctors, anything non-work"
LABELS = {"shared": "Team database", "private": "Private database", "ask": "Ask after the call", "local": "Only this Mac"}
BY_LINK = "A Notion database (by link)"


def label(name):
    return name.replace("_", " ")


def normalise(name):
    """A typed name as a type name: "Board meeting" → "board_meeting"."""
    s = re.sub(r"[\s-]+", "_", str(name).strip().lower())
    return re.sub(r"_+", "_", s).strip("_")


def coached(c, types):
    """The types that get the coaching feedback, as build_prompt reads feedbackCallTypes."""
    fb = bp.str_list(c, "feedbackCallTypes")
    return [t for t in types if t in fb] if fb is not None else [t for t in ("sales",) if t in types]


def _dest_label(name, dests):
    kind = dests[name].get("type") if isinstance(dests.get(name), dict) else ""
    return f"{name} ({kind})" if isinstance(kind, str) and kind else name


def options(r):
    """The places to pick from, only what is set up: [{"value", "label"}]."""
    out = []
    if r["shared_url"] or r["shared_ds"]:
        out.append(("shared", LABELS["shared"]))
    if r["private_url"] or r["private_ds"]:
        out.append(("private", LABELS["private"]))
    out += [("ask", LABELS["ask"]), ("local", LABELS["local"])]
    out += [(n, f"{n} (Notion database)") for n in sorted(r["named"])]
    out += [(n, _dest_label(n, r["destinations"])) for n in sorted(r["destinations"])]
    return [{"value": v, "label": l} for v, l in out]


def _known(p, r):
    """A place as the settings know it (routing()'s rule: another letter case counts), or ""."""
    if not isinstance(p, str):
        return ""
    names = (*bp.PLACES, *r["named"], *r["destinations"])
    if p in names:
        return p
    hit = [x for x in names if x.lower() == p.strip().lower()]
    return hit[0] if len(hit) == 1 else ""


def _written_label(p, r):
    """One place as it is written in the settings, in words."""
    k = _known(p, r)
    if k in LABELS:
        return LABELS[k]
    if k:
        return k
    if bp.link(p):
        return BY_LINK
    return str(p)[:40]


def _effective(place, dests, r):
    """Where calls really go: routing()'s Notion place and destinations, and that in words."""
    if place in LABELS:
        words = LABELS[place]
    elif place in r["named"]:
        words = place
    else:
        words = BY_LINK
    if dests:
        words = " + ".join(dests if place == "local" else [words, *dests])
    return {"place": place, "destinations": list(dests), "label": words}


def _row(rule, place, dests, r, default_label=None):
    """What the page shows for one rule: `choice` is the picker's value ("default": no rule)."""
    eff = _effective(place, dests, r)
    # `asks`: the owner really is asked after each such call (routing(): "ask" with a team database).
    out = {"rule": rule, "effective": eff, "several": False, "note": "", "asks": place == "ask"}
    if rule is None:
        return {**out, "choice": "default", "choiceLabel": default_label}
    if isinstance(rule, list):
        return {**out, "choice": "", "several": True,
                "choiceLabel": "Several: " + " + ".join(_written_label(x, r) for x in rule),
                "note": "Goes to several places; change that in the setup conversation."}
    k = _known(rule, r)
    out["choice"] = k or (rule if isinstance(rule, str) else "")
    out["choiceLabel"] = _written_label(rule, r)
    if not k and not bp.link(rule):
        out["note"] = f"“{out['choiceLabel']}” is not a place that is set up: these calls go to {eff['label']} until you pick one."
    elif k in ("shared", "private", "ask") and place != k:
        need = "private database" if k == "private" else "team database"
        out["choiceLabel"] += " (not set up)" if k != "ask" else ""
        out["note"] = f"No {need} is set up yet: these calls go to {eff['label']} for now."
    return out


def show(c=None):
    c = c if c is not None else cfg.load()
    r = bp.routing(c, None, hold=False)
    types = r["types"]
    rules, default = bp.sharing_rules(c)
    other = _row(default, r["place_default"], r["dest_default"], r)
    default_label = f"Default ({other['effective']['label']})"
    fb = coached(c, types)
    rows = []
    for t, desc in types.items():
        row = _row(rules.get(t), r["place"][t], r["dest"][t], r, default_label)
        rows.append({"name": t, "description": desc, "coaching": t in fb, **row})
    # Personal calls: on this Mac only unless the owner picks a place (never the default, never ask).
    own = c.get("personalCalls")
    prow = _row("local" if own is None else own, r["place"]["personal"], r["dest"]["personal"], r)
    return {"types": rows, "other": {"name": "", "description": "", "coaching": False, **other},
            "personal": {"name": "personal", "description": PERSONAL, "coaching": False, **prow, "asks": False},
            "options": options(r), "personalOptions": [o for o in options(r) if o["value"] != "ask"],
            "defaultLabel": default_label}


# --- where calls go, in a sentence ---

def _dest_words(name, dests):
    kind = dests[name].get("type") if isinstance(dests.get(name), dict) else ""
    word = {"folder": "folder", "webhook": "webhook", "apple-notes": "Apple Notes folder"}.get(kind, "place")
    return f"your {word} '{name}'"


def _names(types):
    names = [label(t) for t in types]
    return (", ".join(names[:-1]) + " and " + names[-1] if len(names) > 1 else names[0]) + " calls"


def _goes(place, dests, r, lead, alone):
    """One group's place in words: the lead group has no type names ("Filed to your team database"),
    the others follow their names ("investor calls to your private database")."""
    also = " and ".join(_dest_words(n, r["destinations"]) for n in dests)
    if place == "local":
        if also:
            return ("Sent to " if lead else "to ") + also
        return ("Kept on this Mac only" if alone else "Kept on this Mac") if lead else "stay on this Mac"
    if place == "ask":
        words = "You're asked after each call where it goes" if lead else "ask first"
        return words + (f" (and a copy goes to {also})" if also else "")
    db = {"shared": "your team database", "private": "your private database"}.get(place) \
        or (f"your '{place}' database" if place in r["named"] else "a Notion database")
    return ("Filed to " if lead else "to ") + db + (f" and {also}" if also else "")


def summary(c=None):
    """Where calls go, for the app's one line: built from build_prompt.routing(), so it is what
    the pipeline does and not what the settings seem to say.
    `nowhere`: no call type leaves this Mac (no Notion place, no destination in use) and that isn't
    what the settings ask for (sharingDefault written as "local", or every type's own rule "local")."""
    c = c if c is not None else cfg.load()
    r = bp.routing(c, None, hold=False)
    types = list(r["types"])
    groups = {}
    for t in types:
        groups.setdefault((r["place"][t], tuple(r["dest"][t])), []).append(t)
    out_of_mac = [k for k in groups if k[0] != "local" or k[1]]
    personal = None if bp.personal_kept(r) else (r["place"]["personal"], tuple(r["dest"]["personal"]))
    used = {n for _, ds in [*groups, *([personal] if personal else [])] for n in ds}
    unused = sorted(n for n in r["destinations"] if n not in used)
    rules, default = bp.sharing_rules(c)
    local = lambda v: isinstance(v, str) and v.strip().lower() == "local"   # noqa: E731
    asked_for = (c.get("sharingDefault") is not None and local(default)) or \
        (isinstance(c.get("sharing"), dict) and all(local(rules.get(t, default)) for t in types))
    nowhere = not out_of_mac and not personal and not asked_for
    if r["held"]:
        line = "Not set up yet: calls wait on this Mac until you choose where they go."
    elif not out_of_mac:
        line = "Kept on this Mac only."
        if unused:
            line = "Kept on this Mac only: no call type is sent to " + " or ".join(_dest_words(n, r["destinations"]) for n in unused) + " yet."
    else:
        # The place most types go to leads, without names; the others follow with theirs.
        order = sorted(groups, key=lambda k: -len(groups[k]))
        lead, rest = order[0], [k for k in groups if k != order[0]]
        parts = [_goes(lead[0], lead[1], r, True, not rest)]
        parts += [f"{_names(groups[k])} {_goes(k[0], k[1], r, False, False)}" for k in rest[:4]]
        if len(rest) > 4:
            parts.append("the other types elsewhere")
        line = "; ".join(parts) + "."
    if personal and not r["held"]:
        # Only when the owner sent personal calls somewhere (otherwise never filed), named on their own.
        line = line[:-1] + f"; personal calls {_goes(personal[0], personal[1], r, False, False)}."
    return {"line": line, "nowhere": nowhere, "notion": any(k[0] != "local" for k in [*groups, *([personal] if personal else [])]),
            "held": bool(r["held"]),
            "unused": unused}


# --- changes ---

def _types(data):
    """The file's own callTypes to edit (a "personal" entry stays), from the defaults when it has
    none; None when what is there isn't an object of name → description."""
    own = data.get("callTypes")
    if own is None:
        return dict(bp.DEFAULT_TYPES)
    if not (isinstance(own, dict) and all(isinstance(k, str) and isinstance(v, str) for k, v in own.items())):
        return None
    if not [k for k in own if k != "personal"]:
        return {**bp.DEFAULT_TYPES, **own}   # only "personal" (or nothing): the pipeline runs on the defaults
    return dict(own)


def _need_type(data, t):
    types = _types(data)
    if types is None:
        return None, "callTypes in the settings file isn't an object of name → description; fix it first"
    if t not in types or t == "personal":
        return None, f"there is no call type {t!r}"
    return types, None


def _rules(data, types):
    """The file's own sharing rules to edit, or the built-in ones for the types there are."""
    sh = data.get("sharing")
    if sh is None:
        return {t: p for t, p in bp.DEFAULT_SHARING.items() if t in types}, None
    if not isinstance(sh, dict):
        return None, "sharing in the settings file isn't an object of call type → place; fix it first"
    return dict(sh), None


def _text(s):
    s = " ".join(str(s).split())
    if not s:
        return None, "say in a few words what kind of call this is"
    if len(s) > 200:
        return None, "keep the description under 200 characters"
    if "{{" in s or "}}" in s:
        return None, "the description can't have {{ or }} in it"
    return s, None


def set_personal(place):
    """Where personal calls go (personalCalls, a key of its own): "local" or "default" takes it out,
    so they stay on this Mac (the built-in rule); never "ask"."""
    def change(data):
        if place == "ask":
            return "personal calls can't ask after the call: pick a place, or this Mac only"
        if place in ("local", "default"):
            if "personalCalls" in data:
                del data["personalCalls"]
            return None
        data["personalCalls"] = place
    return change


def set_place(t, place):
    if t == "personal":
        return set_personal(place)

    def change(data):
        types, err = _need_type(data, t)
        if err:
            return err
        rules, err = _rules(data, types)
        if err:
            return err
        if place == "default":
            if t not in rules:
                return None
            del rules[t]
        else:
            rules[t] = place
        data["sharing"] = rules
    return change


def set_default(place):
    def change(data):
        if place == "default" or not place:
            return "choose a place"
        data["sharingDefault"] = place
    return change


def automatic():
    """Every rule that asks (also inside a list, and the default) becomes "private". The owner is
    still asked about a call when the filing session can't tell its type."""
    def change(data):
        def asks(x):
            return isinstance(x, str) and x.strip().casefold() == "ask"
        rules = data.get("sharing")
        if isinstance(rules, dict):
            for t, v in list(rules.items()):
                if asks(v):
                    rules[t] = "private"
                elif isinstance(v, list) and any(asks(x) for x in v):
                    rules[t] = list(dict.fromkeys("private" if asks(x) else x for x in v))
        v = data.get("sharingDefault")
        if asks(v):
            data["sharingDefault"] = "private"
        elif isinstance(v, list) and any(asks(x) for x in v):
            data["sharingDefault"] = list(dict.fromkeys("private" if asks(x) else x for x in v))
    return change


def automatic_note(before, after):
    """What "Make automatic" came to, for the app to show, from routing() before and after: every
    type that asked (also one on Default when the default asked, and "all other" for the default
    itself) with where it goes now: the private database, or this Mac only when there is none."""
    rb, ra = bp.routing(before, None, hold=False), bp.routing(after, None, hold=False)
    groups = {}
    for t in rb["types"]:
        if rb["place"][t] == "ask" and t in ra["place"]:
            groups.setdefault((ra["place"][t], tuple(ra["dest"][t])), []).append(label(t))
    if rb["place_default"] == "ask":
        groups.setdefault((ra["place_default"], tuple(ra["dest_default"])), []).append("all other")
    if not groups:
        return "Done: no call type asks after every call."
    parts = []
    for (place, dests), names in groups.items():
        who = (", ".join(names[:-1]) + " and " + names[-1] if len(names) > 1 else names[0]) + " calls"
        if place == "ask":
            parts.append(f"{who} still ask")
        elif place == "local" and not dests:
            parts.append(f"{who} are now kept on this Mac only, by themselves (no private database is set up)")
        elif place == "local":
            parts.append(f"{who} are now sent {_goes(place, dests, ra, False, False)} by themselves (no private database is set up)")
        else:
            parts.append(f"{who} are now filed {_goes(place, dests, ra, False, False)} by themselves")
    return "Done: " + "; ".join(parts) + "."


def set_coaching(t, on):
    def change(data):
        types, err = _need_type(data, t)
        if err:
            return err
        names = [k for k in types if k != "personal"]
        fb = set(coached(data, names))
        if (t in fb) == on:
            return None
        fb.add(t) if on else fb.discard(t)
        data["feedbackCallTypes"] = [k for k in names if k in fb]
    return change


def describe(t, text):
    def change(data):
        types, err = _need_type(data, t)
        if err:
            return err
        desc, err = _text(text)
        if err:
            return err
        if types[t] != desc:
            types[t] = desc
            data["callTypes"] = types
    return change


def add(name, text):
    def change(data):
        n = normalise(name)
        if n in RESERVED:
            return f"“{n}” is a name the recorder uses itself"
        if not NAME.match(n):
            return "the name needs 2 to 30 letters, digits or underscores, starting with a letter"
        types = _types(data)
        if types is None:
            return "callTypes in the settings file isn't an object of name → description; fix it first"
        if n in types:
            return f"there is already a call type “{label(n)}”"
        desc, err = _text(text)
        if err:
            return err
        types[n] = desc
        data["callTypes"] = types
    return change


def remove(t):
    def change(data):
        types, err = _need_type(data, t)
        if err:
            return err
        if len([k for k in types if k != "personal"]) < 2:
            return "keep at least one call type"
        del types[t]
        data["callTypes"] = types
        # Everything that names the type goes with it, so nothing is left pointing at no type.
        if isinstance(data.get("sharing"), dict):
            data["sharing"].pop(t, None)
        for key in ("feedbackCallTypes", "followUpCallTypes"):
            if isinstance(data.get(key), list):
                data[key] = [x for x in data[key] if x != t]
    return change


def main(a):
    if a == ["show"]:
        print(json.dumps(show(), ensure_ascii=False))
        return 0
    if a == ["summary"]:
        print(json.dumps(summary(), ensure_ascii=False))
        return 0
    if len(a) == 3 and a[0] == "set-place":
        change = set_place(a[1], a[2])
    elif len(a) == 2 and a[0] == "set-default":
        change = set_default(a[1])
    elif a == ["automatic"]:
        change = automatic()
    elif len(a) == 3 and a[0] == "set-coaching" and a[2] in ("on", "off"):
        change = set_coaching(a[1], a[2] == "on")
    elif len(a) == 3 and a[0] == "describe":
        change = describe(a[1], a[2])
    elif len(a) == 3 and a[0] == "add":
        change = add(a[1], a[2])
    elif len(a) == 2 and a[0] == "remove":
        change = remove(a[1])
    else:
        sys.exit(__doc__)
    before = cfg.load() if a == ["automatic"] else None
    msg = cfg.edit(change)
    if before is not None and msg == "saved":
        try:
            print("note: " + automatic_note(before, cfg.load()))   # the app shows this line
        except Exception:
            pass
    print(msg)
    return 0 if msg == "saved" else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
