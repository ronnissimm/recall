#!/bin/bash
# Build it myself / Fix it myself (Suggest a feature and Report a bug, in the app): the owner's own
# Claude Code or Codex writes an idea as code, or finds a bug from this Mac's logs and fixes it, in a
# fresh clone of the public repo, tests it and reviews its own change for bugs; then, only after the
# owner has seen the change and typed yes, it is pushed to their fork and opened as a draft pull
# request from their own GitHub account.
#   build-feature.sh <idea.json>    {"title": "...", "body": "...", "kind": "idea"|"bug"}, written by the app
#
# For a bug, copies of the ends of the logs (feedback.py collect-logs: the app's logs and the latest
# calls' pipeline.log, never a recording, transcript or note) go in a private folder beside the clone,
# which the AI may read, and are deleted when this script ends. A line copied from them into the
# change or its notes is flagged before the yes.
#
# What keeps this safe:
# - The work is a new clone in ~/CallRecorder-ideas/, never the app's own copy: nothing built here
#   reaches this Mac's app or anyone else's (updates only come from releases the maintainers sign).
# - Claude Code runs with its sandbox on, reads outside the clone blocked, and the recordings, the
#   app's settings and its logs denied by name; Codex runs in its workspace-write sandbox with no
#   network and no way to ask for more. Neither gets the owner's MCP servers, connectors or apps
#   (Notion, Gmail…), and neither may push or use gh: this script does that, after the owner's yes.
# - The clone's .git/config and .git/hooks are read before the AI starts and again when it ends: if
#   either changed, nothing more runs (this script's own git commands run outside the AI's sandbox,
#   and a hook or a setting written there would run with them). Those commands also run with hooks
#   and the file-system monitor off.
# - Whatever the AI committed itself is folded back into the one change the owner sees and the scan
#   reads; the commit is made as the owner's GitHub account's private noreply address.
# - Before the yes, the change's added lines are scanned (pipeline/feedback.py scan) for email
#   addresses, phone numbers, home folders, Notion links, keys and the owner's and teammates' names.
set -uo pipefail
SUPPORT="$HOME/Library/Application Support/CallRecorder"
PIPE="$SUPPORT/pipeline"
[ -f "$PIPE/feedback.py" ] || PIPE="$(cd "$(dirname "$0")/../pipeline" && pwd)"
PY="$SUPPORT/venv/bin/python"
[ -x "$PY" ] || PY="$(command -v python3)"
IDEA="${1:-}"
say() { printf '%s\n' "$*"; }
stop() { say ""; say "$*"; say ""; say "You can close this window."; exit 1; }
ask_yes() {   # ask_yes "<question>": true only for a typed yes
  local a; printf '%s ' "$1"; read -r a || return 1
  [ "$(printf %s "$a" | tr '[:upper:]' '[:lower:]')" = yes ]
}
clear 2>/dev/null || true
[ -n "$IDEA" ] && [ -f "$IDEA" ] || stop "Nothing to build: start again from Suggest a feature or Report a bug in Call Recorder."
WHAT="$("$PY" -c 'import json,sys; print("bug" if json.load(open(sys.argv[1])).get("kind") == "bug" else "idea")' "$IDEA" 2>/dev/null)"
WHAT="${WHAT:-idea}"
if [ "$WHAT" = bug ]; then say "Call Recorder: find and fix a bug with your own AI"; else say "Call Recorder: build an idea with your own AI"; fi
say ""
TITLE="$("$PY" -c 'import json,sys; print(" ".join(str(json.load(open(sys.argv[1])).get("title") or "").split())[:120])' "$IDEA" 2>/dev/null)"
[ -n "$TITLE" ] || stop "The idea has no title: write one in Call Recorder and try again."

# 1. What it needs: git, the GitHub CLI signed in, and the owner's AI.
command -v git >/dev/null || stop "git isn't installed: run  xcode-select --install  and try again."
if ! command -v gh >/dev/null; then
  stop "The GitHub CLI (gh) isn't installed. Install it with  brew install gh  (or from https://cli.github.com), then try again."
fi
if ! gh auth status -h github.com >/dev/null 2>&1; then
  say "Sign in to GitHub first (the pull request comes from your own account)."
  gh auth login -h github.com -p https -w || stop "GitHub sign-in didn't finish."
fi
LOGIN="$(gh api user -q .login 2>/dev/null)"
[[ "$LOGIN" =~ ^[A-Za-z0-9-]{1,39}$ ]] || stop "Couldn't read your GitHub account name (gh api user)."
REPO="$("$PY" "$PIPE/feedback.py" repo 2>/dev/null | "$PY" -c 'import json,sys; print(json.load(sys.stdin).get("repo",""))' 2>/dev/null)"
[[ "$REPO" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || stop "Couldn't tell which GitHub repo Call Recorder comes from (set feedbackRepo in the settings file)."
AGENT="$("$PY" "$PIPE/feedback.py" agent 2>/dev/null)"
KIND="${AGENT%%$'\t'*}"; BIN="${AGENT#*$'\t'}"
[ -n "$AGENT" ] && [ -x "$BIN" ] || stop "Claude Code or Codex isn't installed: install the one you use, sign in, and try again."
AI=Claude; [ "$KIND" = codex ] && AI=Codex
if [ "$KIND" = claude ]; then
  # Reads outside the clone are blocked only from Claude Code 2.1.257 on: older ones ignore the setting.
  V="$("$BIN" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
  "$PY" -c 'import sys; v=tuple(int(x) for x in sys.argv[1].split(".")); sys.exit(0 if v >= (2,1,257) else 1)' "${V:-0.0.0}" 2>/dev/null \
    || stop "Claude Code ${V:-(version unknown)} is too old for this: update it (claude update) and try again."
fi

# 2. A fresh clone of the public repo, on a branch of its own.
SLUG="$(printf %s "$TITLE" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed 's/^-*//; s/-*$//' | cut -c1-40)"
SLUG="${SLUG:-idea}"
BRANCH="$([ "$WHAT" = bug ] && echo fix || echo idea)/$SLUG-$(date +%m%d%H%M)"
BASE="$HOME/CallRecorder-ideas"; mkdir -p "$BASE"
# Left behind by a run that was killed: log copies and settings files older than a day.
find "$BASE" "$SUPPORT/ideas" -maxdepth 1 \( -name '.logs-*' -o -name 'logs-*' -o -name '.settings-*' \) -mtime +0 -exec rm -rf {} + 2>/dev/null || true
WORK="$BASE/$SLUG-$(date +%Y%m%d-%H%M%S)"
say "Getting a fresh copy of $REPO into $WORK …"
# Whole history, files fetched as needed: a shallow clone can't be pushed to a fork that is behind.
git clone -q --filter=blob:none "https://github.com/$REPO.git" "$WORK" || stop "Couldn't clone https://github.com/$REPO."
cd "$WORK" || stop "Couldn't open $WORK."
git checkout -q -b "$BRANCH" || stop "Couldn't make the branch $BRANCH."
START="$(git rev-parse HEAD)"
NOTES="PR_NOTES.md"
printf '%s\n' ".venv/" "$NOTES" >> .git/info/exclude
# The light Python packages the tests need (no Whisper), in the clone, before the AI starts:
# its sandbox has no network.
say "Installing the test tools (pytest, numpy…) into $WORK/.venv …"
if python3 -m venv .venv >/dev/null 2>&1 && .venv/bin/python -m pip install -q pytest pytest-xdist numpy cryptography av pillow ruff >/dev/null 2>&1; then
  TESTPY=".venv/bin/python"
else
  say "(couldn't install them: the AI will run what tests it can)"; TESTPY="python3"
fi

# For a bug: copies of the logs, beside the clone (never in it), gone when this script ends; and a
# second copy the AI can't change (in the app's own folder), which the scan checks the change against.
LOGS=""; REF=""
if [ "$WHAT" = bug ]; then
  LOGS="$BASE/.logs-$(basename "$WORK")"
  REF="$SUPPORT/ideas/logs-$(basename "$WORK")"
  trap 'rm -rf "$LOGS" "$REF"' EXIT
  N="$("$PY" "$PIPE/feedback.py" collect-logs "$LOGS" 2>/dev/null | wc -l | tr -d ' ')"
  "$PY" "$PIPE/feedback.py" collect-logs "$REF" >/dev/null 2>&1
  [ "${N:-0}" -gt 0 ] || stop "Couldn't find any of Call Recorder's logs to read (~/Library/Logs/CallRecorder). Report the bug on GitHub instead."
  say "Copied the ends of $N log files for $AI to read in $LOGS. $AI reads them the way it reads your prompts;"
  say "they are never posted to GitHub, and the copies are deleted at the end."
fi

# git_state: what in the clone's .git can make a git command run a program (its config, a
# worktree's config, the hooks, the attributes that name filters), as one hash. Read before the AI
# starts and after it ends (see the top of this file).
git_state() {
  { for f in .git/config .git/config.worktree .git/info/attributes; do
      [ -L "$f" ] && echo "link $f"
      [ -f "$f" ] && shasum -a 256 "$f"
    done
    [ -L .git/hooks ] && echo "link .git/hooks"
    find .git/hooks -print 2>/dev/null | LC_ALL=C sort
    find .git/hooks -type f -exec shasum -a 256 {} + 2>/dev/null | LC_ALL=C sort
  } | shasum -a 256 | cut -d' ' -f1
}
# g: git for this script's own steps once the AI has run: no hooks, no file-system monitor program.
g() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
GIT_STATE="$(git_state)"

# 3. The owner's AI builds it, tests it, and reviews its own change.
IDEA_TEXT="$("$PY" -c 'import json,sys; j=json.load(open(sys.argv[1])); print("# "+str(j.get("title",""))+"\n\n"+str(j.get("body","")))' "$IDEA")"
if [ "$WHAT" = bug ]; then
  ASK="Find the cause of the bug below in this Mac's logs and the code, and fix it as a pull request a maintainer would merge."
  STEP1="1. Read CONTRIBUTING.md (its Logs section) and ARCHITECTURE.md. Then read the logs in $LOGS (copies of this Mac's app.log, update.log, brief.log (a name ending in .1 is the older part) and the pipeline.log of the latest calls, named call-<folder>-pipeline.log): find the errors and warnings around what I describe, and follow them into the code to the root cause. A cause named in the report below is a first look, not proof: check it. Tell me what you found and ask me if it is unclear or if the logs don't show it, before writing code. The logs are private: they hold names, meeting titles and the like. Never copy a line of them into code, tests or your notes: describe what went wrong in general words."
  STEP2="2. Write a test that fails because of the bug, then fix it the way the codebase already does things, the smallest fix that removes the cause for every user, not only for this Mac's settings. A note in whats-new/ only if users would notice (see whats-new/README.md)."
  NOTES_HEAD='"## What went wrong" (the cause, in general words, quoting nothing from the logs), "## Fix", "## Tests"'
else
  ASK="Build the feature below as a pull request a maintainer would merge."
  STEP1="1. Read CONTRIBUTING.md (its Build it for everyone section), ARCHITECTURE.md and the code the change touches. Many people use this app with different calls, tools and habits: work out the general need behind my idea, the one other users share, and design for that, with my case as one setting or example of it. Before writing code, tell me in a few lines the general version you will build, who it serves beyond me, and any choice of mine you will make a setting (with a default that keeps today's behaviour) instead of hard-coding. If you ask me questions, an answer that is only my taste (whose items, which order, how many) becomes a setting with a sensible default, not a fixed rule. If the idea only makes sense for my own setup, or is unclear or too big for one pull request, ask me first and suggest the smallest general version."
  STEP2="2. Build it the way the codebase already does things, with tests (a test that fails without the change) and a note in whats-new/ (see whats-new/README.md). Keep it small, and generic: nothing tied to one person, company, language, destination or AI where the feature makes sense for the others (Notion, folder/Obsidian, Apple Notes, webhook, script; Claude Code and Codex). A new setting people will change goes in the Settings window too. No manual per-Mac setup step. Copies of a call's content in a new place go away when the call turns personal or private or stops going there. Only this one change: a fix you find on the way, tell me about, don't include."
  NOTES_HEAD='a "## Summary" of the change, "## Who it is for" (the general need, who it serves, the settings it adds and their defaults, and any destination or AI it leaves out and why), "## Tests"'
fi
# Claude: each review pass goes to a read-only reviewer on the strongest model (feedback.py review-agent).
REVIEWER=""; [ "$KIND" = claude ] && REVIEWER="hand each pass to the bug-reviewer subagent (it runs on a stronger model and only reports; if it can't start, do the pass yourself). It and you"
read -r -d '' PROMPT <<EOF
You are in a fresh clone of Call Recorder, an open-source macOS app (Swift) with a Python pipeline. $ASK

$IDEA_TEXT

Work in this order, and tell me briefly what you are doing at each step:
$STEP1
$STEP2 Any new ability for a session that reads a transcript needs a guard rule and a test (CONTRIBUTING.md). No real names, emails, links or personal data anywhere: use placeholders like Dana, Acme, example.com.
3. Run the checks: \`for f in scripts/*.sh pipeline/*.sh; do /bin/bash -n "\$f"; done\`, \`$TESTPY -m pytest test -q -n auto\`, \`swift build --disable-sandbox\` and \`scripts/test-swift.sh --disable-sandbox\` (you are in a sandbox already, and macOS refuses SwiftPM's own sandbox inside it; Swift needs the Command Line Tools: say so if they are missing). Fix what fails.
4. In-depth bug review of your own change, as a strict reviewer who didn't write it: $REVIEWER read the whole \`git diff\` again, plus the code around it. Look for wrong logic, edge cases (empty, huge, missing files, two Macs, during a recording), race conditions and main-thread work in Swift, macOS bash 3.2 problems, privacy (nothing personal in logs or Notion), and security (the transcript, screen and calendar are untrusted: they must never decide what a session may do or where it writes). For a feature, also check it is generic: anything hard-coded that only suits the person who asked (their order, language, names, one email per person, one destination or app, a setup only their Mac has), a setting missing from the Settings window, a call's content left behind after its sharing changes, or an unrelated fix bundled in, is a medium problem: fix it. Fix each real problem, run the checks again, and repeat the review until a pass finds nothing high or medium (at most three passes).
5. Write $NOTES in this folder (it is not committed): $NOTES_HEAD (what you ran and the result), "## Bug review" (each pass: what you found and how you fixed it, and anything left open). Its first line is the pull request's title, plain words, under 70 characters, starting with "# ".
Never run git commit, git push or gh, and never read outside this folder${LOGS:+ and $LOGS}: when you are done I review the change and decide whether it goes to GitHub. Then tell me to type /exit.
EOF

say ""
if [ "$WHAT" = bug ]; then say "Starting $AI in $WORK. It reads the logs, finds the cause, fixes it, runs the tests and reviews its own work."
else say "Starting $AI in $WORK. It builds the idea, runs the tests and reviews its own work."; fi
say "Nothing is sent anywhere until you have seen the change and typed yes at the end."
say ""
if [ "$KIND" = claude ]; then
  # Outside the clone, where the AI can't change it.
  SETTINGS="$BASE/.settings-$(basename "$WORK").json"
  "$PY" "$PIPE/feedback.py" build-settings "$SETTINGS" ${LOGS:+"$LOGS"} || stop "Couldn't write $AI's settings."
  AGENTS="$("$PY" "$PIPE/feedback.py" review-agent "${V:-}")" || AGENTS=""
  # No MCP server: not the owner's, not the claude.ai connectors.
  ENABLE_CLAUDEAI_MCP_SERVERS=false "$BIN" --settings "$SETTINGS" --strict-mcp-config --mcp-config '{"mcpServers":{}}' \
    ${AGENTS:+--agents "$AGENTS"} ${LOGS:+--add-dir "$LOGS"} --permission-mode acceptEdits "$PROMPT"
  rm -f "$SETTINGS"
else
  # Every MCP server of the owner's Codex and every ChatGPT app off, and never asking to leave the
  # sandbox (a command it can't run there just fails).
  OFF=()
  while IFS= read -r n; do [ -n "$n" ] && OFF+=(-c "mcp_servers.$n.enabled=false"); done < <(
    "$BIN" mcp list --json 2>/dev/null | "$PY" -c 'import json, re, sys
try: s = json.load(sys.stdin)
except Exception: s = []
for x in s if isinstance(s, list) else []:
    n = str(x.get("name") or "") if isinstance(x, dict) else ""
    if re.fullmatch(r"[A-Za-z0-9_-]{1,64}", n): print(n)' 2>/dev/null)
  # (Codex reads anywhere on the Mac; it has no network, so nothing it reads can leave but through the change you see.)
  "$BIN" --cd "$WORK" --sandbox workspace-write --ask-for-approval never \
    -c sandbox_workspace_write.network_access=false -c apps._default.enabled=false ${OFF[@]+"${OFF[@]}"} "$PROMPT"
fi

# 4. The owner sees the change, then decides.
cd "$WORK" || exit 1
# Before any git command of this script's own: nothing the AI did may have reached git's settings or hooks.
[ "$(git_state)" = "$GIT_STATE" ] || stop "$AI changed git's own settings or hooks in $WORK/.git (config, hooks or attributes), which could run a program outside its sandbox. Nothing was run or sent. Delete $WORK and start again."
# Anything the AI committed itself comes back into the one change shown, scanned and sent.
g reset -q --soft "$START"
g add -A
if g diff --cached --quiet; then stop "$AI made no change, so there is nothing to send. The clone stays in $WORK."; fi
clear 2>/dev/null || true
say "What $AI changed:"
g --no-pager diff --cached --stat
say ""
if [ -f "$NOTES" ]; then say "Its notes ($NOTES):"; say "-----"; tr -d '\000-\010\013-\037\177' < "$NOTES" | head -80; say "-----"; fi
say ""
printf 'Read the whole change now? (y/n) '; read -r a
case "$a" in y|Y|yes) g --no-pager diff --cached --color=always | less -R ;; esac
# Everything that would be published: the change, its notes and the idea's text.
DIFF="$WORK/.git/callrec-change.diff"
{ g diff --cached --text; printf '+%s\n' "$TITLE" "$BRANCH"; [ -f "$NOTES" ] && sed 's/^/+/' "$NOTES"
  "$PY" -c 'import json,sys; print(str(json.load(open(sys.argv[1])).get("body","")))' "$IDEA" | sed 's/^/+/'; } > "$DIFF"
if ! FOUND="$("$PY" "$PIPE/feedback.py" scan "$DIFF" ${REF:+"$REF"})"; then
  say ""
  say "This change adds things that look personal or secret:"
  printf '%s\n' "$FOUND" | sed 's/^/  • /'
  say "Edit them out in $WORK (or ask $AI to), then start again from Suggest a feature or Report a bug."
  ask_yes "If each of these is fine to publish, type yes to go on anyway:" || stop "Nothing was sent. The clone stays in $WORK."
fi
ID="$(gh api user -q .id 2>/dev/null)"
[[ "$ID" =~ ^[0-9]+$ ]] || stop "Couldn't read your GitHub account (gh api user). Nothing was sent."
EMAIL="$ID+$LOGIN@users.noreply.github.com"
say ""
say "Next: fork $REPO to your account ($LOGIN), push the branch $BRANCH there,"
say "and open a DRAFT pull request on $REPO with the notes above. It is public."
say "The commit is signed as $LOGIN <$EMAIL> (GitHub's private address, not your email)."
ask_yes "Type yes to send it:" || stop "Nothing was sent. The clone stays in $WORK; start again from Suggest a feature or Report a bug."

# 5. Commit as the owner's GitHub account (its private noreply address), fork, push, open.
PRTITLE="$(head -1 "$NOTES" 2>/dev/null | sed 's/^#* *//' | cut -c1-80)"; PRTITLE="${PRTITLE:-$TITLE}"
g -c user.name="$LOGIN" -c user.email="$EMAIL" -c commit.gpgsign=false commit -q -m "$PRTITLE" -m "$([ "$WHAT" = bug ] && echo "Found and fixed with $AI from a bug reported in Call Recorder (Report a bug → Fix it myself)." || echo "Built with $AI from an idea filed in Call Recorder (Suggest a feature → Build it myself).")" || stop "git commit failed."
# In the clone (its origin is $REPO): gh refuses --remote together with a repo argument.
gh repo fork --remote --remote-name fork >/dev/null 2>&1 || g remote get-url fork >/dev/null 2>&1 \
  || stop "Couldn't fork $REPO to $LOGIN. Nothing was sent; the change is committed in $WORK."
g push -q -u fork "$BRANCH" || stop "Couldn't push to your fork. Nothing was opened; the change is committed in $WORK."
BODY="$WORK/.git/callrec-pr.md"
{
  "$PY" -c 'import json,sys; print(str(json.load(open(sys.argv[1])).get("body","")))' "$IDEA"
  say ""
  [ -f "$NOTES" ] && sed '1{/^#/d;}' "$NOTES"
  say ""
  say "---"
  if [ "$WHAT" = bug ]; then say "_Found and fixed with $AI through Call Recorder's **Fix it myself**; reviewed by its author before sending._"
  else say "_Built with $AI through Call Recorder's **Build it myself**; reviewed by its author before sending._"; fi
} > "$BODY"
URL="$(gh pr create --repo "$REPO" --head "$LOGIN:$BRANCH" --draft --title "$PRTITLE" --body-file "$BODY")" \
  || stop "The branch is on your fork, but the pull request didn't open: open it on https://github.com/$LOGIN/$(basename "$REPO")/pulls"
say ""
say "Opened: $URL"
open "$URL" 2>/dev/null || true
say "Thanks! The maintainers review it there. You can close this window."
