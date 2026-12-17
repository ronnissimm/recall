#!/bin/bash
# Offline tests for a Mac installed when the app had another bundle id (so other LaunchAgent labels):
# both ways it moves to today's id (CALLREC_ID in scripts/updater-lib.sh), a hand run of install.sh
# and an update run by the old updater agent, and uninstall.sh. The old id is written nowhere in
# the code, so the old agents are told by what they run (callrec_old_agents); decoy plists must
# never be touched. A fake HOME and fake launchctl/pgrep/pkill/defaults first on PATH: nothing of
# the real Mac is touched. install.sh's own functions run as they are (the rest needs a Mac).
#   Run: test/updater/rename.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/callrec-rename-test.XXXXXX")" && [ -n "$T" ] && [ -d "$T" ] || { echo "could not make a temp folder"; exit 1; }
trap 'rm -rf "$T"' EXIT
export LC_ALL=C HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_TERMINAL_PROMPT=0
# shellcheck source=../../scripts/updater-lib.sh
. "${CALLREC_LIB:-$ROOT/scripts/updater-lib.sh}"
INSTALL="${CALLREC_INSTALL:-$ROOT/scripts/install.sh}"   # (a mutated copy, for checking the tests can fail)
NEW="$CALLREC_ID"; OLD="com.example-before.recorder"     # (any id but today's: the code knows none)
LA="$HOME/Library/LaunchAgents"; S="$HOME/Library/Application Support/CallRecorder"; U="$S/updater"
APP="$HOME/Applications/CallRecorder.app"; LOGS="$HOME/Library/Logs/CallRecorder"
CALLS="$T/launchctl.log"; LOADED="$T/loaded"; RUNNING="$T/app-running"; PREFS="$T/prefs"
export CALLS LOADED RUNNING PREFS

# launchctl with a memory: bootstrap loads the plist's label, bootout unloads it (and stops the app
# when it is an app agent, unless STRAY is set), print says whether it is loaded.
mkdir -p "$T/bin"
cat > "$T/bin/launchctl" <<'L'
#!/bin/bash
# (logged: what changes something; a bootout of an agent that isn't loaded does nothing)
case "$1" in bootstrap) echo "$*" >> "$CALLS" ;; bootout) [ -f "$LOADED/${2##*/}" ] && echo "$*" >> "$CALLS" ;; esac
case "$1" in
  print) f="$LOADED/${2##*/}"; [ -f "$f" ] || exit 1
    # (an app that is still quitting: gone after that many more looks)
    n="$(cat "$f")"; if [ -n "$n" ]; then if [ "$n" -le 1 ]; then rm -f "$f"; else echo $((n - 1)) > "$f"; fi; fi; exit 0 ;;
  bootstrap) l="$(tr -d '[:space:]' < "$3" | sed -n 's/.*<key>Label<\/key><string>\([^<]*\)<\/string>.*/\1/p')"
    [ -n "$l" ] && [ ! -f "$LOADED/$l" ] || exit 5
    [ "${NOLOAD:-}" = "$l" ] && exit 5
    : > "$LOADED/$l"; grep -q 'MacOS/CallRecorder' "$3" && : > "$RUNNING"; exit 0 ;;
  bootout) l="${2##*/}"; [ -f "$LOADED/$l" ] || exit 3
    case "$l" in *.updater) ;; *) [ -n "${STRAY:-}" ] || rm -f "$RUNNING"
      # SLOWQUIT=N: the app takes its time to quit; launchd keeps its agent (and refuses a new one) meanwhile
      [ -z "${SLOWQUIT:-}" ] || { [ -s "$LOADED/$l" ] || echo "$SLOWQUIT" > "$LOADED/$l"; exit 0; } ;;
    esac
    rm -f "$LOADED/$l"; exit 0 ;;
esac
L
printf '#!/bin/sh\n[ -f "$RUNNING" ]\n' > "$T/bin/pgrep"
printf '#!/bin/sh\necho "pkill $*" >> "$CALLS"; rm -f "$RUNNING"\n' > "$T/bin/pkill"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/security"
# defaults: one file per domain.
cat > "$T/bin/defaults" <<'D'
#!/bin/bash
case "$1" in
  read) [ -s "$PREFS/$2" ] ;;
  export) cat "$PREFS/$2" ;;
  import) cat > "$PREFS/$2" ;;
  delete) rm -f "$PREFS/$2" ;;
esac
D
chmod +x "$T/bin"/*; export PATH="$T/bin:$PATH"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1${2:+: $2}"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "wanted '$3', got '$2'"; fi; }
loaded() { ls "$LOADED" | sort | tr '\n' ' '; }
calls() { grep -E "^(bootout|bootstrap|pkill)" "$CALLS" 2>/dev/null | sed "s#gui/$(id -u)/##; s#gui/$(id -u) $LA/##" | tr '\n' ';'; }

agent() {   # agent <label> app|updater [file name]: a LaunchAgent plist as install.sh wrote it under <label>
  local prog="<string>$APP/Contents/MacOS/CallRecorder</string>"
  [ "$2" = updater ] && prog="<string>/bin/bash</string><string>$S/src/scripts/auto-update.sh</string>"
  cat > "$LA/${3:-$1}.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>Label</key><string>$1</string>
  <key>ProgramArguments</key><array>$prog</array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
EOF
}
# Plists that are not this install's old agents, however close they come.
decoys() {
  mkdir -p "$T/elsewhere"
  cat > "$LA/com.example.other.plist" <<EOF
<plist version="1.0"><dict><key>Label</key><string>com.example.other</string>
<key>ProgramArguments</key><array><string>/usr/local/bin/other</string></array></dict></plist>
EOF
  # opens the app, but is not the app's agent
  cat > "$LA/com.example.opener.plist" <<EOF
<plist version="1.0"><dict><key>Label</key><string>com.example.opener</string>
<key>ProgramArguments</key><array><string>/usr/bin/open</string><string>$APP</string></array></dict></plist>
EOF
  # runs the app's binary with an argument of its own (a capture test every morning, say)
  cat > "$LA/com.example.rectest.plist" <<EOF
<plist version="1.0"><dict><key>Label</key><string>com.example.rectest</string>
<key>ProgramArguments</key><array><string>$APP/Contents/MacOS/CallRecorder</string><string>--record-test</string><string>10</string></array></dict></plist>
EOF
  # only mentions the updater's script (a log path)
  cat > "$LA/com.example.watcher.plist" <<EOF
<plist version="1.0"><dict><key>Label</key><string>com.example.watcher</string>
<key>ProgramArguments</key><array><string>/usr/bin/tail</string><string>$S/src/scripts/auto-update.sh</string></array></dict></plist>
EOF
  # another Mac user's copy of the app, or one in /Applications
  cat > "$LA/com.example.elsewhere.plist" <<EOF
<plist version="1.0"><dict><key>Label</key><string>com.example.elsewhere</string>
<key>ProgramArguments</key><array><string>/Applications/CallRecorder.app/Contents/MacOS/CallRecorder</string></array></dict></plist>
EOF
  agent com.example.misnamed app com.example.not-its-label     # the file isn't named after its label
  agent com.example.linked updater "linked-target"; mv "$LA/linked-target.plist" "$T/elsewhere/linked.plist"
  ln -s "$T/elsewhere/linked.plist" "$LA/com.example.linked.plist"   # a link, never followed
  printf 'bplist00\xd1\x01\x02\x00\x00junk' > "$LA/com.example.binary.plist"
  : > "$LA/com.example.empty.plist"
}
snapshot() { ( cd "$LA" && for f in com.example.*; do printf '%s ' "$f"; if [ -L "$f" ]; then readlink "$f"; else cksum < "$f"; fi; done; cksum < "$T/elsewhere/linked.plist" ); }

# A Mac as an install under the old id left it: both agents loaded, the app running, an update copy.
old_mac() {
  rm -rf "$HOME" "$LOADED" "$RUNNING" "$PREFS" "$CALLS" "$T/clone"
  mkdir -p "$LA" "$S/src/.git" "$U" "$LOGS" "$APP/Contents/MacOS" "$LOADED" "$PREFS" "$HOME/CallRecordings"
  git init -q "$T/clone" 2>/dev/null; git -C "$T/clone" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m v2
  agent "$OLD" app; agent "$OLD.updater" updater; decoys
  : > "$LOADED/$OLD"; : > "$LOADED/$OLD.updater"; : > "$RUNNING"
  echo '{"typeSuggestionsAnnounced":["demo"]}' > "$PREFS/$OLD"
  DECOYS="$(snapshot)"
}

# installer <update: 0|1> <stages…>: install.sh's own stages, as it runs them (set -e, its EXIT trap),
# with only what needs a Mac or the network stubbed.
installer() {
  local update="$1"; shift
  ( set -euo pipefail
    . "${CALLREC_LIB:-$ROOT/scripts/updater-lib.sh}"
    for f in cleanup stop_app start_app setup_updater; do eval "$(awk -v f="$f() {" '$0 == f, /^}/' "$INSTALL")"; done
    eval "$(grep -E '^(LABEL|ULABEL|PLIST|UPLIST)=' "$INSTALL")"
    eval "$(grep -E '^RESTORE_KC=0; ' "$INSTALL")"
    pin_signers() { :; }; signers_ok() { return 0; }; fetch_kept_copy() { return 1; }; callrec_reset_source() { return 1; }
    restore_kc() { :; }; sleep() { :; }
    # (whether the app itself is idle is read with macOS's plutil: run.sh tests callrec_idle; here a call being filed)
    callrec_idle() { ! ls "$HOME"/CallRecordings/*/.lock >/dev/null 2>&1; }
    SRC="$T/clone"; SUPPORT="$S"; AUTO=1; NOAUTO=0; UPDATE="$update"; DEPLOY_KEY=""; BUILD=1
    ORIGIN="https://github.com/example/app.git"; REPO_HTTPS="$ORIGIN"; REPO_SSH="git@github.com:example/app.git"
    trap cleanup EXIT
    if [ "$update" = 0 ]; then callrec_lock "$U/lock"; LOCKED=1; fi
    for stage in "$@"; do
      case "$stage" in
        fail) echo "(a stage failed)"; exit 1 ;;
        --no-auto-update) AUTO=0; NOAUTO=1 ;;
        *) "$stage" || exit 1 ;;
      esac
    done ) 2>&1
}

# 1. Which plists count.
old_mac
check "old agents: the app's, by what it runs" "$(callrec_old_agents app)" "$OLD"
check "old agents: the updater's" "$(callrec_old_agents updater)" "$OLD.updater"
agent "$NEW" app; agent "$NEW.updater" updater
check "today's own agents are not old ones" "$(callrec_old_agents app; callrec_old_agents updater)" "$OLD"$'\n'"$OLD.updater"
agent "another.id" app
check "two old ids: both" "$(callrec_old_agents app | sort | tr '\n' ' ')" "another.id $OLD "
rm -rf "$LA"; check "no LaunchAgents folder: nothing, no error" "$(callrec_old_agents app 2>&1; echo $?)" "0"

# 2. install.sh run by hand.
old_mac
out="$(installer 0 stop_app start_app setup_updater)"; rc=$?
check "hand install: goes through" "$rc" "0"
check "hand install: today's two agents are loaded, the old ones are not" "$(loaded)" "$NEW $NEW.updater "
check "hand install: old app stopped before the new one starts; old updater goes last, after the new one loaded" \
  "$(calls)" "bootout $OLD;bootstrap $NEW.plist;bootstrap $NEW.updater.plist;bootout $OLD.updater;"
check "hand install: the old plists are gone, the new ones written" "$(ls "$LA" | grep -v '^com\.example\.' | sort | tr '\n' ' ')" "$NEW.plist $NEW.updater.plist "
check "hand install: every decoy plist is untouched" "$(snapshot)" "$DECOYS"
check "hand install: the new agent runs the installed app" "$(grep -c "<string>$APP/Contents/MacOS/CallRecorder</string>" "$LA/$NEW.plist")" "1"
check "hand install: the preferences came along" "$(cat "$PREFS/$NEW" 2>/dev/null)$(ls "$PREFS" | tr '\n' ' ')" '{"typeSuggestionsAnnounced":["demo"]}'"$NEW "
check "hand install: says macOS asks for the permissions once more" "$([[ "$out" == *"it was $OLD"*"macOS asks once more"* ]] && echo said)" "said"
check "hand install: the lock is let go" "$([ -e "$U/lock" ] && echo held || echo free)" "free"
: > "$CALLS"; echo '{"mine":1}' > "$PREFS/$NEW"
out="$(installer 0 stop_app start_app setup_updater)"; rc=$?
check "a second run: same end state" "$rc $(loaded)" "0 $NEW $NEW.updater "
check "a second run: only the app is restarted, nothing else is booted out" "$(calls)" "bootout $NEW;bootstrap $NEW.plist;"
check "a second run: says nothing about the id" "$([[ "$out" == *"asks once more"* ]] && echo said || echo quiet)" "quiet"
check "a second run: preferences left as they are" "$(cat "$PREFS/$NEW")" '{"mine":1}'
check "a second run: decoys untouched" "$(snapshot)" "$DECOYS"

# The new updater agent doesn't load: the old one is all this Mac has, and stays.
old_mac
out="$(NOLOAD="$NEW.updater" installer 0 stop_app start_app setup_updater)"
check "hand install, the new updater doesn't load: the old one is kept" "$(loaded)$([ -f "$LA/$OLD.updater.plist" ] && echo plist)" "$OLD.updater $NEW plist"

# --no-auto-update removes the old updater too.
old_mac
out="$(installer 0 stop_app start_app --no-auto-update setup_updater)"
check "hand install --no-auto-update: no updater left, old or new" "$(loaded)$(ls "$LA" | grep -c updater)" "$NEW 0"
check "and the decoys stay" "$(snapshot)" "$DECOYS"

# A failure after the app was stopped and before today's agent exists: the old agent starts it again.
old_mac
out="$(installer 0 stop_app fail)"; rc=$?
check "a failed install: the app runs again from its old agent, nothing removed" "$rc $(loaded)$(ls "$LA" | grep -c "^$OLD")" "1 $OLD $OLD.updater 2"
check "a failed install: decoys untouched" "$(snapshot)" "$DECOYS"

# The app is slow to quit (launchd gives it ExitTimeOut seconds): the installer waits for it and
# starts the new one itself. The old agent still being listed is not "loaded".
old_mac; installer 0 stop_app start_app setup_updater > /dev/null; : > "$CALLS"
out="$(SLOWQUIT=100 installer 1 stop_app start_app)"; rc=$?
check "the app is slow to quit: the update waits, then starts the new one" \
  "$rc $(loaded)$([ -f "$RUNNING" ] && echo running)$([ -s "$LOADED/$NEW" ] && echo ' (the old one, quitting)')" "0 $NEW $NEW.updater running"
check "the app is slow to quit: the version is recorded" "$([ -s "$S/version" ] && echo kept || echo gone)" "kept"
out="$(SLOWQUIT=100000 installer 1 stop_app start_app)"; rc=$?
check "the app never quits: the update fails and says so, the version is forgotten" \
  "$rc $([[ "$out" == *"LaunchAgent did not load"* ]] && echo said) $([ -e "$S/version" ] && echo kept || echo gone)" "1 said gone"

# A copy of the app that the old agent's bootout didn't stop would run beside the new one: asked to quit.
old_mac
out="$(STRAY=1 installer 0 stop_app start_app)"
check "an old copy still running after its agent is gone is told to quit before the new one starts" \
  "$(calls)" "bootout $OLD;pkill -x CallRecorder;bootstrap $NEW.plist;"

# 3. An update: install.sh --update, run by the old updater agent (which holds the lock).
old_mac
mkdir -p "$U/lock"; echo $$ > "$U/lock/pid"; callrec_started $$ > "$U/lock/started"
out="$(XPC_SERVICE_NAME="$OLD.updater" installer 1 stop_app start_app setup_updater)"; rc=$?
check "update: goes through" "$rc" "0"
check "update: the app moved, the new updater is loaded, the old updater still is (it runs this update)" "$(loaded)" "$OLD.updater $NEW $NEW.updater "
check "update: the old updater is never booted out by the update it runs" "$(calls)" "bootout $OLD;bootstrap $NEW.plist;bootstrap $NEW.updater.plist;"
check "update: the old app plist is gone, the old updater's stays for now" "$(ls "$LA" | grep "^$OLD" | tr '\n' ' ')" "$OLD.updater.plist "
check "update: the updater's lock is still its own" "$(cat "$U/lock/pid")" "$$"
check "update: decoys untouched" "$(snapshot)" "$DECOYS"
rm -rf "$U/lock"
# A call being recorded or filed: the update waits, nothing is stopped or changed.
old_mac
mkdir -p "$HOME/CallRecordings/2026-12-14_1000_zoom-us/.lock"; echo "$$ $(callrec_started $$)" > "$HOME/CallRecordings/2026-12-14_1000_zoom-us/.lock/owner"
out="$(installer 1 stop_app start_app setup_updater)"; rc=$?
check "update while a call is filed: stops, the old agents and the app untouched" "$rc $(loaded)$(calls)" "1 $OLD $OLD.updater "

# The next run of the updater (auto-update.sh, once it holds the lock) removes the old agent.
old_mac; agent "$NEW" app; agent "$NEW.updater" updater; rm -f "$LA/$OLD.plist" "$LOADED/$OLD"; : > "$LOADED/$NEW"; : > "$LOADED/$NEW.updater"; : > "$CALLS"
out="$(XPC_SERVICE_NAME="$NEW.updater" callrec_retire_old_updaters)"; rc=$?
check "next run, started by the new agent: boots the old one out and removes its plist" "$rc $(loaded)$(calls)$(ls "$LA" | grep -c "^$OLD")" "0 $NEW $NEW.updater bootout $OLD.updater;0"
check "and decoys stay" "$(snapshot)" "$DECOYS"
: > "$CALLS"; out="$(XPC_SERVICE_NAME="$NEW.updater" callrec_retire_old_updaters)"; rc=$?
check "and again: nothing to do" "$rc$(calls)$out" "0"
agent "$OLD.updater" updater; : > "$LOADED/$OLD.updater"; : > "$CALLS"
out="$(XPC_SERVICE_NAME="$OLD.updater" callrec_retire_old_updaters)"; rc=$?
check "next run, started by the old agent: its plist goes, and it is told to boot itself out last" "$rc$(calls)$(ls "$LA" | grep -c "^$OLD")" "100"
agent "$OLD.updater" updater; rm -f "$LOADED/$NEW.updater" "$LA/$NEW.updater.plist"; : > "$CALLS"
out="$(XPC_SERVICE_NAME="$OLD.updater" callrec_retire_old_updaters)"; rc=$?
check "today's updater isn't installed: the old one stays" "$rc$(calls)$(ls "$LA" | grep -c "^$OLD")" "01"
agent "$NEW.updater" updater
out="$(XPC_SERVICE_NAME="$OLD.updater" callrec_retire_old_updaters)"; rc=$?
check "today's updater is installed but not loaded: loaded first, then the old one goes" "$rc $(loaded)$(calls)" "10 $OLD.updater $NEW $NEW.updater bootstrap $NEW.updater.plist;"
agent "$OLD.updater" updater; rm -f "$LOADED/$NEW.updater"
out="$(NOLOAD="$NEW.updater" XPC_SERVICE_NAME="$OLD.updater" callrec_retire_old_updaters)"; rc=$?
check "today's updater won't load: the old one stays" "$rc$(ls "$LA" | grep -c "^$OLD")" "01"

# auto-update.sh itself, started by the old agent once the new one is loaded: it lets go of the lock
# and boots out its own agent as the very last thing (that ends it), before any fetch.
old_mac; agent "$NEW.updater" updater; : > "$LOADED/$NEW.updater"; : > "$CALLS"
# (the script sets its own PATH: the fake launchctl is put first in the copy it runs from)
mkdir -p "$S/src/scripts"; cp "$ROOT/scripts/updater-lib.sh" "$S/src/scripts/"
sed "s#^export PATH=\"#export PATH=\"$T/bin:#" "$ROOT/scripts/auto-update.sh" > "$S/src/scripts/auto-update.sh"
# (through env: on macOS a plain VAR=x prefix can reach the child as XPC_SERVICE_NAME=0)
env XPC_SERVICE_NAME="$OLD.updater" bash "$S/src/scripts/auto-update.sh" < /dev/null > "$T/out" 2>&1; rc=$?
check "auto-update.sh from the old agent: ends by booting itself out" "$rc $(tail -1 "$CALLS" | sed "s#gui/$(id -u)/##")" "0 bootout $OLD.updater"
check "auto-update.sh from the old agent: the lock is free, the old plist gone, only the new updater loaded" \
  "$([ -e "$U/lock" ] && echo held || echo free) $(ls "$LA" | grep -c "^$OLD.updater") $(loaded)" "free 0 $OLD $NEW.updater "
check "auto-update.sh from the old agent: stops there (no fetch)" "$(grep -c fetch "$LOGS/update.log")" "0"
check "auto-update.sh from the old agent: says so in the update log" "$(grep -c "removed the updater's LaunchAgent under the app's old id ($OLD.updater)" "$LOGS/update.log")" "1"
check "auto-update.sh: decoys untouched" "$(snapshot)" "$DECOYS"

# 4. Preferences.
rm -rf "$PREFS"; mkdir -p "$PREFS"; echo old > "$PREFS/a"; callrec_move_prefs a b
check "preferences: moved to the new id" "$(cat "$PREFS/b" 2>/dev/null)$(ls "$PREFS")" "oldb"
echo old > "$PREFS/a"; echo new > "$PREFS/b"; callrec_move_prefs a b
check "preferences: the new id's own are never overwritten" "$(cat "$PREFS/b")$(cat "$PREFS/a")" "newold"
rm -rf "$PREFS"; mkdir -p "$PREFS"; callrec_move_prefs a b; check "preferences: none under the old id: nothing" "$(ls "$PREFS")" ""

# 5. uninstall.sh removes today's agents and the old ones, and only those.
old_mac; agent "$NEW" app; agent "$NEW.updater" updater; : > "$LOADED/$NEW.updater"; rm -f "$RUNNING"
out="$(bash "$ROOT/scripts/uninstall.sh" --dry-run < /dev/null 2>&1)"
check "uninstall --dry-run: changes nothing" "$(loaded)$(ls "$LA" | grep -vc '^com\.example\.')" "$OLD $OLD.updater $NEW.updater 4"
out="$(bash "$ROOT/scripts/uninstall.sh" < /dev/null 2>&1)"; rc=$?
check "uninstall: every agent of ours, old and new, is unloaded and removed" "$rc $(loaded)$(ls "$LA" | grep -vc '^com\.example\.')" "0 0"
check "uninstall: decoys untouched" "$(snapshot)" "$DECOYS"
check "uninstall: says how to reset the permissions and preferences of both ids" \
  "$(printf '%s\n' "$out" | grep -c -e "tccutil reset All $NEW; defaults delete $NEW" -e "tccutil reset All $OLD; defaults delete $OLD")" "2"

echo "$PASS passed, $FAIL failed"
[ $FAIL = 0 ]
