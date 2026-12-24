#!/bin/bash
# Remove Call Recorder from this Mac: the app, both LaunchAgents, the Support folder (settings,
# Whisper venv, update copy and key, the signing keychain, voice key) and the logs.
# Your recordings are kept unless you say yes when asked (and then only the app's own call folders
# go), and so are Claude Code's records of the sessions that filed them (~/.claude/projects) unless
# you say yes to that too. macOS permissions, the app's preferences and the Whisper model (in Hugging
# Face's shared cache) are not removed by this script; it prints the commands that do it.
#   --dry-run   print what would be removed, change nothing
set -uo pipefail
SUPPORT="$HOME/Library/Application Support/CallRecorder"
APP="$HOME/Applications/CallRecorder.app"
LOGS="$HOME/Library/Logs/CallRecorder"
DRY=0
case "${1:-}" in --dry-run) DRY=1 ;; "") ;; *) echo "usage: uninstall.sh [--dry-run]"; exit 2 ;; esac
run() { if [ $DRY = 1 ]; then printf 'would run:'; printf ' %q' "$@"; echo; else "$@"; fi; }

# This script may live inside the Support folder it deletes (the update copy): run from a temporary copy.
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${CALLREC_UNINSTALL_TMP:-}" ] || [ "$HERE" != "$CALLREC_UNINSTALL_TMP" ]; then
  TMP="$(cd "$(mktemp -d)" && pwd)" || exit 1
  cp "$0" "$TMP/uninstall.sh" || exit 1
  cp "$HERE/updater-lib.sh" "$TMP/" 2>/dev/null
  CALLREC_UNINSTALL_TMP="$TMP" exec /bin/bash "$TMP/uninstall.sh" "$@"
fi
LOCK="$SUPPORT/updater/lock"; LOCKED=0
trap '[ $LOCKED = 1 ] && callrec_unlock "$LOCK"; rm -rf "$CALLREC_UNINSTALL_TMP"' EXIT
# shellcheck source=updater-lib.sh
[ -f "$HERE/updater-lib.sh" ] && . "$HERE/updater-lib.sh"
# Bundle id and LaunchAgent label: CALLREC_ID in updater-lib.sh (without it, as the installed app names it).
LABEL="${CALLREC_ID:-$(/usr/bin/plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist" 2>/dev/null || true)}"

# One run at a time with the updater and the installer: an update that is building right now would
# put the app back after it was removed. (Nothing to wait for when Call Recorder isn't installed.)
if [ $DRY = 0 ] && [ -d "$SUPPORT" ] && declare -F callrec_lock >/dev/null; then
  callrec_lock "$LOCK" || { echo "An update or install of Call Recorder is running right now. Nothing removed; try again in a few minutes."; exit 1; }
  LOCKED=1
fi

# Where the recordings are (the app reports its folder in state.json).
# macOS 15's plutil writes its errors to stdout, so only a path counts as an answer.
REC="$(/usr/bin/plutil -extract recordings.0 raw "$SUPPORT/state.json" 2>/dev/null)" || REC=""
[[ "$REC" == /* && -f "$SUPPORT/state.json" ]] || REC="$HOME/CallRecordings"

# Claude Code keeps a record of each session it runs (what it read, the transcript among it) in
# ~/.claude/projects/<the folder it ran in, with every other character than a letter or digit as ->.
# Call Recorder's sessions run in a call folder or in the Support folder; their records outlive both.
# (Codex runs are --ephemeral: it keeps none.) Listed now, while the call folders are still there.
claude_dir() { printf '%s\n' "$HOME/.claude/projects/$(printf %s "$1" | sed 's/[^A-Za-z0-9]/-/g')"; }
SESSIONS="$( {
  claude_dir "$SUPPORT"
  if [ -d "$REC" ] && declare -F callrec_call_folders >/dev/null; then
    callrec_call_folders "$REC" | while IFS= read -r d; do claude_dir "$d"; done
  fi
} | while IFS= read -r p; do for x in "$p" "$p"-*; do [ -d "$x" ] && [ ! -L "$x" ] && echo "$x"; done; done | sort -u )"
NSESS="$(printf '%s' "$SESSIONS" | grep -c . || true)"

if [ $DRY = 0 ] && declare -F callrec_idle >/dev/null && ! callrec_idle "$SUPPORT"; then
  read -r -p "Call Recorder is recording or filing a call. Stop it and uninstall anyway? [y/N] " yn
  case "${yn:-}" in y*|Y*) ;; *) echo "Nothing removed."; exit 1 ;; esac
fi

# Agents left under an id the app had before (a Mac that never finished moving to today's) go too.
OLD_APP=""; OLD_UPD=""
if declare -F callrec_old_agents >/dev/null; then OLD_UPD="$(callrec_old_agents updater)"; OLD_APP="$(callrec_old_agents app)"; fi
for l in ${LABEL:+"$LABEL.updater"} $OLD_UPD ${LABEL:+"$LABEL"} $OLD_APP; do
  run launchctl bootout "gui/$(id -u)/$l" 2>/dev/null
  run rm -f "$HOME/Library/LaunchAgents/$l.plist"
done
run rm -rf "$APP" "$APP.new" "$APP.old"
# The signing keychain is also on macOS's keychain list while it exists: delete it properly first.
KC="$SUPPORT/signing/callrecorder.keychain-db"
[ -e "$KC" ] && run security delete-keychain "$KC"
run rm -rf "$SUPPORT" "$LOGS"

echo
[ $DRY = 1 ] && echo "(dry run: nothing was changed)"
[ $DRY = 1 ] || echo "Call Recorder is removed."
echo "To also reset the permissions you granted it (screen, microphone, contacts…), and its window's preferences:"
for l in $LABEL $OLD_APP; do echo "  tccutil reset All $l; defaults delete $l"; done
echo "The Whisper model stays in Hugging Face's cache for other apps (about 1.5 GB); to delete it too:"
echo "  rm -rf ~/.cache/huggingface/hub/models--mlx-community--whisper-large-v3-turbo"
[ -d "$HOME/CallRecorder-ideas" ] && echo "Ideas you built with Build it myself stay in ~/CallRecorder-ideas; delete that folder if you don't need them."
if [ -d "$REC" ]; then
  echo
  if [ $DRY = 1 ] || [ ! -t 0 ] || ! declare -F callrec_call_folders >/dev/null; then
    echo "Your recordings stay in $REC."
  else
    # Only the call folders the app made: anything else in that folder (it can be one you chose) stays.
    n="$(callrec_call_folders "$REC" | grep -c . || true)"
    read -r -p "Also delete your $n recorded calls in $REC (only Call Recorder's call folders; anything else there stays)? This can't be undone. Type 'delete' to delete them: " yn
    if [ "${yn:-}" = delete ]; then
      callrec_call_folders "$REC" | while IFS= read -r d; do rm -rf "$d"; done
      # The folder itself goes only when it is the app's own one, and empty now.
      [ "$REC" = "$HOME/CallRecordings" ] && rm -f "$REC/.DS_Store" && rmdir "$REC" 2>/dev/null
      if [ -d "$REC" ]; then echo "Recordings deleted; the other things in $REC are still there."; else echo "Recordings deleted."; fi
    else echo "Your recordings stay in $REC."; fi
  fi
fi

# Claude Code's own records of the sessions that filed and looked at the calls (see SESSIONS above).
if [ "$NSESS" -gt 0 ]; then
  echo
  echo "Claude Code keeps its own record of each session that filed a call (with the transcript it read):"
  echo "$NSESS folder(s) in ~/.claude/projects for Call Recorder."
  if [ $DRY = 1 ] || [ ! -t 0 ]; then
    printf '%s\n' "$SESSIONS" | sed 's/^/  /'
    [ $DRY = 1 ] || echo "They are still there; delete them by hand if you like (rm -rf each of the folders above)."
  else
    read -r -p "Delete those records too? This can't be undone. [y/N] " yn
    case "${yn:-}" in
      y*|Y*) printf '%s\n' "$SESSIONS" | while IFS= read -r x; do [ -n "$x" ] && rm -rf "$x"; done; echo "Session records deleted." ;;
      *) echo "Session records kept in ~/.claude/projects." ;;
    esac
  fi
fi
