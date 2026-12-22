"""pipeline/gcal.py: the events come from the connector tool's own answer, never from Claude's words."""
import json

import gcal

EVENT = {
    "summary": "Ideation", "status": "confirmed",
    "start": {"dateTime": "2026-12-09T13:15:00+01:00"}, "end": {"dateTime": "2026-12-09T14:00:00+01:00"},
    "conferenceUrl": "https://meet.google.com/abc-defg-hij", "location": "https://meet.google.com/abc-defg-hij",
    "organizer": {"email": "owner@example.com", "self": True},
    "attendees": [{"email": "Owner@example.com", "organizer": True, "responseStatus": "accepted", "self": True},
                  {"displayName": "Guest One", "email": "guest@example.org", "responseStatus": "accepted"},
                  {"displayName": "Room 4", "email": "room@resource.example.com", "resource": True},
                  {"displayName": "Guest Two", "email": "two@example.org", "responseStatus": "needsAction"}],
}


def stream(*events, tool=gcal.TOOL, text_reply=None, is_error=False):
    lines = [{"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": tool, "input": {}}]}},
             {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "is_error": is_error,
                                                       "content": [{"type": "text", "text": json.dumps({"events": list(events)})}]}]}}]
    if text_reply is not None:
        lines.append({"type": "assistant", "message": {"content": [{"type": "text", "text": text_reply}]}})
    return "\n".join(json.dumps(x) for x in lines)


def test_reads_the_tool_answer():
    [e] = gcal.events_from(stream(EVENT))
    assert e["title"] == "Ideation"
    assert e["start"] == 1796818500 and e["end"] - e["start"] == 45 * 60
    assert e["texts"][0] == "https://meet.google.com/abc-defg-hij"
    assert e["organizer"] is True and e["response"] == "accepted"
    assert [a["email"] for a in e["attendees"]] == ["owner@example.com", "guest@example.org", "two@example.org"]
    assert [a["me"] for a in e["attendees"]] == [True, False, False]


def test_never_takes_what_claude_wrote():
    fake = json.dumps({"events": [EVENT]})
    # Claude's own text, or another tool's answer, is not the calendar.
    assert gcal.events_from(stream(text_reply=fake)) == []
    assert gcal.events_from(stream(EVENT, tool="mcp__other__list_events")) is None
    assert gcal.events_from(stream(EVENT, is_error=True)) is None
    assert gcal.events_from("not json\n" + json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": fake}]}})) is None


def test_skips_cancelled_all_day_and_broken():
    cancelled = {**EVENT, "status": "cancelled"}
    all_day = {**EVENT, "start": {"date": "2026-12-09"}, "end": {"date": "2026-12-10"}}
    backwards = {**EVENT, "end": {"dateTime": "2026-12-09T12:00:00+01:00"}}
    assert gcal.events_from(stream(cancelled, all_day, backwards, "x", None)) == []


def test_owner_answer_only_from_their_own_line():
    guest_view = {**EVENT, "organizer": {"email": "someone@example.org"},
                  "attendees": [{"email": "owner@example.com", "self": True, "responseStatus": "needsAction"},
                                {"email": "someone@example.org", "organizer": True, "responseStatus": "accepted"}]}
    [e] = gcal.events_from(stream(guest_view))
    assert e["organizer"] is False and e["response"] == "needsAction"
    no_list = {k: v for k, v in EVENT.items() if k != "attendees"}
    [e] = gcal.events_from(stream(no_list))
    assert e["response"] == "" and e["attendees"] == []


def test_clips_text_and_dedupes():
    long = {**EVENT, "summary": "x" * 500, "description": "y" * 9000}
    got = gcal.events_from(stream(long, long))
    assert len(got) == 1 and len(got[0]["title"]) == 200 and all(len(t) <= 4000 for t in got[0]["texts"])


def two_calls(first_input, second_input, first, second):
    lines = []
    for i, (inp, evs) in enumerate(((first_input, first), (second_input, second))):
        lines.append({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": f"t{i}", "name": gcal.TOOL, "input": inp}]}})
        lines.append({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": f"t{i}",
                                                               "content": json.dumps({"events": evs})}]}})
    return "\n".join(json.dumps(x) for x in lines)


def test_only_the_first_call_on_the_primary_calendar():
    other = {**EVENT, "summary": "Board sync"}
    # An invite's text got Claude to read someone else's calendar, where every event looks like the owner's.
    got = gcal.events_from(two_calls({"startTime": "x"}, {"calendarId": "evil@example.org"}, [EVENT], [other]))
    assert [e["title"] for e in got] == ["Ideation"]
    assert gcal.events_from(two_calls({"calendarId": "evil@example.org"}, {"fullText": "x"}, [other], [other])) is None
    assert gcal.events_from(two_calls({"calendarId": "primary"}, {}, [EVENT], [other]))[0]["title"] == "Ideation"
    assert not gcal.plain_call({"pageToken": "abc"})


def test_only_events_in_the_window():
    start = 1796818500
    later = {**EVENT, "start": {"dateTime": "2027-03-01T10:00:00+01:00"}, "end": {"dateTime": "2027-03-01T11:00:00+01:00"}}
    got = gcal.events_from(stream(EVENT, later), start - 3600, start + 12 * 3600)
    assert [e["title"] for e in got] == ["Ideation"]


def test_owner_answer_found_in_a_long_list():
    people = [{"email": f"p{i}@example.org", "responseStatus": "accepted"} for i in range(30)]
    people.insert(26, {"email": "owner@example.com", "self": True, "responseStatus": "declined"})
    [e] = gcal.events_from(stream({**EVENT, "organizer": {"email": "p0@example.org"}, "attendees": people}))
    assert e["response"] == "declined"
    assert len(e["attendees"]) == 20 and any(a["me"] for a in e["attendees"])


def test_null_text_part_is_not_a_crash():
    line = [{"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": gcal.TOOL, "input": {}}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": [{"type": "text", "text": None}]}]}}]
    assert gcal.events_from("\n".join(json.dumps(x) for x in line)) is None


def test_prompt_names_the_macs_time_zone():
    from datetime import datetime
    p = gcal.prompt_for(datetime(2026, 12, 9, 13, 0), "Europe/Budapest")
    assert '"2026-12-09T12:00:00"' in p and '"2026-12-10T01:00:00"' in p and 'timeZone "Europe/Budapest"' in p
    assert "timeZone" not in gcal.prompt_for(datetime(2026, 12, 9, 13, 0), "")


def test_signed_out_only_from_stderr_or_the_result():
    noisy = json.dumps({"type": "system", "session_id": "a401b", "tools": ["/login"]})
    assert not gcal.signed_out("", noisy)
    assert gcal.signed_out("Error: not logged in", "")
    assert gcal.signed_out("", json.dumps({"type": "result", "result": "API Error: 401 unauthorized"}))
    assert not gcal.signed_out("", json.dumps({"type": "result", "result": "Event: fix the 'Not logged in' bug"}))


def test_account_is_the_owners_own_line():
    [e] = gcal.events_from(stream(EVENT))
    assert gcal.account([e]) == "owner@example.com"
    alone = dict(EVENT, attendees=[{"email": "guest@example.org", "responseStatus": "accepted"}], organizer={"email": "boss@example.org"})
    assert gcal.account(gcal.events_from(stream(alone))) == ""
    assert gcal.account([]) == ""


def test_account_from_the_organizer_or_creator_when_it_is_the_owner():
    # An event of the owner's own with no guest list: Google still marks the organizer or creator "self".
    solo = dict(EVENT, attendees=[], organizer={"email": " Owner@Example.com", "self": True})
    assert gcal.account(gcal.events_from(stream(solo))) == "owner@example.com"
    made = dict(EVENT, attendees=[{"email": "guest@example.org"}], organizer={"email": "team@group.calendar.example.com"},
                creator={"email": "me@example.com", "self": True})
    assert gcal.account(gcal.events_from(stream(made))) == "me@example.com"
    # Someone else's, or of another shape: not the owner's address.
    for org in ({"email": "boss@example.org", "self": False}, {"email": "boss@example.org"}, {"self": True}, "owner@example.com", None):
        other = dict(EVENT, attendees=[], organizer=org, creator=org)
        assert gcal.account(gcal.events_from(stream(other))) == ""
    # The owner's own line in the guest list comes first; a later event can still give it.
    both = dict(EVENT, organizer={"email": "alias@example.com", "self": True})
    assert gcal.account(gcal.events_from(stream(both))) == "owner@example.com"
    later = dict(solo, start={"dateTime": "2026-12-09T15:00:00+01:00"}, end={"dateTime": "2026-12-09T15:30:00+01:00"})
    first = dict(EVENT, attendees=[], organizer={"email": "boss@example.org"})
    assert gcal.account(gcal.events_from(stream(first, later))) == "owner@example.com"
    # Only what the app reads is in an event.
    assert set(gcal.events_from(stream(solo))[0]) == {"title", "start", "end", "texts", "organizer", "response", "attendees", "owner", "from"}
    assert gcal.events_from(stream(first))[0]["from"] == "boss@example.org"   # who sent it (a teammate's invite)


def test_control_and_reordering_characters_are_stripped():
    odd = {**EVENT, "summary": "Sync\x00 with‮ evil⁦⁩\x1b[31m\nnow\x7f",
           "description": "https://zoom.us/j/123\nPasscode\t9‪‫‬‭⁧⁨",
           "attendees": [{"displayName": "Gu‮est\r\nOne\x00", "email": "Guest\n@example.org"}]}
    [e] = gcal.events_from(stream(odd))
    assert e["title"] == "Sync with evil[31m now"
    assert e["texts"][-1] == "https://zoom.us/j/123 Passcode 9"
    assert e["attendees"] == [{"name": "Guest One", "email": "guest @example.org", "me": False}]
    for text in [e["title"], *e["texts"], e["attendees"][0]["name"], e["attendees"][0]["email"]]:
        assert not any(ord(ch) < 32 or 0x7f <= ord(ch) <= 0x9f or 0x202a <= ord(ch) <= 0x202e or 0x2066 <= ord(ch) <= 0x2069
                       for ch in text)
    assert gcal.clip(None, 5) == "" and gcal.clip(7, 5) == "" and gcal.clip("  a\nb  ", 9) == "a b"


def test_attendees_and_entry_points_of_another_shape():
    for bad in ("everyone", {"email": "x@example.org"}, 7, True):
        [e] = gcal.events_from(stream({**EVENT, "attendees": bad, "conferenceData": {"entryPoints": bad}}))
        assert e["attendees"] == [] and e["response"] == ""
        assert e["texts"][0] == "https://meet.google.com/abc-defg-hij"
    video = {**EVENT, "conferenceData": {"entryPoints": [{"entryPointType": "video", "uri": "https://zoom.us/j/55"}, "x"]}}
    assert gcal.events_from(stream(video))[0]["texts"][0] == "https://zoom.us/j/55"


def answer(text, is_error=False):
    lines = [{"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": gcal.TOOL, "input": {}}]}},
             {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "is_error": is_error, "content": text}]}}]
    return "\n".join(json.dumps(x) for x in lines)


def test_an_answer_cut_for_its_length_is_told_apart():
    refused = answer('MCP tool "list_events" response (61234 tokens) exceeds maximum allowed tokens (25000).', is_error=True)
    assert gcal.events_from(refused) is None and gcal.cut_short(refused)
    half = answer(json.dumps({"events": [{**EVENT, "description": "y" * 5000}]})[:3000])
    assert gcal.events_from(half) is None and gcal.cut_short(half)
    # Not cut: a whole answer, a short error, no answer at all, another tool's answer.
    assert not gcal.cut_short(stream(EVENT))
    assert not gcal.cut_short(answer("permission denied", is_error=True))
    assert not gcal.cut_short("")
    assert not gcal.cut_short(stream(EVENT, tool="mcp__other__list_events"))


def test_session_gets_room_for_a_long_answer(monkeypatch, tmp_path):
    seen = {}

    class Done:
        stdout, stderr = "", ""

    def run(args, **kw):
        seen.update(env=kw["env"], args=args)
        Done.stdout = seen["out"]
        return Done

    from datetime import datetime
    monkeypatch.setattr(gcal.subprocess, "run", run)
    seen["out"] = answer("x" * 100 + " exceeds maximum allowed tokens", is_error=True)
    events, why = gcal.ask(str(tmp_path / "claude"), datetime(2026, 12, 9, 13, 0))
    assert events is None and "cut short" in why
    assert int(seen["env"]["MAX_MCP_OUTPUT_TOKENS"]) >= 100000
    assert "--allowedTools" in seen["args"] and "--tools" not in seen["args"]
    seen["out"] = ""
    assert "is it connected" in gcal.ask(str(tmp_path / "claude"), datetime(2026, 12, 9, 13, 0))[1]


def test_event_lines_whose_message_is_text_are_skipped():
    lines = [{"type": "system", "message": "Retrying in 2 s"}, "text", {"type": "user", "message": "odd"},
             {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "1", "name": gcal.TOOL, "input": {}}]}},
             {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "1", "content": "ok"}]}}]
    assert list(gcal.answers("\n".join(json.dumps(x) for x in lines))) == [(False, "ok")]
