"""Synthetic source fixtures for the local person context provider."""

from contextlib import closing
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest import mock

from pipeline import person_context as context


NOW = datetime(2026, 12, 12, 12, tzinfo=timezone.utc)
IDENTITY = {"name": "Alex Example", "email": "alex@example.test"}
JID = "447000000000@s.whatsapp.net"


class PersonContextTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.people = self.root / "people"
        self.people.mkdir()
        self.msgvault = self.root / "msgvault.db"
        self.whatsapp = self.root / "chat.db"
        self.args = context.arguments([
            "--wiki-people-dir", str(self.people), "--msgvault-db", str(self.msgvault),
            "--whatsapp-db", str(self.whatsapp), "--wiki-base-url", "http://127.0.0.1:8771",
        ])

    def wiki(self, filename="alex.md", email="alex@example.test", jid=JID, verified=True):
        header = {"person_id": "person_alex", "canonical_name": "Alex Example",
                  "email_addresses": [email]}
        if jid:
            identity = {"conversation_jid": jid, "participant_jid": jid,
                        "phone_e164": "+" + jid.split("@", 1)[0]}
            if verified:
                identity["verification"] = {"status": "verified", "source_id": "contacts:alex"}
            header["whatsapp_identities"] = [identity]
        (self.people / filename).write_text(
            "# Alex Example\n\n```json\n" + json.dumps(header) + "\n```\nPrivate narrative.\n",
            encoding="utf-8",
        )

    def email_archive(self, sync=NOW, with_message=True):
        with closing(sqlite3.connect(self.msgvault)) as db:
            db.executescript("""
                CREATE TABLE sources (id INTEGER PRIMARY KEY, source_type TEXT, identifier TEXT, last_sync_at TEXT);
                CREATE TABLE participants (id INTEGER PRIMARY KEY, email_address TEXT);
                CREATE TABLE messages (id INTEGER PRIMARY KEY, source_id INTEGER, message_type TEXT,
                  deleted_at TEXT, is_sent INTEGER, sent_at TEXT, internal_date TEXT,
                  sender_id INTEGER, is_from_me INTEGER, snippet TEXT, subject TEXT);
                CREATE TABLE message_recipients (message_id INTEGER, participant_id INTEGER);
                CREATE TABLE message_labels (message_id INTEGER, label_id INTEGER);
                CREATE TABLE labels (id INTEGER PRIMARY KEY, name TEXT);
            """)
            db.execute("INSERT INTO sources VALUES (1, 'gmail', 'owner@example.test', ?)", (context.stamp(sync),))
            db.executemany("INSERT INTO participants VALUES (?, ?)",
                           [(1, "alex@example.test"), (2, "other@example.test"),
                            (3, "owner@example.test")])
            if with_message:
                db.execute("INSERT INTO messages VALUES (1, 1, 'email', NULL, 1, ?, NULL, 1, 0, 'About the meeting', NULL)",
                           (context.stamp(NOW - timedelta(hours=2)),))
                db.execute("INSERT INTO messages VALUES (2, 1, 'email', NULL, 1, ?, NULL, 2, 0, 'Other person', NULL)",
                           (context.stamp(NOW - timedelta(hours=3)),))
                db.execute("INSERT INTO messages VALUES (3, 1, 'email', NULL, 1, ?, NULL, 3, 0, 'Reply to Alex', NULL)",
                           (context.stamp(NOW - timedelta(hours=1)),))
                db.execute("INSERT INTO message_recipients VALUES (3, 1)")
                db.execute("INSERT INTO messages VALUES (4, 1, 'email', NULL, 1, ?, NULL, 1, 1, 'Draft text', NULL)",
                           (context.stamp(NOW),))
                db.execute("INSERT INTO labels VALUES (1, 'DRAFT')")
                db.execute("INSERT INTO message_labels VALUES (4, 1)")
            db.commit()

    def whatsapp_archive(self):
        with closing(sqlite3.connect(self.whatsapp)) as db:
            db.executescript("""
                CREATE TABLE ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, ZCONTACTJID TEXT, ZSESSIONTYPE INTEGER);
                CREATE TABLE ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER,
                  ZMESSAGEDATE REAL, ZISFROMME INTEGER, ZTEXT TEXT);
            """)
            db.execute("INSERT INTO ZWACHATSESSION VALUES (1, ?, 0)", (JID,))
            db.execute("INSERT INTO ZWACHATSESSION VALUES (2, 'group@g.us', 1)")
            seconds = (NOW - context.APPLE_EPOCH).total_seconds()
            db.execute("INSERT INTO ZWAMESSAGE VALUES (1, 1, ?, 0, 'Can we meet?')", (seconds,))
            db.execute("INSERT INTO ZWAMESSAGE VALUES (2, 2, ?, 0, 'Group private text')", (seconds,))
            db.commit()

    def statuses(self, result):
        return {item["channel"]: item["status"] for item in result["coverage"]}

    def notes_service(self, payload):
        response = self.root / "notes-response.json"
        response.write_text(json.dumps(payload))
        script = self.root / "notes-mcp"
        script.write_text("#!/usr/bin/env python3\nimport json,sys\n"
                          "request=json.loads(sys.stdin.readline())\n"
                          "assert request['params']['name']=='notes_search_index'\n"
                          "assert request['params']['arguments']['require_fresh'] is True\n"
                          f"payload=json.load(open({str(response)!r}))\n"
                          "print(json.dumps({'jsonrpc':'2.0','id':1,'result':{'structuredContent':payload}}))\n")
        os.chmod(script, 0o700)
        self.args.notes_mcp = str(script)

    def test_verified_two_channel_result(self):
        self.wiki()
        self.email_archive()
        self.whatsapp_archive()
        result = context.build(IDENTITY, self.args, NOW)
        key = sha256(b"person:person_alex").hexdigest()[:24]
        self.assertEqual(result["profileURL"], f"http://127.0.0.1:8771/e/intel-{key}")
        self.assertEqual(self.statuses(result), {"email": "current", "whatsapp": "stale", "notes": "unavailable"})
        self.assertEqual([item["sourceID"] for item in result["conversations"]],
                         ["whatsapp:1", "msgvault:3", "msgvault:1"])
        self.assertEqual([item["direction"] for item in result["conversations"]],
                         ["incoming", "outgoing", "incoming"])
        self.assertNotIn("Group private text", json.dumps(result))
        self.assertNotIn("Draft text", json.dumps(result))
        self.assertNotIn("Other person", json.dumps(result))

    def test_wrong_identity_and_ambiguous_record_fail_closed(self):
        self.wiki(email="other@example.test")
        self.email_archive()
        self.whatsapp_archive()
        result = context.build(IDENTITY, self.args, NOW)
        self.assertIsNone(result["profileURL"])
        self.assertEqual(self.statuses(result)["whatsapp"], "unavailable")
        self.wiki(email="alex@example.test")
        self.wiki(filename="duplicate.md", email="alex@example.test")
        result = context.build(IDENTITY, self.args, NOW)
        self.assertIsNone(result["profileURL"])
        self.assertEqual(self.statuses(result)["whatsapp"], "unavailable")

    def test_stale_and_no_hit_are_distinct(self):
        self.email_archive(sync=NOW - timedelta(days=4), with_message=False)
        result = context.build(IDENTITY, self.args, NOW)
        self.assertEqual(self.statuses(result)["email"], "stale")
        with closing(sqlite3.connect(self.msgvault)) as db:
            db.execute("UPDATE sources SET last_sync_at = ?", (context.stamp(NOW),))
            db.commit()
        result = context.build(IDENTITY, self.args, NOW)
        self.assertEqual(self.statuses(result)["email"], "no_hit")

    def test_notes_index_staleness_withholds_candidates(self):
        self.notes_service({"index": {"is_stale": True, "freshness_at": "2026-12-05T14:27:04Z"},
                            "freshness_error": {"code": "stale_index"},
                            "results": [{"source_id": "1", "title": "Alex Example", "match": {"snippet": "Private text"}}]})
        result = context.build(IDENTITY, self.args, NOW)
        self.assertEqual(self.statuses(result)["notes"], "stale")
        self.assertEqual(result["notes"], [])
        self.assertNotIn("Private text", json.dumps(result))

    def test_fresh_notes_are_candidate_matches(self):
        self.notes_service({"index": {"is_stale": False, "partial_sync": False},
                            "results": [{"source_id": "1", "title": "Alex Example",
                                         "match": {"snippet": "Discussed the pilot"}}]})
        result = context.build(IDENTITY, self.args, NOW)
        self.assertEqual(self.statuses(result)["notes"], "current")
        self.assertEqual(result["notes"], [{"title": "Alex Example", "snippet": "Discussed the pilot",
                                            "sourceID": "apple-notes-index:1"}])

    def test_third_party_email_direction_stays_unknown(self):
        self.email_archive()
        with closing(sqlite3.connect(self.msgvault)) as db:
            db.execute("INSERT INTO messages VALUES (5, 1, 'email', NULL, 1, ?, NULL, 2, 0, 'Copied to Alex', NULL)",
                       (context.stamp(NOW),))
            db.execute("INSERT INTO message_recipients VALUES (5, 1)")
            db.commit()
        result = context.build(IDENTITY, self.args, NOW)
        item = next(item for item in result["conversations"] if item["sourceID"] == "msgvault:5")
        self.assertEqual(item["direction"], "unknown")

    def test_unsafe_wiki_url_and_group_identity_are_rejected(self):
        self.wiki(jid="group@g.us")
        self.email_archive()
        self.whatsapp_archive()
        self.args.wiki_base_url = "http://external.example.test"
        result = context.build(IDENTITY, self.args, NOW)
        self.assertIsNone(result["profileURL"])
        self.assertEqual(self.statuses(result)["whatsapp"], "unavailable")

    def test_provisional_whatsapp_identity_does_not_expose_chat(self):
        self.wiki(verified=False)
        self.email_archive()
        self.whatsapp_archive()
        result = context.build(IDENTITY, self.args, NOW)
        self.assertEqual(self.statuses(result)["whatsapp"], "unavailable")
        self.assertNotIn("Can we meet?", json.dumps(result))

    def test_missing_sources_and_invalid_identity(self):
        result = context.build(IDENTITY, self.args, NOW)
        self.assertEqual(self.statuses(result), {"email": "unavailable", "whatsapp": "unavailable", "notes": "unavailable"})
        with self.assertRaises(ValueError):
            context.build({"name": "Alex", "email": ""}, self.args, NOW)

    def test_source_environment_does_not_select_unconfigured_data(self):
        with mock.patch.dict(os.environ, {"CALLREC_MSGVAULT_DB": str(self.msgvault),
                                      "CALLREC_WHATSAPP_DB": str(self.whatsapp),
                                      "CALLREC_NOTES_MCP": "/tmp/notes-mcp",
                                      "CALLREC_WIKI_PEOPLE_DIR": str(self.people),
                                      "CALLREC_WIKI_BASE_URL": "https://example.test"}):
            args = context.arguments([])
        self.assertIsNone(args.msgvault_db)
        self.assertIsNone(args.whatsapp_db)
        self.assertIsNone(args.notes_mcp)
        self.assertIsNone(args.wiki_people_dir)
        self.assertIsNone(args.wiki_base_url)


if __name__ == "__main__":
    unittest.main()
