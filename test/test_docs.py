"""The docs say what the code does, where a wrong sentence would mislead someone about their privacy
or send a contributor to the wrong place."""
import os
import re

from conftest import PIPELINE

ROOT = os.path.dirname(PIPELINE)


def read(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8") as f:
        return f.read()


def leaves_the_mac():
    text = read("docs", "GUIDE.md")
    start = text.index("**And what does leave your Mac, plainly.**")
    return text[start:text.index("\n## ", start)]


def test_readme_lists_everything_that_leaves_the_mac_by_default():
    part = leaves_the_mac()
    # Each of these sends something to the AI or a third party without the owner switching it on.
    for key in ("rememberEarlierCalls", "webLookup", "briefNotion", "briefEmail", "followUpLearnStyle",
                "calendarConnector", "shareVoicePrint"):
        assert f"`{key}`" in part, key
    assert "OpenAI" in part                                   # with Codex it isn't Anthropic
    assert "sent email" in part and "20" in part              # the weekly read for the email style
    # Found tools are on by themselves (discover_tools.scan), with an off switch; some wait for Use.
    assert "by itself" in part and "Other sources" in part and "**Use**" in part


def test_readme_does_not_say_found_tools_wait_to_be_turned_on():
    text = read("README.md") + read("docs", "GUIDE.md")
    assert "if you turn them on" not in text
    assert "Claude only, not Codex" not in text               # the calendar connector runs with Codex too
    import discover_tools
    assert f"at most {discover_tools.PER_SERVER} a connector" in text


def test_docs_say_sensitive_tools_are_never_offered_not_that_they_wait():
    """discover_tools never offers a sign-in, bank or health tool (no row, no Use button); what
    waits for Use is a tool that may cost money."""
    import re
    for name in ("README.md", "docs/GUIDE.md", "docs/DETAILS.md", "whats-new/2026-12-14-found-tools.md"):
        text = read(name)
        assert not re.search(r"(sign-ins|health)[^.\n]{0,80}(wait for|stay off until)", text), name
        assert re.search(r"never (offered|used)", text), name
    assert "only looks people and companies up" in read("docs", "GUIDE.md")
    assert "nothing but people and company lookups" in read("docs/DETAILS.md")


def test_architecture_names_every_pipeline_module():
    text = read("ARCHITECTURE.md")
    missing = [f for f in sorted(os.listdir(PIPELINE)) if f.endswith(".py") and f"`{f}`" not in text]
    assert not missing, missing


def test_details_gives_the_stop_wait_the_app_uses():
    swift = read("Sources", "CallRecorder", "Config.swift")
    details = read("docs", "DETAILS.md")
    for name in ("stopGraceSeconds", "unknownStopGraceSeconds"):
        secs = re.search(r"var %s: Double = (\d+)" % name, swift).group(1)
        assert f"`{name}` ({secs} s)" in details, name
    assert "for 45 s (so a dropout" not in details


def test_docs_name_buttons_and_places_as_the_app_does():
    views = read("Sources", "CallRecorder", "SettingsView.swift") + read("Sources", "CallRecorder", "Filing.swift")
    assert 'Button("Edit settings file…")' in views and 'CardAction(title: "Follow-up")' in views
    for doc in (read("README.md"), read("docs", "GUIDE.md"), read("docs", "DETAILS.md"), read("pipeline", "setup_review.py"),
                read("scripts", "setup-with-claude.sh")):
        assert "Open follow-up**" not in doc
        for m in re.finditer(r"Settings → ([^→*)`\n]*?)Edit settings file", doc):
            assert m.group(1) == "AI and updates → ", m.group(0)


def test_moving_runbook_says_the_old_repo_must_stay():
    part = read("docs", "DETAILS.md")
    part = part[part.index("**Moving to another repo.**"):part.index("**Releasing (maintainers).**")]
    assert "Keep the old repo until every Mac has moved" in part
    assert "fetch failed" in part and "fetch failed" in read("scripts", "auto-update.sh")   # what a stuck Mac logs
    assert "--allow-older" in part


def test_credits_cover_the_pinned_packages():
    assert os.path.isfile(os.path.join(ROOT, "NOTICE"))
    text = read("README.md")
    built_on = text[text.index("## Built on"):text.index("## License")].lower().replace(" ", "").replace("-", "").replace("_", "")
    known = {"av": "pyav", "torch": "pytorch"}
    for line in read("requirements.txt").splitlines():
        if line and not line.startswith("#"):
            name = line.split("==")[0].lower()
            assert known.get(name, name).replace("-", "").replace("_", "") in built_on, name
