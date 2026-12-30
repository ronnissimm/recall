#!/bin/bash
# Build Call Recorder, install it to ~/Applications, set up local Whisper, and
# start it as a login LaunchAgent. Re-run any time; it is idempotent.
#
# The app is signed with a local self-signed identity (scripts/make-signing-identity.sh), so
# the Screen Recording and Microphone permissions survive rebuilds. Only the very first
# switch from the old ad-hoc build needs them granted again.
#
# Stages, in order (each is a function below): check_same_repo, check_not_older, check_no_build, check_prereqs, sign_in, take_lock,
# setup_venv, write_config, warm_model, build_app, stop_app, swap_venv, swap_app, install_pipeline,
# start_app, setup_updater, run_doctor.
# With --update (the app is live and a call may start any time) the order is setup_venv (pip only
# adds or upgrades packages, so it runs while the app does), build_app, then stop_app's idle check,
# and only after it swap_venv, write_config and swap_app.
set -euo pipefail
APP="$HOME/Applications/CallRecorder.app"
SUPPORT="$HOME/Library/Application Support/CallRecorder"
U="$SUPPORT/updater"
LOGS="$HOME/Library/Logs/CallRecorder"
BUILD=1
OWNER=""
NOTION=""     # --notion <URL of the shared Notion database to file calls into>
PRIVATE=""    # --private-notion <URL of your own private database, for calls not for the team>
PROFILE=""    # --profile <file.json>: settings to merge into config.json (aboutUs, callTypes, ...)
AUTO=1        # keep this Mac updated from the GitHub repo (signed releases only); --no-auto-update turns it off
NOAUTO=0      # --no-auto-update was given: also remove an updater set up earlier
UPDATE=0      # --update: run by auto-update.sh, which holds the lock (no login checks, no model warm-up)
OLDER=0       # --allow-older: install this copy even though it is older than the installed version
OTHER=0       # --allow-other-repo: install this copy even though this Mac follows the repo the project moved to
DEPLOY_KEY=""
abspath() { case "$1" in /*) printf '%s\n' "$1" ;; *) printf '%s/%s\n' "$PWD" "$1" ;; esac; }
while [ $# -gt 0 ]; do
  case "$1" in
    --no-build) BUILD=0 ;;
    --owner) [ $# -ge 2 ] && [ -n "$2" ] || { echo "--owner needs your first name, e.g. --owner Dana"; exit 2; }; OWNER="$2"; shift ;;
    --team|--peer) echo "• --team is no longer needed: everyone who files into the same Notion database is a team"; [ $# -ge 2 ] && shift ;;
    --private-notion) [ $# -ge 2 ] && [ -n "$2" ] || { echo "--private-notion needs the database's URL"; exit 2; }; PRIVATE="$2"; shift ;;
    --notion) [ $# -ge 2 ] && [ -n "$2" ] || { echo "--notion needs the database's URL"; exit 2; }; NOTION="$2"; shift ;;
    --profile) [ $# -ge 2 ] && [ -f "$2" ] || { echo "--profile needs a JSON file"; exit 2; }; PROFILE="$(abspath "$2")"; shift ;;
    --auto-update) AUTO=1; NOAUTO=0 ;;
    --no-auto-update) AUTO=0; NOAUTO=1 ;;
    --deploy-key) [ $# -ge 2 ] && [ -f "$2" ] || { echo "--deploy-key needs the key file"; exit 2; }; DEPLOY_KEY="$(abspath "$2")"; AUTO=1; NOAUTO=0; shift ;;
    --update) UPDATE=1 ;;
    --allow-older) OLDER=1 ;;
    --allow-other-repo) OTHER=1 ;;
    *) echo "usage: install.sh [--owner <first name>] [--notion <team database URL>] [--private-notion <your private database URL>] [--profile <settings.json>] [--no-auto-update] [--deploy-key <file>] [--no-build] [--allow-older] [--allow-other-repo]"; exit 2 ;;
  esac
  shift
done
# Relative paths above were made absolute first, so they mean the folder you ran this from.
cd "$(dirname "$0")/.."
SRC="$(pwd)"
# shellcheck source=updater-lib.sh
. "$SRC/scripts/updater-lib.sh"
# Bundle id and LaunchAgent label: CALLREC_ID in updater-lib.sh, the one place the scripts name it.
# macOS ties the granted permissions to it, so a Mac installed under another id is asked for them
# once more; its agents and preferences are moved here (stop_app, start_app, setup_updater).
LABEL="$CALLREC_ID"
ULABEL="$LABEL.updater"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UPLIST="$HOME/Library/LaunchAgents/$ULABEL.plist"
# Updates come from the repo this copy was cloned from: a fork updates from the fork, also on a Mac
# that followed another repo before (see callrec_reset_source in setup_updater).
ORIGIN="$(git -C "$SRC" remote get-url origin 2>/dev/null || true)"
REPO_HTTPS="$(github_https "$ORIGIN")"; REPO_SSH=""   # not a GitHub clone: automatic updates can't be set up
[ -z "$REPO_HTTPS" ] || REPO_SSH="git@github.com:${REPO_HTTPS#https://github.com/}"
die() { echo "✗ $*" >&2; exit 1; }
# How to bring this copy up to date: check out the newest release, as the README's install does. (A
# clone left on a release tag is on no branch, so "git pull" can't update it.)
UPDATE_HINT="cd \"$SRC\" && git fetch -q --tags --force origin && git checkout -q \"\$(git tag -l 'release/2*' | sort | tail -1)\""

# Whatever goes wrong, put back what we changed: the keychain search list, a stopped app, the lock.
RESTORE_KC=0; RESTART_APP=0; RESTART_PLIST="$PLIST"; OLD_APP=""; PREV_ID=""; LOCKED=0; BUILT=0; PYTMP=""; ORIG_KC=(); VENV_NEW=0; OLD_VENV=0
restore_kc() { security list-keychains -d user -s "${ORIG_KC[@]}"; }
cleanup() {
  [ $RESTORE_KC = 1 ] && restore_kc
  if [ $RESTART_APP = 1 ]; then
    # bootout is asynchronous; bootstrapping too early fails with "Input/output error" (as in start_app).
    # (RESTART_PLIST: the agent that ran the app before, under its old id until start_app has written today's)
    # shellcheck disable=SC2086
    callrec_wait_unloaded "$LABEL" $OLD_APP
    for i in 1 2 3; do launchctl bootstrap "gui/$(id -u)" "$RESTART_PLIST" 2>/dev/null && break; sleep 2; done
  fi
  [ $BUILT = 1 ] && rm -rf "$APP.new"   # this run's build that was never swapped in (never another run's)
  [ $VENV_NEW = 1 ] && rm -rf "$SUPPORT/venv.new"   # the same for a new venv
  [ -z "$PYTMP" ] || rm -rf "$PYTMP"   # a Python download cut short
  [ $LOCKED = 1 ] && callrec_unlock "$U/lock"
  return 0
}
trap cleanup EXIT

# After a move to another repo (a release names it in scripts/update-source), this Mac's update copy
# follows the new repo, but a clone of the old one only ever pulls up to the release that moved:
# installing from it would put that build back (and the updater would leave it until the next release).
# Refused unless --allow-other-repo (or --allow-older).
check_same_repo() {
  local followed
  [ $UPDATE = 0 ] && [ $OLDER = 0 ] && [ $OTHER = 0 ] || return 0
  [ -d "$SUPPORT/src/.git" ] && [ -n "$(callrec_update_source "$SRC")" ] || return 0
  followed="$(callrec_follows "$SUPPORT/src")"
  [ -n "$followed" ] && ! callrec_same_repo "$followed" "$REPO_HTTPS" || return 0
  die "this project moved to $followed, and this Mac's automatic updates come from there;
  this copy ($SRC) is a clone of ${ORIGIN:-another repo}, which gets no newer versions.
  Clone the new repo and install from that:  git clone $followed  (then run its scripts/install.sh)
  (or install from this copy anyway: add --allow-other-repo)"
}

# A copy cloned long ago and never pulled is older than what automatic updates have installed since:
# installing from it would quietly put the old version back (and the updater leaves a build
# installed by hand alone until the next release). Refused unless --allow-older.
check_not_older() {
  local installed here
  [ $UPDATE = 0 ] && [ $OLDER = 0 ] || return 0
  installed="$(head -1 "$SUPPORT/version" 2>/dev/null | cut -d' ' -f1 || true)"
  here="$(git -C "$SRC" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)"
  [[ "$installed" =~ ^[0-9a-f]{40}$ ]] && [ -n "$here" ] && [ "$installed" != "$here" ] || return 0
  # Older: this copy's commit comes before the installed one (asked of either copy that knows both).
  local r both=""
  for r in "$SRC" "$SUPPORT/src"; do
    git -C "$r" cat-file -e "$installed^{commit}" 2>/dev/null && git -C "$r" cat-file -e "$here^{commit}" 2>/dev/null || continue
    if git -C "$r" merge-base --is-ancestor "$here" "$installed" 2>/dev/null; then
      die "this copy ($SRC, at ${here:0:7}) is older than the Call Recorder installed on this Mac (${installed:0:7}).
  Bring it up to date first:  $UPDATE_HINT
  (or install the older version anyway: add --allow-older)"
    fi
    git -C "$r" merge-base --is-ancestor "$installed" "$here" 2>/dev/null && return 0
    both="$r"
  done
  # Can't tell from the history (neither copy knows both commits, or they are on different histories,
  # as after a move to another repo): say so, with the dates when known; on a terminal, ask.
  local when=""
  [ -n "$both" ] && when=" (this copy's commit is from $(git -C "$both" log -1 --format=%cs "$here"), the installed one's from $(git -C "$both" log -1 --format=%cs "$installed"))"
  echo "! can't tell whether this copy ($SRC, at ${here:0:7}) is older than the Call Recorder installed on this Mac (${installed:0:7})$when.
  If it is, this puts the older version back; bring it up to date first: $UPDATE_HINT
  (--allow-older skips this check)"
  if [ -t 0 ]; then
    local yn=""
    read -r -p "Install from this copy anyway? [y/N] " yn
    case "$yn" in y*|Y*) ;; *) die "not installed; nothing was changed" ;; esac
  fi
  return 0
}

# --no-build keeps the app that is installed, but the pipeline, the What's new notes and the version
# come from this copy: from another commit, the app and its pipeline would be two versions (and the
# updater, seeing this copy's version installed, would never build that release's app). So it builds
# anyway, and says so, unless the installed app is from this very commit.
check_no_build() {
  local installed here
  [ $BUILD = 0 ] && [ $UPDATE = 0 ] && [ -d "$APP" ] || return 0
  installed="$(head -1 "$SUPPORT/version" 2>/dev/null | cut -d' ' -f1 || true)"
  here="$(git -C "$SRC" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)"
  [ -n "$here" ] && [ "$installed" = "$here" ] && return 0
  echo "• --no-build: the installed app is ${installed:+from ${installed:0:7}, }not this copy's version${here:+ (${here:0:7})}; building it anyway, so the app and its pipeline match"
  BUILD=1
}

# 0. Prerequisites (checked up front so a fresh Mac fails with a clear message).
check_prereqs() {
  [ "$(uname -m)" = "arm64" ] || die "needs an Apple-silicon Mac (local Whisper runs on the M-series GPU)"
  local MACOS SWV c p yn
  MACOS="$(sw_vers -productVersion)"; [ "${MACOS%%.*}" -ge 15 ] || die "needs macOS 15 or newer (this is $MACOS)"
  if [ $BUILD = 1 ] || [ ! -d "$APP" ]; then
    if ! command -v swift >/dev/null || ! swift --version >/dev/null 2>&1; then
      xcode-select --install 2>/dev/null || true
      die "Apple's developer tools are needed to build the app: a window to install them just opened (or run: xcode-select --install). Run this installer again when they're in."
    fi
    SWV="$(swift --version 2>&1 | sed -nE 's/.*Swift version ([0-9]+).*/\1/p' | head -1)"
    [ "${SWV:-0}" -ge 6 ] || die "needs Swift 6 (Xcode 16 or newer); found: $(swift --version 2>&1 | head -1)"
  fi
  PY3=""
  # 3.12: the pinned numpy and av need it. Only needed to make the venv: one on 3.12 or newer is enough.
  local minor=12
  "$SUPPORT/venv/bin/python" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 12) else 1)' 2>/dev/null && PY3="$SUPPORT/venv/bin/python"
  [ -n "$PY3" ] || for c in python3.14 python3.13 python3.12 /opt/homebrew/bin/python3 /Library/Frameworks/Python.framework/Versions/Current/bin/python3 /usr/local/bin/python3 python3; do
    p="$(command -v "$c" 2>/dev/null || true)"; [ -n "$p" ] || continue
    if "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, '"$minor"') else 1)' 2>/dev/null; then PY3="$p"; break; fi
  done
  # None (macOS's own is 3.9): the app gets a Python of its own, with nothing for the owner to install.
  if [ -z "$PY3" ] && own_python; then PY3="$SUPPORT/python/bin/python3.12"; fi
  # An update keeps going on the venv it has (as before 3.12 was needed) rather than stop for good.
  if [ -z "$PY3" ] && [ $UPDATE = 1 ] && "$SUPPORT/venv/bin/python" -c '' 2>/dev/null; then OLD_VENV=1; fi
  [ -n "$PY3" ] || [ $OLD_VENV = 1 ] || die "could not download Python 3.$minor, which Call Recorder needs (see the line above). Check the internet connection and run this again; or install Python yourself from python.org first"
  # The AI that writes the notes: Claude Code, or OpenAI's Codex (either is enough; with both, the
  # app's first run asks which to use).
  CLAUDE="$(command -v claude || true)"
  for c in "$HOME/.claude/local/claude" "$HOME/.local/bin/claude" /opt/homebrew/bin/claude /usr/local/bin/claude; do
    [ -n "$CLAUDE" ] && break; [ -x "$c" ] && CLAUDE="$c"
  done
  CODEX="$(command -v codex || true)"
  for c in "$HOME/.local/bin/codex" /opt/homebrew/bin/codex /usr/local/bin/codex "$HOME/.npm-global/bin/codex" "$HOME/.volta/bin/codex" "$HOME/.bun/bin/codex"; do
    [ -n "$CODEX" ] && break; [ -x "$c" ] && CODEX="$c"
  done
  if [ $UPDATE = 1 ] && [ -f "$SUPPORT/config.json" ]; then   # (launchd's PATH may not find an npm install)
    [ -n "$CLAUDE" ] || CLAUDE="$(/usr/bin/plutil -extract claudePath raw "$SUPPORT/config.json" 2>/dev/null || true)"
    [ -n "$CODEX" ] || CODEX="$(/usr/bin/plutil -extract codexPath raw "$SUPPORT/config.json" 2>/dev/null || true)"
  fi
  [ -n "$CLAUDE" ] && [ ! -x "$CLAUDE" ] && CLAUDE=""
  [ -n "$CODEX" ] && [ ! -x "$CODEX" ] && CODEX=""
  if [ -z "$CLAUDE" ] && [ -z "$CODEX" ] && [ -t 0 ]; then
    echo "Call Recorder needs an AI to write the notes: Claude Code (Anthropic) or Codex (OpenAI)."
    read -r -p "Install Claude Code [c], OpenAI's Codex [o], or neither [n]? [c] " yn
    case "$yn" in
      n*|N*) ;;
      o*|O*)
        # (OpenAI's own installer: needs neither Homebrew nor npm; it asks nothing, sign_in does that)
        curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh || true
        CODEX="$HOME/.local/bin/codex"; [ -x "$CODEX" ] || CODEX="$(command -v codex || true)" ;;
      *) curl -fsSL https://claude.ai/install.sh | bash || true
        CLAUDE="$HOME/.local/bin/claude"; [ -x "$CLAUDE" ] || CLAUDE="$(command -v claude || true)" ;;
    esac
  fi
  [ -n "$CLAUDE" ] || [ -n "$CODEX" ] || die "neither Claude Code nor Codex found: install one (https://claude.com/claude-code, or OpenAI's Codex: https://developers.openai.com/codex), sign in, then run this again"
}

# The app's own Python 3.12, for a Mac that has none new enough: the python-build-standalone build (the
# one uv installs too), pinned to one file and its hash, kept in $SUPPORT/python. 23 MB.
PY_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-aarch64-apple-darwin-install_only_stripped.tar.gz"
PY_SHA=608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255
own_python() {
  local home="$SUPPORT/python" tmp
  "$home/bin/python3.12" -c '' 2>/dev/null && return 0
  echo "• downloading Python 3.12 for Call Recorder (macOS's own is too old; yours is left alone)"
  mkdir -p "$SUPPORT"; chmod 700 "$SUPPORT"
  tmp="$(mktemp -d "$SUPPORT/python.new.XXXXXX")" || return 1
  PYTMP="$tmp"
  if ! curl -fsSL --retry 2 --connect-timeout 20 -o "$tmp/python.tar.gz" "$PY_URL"; then
    echo "! could not download Python from github.com" >&2
  elif [ "$(shasum -a 256 "$tmp/python.tar.gz" | cut -d' ' -f1)" != "$PY_SHA" ]; then
    echo "! the Python download is not the pinned file (its hash differs): not used" >&2
  elif ! tar -xzf "$tmp/python.tar.gz" -C "$tmp" || ! "$tmp/python/bin/python3.12" -c '' 2>/dev/null; then
    echo "! the downloaded Python does not run on this Mac" >&2
  else
    # (one that is there but doesn't run is of no use to a venv made from it either)
    rm -rf "$home"
    if mv "$tmp/python" "$home"; then rm -rf "$tmp"; return 0; fi
  fi
  rm -rf "$tmp"
  return 1
}

# Signing in to the AI is the one step only the owner can do, so it comes before the long ones (and
# the rest runs by itself). Skipped when nobody is at the terminal, when any AI here is signed in
# already, and when the notes are written by a model on this Mac.
sign_in() {
  local ai="" used
  [ $UPDATE = 0 ] && [ -t 0 ] || return 0
  # (plutil says "no such key" on stdout: its answer counts only when it succeeds)
  used="$(/usr/bin/plutil -extract localModel raw "$SUPPORT/config.json" 2>/dev/null)" || used=""
  [ -z "$used" ] || return 0
  used="$(/usr/bin/plutil -extract aiProvider raw "$SUPPORT/config.json" 2>/dev/null)" || used=""
  if [ -n "$CLAUDE" ] && [ "$used" != openai ]; then
    "$CLAUDE" auth status </dev/null >/dev/null 2>&1 && return 0
    ai=claude
  fi
  if [ -n "$CODEX" ] && [ "$used" != claude ]; then
    "$CODEX" login status </dev/null >/dev/null 2>&1 && return 0
    [ -n "$ai" ] || ai=codex
  fi
  case "$ai" in
    claude) echo "• sign in to Claude Code with your claude.ai account (a browser window opens):"; "$CLAUDE" auth login || true ;;
    codex) echo "• sign in to Codex with your ChatGPT account (a browser window opens):"; "$CODEX" login || true ;;
  esac
}

# One run at a time with the updater (and the uninstaller). The updater already holds this lock when it runs --update.
take_lock() {
  mkdir -p "$SUPPORT" "$HOME/Applications" "$HOME/Library/LaunchAgents" "$LOGS" "$HOME/CallRecordings" "$U"
  # Recordings, settings and logs are private to this user.
  chmod 700 "$SUPPORT" "$LOGS" "$HOME/CallRecordings" "$U"
  [ $UPDATE = 1 ] && return 0
  callrec_lock "$U/lock" || die "an automatic update is running right now; try again in a few minutes"
  LOCKED=1
}

# Stop the app, but only when no call is being recorded or filed: asks on a terminal, else returns 1.
stop_app() {
  if ! callrec_idle "$SUPPORT"; then
    [ $UPDATE = 1 ] && { echo "✗ a call started during the build; trying again later" >&2; return 1; }
    local yn=""
    [ -t 0 ] && read -r -p "Call Recorder is recording or filing a call. Stop it now to reinstall? [y/N] " yn
    case "$yn" in y*|Y*) ;; *) echo "✗ a call is being recorded or filed; run this again when it's done" >&2; return 1 ;; esac
  fi
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  # A Mac installed when the app had another id runs it from an agent under that id: stopped the
  # same way, here, so the app never runs twice. Its plist stays until start_app has written the
  # new one (a failure before that starts the app again from it).
  local l
  OLD_APP="$(callrec_old_agents app)"
  # (the id of the app installed now, when it isn't today's: also what its preferences are kept under)
  PREV_ID="$(/usr/bin/plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist" 2>/dev/null || true)"
  [[ "$PREV_ID" =~ ^[A-Za-z0-9._-]+$ ]] && [ "$PREV_ID" != "$LABEL" ] || PREV_ID=""
  for l in $OLD_APP; do
    launchctl bootout "gui/$(id -u)/$l" 2>/dev/null || true
    [ -f "$PLIST" ] || RESTART_PLIST="$HOME/Library/LaunchAgents/$l.plist"
  done
  # From here on, any failure brings the app back (old or new) instead of leaving it stopped.
  RESTART_APP=1
  if [ -n "$OLD_APP$PREV_ID" ]; then
    # shellcheck disable=SC2086
    callrec_wait_unloaded $OLD_APP
    # A copy with the old id that is still running (started by hand, or by an agent not found above)
    # would go on beside the new one, which only looks for copies with its own id: asked to quit
    # (the app saves and quits on that, and launchd doesn't restart an app that quit cleanly).
    if pgrep -xq CallRecorder; then pkill -x CallRecorder 2>/dev/null || true; for l in $(seq 1 80); do pgrep -xq CallRecorder || break; sleep 0.5; done; fi
  fi
}

# 1. Local transcription: Python venv with mlx-whisper (Apple silicon), packages pinned by hash in requirements.lock.
setup_venv() {
  # requirements.lock: every package (the ones we choose and the ones those depend on) with the
  # hash of each file, installed with --require-hashes: a package changed on PyPI since is refused.
  # pip itself comes the same way (requirements-pip.lock).
  local PY="$SUPPORT/venv/bin/python" REQ="$SRC/requirements.lock" PIPREQ="$SRC/requirements-pip.lock" STAMP="$SUPPORT/venv/.requirements.sha256" want V="$SUPPORT/venv"
  [ -f "$REQ" ] && [ -f "$PIPREQ" ] || die "requirements.lock or requirements-pip.lock is missing from $SRC"
  want="$(cat "$REQ" "$PIPREQ" | shasum -a 256 | cut -d' ' -f1)"
  pip_locked() { "$1" -m pip install -q --disable-pip-version-check --require-hashes --only-binary :all: -r "$2"; }
  # A venv whose Python no longer runs (the Python it was made from was removed or upgraded away) is
  # no use to the app either: made again from scratch, so an update repairs it instead of failing for good.
  if [ -e "$V" ] && ! "$PY" -c '' 2>/dev/null; then
    echo "! WARNING: the Whisper venv's Python does not run ($PY); making the venv again with $PY3" >&2
    rm -rf "$V"
  fi
  # The pinned packages need Python 3.12 (pip can't install them on an older one, and the venv would
  # keep running untested versions). An older venv is replaced by a new one, made next to it while the
  # app keeps using the old one, and swapped in (swap_venv) only once its packages are in and the app
  # is stopped (a transcription running now imports from the old one).
  if [ -x "$PY" ] && ! "$PY" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 12) else 1)'; then
    if [ $OLD_VENV = 1 ]; then
      # An update that could not get Python 3.12: it goes on with the old venv rather than stop updating.
      echo "! WARNING: the Whisper venv runs $("$PY" -V 2>&1), older than the 3.12 its pinned packages need, and" \
        "Python 3.12 could not be downloaded: updating anyway with the packages already there." \
        "The next update tries again." >&2
    else
      echo "• the Whisper venv's Python is older than 3.12; making a new one with $PY3"
      rm -rf "$V.new"; VENV_NEW=1
      if "$PY3" -m venv "$V.new" && pip_locked "$V.new/bin/python" "$PIPREQ" && pip_locked "$V.new/bin/python" "$REQ"; then
        echo "$want" > "$V.new/.requirements.sha256"
        return 0
      fi
      die "could not make a new Whisper venv with $PY3 (pip install --require-hashes -r requirements.lock); the old one stays, and the app keeps working on its packages"
    fi
  fi
  if [ ! -x "$PY" ]; then
    echo "• creating Whisper venv with $PY3"
    "$PY3" -m venv "$V"
    pip_locked "$PY" "$PIPREQ"
  fi
  imports_ok() { "$PY" -c "import mlx_whisper, av, PIL, numpy, speechbrain, cryptography" 2>/dev/null; }
  # Installed again only when requirements.lock changes (or a package is missing).
  if [ "$(cat "$STAMP" 2>/dev/null || true)" != "$want" ] || ! imports_ok; then
    echo "• installing the Python packages in requirements.lock (each file checked against its hash)"
    # (an older venv's pip is brought to the pinned one first; if that fails, its own pip still checks the hashes)
    pip_locked "$PY" "$PIPREQ" || true
    if pip_locked "$PY" "$REQ"; then echo "$want" > "$STAMP"
    elif imports_ok; then echo "! pip could not install requirements.lock exactly; keeping the packages already there (tried again next time)"
    else die "could not install the Python packages (pip install --require-hashes -r requirements.lock)"; fi
  fi
}

# Put the venv setup_venv made next to the old one in its place. The app is stopped by now (stop_app).
swap_venv() {
  local V="$SUPPORT/venv"
  [ $VENV_NEW = 1 ] || return 0
  rm -rf "$V.old"
  if mv "$V" "$V.old" && mv "$V.new" "$V"; then rm -rf "$V.old" "$V".old.*; VENV_NEW=0
  else [ -d "$V" ] || mv "$V.old" "$V"; die "could not put the new Whisper venv in place; the old one stays"; fi
}

# Settings: whose Mac this is, and where claude lives (launchd's PATH is minimal).
write_config() {
  notion_ok() { [[ "$1" =~ ^https://(www\.)?(notion\.so|notion\.site|app\.notion\.com)/ ]]; }
  local v
  for v in "$NOTION" "$PRIVATE"; do [ -z "$v" ] || notion_ok "$v" || die "not a Notion link: $v (in Notion: Share → Copy link)"; done
  # Where calls go is found in the welcome window (Claude searches Notion and suggests a database).
  "$SUPPORT/venv/bin/python" - "$SUPPORT/config.json" "$OWNER" "$CLAUDE" "$NOTION" "$PRIVATE" "$PROFILE" "$SRC/pipeline" "$CODEX" <<'PYEOF'
import json, os, subprocess, sys
path, owner, claude, notion, private, profile, pipeline = sys.argv[1:8]
codex = sys.argv[8] if len(sys.argv) > 8 else ""
cfg = {}
for p in (path, path.replace("config.json", "config.last-good.json")):
    try:
        cfg = json.load(open(p)); break
    except Exception:
        if os.path.exists(p):
            print(f"! {p} is not valid JSON; " + ("using the last good copy" if p == path else "starting from defaults"))
if profile:
    try:
        shared = json.load(open(profile))
    except Exception as e:
        sys.exit(f"✗ --profile {profile} is not valid JSON ({e}); settings not changed")
    if not isinstance(shared, dict):
        sys.exit(f"✗ --profile {profile} must be one JSON object of settings, like config.json "
                 f"(it is a {type(shared).__name__}); settings not changed")
    # A team's shared settings never decide whose Mac this is, where its files go or what is private,
    # and never bring anything that runs a program, gives Claude more tools, sends data somewhere or
    # deletes anything. (Keep docs/DETAILS.md → --profile in step with this list.)
    SKIP = ("ownerName", "claudePath", "codexPath", "aiProvider", "recordingsDir", "privateNotionURL", "privateNotionDatabase",
            "briefCommand", "briefTools", "extraTools", "calendarLinks", "followUpAccount", "followUpOpenIn", "destinations",
            "briefEmail", "briefNotion", "briefLinkedIn", "webLookup", "calendarConnector", "shareVoicePrint",
            "voicePrints", "linkedinConnections", "deleteVideoAfterDays", "personalCalls", "liveFeed", "liveFeedCommand",
            # which AI server reads the calls, and where Build it myself sends a change
            "localModel", "localServer", "localTaskModels", "localCloudTasks", "localVision", "feedbackRepo", "allowUntestedCodex")
    skipped = sorted(k for k in shared if k in SKIP)
    for k in skipped:
        shared.pop(k)
    sys.dont_write_bytecode = True   # (nothing written into the source copy)
    sys.path.insert(0, pipeline)
    import cfg as cfgmod
    before = set(cfgmod.check(cfg))
    cfg.update(shared)
    # The same check as `cfg.py check`: a profile that would break the settings is not merged.
    new = [p for p in cfgmod.check(cfg) if p not in before]
    if new:
        sys.exit(f"✗ --profile {profile} would leave the settings with problems; settings not changed:\n  "
                 + "\n  ".join(new))
    print("• from the profile: " + (", ".join(sorted(shared)) or "nothing"))
    if skipped:
        print("• not taken from the profile (set these on this Mac): " + ", ".join(skipped))
if owner:
    cfg["ownerName"] = owner
elif not cfg.get("ownerName"):
    full = subprocess.run(["id", "-F"], capture_output=True, text=True).stdout.strip()
    cfg["ownerName"] = (full.split() or [os.environ.get("USER", "Me")])[0]
if claude:
    cfg["claudePath"] = claude
if codex:
    cfg["codexPath"] = codex
# Which AI writes the notes, settled now so it can't change by itself later (a second one installed):
# with only one installed, that one; with both, the app's first run asks.
had_claude = isinstance(cfg.get("claudePath"), str) and cfg["claudePath"].strip()
if cfg.get("aiProvider") not in ("claude", "openai"):
    if codex and not claude and not had_claude:   # set up with Claude before: never switched unasked
        cfg["aiProvider"] = "openai"
    elif claude and not codex:
        cfg["aiProvider"] = "claude"
if notion:
    cfg["notionCallsURL"] = notion.strip()
if private:
    cfg["privateNotionURL"] = private.strip()
# Retired: who is on the team is now learned from the shared database itself.
for k in ("team", "claimDelaySeconds"):
    cfg.pop(k, None)
tmp = path + ".tmp"
json.dump(cfg, open(tmp, "w"), indent=2, sort_keys=True, ensure_ascii=False)
os.chmod(tmp, 0o600)
os.replace(tmp, path)   # the running app reads it whenever its menu opens: never half-written
ai_name = "Codex" if cfg.get("aiProvider") == "openai" else "Claude"
print(f"• owner: {cfg['ownerName']} (change with --owner); " + "; ".join(x for x in (f"claude: {claude}" if claude else "", f"codex: {codex}" if codex else "") if x))
if not cfg.get("notionCallsURL") and not cfg.get("notionCallsDatabase") and not cfg.get("privateNotionURL"):
    if not cfg.get("destinations"):
        print("• notes are kept on this Mac until you choose a place for them (Home offers one)")
elif not cfg.get("privateNotionURL") and not cfg.get("privateNotionDatabase"):
    print("• no private Notion database: calls set to \"private\" stay on this Mac (Set up with " + ai_name + " can make one)")
PYEOF
}

warm_model() {
  [ $UPDATE = 0 ] || return 0
  echo "• warming up the Whisper model (first run downloads ~1.5 GB)"
  # (at its pinned revision: pipeline/model_pins.py; -B: nothing written into the source copy)
  "$SUPPORT/venv/bin/python" -B "$SRC/pipeline/model_pins.py" warm >/dev/null
}

# 2. Build the app bundle and sign it with the local identity, next to the installed one ($APP.new).
#    Nothing the running app uses changes here.
build_app() {
  echo "• building"
  BUILT=1
  local BLOG="$LOGS/build.log" BIN="$SRC/.build/release/CallRecorder" SIGN="$SUPPORT/signing" KC k
  if ! swift build -c release > "$BLOG" 2>&1; then
    tail -30 "$BLOG"; die "build failed (full log: $BLOG)"
  fi
  [ -x "$BIN" ] || die "build produced no binary (log: $BLOG)"
  rm -rf "$APP.new"
  mkdir -p "$APP.new/Contents/MacOS" "$APP.new/Contents/Resources"
  cp "$BIN" "$APP.new/Contents/MacOS/CallRecorder"
  cp "$SRC/resources/Info.plist" "$APP.new/Contents/Info.plist"
  [ -f "$SRC/resources/AppIcon.icns" ] && cp "$SRC/resources/AppIcon.icns" "$APP.new/Contents/Resources/"
  [ -f "$SIGN/identity" ] || "$SRC/scripts/make-signing-identity.sh"
  KC="$SIGN/callrecorder.keychain-db"
  security unlock-keychain -p "$(cat "$SIGN/kcpass")" "$KC"
  # codesign only finds identities on the keychain search list: add ours for the signing,
  # and always put the user's list back exactly (paths can contain spaces).
  ORIG_KC=()
  while IFS= read -r k; do k="${k#"${k%%[![:space:]]*}"}"; k="${k%\"}"; k="${k#\"}"; [ -n "$k" ] && [ "$k" != "$KC" ] && ORIG_KC+=("$k"); done \
    < <(security list-keychains -d user)
  [ ${#ORIG_KC[@]} -gt 0 ] || ORIG_KC=("$HOME/Library/Keychains/login.keychain-db")
  RESTORE_KC=1
  security list-keychains -d user -s "${ORIG_KC[@]}" "$KC"
  codesign --force --sign "$(cat "$SIGN/identity")" --identifier "$LABEL" "$APP.new" || die "codesign failed"
  restore_kc; RESTORE_KC=0
  codesign -d -r- "$APP.new" 2>&1 | tail -1
  codesign --verify --strict "$APP.new" || die "the new app's signature does not verify"
}

# Put the built app in place. The app is stopped by now (stop_app).
swap_app() {
  rm -rf "$APP.old"; [ -d "$APP" ] && mv "$APP" "$APP.old"
  if mv "$APP.new" "$APP"; then rm -rf "$APP.old"
  else [ -d "$APP.old" ] && [ ! -d "$APP" ] && mv "$APP.old" "$APP"; die "could not put the new app in place; the previous one is back"; fi
  echo "• installed $APP"
}

# Pipeline scripts live outside the signed app so they can change without a rebuild.
# So are the "What's new" notes the app shows once after an update (whats-new/README.md), and
# Set up with Claude (it needs only the pipeline folder next to it): installed here so the app has
# it on every Mac, also one without the updater's source copy (--no-auto-update, a zip, a failed clone).
install_pipeline() {
  rsync -a --delete --exclude '__pycache__' "$SRC/pipeline/" "$SUPPORT/pipeline/"
  if [ -d "$SRC/whats-new" ]; then rsync -a --delete "$SRC/whats-new/" "$SUPPORT/whats-new/"; fi
  mkdir -p "$SUPPORT/scripts"; chmod 700 "$SUPPORT/scripts"
  local s
  for s in setup-with-claude.sh build-feature.sh; do   # (build-feature.sh: Suggest a feature → Build it myself)
    [ -f "$SRC/scripts/$s" ] || continue
    cp "$SRC/scripts/$s" "$SUPPORT/scripts/$s.new"
    chmod 700 "$SUPPORT/scripts/$s.new"
    mv -f "$SUPPORT/scripts/$s.new" "$SUPPORT/scripts/$s"   # (never half-written while it runs)
  done
}

# 3. LaunchAgent: start at login, restart if it crashes (not if you quit it from the menu).
start_app() {
  local i
  # With --no-build the app is still running: the same check before stopping it.
  [ $RESTART_APP = 1 ] || stop_app || exit 1
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/CallRecorder</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ExitTimeOut</key><integer>40</integer>
  <key>StandardOutPath</key><string>$LOGS/stdout.log</string>
  <key>StandardErrorPath</key><string>$LOGS/stderr.log</string>
</dict>
</plist>
EOF
  # The app had another id when this Mac was installed: its preferences come along, and the old
  # agent's plist goes (it was booted out in stop_app), before the app starts under the new one.
  RESTART_PLIST="$PLIST"
  for i in $OLD_APP; do rm -f "$HOME/Library/LaunchAgents/$i.plist"; done
  [ -n "$PREV_ID" ] || PREV_ID="${OLD_APP%%$'\n'*}"   # (the agent's label was the app's id)
  if [ -n "$PREV_ID" ]; then
    callrec_move_prefs "$PREV_ID" "$LABEL"
    echo "• the app's id is now $LABEL (it was $PREV_ID): macOS asks once more for Screen Recording, the Microphone," \
      "Notifications, the calendars and Contacts, as it keeps them by id. Allow them when the app asks." \
      "(To clear what it kept for the old id: tccutil reset All $PREV_ID)"
  fi
  # Which version is installed. Written before the app starts: it announces an update on start, and auto-update compares.
  if git -C "$SRC" rev-parse HEAD >/dev/null 2>&1; then
    echo "$(git -C "$SRC" rev-parse HEAD) $(git -C "$SRC" log -1 --format=%s)" > "$SUPPORT/version"
  else
    echo "unknown (installed from a copy without git history)" > "$SUPPORT/version"
  fi
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  # bootout is asynchronous; bootstrapping too early fails with "Input/output error".
  # shellcheck disable=SC2086
  callrec_wait_unloaded "$LABEL" $OLD_APP
  # The old app may still be quitting (it has ExitTimeOut seconds): launchd then refuses the new
  # agent ("Input/output error"). Keep trying, waiting for it to let go each time, for at most
  # 12 tries and about 2 minutes in all (the app is off meanwhile). Only our own bootstrap
  # succeeding counts: `launchctl print` alone also finds the old agent while it is still on its way
  # out, and nothing would start the new app once it is gone.
  local booted=0 why="" until=$((SECONDS + 120))
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if why="$(launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>&1)"; then booted=1; break; fi
    [ "$SECONDS" -lt "$until" ] || break
    sleep 2
    # shellcheck disable=SC2086
    callrec_wait_unloaded "$LABEL" $OLD_APP
  done
  # On failure, forget the version so the next update tries again.
  if [ "$booted" != 1 ] || ! launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
    rm -f "$SUPPORT/version"; echo "LaunchAgent did not load${why:+: $why}"; exit 1
  fi
  RESTART_APP=0
  echo "• LaunchAgent $LABEL loaded; menu bar icon should appear"
}

# Who may release updates to this Mac: copied from this checkout's scripts/release-signers.
pin_signers() {
  local keys="$U/allowed_signers.new"
  if ! signers_ok "$SRC/scripts/release-signers"; then
    signers_ok "$U/allowed_signers" || echo "! no scripts/release-signers in this copy: automatic updates will not install anything"
    return 0
  fi
  grep -vE '^[[:space:]]*(#|$)' "$SRC/scripts/release-signers" > "$keys"; chmod 600 "$keys"
  if signers_ok "$U/allowed_signers" && ! cmp -s "$keys" "$U/allowed_signers"; then echo "• release signers changed (from this copy's scripts/release-signers)"; fi
  mv "$keys" "$U/allowed_signers"
  echo "• updates must be signed by: $(awk '{print $3" "substr($4,1,24)"…"}' "$U/allowed_signers" | tr '\n' ' ')"
}

# The source copy the updater runs from (DIR: a fresh clone) starts at the commit this installer is
# running from, not at whatever main is now; if that commit isn't on the repo's main, at the newest
# release signed by a pinned key. Returns 1 when there is neither.
pin_source_copy() {
  local dir="$1" here c=""
  here="$(git -C "$SRC" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)"
  if [ -n "$here" ] && git -C "$dir" cat-file -e "$here^{commit}" 2>/dev/null \
     && git -C "$dir" merge-base --is-ancestor "$here" refs/remotes/origin/main; then
    c="$here"
  else
    c="$(select_release_target "$dir" "$U/allowed_signers" none 2>/dev/null || true)"
  fi
  if [ -z "$c" ]; then
    echo "! this copy's commit isn't on the repo's main, and no signed release was found there"
    return 1
  fi
  git -C "$dir" checkout -q -B main "$c"
  echo "• update copy starts at ${c:0:7}"
}

# Clones the repo ($URL) for the update copy into Support/src.new. A deploy key kept from an earlier
# install (maybe of another repo, since deleted) that is refused is not the only way in: a public repo
# needs none, so it then tries https, and drops the key when that works.
clone_update_copy() {
  local new="$SUPPORT/src.new"
  rm -rf "$new"
  echo "• cloning $URL for automatic updates"
  GIT_TERMINAL_PROMPT=0 git clone -q "$URL" "$new" && return 0
  rm -rf "$new"
  [ "$URL" = "$REPO_SSH" ] && [ -z "$DEPLOY_KEY" ] || return 1
  echo "• the deploy key kept from an earlier install was refused; trying $REPO_HTTPS"
  GIT_TERMINAL_PROMPT=0 git clone -q "$REPO_HTTPS" "$new" || { rm -rf "$new"; return 1; }
  rm -f "$U/deploy_key" "$U/known_hosts"; unset GIT_SSH_COMMAND; URL="$REPO_HTTPS"
  echo "• cloned without the key, so it is removed (give --deploy-key again if this repo needs one)"
}

# Fetches main into the kept update copy (Support/src). A deploy key kept from an earlier install
# that the repo now refuses (the repo went public and the key was removed from it) would stop every
# update: when the repo answers over https without it, the copy follows https and the key is dropped.
fetch_kept_copy() {
  local src="$SUPPORT/src"
  GIT_TERMINAL_PROMPT=0 git -C "$src" fetch -q origin '+refs/heads/main:refs/remotes/origin/main' 2>/dev/null && return 0
  [ "$URL" = "$REPO_SSH" ] && [ -z "$DEPLOY_KEY" ] || return 1
  if ! GIT_TERMINAL_PROMPT=0 git ls-remote -q "$REPO_HTTPS" refs/heads/main >/dev/null 2>&1; then
    echo "! could not fetch with the kept deploy key ($U/deploy_key), nor over https: give --deploy-key with a key the repo accepts"
    return 1
  fi
  git -C "$src" remote set-url origin "$REPO_HTTPS" || return 1
  rm -f "$U/deploy_key" "$U/known_hosts"; unset GIT_SSH_COMMAND; URL="$REPO_HTTPS"
  echo "• the deploy key kept from an earlier install was refused, and $REPO_HTTPS answers without it: the update copy now fetches over https and the key is removed (give --deploy-key again if this repo needs one)"
  GIT_TERMINAL_PROMPT=0 git -C "$src" fetch -q origin '+refs/heads/main:refs/remotes/origin/main' 2>/dev/null
}

# 5. Auto-update from GitHub: a source copy in Support/src and a LaunchAgent that checks every 3 h.
setup_updater() {
  local URL moved reason failed old
  # An updater agent under an id the app had before (see callrec_old_agents).
  old="$(callrec_old_agents updater)"
  if [ $AUTO = 0 ]; then
    # Turned off by hand: remove an updater set up earlier, so it doesn't come back at the next login.
    if [ $NOAUTO = 1 ] && [ $UPDATE = 0 ] && { [ -f "$UPLIST" ] || [ -n "$old" ] || launchctl print "gui/$(id -u)/$ULABEL" >/dev/null 2>&1; }; then
      launchctl bootout "gui/$(id -u)/$ULABEL" 2>/dev/null || true
      rm -f "$UPLIST"
      callrec_retire_old_agents updater >/dev/null
      echo "• automatic updates turned off (scripts/uninstall.sh removes everything else)"
    fi
    return 0
  fi
  if [ $UPDATE = 1 ]; then
    # An update never changes the pinned signers. It pins them only on a Mac that has none yet
    # (installed before signed releases existed: it already ran this tree unsigned).
    signers_ok "$U/allowed_signers" || pin_signers
  else
    [ -n "$REPO_HTTPS" ] || { echo "! automatic updates need a clone from GitHub (this copy's origin is '${ORIGIN:-none}'); skipping them"; return 0; }
    URL="$REPO_HTTPS"
    if [ -n "$DEPLOY_KEY" ]; then
      # A read-only key for this one repo; GitHub's host key pinned (published at docs.github.com).
      cp "$DEPLOY_KEY" "$U/deploy_key"; chmod 600 "$U/deploy_key"
      echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" > "$U/known_hosts"
    fi
    if [ -f "$U/deploy_key" ]; then
      export GIT_SSH_COMMAND="ssh -F /dev/null -i '$U/deploy_key' -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile='$U/known_hosts' -o BatchMode=yes"
      URL="$REPO_SSH"
    fi
    # Pinned only here, when you run the installer by hand; an update never changes them (SECURITY.md).
    pin_signers
    # An update copy that follows another repo (still on the old one when this is a clone of the repo
    # the project moved to, or on upstream when this is a fork) would never take this copy's releases:
    # start it afresh from this copy's repo. So does one whose commit isn't on the repo's main any more
    # (its history was rewritten): it would never update again.
    reason=""
    if moved="$(callrec_reset_source "$SUPPORT" "$REPO_HTTPS")"; then
      echo "$moved"; reason=reset
    elif [ -d "$SUPPORT/src/.git" ] && fetch_kept_copy \
       && ! git -C "$SUPPORT/src" merge-base --is-ancestor HEAD refs/remotes/origin/main 2>/dev/null; then
      echo "• the update copy isn't on the repo's main any more (history rewritten?); cloning it again"
      reason=rewritten
    fi
    if [ -n "$reason" ] || [ ! -d "$SUPPORT/src/.git" ]; then
      # Cloned beside the old copy and swapped in only when it worked: offline, or without access to
      # the repo, the Mac keeps updating as before rather than not at all.
      failed=""
      if ! clone_update_copy; then
        failed="could not clone $URL; run scripts/install.sh again when the repo can be reached (a private repo needs your GitHub login or --deploy-key: docs/DETAILS.md → Automatic updates)"
      elif ! pin_source_copy "$SUPPORT/src.new"; then
        failed="no release of $URL to start from"
      fi
      if [ -n "$failed" ]; then
        rm -rf "$SUPPORT/src.new"
        if [ -d "$SUPPORT/src/.git" ]; then
          failed="the update copy was not replaced (it still follows $(git -C "$SUPPORT/src" config --get remote.origin.url 2>/dev/null || echo 'another repo')): $failed"
        else
          failed="automatic updates are off: $failed"
        fi
        echo "! $failed"; echo "$(date '+%F %T') installed by hand: $failed" 2>/dev/null >> "$LOGS/update.log" || true
        return 0
      fi
      callrec_swap_source "$SUPPORT" "$reason" || { echo "! automatic updates are off: could not put the new update copy in place"; return 0; }
      [ "$reason" = reset ] && { echo "$(date '+%F %T') installed by hand: ${moved#• }" 2>/dev/null >> "$LOGS/update.log" || true; }
    fi
  fi
  cat > "$UPLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$ULABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$SUPPORT/src/scripts/auto-update.sh</string></array>
  <key>StartInterval</key><integer>10800</integer>
  <key>RunAtLoad</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
</dict>
</plist>
EOF
  # Loaded once; never reloaded from here, because auto-update.sh itself runs this installer.
  if ! launchctl print "gui/$(id -u)/$ULABEL" >/dev/null 2>&1; then
    # Let go of the lock first: the updater runs as soon as it loads and would skip that first check.
    # (Kept while an agent under the app's old id is still to be removed below: its run must not start meanwhile.)
    [ $LOCKED = 1 ] && [ -z "$old" ] && { callrec_unlock "$U/lock"; LOCKED=0; }
    # (retried like the app's own: bootstrap sometimes answers "Input/output error" for a moment)
    local i
    for i in 1 2 3; do launchctl bootstrap "gui/$(id -u)" "$UPLIST" 2>/dev/null && break; sleep 2; done
    if launchctl print "gui/$(id -u)/$ULABEL" >/dev/null 2>&1; then
      echo "• automatic updates on (every 3 h, only while idle; log: ~/Library/Logs/CallRecorder/update.log)"
    else
      echo "! automatic updates are off: their LaunchAgent ($ULABEL) did not load; run this installer again" \
        "(if it was disabled: launchctl enable gui/$(id -u)/$ULABEL)"
      echo "$(date '+%F %T') installed by hand: the updater's LaunchAgent did not load" 2>/dev/null >> "$LOGS/update.log" || true
    fi
  fi
  # The updater's agent under the app's old id goes only once today's is loaded (else it is all this
  # Mac has). Never from an update: that runs inside the old agent, and booting it out would kill
  # this very script; auto-update.sh removes it at its next run (callrec_retire_old_updaters).
  if [ -n "$old" ] && [ $UPDATE = 0 ] && launchctl print "gui/$(id -u)/$ULABEL" >/dev/null 2>&1; then
    callrec_retire_old_agents updater
  fi
}

# 6. The same check the welcome window runs: settings, Whisper, Claude Code, connectors, databases.
#    (Non-fatal: calls are recorded anyway and wait until filing works.)
run_doctor() {
  echo "• checking that everything works…"
  "$SUPPORT/venv/bin/python" "$SUPPORT/pipeline/doctor.py" --text || true
  echo
  if [ -f "$SUPPORT/welcome-v3-shown" ]; then
    echo "Call Recorder is running (menu bar). To pick where calls go or check again:"
    echo "menu → Open Call Recorder… (or open the app again)"
  else
    echo "Call Recorder is running (menu bar), and its window opens in a moment to ask for the macOS"
    echo "permissions. That's all: your next call is recorded and written up by itself."
    echo "Later: menu → Open Call Recorder… (or open the app again)"
  fi
}

check_same_repo
check_not_older
check_no_build
check_prereqs
sign_in
[ $UPDATE = 1 ] || echo "• the rest runs by itself: it takes a few minutes (a 1.5 GB download the first time), and Call Recorder opens when it's ready"
take_lock
NEWAPP=0; if [ $BUILD = 1 ] || [ ! -d "$APP" ]; then NEWAPP=1; fi
if [ $UPDATE = 1 ]; then
  # The app is live and a call may start during the multi-minute build. The venv is brought up to
  # date first, while the app keeps running (pip only adds or upgrades packages; stopping the app
  # for a long install would miss calls); the settings change only once the app is stopped, and it
  # is stopped only when no call is being recorded or filed.
  setup_venv
  [ $NEWAPP = 0 ] || build_app
  stop_app || exit 1
  swap_venv
  write_config
  [ $NEWAPP = 0 ] || swap_app
else
  setup_venv
  write_config
  warm_model
  if [ $NEWAPP = 1 ]; then
    build_app
    # Built and signed. Only now stop the running app, and only if no call started during the build.
    stop_app || exit 1
    swap_venv
    swap_app
  else
    # --no-build: the same check before the pipeline (which a call being filed is using) is replaced.
    stop_app || exit 1
    swap_venv
  fi
fi
install_pipeline
start_app
setup_updater
[ $UPDATE = 1 ] && { echo "• updated"; exit 0; }
run_doctor
