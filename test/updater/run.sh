#!/bin/bash
# Offline tests for the updater's "which release do I install" logic (select_release_target and
# verify_release_tag in scripts/updater-lib.sh) and its lock. Builds throwaway repos and ssh keys
# in a temp folder, touches nothing else, needs no network.   Run: test/updater/run.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="${CALLREC_LIB:-$ROOT/scripts/updater-lib.sh}"   # (a mutated copy, for checking the tests can fail)
# shellcheck source=../../scripts/updater-lib.sh
. "$LIB"
# (Never on without a temp folder: HOME below would be "/home", and the tests would reach real files.)
T="$(mktemp -d "${TMPDIR:-/tmp}/callrec-updater-test.XXXXXX")" && [ -n "$T" ] && [ -d "$T" ] || { echo "could not make a temp folder"; exit 1; }
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_TERMINAL_PROMPT=0
mkdir -p "$HOME"
git config --global user.name "Test"; git config --global user.email "test@example.invalid"
git config --global init.defaultBranch main; git config --global advice.detachedHead false

# A fake gpg that calls every signature good: a PGP-signed tag must still be refused.
mkdir -p "$T/bin"; cat > "$T/bin/gpg" <<'G'
#!/bin/sh
cat >/dev/null
echo "[GNUPG:] NEWSIG"
echo "[GNUPG:] GOODSIG 0123456789ABCDEF Mallory <m@example.invalid>"
echo "[GNUPG:] VALIDSIG 0123456789ABCDEF0123456789ABCDEF01234567 2026-12-02 1700000000 0 4 0 22 10 00 0123456789ABCDEF0123456789ABCDEF01234567"
echo "[GNUPG:] TRUST_ULTIMATE 0 pgp"
echo "gpg: Good signature from Mallory" >&2
exit 0
G
chmod +x "$T/bin/gpg"; export PATH="$T/bin:$PATH"

ssh-keygen -q -t ed25519 -N '' -C pinned -f "$T/pinned"
ssh-keygen -q -t ed25519 -N '' -C other -f "$T/other"
echo "release namespaces=\"git\" $(cut -d' ' -f1,2 "$T/pinned.pub")" > "$T/signers"
echo "release namespaces=\"file\" $(cut -d' ' -f1,2 "$T/pinned.pub")" > "$T/signers-wrongns"
printf '# only a comment\n\n' > "$T/signers-comments"; : > "$T/signers-empty"

PASS=0; FAIL=0; N=0
ok()   { PASS=$((PASS + 1)); echo "ok   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL $1${2:+: $2}"; }
fresh() {   # a new upstream with one commit, and a Mac's clone of it
  rm -rf "$T/up" "$T/mac"
  git init -q "$T/up"; git -C "$T/up" commit -q --allow-empty -m c0
  git clone -q "$T/up" "$T/mac"
}
commit() { git -C "$T/up" commit -q --allow-empty -m "$1"; git -C "$T/up" rev-parse HEAD; }
name()   { N=$((N + 1)); printf 'release/20261202-%04d-%s' "$N" "${1:0:7}"; }
stag()   { git -C "$T/up" -c gpg.format=ssh -c "user.signingkey=$1" tag -s -m release "$2" "$3"; }
fetch()  { git -C "$T/mac" fetch -q --force origin '+refs/heads/main:refs/remotes/origin/main' '+refs/tags/release/*:refs/tags/release/*'; }
head_of_mac() { git -C "$T/mac" rev-parse HEAD; }
expect() {   # expect <description> <wanted commit> [signers] [base] [floor]
  local got rc
  got="$(select_release_target "$T/mac" "${3:-$T/signers}" "${4:-HEAD}" "${5:-}" 2>"$T/log")"; rc=$?
  if [ $rc = 0 ] && [ "$got" = "$2" ]; then ok "$1"; else bad "$1" "wanted ${2:0:7}, got '${got:0:7}' (exit $rc; $(tr '\n' ' ' < "$T/log"))"; fi
}
expect_refused() {   # expect_refused <description> <signers>
  local got rc
  got="$(select_release_target "$T/mac" "$2" HEAD 2>/dev/null)"; rc=$?
  if [ $rc = 2 ] && [ -z "$got" ]; then ok "$1"; else bad "$1" "exit $rc, printed '$got'"; fi
}
pgp_tag() {   # pgp_tag <name> <commit> [extra message line]: a tag object with a PGP signature block
  local obj
  obj="$(printf 'object %s\ntype commit\ntag %s\ntagger Mallory <m@example.invalid> 1700000000 +0000\n\nrelease\n%s-----BEGIN PGP SIGNATURE-----\n\niQEzBAABCAAdFiEE\n=abcd\n-----END PGP SIGNATURE-----\n' \
    "$2" "$1" "${3:+$3$'\n'}" | git -C "$T/up" mktag)" || return 1
  git -C "$T/up" update-ref "refs/tags/$1" "$obj"
}

fresh; c1="$(commit c1)"; stag "$T/pinned" "$(name "$c1")" "$c1"; fetch
expect "signed by the pinned key: taken" "$c1"

fresh; base="$(head_of_mac)"; c1="$(commit c1)"; stag "$T/other" "$(name "$c1")" "$c1"; fetch
expect "signed by an unknown key: ignored" "$base"

fresh; base="$(head_of_mac)"; c1="$(commit c1)"; git -C "$T/up" tag "$(name "$c1")" "$c1"; fetch
expect "lightweight tag: ignored" "$base"

fresh; base="$(head_of_mac)"; c1="$(commit c1)"; git -C "$T/up" tag -a -m release "$(name "$c1")" "$c1"; fetch
expect "unsigned annotated tag: ignored" "$base"

fresh; base="$(head_of_mac)"; c1="$(commit c1)"; stag "$T/pinned" "$(name "$c1")" "$c1"; fetch
expect "pinned key, but signers file has the wrong namespace: ignored" "$base" "$T/signers-wrongns"

fresh; base="$(head_of_mac)"; c1="$(commit c1)"; pgp_tag "$(name "$c1")" "$c1"; fetch
expect "PGP signature that gpg calls good: ignored" "$base"

fresh; base="$(head_of_mac)"; c1="$(commit c1)"; pgp_tag "$(name "$c1")" "$c1" "-----BEGIN SSH SIGNATURE-----"; fetch
expect "PGP signature after an SSH header in the message: ignored" "$base"

fresh; base="$(head_of_mac)"; c1="$(commit c1)"
for t in release/latest release/99999999-9999-zzzzzzz "release/20261202-0001-${c1:0:7}-x" release/v2; do stag "$T/pinned" "$t" "$c1"; done; fetch
expect "junk tag names, even signed by the pinned key: ignored" "$base"

# The signature covers the tag object, not the ref name: a tag the key signed under another name is not a release.
fresh; base="$(head_of_mac)"; git -C "$T/up" checkout -q -b experiment; x1="$(commit "not for users")"
git -C "$T/up" -c gpg.format=ssh -c "user.signingkey=$T/pinned" tag -s -m "test build" test-build-7 "$x1"
git -C "$T/up" checkout -q main; git -C "$T/up" merge -q --ff-only "$x1"
git -C "$T/up" update-ref "refs/tags/$(name "$x1")" "$(git -C "$T/up" rev-parse refs/tags/test-build-7)"; fetch
expect "a tag signed under another name, pushed again as release/*: ignored" "$base"

fresh; base="$(head_of_mac)"; c1="$(commit c1)"; c2="$(commit c2)"; stag "$T/pinned" "$(name "$c1")" "$c2"; fetch
expect "signed release whose name is another commit's: ignored" "$base"

fresh; c1="$(commit c1)"; t1="release/20261202-0800-${c1:0:7}"; stag "$T/pinned" "$t1" "$c1"
stag "$T/other" "release/20261202-0900-${c1:0:7}" "$c1"; git -C "$T/up" tag "release/20261202-1000-${c1:0:7}" "$c1"; fetch
got="$(release_tag_at "$T/mac" "$T/signers" "$c1")"
if [ "$got" = "$t1" ]; then ok "release_tag_at: the release signed by a pinned key"; else bad "release_tag_at: the release signed by a pinned key" "wanted $t1, got '$got'"; fi

# newest_release_in: the release a build is or comes after (the floor of a move), by name, signed only.
fresh; c1="$(commit c1)"; t1="release/20261203-0100-${c1:0:7}"; stag "$T/pinned" "$t1" "$c1"; c2="$(commit c2)"
stag "$T/other" "release/20261203-0200-${c2:0:7}" "$c2"; c3="$(commit c3)"; t3="release/20261203-0300-${c3:0:7}"; stag "$T/pinned" "$t3" "$c3"; fetch
got="$(newest_release_in "$T/mac" "$T/signers" "$c2")"
if [ "$got" = "$t1" ]; then ok "newest_release_in: an unreleased commit gets the signed release before it"; else bad "newest_release_in: an unreleased commit gets the signed release before it" "wanted $t1, got '$got'"; fi
got="$(newest_release_in "$T/mac" "$T/signers" "$c3")"
if [ "$got" = "$t3" ]; then ok "newest_release_in: a release gets its own tag"; else bad "newest_release_in: a release gets its own tag" "wanted $t3, got '$got'"; fi
got="$(newest_release_in "$T/mac" "$T/signers" "$(git -C "$T/mac" rev-list --max-parents=0 origin/main)")"
if [ -z "$got" ]; then ok "newest_release_in: nothing signed on or before it: nothing"; else bad "newest_release_in: nothing signed on or before it: nothing" "got '$got'"; fi

fresh; c1="$(commit c1)"; good="$(name "$c1")"; c2="$(commit c2)"
for i in $(seq 1 220); do
  git -C "$T/up" tag "release/99999999-9999-$(printf '%07x' "$i")" "$c2"     # well-formed names that sort last
  git -C "$T/up" tag "release/zz-junk-$i" "$c2"
done
stag "$T/pinned" "$good" "$c1"; fetch
expect "440 junk tags sorting after the real release: the real one is still found" "$c1"

fresh; c1="$(commit c1)"; c2="$(commit c2)"; stag "$T/pinned" "$(name "$c1")" "$c1"; stag "$T/pinned" "$(name "$c2")" "$c2"; fetch
expect "two releases: the furthest one" "$c2"

fresh; c1="$(commit c1)"; c2="$(commit c2)"; stag "$T/pinned" "$(name "$c2")" "$c2"; fetch
git -C "$T/mac" merge -q --ff-only "$c2"
stag "$T/pinned" "$(name "$c1")" "$c1"; fetch            # a newer tag name on an older commit
expect "downgrade (signed tag on an older commit): ignored" "$c2"

fresh; c1="$(commit c1)"; stag "$T/pinned" "$(name "$c1")" "$c1"; fetch; git -C "$T/mac" merge -q --ff-only "$c1"
git -C "$T/up" checkout -q --orphan rewritten; git -C "$T/up" commit -q --allow-empty -m "rewritten history"
r1="$(git -C "$T/up" rev-parse HEAD)"; git -C "$T/up" branch -q -f main "$r1"; git -C "$T/up" checkout -q main
stag "$T/pinned" "$(name "$r1")" "$r1"; fetch
expect "main force-pushed to a new history, release signed on it: not taken" "$c1"

fresh; base="$(head_of_mac)"; git -C "$T/up" checkout -q -b side; s1="$(commit side1)"; git -C "$T/up" checkout -q main
stag "$T/pinned" "$(name "$s1")" "$s1"; fetch
expect "signed release on a commit not on main: ignored" "$base"

fresh; c1="$(commit c1)"; c2="$(commit c2)"; stag "$T/pinned" "$(name "$c1")" "$c1"; fetch
expect "no base: newest signed release on main" "$c1" "$T/signers" none

fresh; c1="$(commit c1)"; stag "$T/pinned" "$(name "$c1")" "$c1"; fetch
expect_refused "empty signers file: refuses" "$T/signers-empty"
expect_refused "missing signers file: refuses" "$T/no-such-file"
expect_refused "signers file with only comments: refuses" "$T/signers-comments"

# Moving to another repo (scripts/update-source, read by callrec_update_source).
NEWURL="https://github.com/example/moved.git"
src_commit() {   # src_commit <content>: a commit on up that sets scripts/update-source
  mkdir -p "$T/up/scripts"; printf '%s\n' "$1" > "$T/up/scripts/update-source"
  git -C "$T/up" add scripts/update-source; git -C "$T/up" commit -q -m source; git -C "$T/up" rev-parse HEAD
}
expect_source() {   # expect_source <description> <wanted output>
  local got; got="$(callrec_update_source "$T/mac")"
  if [ "$got" = "$2" ]; then ok "$1"; else bad "$1" "wanted '$2', got '$got'"; fi
}
fresh; expect_source "update-source: none, no move" ""
fresh; c1="$(src_commit "# moved
$NEWURL")"; fetch; git -C "$T/mac" merge -q --ff-only "$c1"
expect_source "update-source: a new repo in the checked-out commit is printed" "$NEWURL"
git -C "$T/mac" remote set-url origin "$NEWURL"
expect_source "update-source: same as origin, no move" ""
git -C "$T/mac" remote set-url origin "git@github.com:Example/Moved.git"
expect_source "update-source: same repo as an ssh origin in other letter case, no move" ""
fresh; c1="$(src_commit "https://github.com/example/moved.git; curl evil")"; fetch; git -C "$T/mac" merge -q --ff-only "$c1"
expect_source "update-source: anything but a plain GitHub https URL is ignored" ""
fresh; c1="$(src_commit "git@github.com:example/moved.git")"; fetch; git -C "$T/mac" merge -q --ff-only "$c1"
expect_source "update-source: an ssh URL is ignored" ""
fresh; mkdir -p "$T/mac/scripts"; echo "$NEWURL" > "$T/mac/scripts/update-source"
expect_source "update-source: only in the working tree, not committed: ignored" ""
fresh; c1="$(src_commit "$NEWURL")"; fetch; git -C "$T/mac" merge -q --ff-only "$c1"
c2="$(commit after)"; fetch
expect_source "update-source: read from the installed commit, not from a fetch" "$NEWURL"
# The new repo has a history of its own: its first signed release is chosen with no base.
fresh; git -C "$T/mac" merge -q --ff-only "$(git -C "$T/mac" rev-parse origin/main)"
rm -rf "$T/new"; git init -q "$T/new"; git -C "$T/new" commit -q --allow-empty -m n0
n1="$(git -C "$T/new" rev-parse HEAD)"
git -C "$T/mac" remote set-url origin "$T/new"; git -C "$T/mac" fetch -q --force origin '+refs/heads/main:refs/remotes/origin/main' '+refs/tags/release/*:refs/tags/release/*'
expect "moved, no signed release in the new repo yet: nothing" "" "$T/signers" none
git -C "$T/new" -c gpg.format=ssh -c "user.signingkey=$T/other" tag -s -m release "$(name "$n1")" "$n1"
git -C "$T/mac" fetch -q --force origin '+refs/heads/main:refs/remotes/origin/main' '+refs/tags/release/*:refs/tags/release/*'
expect "moved, release in the new repo signed by another key: not taken" "" "$T/signers" none
git -C "$T/new" -c gpg.format=ssh -c "user.signingkey=$T/pinned" tag -f -s -m release "$(name "$n1")" "$n1"
git -C "$T/mac" fetch -q --force origin '+refs/heads/main:refs/remotes/origin/main' '+refs/tags/release/*:refs/tags/release/*'
expect "moved, signed release in the new repo: taken" "$n1" "$T/signers" none
expect "moved, but with the usual base: the unrelated history is not taken" "$(head_of_mac)"
# While moving, the floor (the name of the release that asked for the move) keeps older releases out:
# someone who can push to the new repo puts an old signed release from the old repo on its main.
fresh; o1="$(commit o1)"; old="release/20260101-0000-${o1:0:7}"; stag "$T/pinned" "$old" "$o1"; o2="$(commit o2)"; floor="release/20261201-0000-${o2:0:7}"
rm -rf "$T/new"; git init -q "$T/new"; git -C "$T/new" fetch -q "$T/up" "refs/tags/$old:refs/tags/$old"
git -C "$T/new" update-ref refs/heads/main "$o1"
git -C "$T/mac" remote set-url origin "$T/new"; git -C "$T/mac" tag -l 'release/*' | xargs git -C "$T/mac" tag -d >/dev/null
git -C "$T/mac" fetch -q --force origin '+refs/heads/main:refs/remotes/origin/main' '+refs/tags/release/*:refs/tags/release/*'
expect "moved, no floor: an old signed release on the new main is taken" "$o1" "$T/signers" none
expect "moved, with the floor: an old signed release on the new main is not taken" "" "$T/signers" none "$floor"
n2="$(git -C "$T/new" commit-tree -p "$o1" -m n2 "$(git -C "$T/new" rev-parse "$o1^{tree}")")"; git -C "$T/new" update-ref refs/heads/main "$n2"
git -C "$T/new" -c gpg.format=ssh -c "user.signingkey=$T/pinned" tag -s -m release "release/20261210-0000-${n2:0:7}" "$n2"
git -C "$T/mac" fetch -q --force origin '+refs/heads/main:refs/remotes/origin/main' '+refs/tags/release/*:refs/tags/release/*'
expect "moved, with the floor: a release signed after it is taken" "$n2" "$T/signers" none "$floor"

# The lock shared by the updater, the installer and the uninstaller.
L="$T/lockdir/lock"
if callrec_lock "$L"; then ok "lock: taken when free"; else bad "lock: taken when free"; fi
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then bad "lock: a second process is kept out"; else ok "lock: a second process is kept out"; fi
callrec_unlock "$L"
# (A moment before the kill: killed before it has become sleep, the child would run this script's EXIT trap.)
sleep 30 & dead=$!; sleep 0.2; kill "$dead"; wait "$dead" 2>/dev/null
mkdir -p "$L"; echo "$dead" > "$L/pid"
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then ok "lock: taken over from a process that is gone"; else bad "lock: taken over from a process that is gone"; fi
rm -rf "$L"; mkdir -p "$L"
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then bad "lock: a fresh lock without a pid (older updater) is respected"; else ok "lock: a fresh lock without a pid (older updater) is respected"; fi

sleep 30 & other=$!
rm -rf "$L"; mkdir -p "$L"; echo "$other" > "$L/pid"
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then ok "lock: taken over when its pid now belongs to something else"; else bad "lock: taken over when its pid now belongs to something else"; fi
kill "$other" 2>/dev/null; wait "$other" 2>/dev/null
rm -rf "$L"; mkdir -p "$L"; echo $$ > "$L/pid"; callrec_started $$ > "$L/started"
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then bad "lock: a fresh lock held by a live process is respected"; else ok "lock: a fresh lock held by a live process is respected"; fi
echo "Mon Jan  1 00:00:00 2001" > "$L/started"   # the same pid, but not the process that took the lock
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then ok "lock: taken over when its pid was reused by another bash"; else bad "lock: taken over when its pid was reused by another bash"; fi
rm -rf "$L"; mkdir -p "$L" "$L.takeover"; echo "$dead" > "$L/pid"
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then bad "lock: a stale lock another run is taking over right now is left to it"; else ok "lock: a stale lock another run is taking over right now is left to it"; fi
touch -t 202001010000 "$L.takeover"
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L" && [ ! -d "$L.takeover" ]; then ok "lock: a takeover left over from a crash is cleared"; else bad "lock: a takeover left over from a crash is cleared"; fi
rm -rf "$L" "$L.takeover"
# A Mac that slept for a day in the middle of an update: the run that took the lock is still alive.
mkdir -p "$L"; echo $$ > "$L/pid"; callrec_started $$ > "$L/started"; touch -t 202001010000 "$L"
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then bad "lock: held for days by the live process that took it: respected"; else ok "lock: held for days by the live process that took it: respected"; fi
rm -f "$L/started"; touch -t 202001010000 "$L"   # (a lock from before "started" existed: by age, as before)
if bash -c '. "$1"; callrec_lock "$2"' _ "$LIB" "$L"; then ok "lock: an old lock without a start time is taken over after 12 hours"; else bad "lock: an old lock without a start time is taken over after 12 hours"; fi
rm -rf "$L"

# uninstall.sh waits for that lock: nothing is removed while an update or install holds it.
# (A fake HOME, and fake launchctl/pgrep/security first on PATH: nothing of the real Mac is touched.)
mkdir -p "$T/bin"
for c in launchctl pgrep security; do printf '#!/bin/sh\nexit 1\n' > "$T/bin/$c"; chmod +x "$T/bin/$c"; done
S="$HOME/Library/Application Support/CallRecorder"
bash -c 'sleep 30; :' & holder=$!   # a live bash, as an update or install would be
mkdir -p "$S/updater/lock" "$HOME/CallRecordings"; echo "$holder" > "$S/updater/lock/pid"; echo keep > "$S/config.json"
out="$(bash "$ROOT/scripts/uninstall.sh" < /dev/null 2>&1)"; rc=$?
if [ $rc = 1 ] && [ -f "$S/config.json" ] && [ -d "$S/updater/lock" ] && [[ "$out" == *"Nothing removed"* ]]; then ok "uninstall: refuses while the lock is held, removes nothing"; else bad "uninstall: refuses while the lock is held, removes nothing" "exit $rc: $out"; fi
out="$(bash "$ROOT/scripts/uninstall.sh" --dry-run < /dev/null 2>&1)"; rc=$?
if [ $rc = 0 ] && [ -f "$S/config.json" ] && [ "$(cat "$S/updater/lock/pid")" = "$holder" ]; then ok "uninstall --dry-run: leaves the lock and everything else alone"; else bad "uninstall --dry-run: leaves the lock and everything else alone" "exit $rc: $out"; fi
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
out="$(bash "$ROOT/scripts/uninstall.sh" < /dev/null 2>&1)"; rc=$?
if [ $rc = 0 ] && [ ! -e "$S" ] && [ -d "$HOME/CallRecordings" ]; then ok "uninstall: removes the Support folder when the lock is free, keeps the recordings"; else bad "uninstall: removes the Support folder when the lock is free, keeps the recordings" "exit $rc: $out"; fi
# Claude Code's records of the sessions that filed the calls (~/.claude/projects/<folder, as dashes>):
# listed (not asked about without a terminal), kept unless the owner says yes; other projects never.
enc() { printf %s "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
CALL="$HOME/CallRecordings/2026-12-05_1000_zoom-us"; mkdir -p "$S" "$CALL"; : > "$CALL/meta.json"
P="$HOME/.claude/projects"; mkdir -p "$P/$(enc "$CALL")" "$P/$(enc "$S")-refile" "$P/-Users-dana-code-web"
out="$(bash "$ROOT/scripts/uninstall.sh" < /dev/null 2>&1)"
if [[ "$out" == *"2 folder(s) in ~/.claude/projects"* ]] && [[ "$out" == *"$(enc "$CALL")"* ]] && [ -d "$P/$(enc "$CALL")" ] && [ -d "$P/-Users-dana-code-web" ] \
   && [[ "$out" != *"code-web"* ]]; then ok "uninstall: lists Claude Code's session records for the calls, keeps them unasked"; else bad "uninstall: lists Claude Code's session records for the calls, keeps them unasked" "$out"; fi
if [[ "$out" == *"defaults delete $CALLREC_ID"* ]] && [[ "$out" == *"huggingface"* ]]; then ok "uninstall: says how to remove the preferences and the Whisper model"; else bad "uninstall: says how to remove the preferences and the Whisper model" "$out"; fi
rm -rf "$P" "$CALL"

# The idle check counts a call folder's filing lock only while the run that took it is alive: the lock
# holds "<pid> <start time>" (pipeline/process.sh), so a pid reused after a crash doesn't count.
C="$HOME/CallRecordings/2026-12-06_0900_Google-Meet/.lock"; mkdir -p "$C"
sleep 30 & filer=$!; sleep 0.2
idle_is() {   # idle_is <description> <yes|no>
  local got=no; callrec_idle "$S" && got=yes
  if [ "$got" = "$2" ]; then ok "$1"; else bad "$1" "idle: $got, owner '$(cat "$C/owner")'"; fi
}
echo "$filer $(LC_ALL=C TZ=UTC ps -o lstart= -p "$filer")" > "$C/owner"; idle_is "idle: a live filing run (start time in UTC) is not idle" no
echo "$filer $(LC_ALL=C ps -o lstart= -p "$filer")   " > "$C/owner"; idle_is "idle: a live filing run (local time, padded as macOS pads it) is not idle" no
echo "$filer Mon Jan  1 00:00:00 2001" > "$C/owner"; idle_is "idle: a lock whose pid now belongs to another process is stale" yes
held="$filer $(LC_ALL=C TZ=UTC ps -o lstart= -p "$filer")"; kill "$filer" 2>/dev/null; wait "$filer" 2>/dev/null
echo "$held" > "$C/owner"; idle_is "idle: a lock whose run is gone is stale" yes
rm -rf "$HOME/CallRecordings/2026-12-06_0900_Google-Meet"

# Automatic updates off (autoUpdate false): runs don't check, unless Check now left its marker, used up once.
check_is() {   # check_is <description> <yes|no>
  local got=no; callrec_should_check "$S" && got=yes
  if [ "$got" = "$2" ]; then ok "$1"; else bad "$1" "checks: $got"; fi
}
mkdir -p "$S/updater"; [ -f "$S/config.json" ] && mv "$S/config.json" "$T/config.saved"
check_is "auto-update: no settings file: checks" yes
echo '{"autoUpdate": true}' > "$S/config.json"; check_is "auto-update: on: checks" yes
echo '{"ownerName": "Alex", "autoUpdate": false}' > "$S/config.json"; check_is "auto-update: off: doesn't check" no
: > "$S/updater/check-now"; check_is "auto-update: off, Check now clicked: checks" yes
check_is "auto-update: off: Check now counts for one run" no
echo '{not json' > "$S/config.json"; check_is "auto-update: unreadable settings: checks" yes
rm -f "$S/config.json"; [ -f "$T/config.saved" ] && mv "$T/config.saved" "$S/config.json"

# What uninstall.sh may delete from the recordings folder: only the app's own call folders.
R="$T/recs"; mkdir -p "$R/2026-12-01_1000_zoom-us" "$R/2026-12-02_1100_Google-Meet-2" "$R/2026-12-03_0900_Manual" "$R/_record-test" "$R/Tax returns" "$R/web-project" "$T/elsewhere"
: > "$R/2026-12-01_1000_zoom-us/meta.json"; : > "$R/2026-12-02_1100_Google-Meet-2/meta.json"; : > "$R/notes.txt"; : > "$T/elsewhere/meta.json"
: > "$R/web-project/meta.json"   # not named like a call: kept although it has a meta.json
ln -s "$T/elsewhere" "$R/2026-12-04_1200_link"
got="$(callrec_call_folders "$R" | sed "s#^$R/##" | LC_ALL=C sort | tr '\n' '|')"
if [ "$got" = "2026-12-01_1000_zoom-us|2026-12-02_1100_Google-Meet-2|_record-test|" ]; then ok "uninstall: only call folders count as recordings"; else bad "uninstall: only call folders count as recordings" "got '$got'"; fi

# install.sh run in a copy older than the installed version (a clone never pulled): refused before
# anything is touched. (Fake uname/launchctl/swift first on PATH: a broken check stops at "not an Apple-silicon Mac".)
for c in uname swift codesign brew curl; do printf '#!/bin/sh\necho x86_64; exit 1\n' > "$T/bin/$c"; chmod +x "$T/bin/$c"; done
rm -rf "$T/rel" "$T/clone" "$S"; mkdir -p "$T/rel/scripts"; cp "$ROOT/scripts/install.sh" "$ROOT/scripts/updater-lib.sh" "$T/rel/scripts/"
git init -q "$T/rel"; git -C "$T/rel" add -A; git -C "$T/rel" commit -q -m v1; git clone -q "$T/rel" "$T/clone"
git -C "$T/rel" commit -q --allow-empty -m v2; mkdir -p "$S"; git clone -q "$T/rel" "$S/src"
echo "$(git -C "$T/rel" rev-parse HEAD) v2" > "$S/version"
out="$(bash "$T/clone/scripts/install.sh" < /dev/null 2>&1)"; rc=$?
if [ $rc = 1 ] && [[ "$out" == *"is older than the Call Recorder installed"* ]] && [ "$(cut -c1-40 "$S/version")" = "$(git -C "$T/rel" rev-parse HEAD)" ]; then ok "install.sh: a copy older than the installed version is refused"; else bad "install.sh: a copy older than the installed version is refused" "exit $rc: $out"; fi
out="$(bash "$T/clone/scripts/install.sh" --allow-older < /dev/null 2>&1)"
if [[ "$out" != *"is older than"* ]] && [[ "$out" == *"Apple-silicon"* ]]; then ok "install.sh --allow-older: goes on"; else bad "install.sh --allow-older: goes on" "$out"; fi
echo "$(git -C "$T/clone" rev-parse HEAD) v1" > "$S/version"; git -C "$T/clone" commit -q --allow-empty -m mine
out="$(bash "$T/clone/scripts/install.sh" < /dev/null 2>&1)"
if [[ "$out" != *"is older than"* ]]; then ok "install.sh: a copy newer than the installed version goes on"; else bad "install.sh: a copy newer than the installed version goes on" "$out"; fi
if [[ "$out" != *"can't tell"* ]]; then ok "install.sh: a newer copy gets no warning"; else bad "install.sh: a newer copy gets no warning" "$out"; fi
# Installed from a history neither copy knows (say after a move to another repo): can't tell, so it warns.
git init -q "$T/other-hist"; git -C "$T/other-hist" commit -q --allow-empty -m elsewhere
echo "$(git -C "$T/other-hist" rev-parse HEAD) elsewhere" > "$S/version"
out="$(bash "$T/clone/scripts/install.sh" < /dev/null 2>&1)"
if [[ "$out" == *"can't tell whether this copy"* ]] && [[ "$out" == *"Apple-silicon"* ]]; then ok "install.sh: an installed version neither copy knows: warns and goes on"; else bad "install.sh: an installed version neither copy knows: warns and goes on" "$out"; fi
out="$(bash "$T/clone/scripts/install.sh" --allow-older < /dev/null 2>&1)"
if [[ "$out" != *"can't tell"* ]]; then ok "install.sh --allow-older: no warning"; else bad "install.sh --allow-older: no warning" "$out"; fi
# The project moved to another repo: the update copy follows the new one, and this copy (a clone of
# the old one, pulled up to the release that moved) names it in update-source: refused, says where to go.
git -C "$T/clone" remote set-url origin https://github.com/example/old.git
mkdir -p "$T/clone/scripts"; echo https://github.com/example/new.git > "$T/clone/scripts/update-source"
git -C "$T/clone" add -A; git -C "$T/clone" commit -q -m move
git -C "$S/src" remote set-url origin https://github.com/example/new.git; before="$(cat "$S/version")"
out="$(bash "$T/clone/scripts/install.sh" < /dev/null 2>&1)"; rc=$?
if [ $rc = 1 ] && [[ "$out" == *"this project moved to https://github.com/example/new.git"* ]] && [[ "$out" == *"git clone https://github.com/example/new.git"* ]] && [ "$(cat "$S/version")" = "$before" ]; then ok "install.sh: a clone of the repo this Mac moved away from is refused"; else bad "install.sh: a clone of the repo this Mac moved away from is refused" "exit $rc: $out"; fi
for f in --allow-other-repo --allow-older; do
  out="$(bash "$T/clone/scripts/install.sh" $f < /dev/null 2>&1)"
  if [[ "$out" != *"moved to"* ]] && [[ "$out" == *"Apple-silicon"* ]]; then ok "install.sh $f: a clone of the old repo goes on"; else bad "install.sh $f: a clone of the old repo goes on" "$out"; fi
done
git -C "$S/src" remote set-url origin git@github.com:example/old.git   # (the same repo, by ssh with a deploy key)
out="$(bash "$T/clone/scripts/install.sh" < /dev/null 2>&1)"
if [[ "$out" != *"moved to"* ]] && [[ "$out" == *"Apple-silicon"* ]]; then ok "install.sh: not moved yet (the update copy follows this copy's repo): goes on"; else bad "install.sh: not moved yet (the update copy follows this copy's repo): goes on" "$out"; fi

# --no-build keeps the installed app: only when it is this copy's version; otherwise it builds anyway.
mkdir -p "$HOME/Applications/CallRecorder.app"
echo "$(git -C "$T/clone" rev-parse HEAD) same" > "$S/version"
out="$(bash "$T/clone/scripts/install.sh" --no-build < /dev/null 2>&1)"
if [[ "$out" != *"building it anyway"* ]] && [[ "$out" == *"Apple-silicon"* ]]; then ok "install.sh --no-build: the installed app is this copy's version: not built"; else bad "install.sh --no-build: the installed app is this copy's version: not built" "$out"; fi
echo "$(git -C "$T/clone" rev-parse HEAD~1) older" > "$S/version"
out="$(bash "$T/clone/scripts/install.sh" --no-build < /dev/null 2>&1)"
if [[ "$out" == *"building it anyway"* ]]; then ok "install.sh --no-build from a newer copy: builds the app anyway"; else bad "install.sh --no-build from a newer copy: builds the app anyway" "$out"; fi
rm -rf "$HOME/Applications/CallRecorder.app"

# Which repo an update copy follows: https and ssh forms are the same repo, so is a change of letter case.
if [ "$(github_https git@github.com:example/Old)" = "https://github.com/example/Old.git" ] && [ -z "$(github_https /some/local/path)" ] \
   && callrec_same_repo https://github.com/Example/old.git https://github.com/example/old.git \
   && ! callrec_same_repo https://github.com/example/old.git https://github.com/example/new.git; then ok "github_https and callrec_same_repo"; else bad "github_https and callrec_same_repo"; fi

# sign-release.sh lists what a release adds since the last one that is really signed: a release/* tag
# anyone could push after a bad commit must not hide it. Nothing shown may drive the terminal.
rm -rf "$T/origin.git" "$T/maint"; git init -q --bare "$T/origin.git"; git clone -q "$T/origin.git" "$T/maint" 2>/dev/null
mkdir -p "$T/maint/scripts"; cp "$ROOT/scripts/sign-release.sh" "$ROOT/scripts/updater-lib.sh" "$T/maint/scripts/"
echo "release $(cut -d' ' -f1,2 "$T/pinned.pub")" > "$T/maint/scripts/release-signers"
git -C "$T/maint" add -A; git -C "$T/maint" commit -q -m "first release"
r1="release/20261201-0000-$(git -C "$T/maint" rev-parse --short=7 HEAD)"
git -C "$T/maint" -c gpg.format=ssh -c "user.signingkey=$T/pinned" tag -s -m release "$r1"
git -C "$T/maint" commit -q --allow-empty -m "$(printf 'bad change\033[2K\033[1A\302\233hidden')"
fake="release/20261210-0000-$(git -C "$T/maint" rev-parse --short=7 HEAD)"; git -C "$T/maint" tag -a -m release "$fake"
git -C "$T/maint" commit -q --allow-empty -m "after the fake release"
git -C "$T/maint" push -q origin main "refs/tags/$r1" "refs/tags/$fake" 2>/dev/null
rm -f "$S/updater/allowed_signers"
out="$(cd "$T/maint" && echo n | RELEASE_SIGNING_KEY="$T/pinned.pub" bash scripts/sign-release.sh 2>&1)"; rc=$?
if [ $rc = 1 ] && [[ "$out" == *"since $r1:"* ]] && [[ "$out" == *"bad change"* ]] && [[ "$out" == *"Not signed."* ]]; then ok "sign-release: lists everything since the last signed release, not since an unsigned release tag"; else bad "sign-release: lists everything since the last signed release, not since an unsigned release tag" "exit $rc: $out"; fi
if ! printf '%s' "$out" | LC_ALL=C grep -q "$(printf '[\033\233]')"; then ok "sign-release: no terminal control characters in what it shows"; else bad "sign-release: no terminal control characters in what it shows" "$(printf '%s' "$out" | od -c | head -20)"; fi

echo "$PASS passed, $FAIL failed"
[ $FAIL = 0 ]
