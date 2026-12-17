#!/usr/bin/env python3
"""What a call cost in AI tokens: every run made for it (the analysis and filing sessions, a change
of type, the brief, Explain and Summarize, the Gmail follow-up draft) adds one line to usage.jsonl
in the call's folder, and the app (CallUsage.swift) and the review page add them up.

  usage.py add <call dir> <step> <output file> [claude-path]
      process.sh: one line from a run's --output-format json (or stream-json) output, when it says
      how many tokens the run used
  usage.py summary <call dir>
      prints the totals as JSON (see summary)

One line: {"at": unix time, "step": "analysis" | "filing" | "refile" | "brief" | "explain" |
"summarize" | "follow-up" | "redo", "ai": "claude" | "openai", "input", "output", "cache_read",
"cache_write": tokens, "cost": US dollars, or null when the CLI didn't say (Codex never does)}.
Claude Code's cost is its own estimate at API prices, also for a Pro or Max sign-in.

Calls filed before this file existed still show their analysis and filing sessions: those are read
from analysis_output.json and claude_output.json (the last try only) when usage.jsonl has neither.
A call recorded in parts (the owner rejoined) adds up its parts' lines too.
"""
import json
import math
import os
import sys
import time

FILE = "usage.jsonl"
KEYS = ("input", "output", "cache_read", "cache_write")
STEPS = ("analysis", "filing", "refile", "brief", "explain", "summarize", "follow-up", "redo")
MAX_READ = 1 << 20   # a call's usage.jsonl is a few lines; anything this big is not ours


CAP = 10 ** 12   # tokens in one count, dollars * 1e6 for one cost: anything past it is not a real run


def _int(v):
    if isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v) or v <= 0:
        return 0
    return int(min(v, CAP))


def _cost(c):
    if isinstance(c, bool) or not isinstance(c, (int, float)) or not math.isfinite(c) or c < 0 or c > 1e6:
        return None
    return float(c)


def from_result(j, claude=""):
    """One usage line (without "at" and "step") from a CLI's final JSON result: Claude Code's
    (modelUsage, every model the run used; else usage) or codex-claude's (usage, no cost). None
    when it says nothing about tokens."""
    if not isinstance(j, dict):
        return None
    e = dict.fromkeys(KEYS, 0)
    mu = j.get("modelUsage")
    if isinstance(mu, dict) and mu:
        for m in mu.values():
            if isinstance(m, dict):
                e["input"] += _int(m.get("inputTokens"))
                e["output"] += _int(m.get("outputTokens"))
                e["cache_read"] += _int(m.get("cacheReadInputTokens"))
                e["cache_write"] += _int(m.get("cacheCreationInputTokens"))
    if not any(e.values()):
        u = j.get("usage")
        if isinstance(u, dict):
            e["input"] = _int(u.get("input_tokens"))
            e["output"] = _int(u.get("output_tokens"))
            e["cache_read"] = _int(u.get("cache_read_input_tokens"))
            e["cache_write"] = _int(u.get("cache_creation_input_tokens"))
    if not any(e.values()):
        return None
    e["cost"] = _cost(j.get("total_cost_usd"))
    # codex-claude (ai.is_codex), or a Codex run's own result line
    e["ai"] = "openai" if os.path.basename(claude or "") == "codex-claude" or j.get("provider") == "openai" else "claude"
    return e


def from_output(text, claude=""):
    """from_result for a run's whole stdout: one JSON object (--output-format json) or JSON lines
    (stream-json: the last "result" line)."""
    text = (text or "").strip()
    try:
        j = json.loads(text)
        if isinstance(j, dict):
            return from_result(j, claude) if j.get("type") == "result" else None
    except ValueError:
        pass
    for line in reversed(text.splitlines()):
        try:
            j = json.loads(line)
        except ValueError:
            continue
        if isinstance(j, dict) and j.get("type") == "result":
            return from_result(j, claude)
    return None


def result_text(text):
    """(the answer, failed) from a run's --output-format json stdout (one {"type": "result"} object):
    its "result", and is_error. Anything else is taken as the answer itself (plain text)."""
    text = (text or "").strip()
    j = None
    try:
        j = json.loads(text)
    except ValueError:
        # A line of warnings before it: the last line that is a run's result.
        for line in reversed(text.splitlines()):
            try:
                x = json.loads(line)
            except ValueError:
                continue
            if isinstance(x, dict) and x.get("type") == "result":
                j = x
                break
    if not isinstance(j, dict) or j.get("type") != "result":
        return text, False   # plain text, or an answer that is JSON itself
    r = j.get("result")
    if isinstance(r, str) and r.strip():
        return r.strip(), j.get("is_error") is True
    # No answer: say how the run ended (error_max_turns...), never the raw JSON.
    return "", j.get("is_error") is True or j.get("subtype") not in (None, "success")


def run_error(text):
    """A failed run's ending in words, for a "didn't answer: ..." message ("" when there is none)."""
    try:
        j = json.loads((text or "").strip())
    except ValueError:
        return ""
    return str(j.get("subtype") or "")[:60] if isinstance(j, dict) and j.get("type") == "result" else ""


def record(call_dir, step, entry):
    """Adds one line to the call's usage.jsonl. Never raises: a count that can't be kept must not
    stop a brief or a filing."""
    if not entry or not call_dir or step not in STEPS:
        return False
    try:
        line = {"at": int(time.time()), "step": step, **{k: _int(entry.get(k)) for k in KEYS},
                "cost": _cost(entry.get("cost")), "ai": "openai" if entry.get("ai") == "openai" else "claude"}
        fd = os.open(os.path.join(call_dir, FILE), os.O_WRONLY | os.O_APPEND | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(json.dumps(line) + "\n")
        return True
    except (OSError, AttributeError):
        return False


def record_output(call_dir, step, text, claude=""):
    """record() from a run's stdout (from_output). Never raises."""
    try:
        return record(call_dir, step, from_output(text, claude))
    except Exception:
        return False


def _lines(path):
    try:
        if os.path.islink(path) or os.path.getsize(path) > MAX_READ:
            return []
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except OSError:
        return []
    out = []
    for line in text.splitlines():
        try:
            j = json.loads(line)
        except ValueError:
            continue
        if isinstance(j, dict) and j.get("step") in STEPS:
            out.append(j)
    return out


def _old(call_dir):
    """A call filed before usage.jsonl: its sessions' last outputs."""
    out = []
    for name, step in (("analysis_output.json", "analysis"), ("claude_output.json", "filing")):
        p = os.path.join(call_dir, name)
        try:
            if os.path.islink(p) or os.path.getsize(p) > MAX_READ:
                continue
            with open(p, encoding="utf-8", errors="replace") as f:
                e = from_output(f.read())
        except OSError:
            continue
        if e:
            e["step"] = step
            out.append(e)
    return out


def entries(call_dir):
    """Every usage line of the call, its parts' included."""
    lines = _lines(os.path.join(call_dir, FILE))
    steps = {e.get("step") for e in lines}
    lines += [e for e in _old(call_dir) if e["step"] not in steps]
    try:
        with open(os.path.join(call_dir, "meta.json"), encoding="utf-8") as f:
            parts = json.load(f).get("parts")
    except (OSError, ValueError, AttributeError):
        parts = None
    root = os.path.dirname(os.path.abspath(call_dir))
    seen = {os.path.basename(os.path.abspath(call_dir))}
    for p in parts if isinstance(parts, list) else []:
        if isinstance(p, str) and p and "/" not in p and p not in (".", "..") and p not in seen:
            seen.add(p)
            lines += _lines(os.path.join(root, p, FILE))
    return lines


def summary(call_dir):
    """{"tokens": all of them, "input", "output", "cache_read", "cache_write", "cost": dollars for the
    runs that gave one (null when none did), "cost_unknown": some run gave none, "runs",
    "steps": [{"step", "tokens", "cost", "runs"}] in the order they first ran}."""
    tot = dict.fromkeys(KEYS, 0)
    cost, unknown, steps = None, False, {}
    lines = entries(call_dir)
    for e in lines:
        t = {k: _int(e.get(k)) for k in KEYS}
        for k in KEYS:
            tot[k] += t[k]
        s = steps.setdefault(e["step"], {"step": e["step"], "tokens": 0, "cost": None, "runs": 0})
        s["tokens"] += sum(t.values())
        s["runs"] += 1
        c = _cost(e.get("cost"))
        if c is not None:
            cost = (cost or 0) + c
            s["cost"] = (s["cost"] or 0) + c
        else:
            unknown = True
    return {"tokens": sum(tot.values()), **tot, "cost": cost, "cost_unknown": unknown, "runs": len(lines),
            "steps": list(steps.values())}


def short(n):
    """1234 -> "1.2k", 1234567 -> "1.2M"."""
    if n >= 1_000_000:
        return f"{n / 1_000_000:.1f}M"
    if n >= 1000:
        return f"{n / 1000:.1f}k" if n < 10_000 else f"{n // 1000}k"
    return str(n)


NAMES = {"analysis": "Notes and analysis", "filing": "Filing", "refile": "Type changes", "brief": "Brief",
         "explain": "Explain that", "summarize": "Summarize", "follow-up": "Gmail follow-up draft",
         "redo": "Redo with another AI"}


def label(s):
    """"1.2M tokens" (CallUsage.label), or "" when no run said. No dollars: the runs use the owner's
    own sign-in, and an API price would read as a bill."""
    if not s or not s.get("tokens"):
        return ""
    return f"{short(s['tokens'])} tokens"


def help_text(s):
    """What each step used (CallUsage.help)."""
    if not s or not s.get("tokens"):
        return ""
    rows = [f"{NAMES.get(x['step'], x['step'])}: {short(x['tokens'])}" for x in s.get("steps", [])]
    rows.append(f"In {short(s['input'] + s['cache_read'] + s['cache_write'])} ({short(s['cache_read'])} read from cache), "
                f"out {short(s['output'])}")
    rows.append("Counted against your own AI account, not billed separately")
    return "\n".join(rows)


def main():
    a = sys.argv[1:]
    if len(a) in (4, 5) and a[0] == "add":
        try:
            if os.path.getsize(a[3]) > 64 * MAX_READ:
                return 1
            with open(a[3], encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            return 1
        return 0 if record_output(a[1], a[2], text, a[4] if len(a) == 5 else "") else 1
    if len(a) == 2 and a[0] == "summary":
        print(json.dumps(summary(a[1])))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    sys.exit(main())
