# Shared by auto-update.sh, install.sh, sign-release.sh, uninstall.sh and test/updater/{run,move,rename}.sh.
# Sourced, never run. Defines functions only; it changes no state when sourced.

# The only tag names the updater looks at (scripts/sign-release.sh makes them): release/<date>-<time>-<sha>,
# date and time in UTC (tags made before that used the signer's local time). Which release is installed
# never depends on the name's order (that is by position on origin/main); only the "newest signed
# release is not on origin/main" warning compares names.
CALLREC_TAG_RE='^release/[0-9]{8}-[0-9]{4}-[0-9a-f]{7}$'

# The app's bundle id, which is also its LaunchAgent's label; the updater's agent is "<id>.updater".
# The one place the shell scripts name it. The same id is in resources/Info.plist and in
# AppController.agentLabel (test/test_app_id.py checks the three agree, and that nothing else names one).
# To change it, change those three: Macs installed under the old id move by themselves (see
# callrec_old_agents; docs/DETAILS.md → "When the app's id changes").
CALLREC_ID="org.callrecorder.app"

callrec_log() { echo "$(date '+%F %T') $*" >&2; }

# verify_release_tag REPO SIGNERS TAG
# True only for an annotated tag whose signature is an ssh signature by a key in SIGNERS
# (ssh "allowed signers" format, namespace git). PGP and X.509 signatures are refused outright:
# git picks the checker from the signature itself, so the gpg programs are disabled and the
# signature block git will check (the last one) must be an ssh one. The user's own git config
# is not read, so it can't change any of this.
# The signature covers the tag object, not the ref that points at it, so the name is checked too:
# the object's own (signed) "tag" line must be TAG, and the name must end in its commit's short sha.
# Otherwise any tag the key ever signed (say a test tag on a branch) could be pushed as a release.
verify_release_tag() {
  local repo="$1" signers="$2" tag="$3" body last c
  [ "$(git -C "$repo" cat-file -t "refs/tags/$tag" 2>/dev/null)" = tag ] || return 1
  body="$(git -C "$repo" cat-file tag "refs/tags/$tag" 2>/dev/null)" || return 1
  [ "$(printf '%s\n' "$body" | sed -n '/^$/q;s/^tag //p')" = "$tag" ] || return 1
  c="$(git -C "$repo" rev-parse -q --verify "refs/tags/$tag^{commit}" 2>/dev/null)" || return 1
  [ "${tag##*-}" = "${c:0:7}" ] || return 1
  last="$(printf '%s\n' "$body" | grep -E '^-----BEGIN ' | tail -1)"
  [ "$last" = "-----BEGIN SSH SIGNATURE-----" ] || return 1
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$repo" \
    -c gpg.format=ssh -c gpg.ssh.program=/usr/bin/ssh-keygen \
    -c gpg.program=/usr/bin/false -c gpg.openpgp.program=/usr/bin/false -c gpg.x509.program=/usr/bin/false \
    -c "gpg.ssh.allowedSignersFile=$signers" \
    verify-tag "refs/tags/$tag" >/dev/null 2>&1
}

# release_tag_at REPO SIGNERS COMMIT: the newest release/* tag on COMMIT that verify_release_tag
# accepts (by name), or nothing.
release_tag_at() { git -C "$1" tag -l 'release/*' --points-at "$3" 2>/dev/null | callrec_newest_verified "$1" "$2"; }
# newest_release_in REPO SIGNERS COMMIT: the same for the tags on COMMIT or any of its ancestors:
# the release a build is, or comes after.
newest_release_in() { git -C "$1" tag -l 'release/*' --merged "$3" 2>/dev/null | callrec_newest_verified "$1" "$2"; }
# callrec_newest_verified REPO SIGNERS: of the tag names on stdin, the newest that verifies.
callrec_newest_verified() {
  local repo="$1" signers="$2" tag best=""
  while IFS= read -r tag; do
    [[ "$tag" =~ $CALLREC_TAG_RE ]] && [[ "$tag" > "$best" ]] || continue
    verify_release_tag "$repo" "$signers" "$tag" && best="$tag"
  done
  echo "$best"
}

# callrec_mtime FILE: when FILE was last changed, in seconds since 1970 (a far future time when unknown).
# (stat -f is macOS; GNU stat takes -f for something else, so date -r is the fallback there.)
callrec_mtime() {
  local t
  t="$(stat -f %m "$1" 2>/dev/null)" && [[ "$t" =~ ^[0-9]+$ ]] && { echo "$t"; return 0; }
  date -r "$1" +%s 2>/dev/null || echo 9999999999
}

# signers_ok FILE: the file has at least one key line (comments and blank lines don't count).
signers_ok() { [ -s "$1" ] && grep -qvE '^[[:space:]]*(#|$)' "$1"; }

# github_https URL: the https clone URL of a GitHub repo given either way (https or ssh), or nothing.
github_https() {
  local r
  case "$1" in
    https://github.com/*) r="${1#https://github.com/}" ;;
    git@github.com:*) r="${1#git@github.com:}" ;;
    *) return 0 ;;
  esac
  echo "https://github.com/${r%.git}.git"
}
# callrec_follows REPO: the GitHub repo REPO's origin is, as github_https gives it (or nothing).
callrec_follows() { github_https "$(git -C "$1" config --get remote.origin.url 2>/dev/null || true)"; }
# callrec_same_repo URL URL: both name the same repo (GitHub ignores letter case in names).
callrec_same_repo() { [ "$(printf %s "$1" | tr '[:upper:]' '[:lower:]')" = "$(printf %s "$2" | tr '[:upper:]' '[:lower:]')" ]; }

# callrec_reset_source SUPPORT REPO: for an install run by hand from a clone of REPO (a github_https
# URL). An update copy (SUPPORT/src) that follows another repo would never take REPO's releases: say,
# one still on the old repo when the owner installs from a clone of the repo the project moved to, or
# one on upstream when a fork is installed. The installer then clones it again from REPO into
# SUPPORT/src.new and swaps it in with callrec_swap_source; the old copy stays until that worked.
# Prints what it will do; returns 1 when the update copy already follows REPO (or there is none).
callrec_reset_source() {
  local support="$1" repo="$2" followed
  [ -d "$support/src/.git" ] || return 1
  followed="$(callrec_follows "$support/src")"
  [ -n "$followed" ] && callrec_same_repo "$followed" "$repo" && return 1
  [ -n "$followed" ] || followed="$(git -C "$support/src" config --get remote.origin.url 2>/dev/null || echo 'another repo')"
  echo "• this Mac's updates came from $followed; from now on they come from $repo (the repo this copy is a clone of)"
  return 0
}

# callrec_swap_source SUPPORT [reset]: puts the fresh clone in SUPPORT/src.new in place of the update
# copy. With "reset" (the copy followed another repo) also drops what the updater noted about the old
# one (a move under way, a fetched update, the release installed).
callrec_swap_source() {
  local support="$1"
  [ -d "$support/src.new/.git" ] || return 1
  rm -rf "$support/src" && mv "$support/src.new" "$support/src" || return 1
  [ "${2:-}" = reset ] || return 0
  rm -f "$support/updater/moved-from" "$support/updater/moved-floor" "$support/updater/pending" \
    "$support/updater/pending-release" "$support/updater/installed-release"
}

# callrec_update_source REPO: where a release asks its Macs to take updates from from now on.
# scripts/update-source in the commit REPO has checked out (one https://github.com/<owner>/<repo>.git
# line; comments and blank lines skipped), printed only when it names another repo than REPO's origin. It is read
# from that commit, which this Mac installed as a signed release, never from the working tree or a
# fetch; releases from the new place must still be signed by the keys pinned on this Mac.
CALLREC_SOURCE_RE='^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\.git$'
callrec_update_source() {
  local repo="$1" url origin
  url="$(git -C "$repo" show HEAD:scripts/update-source 2>/dev/null | grep -vE '^[[:space:]]*(#|$)' | head -1 | tr -d '[:space:]')"
  [[ "$url" =~ $CALLREC_SOURCE_RE ]] || return 0
  # (the same repo however origin names it: ssh for a deploy key, or other letter case)
  origin="$(callrec_follows "$repo")"
  callrec_same_repo "$url" "$origin" || echo "$url"
}

# select_release_target REPO SIGNERS [BASE] [FLOOR]
# Which commit should REPO move to? The furthest commit on origin/main that is ahead of BASE
# (default HEAD) and carries a release/* tag signed by a key in SIGNERS. Prints BASE's commit when
# there is none, so an update never goes backwards or sideways. With BASE "none": the furthest
# such commit on origin/main at all, or nothing. With FLOOR (a release tag name), only releases
# named later than it count: after a move to another repo there is no history to go forward on,
# so the name (covered by the signature) is what keeps an old signed release from coming back.
# Exits 2 when SIGNERS has no key (never follows unsigned code), 1 when REPO has no origin/main.
# Log lines go to stderr.
select_release_target() {
  local repo="$1" signers="$2" base="${3:-HEAD}" floor="${4:-}" target="" main tag type c
  local newest_tag="" newest_c="" ignored=0
  local -a list=(for-each-ref --format='%(refname:strip=2) %(objecttype) %(*objectname)' refs/tags/release/)
  signers_ok "$signers" || { callrec_log "no pinned release signers in $signers: not choosing any update"; return 2; }
  main="$(git -C "$repo" rev-parse -q --verify 'refs/remotes/origin/main^{commit}')" \
    || { callrec_log "no origin/main in $repo"; return 1; }
  if [ "$base" != none ]; then
    target="$(git -C "$repo" rev-parse -q --verify "$base^{commit}")" || { callrec_log "no commit $base in $repo"; return 1; }
    list+=(--no-merged "$target")
    git -C "$repo" merge-base --is-ancestor "$target" "$main" \
      || callrec_log "origin/main does not fast-forward from ${target:0:7} (history rewritten?): only releases ahead of ${target:0:7} on origin/main count"
  fi
  while read -r tag type c; do
    [[ "$tag" =~ $CALLREC_TAG_RE ]] || continue          # junk names are skipped silently, however many
    [ -z "$floor" ] || [[ "$tag" > "$floor" ]] || continue
    # (cheap checks first: a lightweight tag, or a name that isn't its commit's, never verifies)
    if [ "$type" != tag ] || [ "${tag##*-}" != "${c:0:7}" ] || ! verify_release_tag "$repo" "$signers" "$tag"; then
      ignored=$((ignored + 1)); continue
    fi
    [[ "$tag" > "$newest_tag" ]] && { newest_tag="$tag"; newest_c="$c"; }
    git -C "$repo" merge-base --is-ancestor "$c" "$main" || continue                     # on main
    if [ -n "$target" ]; then git -C "$repo" merge-base --is-ancestor "$target" "$c" || continue; fi   # only forward
    target="$c"
  done < <(git -C "$repo" "${list[@]}")
  [ $ignored = 0 ] || callrec_log "ignored $ignored release/* tag(s) not signed by a pinned key"
  if [ -n "$newest_c" ] && ! git -C "$repo" merge-base --is-ancestor "$newest_c" "$main"; then
    callrec_log "WARNING: the newest signed release $newest_tag is not on origin/main; it is not installed"
  fi
  echo "$target"
}

# callrec_lock DIR / callrec_unlock DIR: one run at a time across the updater, the installer and
# the uninstaller (all bash). A lock whose process is gone, or whose pid now belongs to another process
# (reused after a crash: the lock records when its process started), is taken over. A lock held by the
# very process that took it is never taken by age: a Mac that slept for a day in the middle of an
# update goes on with that update when it wakes, and a second one beside it would swap the app twice.
# A lock without a start time (left by an older updater) is taken over after 12 hours, one without a
# pid after 60 minutes.
# Taking over is itself one at a time (DIR.takeover), so two runs can't both take the same stale lock.
callrec_lock() {
  local d="$1" rc
  mkdir -p "$(dirname "$d")" || return 1
  if ! mkdir "$d" 2>/dev/null; then
    callrec_lock_stale "$d" || return 1
    [ -n "$(find "$d.takeover" -maxdepth 0 -mmin +10 2>/dev/null)" ] && rmdir "$d.takeover" 2>/dev/null
    mkdir "$d.takeover" 2>/dev/null || return 1
    # (looked at again: another run may have taken it over in the meantime)
    if callrec_lock_stale "$d"; then rm -rf "$d"; fi
    if mkdir "$d" 2>/dev/null; then rc=0; else rc=1; fi
    rmdir "$d.takeover"
    [ $rc = 0 ] || return 1
  fi
  echo $$ > "$d/pid"
  callrec_started $$ > "$d/started" || true
}
callrec_unlock() { [ "$(cat "$1/pid" 2>/dev/null)" = "$$" ] && rm -rf "$1"; return 0; }
# When process PID started, as ps tells it (the same text whatever the caller's time zone or language).
callrec_started() { LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null; }
# callrec_lock_stale DIR: true when the lock in DIR is left over (see callrec_lock).
callrec_lock_stale() {
  local d="$1" pid
  pid="$(cat "$d/pid" 2>/dev/null || true)"
  if [ -z "$pid" ]; then [ -n "$(find "$d" -maxdepth 0 -mmin +60 2>/dev/null)" ]; return; fi
  kill -0 "$pid" 2>/dev/null || return 0
  # Its process is alive: still the one that took the lock? (A lock from before "started" existed: a bash.)
  if [ -f "$d/started" ]; then [ "$(cat "$d/started")" != "$(callrec_started "$pid")" ]; return; fi
  [ -n "$(find "$d" -maxdepth 0 -mmin +720 2>/dev/null)" ] && return 0
  ! ps -o comm= -p "$pid" 2>/dev/null | grep -q bash
}

# callrec_call_folders DIR: the call folders Call Recorder made in DIR, one per line: each is named
# like the app names them (2026-12-13_1430_Google-Meet, AppController.folderName) and holds its
# meta.json, or is the recording test's _record-test. uninstall.sh deletes only these, so a recordings
# folder that also holds other things (say ~/Documents) keeps them.
CALLREC_CALL_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}_[A-Za-z0-9-]*$'
callrec_call_folders() {
  local d
  for d in "$1"/*/; do
    d="${d%/}"
    [ -L "$d" ] && continue
    if [ "${d##*/}" != _record-test ]; then
      [[ "${d##*/}" =~ $CALLREC_CALL_RE ]] && [ -f "$d/meta.json" ] || continue
    fi
    echo "$d"
  done
}

# callrec_trim TEXT: TEXT without the spaces at its ends (macOS's ps pads its start time with them).
callrec_trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; printf '%s\n' "${s%"${s##*[![:space:]]}"}"; }

# callrec_filing_live LOCKDIR: a call folder's .lock (pipeline/process.sh, pipeline/refile.py) is held
# by a live run. Its owner file is "<pid> <start time>" (ps -o lstart, in C locale; in UTC, or in the
# Mac's own time zone as written by older pipelines), so a pid reused after a crash, a power loss or a
# reboot doesn't count as one: that stale lock would hold every update back until the call is filed again.
callrec_filing_live() {
  local held pid t
  held="$(callrec_trim "$(cat "$1/owner" 2>/dev/null)")"; pid="${held%% *}"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  [ "$held" != "$pid" ] || return 0   # (no start time noted: alive is all we know)
  for t in "$(callrec_started "$pid")" "$(LC_ALL=C ps -o lstart= -p "$pid" 2>/dev/null)"; do
    t="$(callrec_trim "$t")"
    [ -n "$t" ] && [ "$pid $t" = "$held" ] && return 0
  done
  return 1
}

# Whether this run looks for a new version: yes (0) unless the owner turned automatic updates off
# (autoUpdate false in the settings: Settings → AI and updates). Check now in the app leaves
# updater/check-now, which lets one run go ahead either way and is used up by it. A settings file
# that can't be read counts as on, as it was before there was a switch.
callrec_should_check() {
  local support="$1" v
  if [ -e "$support/updater/check-now" ]; then rm -f "$support/updater/check-now"; return 0; fi
  v="$(/usr/bin/plutil -extract autoUpdate raw -o - "$support/config.json" 2>/dev/null)"
  [ "$v" != false ]
}

# callrec_idle SUPPORT: true when Call Recorder is neither recording nor filing a call.
callrec_idle() {
  local support="$1" rec l
  # Any call folder being filed right now holds a .lock directory (in the folder the app reports).
  rec="$(/usr/bin/plutil -extract recordings.0 raw "$support/state.json" 2>/dev/null || echo "$HOME/CallRecordings")"
  for l in "$rec"/*/.lock "$HOME"/CallRecordings/*/.lock; do
    [ -d "$l" ] || continue
    callrec_filing_live "$l" && return 1   # (a stale lock from a crash doesn't count)
  done
  pgrep -xq CallRecorder || return 0   # app not running: nothing to interrupt
  # The app rewrites state.json every few seconds and at once on any change; stale means unknown, so
  # not idle. Read with plutil, not the Whisper venv's Python: a venv that broke (its Python removed by
  # Homebrew, say) would answer "not idle" for ever, and the update that makes it again would never run.
  local st at
  st="$(/usr/bin/plutil -extract state raw "$support/state.json" 2>/dev/null)" || return 1
  at="$(/usr/bin/plutil -extract at raw "$support/state.json" 2>/dev/null)" || return 1
  at="${at%%.*}"; [[ "$at" =~ ^[0-9]+$ ]] || return 1
  [ "$st" = idle ] && [ $(( $(date +%s) - at )) -lt 15 ]
}

# callrec_old_agents app|updater: the labels, one per line, of this install's LaunchAgents that carry
# an id the app had before (the id has changed once; see CALLREC_ID). The old id is written nowhere:
# an agent is ours when its plist in ~/Library/LaunchAgents runs exactly what install.sh makes its
# agent run (the installed app's binary and nothing else; or /bin/bash with the update copy's
# auto-update.sh), is a plain file named <its Label>.plist, and its label is not today's. Anything
# else there is never listed, so never touched: another app's agent, one that only mentions these
# paths, one that runs them with other arguments.
callrec_old_agents() {
  local kind="$1" dir="$HOME/Library/LaunchAgents" want current f xml label
  case "$kind" in
    app) current="$CALLREC_ID"
      want="<key>ProgramArguments</key><array><string>$HOME/Applications/CallRecorder.app/Contents/MacOS/CallRecorder</string></array>" ;;
    updater) current="$CALLREC_ID.updater"
      want="<key>ProgramArguments</key><array><string>/bin/bash</string><string>$HOME/Library/Application Support/CallRecorder/src/scripts/auto-update.sh</string></array>" ;;
    *) return 1 ;;
  esac
  # (compared without white space: the same plist however it is laid out)
  want="$(printf %s "$want" | tr -d '[:space:]')"
  for f in "$dir"/*.plist; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    xml="$(LC_ALL=C tr -d '\000[:space:]' < "$f" 2>/dev/null)" || continue
    [[ "$xml" == *"$want"* ]] || continue
    label="$(printf %s "$xml" | sed -n 's/.*<key>Label<\/key><string>\([A-Za-z0-9._-]*\)<\/string>.*/\1/p')"
    [ -n "$label" ] && [ "$label" != "$current" ] && [ "$f" = "$dir/$label.plist" ] || continue
    printf '%s\n' "$label"
  done
}

# callrec_wait_unloaded LABEL…: waits (at most 45 s) until launchd has let go of every one of these
# agents. bootout is asynchronous: bootstrapping, or starting the app again, too early fails or
# leaves two copies running for a moment.
callrec_wait_unloaded() {
  local l i
  for l in "$@"; do
    # 90 × 0.5 s: past the agent's ExitTimeOut (40 s), the longest launchd gives the app to quit.
    for i in $(seq 1 90); do
      launchctl print "gui/$(id -u)/$l" >/dev/null 2>&1 || break; sleep 0.5
    done
  done
}

# callrec_move_prefs OLD NEW: the app's preferences (what it already told its owner about, where its
# windows and menu bar icon were) from the id it had before to today's, unless today's has some
# already. macOS keeps them by bundle id. Only on a Mac (needs `defaults`); never fails.
callrec_move_prefs() {
  local old="$1" new="$2"
  command -v defaults >/dev/null 2>&1 || return 0
  [ -n "$old" ] && [ "$old" != "$new" ] || return 0
  defaults read "$new" >/dev/null 2>&1 && return 0
  defaults read "$old" >/dev/null 2>&1 || return 0
  if defaults export "$old" - 2>/dev/null | defaults import "$new" - 2>/dev/null && defaults read "$new" >/dev/null 2>&1; then
    defaults delete "$old" >/dev/null 2>&1 || true
  fi
  return 0
}

# callrec_retire_old_agents KIND: boots out this install's agents of KIND (app or updater) that carry
# an old id, and removes their plists. Never call it for "updater" from a run the old updater
# started: booting out the agent a script runs in kills that script (auto-update.sh uses
# callrec_retire_old_updaters, which leaves its own agent for last).
callrec_retire_old_agents() {
  local l
  for l in $(callrec_old_agents "$1"); do
    launchctl bootout "gui/$(id -u)/$l" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/$l.plist"
    echo "• removed the LaunchAgent the app had under its old id ($l)"
  done
}

# callrec_retire_old_updaters: for auto-update.sh, once it holds the lock. After the app's id changed,
# an update installs the updater's agent under the new id next to the old one, which is running that
# very update and so can't be removed by it. The next run of either does it here: only once today's
# agent is loaded (else the old one is all this Mac has, and stays), every old updater agent is
# booted out and its plist removed. Returns 10 when this run was itself started by an old agent:
# its plist is removed, and the caller must let go of the lock and boot out its own agent
# ($XPC_SERVICE_NAME, as launchd names it) as the last thing it does, since that ends the run.
callrec_retire_old_updaters() {
  local cur="$CALLREC_ID.updater" me="${CALLREC_AGENT:-${XPC_SERVICE_NAME:-}}" uid l own=0 old
  old="$(callrec_old_agents updater)"
  [ -n "$old" ] || return 0
  uid="$(id -u)"
  if ! launchctl print "gui/$uid/$cur" >/dev/null 2>&1; then
    # (its plist is there but it didn't load when the update installed it: once more)
    [ -f "$HOME/Library/LaunchAgents/$cur.plist" ] || return 0
    launchctl bootstrap "gui/$uid" "$HOME/Library/LaunchAgents/$cur.plist" 2>/dev/null || true
    launchctl print "gui/$uid/$cur" >/dev/null 2>&1 || return 0
  fi
  for l in $old; do
    if [ "$l" = "$me" ]; then own=1; else launchctl bootout "gui/$uid/$l" 2>/dev/null || true; fi
    rm -f "$HOME/Library/LaunchAgents/$l.plist"
    echo "$(date '+%F %T') removed the updater's LaunchAgent under the app's old id ($l); $cur runs the updates now"
  done
  [ $own = 0 ] || return 10
}
