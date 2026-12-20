# Contributing

Thanks for helping. How the pieces fit is in [ARCHITECTURE.md](ARCHITECTURE.md); the threat model is in [SECURITY.md](SECURITY.md).

## Working on it

- Develop in your own clone, not in `~/Library/Application Support/CallRecorder/src` (that is the updater's copy).
- `scripts/install.sh --no-auto-update` installs your working copy on your own Mac. Leave out `--no-auto-update` and your Mac moves to the next signed release once one is made, from the repo your copy was cloned from: installed from a clone of your fork, the Mac follows the fork (only releases signed by the keys in its `scripts/release-signers`, so none until the fork signs one) until you install from a clone of upstream again.
- Never commit keys, a `deploy_key`, or anyone's settings file (`.gitignore` covers the usual names), and keep real names, emails and Notion links out of code, tests and commit messages.

A new or changed release key goes in `scripts/release-signers` and in `SIGNERS` in `install`, the one-line installer; `test/updater/bootstrap.sh` checks they match.

## Build it for everyone

Call Recorder is used by many people with different calls, tools and habits. A change should serve all of them, not only the setup of whoever asked for it:

- Start from the need behind the request, not the one person's workflow. "Put my action items in my Apple Note" is one way to meet "collect a call's action items somewhere I already look": build the general need, and the request becomes one setting of it.
- Don't hard-code one person's choices (whose items, which order, which language, which folder, which app). Make a real choice a setting in `Config.swift` with a default that keeps today's behaviour, and show it in Settings if people will want to change it.
- Work with every destination (Notion, Obsidian/folder, Apple Notes, webhook, script) and both AIs (Claude Code, Codex) where the feature makes sense, or have a reason it doesn't, written in the pull request. Logic shared by destinations belongs before them, not inside one.
- An answer to an open question that is a matter of taste (whose items, how many, newest first or last) is one person's preference: make it a setting with a sensible default, don't build the asker's answer in.
- Nothing keyed to one person's name, address, meeting, company or language (titles and labels follow the app's language setting); match people by who they are, not one email address, since one person often has several.
- No setup only one Mac can do: a manual per-Mac install step, a private app API, or one macOS version. If something must be installed, the app guides it.
- A new setting people will want to change appears in the Settings window, not only in the settings file or Set up with Claude.
- Copies of a call's content in a new place follow the call's sharing: when a call turns personal or private, or stops going to that destination, its copies there go too.
- One change per pull request. A fix found on the way goes in a pull request of its own.
- The smallest version that is still general beats a big one. If a general version is too big for one pull request, build the general core and leave the rest as an open question.

`scripts/build-feature.sh` (Build it myself) asks the AI to check this, and the pull request's notes say who the change is for.

## Tests

```bash
test/updater/run.sh            # the updater's release choice and lock; offline, about 20 s
test/updater/move.sh           # moving Macs to another repo, end to end; offline
test/updater/rename.sh         # a Mac installed under another bundle id moves to today's; offline
test/updater/bootstrap.sh      # the one-line installer (./install) picks only signed releases; offline
scripts/test-swift.sh          # Swift tests (swift test, also with only the Command Line Tools)
python3 -m pytest test -q -n auto   # pipeline tests (needs pytest, pytest-xdist, numpy, cryptography)
bash -n scripts/*.sh           # scripts parse
```

`.github/workflows/ci.yml` runs all of these on a hosted macOS runner for pushes to `main` and pull requests, wherever GitHub Actions is enabled for the repo (in a fork, turn it on under the Actions tab). Maintainers run them on their own Macs too, and a release doesn't depend on a GitHub run. A change to the update checks (`scripts/updater-lib.sh`) needs a test in `test/updater/run.sh` (or `move.sh`, for `auto-update.sh`) that fails without it.

## Install and update scripts

- `scripts/updater-lib.sh` holds what the updater, installer and uninstaller share: tag verification, the release choice, the lock and the idle check. Keep it free of side effects when sourced.
- Macs that are already installed run their **old** `auto-update.sh` to fetch a release, then the **new** `install.sh --update` from it. A change must work with that hand-over: keep `install.sh --update` and `auto-update.sh --idle` working, never take the updater's lock in `--update` mode (the updater holds it), never change the pinned signers on `--update`, and in `--update` mode change nothing the running app uses (the settings, the pipeline, the app) before `stop_app` has found it idle. The venv is the one exception: `setup_venv` only adds or upgrades packages (or makes a whole new venv next to the old one and swaps it in), and runs before the build so the app isn't stopped for a long install.
- The app's bundle id (also its LaunchAgent's label) is named in three places only: `CALLREC_ID` in `scripts/updater-lib.sh`, `resources/Info.plist` and `AppController.agentLabel`; `test/test_app_id.py` keeps them the same. Avoid changing it: macOS ties the granted permissions to the bundle id, so every installed Mac must grant Screen Recording, Microphone, Notifications, Calendar and Contacts once more. If it must change, change those three and add a What's new note; installed Macs move by themselves (docs/DETAILS.md → *When the app's id changes*, tested by `test/updater/rename.sh`), and no script may name the old id.

## Swift app

- `swift build`, then `scripts/test-swift.sh`. A change to what gets recorded or asked about needs a test in `Tests/CallRecorderTests/DetectionTests.swift` that fails without it.
- Useful without installing: `.build/release/CallRecorder --detect` (what the detector sees now) and `--ask-test` (the popup). `--record-test` needs the Screen Recording permission, which macOS gives to the installed app, not to a fresh build: install with `scripts/install.sh --no-auto-update` to try a real recording.
- Delete test recordings when you are done (`~/CallRecordings/_record-test` and any call folder you made).
- A new setting is a property with a default in `Config.swift`, a line in `pipeline/setup.md` if the setup conversation should know about it, and a check in `pipeline/cfg.py` if it can be wrong.

## Pipeline (Python)

- Tests run offline with a temporary home folder: `python3 -m pytest test -q` (pytest, numpy and cryptography are enough; no Whisper or torch).
- Try the whole thing without a real call: `test/make_fake_call.py <folder>` builds a synthetic call with two text-to-speech voices; `CALLREC_NOTION_URL=<a scratch database link> pipeline/process.sh <folder>` files it (the override replaces both the team database link and its id from your settings). Use a scratch Notion database, never a real one, and delete the folder and the page afterwards.
- The filing session reads untrusted text. Anything it may newly do needs a rule in `pipeline/notion_guard.py` or `pipeline/session_settings.py` and a test that fails without it; update `test/snapshots/session_settings.json` on purpose, never to make a test pass.
- `prompt.md` is the session's instructions: keep headings in English (other Macs look for them) and keep the steps consistent with the guard, or the session will be refused what the prompt tells it to do.

## Adding an integration

Everything Call Recorder can connect to is listed once, in `ITEMS` in `pipeline/integrations.py`. One entry gives its row in Settings (in the part of a call it belongs to: add its id to `SettingsSection.byID` in `SettingsView.swift`), the first run, Home's line when it breaks and the setup conversation's guide (`{{INTEGRATIONS}}` in `pipeline/setup.md`) the new integration:

- `id` (lower case and `-`; it goes on `setup-with-claude.sh --connect <id>`), `group` (an existing one where it fits), `name`, and `what` (one sentence for the owner).
- `status(c, ctx)` returns `(state, detail)`: `"on"`, `"off"`, `"problem"` (set up but not working) or `"unknown"`, and a few plain words. Read only the settings and files on this Mac, quickly and offline: it runs every 20 seconds while the window is open. Connector states come from the last setup check (`connector(ctx, "<claude.ai connector name>")`). No names, links or other personal data in `detail`.
- `connect`: `"claude"` with an `ask` (the first message of the setup conversation, or a function of the settings that returns it), `"connectors"` for a claude.ai connector, or `""`.

Then the usual: settings keys in `Config.swift`/`cfg.py check`/`setup.md`, and a case in `test/test_integrations.py`.

## Logs (for a bug report)

All in `~/Library/Logs/CallRecorder/` unless said otherwise. Times are local; app.log and brief.log lines and pipeline.log's run lines also give the UTC offset.

| File | What | Kept |
|---|---|---|
| `app.log` | The app: detection, recording, filing runs, briefs, notices. `ERROR`/`WARN` after the time marks problems; `[<call folder>]` marks a line about one call. | 5 MB, then `app.log.1` |
| `brief.log` | Each brief's steps: how many guests, which sources and lookups ran, how each AI run ended and how long it took. | 500 KB, then `.1` |
| `update.log` | The updater (fetch, install, why it waited). | 1 MB, then `.1` |
| `stderr.log` | Crashes and framework warnings only. | emptied past 5 MB |
| `pipeline.log` in a call's folder | That call's filing: timed steps, the sessions, and one `=== … exit N after S s` line per run. | with the call |

To follow one call: `grep '\[2026-12-14_1602_Zoom\]' app.log`, then its `pipeline.log`. Problems: `grep -E ' (ERROR|WARN) ' app.log`. An exit code's name is in `Sources/CallRecorder/PipelineExit.swift` (`app.log` already prints it).

What never goes in a log: what was said on a call or its summary (a call's notice is logged by its title and length), a meeting's passcode or token, a full email address (only `…@domain`), what a brief's lookups found. Keep it that way when you add a line: log counts, names of steps and sources, exit codes and durations.

## Releasing

Maintainers whose key is in `scripts/release-signers` (and pinned on the Macs, see SECURITY.md):

1. Merge to `main` and run the tests above on your Mac (or check the workflow's run is green, where Actions is on). A change users would notice carries a note in `whats-new/` (see its README): the app shows the new notes once after the update. `sign-release.sh` warns when a release adds none.
2. `scripts/sign-release.sh` signs a `release/<date>-<time>-<sha>` tag for `origin/main` and pushes it. It refuses uncommitted changes and a `HEAD` that isn't `origin/main`, shows every commit since the last release that verifies (signed by your key or one pinned on your Mac: a `release/*` tag anyone pushed doesn't count), with terminal control characters taken out, and signs only once you say you have read them (pull only what you have read: anyone who can push can add a commit), and checks the tag the same way the Macs will.
3. Macs install it within about 3 hours, while idle. Watch `~/Library/Logs/CallRecorder/update.log` on one.

If `requirements.txt` changed, make `requirements.lock` again (the command is in its first lines; `test/test_requirements.py` checks the two agree): the installer installs only from the lock, with every file's hash checked. Every Mac reinstalls its Python packages on that update, so test the new lock on a clean venv first, on a Mac.

Repo settings the docs count on, which a new GitHub repo doesn't have until someone turns them on: private vulnerability reporting (SECURITY.md sends reporters there), secret scanning with push protection, a ruleset on `main` (no force-push) and on `refs/tags/release/*` (no update or delete), and approval required before workflows run on pull requests from forks.
