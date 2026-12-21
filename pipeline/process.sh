#!/bin/bash
# Process one recorded call folder:
#   1. transcribe locally (Whisper)            -> transcript.md, .transcribed
#      (still frames from the video are taken at the same time)
#   2. headless Claude Code on the owner's login     -> Notion page, summary.md, feedback.md, result.json, .filed
#   3. deliver.py: the owner's other destinations     -> a note in a folder, a webhook (exit 21 when one failed)
# Safe to re-run; finished steps are skipped.
set -uo pipefail
# Exit codes, read by the app (Sources/CallRecorder/PipelineExit.swift has the same names and numbers;
# test/test_exit_codes.py ties the two). refile.py's own (22, 23, 30, 31) are in refile.py.
readonly EXIT_FILED=0              # filed (or nothing left to do)
readonly EXIT_NO_VENV=10           # the Whisper venv is missing (run install.sh)
readonly EXIT_TRANSCRIBE_FAILED=11
readonly EXIT_NO_CLI=12            # Claude Code (or Codex) isn't installed
readonly EXIT_NO_FOLDER=13         # the call folder (or /) couldn't be entered
readonly EXIT_FAILED=14            # a failed try: retried later
readonly EXIT_BUSY=15              # another run holds this call
readonly EXIT_BROKEN_SETUP=16      # the prompt or the session settings couldn't be written
readonly EXIT_WAITING_OTHER_MAC=17 # another Mac is still filing this call's page
readonly EXIT_NEEDS_SETUP=18       # nowhere to file calls yet
readonly EXIT_ASKING=19            # the owner decides where it goes
readonly EXIT_DEFERRED=20          # other Macs get a few minutes to claim it first
readonly EXIT_DELIVERY_FAILED=21   # filed, but another destination didn't take it
readonly EXIT_GONE=24              # the call folder isn't there any more (deleted or moved): nothing to retry
readonly EXIT_MERGED=25            # a later part of a call the owner left and rejoined: filed with the first part (named in .merged)
readonly EXIT_CONTINUED=26         # a later part of this call is still being recorded: filed together once it joins
umask 077   # transcripts, summaries and frames are private
# A folder that is gone (deleted or moved since it was queued) has nothing left to file: the app
# drops it instead of trying again. One that is there but can't be entered is another matter. When
# the recordings folder around it isn't there either (a disk not mounted now), it is looked at later.
if [ -z "${1:-}" ] || { [ ! -e "$1" ] && [ ! -L "$1" ]; }; then
  if [ -n "${1:-}" ] && [ ! -d "$(dirname "$1")" ]; then echo "recordings folder not there now: $(dirname "$1")" >&2; exit "$EXIT_BUSY"; fi
  echo "call folder not found: ${1:-}" >&2; exit "$EXIT_GONE"
fi
DIR="$(cd "$1" && pwd)" || { echo "could not enter the call folder: $1" >&2; exit "$EXIT_NO_FOLDER"; }
[ -n "$DIR" ] || exit "$EXIT_NO_FOLDER"
HERE="$(cd "$(dirname "$0")" && pwd)"
# Nothing below may depend on (or import from) the folder it was started in: a manual run from
# inside a call folder must not let a file planted there run as code.
cd / || exit "$EXIT_NO_FOLDER"
SUPPORT="$HOME/Library/Application Support/CallRecorder"
PY="$SUPPORT/venv/bin/python"
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
exec >>"$DIR/pipeline.log" 2>&1
echo "=== $(date '+%F %T %z') processing $DIR"
# Every run ends with one line: its exit code and how long it took (the app's app.log names the code).
# Steps are timed by step(): a slow or stuck step shows in the log by its gap.
RUN_START=$SECONDS
ended() { echo "=== $(date '+%F %T %z') exit $1 after $(( SECONDS - RUN_START )) s"; }
step() { echo "--- $(date '+%T') $*"; }
# Progress bars and library deprecation warnings only fill the log (torch, Hugging Face downloads).
export HF_HUB_DISABLE_PROGRESS_BARS=1 TQDM_DISABLE=1 PYTHONWARNINGS="ignore::FutureWarning,ignore::DeprecationWarning"

# One run per call folder (the app's retry and a manual --process must not overlap).
# The lock records pid + start time, so a pid reused after a reboot doesn't look like a live run.
# refile.py takes the same lock and writes the same line: "<pid> <start time>", the time as
# `ps -o lstart=` gives it in UTC and the C locale (whatever each run's own time zone), with the
# spaces macOS pads it with trimmed off; just "<pid>" when ps shows nothing.
LOCK="$DIR/.lock"
me_id() {
  local s; s="$(TZ=UTC LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null)"
  s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"
  echo "$1${s:+ $s}"
}
if ! mkdir "$LOCK" 2>/dev/null; then
  held="$(cat "$LOCK/owner" 2>/dev/null)"; pid="${held%% *}"
  # Live: the same pid with the same start time (or, written when ps showed nothing, that pid still running).
  if [ -n "$pid" ] && { { [ "$held" != "$pid" ] && [ "$(me_id "$pid")" = "$held" ]; } || { [ "$held" = "$pid" ] && kill -0 "$pid" 2>/dev/null; }; }; then
    echo "already being processed by $pid; skipping"; exit "$EXIT_BUSY"
  fi
  # No owner yet: another run made the lock a moment ago and is about to write it.
  age=$(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || echo 0) ))
  if [ -z "$held" ] && [ "$age" -lt 60 ]; then echo "another run is just starting on this call; skipping"; exit "$EXIT_BUSY"; fi
  echo "removing stale lock ($held)"
  # Moved aside, not removed: of two runs that both found it stale, only one can move it. One that
  # moved a lock another run had just made (its owner isn't the stale one) puts it back.
  ASIDE="$LOCK.stale.$$"
  mv "$LOCK" "$ASIDE" 2>/dev/null || { echo "another run took this call's lock first; skipping"; exit "$EXIT_BUSY"; }
  now_held="$(cat "$ASIDE/owner" 2>/dev/null)"
  now_age=$(( $(date +%s) - $(stat -f %m "$ASIDE" 2>/dev/null || echo 0) ))
  if [ "$now_held" != "$held" ] || { [ -z "$held" ] && [ "$now_age" -lt 60 ]; }; then
    [ -e "$LOCK" ] || mv "$ASIDE" "$LOCK" 2>/dev/null
    echo "another run took this call's lock first; skipping"; exit "$EXIT_BUSY"
  fi
  rm -rf "$ASIDE"; mkdir "$LOCK" || exit "$EXIT_BUSY"
fi
me_id $$ > "$LOCK/owner"
trap 'early=$?; rm -f "$LOCK/owner"; rmdir "$LOCK" 2>/dev/null; ended "$early"' EXIT

if [ ! -x "$PY" ]; then echo "missing whisper venv at $PY (run install.sh)"; exit "$EXIT_NO_VENV"; fi

# The owner left a meeting and came back to it: this recording is a later part of that call (its
# meta.json "continues" the first part's folder), filed with it on one page (merge_parts.py).
if [ -f "$DIR/.merged" ]; then
  HEAD_NAME="$(head -1 "$DIR/.merged" | tr -cd 'A-Za-z0-9_-')"
  if [ -n "$HEAD_NAME" ] && [ -d "$(dirname "$DIR")/$HEAD_NAME" ]; then echo "part of $HEAD_NAME: filed with it"; exit "$EXIT_MERGED"; fi
  # The call it joined was deleted since: this part is filed on its own after all.
  echo "the call this part joined ($HEAD_NAME) is gone: filing this part on its own"
  rm -f "$DIR/.merged"; touch "$DIR/.merge-failed"
fi
if [ ! -f "$DIR/.filed" ] && [ ! -f "$DIR/.merge-failed" ] && \
   "$PY" -I -c 'import json,sys; c=json.load(open(sys.argv[1])).get("continues"); sys.exit(0 if isinstance(c,str) and c else 1)' "$DIR/meta.json" 2>/dev/null; then
  "$PY" "$HERE/merge_parts.py" join "$DIR"; mrc=$?
  # merge_parts.py's codes: 0 joined, 15 the first part is being filed now, 2 no first part to join.
  case $mrc in
    0) exit "$EXIT_MERGED" ;;
    15) echo "the call's first part is being filed right now; joining it later"; exit "$EXIT_BUSY" ;;
    2) touch "$DIR/.merge-failed"; echo "no first part to join: filing this part as a call of its own" ;;
    *) echo "couldn't join the call's first part ($mrc); trying again later"; exit "$EXIT_FAILED" ;;
  esac
fi

# The evenly spaced stills need only screen.mp4: take them while Whisper runs (CPU beside GPU).
# The "who is talking" stills need the transcript and come after it. Never blocks filing.
STILLS_PID=""
if [ ! -f "$DIR/.frames" ] && [ ! -f "$DIR/frames/.stills.json" ]; then
  "$PY" "$HERE/frames.py" "$DIR" --stills &
  STILLS_PID=$!
fi
wait_stills() { [ -n "$STILLS_PID" ] && { wait "$STILLS_PID" || echo "still frames failed (tried again below)"; }; STILLS_PID=""; }

if [ ! -f "$DIR/.transcribed" ]; then
  # Most of the call was usually transcribed while it was recorded (live_transcribe.py, .live/).
  step transcribing
  "$PY" "$HERE/transcribe.py" "$DIR" || { echo "transcription failed"; wait_stills; exit "$EXIT_TRANSCRIBE_FAILED"; }
  touch "$DIR/.transcribed"
fi

# The talk on the owner's side before the guest joined (waiting, banter): left out before anything
# reads the transcript (trimBeforeGuest, on by default). Decided once (.trim.json); never once notes
# were written from the whole transcript, and never holds up filing.
if [ ! -f "$DIR/.filed" ] && [ -z "$(ls -A "$DIR/analysis" 2>/dev/null)" ] && [ ! -s "$DIR/summary.md" ]; then
  "$PY" "$HERE/trim_start.py" "$DIR" || echo "the start of the call couldn't be checked (continuing without it)"
fi

# A coaching step that failed is tried once more on the next run (it may have been passing: the
# venv being updated, a full disk); after a second failure, or once the call is filed, it is left
# out for good. step_done <marker> <exit code>
step_done() {
  if [ "$2" = 0 ] || [ -f "$DIR/$1-failed" ] || [ -f "$DIR/.filed" ]; then touch "$DIR/$1"; rm -f "$DIR/$1-failed"
  else touch "$DIR/$1-failed"; fi
}

if [ ! -f "$DIR/.audio" ]; then
  # Voice signals (pace, pauses, interruptions, pitch/loudness) for delivery feedback; never blocks filing.
  step "audio analysis"
  "$PY" "$HERE/audio_features.py" "$DIR"; afc=$?
  [ $afc = 0 ] || echo "audio analysis failed (continuing without it)"
  step_done .audio $afc
fi

if [ ! -f "$DIR/.frames" ]; then
  # Stills from the screen video for body-language feedback; never blocks filing.
  wait_stills
  step "who is on screen"
  "$PY" "$HERE/frames.py" "$DIR" --who; frc=$?
  [ $frc = 0 ] || echo "frame extraction failed (continuing without video)"
  step_done .frames $frc
fi
wait_stills

if [ ! -f "$DIR/.filed" ]; then
  # The owner rejoined this meeting and that part is still being recorded: filed once, with it.
  if "$PY" "$HERE/merge_parts.py" waits "$DIR"; then echo "a later part of this call is still being recorded; filed together with it"; exit "$EXIT_CONTINUED"; fi
  # Recorded in parts: the transcript of the whole call, each part where it happened.
  if [ -f "$DIR/.parts.json" ]; then
    "$PY" "$HERE/merge_parts.py" assemble "$DIR" || { echo "the call's parts couldn't be put together"; exit "$EXIT_TRANSCRIBE_FAILED"; }
  fi
fi

if [ -f "$DIR/.filed" ]; then
  # Filed before, but a destination (a folder, a webhook) didn't take it then: send it there only.
  if [ -f "$DIR/.deliver-pending" ]; then step "other destinations"; "$PY" "$HERE/deliver.py" "$DIR" || { touch "$DIR/.deliver-pending"; exit "$EXIT_DELIVERY_FAILED"; }; fi
  echo "already filed"; exit "$EXIT_FILED"
fi

# Claude Code, or codex-claude (OpenAI's Codex with the same arguments and limits) when the owner
# chose OpenAI (ai.py).
CLAUDE="$("$PY" "$HERE/ai.py" path 2>/dev/null || true)"
if [ -z "$CLAUDE" ] || [ ! -x "$CLAUDE" ]; then echo "$("$PY" "$HERE/ai.py" cli 2>/dev/null || echo claude) not found on this Mac"; exit "$EXIT_NO_CLI"; fi
# An npm-installed claude is a node script: its node lives next to it (nvm, volta, fnm), and
# launchd's PATH doesn't have that folder.
export PATH="$(dirname "$CLAUDE"):$PATH"

SID_FILE="$DIR/claude_session_id"
# Every attempt is a fresh session: a resumed headless session does not get the claude.ai
# connectors (Notion, Calendar) back. claude_session_id always names the latest filing session,
# for `claude --resume`; earlier ones are listed in claude_sessions.txt.
SID="$(uuidgen | tr 'A-Z' 'a-z')"
GUARD_DIR="$SUPPORT/guard"
if [ -f "$SID_FILE" ]; then
  cat "$SID_FILE" >> "$DIR/claude_sessions.txt"
  # Only the latest session is resumed with its settings (README): the earlier one's go.
  OLD_SID="$(head -1 "$SID_FILE" | tr -cd 'a-f0-9-')"
  [ -n "$OLD_SID" ] && rm -f "$GUARD_DIR/$OLD_SID.settings.json"
fi
echo "$SID" > "$SID_FILE"

# Two sessions file a call at the same time (unless "parallelFiling": false, or
# CALLREC_PARALLEL=0): the filing session does the calendar and Notion, the analysis session reads
# the transcript, audio analysis and frames and writes the summary and coaching into analysis/.
# The analysis runs once per call: a later attempt (waiting for the other Mac, a retry, the
# owner's "ask" answer) reuses what it wrote. A folder that an earlier single session already
# wrote the summary into keeps going the old way.
PARALLEL="${CALLREC_PARALLEL:-}"
if [ -z "$PARALLEL" ]; then
  PARALLEL=1; [ "$("$PY" "$HERE/cfg.py" get parallelFiling 2>/dev/null)" = false ] && PARALLEL=0
fi
ROLE=""; RUN_ANALYSIS=0
# Notes already written for this call (an earlier attempt, or kept from Redo with another AI,
# redo.py keep) are filed as they are, also with parallelFiling off.
if [ "$PARALLEL" != 0 ] || [ -f "$DIR/analysis/done.json" ]; then
  if [ -f "$DIR/analysis/done.json" ]; then ROLE=filing
  elif [ -s "$DIR/summary.md" ] && [ -s "$DIR/notes.json" ]; then ROLE=""
  else ROLE=filing; RUN_ANALYSIS=1
  fi
fi

# How the owner writes email, learned again from their sent mail about once a week (email_style.py):
# in the background, for the next call's follow-up; it never holds this one up.
( "$PY" "$HERE/email_style.py" refresh >/dev/null 2>&1 & ) || true
# What the earlier calls with these people say (earlier.md), for the summary and the coaching. Best effort.
rm -f "$DIR/earlier.md"   # never one from an earlier attempt, made for other settings
"$PY" "$HERE/history.py" "$DIR" 2>&1 | tail -1 || true
# The brief shown before the call (prep.md), cut to what the notes' readers may see. Best effort.
# Only when the filing session runs beside the analysis session: a session that also writes the
# follow-up draft (one session for both) never gets it, and when the filing session had to draft it
# (the analysis session didn't finish), that draft is dropped below (PREP_WRITTEN).
rm -f "$DIR/prep.md"; PREP_WRITTEN=0
if [ "$ROLE" = filing ]; then "$PY" "$HERE/prep.py" "$DIR" 2>&1 | tail -1 || true; fi
# .prep-given stays: a later run (one session, after this one was cut short) may still find this
# run's draft, or a page with the brief on it, so no follow-up draft of this call stands without
# the analysis session's.
if [ -f "$DIR/prep.md" ]; then PREP_WRITTEN=1; touch "$DIR/.prep-given"; fi
[ -f "$DIR/.prep-given" ] && PREP_WRITTEN=1

PROMPT="$("$PY" "$HERE/build_prompt.py" "$HERE/prompt.md" "$DIR" $ROLE)"; prc=$?
if [ $prc -eq 3 ]; then echo "nowhere to file calls set up yet (Notion or another destination); holding the call until there is"; exit "$EXIT_NEEDS_SETUP"; fi
if [ -z "$PROMPT" ]; then echo "could not build the Claude prompt (bad meta.json or config.json?)"; exit "$EXIT_BROKEN_SETUP"; fi
# Looked at again just before the sessions: the owner may have rejoined while this call was transcribed.
if "$PY" "$HERE/merge_parts.py" waits "$DIR"; then echo "a later part of this call is being recorded now; filed together with it"; exit "$EXIT_CONTINUED"; fi
# Filed before it got a new part: that page goes to the Notion trash first, so the call ends up on
# one page (never two), once this run is known to file it. Not done, the page is listed on Home to
# delete by hand and the call is filed anyway.
if [ -f "$DIR/.superseded-page" ]; then
  "$PY" "$HERE/merge_parts.py" retire "$DIR" || exit "$EXIT_FAILED"
fi
if [ $RUN_ANALYSIS = 1 ]; then
  APROMPT="$("$PY" "$HERE/build_prompt.py" "$HERE/prompt.md" "$DIR" analysis)"
  if [ -z "$APROMPT" ]; then echo "could not build the analysis prompt; one session does it all"; ROLE=""; RUN_ANALYSIS=0
    rm -f "$DIR/prep.md"; PREP_WRITTEN=0   # that session drafts the follow-up: no brief for it
    PROMPT="$("$PY" "$HERE/build_prompt.py" "$HERE/prompt.md" "$DIR")"; fi
fi

# What the sessions may do is decided here, not by the model (session_settings.py). The transcript
# and frames are untrusted (a guest controls what is said and shown), so each session gets exactly
# the tools its job needs.
# The filing session: read and write files in this call folder (it also runs from inside it),
# except the control files the app and this script act on, the analysis session's analysis/
# folder, and anything Claude Code would load as configuration; Notion fetch/query/search/create/
# update/delete; calendar reads; and any read-only lookup tools the owner listed in extraTools. No
# shell, web, or other tools.
# Every Notion write goes through notion_guard.py, which allows: creating pages only in the
# databases this call may be filed in (the scope file below); changing pages this session
# created, and on other pages that sit directly in those databases (another Mac's page for the
# same call, a meeting note) only adding or partial edits, never a whole-page replace; no images or
# embeds pointing outside Notion; trashing only the one page this session created (which the owner
# approved for the losing Mac when both Macs claim the same call at once). Reading is not limited:
# the session can fetch and search anything the owner's Notion login can see.
# The analysis session: only the file tools (--tools), no MCP servers at all (--strict-mcp-config
# with none, so no Notion or Calendar connector), read the call folder, write only analysis/.
# Only this project's settings apply, so the Mac's own Claude Code settings can't widen either.
# The filing session's settings file is kept for resuming it (until the next attempt, or 30 days);
# the analysis session's goes when the run ends. Each names the call folder.
mkdir -p "$GUARD_DIR"; chmod 700 "$GUARD_DIR"
find "$GUARD_DIR" -name '*.settings.json' -type f -mtime +30 -exec rm -f {} + 2>/dev/null
export CALLREC_GUARD_FILE="$GUARD_DIR/$SID.pages.json"
export CALLREC_VOICE_FILE="$GUARD_DIR/$SID.voices.json"   # teammates' prints the guard read from team-database pages
export CALLREC_SCOPE_FILE="$GUARD_DIR/$SID.scope.json"     # where this call may be filed, and this Mac's voice lines
# session_wait.py holds the filing session's read of an analysis/ file the analysis session hasn't
# written yet; this says whether the analysis session is still running ("running <start>" / "ended <rc>").
export CALLREC_CALL_DIR="$DIR"
unset CALLREC_SEARCH_TOPICS   # the brief's own company words (search_guard.py): never for these sessions
export CALLREC_ANALYSIS_STATE="$GUARD_DIR/$SID.analysis.state"
# The owner's LinkedIn connections export, if set: session_wait.py writes only the rows matching the
# attendees to linkedin-matches.json for the analysis session (no session reads the export).
export CALLREC_CONNECTIONS="$(cd "$HERE" && "$PY" -c 'import build_prompt, cfg; print(build_prompt.connections_file(cfg.load()))' 2>/dev/null || true)"
SETTINGS="$GUARD_DIR/$SID.settings.json"
"$PY" "$HERE/session_settings.py" settings "$DIR" "$PY" "$HERE/notion_guard.py" > "$SETTINGS" || { echo "could not write session settings"; exit "$EXIT_BROKEN_SETUP"; }
chmod 600 "$SETTINGS"
"$PY" "$HERE/session_settings.py" scope "$DIR" > "$CALLREC_SCOPE_FILE" || { echo "could not write the session's Notion scope"; exit "$EXIT_BROKEN_SETUP"; }
chmod 600 "$CALLREC_SCOPE_FILE"
if [ $RUN_ANALYSIS = 1 ]; then
  ASID="$(uuidgen | tr 'A-Z' 'a-z')"
  ASETTINGS="$GUARD_DIR/$ASID.settings.json"
  "$PY" "$HERE/session_settings.py" analysis "$DIR" "$PY" > "$ASETTINGS" || { echo "could not write the analysis session's settings"; exit "$EXIT_BROKEN_SETUP"; }
  chmod 600 "$ASETTINGS"
  # Read, Write, Edit, Glob, Grep, and WebSearch when "webLookup" is on (search_guard.py checks each query).
  ATOOLS="$("$PY" "$HERE/session_settings.py" analysis-tools 2>/dev/null || echo "Read,Write,Edit,Glob,Grep")"
fi
FPID=""; APID=""
# How often the loops below look: once a second (CALLREC_FAST_POLL=1, for the tests: ten times a second).
TICK=1; TICKS=1; [ "${CALLREC_FAST_POLL:-}" = 1 ] && { TICK=0.1; TICKS=10; }
# Stop whatever session is still running (TERM, then KILL after `grace` seconds).
stop_sessions() {
  local grace="${1:-15}" p i
  for p in $FPID $APID; do kill -TERM "$p" 2>/dev/null; done
  for (( i = 0; i < grace * TICKS; i++ )); do
    local alive=0; for p in $FPID $APID; do kill -0 "$p" 2>/dev/null && alive=1; done
    [ $alive = 0 ] && return 0
    sleep "$TICK"
  done
  for p in $FPID $APID; do kill -KILL "$p" 2>/dev/null; done
}
# A try that didn't file the call may leave a Notion page it made and didn't trash. Its id (and the
# database it was made in) is added to .pages-left.json in the call folder, and a line in this log
# names the page's link and says it can be deleted in Notion. That is all: nothing reads the file
# to let a later session do anything, the next try starts without the page, and a later filing is
# not held up by it. Once the call is filed the file keeps only the pages still left (never the
# filed page) for the app to show, and goes when there is none. Runs once per try, from the
# guard's record, so before the EXIT trap removes that record (a killed try notes its pages too).
LEFT_NOTED=0
note_left() {
  [ $LEFT_NOTED = 1 ] && return 0
  LEFT_NOTED=1
  LEFT="$("$PY" "$HERE/session_settings.py" keep-left "$DIR" 2>/dev/null || true)"
  [ -n "$LEFT" ] && echo "$LEFT"
  return 0
}
finish() {
  trap '' TERM HUP INT   # a second signal must not cut the cleanup short
  stop_sessions 3
  note_left
  rm -f "$DIR/prep.md" "$DIR"/prep.md.tmp*   # the brief: only for this run's filing session
  rm -f "$LOCK/owner"; rmdir "$LOCK" 2>/dev/null; rm -f "$CALLREC_GUARD_FILE" "$CALLREC_GUARD_FILE".tmp* "$CALLREC_GUARD_FILE.lock" "$CALLREC_VOICE_FILE" "$CALLREC_VOICE_FILE".tmp* "$CALLREC_SCOPE_FILE" "$CALLREC_ANALYSIS_STATE" "$CALLREC_ANALYSIS_STATE.searches"
  if [ -n "${ASETTINGS:-}" ]; then rm -f "$ASETTINGS"; fi
  ended "$RUN_EXIT"
}
trap 'RUN_EXIT=$?; finish' EXIT
trap 'exit 143' TERM HUP INT   # the EXIT trap stops the sessions: none is left behind

# Run from inside the call folder: Claude Code lets a session read its working folder freely,
# so this keeps other calls out of reach. Resume it from here too (see README).
cd "$DIR" || exit "$EXIT_NO_FOLDER"

# Several Macs file into the same database: the same call reaches each of them at about the same
# time. On its first attempt this Mac steps back for a few minutes per Mac with a lower number
# (cfg.py), so the first claim is usually there before it looks. It hands the call back to the
# app (exit 20) instead of sleeping, so later calls are not held up behind it.
# A call that can't go to Notion at all (every type stays on this Mac or goes only to a folder or
# webhook: the scope file names no database) has nobody to wait for.
if [ ! -f "$DIR/.claude_started" ] && [ ! -f "$DIR/.was-waiting" ] && [ ! -f "$DIR/.deferred" ] \
   && ! "$PY" -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("destinations") == [] else 1)' "$CALLREC_SCOPE_FILE" 2>/dev/null; then
  DELAY="$("$PY" "$HERE/cfg.py" delay "$DIR" 2>/dev/null || echo 0)"
  if [ "${DELAY:-0}" -gt 0 ]; then
    echo "$DELAY" > "$DIR/.deferred"; echo "giving other Macs ${DELAY}s to claim this call first"; exit "$EXIT_DEFERRED"
  fi
fi
if [ -f "$DIR/.was-waiting" ]; then
  PROMPT="$PROMPT

NOTE: the last attempt stopped at Waiting (the other Mac was still writing this call's page) and already wrote summary.md and feedback.md. Do step 4's lookup FIRST, before reading the transcript or frames: if the other Mac's page is now finished, go straight to Duplicate (copy their Summary and feedback, no need to re-read frames); if it is still being written, write waiting.json again and stop; only if they gave up, take it over and do the full work."
elif [ -f "$DIR/.claude_started" ]; then
  # An earlier attempt ran: it may already have claimed or filled a Notion page for this call.
  PROMPT="$PROMPT

NOTE: an earlier attempt for this same call folder already ran and did not finish (a crash, a lost connection, or it was waiting on the other Mac). Files it wrote in the folder may be there; reuse what is still right. In Notion, step 4's lookup finds any page it claimed (its ID line names this folder): carry on with that page instead of creating another."
fi
if [ $RUN_ANALYSIS = 1 ] && [ -d "$DIR/analysis" ] && [ -n "$(ls -A "$DIR/analysis" 2>/dev/null)" ]; then
  APROMPT="$APROMPT

NOTE: an earlier analysis session for this call stopped before writing analysis/done.json. Files it wrote in analysis/ may be there; reuse what is complete and right."
fi
# Claude Code (and Codex: .codex, AGENTS.md) loads these from its working folder as settings, servers or instructions. The
# sessions can't write them (session_settings.py), and none belongs in a call folder: anything
# there was planted, so it goes before every launch. In any case (claude.md, Agents.MD): a Mac's
# disk usually ignores case, so Claude Code opening CLAUDE.md gets claude.md. At any depth too:
# Claude Code also loads CLAUDE.md from a subfolder it reads in.
# planted: prints each one's path; planted rm: removes them.
planted() {
  local f
  find "$DIR" -mindepth 1 \( -iname .claude -o -iname .mcp.json -o -iname 'claude*.md' -o -iname .codex \
    -o -iname 'agents*.md' -o -iname .agents \) -prune -print 2>/dev/null |
  while IFS= read -r f; do
    if [ "${1:-}" = rm ]; then echo "removing ${f#"$DIR"/} from the call folder (Claude Code would load it)"; rm -rf "$f"
    else echo "$f"; fi
  done
}
planted rm
if [ -n "$(planted)" ]; then
  echo "could not remove Claude Code configuration from the call folder; not starting claude"; exit "$EXIT_BROKEN_SETUP"
fi
if [ -L "$DIR/analysis" ] || { [ -e "$DIR/analysis" ] && [ ! -d "$DIR/analysis" ]; }; then rm -f "$DIR/analysis"; fi
touch "$DIR/.claude_started"
rm -f "$DIR/result.json" "$DIR/waiting.json" "$DIR/ask.json" "$DIR/.was-waiting" "$DIR/.other-mac.json" "$DIR/personal.json"   # this attempt writes its own outcome
# The owner asked to leave personal remarks out: the notes an earlier attempt kept hold them, so this
# attempt's session must write them again (build_prompt.personal_left_out), never copied from analysis/.
LEFT_OUT=0
if [ "$(head -c 10 "$DIR/.personal-decision" 2>/dev/null)" = omit ]; then
  LEFT_OUT=1; rm -f "$DIR/summary.md" "$DIR/notes.json" "$DIR/feedback.md" "$DIR/moments.json"
fi
rm -f "$DIR/call.json"   # the filing session writes it again (the guard reads it; the analysis session may not)
# A link at a name the filing session writes (session_settings.FILING_WRITES; the four above are
# gone already) would be followed to wherever it points: the recorder never makes one.
for f in speakers.json summary.md feedback.md notes.json moments.json followup.json keyframes.json; do
  if [ -L "$DIR/$f" ]; then echo "removing the link $f from the call folder"; rm -f "$DIR/$f"; fi
done

# Both sessions start now. A hung run (stalled connector, network) would block every later
# call: after 45 min both are stopped and the normal retry takes over.
T0=$(date +%s)
LIMIT="${CALLREC_CLAUDE_LIMIT:-2700}"
if [ $RUN_ANALYSIS = 1 ]; then
  mkdir -p "$DIR/analysis"
  echo "$ASID" > "$DIR/analysis_session_id"
  echo "running $T0" > "$CALLREC_ANALYSIS_STATE"
  step "analysis session $ASID started"
  CALLREC_ROLE=analysis ENABLE_CLAUDEAI_MCP_SERVERS=false "$CLAUDE" --session-id "$ASID" -p "$APROMPT" \
    --output-format json \
    --settings "$ASETTINGS" --setting-sources project \
    --tools "$ATOOLS" --strict-mcp-config --mcp-config '{"mcpServers":{}}' \
    --max-turns 120 \
    < /dev/null > "$DIR/analysis_output.json" 2> "$DIR/.analysis_stderr" &
  APID=$!
else
  echo "ended skipped" > "$CALLREC_ANALYSIS_STATE"
fi
# The filing session's work is calendar and Notion, and copying in what the analysis session wrote:
# a lighter model does it ("filingModel", Sonnet by default). The analysis session, and a single
# session that does everything (ROLE empty), keep the owner's default model.
FMODEL=()
if [ "$ROLE" = filing ]; then
  m="$("$PY" "$HERE/cfg.py" filing-model 2>/dev/null || echo sonnet)"
  [ -n "$m" ] && FMODEL=(--model "$m")
fi
step "filing session${ROLE:+ ($ROLE)} starting: $(basename "$CLAUDE")${FMODEL[1]:+, model ${FMODEL[1]}}"
CALLREC_ROLE=filing "$CLAUDE" --session-id "$SID" -p "$PROMPT" ${FMODEL[@]+"${FMODEL[@]}"} \
  --output-format json \
  --settings "$SETTINGS" --setting-sources project \
  --tools "$("$PY" "$HERE/session_settings.py" filing-tools 2>/dev/null || echo "Read,Write,Edit,Glob,Grep,ToolSearch")" \
  --max-turns 120 \
  < /dev/null > "$DIR/claude_output.json" 2> "$DIR/.claude_stderr" &
FPID=$!

rc=""; arc=""; stopped=""
while :; do
  if [ -n "$FPID" ] && ! kill -0 "$FPID" 2>/dev/null; then
    wait "$FPID"; rc=$?; FPID=""; echo "filing session ended after $(( $(date +%s) - T0 ))s"
  fi
  if [ -n "$APID" ] && ! kill -0 "$APID" 2>/dev/null; then
    wait "$APID"; arc=$?; APID=""; echo "ended $arc" > "$CALLREC_ANALYSIS_STATE"; echo "analysis session ended ($arc) after $(( $(date +%s) - T0 ))s"
  fi
  [ -z "$FPID" ] && [ -z "$APID" ] && break
  # The call was empty: the analysis has nothing to add.
  if [ -z "$FPID" ] && [ -n "$APID" ] && [ -z "$stopped" ] && [ -s "$DIR/result.json" ] && \
     "$PY" -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("call_type") == "empty" else 1)' "$DIR/result.json" 2>/dev/null; then
    echo "empty call: stopping the analysis session"; stopped=1; stop_sessions 15
  fi
  if [ -z "$stopped" ] && [ $(( $(date +%s) - T0 )) -ge "$LIMIT" ]; then
    echo "claude ran $(( LIMIT / 60 )) min; stopping it" | tee -a "$DIR/.claude_stderr" >> "$DIR/.analysis_stderr"
    stopped=1; stop_sessions 15
  fi
  sleep "$TICK"
done
[ -f "$DIR/.analysis_stderr" ] && { echo "--- analysis session:"; cat "$DIR/.analysis_stderr"; echo "--- filing session:"; }
cat "$DIR/.claude_stderr"
# The tokens both sessions used, for the call's count on Home and the review page (usage.py).
[ $RUN_ANALYSIS = 1 ] && { "$PY" "$HERE/usage.py" add "$DIR" analysis "$DIR/analysis_output.json" "$CLAUDE" || true; }
"$PY" "$HERE/usage.py" add "$DIR" filing "$DIR/claude_output.json" "$CLAUDE" || true

# The analysis session's files go into the call folder, unless the filing session wrote its own
# (a duplicate copies the other Mac's page; a failed analysis is done by the filing session).
# followup.json is the other way round: once the analysis finished, only its draft stands, and the
# filing session's is always dropped. The draft goes to the guests, and only the analysis session
# has no Notion, calendar or lookup tools whose findings could end up in it. (Not even for a
# duplicate: nothing the filing session can't write itself tells a real one apart, and the draft
# is optional.) It is dropped too when the analysis session ended by itself (exit 0) without
# finishing, as what the call says could make it do: then the filing session did the analysis's
# part, but not the draft. (With one session for both, parallelFiling off, its draft stands.)
# Always leave out (personalCheck "omit"): the session listed the remarks it left out (personal.json),
# so the analysis session's notes, which still hold them, are never copied in either.
if "$PY" -I -c 'import json,sys; v=json.load(open(sys.argv[1])); sys.exit(0 if isinstance(v,list) and any(isinstance(x,dict) and str(x.get("quote","")).strip() for x in v) else 1)' "$DIR/personal.json" 2>/dev/null; then
  LEFT_OUT=1
fi
if [ "$LEFT_OUT" = 1 ] && [ -s "$DIR/result.json" ]; then
  for f in summary.md notes.json feedback.md moments.json; do
    if [ ! -e "$DIR/$f" ] && [ -e "$DIR/analysis/$f" ]; then
      # Not written again without the remarks: never filed with the remarks, nor without notes.
      echo "personal remarks were to be left out, but the session didn't write $f again"; exit "$EXIT_FAILED"
    fi
  done
fi
if [ -f "$DIR/analysis/done.json" ] && [ ! -L "$DIR/analysis" ]; then
  rm -f "$DIR/followup.json"
  for f in speakers.json summary.md feedback.md notes.json moments.json followup.json keyframes.json; do
    s="$DIR/analysis/$f"; t="$DIR/$f"
    case "$LEFT_OUT:$f" in 1:summary.md|1:feedback.md|1:notes.json|1:moments.json) continue;; esac
    if [ -f "$s" ] && [ ! -L "$s" ] && [ ! -e "$t" ] && [ ! -L "$t" ]; then
      cp "$s" "$t.copying" && mv -f "$t.copying" "$t" && echo "copied analysis/$f"
    fi
  done
elif { [ "$arc" = 0 ] || [ "$PREP_WRITTEN" = 1 ]; } && { [ -e "$DIR/followup.json" ] || [ -L "$DIR/followup.json" ]; }; then
  # PREP_WRITTEN: the filing session had the owner's brief (prep.md), which never goes into a draft to the guests.
  rm -f "$DIR/followup.json"; echo "the analysis session stopped without finishing: no follow-up draft"
fi

# The key screenshots the session chose (keyframes.json), at full size in keyframes/ for the other
# destinations (the Notion upload made its own as it went). Best effort: never holds up filing.
step "key screenshots"
"$PY" "$HERE/keyframes.py" "$DIR" 2>&1 | tail -1 || true

# Signed out (headless runs can't log in): flag it so the app tells the owner what to run.
rm -f "$DIR/.auth-error"
# ai.py signed-out: the same words every other part of the pipeline reads as signed out.
if [ "${rc:-1}" -ne 0 ] && "$PY" "$HERE/ai.py" signed-out "$DIR/.claude_stderr" "$DIR/claude_output.json" 2>/dev/null; then
  touch "$DIR/.auth-error"
fi
# The sign-in end date warning, kept where the app can show it.
W="$(cat "$DIR/.claude_stderr" "$DIR/.analysis_stderr" 2>/dev/null | grep "this sign-in ends" | head -1 || true)"
if [ -n "$W" ]; then echo "$W" > "$SUPPORT/claude-signin-warning.txt"; else rm -f "$SUPPORT/claude-signin-warning.txt"; fi
rm -f "$DIR/.claude_stderr" "$DIR/.analysis_stderr"
echo "claude exited $rc${arc:+ (analysis $arc)} after $(( $(date +%s) - T0 ))s"
"$PY" "$HERE/cfg.py" learn "$DIR" 2>/dev/null || true   # other Macs seen in the database
{ "$PY" "$HERE/speakers.py" learn "$CALLREC_VOICE_FILE" 2>&1 | tail -5 || true; }   # runs with no file too: marks the refresh as done   # teammates' signed voice prints the guard read from team-database pages

# A session that stops to wait or to ask has filed nothing. A Notion page it made and didn't trash
# would stay behind, in whichever database, with nothing checking where: a failed try. The page is
# noted for the owner (note_left above); the next try starts without it.
if [ ! -s "$DIR/result.json" ] && { [ -s "$DIR/waiting.json" ] || [ -s "$DIR/ask.json" ]; }; then
  if [ -n "$("$PY" "$HERE/session_settings.py" pages-left 2>/dev/null || true)" ]; then
    echo "the session stopped to wait or to ask, but left a Notion page it made"
    note_left
    rm -f "$DIR/waiting.json" "$DIR/ask.json"; exit "$EXIT_FAILED"
  fi
fi
# Asking where the call goes after writing on a page it didn't make (another Mac's, a meeting
# note): this call's notes are already in a database, whatever the owner answers. A failed try.
# Waiting is different: the session rightly adds its "Also recorded" line to the other Mac's page.
if [ ! -s "$DIR/result.json" ] && [ -s "$DIR/ask.json" ]; then
  CHANGED="$("$PY" "$HERE/session_settings.py" pages-changed 2>/dev/null || true)"
  if [ -n "$CHANGED" ]; then
    echo "the session stopped to ask where the call goes, but had already written on a Notion page ($CHANGED)"
    rm -f "$DIR/ask.json"; exit "$EXIT_FAILED"
  fi
fi
# The other Mac is still writing this call's page: check again later (not a failure).
if [ ! -s "$DIR/result.json" ] && [ -s "$DIR/waiting.json" ]; then
  echo "waiting for the other Mac: $(cat "$DIR/waiting.json")"; mv -f "$DIR/waiting.json" "$DIR/.other-mac.json"; touch "$DIR/.was-waiting"; exit "$EXIT_WAITING_OTHER_MAC"
fi
# The owner decides where this one goes ("ask"): the app asks, then runs it again with the answer.
if [ ! -s "$DIR/result.json" ] && [ -s "$DIR/ask.json" ]; then
  # A personal-remarks question (ask.json "personal") is new after a Team/Private or type answer:
  # asked unless the owner answered that one already (.personal-decision).
  # The same test as the app's (PersonalRemarks.list): a row with a quote.
  if [ ! -e "$DIR/.personal-decision" ] && "$PY" -I -c 'import json,sys; v=json.load(open(sys.argv[1])).get("personal"); sys.exit(0 if isinstance(v,list) and any(isinstance(x,dict) and isinstance(x.get("quote"),str) and x["quote"].strip() for x in v) else 1)' "$DIR/ask.json" 2>/dev/null; then
    :
  elif [ -e "$DIR/.share-decision" ] || "$PY" "$HERE/refile.py" answered "$DIR"; then
    # The owner already answered: asking again is not an outcome (a failed try, retried).
    echo "asked again after the owner's answer: $(head -c 300 "$DIR/ask.json")"; rm -f "$DIR/ask.json"; exit "$EXIT_FAILED"
  fi
  rm -f "$DIR/.guess-place"   # older versions kept the guessed type's place here; the app now asks refile.py when it shows the card
  echo "asking the owner where to file it: $(cat "$DIR/ask.json")"; exit "$EXIT_ASKING"
fi
# Done only if it was filed with a Notion link (or rightly not filed: empty / personal, or kept on
# this Mac because that is where the settings send its type: session_settings.py result). A session
# that says "local" for a call the settings send to Notion has not filed it. Anything else is retried.
if [ -s "$DIR/result.json" ] && "$PY" "$HERE/session_settings.py" result "$DIR"; then
  # Owed before it is filed: a run killed between the two lines below would otherwise leave a
  # filed call that no later run delivers. deliver.py removes the mark when nothing is owed.
  if "$PY" "$HERE/deliver.py" owed 2>/dev/null; then touch "$DIR/.deliver-pending"; fi
  # The page this session created or claimed, from the guard's own record: what a later change of
  # type (refile.py) may move, never what result.json alone says.
  "$PY" "$HERE/refile.py" record "$DIR" "$CALLREC_GUARD_FILE" || echo "could not record the call's page"
  # Filed: the page the call is filed on is not a left one. Any other page this session made and
  # didn't trash is noted like a failed try's (before filed-left, which then counts it), marked as
  # an extra page of a filed call. keep-left notes nothing when it can't tell which page the call
  # is filed on (no page id in result.json's link or .notion-page: kept on this Mac, not filed, or
  # a link it can't read): the call's own page would be noted as an extra one.
  LEFT_NOTED=1
  LEFT="$("$PY" "$HERE/session_settings.py" keep-left "$DIR" --filed 2>/dev/null || true)"
  [ -n "$LEFT" ] && echo "$LEFT"
  # Pages earlier tries left stay noted (the app shows them on Home); the page the call is now
  # filed on, if it was one of them, is dropped from the note. With none left the file goes.
  "$PY" "$HERE/session_settings.py" filed-left "$DIR" || echo "could not update the note of pages left by earlier tries"
  touch "$DIR/.filed"
  # Filed by hand while it was kept only for a rejoin (.short): a call like any other now, not
  # one the app deletes for being short.
  rm -f "$DIR/.short"
  echo "filed: $(cat "$DIR/result.json")"
  # Only now, with the call filed and the analysis files copied: the voices the filing named
  # (speakers.json) can teach this Mac those voices, and the owner's print is made from the mic
  # when there is none (both only after two calls agree). Never blocks or fails the call.
  { "$PY" "$HERE/speakers.py" learn-call "$DIR" 2>&1 | tail -5 || true; }
  # Then the names go into transcript.md itself (transcript.json keeps the labels learning read):
  # a call kept on this Mac has no page that shows them. Best effort.
  "$PY" "$HERE/deliver.py" name-transcript "$DIR" || echo "could not write the names into transcript.md"
  # The owner's other destinations (deliver.py: a notes folder, a webhook), from the files just
  # written. The call is filed either way; one that fails is sent again later (exit 21: the app
  # runs this script again, which then only delivers).
  "$PY" "$HERE/deliver.py" "$DIR" || { touch "$DIR/.deliver-pending"; exit "$EXIT_DELIVERY_FAILED"; }   # marked even if it crashed
  exit "$EXIT_FILED"
fi
[ -s "$DIR/result.json" ] && echo "result.json does not say the call was filed where its type goes: $(head -c 600 "$DIR/result.json")"
[ -s "$DIR/result.json" ] || echo "Claude finished without writing result.json"
note_left   # a page this try made and didn't trash
rm -f "$DIR/result.json"   # refused: nothing may read it later as this call's outcome (the log has it)
exit "$EXIT_FAILED"
