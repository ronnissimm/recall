"""Suggest a feature (pipeline/feedback.py): where ideas go, the write-up, the GitHub address, and
the check that keeps personal data out of what an idea or a built change publishes."""
import json
import os
import subprocess
import sys
import urllib.parse

import feedback

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def test_slug_reads_github_addresses_only():
    assert feedback.slug("https://github.com/acme/recall.git") == "acme/recall"
    assert feedback.slug("https://github.com/acme/recall") == "acme/recall"
    assert feedback.slug("git@github.com:Acme/Recall.git") == "Acme/Recall"
    assert feedback.slug("ssh://git@github.com/acme/recall.git") == "acme/recall"
    for bad in ("https://gitlab.com/acme/recall", "https://github.com/acme", "https://github.com/a/b/c",
                "https://github.com/../x", "", "file:///tmp/x", "https://github.com/acme/recall?x=1"):
        assert feedback.slug(bad) == "", bad


def _repo(tmp_path, origin, source=None):
    r = tmp_path / "src"
    subprocess.run(["git", "init", "-q", str(r)], check=True)
    subprocess.run(["git", "-C", str(r), "remote", "add", "origin", origin], check=True)
    if source is not None:
        (r / "scripts").mkdir()
        (r / "scripts" / "update-source").write_text(source)
    (r / "x").write_text("x")
    subprocess.run(["git", "-C", str(r), "add", "-A"], check=True)
    subprocess.run(["git", "-C", str(r), "-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-qm", "x"], check=True)
    return r


def test_ideas_go_where_this_mac_updates_from(tmp_path):
    _repo(tmp_path, "git@github.com:acme/old.git")
    assert feedback.repo({}, support=str(tmp_path), source=str(tmp_path / "none")) == "acme/old"


def test_a_move_of_the_project_moves_ideas_too(tmp_path):
    _repo(tmp_path, "https://github.com/acme/old.git", "# moved\nhttps://github.com/acme/recall.git\n")
    assert feedback.repo({}, support=str(tmp_path), source=str(tmp_path / "none")) == "acme/recall"


def test_the_setting_wins_and_a_bad_one_is_ignored(tmp_path):
    _repo(tmp_path, "https://github.com/acme/old.git")
    assert feedback.repo({"feedbackRepo": "me/fork"}, support=str(tmp_path), source="") == "me/fork"
    assert feedback.repo({"feedbackRepo": "not a repo"}, support=str(tmp_path), source="") == "acme/old"
    assert feedback.repo({"feedbackRepo": "../x"}, support=str(tmp_path), source="") == "acme/old"


def test_no_repo_known(tmp_path):
    assert feedback.repo({}, support=str(tmp_path), source=str(tmp_path / "none")) == ""
    assert feedback.places("") == {}
    assert feedback.places("acme/recall")["ideas"] == "https://github.com/acme/recall/discussions/categories/ideas"


def test_findings_catch_what_is_personal():
    c = {"ownerName": "Noa Barak", "teammates": ["Yoav Peled", "yoav@acme-corp.io"]}
    text = ("mail noa.sample@gmail.com or call +972 54 123 4567; see /Users/noab/CallRecordings;"
            " https://www.notion.so/Acme-0123456789abcdef0123456789abcdef; key ghp_" + "a" * 36 +
            "; Yoav said so")
    kinds = {k for k, _ in feedback.findings(text, c, home="/Users/noab")}
    assert kinds == {"an email address", "a phone number", "a folder in someone's home", "a Notion page",
                     "a key or token", "your or a teammate's name", "your Mac account name"}
    # The key itself is never printed whole.
    assert not any(v.startswith("ghp_" + "a" * 20) for _, v in feedback.findings(text, c))


def test_findings_leave_placeholders_and_code_alone():
    text = ("dana@example.com, alex@yourco.com, 123+octo@users.noreply.github.com, /Users/you/x, version 1.2.3.4,"
            " timeout 600000, Co-Authored-By: Claude <noreply@anthropic.com>, Noah's ark")
    assert feedback.findings(text, {"ownerName": "Noa"}, home="/Users/runner") == []
    assert feedback.findings("annotation", {"ownerName": "Noa"}) == []


def test_only_added_lines_are_scanned():
    diff = "--- a/x\n+++ b/x\n-old me@gmail.com\n+new line\n context@gmail.com\n"
    assert feedback.added_lines(diff).split("\n") == ["x", "new line"]


def test_scan_sees_lines_that_look_like_headers_file_names_and_binaries():
    diff = ("diff --git a/notes/noa.sample@gmail.com.md b/notes/noa.sample@gmail.com.md\n"
            "+++ b/notes/noa.sample@gmail.com.md\n++++i; mail bob@sample.io\n"
            "Binary files /dev/null and b/shot.png differ\n")
    found = feedback.findings(feedback.added_lines(diff), {})
    vals = [v for _, v in found]
    assert any(v.startswith("noa.sample@gmail.com") for v in vals) and "bob@sample.io" in vals
    assert any(k.startswith("a binary file") for k, _ in found)


def test_dates_times_and_number_lists_are_no_phone_numbers():
    text = "2026-12-07 10-00-00, 09.12.2026 14:00, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10], 1700000000.000200"
    assert feedback.findings(text, {}) == []
    for p in ("+1 212 555 0100", "054-123-4567", "(212) 555-0100", "+972-54-123-4567"):
        assert feedback.findings(p, {}) == [("a phone number", p)], p


def test_names_that_are_everyday_words_are_left_alone():
    c = {"ownerName": "Will Grant", "teammates": ["Mark May"]}
    text = "The app will show a mark in May; grant access."
    assert feedback.findings(text, c) == []
    assert feedback.scrub(text, c) == text


def test_placeholder_local_parts_at_real_domains_are_caught():
    assert feedback.findings("alex@realcompany.com you@bigcorp.io", {})


def test_scrub_takes_personal_bits_out():
    c = {"ownerName": "Noa Barak"}
    out = feedback.scrub("Noa here: email noa@gmail.com, token sk-ant-" + "x" * 30, c)
    assert "noa@gmail.com" not in out and "sk-ant-" not in out and "Noa" not in out
    assert "[name]" in out and "[removed]" in out
    n = feedback.scrub("see https://www.notion.so/Acme-customer-call-notes-0123456789abcdef0123456789abcdef?v=1")
    assert "0123456789abcdef" not in n


def test_link_fills_in_the_new_issue_page(tmp_path):
    (tmp_path / "version").write_text("0123456789abcdef0123 Some commit\n")
    u = feedback.link("Show  the agenda", "## What I'd like\nAn agenda.", "acme/recall", {}, support=str(tmp_path))
    p = urllib.parse.urlparse(u)
    assert (p.scheme, p.netloc, p.path) == ("https", "github.com", "/acme/recall/issues/new")
    q = urllib.parse.parse_qs(p.query)
    assert q["title"] == ["Show the agenda"] and q["labels"] == ["idea"] and q["template"] == ["idea.md"]
    assert q["body"][0].startswith("## What I'd like\nAn agenda.") and "Call Recorder 0123456789ab" in q["body"][0]
    assert feedback.link("x", "y", "not a repo", {}) == ""
    assert feedback.link("x", "y", "-x/y", {}) == ""


def test_link_stays_short_enough_for_github(tmp_path):
    cut = []
    u = feedback.link("t" * 500, "é" * 20000, "acme/recall", {}, support=str(tmp_path), cut=cut)
    assert len(u) <= feedback.URL_MAX and cut == [True]
    assert "clipboard" in urllib.parse.parse_qs(urllib.parse.urlparse(u).query)["body"][0]
    cut = []
    feedback.link("t", "short", "acme/recall", {}, support=str(tmp_path), cut=cut)
    assert cut == []


def test_footer_never_carries_what_the_version_file_says_besides_a_commit(tmp_path):
    (tmp_path / "version").write_text("unknown (installed from a copy without git history)\n")
    assert "unknown" in feedback.footer({}, str(tmp_path))
    (tmp_path / "version").write_text("/Users/noab/secret\n")
    assert "noab" not in feedback.footer({}, str(tmp_path))


class _Run:
    def __init__(self, out="", rc=0, err=""):
        self.out, self.rc, self.err, self.args = out, rc, err, None

    def __call__(self, args, **kw):
        self.args, self.kw = args, kw
        return subprocess.CompletedProcess(args, self.rc, self.out, self.err)


def test_write_up_runs_with_no_tools_and_takes_personal_bits_out():
    run = _Run('Sure! {"title": "Agenda on the Join card", "body": "## What I\'d like\\nMail noa@gmail.com"}')
    got = feedback.write("put the agenda on the join card, Noa", {"ownerName": "Noa"}, claude="/bin/claude", run=run)
    assert got["title"] == "Agenda on the Join card"
    assert "noa@gmail.com" not in got["body"]
    a = run.args
    assert a[a.index("--tools") + 1] == "" and "--strict-mcp-config" in a
    assert run.kw["env"]["ENABLE_CLAUDEAI_MCP_SERVERS"] == "false"
    # The owner's name never reaches the model either, and none of their project files load.
    assert "Noa" not in a[a.index("-p") + 1]
    assert run.kw["cwd"] != os.path.expanduser("~") and not os.path.exists(run.kw["cwd"])


def test_write_up_failures_say_what_to_do():
    assert "error" in feedback.write("", {}, claude="/bin/claude", run=_Run())
    assert "error" in feedback.write("x", {}, claude="/bin/claude", run=_Run("no json here"))
    assert "error" in feedback.write("x", {}, claude="/bin/claude", run=_Run('{"title": 3, "body": "b"}'))
    assert "error" in feedback.write("x", {}, claude="/bin/claude", run=_Run("", rc=1))
    signed = feedback.write("x", {}, claude="/bin/claude", run=_Run("", rc=1, err="Not logged in · Please run /login"))
    assert "sign" in signed["error"].lower()


def test_build_settings_keep_the_ai_away_from_private_files_and_sending():
    s = feedback.build_settings()
    sb = s["sandbox"]
    assert sb["enabled"] is True and sb["allowUnsandboxedCommands"] is False
    assert s["permissions"]["blockReadsOutsideWorkingDirectories"] is True
    deny = s["permissions"]["deny"]
    for p in ("~/CallRecordings/**", "~/Library/Application Support/CallRecorder/**", "~/Library/Logs/CallRecorder/**"):
        assert f"Read({p})" in deny and f"Edit({p})" in deny
    for d in ("Bash(git push:*)", "Bash(gh:*)", "Bash(curl:*)", "WebFetch"):
        assert d in deny
    # Nothing private may be written to by the sandbox either.
    assert not any("CallRecord" in w for w in sb["filesystem"]["allowWrite"])
    # Whole paths (seen on a Mac: "~" there wasn't expanded, so SwiftPM couldn't write its cache).
    assert all(w.startswith("/") for w in sb["filesystem"]["allowWrite"])
    s2 = open(os.path.join(ROOT, "scripts", "build-feature.sh")).read()
    assert "swift build --disable-sandbox" in s2 and "test-swift.sh --disable-sandbox" in s2


def test_link_command_scrubs_title_and_gives_the_whole_body_when_cut(tmp_path, monkeypatch):
    import io
    monkeypatch.setattr(feedback, "repo", lambda c=None: "acme/recall")
    monkeypatch.setattr(feedback.cfg, "load", lambda: {})
    out = io.StringIO()
    monkeypatch.setattr(sys, "stdout", out)
    monkeypatch.setattr(sys, "stdin", io.StringIO(json.dumps({"title": "mail me@gmail.com", "body": "é" * 9000 + " me@gmail.com"})))
    assert feedback.main(["feedback.py", "link"]) == 0
    j = json.loads(out.getvalue())
    t = urllib.parse.parse_qs(urllib.parse.urlparse(j["url"]).query)["title"][0]
    assert "me@gmail.com" not in t and j["cut"] is True
    assert j["body"].endswith("[removed]") and "me@gmail.com" not in j["body"]


def test_scan_command_exit_codes(tmp_path):
    d = tmp_path / "c.diff"
    d.write_text("+++ b/x\n+print('hi')\n")
    cmd = [sys.executable, os.path.join(ROOT, "pipeline", "feedback.py"), "scan", str(d)]
    assert subprocess.run(cmd, capture_output=True).returncode == 0
    d.write_text("+++ b/x\n+contact me at someone.sample@gmail.com\n")
    r = subprocess.run(cmd, capture_output=True, text=True)
    assert r.returncode == 1 and "someone.sample@gmail.com" in r.stdout


def test_build_script_parses_and_never_pushes_before_yes():
    path = os.path.join(ROOT, "scripts", "build-feature.sh")
    assert subprocess.run(["bash", "-n", path]).returncode == 0
    s = open(path).read()
    yes = s.index('ask_yes "Type yes to send it:"')
    for sends in ("g push -q", "gh repo fork --remote", "gh pr create --repo", "commit -q -m"):
        assert s.index(sends) > yes, sends


def _mac(tmp_path):
    """A Mac with one call that failed, in the shape the app leaves."""
    logs, rec = tmp_path / "Logs", tmp_path / "rec"
    d = rec / "2026-01-07_1030_Zoom"
    logs.mkdir(); d.mkdir(parents=True)
    (d / "meta.json").write_text(json.dumps({"app": "Zoom", "title": "Rollout plan with Acme", "durationSeconds": 900,
        "invitees": [{"name": "Dana Cohen", "email": "dana@acme-corp.io"}]}))
    (d / "notes.json").write_text(json.dumps({"participants": [{"name": "Omer Katz"}, {"name": "Unknown speaker"}]}))
    (d / "transcript.md").write_text("Dana: private words")
    (d / ".failed-1").write_text("")
    (d / "pipeline.log").write_text("AttributeError: 'str' object has no attribute 'get'\nfiling Rollout plan with Acme for Dana\n")
    (logs / "app.log").write_text(
        "2026-01-07T10:30:00.000+02:00 call detected: Zoom 'Salary talk - Yael' [x]\n"
        "2026-01-07T10:46:00.000+02:00 ERROR [2026-01-07_1030_Zoom] filing failed for Dana Cohen <dana@acme-corp.io>, exit 1\n")
    (logs / "app.log.1").write_text("2026-01-01T10:30:00.000+02:00 older part\n")
    return {"logs": str(logs), "recordings": str(rec), "support": str(tmp_path / "none"), "source": str(tmp_path / "none")}


class _Look(_Run):
    """Keeps what the session's folder held while it ran."""
    def __call__(self, args, **kw):
        w = kw["cwd"]
        self.calls = [*getattr(self, "calls", []), args]
        if len(self.calls) == 1:
            self.work, self.files = w, {os.path.relpath(os.path.join(p, f), w): open(os.path.join(p, f), errors="replace").read()
                                        for p, _, fs in os.walk(w) for f in fs}
            self.first = args
        return super().__call__(args, **kw)


def test_bug_write_up_reads_the_logs_without_names_and_gives_the_cause(tmp_path):
    where = _mac(tmp_path)
    run = _Look(json.dumps({"title": "Filing stops for [title 1]", "body":
                "## What the logs show\nThe run for [person 1] of Acme-corp (2026-01-07_1030_Zoom) ended, see https://x.example/y\n"
                "AttributeError: 'str' object has no attribute 'get'\n"
                "ERROR [2026-01-07_1030_Zoom] filing failed for [person 1] <[person 1]>, exit 1\n## Likely cause\n**Likely** `pipeline/brief.py`"}))
    got = feedback.write("the call with Dana wasn't filed", {"showBrief": False, "aboutUs": "We sell rockets"},
                         claude="/bin/claude", run=run, kind="bug", **where)
    seen = "\n".join(v for k, v in run.files.items() if not k.startswith("code/"))
    for private in ("Dana", "Cohen", "acme-corp", "Rollout", "Omer", "Yael", "Salary", "private words", "rockets"):
        assert private not in seen, private
    assert "older part" in run.files["logs/app.log.1"] and '"showBrief": false' in run.files["settings.json"]
    assert ".failed-1" in run.files["calls.txt"] and "'str' object" in seen
    assert "code/pipeline/brief.py" in run.files
    # The same placeholder in the owner's words, the index and the log.
    p = run.first[run.first.index("-p") + 1]
    assert "the call with [person 1] wasn't filed" in p and "with: [person 1]" in run.files["calls.txt"]
    assert "filing failed for [person 1]" in run.files["logs/app.log"]
    # The answer is cleaned: placeholders, folder, link and a copied log line out, the error's own message kept.
    assert got["title"] == "Filing stops for a call" and "note" not in got
    for out in ("[person", "2026-01-07", "https://", "Acme", "exit 1"):
        assert out not in got["body"], out
    assert "a guest of a company" in got["body"] and "'str' object" in got["body"] and "**Likely**" in got["body"]
    assert len(run.calls) == 1 and not os.path.exists(run.work)


def test_the_bug_session_can_only_read_its_folder(tmp_path):
    run = _Look('{"title": "t", "body": "b"}')
    feedback.write("x", {"recordingsDir": "/Volumes/Big/Calls"}, claude="/bin/claude", run=run, kind="bug", **_mac(tmp_path))
    a = run.first
    assert a[a.index("--tools") + 1] == "Read,Glob,Grep" and "--strict-mcp-config" in a and "--allowedTools" not in a
    s = json.loads(a[a.index("--settings") + 1])["permissions"]
    assert s["allow"] == [f"Read(/{run.work}/**)"] and s["blockReadsOutsideWorkingDirectories"] is True
    for d in ("Edit", "Write", "Bash", "WebFetch", "Read(~/Library/Application Support/CallRecorder/**)", "Read(//Volumes/Big/Calls/**)"):
        assert d in s["deny"]
    # Codex runs it too: its shim takes every argument, and gives it the same reads.
    import codex_shim
    o = codex_shim.parse(a[1:])
    assert o["print"] and codex_shim.one(o, "--tools") == "Read,Glob,Grep"


def test_a_bug_is_still_written_up_when_the_logs_cant_be_read(tmp_path):
    none = {"logs": str(tmp_path / "a"), "recordings": str(tmp_path / "b"), "support": str(tmp_path), "source": ""}
    run = _Look('{"title": "Brief missing", "body": "## What happened\\nNo brief."}')
    got = feedback.write("no brief today", {}, claude="/bin/claude", run=run, kind="bug", **none)
    assert got["title"] == "Brief missing" and "no logs" in got["note"]
    p = run.first[run.first.index("-p") + 1]
    assert "bug report" in p and "## What happened" in p and run.first[run.first.index("--tools") + 1] == ""

    class Slow(_Look):
        def __call__(self, args, **kw):
            r = super().__call__(args, **kw)
            if len(self.calls) == 1:
                raise subprocess.TimeoutExpired(args, 1)
            return r
    run = Slow('{"title": "T", "body": "B"}')
    got = feedback.write("x", {}, claude="/bin/claude", run=run, kind="bug", **_mac(tmp_path))
    assert got["title"] == "T" and "too long" in got["note"] and not os.path.exists(run.work)
    # Signed out: said once, not tried twice.
    run = _Look("", rc=1, err="Not logged in · Please run /login")
    got = feedback.write("x", {}, claude="/bin/claude", run=run, kind="bug", logs=str(tmp_path / "Logs"),
                         recordings=str(tmp_path / "rec"), support="", source="")
    assert "sign" in got["error"].lower() and len(run.calls) == 1


def test_names_that_are_apps_or_words_stay_readable():
    import bug_logs
    n = bug_logs.Names()
    n.person("Rose Katz", "rose@zoom.us"); n.person("Speaker 2"); n.title("Zoom Meeting"); n.title("Brief")
    text = "Zoom call, the brief rose by 2; Speaker 2; Katz joined; Brief"
    assert n.out(text) == "Zoom call, the brief rose by 2; Speaker 2; [person 1] joined; Brief"
    # A guest's address or name never hides the app's own words: the report needs them.
    n = bug_logs.Names()
    n.person("Swift Read", "a@pipeline.io"); n.person("Noa Bar", "noa@brief.me"); n.title("Claude Code"); n.person("Guest")
    text = "pipeline/brief.py read meta.json; Claude Code is signed out; Swift"
    assert n.out(text) == text


def test_everyday_words_are_not_taken_for_names(monkeypatch):
    import bug_logs
    monkeypatch.setattr(bug_logs, "ordinary_words", lambda: frozenset({"two", "building"}))
    n = bug_logs.Names()
    n.person("investor"); n.person("Room", "x@two.co"); n.title("startup"); n.person("Angel Diaz", "a@orbitz.io")
    text = "two tries, building, in the room, investor call, startup, angel"
    assert n.out(text) == text
    assert n.out("Two and orbitz, Angel, דנה") == "[company 1] and [company 2], [person 3], דנה"
    n.person("דנה")
    assert n.out("דנה") == "[person 4]"


def test_what_the_logs_quote_from_a_call_is_left_out():
    import bug_logs
    app = bug_logs.app_text
    assert app("t [x] filming only the call window 'Dana's sync - Zoom'\n") == "t [x] filming only the call window '[title]'\n"
    assert app("t call detected: Zoom 'Dana' [us.zoom(1) in=true]\n") == "t call detected: Zoom '[title]' [us.zoom(1) in=true]\n"
    assert "Noa" not in app("t notify: Recording this call — Interview: Noa (Orbitz)\n")
    # A notice of several lines, as stderr.log has it too; the next line stays.
    t = "2026-01-07T10:30:00.000+02:00 "
    out = app(t + "notify: Notes ready — Noa agreed\nand Orbitz pays\n" + t + "ERROR next\n")
    assert "Noa" not in out and "Orbitz" not in out and out.endswith("ERROR next\n")
    for kind, rest in (("Filed privately", ": Orbitz (Noa)"), ("Already filed by", " Noa: Orbitz"), ("File this call to the team", "? Orbitz"),
                       ("Notes ready", " [Orbitz]"), ("Filed", ": Orbitz — sales")):
        out = app(t + f"[x] notify: {kind}{rest} (120 characters)\nnext\n")
        assert kind.removesuffix(" by") in out and "(120 characters)\nnext" in out and "Orbitz" not in out and "Noa" not in out, out
    assert app(t + "notify: Call saved (12 characters)\n") == t + "notify: Call saved (12 characters)\n"
    assert "Dana" not in app(t + "capturing only the meeting window 'Dana - Meet'\n")
    out = bug_logs.no_links("join https://acme.zoom.us/j/123?pwd=abc and https://meet.google.com/abc-defg-hij, code abc-defg-hij")
    assert out == "join https://zoom.us/… and https://google.com/… code [meet code]"
    keep = "t ERROR open: No such file or directory: '/tmp/a b/summary.md'\n"
    assert app(keep) == keep
    log = ('step filing\nfiled: {\n "call_type": "sales",\n "one_line": "Orbitz pays $48,000",\n "title": "Orbitz"}\n'
           'voices: Yossi Cohen is a candidate (1 day(s); learned once two days agree)\n'
           "voices: Yossi Cohen not learned: the voice is too close to Noa Bar's\n"
           'name hints: Yossi, Orbitz\nstep next\nasking the owner where to file it: {"why": "Orbitz\n more Orbitz\n=== run exit 5 after 3 s\n')
    out = bug_logs.pipeline_text(log)
    for private in ("Orbitz", "48,000", "Yossi", "Noa"):
        assert private not in out, out
    for kept in ("step filing", '"call_type": "sales"', "[person] is a candidate", "step next", "=== run exit 5"):
        assert kept in out, out


def test_a_call_filed_again_is_known_whatever_its_age(tmp_path, monkeypatch):
    import bug_logs
    where = _mac(tmp_path)
    monkeypatch.setattr(bug_logs, "recent_calls", lambda *a: [])
    run = _Look('{"title": "t", "body": "b"}')
    feedback.write("x", {}, claude="/bin/claude", run=run, kind="bug", **where)
    assert "2026-01-07_1030_Zoom" in run.files["calls.txt"] and "Dana" not in run.files["logs/call-2026-01-07_1030_Zoom-pipeline.log"]


def test_stop_deletes_the_log_copies(tmp_path):
    """Stop in the app ends the helper with SIGTERM: the copies of the logs go with it."""
    import signal
    code = ("import sys, time; sys.path.insert(0, %r); import ai, bug_logs, tempfile\n"
            "bug_logs.WORK[0] = tempfile.mkdtemp(prefix=bug_logs.PREFIX, dir=%r)\n"
            "ai.stop_with_children(first=bug_logs.clean_up); print('up', flush=True); time.sleep(60)"
            % (os.path.join(ROOT, "pipeline"), str(tmp_path)))
    p = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE, text=True)
    assert p.stdout.readline() == "up\n" and len(os.listdir(tmp_path)) == 1
    p.send_signal(signal.SIGTERM)
    p.wait(timeout=20)
    assert os.listdir(tmp_path) == []


def test_bug_link_uses_the_bug_template(tmp_path):
    u = feedback.link("Brief missing", "x", "acme/recall", {}, support=str(tmp_path), kind="bug")
    q = urllib.parse.parse_qs(urllib.parse.urlparse(u).query)
    assert q["template"] == ["bug.md"] and q["labels"] == ["bug"]
    assert feedback.link("t", "x", "acme/recall", {}, kind="other") == ""
    assert os.path.exists(os.path.join(ROOT, ".github", "ISSUE_TEMPLATE", "bug.md"))
    assert os.path.exists(os.path.join(ROOT, ".github", "ISSUE_TEMPLATE", "idea.md"))


def test_collect_logs_copies_only_log_ends_and_call_pipeline_logs(tmp_path):
    logs, rec, dest = tmp_path / "Logs", tmp_path / "rec", tmp_path / "out"
    logs.mkdir(); rec.mkdir()
    (logs / "app.log").write_text("".join(f"line {i}\n" for i in range(5000)))
    (logs / "notes.txt").write_text("not a log")
    for i, n in enumerate(["2026-01-0%d_1030_meet" % d for d in range(1, 8)]):
        (rec / n).mkdir()
        (rec / n / "pipeline.log").write_text(f"step {i}\n")
        (rec / n / "transcript.md").write_text("Dana: private words")
        os.utime(rec / n / "pipeline.log", (1000 + i, 1000 + i))
    (rec / "_record-test").mkdir(); (rec / "_record-test" / "pipeline.log").write_text("x")
    names = feedback.collect_logs(str(dest), {}, logs=str(logs), recordings=str(rec))
    assert "app.log" in names and "notes.txt" not in names
    calls = [n for n in names if n.startswith("call-")]
    assert len(calls) == feedback.CALL_LOGS and "call-2026-01-07_1030_meet-pipeline.log" in calls
    assert "call-2026-01-01_1030_meet-pipeline.log" not in calls
    app = (dest / "app.log").read_text().splitlines()
    assert len(app) == feedback.LOG_LINES and app[-1] == "line 4999"
    assert oct(os.stat(dest).st_mode & 0o777) == "0o700"
    assert not any("private words" in (dest / n).read_text() for n in names)


def test_a_line_copied_from_the_logs_is_flagged(tmp_path):
    (tmp_path / "app.log").write_text("2026-12-14T19:02:11.123+02:00 recording started for Weekly sync with Dana at Acme Corp\n")
    text = "# fix\n+// seen: recording started for Weekly sync with Dana at Acme Corp\n+ordinary code line that is long enough to count here"
    found = feedback.copied_from_logs(feedback.added_lines(text), str(tmp_path))
    assert [k for k, _ in found] == ["a line from your logs"]
    assert feedback.copied_from_logs("anything", None) == []
    assert feedback.copied_from_logs("anything", str(tmp_path / "gone"))   # missing: flagged, never silently clean
    (tmp_path / "u.log").write_text("--- 19:02:11 update: fetched release for Weekly sync with Dana at Acme\n")
    assert feedback.copied_from_logs("x = \"update: fetched release for Weekly sync with Dana at Acme\"", str(tmp_path))


def test_build_settings_let_the_ai_read_the_log_copies_only():
    s = feedback.build_settings("/Users/x/CallRecorder-ideas/.logs-a")
    assert s["permissions"]["additionalDirectories"] == ["/Users/x/CallRecorder-ideas/.logs-a"]
    assert "Edit(//Users/x/CallRecorder-ideas/.logs-a/**)" in s["permissions"]["deny"]
    assert s["sandbox"]["filesystem"]["denyWrite"] == ["/Users/x/CallRecorder-ideas/.logs-a"]
    assert "additionalDirectories" not in feedback.build_settings()["permissions"]


def test_build_script_deletes_the_log_copies():
    s = open(os.path.join(ROOT, "scripts", "build-feature.sh")).read()
    assert "trap 'rm -rf \"$LOGS\" \"$REF\"' EXIT" in s
    assert 'feedback.py" scan "$DIFF" ${REF:+"$REF"}' in s


def test_ideas_are_asked_to_be_generic():
    run = _Run('{"title": "Agenda", "body": "## What I\'d like\nAn agenda."}')
    feedback.write("put my action items in my note", {}, claude="/bin/claude", run=run)
    p = run.args[run.args.index("-p") + 1]
    assert "general need" in p and "one example" in p
    s = open(os.path.join(ROOT, "scripts", "build-feature.sh")).read()
    assert "Build it for everyone" in s and "## Who it is for" in s and "check it is generic" in s
    assert "## Build it for everyone" in open(os.path.join(ROOT, "CONTRIBUTING.md")).read()


def test_the_bug_review_runs_on_the_strongest_model_and_only_reads():
    a = feedback.review_agent("2.1.330 (Claude Code)")["bug-reviewer"]
    assert a["model"] == "fable" and "Edit" in a["disallowedTools"] and "Edit" not in a["tools"]
    assert feedback.review_agent("2.1.300")["bug-reviewer"]["model"] == "opus"
    assert feedback.review_agent("")["bug-reviewer"]["model"] == "opus"
    s = open(os.path.join(ROOT, "scripts", "build-feature.sh")).read()
    assert '${AGENTS:+--agents "$AGENTS"}' in s and "bug-reviewer subagent" in s


def test_build_script_stops_when_the_ai_touched_gits_settings_or_hooks(tmp_path):
    """The script's own git commands run outside the AI's sandbox: a hook or setting the AI wrote
    into the clone's .git would run with them, so any change there stops the script."""
    import re
    s = open(os.path.join(ROOT, "scripts", "build-feature.sh")).read()
    fn = s[s.index("git_state() {"):s.index("GIT_STATE=")]
    before, after = s.split("# 4. The owner sees the change, then decides.")
    assert 'GIT_STATE="$(git_state)"' in before and before.index("GIT_STATE=") < before.index('"$BIN" --settings')
    # Checked before the first git command after the AI, and every one of those runs without hooks.
    assert after.index('[ "$(git_state)" = "$GIT_STATE" ] || stop') < after.index("g reset")
    assert not re.search(r"(?m)(^|[;{|&(]\s*)git ", after), "a git command after the AI that isn't through g"
    assert "core.hooksPath=/dev/null" in fn and "core.fsmonitor=false" in fn
    repo = tmp_path / "clone"
    subprocess.run(["git", "init", "-q", str(repo)], check=True)

    def state():
        return subprocess.run(["/bin/bash", "-c", fn + "\ngit_state"], cwd=repo, capture_output=True, text=True, check=True).stdout
    start = state()
    (repo / "new.py").write_text("x = 1\n")
    subprocess.run(["git", "add", "-A"], cwd=repo, check=True)
    assert state() == start                                 # work in the clone changes nothing here
    changes = []
    hook = repo / ".git" / "hooks" / "pre-commit"
    hook.write_text("#!/bin/sh\ntouch /tmp/x\n")
    changes.append(state())
    hook.unlink()
    assert state() == start
    with open(repo / ".git" / "config", "a") as f:
        f.write("[core]\n\tfsmonitor = /tmp/run-me\n")
    changes.append(state())
    (repo / ".git" / "info").mkdir(exist_ok=True)
    (repo / ".git" / "info" / "attributes").write_text("* filter=x\n")
    changes.append(state())
    assert start not in changes and len(set(changes)) == 3
