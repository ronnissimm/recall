#!/usr/bin/env python3
"""Read local person context for Call Recorder without changing any source.

Input: {"name": str, "email": str} on stdin. Output: one PersonContext JSON object.
Only a unique email match in the relationship files can bind a Wiki profile or
WhatsApp identity. Email is queried by exact address in MsgVault's local index.
WhatsApp requires an identity with matching conversation_jid, participant_jid and
phone_e164, plus verification {"status": "verified", "source_id": "..."} in that
record. The marker is an owner assertion; this helper does not audit its origin.
"""

import argparse
from contextlib import closing
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import json
from pathlib import Path
import sqlite3
import sys
from urllib.parse import urlsplit

if __package__:
    from . import notes_context
else:
    import notes_context


APPLE_EPOCH = datetime(2001, 1, 1, tzinfo=timezone.utc)


def stamp(value):
    return value.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def parse_time(value):
    if isinstance(value, datetime):
        return value.replace(tzinfo=value.tzinfo or timezone.utc).astimezone(timezone.utc)
    if isinstance(value, (int, float)):
        return datetime.fromtimestamp(value, timezone.utc)
    if isinstance(value, str) and value.strip():
        try:
            parsed = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
            return parsed.replace(tzinfo=parsed.tzinfo or timezone.utc).astimezone(timezone.utc)
        except ValueError:
            return None
    return None


def coverage(channel, status, detail, checked_at=None):
    return {"channel": channel, "checkedAt": stamp(checked_at) if checked_at else None,
            "status": status, "detail": detail}


def read_header(path):
    # The first fenced JSON block is the relationship record's identity header.
    # Stop at the first closing fence so private narrative never enters a parser.
    lines = []
    inside = False
    with path.open(encoding="utf-8") as source:
        for line in source:
            if not inside:
                if line.strip() == "```json":
                    inside = True
                continue
            if line.strip() == "```":
                return json.loads("".join(lines))
            lines.append(line)
    return None


def matching_record(root, email):
    if not root:
        return None, "Relationship files are not configured."
    directory = Path(root).expanduser()
    if not directory.is_dir():
        return None, "Relationship files are unavailable."
    matches = []
    try:
        for path in directory.rglob("*.md"):
            if path.is_symlink() or not path.is_file():
                continue
            header = read_header(path)
            if not isinstance(header, dict):
                continue
            emails = header.get("email_addresses")
            if isinstance(emails, list) and email in {
                item.strip().casefold() for item in emails if isinstance(item, str)
            }:
                matches.append(header)
                if len(matches) > 1:
                    return None, "Multiple relationship records claim this email."
    except (OSError, UnicodeError, ValueError, json.JSONDecodeError):
        return None, "Relationship files could not be read reliably."
    if not matches:
        return None, "No relationship record has this exact email."
    return matches[0], None


def safe_wiki_base(value):
    parsed = urlsplit(value)
    if parsed.query or parsed.fragment or parsed.username or parsed.password:
        return None
    if parsed.scheme == "https" and parsed.hostname:
        return value.rstrip("/")
    if parsed.scheme == "http" and parsed.hostname in {"localhost", "127.0.0.1", "::1"}:
        return value.rstrip("/")
    return None


def wiki_profile(header, base):
    if not header or not base:
        return None
    person_id = header.get("person_id")
    if not isinstance(person_id, str) or not person_id.strip():
        return None
    key = "intel-" + sha256(f"person:{person_id}".encode()).hexdigest()[:24]
    return f"{base}/e/{key}"


def open_readonly(path, immutable=False):
    file = Path(path).expanduser()
    if not file.is_file():
        raise FileNotFoundError
    suffix = "?mode=ro&immutable=1" if immutable else "?mode=ro"
    connection = sqlite3.connect(f"{file.resolve().as_uri()}{suffix}", uri=True)
    try:
        connection.execute("PRAGMA query_only=ON")
        connection.execute("PRAGMA temp_store=MEMORY")
        connection.row_factory = sqlite3.Row
        return connection
    except Exception:
        connection.close()
        raise


def email_context(path, email, now, limit, fresh_hours):
    if not path:
        return coverage("email", "unavailable", "MsgVault index is not configured."), []
    try:
        with closing(open_readonly(path)) as db:
            sync_rows = db.execute("SELECT last_sync_at FROM sources WHERE source_type = 'gmail'").fetchall()
            if not sync_rows:
                return coverage("email", "unavailable", "MsgVault has no Gmail source."), []
            rows = db.execute("""
                SELECT m.id, m.sent_at, m.internal_date, m.snippet, m.subject,
                       LOWER(sender.email_address) AS sender_email,
                       LOWER(s.identifier) AS account_email
                FROM messages AS m
                JOIN sources AS s ON s.id = m.source_id AND s.source_type = 'gmail'
                LEFT JOIN participants AS sender ON sender.id = m.sender_id
                WHERE m.message_type = 'email' AND m.deleted_at IS NULL
                  AND m.is_sent = 1
                  AND NOT EXISTS (
                    SELECT 1 FROM message_labels AS ml
                    JOIN labels AS l ON l.id = ml.label_id
                    WHERE ml.message_id = m.id AND UPPER(l.name) IN ('DRAFT', 'DRAFTS', 'TRASH')
                  )
                  AND (
                    EXISTS (SELECT 1 FROM participants AS p
                            WHERE p.id = m.sender_id AND LOWER(p.email_address) = ?)
                    OR EXISTS (SELECT 1 FROM message_recipients AS mr
                               JOIN participants AS p ON p.id = mr.participant_id
                               WHERE mr.message_id = m.id AND LOWER(p.email_address) = ?)
                  )
                ORDER BY COALESCE(m.sent_at, m.internal_date) DESC LIMIT ?
            """, (email, email, limit)).fetchall()
            sync_times = [parse_time(row["last_sync_at"]) for row in sync_rows]
    except (OSError, sqlite3.Error, ValueError):
        return coverage("email", "unavailable", "MsgVault index could not be read."), []

    oldest_sync = min((at for at in sync_times if at), default=None)
    fresh = all(at is not None and timedelta(0) <= now - at <= timedelta(hours=fresh_hours)
                for at in sync_times)
    detail = (f"Oldest local MsgVault Gmail sync {stamp(oldest_sync)}; live mailbox coverage is unverified."
              if oldest_sync else "MsgVault has no recorded Gmail sync time; live mailbox coverage is unverified.")
    conversations = []
    for row in rows:
        at = parse_time(row["sent_at"]) or parse_time(row["internal_date"])
        if at is None:
            continue
        snippet = (row["snippet"] or row["subject"] or "Email without preview").strip()
        if not snippet:
            snippet = "Email without preview"
        sender, account = row["sender_email"], row["account_email"]
        direction = "unknown"
        if sender == email and sender != account:
            direction = "incoming"
        elif sender == account and sender != email:
            direction = "outgoing"
        conversations.append({"channel": "email", "at": stamp(at),
                              "direction": direction,
                              "snippet": snippet, "sourceID": f"msgvault:{row['id']}"})
    status = "stale" if not fresh else ("current" if conversations else "no_hit")
    return coverage("email", status, detail, now), conversations


def verified_whatsapp_jid(header):
    identities = header.get("whatsapp_identities") if header else None
    if not isinstance(identities, list):
        return None
    direct_jids = set()
    verified_jids = set()
    for item in identities:
        if not isinstance(item, dict):
            continue
        jid = item.get("conversation_jid")
        verification = item.get("verification")
        if not isinstance(jid, str) or not jid.endswith("@s.whatsapp.net"):
            continue
        direct_jids.add(jid)
        if (item.get("participant_jid") != jid
                or str(item.get("phone_e164") or "").lstrip("+") != jid.split("@", 1)[0]
                or not isinstance(verification, dict)
                or verification.get("status") != "verified"
                or not isinstance(verification.get("source_id"), str)
                or not verification["source_id"].strip()):
            continue
        verified_jids.add(jid)
    return next(iter(verified_jids)) if len(direct_jids) == len(verified_jids) == 1 else None


def whatsapp_context(path, header, now, limit, identity_reason=None):
    jid = verified_whatsapp_jid(header)
    if not jid:
        detail = identity_reason or "No unique source-confirmed direct WhatsApp identity is bound to this email."
        return coverage("whatsapp", "unavailable", detail), []
    if not path:
        return coverage("whatsapp", "unavailable", "WhatsApp local archive is not configured."), []
    try:
        with closing(open_readonly(path, immutable=True)) as db:
            sessions = db.execute("""
                SELECT Z_PK FROM ZWACHATSESSION
                WHERE ZCONTACTJID = ? AND (ZSESSIONTYPE IS NULL OR ZSESSIONTYPE = 0)
            """, (jid,)).fetchall()
            if len(sessions) != 1:
                return coverage("whatsapp", "unavailable", "No unique direct chat matches the verified identity."), []
            rows = db.execute("""
                SELECT Z_PK, ZMESSAGEDATE, ZISFROMME, ZTEXT FROM ZWAMESSAGE
                WHERE ZCHATSESSION = ? AND ZMESSAGEDATE IS NOT NULL
                ORDER BY ZMESSAGEDATE DESC LIMIT ?
            """, (sessions[0]["Z_PK"], limit)).fetchall()
    except (OSError, sqlite3.Error, ValueError):
        return coverage("whatsapp", "unavailable", "WhatsApp local archive could not be read."), []
    conversations = []
    for row in rows:
        try:
            at = APPLE_EPOCH + timedelta(seconds=float(row["ZMESSAGEDATE"]))
        except (TypeError, ValueError, OverflowError):
            continue
        snippet = (row["ZTEXT"] or "Message without text preview").strip()
        if not snippet:
            snippet = "Message without text preview"
        direction = {0: "incoming", 1: "outgoing"}.get(row["ZISFROMME"], "unknown")
        conversations.append({"channel": "whatsapp", "at": stamp(at), "direction": direction,
                              "snippet": snippet, "sourceID": f"whatsapp:{row['Z_PK']}"})
    return coverage("whatsapp", "stale", "Immutable local WhatsApp snapshot read; pending messages and upstream sync are unverified.", now), conversations


def build(identity, args, now=None):
    if not isinstance(identity, dict):
        raise ValueError("Identity must be an object")
    name, email = identity.get("name"), identity.get("email")
    if not isinstance(name, str) or not isinstance(email, str) or not email.strip():
        raise ValueError("Name and a nonempty email are required")
    email = email.strip().casefold()
    now = now or datetime.now(timezone.utc)
    header, identity_reason = matching_record(args.wiki_people_dir, email)
    wiki_base = safe_wiki_base(args.wiki_base_url) if args.wiki_base_url else None
    email_coverage, email_items = email_context(args.msgvault_db, email, now, args.limit, args.fresh_hours)
    whatsapp_coverage, whatsapp_items = whatsapp_context(args.whatsapp_db, header, now, args.limit, identity_reason)
    notes_status, notes_detail, notes = notes_context.lookup(args.notes_mcp, name)
    notes_coverage = coverage("notes", notes_status, notes_detail,
                              now if notes_status in ("current", "stale", "no_hit") else None)
    return {"person": {"name": name, "email": email}, "profileURL": wiki_profile(header, wiki_base),
            "role": None, "organisation": None, "summary": None,
            "coverage": [email_coverage, whatsapp_coverage, notes_coverage], "notes": notes,
            "conversations": sorted(email_items + whatsapp_items, key=lambda item: item["at"], reverse=True)}


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wiki-people-dir")
    parser.add_argument("--wiki-base-url")
    parser.add_argument("--msgvault-db")
    parser.add_argument("--whatsapp-db")
    parser.add_argument("--notes-mcp")
    parser.add_argument("--limit", type=int, default=20)
    parser.add_argument("--fresh-hours", type=float, default=24)
    args = parser.parse_args(argv)
    if args.limit < 1 or args.fresh_hours <= 0:
        parser.error("limit and fresh-hours must be positive")
    return args


def main(argv=None):
    try:
        result = build(json.load(sys.stdin), arguments(argv))
    except (ValueError, TypeError, json.JSONDecodeError):
        return 1
    json.dump(result, sys.stdout, ensure_ascii=False, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
