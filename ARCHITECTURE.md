# Architecture

What runs where, for people changing the code. Users start with the [README](README.md); the internals of each feature are in [docs/DETAILS.md](docs/DETAILS.md).

## App (Swift)

A menu-bar app with no windows of its own besides its main window (`WelcomeWindow.swift`: Home and Settings, What's new over Home, and a one-page first run) and a few small floating cards (`PopupCard.swift`). Everything is in `Sources/CallRecorder/`:

| File | What it holds |
|---|---|
| `main.swift` | Starts the app (or a command-line mode from `CLI.swift`). |
| `AppController.swift` | The state (`idle` / `recording`) and the 2-second loop: `tick` → `handleIdle` or `handleRecording`, the ask-first flow, `startRecording`, `stopRecording`, quitting safely. |
| `CallDetector.swift` | Reads the system (which process holds the mic, window titles, browser tabs) and says which calls are on. Pure rules over a `World` value, so tests can build their own world. |
| `Recorder.swift` | `Recorder` (ScreenCaptureKit streams: screen, call audio, mic) and `TrackWriter` (one audio file; copies and converts every buffer, keeps a running clock, fills gaps). |
| `VideoWriter.swift` | The screen video: an H.264 `.mp4` written from the stream's own frames, one frame size whatever is filmed, so a change of what is filmed doesn't end the file. |
| `ScreenShare.swift`, `RecordingBadge.swift` | Whether a call app is sharing the screen (told from the sharing apps' own small windows), and the red "● REC" pill shown while a call is recorded (kept out of screen sharing; a click opens the menu). |
| `PopupCard.swift` | Every floating card (Ready, Where should this call go?, Join, the brief, Explain and Summary, Record this call?): one content type (`CardContent`), one SwiftUI view, one panel that stacks them top-right under the REC badge. |
| `LateGuest.swift` | A guest who hasn't joined some minutes into a calendar meeting: tells who is there from speech on the call's sound and names on its screen (macOS's own recognition, nothing kept), and shows the card with the email; its settings card. |
| `MeetingJoin.swift`, `CalendarFeed.swift` | The Join card before calendar meetings: reads macOS Calendar (EventKit, read-only) every 20 s and the pasted calendar links (iCal, parsed on the Mac) every 10 min, finds the meeting link (https on the meeting services' own hosts only), shows it on a `PopupPanel`. |
| `ConnectorCalendar.swift` | The owner's Google Calendar through their claude.ai connector, or with Codex their ChatGPT Google Calendar app or Google's server (`pipeline/gcal.py`), for the Join card and the brief only when the Mac's Calendar can't give the meetings; read-only, and not read when the Mac's Calendar already has the same calendar. |
| `Brief.swift` | The brief when a call starts: who it is with (the calendar event now through `MeetingJoin.eventNow`, or the Contacts card), runs `pipeline/brief.py` and shows its answer on a `PopupPanel` (every card is kept out of screen sharing). The event's people also go into `meta.json` as `invitees`. |
| `NextCall.swift` | The next meeting with someone else on the invite (`MeetingJoin.soon`, every 30 s off the main thread), for Home's Next call card and the menu: Join, and the brief written ahead when it is ready. |
| `CallFolder.swift` | What is written into a call's folder: `meta.json` (written again when the meeting address, Contacts card, or the calendar event's title and invitees arrive; its `title` is the event's title, else the window's, never a bare address), the Contacts card, recovery after a crash; and deleting old screen videos (`deleteVideoAfterDays`). |
| `Processor.swift` | Runs `pipeline/process.sh` for a recorded call, with retries. |
| `Pipeline.swift`, `PipelineExit.swift` | Where the pipeline's Python and scripts are (the installed copy, or the source tree under `swift run`), and the exit codes of `process.sh` and `refile.py run` by name (`test/test_exit_codes.py` keeps the numbers equal). |
| `CallState.swift` | A call's state from the marker files in its folder (`CallState`, `CallMarkers`) and Home's `CallItem`: Home, the menu, the sign-in and the start-up resume read a call the same way. |
| `LivePanel.swift`, `LiveFeed.swift` | Live lines from new samples in each audio ring: one worker per recording while the Live transcript panel is open or the live feed is on. Closing the panel clears it; the recording stopping ends both. |
| `LiveTranscriber.swift` | Runs `pipeline/live_transcribe.py` while a call is recorded; stopped before the files are finished. |
| `Filing.swift`, `ClaudeSignIn.swift`, `Notifications.swift`, `StatusMenu.swift`, `Explain.swift` | Extensions of `AppController`, one per concern. |
| `Config.swift` | `config.json` merged over the defaults key by key (`callApps` entry by entry); the file holds only what differs. |
| `AI.swift` | Which AI writes the notes, Claude Code or Codex (`aiProvider`, or whichever is installed): the same rule as `pipeline/ai.py`, which also looks on `PATH` (`test/test_ai.py` keeps the fixed places the same); `install.sh` saves the choice and the paths, so the two agree after an install. |
| `Log.swift`, `PrivateFile.swift` | The app's log; files only the owner may read (written whole, mode 0600). |
| `SetupState.swift`, `CallTypesInfo.swift`, `RefilePlan.swift` | What the window shows from the settings and the pipeline's answers: what setup has set, the Call types card (`calltypes.py show`) and suggested types, the change-type card (`refile.py plan`). |
| `RedoSheet.swift` | Redo with another AI: the transcript to send (the owner may cut lines), what is sent, the new notes beside the current ones (summary, coaching, follow-up), and Keep, which files the call again with them (`redo.py`). Hidden while another app is in front. |
| `Routing.swift` | Where calls go in one sentence (`pipeline/calltypes.py summary`, kept until the settings file changes) for the notices, the Settings page and the menu; call titles without addresses. |
| `Suggest.swift` | Suggest a feature and Report a bug (the menu and Settings → AI and updates; a bug's **Fix it myself** gives the AI copies of the logs, `feedback.py collect-logs`): the idea, written up by the owner's AI (`pipeline/feedback.py write`: an idea with no tools, a bug from the logs), opened as a filled-in GitHub issue for the owner to post, the Ideas discussions to vote on, and **Build it myself** (`scripts/build-feature.sh` in Terminal). Nothing is posted from the app. |
| `WhatsNew.swift` | The "What's new" notes (`whats-new/*.md`, copied to Application Support by `install.sh`): shown once after an update, then from Settings → AI and updates → What's new. `whats-new-seen` lists the ones shown. |
| `WelcomeWindow.swift`, `MainModel.swift`, `MainView.swift`, `HomeView.swift`, `AllCalls.swift`, `AskCalls.swift`, `SettingsView.swift`, `Learned.swift`, `FirstRunView.swift` | The app window: its controller, the model behind it (read off the main thread every 3 s while it shows), and the SwiftUI views of Home, All calls (every call, by type or by search, and Ask about them), Settings (in four parts: Before a call, After a call, Recording, AI and updates, with What it has learned) and the first run. |
| `Integrations.swift` | The connections in each part of Settings and Home's line when one is broken, from `pipeline/integrations.py` (read off the main thread). |
| `MenuBarGroup.swift`, `Hotkey.swift`, `LiveAudio.swift` | The shared menu-bar icon, global shortcuts, the last 16 minutes of audio in memory. |
| `HeldAudio.swift` | With `recordAskedCallsFromStart` on: an asked-about call's sound (mic and the app's audio) held in memory only, at most the last 5 minutes, from when the call is first noticed until the answer; Record writes it at the front of the tracks, anything else zeroes the held stretches and releases them (`AppController.syncHeld`). |

### What gets recorded

This is the rule the app must never get wrong, so it lives in one place (`CallDetector.calls` and `CallDetector.status`) and is covered by `Tests/CallRecorderTests/DetectionTests.swift`:

```mermaid
flowchart TD
    A[every 2 s] --> B{an ask app, e.g. WhatsApp,<br/>holds the mic AND plays audio?}
    B -- yes --> C[popup: Record / Skip<br/>closes after 1 min or when the call ends]
    C -- Record, call still on --> R[record]
    C -- Skip / no answer --> N[nothing recorded;<br/>nothing else starts until that call ends]
    B -- no --> D{a call app holds the mic?<br/>Zoom, Teams, ...}
    D -- yes --> R
    D -- no --> E{a browser holds the mic AND<br/>has a meeting window or tab?}
    E -- yes, WhatsApp Web also open --> C
    E -- yes --> R
    E -- no --> A
```

While recording, `status` is checked every 2 s: an ask app's call that lasts four checks in a row (about 8 s; a voice note or a ring is shorter) stops the recording, and what the mic took of it meanwhile is cut off; a call recorded after asking ends 10 s after its app lets go of the mic (so the next call is asked about again); a call whose meeting can be told again (a Meet code or Zoom number, or a calendar event with a link that is still on) ends after `stopGraceSeconds` (8 s: leaving a call ends its recording within seconds), any other after `unknownStopGraceSeconds` (45 s, so a dropout doesn't split it). Going straight on to another meeting ends it without that wait (`MeetingMove.swift`): the recorded meeting's tab is gone and another meeting's is open; or another meeting's tab is in front, either playing sound (the browser's 🔊 in the window's title) or just after the browser let go of the mic for two checks or more; or, for the Zoom app, its process for the meeting (`CptHost`) is a new one after the sound stopped (each two checks in a row, the second with a fresh answer); or the app went quiet and another app is in a call. The next call's sound is held in memory from when the mic came back (or the first of those checks), goes at the front of its own recording (`nextHeld`) and is cut off the first one's files. A tab that goes from the recorded Meet room to a room on no calendar is a breakout room: the same call. After a call ends by itself, `TailTrim` (CallFolder.swift) cuts that wait off every track, at the same moment on each.

A call the owner left and rejoined is one call recorded in parts (`CallParts.swift`, `pipeline/merge_parts.py`). Once the browser has been asked for the address and the calendar has been looked at for a recording (and again when its address or event changes), the latest recording of the same meeting in the last 12 hours is its first part. A meeting is known by the room code or meeting number in its address (Meet, Zoom; other links such as Teams can't be compared and never match by themselves) and by the calendar event it matched, only one with a meeting link (the same event from the Mac's Calendar and the connector match by start and link). The same meeting and the same event: one call at any gap. Only the same meeting, or only the same event in the same app (and no two Meet window titles that name different meetings, nor a tab of another Zoom meeting opened since): within 20 minutes. A rejoin known only by its link is not one when the earlier recording ended inside its calendar event and that event was over before this one started (`meta.json`'s `eventEnd`): the next meeting in a standing room is a call of its own. Two different meetings or events, a manual recording, or a call recorded only after asking: never. Its meta.json says `continues` (that folder), the first part holds `.continued` while it records (so it isn't filed meanwhile: `process.sh` exits 26), the badge says "part N", the notice says it was added to the same call, and the menu offers "Not the same call" (a call of its own for the rest of that recording). Its own run (`merge_parts.py join`, exit 25) adds it to the first part's `.parts.json`, clears that call's filing, and the app files the first part again: every part transcribed, one transcript with a line where the owner was away (the audio analysis and screen stills cover the first part only), a page filed before goes to the Notion trash first (`retire`, through the same guarded trash session as `refile.py`), so the call ends up on one page. Recording stops when two status checks in a row, over `stopGraceSeconds` (or `unknownStopGraceSeconds` for a call that can't be told again), find the call quiet. A call too short to file whose meeting is known is kept 21 minutes (`.short`, not filed) so a rejoin adds to it, then deleted.

Rules of thumb for changes here: anything slow (AppleScript to a browser, Contacts) runs off the main thread and reports back to it; state is only touched on the main thread; `busy` is true while a start or stop is in flight, and nothing else starts then.

## Pipeline (Python)

Runs after each call, outside the signed app (`~/Library/Application Support/CallRecorder/pipeline/`, copied from `pipeline/` at install), so it can change without a rebuild. `process.sh <call folder>` does the steps in order and can be re-run; each finished step leaves a marker file.

```mermaid
flowchart LR
    L[live_transcribe.py<br/>during the call] -. .live/ .-> B
    A[mic.m4a, system.m4a, screen.mp4, meta.json] --> B[transcribe.py<br/>the rest + speakers.py]
    A --> S[frames.py --stills<br/>beside Whisper]
    B --> C[audio_features.py, frames.py --who]
    S --> C
    C --> D[build_prompt.py<br/>prompt.md + settings + routing]
    D --> E[filing session: claude -p<br/>session_settings.py: exact tools<br/>notion_guard.py: every Notion write checked]
    D --> A2[analysis session: claude -p<br/>file tools only, no MCP<br/>writes analysis/]
    A2 -- speakers.json, done.json --> E
    E --> F[Notion page, summary.md, feedback.md,<br/>notes.json, result.json, .filed]
    F --> G[review.py → review.html]
    F --> H[deliver.py: Markdown folder, Apple Notes, webhook]
```

| File | What it does |
|---|---|
| `process.sh` | The steps, the per-call lock, the two Claude sessions side by side (one time limit, copies the analysis files in), exit codes the app understands (17 = waiting for the other Mac, try again later). |
| `transcribe.py`, `vad.py`, `speakers.py`, `voice_lines.py` | Local Whisper, minus the lines it invents over room noise (loudness check + Silero VAD); who said each line (voice prints, signed lines shared through the team database); after filing, `speakers.py learn-call` learns voices named on two days that agree and makes the owner's print from the mic. |
| `vocab.py` | The names and words Whisper is given on every 30-second window so it spells them right: the invite's people and Contacts card, then the owner's `vocabulary`, their name and teammates. |
| `live_assist.py`, `live_speech.py` | Reads PCM from stdin, transcribes at each pause on this Mac and returns JSON lines to the panel; with `--feed`, also writes them to `live/feed.jsonl` and the owner's `liveFeedCommand`. Never writes to the call folder or sends anything. |
| `model_pins.py` | The exact revision of the Whisper and speaker models that `transcribe.py`, `speakers.py` and the installer load, so a changed model on Hugging Face is never picked up on its own. |
| `live_transcribe.py` | Whisper during the call (started by `LiveTranscriber.swift` with the recording), cached in `.live/`; `transcribe.py` reuses it and transcribes only the rest. |
| `audio_features.py`, `frames.py` | Delivery measurements and screen stills for the coaching feedback. |
| `trim_start.py` | Right after transcription, the talk before the guest joined (the owner's side waiting, banter) is left out of the transcript (`trimBeforeGuest`, on by default): only for a call whose invite names someone from outside (not the owner's `teammates`, nor anyone at the owner's or a teammate's company domain: the app writes the owner's own invite domains as `meta.json`'s `ownerDomains`); the AI, with no tools, reads the first 20 minutes and names the line where the meeting begins, and the script checks it (never past a line a guest's own voice said, nor past the first line of the first voice heard after 30 s, at least 30 s cut and 3 min kept; the labelled and rejoin copies of the transcript are cut too). Decided once (`.trim.json`); the whole transcript is kept as `.transcript-untrimmed.md`/`.json`, which no session may read. |
| `keyframes.py` | The key screenshots the session chose (`keyframes.json`), taken again from the video at full width for Notion (uploaded by `notion_guard.py`) and the other destinations. |
| `build_prompt.py`, `prompt.md` | The sessions' instructions (one `prompt.md`; each of the two parallel sessions gets a note saying which steps are its own); where this call goes (`routing`). |
| `session_settings.py` | The sessions' permissions: an exact allow list, deny rules, the hooks; the analysis session's (files in `analysis/` only, no Notion or calendar). Snapshot-tested. |
| `session_wait.py` | Read hook: holds the filing session's read of a file in `analysis/` the analysis session hasn't written yet (the analysis session never waits: it reads only what the recorder wrote, never `call.json`). When the analysis session reads `linkedin-matches.json`, it writes that file first (`connections.py`). |
| `notion_guard.py`, `notion_ids.py` | The hook that checks every Notion create, update and delete against what the recorder decided. Fails closed. |
| `search_guard.py` | The hook on web search (the analysis session and the brief, with `webLookup` on): a query goes through only when every word is a name, company, city or email domain of the people on the call (`people.py`'s rule: meta.json's invitees and Contacts card), rebuilt from those words, at most 12 a call. |
| `linkedin_guard.py` | The hook on Claude in Chrome for the brief (`briefLinkedIn`): only LinkedIn's people search and a guest's own profile, in a tab the brief made, then reading its text; every other Chrome tool refused, except choosing a browser when several are connected (the guard picks which). As a PostToolUse hook (`--post`) it notes the tabs and keeps the profile text for 7 days. |
| `people.py` | Who is on the call: the one trust rule the guards, the LinkedIn matches, the follow-up draft and the type hints share: meta.json's `invitees` (the calendar event's own list, written by the app) and the Contacts card, never the transcript or a session's lookups. `call.json`'s attendees (the filing session's) count only for a call recorded by an older app version, whose meta.json has no `invitees`. Free email providers are no company. |
| `hook_gate.py` | With Codex: runs each guard hook so that it fails closed (Codex lets a call through when a hook crashes or times out), and refuses any MCP tool no guard's matcher names. |
| `connections.py` | The owner's LinkedIn export (`linkedinConnections`), matched to one call: only the rows for the people on the call (meta.json's invitees and Contacts card, through `people.py`), without email addresses, go into `linkedin-matches.json` for the analysis session. |
| `meeting_removal.py`, `RemovalSheet.swift`, `DeletionBridge.swift` | **Delete call data…** on Home and All calls: previews the chosen files of one call, all its parts when it was rejoined. After confirmation the helper checks the inventory again under the filing lock, sets the files aside in a hidden folder, and deletes them for good; a run cut off midway is finished by the next one. Deleting only some files needs a filed call and keeps `result.json` (its Notion page); `.deleted-data.json` tells `refile.py` and `redo.py` that the transcript or notes are gone. Copies in Notion and other places, and what was learned, remain. |
| `cfg.py`, `util.py` | Settings and per-Mac state (`cfg.edit` is the one way to change the settings file); atomic file writes. |
| `doctor.py`, `fetch_record.py`, `find_notion.py`, `setup.md` | The setup check, the database suggestion, and the "Set up with Claude" conversation. |
| `setup_review.py` | The end of every Set up with Claude run (`scripts/setup-with-claude.sh`): takes only what Claude changed in its private copy of the settings, over the settings as they are now; unattended (`auto`) only a few checked keys, in a conversation (`ask`) anything beyond wording or timing only after a typed yes. |
| `integrations.py` | The one list of integrations: what each does, whether it is connected on this Mac, and what its Connect button does (their rows in Settings, the first run, and the setup conversation's guide). |
| `suggest_types.py` | The weekly suggestion of new call types from recent calls (Settings page: Add / Dismiss). |
| `calltypes.py` | The Settings page's Call types card: `show` prints each type, its rule and the place it really goes to (from `routing()`); the other subcommands change one thing in the settings, checked before it is written. |
| `refile.py` | Changing a call's type from Home (a call's … menu → Change type…): `plan` says what it will do for the confirm card; `run` moves this Mac's Notion page to the database the type now goes to, or trashes it when the type stays on this Mac, in a short session whose only tools are Notion fetch, move, trash and set-properties, each checked by `notion_guard.py` (only this call's page, found in one of the owner's call databases with this call's ID line, only into that database); or files the call again from the start with the type fixed (`.call-type`). Another Mac's page is never moved. |
| `redo.py` | Redo with another AI (a call's … menu, `RedoSheet.swift`, after Julian Levy's #35): `run` runs only the analysis session, with the AI and model the owner picks (a copy of the settings through `CALLREC_CONFIG`; Claude's model through `ANTHROPIC_MODEL`), on a copy of the call's files in `Support/redo/<call>/` (the transcript as the owner cut it; the word-level transcript and live Explain excerpts only when nothing was cut), with the same tools and limits as `process.sh` gives it and no web lookup; `keep` puts its `analysis/` in the call folder, writes `.superseded-page` (the old page goes to the Notion trash when the call is filed again, as for a rejoin) and resets the folder as `refile.py` does for a change of type that files again (exit 30). Never for personal or empty calls, or a call with personal remarks flagged or a sharing answer about them. |
| `merge_parts.py` | A call the owner left and rejoined, recorded in parts: `join` (a later part's run) adds the part to the first part's `.parts.json` and clears that call's filing; `waits` holds the first part while a part is still being recorded; `assemble` transcribes the parts and writes one transcript, each part at its time, with a line where the owner was away; `retire` moves a page filed before the part joined to the Notion trash (`refile.notion_change`), so the call ends on one page. |
| `type_hints.py` | The owner's type changes, remembered per person and company domain from `meta.json` (`Support/type-hints.json`), and given to the next call with the same people as a hint the session weighs, never a rule. |
| `learned.py` | What the app has learned on this Mac, for Settings → AI and updates → What it has learned: voices by name, the owner's print, type hints, the email style (counts and names only), and Forget for each part. |
| `review.py` | The "watch with transcript" page. |
| `usage.py` | What a call cost in AI tokens: every run made for it (both sessions, a type change, the brief, Explain and Summarize, the Gmail draft) adds a line to `usage.jsonl` in its folder; Home (`CallUsage.swift`) and the review page add them up. Only tokens are shown: the runs use the owner's own sign-in, so no dollar figure (Claude Code's API-price estimate is kept in the file, not shown). |
| `followup.py` | The follow-up email draft (`followup.json`, written by the analysis session): keeps only addresses from the invite (meta.json's `invitees`; `call.json` only for an older app version's call) or the Contacts card, builds the mailto, Gmail, Outlook or WhatsApp link, and opens it. Nothing is ever sent. |
| `gmail_draft.py`, `draft_guard.py` | The follow-up as a real Gmail draft, when the owner clicks **Follow-up** with Gmail as the place: one session whose only tool is the Gmail connector's `create_draft`, once. `draft_guard.py`, its hook, replaces whatever input the model gives with the draft `followup.py` built (checked addresses, subject, body), so the model only carries it over. A follow-up is never sent. The same session with `send_message` in place of `create_draft` sends one email, for `late_guest.py` only. |
| `late_guest.py` | A guest who hasn't joined: who on the invite is a guest (`who`), the email to the missing ones (`write`), and sending it (`send`) or opening it as a draft (`open`), each only when the owner presses the card's button. |
| `email_style.py` | The owner's email style for follow-up drafts: about once a week one session reads up to 20 of the owner's sent threads through the Gmail connector. Its own hook (`email_style.py guard`) allows one fixed sent-mail search and reads by id; it answers fixed fields, and the card kept in `Support/email-style.json` is built from those here, never from the model's own text. |
| `prep.py` | Before a call is filed: `prep.md` in its folder, the brief shown before the call (kept in `briefs/`), cut to what the notes' readers may see: the whole brief when the notes stay the owner's, else only who the guest is and what their company does. For the filing session only (the page's "Before the call" section), never the analysis session; `briefInNotes: false` turns it off. |
| `history.py` | Before a call is filed: `earlier.md` in its folder, from the notes of earlier calls with the same people (open items, the owner's coaching so far), only from calls that went to every audience this call can go to. For the analysis session; `rememberEarlierCalls: false` turns it off. |
| `deliver.py` | After filing: the owner's destinations outside Notion (a Markdown folder, Apple Notes, a webhook), from the files the sessions wrote; for a folder or Apple Notes also the rolling notes `rollup.py` works out, and taking a call's blocks out of them again (`unroll`, from `refile.py`). No session has a tool for them. |
| `rollup.py` | Rolling notes for a folder or Apple Notes destination: one action-items note and a note per person (`rollingNotes`: `actionItems`, `people`, and how a block looks). Decides what each call adds where; people come from meta.json only, an item's owner is matched only to them. |
| `notes_shortcut.py` | The shortcut that makes those action items real Notes checklists (`checklists`): builds it for the owner to add, says whether it is ready, and runs it with one call's text. It adds to one checked note and does nothing else. |
| `explain.py` | Live "Explain that" and "Summarize". |
| `ask.py` | Ask about your calls: a question answered from many calls' notes. |
| `brief.py` | The brief when a call starts: earlier calls and meetings with the same people, then Claude with only the lookups the owner turned on (guarded web search, Notion, Gmail, `briefTools`, `briefCommand`). With any other lookup on, the lookups run first and return JSON (a checked name, company, city or longer name from them is added to what the search guard allows), then the brief is written, with web search when a guest has a name by then. A plainly personal first meeting (one quick check, no tools) gets no brief. |
| `discover_tools.py` | The read-only tools in the owner's other connected MCP servers (or ChatGPT apps) that help the brief: lists them without asking the model anything, picks by tool name only (never by what a server says about itself), turns the free ones on in `briefTools`, and keeps each server's off switch and the **Use** answer for ones that may cost money (`setup/tools-found.json`). Run by the first unattended setup and by the setup check, at most hourly. |
| `sources.py` | The owner's own sources for the brief, from Settings → Before a call → Other sources → Add your own source: adds a tool server (MCP, by command or web address) to the AI's CLI (`claude mcp add --scope user` / `codex mcp add`) and then scans it like any connector (`discover_tools.py`), removes only servers it added (`setup/sources-added.json`, no key values kept), and test-runs `briefCommand` with a made-up meeting. |
| `bug_logs.py` | What the AI reads to write up a bug (`feedback.py write bug`): a private temporary folder with the logs' ends, an index of the latest calls, the on/off settings and the installed code, in a session with only Read, Glob and Grep there. People, companies and titles from the call folders become placeholders before it reads them, and its answer is cleaned again (`finish`). When it can't look, the owner's words alone are written up. |
| `feedback.py` | Suggest a feature: where ideas go (`feedbackRepo`, else the repo this Mac updates from, so a move of the project moves them too), the write-up (an idea: one no-tools run; a bug: `bug_logs.py` first; names, emails, numbers and keys taken out), the filled-in new-issue address, and `scan`, which lists anything personal or secret a change would publish. `scripts/build-feature.sh` runs the owner's own Claude Code (sandboxed, reads outside the clone blocked, the recordings, settings and logs denied, no push or `gh`) or Codex (workspace-write sandbox, no network) in a fresh clone, shows the change and the AI's own bug review, scans it, and forks, pushes and opens a draft pull request only after a typed yes. |
| `ai.py`, `codex-claude`, `codex_shim.py`, `callrec_mcp.py` | OpenAI instead of Claude (`aiProvider`). `ai.py` also holds what every headless run shares: the signed-out check (`ai.py signed-out` for `process.sh`), the environment, the no-tools flags and stopping the CLI with its helper; `session_settings.lookup_only` is the one deny-everything-else settings for lookup sessions. Every script runs "claude" the same way; with OpenAI that is `codex-claude`, which turns the same arguments and Claude-style settings into a locked-down `codex exec`: Codex's own shell, web search, apps and plugins off, only the allowed MCP tools of the allowed servers on, the same hooks (each PreToolUse hook run as `<hook> \|\| exit 2`, since Codex lets a call through when a hook fails), and files and web search through `callrec_mcp.py`, which applies the Read/Edit rules and runs the Read and WebSearch hooks itself. |

### The call folder's marker files

Each call folder (`~/CallRecordings/<date>_<time>_<app>/`) says how far the call got with empty dot files; the app (`CallState.swift`, Home, the menu, the retries) and the pipeline read them. The sessions can't write dot files (`session_settings.py` denies them), so no transcript can fake one.

| Marker | Written by | Means |
|---|---|---|
| `.recorded` | app | The recording is finished and usable: file it. |
| `.skipped` | app | Not filed: no audio, or too short (also an interrupted recording with nothing usable). |
| `.lock/` (`owner`: pid and start time) | `process.sh`, `refile.py` | Being filed or re-filed right now; one run at a time. A lock whose run is gone counts for nothing (also for the updater's idle check). |
| `.live/` | `live_transcribe.py` | Whisper's work during the call; used up and removed by `transcribe.py`. |
| `.transcribed` | `process.sh` | `transcript.json` is done. |
| `.audio`, `.frames` | `process.sh` | The delivery measurements and the stills are done (or given up). |
| `.audio-failed`, `.frames-failed` | `process.sh` | That step failed once; tried once more on the next run, then left out. |
| `.deferred` | `process.sh` | Waiting a few minutes so another Mac on the call can claim it first (holds the delay). |
| `.claude_started` | `process.sh` | The sessions have started at least once. |
| `.was-waiting`, `.other-mac.json` | `process.sh` | Another Mac is filing this call; what it said. |
| `.waiting-N` (1 to 12) | app | Looks so far at a call another Mac is still filing. |
| `.auth-error` | `process.sh` | Claude Code (or Codex) is signed out; the app tells the owner how to sign in. |
| `.no-place` | `refile.py no-place` (from process.sh) | Written up and kept on this Mac only because no place for calls is chosen yet. Once one is, the app files it there too (`refile.py place-chosen`). Never on a personal or empty call. |
| `.asking` | app | The owner decides where it goes (the question card). |
| `.share-decision` | app, `refile.py` | The owner's Team or Private answer for a type that asks. |
| `.call-type` | `refile.py` | The type the owner set (Change type…); every later run files it as that. |
| `.notion-page` | `process.sh` | The id of the page this Mac filed it on, as the guard saw it created. |
| `.filed` | `process.sh` | Filed. |
| `.failed-N` (1 to 3) | app | Failed tries at filing; tried again by itself until the third. |
| `.deliver-pending`, `.deliver-failed-N` (1 to 5) | `process.sh`, app | Filed, but a destination outside Notion still owes it; tries so far. |
| `.followup-opened` | `followup.py` | The follow-up draft was opened once already. |
| `.late-guest.json`, `.late-guest.json.sent` | `late_guest.py` | The email to guests who hadn't joined, as shown on the card; and that it was sent, or may have been, so never sent again. |
| `.gmail-send-refused` | `gmail_draft.py` | The Gmail connector can't send: the card offers a draft. |
| `.continued` | app | The owner rejoined this meeting: the later part being recorded now (its folder). Filed with it once it joins (`process.sh` exits 26 meanwhile). |
| `.parts.json`, `.transcript-own.md`, `.transcript-own.json` | `merge_parts.py` | The later parts joined to this call, and its own transcript from before they were added. |
| `.transcript-labels.md` | `deliver.py` | `transcript.md` as `transcribe.py` wrote it, with the voice labels, kept once the names the filing worked out were written into `transcript.md`. A rejoin, filing again and delivery read this one. |
| `.trim.json`, `.transcript-untrimmed.md`, `.transcript-untrimmed.json` | `trim_start.py` | Where the meeting with the guest began (`cut`, seconds into the call, or null: nothing left out) and the transcript as it was before; a later run cuts at the same place without asking again. No session may read the untrimmed files. |
| `.superseded-page` | `merge_parts.py` | The page this call was filed on before a part joined: moved to the Notion trash before it is filed again. |
| `.merged` | `merge_parts.py` | This is a later part of the call in the folder it names: filed with it, never on its own. |
| `.merge-failed` | `process.sh` | A later part whose first part couldn't take it (gone, a bad name, skipped, or already a part itself): filed on its own. |
| `.transcribe-tries` | `merge_parts.py` | In a later part: failed tries at transcribing it; after 3 (or at once with no readable audio) it is left out of the call's transcript, with a line saying so. Removed when the owner files the call again with another type (`refile.py`), so the part is tried once more. |
| `.short` | app | A call too short to file, kept 21 minutes in case its meeting is rejoined (then filed with the part that joins it); deleted after. Not shown on Home. |
| `.guess-place` | older versions | Removed when seen. |

The one idea to keep in mind: **the transcript and the screen are untrusted** (a guest decides what is said and shown), so the model that reads them is never the thing that decides what may be written or where. `build_prompt.routing` decides the destination before the session starts, `session_settings.py` limits the tools, and `notion_guard.py` checks each write (the same with Codex: see `codex_shim.py`). A change that gives a session a new ability needs a guard rule and a test that fails without it, in that guard's own test file (the table below).

### Every headless session and its guard

Each is a separate `claude -p` (or `codex exec` through `codex_shim.py`) with its own settings file. The lookup sessions start from `session_settings.lookup_only`, which denies every tool not named. Text a session reads (a transcript, a Notion page, mail, what a connected tool returns) is data from someone else; what a session may do is fixed before it starts.

| Session | Started by | May use | Checked by | Tests |
|---|---|---|---|---|
| Filing | `process.sh` | Files in the call folder, Notion read and write, calendar read, `extraTools` | `session_settings.py`, `notion_guard.py`, `session_wait.py` | `test_session_settings.py`, `test_guard.py` |
| Analysis | `process.sh` | Files (writes only `analysis/`), web search when `webLookup` is on; no MCP server | `session_settings.py analysis`, `search_guard.py` | `test_session_settings.py`, `test_search_guard.py` |
| Brief: lookups | `brief.py` | The lookups that are on: Notion search and fetch, Gmail search and read, `briefTools`, LinkedIn in Chrome; read only | `lookup_only`, `linkedin_guard.py`; names it returns are checked before the search guard takes them | `test_brief.py`, `test_linkedin_guard.py` |
| Brief: writing | `brief.py` | Web search when `webLookup` is on, else nothing | `search_guard.py` | `test_brief.py`, `test_search_guard.py` |
| Calendar read | `gcal.py` | The calendar connector's `list_events`, once; events are taken from the tool's answer, not the model's | `lookup_only` | `test_gcal.py` |
| Email style | `email_style.py` | Gmail: one fixed sent-mail search, then up to 20 threads by id | `email_style.py guard` | `test_email_style.py` |
| Gmail draft | `gmail_draft.py` | Gmail `create_draft`, once, with the recorder's own input | `draft_guard.py` | `test_gmail_draft.py` |
| Late guest's email | `gmail_draft.py` (from `late_guest.py`) | Gmail `send_message`, once, with the recorder's own input; Claude only | `draft_guard.py` | `test_gmail_draft.py`, `test_late_guest.py` |
| Change type, retire a page | `refile.py`, `merge_parts.py` | Notion fetch, move, trash and one property, on this call's own page | `notion_guard.py` with a scope naming the page | `test_refile.py`, `test_merge_parts.py` |
| Suggest types; Explain and Summarize; Ask about your calls | `suggest_types.py`, `explain.py`, `ask.py` | No tools | `ai.no_tools` | `test_suggest_types.py`, `test_explain.py`, `test_ask.py` |
| Setup check | `doctor.py`, `find_notion.py` | `notion-fetch` (and `notion-search` to suggest a database); read only | `lookup_only` | `test_doctor.py` |
| Set up with Claude | `scripts/setup-with-claude.sh` | Reads Notion, the calendar and `CLAUDE.md`; edits a private copy of the settings | Its settings file, then `setup_review.py` decides what is taken | `test_setup_auto.py` |

`discover_tools.py` starts the CLI only to list the connected tools and asks the model nothing. With Codex every hook runs through `hook_gate.py`, which fails closed (`test_codex.py`).

## Install and updates

Files on a Mac (all under the user's account, no admin rights):

| Where | What |
|---|---|
| `~/Applications/CallRecorder.app` | The app, signed with the Mac's own identity. |
| `~/Library/LaunchAgents/org.callrecorder.app.plist` | Starts the app at login, restarts it after a crash. |
| `~/Library/LaunchAgents/org.callrecorder.app.updater.plist` | Runs `src/scripts/auto-update.sh` at login and every 3 h. |
| `~/Library/Application Support/CallRecorder/` | `config.json`, `venv/`, `pipeline/`, `signing/` (identity keychain), `src/` (update copy), `updater/` (pinned signers, deploy key, lock, log markers), `whats-new/` and `whats-new-seen`, `version`, `state.json`, `stopped-calls.json` (the calls the owner stopped or skipped that are still going on, so a restart of the app during one doesn't record it again; read at a start only when written in the last 10 minutes). |
| `~/Library/Logs/CallRecorder/` | App, build and update logs. |
| `~/CallRecordings/` | The calls. |

Scripts:

- **`scripts/install.sh`**: one function per stage, run in order: `check_same_repo` (refuses a clone of the repo the project moved away from, unless `--allow-other-repo`) → `check_not_older` (refuses a copy older than the installed version, unless `--allow-older`) → `check_no_build` (`--no-build` from a copy that isn't the installed version builds anyway) → `check_prereqs` → `take_lock` → `setup_venv` (from `requirements.lock`, every file checked against its hash, again only when it changes) → `write_config` → `warm_model` → `build_app` (build, sign, then stop the app only if idle and swap) → `install_pipeline` → `start_app` (writes `version`, loads the LaunchAgent) → `setup_updater` (pins signers, clones and pins `src`) → `run_doctor`. `--update` is how the updater calls it: no lock (the updater holds it), no model warm-up, never re-pins signers.
- **`scripts/auto-update.sh`**: runs from a copy of itself (git replaces the original while it runs). Takes the lock, moves to another repo when the installed release asks for it, fetches `main` and `release/*` tags (pruning deleted ones), picks the target with `select_release_target`, checks the new scripts parse, fast-forwards `src`, and runs `install.sh --update` when the app is idle. `--idle` only answers whether the app is idle.
- **`scripts/updater-lib.sh`**: shared functions: `verify_release_tag`, `release_tag_at`, `select_release_target`, `callrec_update_source`, `github_https` / `callrec_follows` / `callrec_same_repo` (which GitHub repo a copy follows, ssh or https, any letter case), `callrec_reset_source` / `callrec_swap_source` (a hand install re-clones an update copy that follows another repo, swapped in only once the clone worked), `callrec_lock` / `callrec_unlock` (a lock is taken over only when the run that took it is gone), `callrec_idle` (with `callrec_filing_live`: a call folder's lock counts only while its run lives; the app's state read with `plutil`, never the venv), `callrec_call_folders`, and `CALLREC_ID`: the app's bundle id, also its LaunchAgent's label (the updater's is `<id>.updater`), the one place the scripts name it; the same id is in `resources/Info.plist` and `AppController.agentLabel`, and `test/test_app_id.py` checks the three agree and that nothing else names one. A Mac installed under an id the app had before is moved by `callrec_old_agents` (finds that install's old agents by what they run, never by name), `callrec_retire_old_agents` / `callrec_retire_old_updaters` and `callrec_move_prefs`: see docs/DETAILS.md → *When the app's id changes*. Tested by `test/updater/run.sh`, `test/updater/move.sh` and `test/updater/rename.sh`.
- **`scripts/sign-release.sh`**: maintainers sign and push a release tag, after reading everything since the last release that verifies (by their own key or the keys pinned on their Mac, never an unsigned `release/*` tag). **`scripts/make-signing-identity.sh`**: the Mac's code-signing identity. **`scripts/uninstall.sh`**: removes the app, its LaunchAgents, the Support folder (settings, venv, update copy, signing keychain) and the logs. It asks before deleting the recordings (then only the app's own call folders) and, separately, Claude Code's records of the sessions that filed them (`~/.claude/projects/<folder>`); it leaves the macOS permissions, the app's preferences and the Whisper model in Hugging Face's shared cache, and prints how to remove those.

```mermaid
flowchart LR
    A[LaunchAgent timer] --> B[auto-update.sh copy]
    B -->|lock| C[fetch main + release tags]
    C --> D{select_release_target<br/>signed by pinned key,<br/>on main, ahead}
    D -- nothing newer --> E[done]
    D -- newer --> F[scripts parse? fast-forward src]
    F --> G{app idle?}
    G -- no --> H[wait for next run]
    G -- yes --> I[install.sh --update<br/>build, sign, idle check, swap]
```

Old and new versions meet on every update: the Mac's current `auto-update.sh` fetches the release, and the release's `install.sh --update` installs it. See CONTRIBUTING.md → *Install and update scripts* for what that requires.
