#!/usr/bin/env python3
"""The shortcut that adds real checklists to Apple Notes (an apple-notes destination's "checklists").

  notes_shortcut.py install   build it, have macOS sign it and open it: the owner clicks Add Shortcut
  notes_shortcut.py status    say whether it can be used on this Mac (exit 0 when it can)

AppleScript can't make a checklist, and setting a note's body through it turns the checklists in the
note into plain bullets. Notes' own "Append to Note" action, with "Interpret as Markdown", can: "- [ ]"
becomes an item to tick, and what the note already holds (ticks too) stays. Only a shortcut reaches
that action, and only the owner can add a shortcut, so there is one, fixed, and each call's text is
its input (JSON: title, marker, text).

The shortcut adds the text to the end of the one note with exactly that title and that marker line;
with none, or several, it changes nothing and says so. It reads, changes and sends nothing else. It is
built here, so the repo holds no signed file; signing sends it (nothing of the owner's is in it) to
Apple. How its actions are written down was learned from eliotshea/notes-mcp and
sweetrb/apple-notes-mcp (both MIT).
"""
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import uuid

NAME = "Call Recorder checklists"
CLI = "/usr/bin/shortcuts"
ADDED, REFUSED = "CALLREC_ADDED", "CALLREC_REFUSED"
ACTIONS = "/System/Applications/Notes.app/Contents/Resources/Metadata.appintents/extract.actionsdata"
HOW = "install it with: notes_shortcut.py install (docs/DETAILS.md, Real checklists)"


# ---------------------------------------------------------------- the shortcut

def _uid(label):
    return str(uuid.uuid5(uuid.NAMESPACE_URL, "callrecorder/checklists/v1/" + label)).upper()


def _token(v):
    return {"Value": v, "WFSerializationType": "WFTextTokenAttachment"}


def _out(label):
    return _token({"Type": "ActionOutput", "OutputUUID": _uid(label), "OutputName": label})


def _text(token):
    return {"WFSerializationType": "WFTextTokenString",
            "Value": {"string": "\ufffc", "attachmentsByRange": {"{0, 1}": token["Value"]}}}


def _act(action, label, **params):
    return {"WFWorkflowActionIdentifier": "is.workflow.actions." + action,
            "WFWorkflowActionParameters": {"UUID": _uid(label), **params}}


IS, CONTAINS = 4, 99


def _when(label, source, value, test=IS):
    return _act("conditional", label, GroupingIdentifier=_uid(label + "-group"), WFControlFlowMode=0,
                WFInput={"Type": "Variable", "Variable": source}, WFCondition=test, WFConditionalActionString=value)


def _end(label):
    return _act("conditional", label + "-end", GroupingIdentifier=_uid(label + "-group"), WFControlFlowMode=2)


def _property(label, source, name):
    part = {"Type": "WFPropertyVariableAggrandizement", "PropertyName": name}
    return _act("gettext", label, WFTextActionText=_text(_token({**source["Value"], "Aggrandizements": [part]})))


def _answer(label, words):   # ends the shortcut
    return [_act("gettext", label, WFTextActionText=words), _act("output", label + "-out", WFOutput=_text(_out(label)))]


def workflow():
    a = [_act("comment", "about", WFCommentActionText=(
            "Adds a call's notes and action items, as Markdown, to the end of one note that Call Recorder made, so the "
            "items are real checklists. The note must have the exact title and Call Recorder's own line; with none, or "
            "several, nothing is changed. It reads, changes and sends nothing else.")),
         _act("detect.dictionary", "request", WFInput=_token({"Type": "ExtensionInput"}))]
    for k in ("title", "marker", "text"):
        a += [_act("getvalueforkey", k + "-value", WFInput=_out("request"), WFDictionaryKey=k, WFGetDictionaryValueType="Value"),
              _act("gettext", k, WFTextActionText=_text(_out(k + "-value")))]   # a comparison needs text
    # Notes' search goes by words: what it finds is compared again, letter by letter, below.
    find = [{"Property": p, "Operator": CONTAINS, "Removable": True, "Values": {"String": _text(_out(k))}}
            for p, k in (("Name", "title"), ("Body", "marker"))]
    a += [_act("filter.notes", "target", WFContentItemLimitEnabled=False, WFContentItemFilter={
              "WFSerializationType": "WFContentPredicateTableTemplate",
              "Value": {"WFActionParameterFilterPrefix": 1, "WFContentPredicateBoundedDate": False,
                        "WFActionParameterFilterTemplates": find}}),
          _act("count", "count", Input=_out("target"), WFCountType="Items"),
          _act("gettext", "count-text", WFTextActionText=_text(_out("count"))),
          _when("one", _out("count-text"), "1"),
          _property("name", _out("target"), "Name"),
          _when("same-name", _out("name"), _text(_out("title"))),
          _property("body", _out("target"), "Body"),
          _when("has-marker", _out("body"), _text(_out("marker")), CONTAINS),
          _act("appendnote", "added", WFInput=_text(_out("text")), WFNote=_out("target"), interpretAsMarkdown=True,
               AppIntentDescriptor={"AppIntentIdentifier": "AppendToNoteLinkAction", "BundleIdentifier": "com.apple.Notes",
                                    "TeamIdentifier": "0000000000", "Name": "Notes"}),
          *_answer("done", ADDED), _end("has-marker"), _end("same-name"), _end("one"), *_answer("refused", REFUSED)]
    return {"WFWorkflowName": NAME, "WFWorkflowActions": a, "WFWorkflowClientVersion": "2600",
            "WFWorkflowMinimumClientVersion": 900, "WFWorkflowMinimumClientVersionString": "900", "WFWorkflowTypes": [],
            "WFWorkflowHasShortcutInputVariables": True, "WFWorkflowHasOutputAction": True, "WFWorkflowImportQuestions": [],
            "WFWorkflowInputContentItemClasses": ["WFStringContentItem", "WFDictionaryContentItem", "WFGenericFileContentItem"],
            "WFWorkflowOutputContentItemClasses": ["WFStringContentItem"],
            "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4251333119, "WFWorkflowIconGlyphNumber": 59507}}


# ---------------------------------------------------------------- using it

def supported(path=None):
    """Whether this Mac's Notes can add Markdown ("Interpret as Markdown" in Append to Note). Without
    it Notes would add "- [ ]" as plain words."""
    try:
        with open(path or ACTIONS, encoding="utf-8") as f:
            params = json.load(f)["actions"]["AppendToNoteLinkAction"]["parameters"]
        return any(p.get("name") == "interpretAsMarkdown" for p in params)
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return False


def problem():
    """Why the shortcut can't be used here, in plain words (None when it can)."""
    if not supported():
        return "this Mac's Notes can't add checklists (it needs a newer macOS): set this destination's \"checklists\" to false"
    try:
        r = subprocess.run([CLI, "list"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError) as e:
        return f"could not ask Shortcuts ({type(e).__name__})"
    if r.returncode != 0:
        return "Shortcuts didn't answer"
    n = r.stdout.split("\n").count(NAME)
    if n > 1:
        return f"there are {n} shortcuts named \"{NAME}\": delete all but one in Shortcuts"
    return None if n else f"the shortcut \"{NAME}\" isn't on this Mac: {HOW}"


def add(title, marker, text, timeout=60):
    """Adds `text` (Markdown) to the end of the note. True when it did, False when it found no such
    note, or several (nothing changed). Raises when it didn't answer: it may have added it."""
    with tempfile.TemporaryDirectory(prefix="callrec-shortcut-") as tmp:
        given, answer = os.path.join(tmp, "in.json"), os.path.join(tmp, "out.txt")
        with open(given, "w", encoding="utf-8") as f:
            json.dump({"title": title, "marker": marker, "text": text}, f)   # ASCII: half a character can't stop it
        try:
            r = subprocess.run([CLI, "run", NAME, "-i", given, "-o", answer, "--output-type", "public.plain-text"],
                               capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise RuntimeError(f"the shortcut \"{NAME}\" didn't finish: run it once in Shortcuts and choose Always Allow") from None
        except OSError as e:
            raise RuntimeError(f"could not run Shortcuts: {e.strerror or type(e).__name__}") from None
        try:
            with open(answer, encoding="utf-8", errors="replace") as f:
                said = f.read(200).strip()
        except OSError:
            said = ""
    if r.returncode == 0 and said in (ADDED, REFUSED):
        return said == ADDED
    # Never its own words: they could quote the note.
    raise RuntimeError(f"the shortcut \"{NAME}\" failed (exit {r.returncode}): {HOW}")


def install():
    if not supported():
        print("This Mac's Notes can't add checklists: it needs a newer macOS.", file=sys.stderr)
        return 1
    # Kept (not a temporary folder): the Shortcuts window reads it after this has ended.
    d = os.path.expanduser("~/Library/Application Support/CallRecorder/shortcut")
    os.makedirs(d, mode=0o700, exist_ok=True)
    raw, signed = os.path.join(d, "unsigned.shortcut"), os.path.join(d, NAME + ".shortcut")
    with open(raw, "wb") as f:
        plistlib.dump(workflow(), f)
    r = subprocess.run([CLI, "sign", "--mode", "anyone", "--input", raw, "--output", signed], capture_output=True, text=True)
    os.remove(raw)
    if r.returncode != 0:
        print("macOS could not sign the shortcut (it needs the internet): " + " ".join(r.stderr.split())[:200], file=sys.stderr)
        return 1
    if subprocess.run(["/usr/bin/open", signed]).returncode != 0:
        print(f"Open this file yourself: {signed}", file=sys.stderr)
        return 1
    print(f"In the Shortcuts window that opens, click Add Shortcut (\"{NAME}\").\n"
          "The first time a call is added, macOS may ask to use Notes: choose Always Allow.")
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["install"]:
        sys.exit(install())
    if sys.argv[1:] == ["status"]:
        p = problem()
        print(p or "ready")
        sys.exit(1 if p else 0)
    sys.exit(__doc__)
