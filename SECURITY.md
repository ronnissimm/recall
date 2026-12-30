# Security

## Reporting a problem

Please don't open a public issue. Use GitHub's **Security → Report a vulnerability** on this repo (a private advisory), or tell a maintainer directly.

## Updates: what is trusted

- **Trusted:** the release signing keys, which are ssh keys held by the maintainers (in Secretive, so each signature takes a Touch ID).
- **Not trusted for code:** GitHub itself, and anyone who can push to the repo. A Mac that is already installed only installs a commit that carries a `release/<date>-<time>-<sha>` tag signed by a key pinned on that Mac.
- **The first install trusts what you clone.** The README installs the latest `release/*` tag, and the installer starts its update copy at the commit it runs from, not at whatever is newest on `main`. To check the release before you run it, see README → Install → *Check what you install*.

How a Mac decides (`select_release_target` in `scripts/updater-lib.sh`, tested by `test/updater/run.sh`):

- Only tags named `release/<8 digits>-<4 digits>-<7 hex>` are looked at, all of them, however many there are.
- A tag counts only if it is an annotated tag whose signature is an **ssh** signature by a pinned key, for the `git` namespace. PGP and X.509 signatures are refused even if gpg is installed and trusts them, and the user's own git config is not read.
- The signature covers the tag's own name, and that name must be the one it is published under and end in its commit's short sha. So a tag the key signed for anything else (a test tag, a tag in a fork) can't be pushed again as a release.
- The tagged commit must be on `origin/main` and ahead of what the Mac has: never backwards, never onto a rewritten history.
- A signed release may name a new repo in `scripts/update-source`; the Mac then follows that repo, still only installing releases signed by its pinned keys (docs/DETAILS.md → *Moving to another repo*). Only a key that can already release to the Mac can move it. It moves only once it has installed that release, and from the new repo it takes only a release whose signed name is later than that one's: there is no shared history to go forward on, so the name keeps an older signed release from being brought back there. A Mac that can't tell which release it runs (no signed release on or before its build) doesn't move.
- Running `scripts/install.sh` by hand makes the Mac follow the repo of the copy it runs from (it clones its update copy again when that followed another repo) and pins that copy's `scripts/release-signers`. So installing from a fork hands the Mac's updates to whoever signs the fork's releases: install only from a copy you trust, as for the first install.
- The new scripts must parse before they are taken, and the install waits until no call is being recorded or filed.

**What someone with push access can still do:** stop updates, not run code. They can delete or move release tags, or force-push `main` so that new releases are no longer ahead of a Mac's copy. The log (`~/Library/Logs/CallRecorder/update.log`) says when the newest signed release isn't on `main` or `main` doesn't fast-forward. They can also hold a Mac back on a signed release it hasn't moved past yet, or bring a release that was withdrawn back: **a signed release can't be taken back.** Deleting its tag doesn't stop anyone from pushing it again (its commit stays on `main` after a revert), so a bad release is fixed by signing a newer one, which every Mac moves to.

Releases are signed with `scripts/sign-release.sh`, which shows everything since the last release (who committed what, and which files) and signs only after the maintainer says it has been read: anyone who can push to `main` can put a commit there just before a release.

## The pinned keys

Each Mac copies `scripts/release-signers` into `~/Library/Application Support/CallRecorder/updater/allowed_signers` when someone runs `scripts/install.sh` by hand. **An update never changes that file.** (The one exception: a Mac with no keys pinned at all, installed before signed releases existed, pins them on its next update; it was already running that code unsigned.) With no keys pinned, the updater installs nothing and says so in the log. `touch ~/Library/Application\ Support/CallRecorder/updater/allow-unsigned` makes such a Mac follow `main` unsigned again; don't, unless you own the repo and every key that can push to it.

### Adding, rotating or revoking a key

Changing `scripts/release-signers` in the repo does **not** reach installed Macs. On each Mac, one of:

- **Reinstall by hand** from a checkout of the latest release whose `scripts/release-signers` has the new list (`git fetch -q --tags --force origin && git checkout -q "$(git tag -l 'release/2*' | sort | tail -1)"`; the README's install leaves the clone on a tag, where `git pull` doesn't work): `scripts/install.sh --no-build`. It re-pins the keys and prints them. `--no-build` keeps the installed app only when it is that checkout's version; otherwise the installer builds it anyway, so the app and its pipeline never come from two versions.
- **Edit the file** `~/Library/Application Support/CallRecorder/updater/allowed_signers`: one key per line, in ssh "allowed signers" format, for example `release namespaces="git" ssh-ed25519 AAAA…`. Keep it mode 600.

New installs check the first release they take against the key written in `install`, the one-line installer, so a key change goes in `SIGNERS` there too, in the same release (`test/updater/bootstrap.sh` checks the two match).

To rotate: add the new key next to the old one in `scripts/release-signers` and `install`, re-pin every Mac, then remove the old key the same way. Until a Mac drops a key, that key can still release to it, so a stolen key has to be removed from every Mac by hand.

## The app's local signing identity

The installer makes a self-signed code-signing identity on each Mac (`scripts/make-signing-identity.sh`) and signs every build with it, so macOS keeps the Screen Recording, Microphone and Contacts permissions across rebuilds. Rebuilds happen unattended (automatic updates), so the keychain holding that identity has its password stored next to it (`~/Library/Application Support/CallRecorder/signing/kcpass`, mode 600).

**This means any program running as you can sign its own code as Call Recorder** and get the permissions you granted Call Recorder. It needs to be running on your Mac as your user already, so this widens what malware there can do; it does not let anyone in from outside. `scripts/uninstall.sh` deletes the identity. Deleting `signing/` makes a new identity at the next install, and you grant the permissions again.

## Other things worth knowing

- The deploy key (`--deploy-key`, for private forks) is a read-only key for one repo, kept in `updater/deploy_key` (mode 600), with GitHub's host key pinned.
- The Python packages come from PyPI, each file checked against a hash: `requirements.lock` pins the packages in `requirements.txt` and every package they depend on, and pip itself is pinned in `requirements-pip.lock`. `install.sh` installs with `--require-hashes` and takes wheels only, so a package changed on PyPI after the lock was written is refused. The Whisper model (`mlx-community/whisper-large-v3-turbo`) and the speaker model (`speechbrain/spkrec-ecapa-voxceleb`, a PyTorch checkpoint) are downloaded from Hugging Face the first time they are needed, each at one fixed revision (`pipeline/model_pins.py`), and after that the copy on the Mac is used. A `whisperModel` you set yourself is not pinned.
- The CI workflow (`.github/workflows/ci.yml`) is written for GitHub's hosted Macs and holds no secrets; it runs only where Actions is enabled for the repo, and maintainers run the same tests on their own Macs before a release. Don't point it at a self-hosted runner while it runs on pull requests: in a public repo that runs anyone's fork on that machine.
- **Build it myself / Fix it myself** (`scripts/build-feature.sh`) works in a fresh clone of `main`, which is not a signed release, inside the AI's own sandbox. The script's own git commands run outside that sandbox, so it stops if the clone's `.git/config`, `.git/hooks` or `.git/info/attributes` changed while the AI worked, and runs them with hooks off.
- With OpenAI's Codex, the guards on Notion, Gmail and calendar tools are hooks that Codex runs, and how Codex treats hooks has changed between releases. `codex_shim.TESTED_TO` is the newest Codex the guards were run against end to end. On a newer one, a session that only a guard holds back is not started (the call waits, and Settings says why) until Call Recorder is updated; sessions with only file tools still run, as the recorder checks those itself. `allowUntestedCodex: true` in the settings file runs them anyway; a shared `--profile` can't set it.
- Every headless AI session runs with a fixed tool list; ARCHITECTURE.md → *Every headless session and its guard* lists them all. See also [docs/GUIDE.md](docs/GUIDE.md) → *Privacy and security* and *Set up by talking to Claude*.
- One session can write to Gmail: the one that saves a follow-up as a Gmail draft, started only when you click **Follow-up** (or **Edit first** on the card for a guest who hasn't joined). Its only tool is `create_draft`, once, and a hook (`pipeline/draft_guard.py`) replaces whatever the model passes with the draft the recorder built: the addresses it checked, the subject and the text. Nothing is sent.
- One session can send an email: the one behind **Send email** on the card for a guest who hasn't joined, started only by that button (`pipeline/late_guest.py`; `lateGuestSend: false` or `lateGuest: false` rules it out). Its only tool is the Gmail connector's `send_message`, once; the same hook puts in the recorder's own input: the guests' addresses, checked again against the calendar invite, and the subject and text shown on the card. A text goes out at most once per call, and no try whose outcome isn't known is repeated. With Codex nothing is ever sent, only drafted.
- One session reads your sent mail (up to 20 threads, about weekly, for the email style). Mail quotes other people, so it can only run the recorder's own sent-mail search and read threads by id, and it answers fixed fields from which the recorder builds the description (`pipeline/email_style.py`).
- The brief's lookups include read-only tools found in your other connected MCP servers, turned on by tool name (`pipeline/discover_tools.py`). The people on the invite are sent to those servers, and what they return is untrusted text that enters the brief: the lookup session has only read tools, the brief is shown only on your screen, and only the filing session (never the session that drafts the follow-up email) sees it, to put it on the call's page: all of it only when the page stays the owner's, else only who the guest is and what their company does (`pipeline/prep.py`). A server's off switch is in **Settings → Before a call → Other sources**.
- The follow-up email draft normally comes from the analysis session, which has only file tools (no Notion, calendar or mail). When that session runs and finishes, a draft from the filing session is dropped; when it stops cleanly without finishing, the draft is dropped too. Two cases still keep a draft written by a session that also has Notion and calendar tools: the analysis session failing (out of turns, an API error) rather than stopping, and a later attempt at the same call, which runs as one session once `summary.md` and `notes.json` exist. What the call says can steer that draft. Its recipients are only addresses the recorder already has for the call (the calendar invite, the Contacts card), and it only ever opens as a draft for you to read: nothing is sent until you press Send.
- The Notion guard reads each string a filing session writes, not the page Notion makes from it. A link that a later edit turns into an image by adding only a `!` in front would not be seen. Citations with words are read word by word: a two-part host name such as `acme.com` among words passes, a three-part or hyphenated one is refused.
