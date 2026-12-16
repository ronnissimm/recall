"""Read candidate Apple Notes matches from the owner's local indexed MCP service."""

import json
import os
import subprocess


def lookup(command, name, limit=5):
    if not command:
        return "unavailable", "Apple Notes index is not configured.", []
    if not os.path.isabs(command) or not os.access(command, os.X_OK):
        return "unavailable", "Apple Notes index command is unavailable.", []
    if len(name.strip().split()) < 2 or "@" in name:
        return "unavailable", "A full name is needed for a candidate Notes search.", []

    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
               "params": {"name": "notes_search_index", "arguments": {
                   "query": name.strip(), "max_results": limit, "require_fresh": True}}}
    try:
        run = subprocess.run([command], input=json.dumps(request) + "\n", text=True,
                             capture_output=True, timeout=4, check=False)
        if run.returncode or len(run.stdout) > 1_048_576:
            raise ValueError("Apple Notes index command failed")
        envelope = json.loads(run.stdout.splitlines()[0])
        if not isinstance(envelope, dict) or envelope.get("id") != 1 or not isinstance(envelope.get("result"), dict):
            raise ValueError("Invalid Apple Notes index response")
        if envelope["result"].get("isError"):
            raise ValueError("Apple Notes index tool failed")
        payload = envelope["result"].get("structuredContent")
        if not isinstance(payload, dict):
            raise ValueError("Invalid Apple Notes index payload")
    except (OSError, ValueError, IndexError, subprocess.TimeoutExpired):
        return "error", "Apple Notes index could not be read.", []

    index = payload.get("index") or {}
    error = payload.get("freshness_error") or payload.get("error") or {}
    if not isinstance(index, dict) or not isinstance(error, dict):
        return "error", "Apple Notes index returned invalid status.", []
    if error.get("code") == "stale_index" or index.get("is_stale") or index.get("partial_sync"):
        refreshed = index.get("freshness_at") or "unknown"
        return "stale", f"Index is stale or partial; last recorded refresh {refreshed}. Matches are withheld.", []
    if error:
        return "error", "Apple Notes index returned an error.", []
    rows = payload.get("results")
    if not isinstance(rows, list):
        return "error", "Apple Notes index returned invalid results.", []
    notes = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        source_id, title = row.get("source_id"), row.get("title")
        if not isinstance(source_id, str) or not source_id or not isinstance(title, str) or not title.strip():
            continue
        match = row.get("match") if isinstance(row.get("match"), dict) else {}
        snippet = match.get("snippet") if isinstance(match.get("snippet"), str) else ""
        notes.append({"title": title.strip()[:200], "snippet": snippet.strip()[:500],
                      "sourceID": f"apple-notes-index:{source_id}"})
    detail = "Name matches in the local Notes index are candidates; confirm the person in the note."
    return ("current" if notes else "no_hit"), detail, notes
