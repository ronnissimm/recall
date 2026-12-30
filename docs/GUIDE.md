# Recall guide

The [README](../README.md) is the tour. This page is the reference: every option, every setting, and exactly what leaves your Mac. How each part works inside is in [DETAILS.md](DETAILS.md).

- [Install options](#install-options) · [How it works](#how-it-works) · [Where calls go](#where-calls-go) · [Set up by talking to Claude](#set-up-by-talking-to-claude) · [Codex](#using-openai-codex-instead-of-claude) · [Local model](#using-a-local-model)
- [Using it](#using-it) · [Updates](#updates) · [What leaves your Mac](#what-leaves-your-mac) · [Privacy and security](#privacy-and-security) · [Settings reference](#settings-reference) · [Uninstall](#uninstall)

## Install options

The one-line install is in the [README](../README.md#install).

Joining a team that already uses it? A teammate can give you their settings file (the team's database, call types and rules, never anyone's private database). Keep it outside the `~/Documents/recall` folder, and add it after the same line:

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ronnissimm/recall/main/install)" install --profile ~/Downloads/team-settings.json
```

Need to run the installer again later? Paste the same line. It brings `~/Documents/recall` to the latest signed release first, so it never puts an older version back. Any of the installer's options (`--owner`, `--notion`, `--no-auto-update` and the rest) go after `install`, as above.

**With git, by hand** (like the one-line installer, but this takes the newest release tag without checking its signature; see *Check what you install* below):

```bash
git clone https://github.com/ronnissimm/recall.git ~/Documents/recall && cd ~/Documents/recall && git checkout -q "$(git tag -l 'release/2*' | sort | tail -1)" && scripts/install.sh
```

The clone sits on a release tag, not a branch, so `git pull` doesn't update it; `git fetch -q --tags --force origin` and the same `git checkout` do. For a fork, put `CALLREC_REPO=<your fork's URL> CALLREC_SIGNERS_FILE=<a file with your fork's release keys>` in front of the one-line installer: the key written in it is upstream's.

Updates come from the repo you cloned, so a fork updates from the fork, signed by the keys in its own `scripts/release-signers`. For a private fork, sign in to GitHub once (`brew install gh && gh auth login`, HTTPS) or give the installer a read-only deploy key with `--deploy-key <file>`; see [docs/DETAILS.md](DETAILS.md#automatic-updates).

**From a zip** (no GitHub access): unzip it and run `scripts/install.sh` inside. It works, but it can't update itself and the menu shows the version as "unknown". To update, install again from a newer zip.

**Check what you install.** Releases are `release/*` tags signed with the maintainers' ssh keys. The one-line installer checks that signature against the key written in it. That stops a forged release tag, but the `install` file itself comes unsigned from GitHub, so it is only as trustworthy as the repo's `main` branch. To check without relying on GitHub, get a maintainer's key out of band and compare it with `scripts/release-signers` and with the key in `install`, then `git -c gpg.ssh.allowedSignersFile=scripts/release-signers verify-tag "$(git describe --tags --exact-match)"`. The installer prints the keys it pins for updates. See [SECURITY.md](../SECURITY.md).

## How it works

```mermaid
flowchart LR
    A[Call starts<br/>Zoom · Meet · Teams · WhatsApp…] --> B[Record on the Mac<br/>screen · your mic · call audio]
    B --> C[Transcribe locally<br/>Whisper on Apple silicon]
    C --> D[Measure delivery<br/>talk share · pace · pauses · pitch]
    C --> E[Claude Code<br/>on your login]
    D --> E
    B -- frames --> E
    E --> F{Call type}
    F -- shared / private --> G[(Notion)]
    F -- destinations --> H[Markdown folder · Apple Notes · webhook]
    F -- ask --> I[🔔 File to team?]
    F -- personal / local --> J[Stays on this Mac]
    E --> K[✉️ Follow-up draft]
```

1. **Detects the call.** When a call app or a browser meeting uses the microphone, recording starts. WhatsApp asks first with a small **Record** / **Skip** popup, and so does a browser meeting that may not be live (WhatsApp Web open in that browser, or a meeting tab left open behind other tabs); nothing is recorded unless you pick Record (with `recordAskedCallsFromStart` on, the call's sound so far is held in memory, never on disk, and added if you pick Record). Any app can be set to record, ask first or be ignored (`callApps`, `askApps`, `ignoredApps`).
2. **Records** the call window, your microphone and the call audio as separate tracks, so it knows who said what. Recordings stay in `~/CallRecordings`.
3. **Transcribes on the Mac** with Whisper large-v3-turbo, mostly while the call is still going on, so filing starts soon after it ends and the notes are usually ready within a few minutes. The language is detected over the whole call.
4. **Claude writes and files it.** Two headless Claude Code sessions on your own login read the transcript, the delivery measurements and stills from the video. One matches the call to your calendar, classifies it and files it by your rules; the other writes the summary, coaching and follow-up draft. A notification links to the result, and you can continue the conversation with that session later.

The details of every step are in [docs/DETAILS.md](DETAILS.md), and the code layout in [ARCHITECTURE.md](../ARCHITECTURE.md).

## Where calls go

Each call type goes to one place, or a list of places:

| Place | What happens |
|---|---|
| `shared` | Filed in the team's Notion database. |
| `private` | Filed in your private Notion database that only you can see. |
| `ask` | After the call a notification asks **File to team** or **Keep private**. No answer within a day keeps it private. |
| `local` | Summary and feedback stay in the call's folder on this Mac. Nothing is filed anywhere. |
| *a Notion database by name* | Name it in `notionDatabases`, such as `board` or `hiring`, and those calls are filed there. Whoever that database is shared with in Notion sees them. |
| *a destination by name* | A `folder` of Markdown notes, an `apple-notes` folder or a `webhook`, named in `destinations` (below). |

**Until you choose a place**, every call is written up and kept on this Mac. Home offers a calls database found in your Notion, **Choose a place…** and **Keep them here**. Once you choose a place, the calls kept until then are filed there too, by the same rules.

Personal calls (family, friends, doctors…) stay on this Mac and are never filed, unless you choose a place for them yourself: **Settings → After a call → Call types → Personal** (`personalCalls` in the settings), any place above but `ask`. `sharingDefault` never applies to them. Wherever they go, they get no coaching or follow-up draft and are never used in briefs or other calls' notes. If a place isn't set up, or a rule names a place that doesn't exist (a typo), the call falls back to the more private one, never the other way.

**Before it's shared.** Each place outside Notion can send **Every call** (the default) or **Ask every time** (`"when": "ask"` on the destination, or **Settings → After a call → Each place you file to**). A place that asks gets a call only once you tick it on the card after the call; no answer in a day sends nothing.

**Personal remarks.** Before a call goes where others read it (the team database, or a place marked **Others can read it**, `"shared": true`), the AI looks at what you or a teammate said for personal things: health, family and relationships, personal money and salary, what you think of a colleague or another company, a job search, private plans. Never what a guest said, and never ordinary work talk. With **Ask me** (the default), the call waits and one card quotes them, with **Leave these out** ticked and a box for each place that asks every time; **Send** or **Keep private** (kept out of the team database and every place others read; a later move to the team warns you). No answer in a day keeps it private. Left out means kept out of the page, the summary, the coaching and every place it is sent, with their transcript lines reading `[left out]`; your own `transcript.md` stays whole. **Always leave out** does that without asking; **Off** turns it off. Change what counts in **Settings → After a call** (`personalCheck`: `"ask"`, `"omit"` or `false`; `personalTopics`).

### Not using Notion, or not only Notion

```json
"destinations": {
  "vault": { "type": "folder",  "path": "~/Documents/Obsidian/Work/Calls" },
  "notes": { "type": "apple-notes", "folder": "Calls" },
  "crm":   { "type": "webhook", "url": "https://hooks.zapier.com/hooks/catch/…" }
},
"sharing":        { "sales": ["shared", "notes", "crm"], "internal": "vault" },
"sharingDefault": "vault"
```

| Type | What happens |
|---|---|
| `folder` | One Markdown note per call, with the date, type, guest, participants and tags as front matter, then the summary, participants, subjects, action items (as checkboxes), follow-ups and coaching. Works with Obsidian (the app's **Open note** opens it there), Logseq, iA Writer, Bear's or Craft's import folders, or a Dropbox, iCloud Drive or git-synced folder. |
| `apple-notes` | One note per call in the Mac's Notes app (and through iCloud on your iPhone), in the `folder` you name (default `Calls`, made when missing; `Work/Calls` for one inside another), in Notes' default account or the `account` you name (`iCloud`, `On My Mac`). Title, date, type and participants, then the summary, action items as ☐ checkboxes, follow-ups and coaching. macOS asks once to let CallRecorder control Notes. **Open note** opens Notes. |
| `webhook` | One JSON `POST` per call to your address: Zapier, Make or n8n (and through them Google Docs, Confluence, a CRM, Slack…), or your own server. The fields are in [docs/DETAILS.md](DETAILS.md#destinations-outside-notion). |

- `"include"` chooses what goes besides the participants, subjects, action items and follow-ups: `"summary"`, `"feedback"`, `"transcript"`, `"screens"` (default: summary, feedback and screens; a webhook gets summary and feedback). Settings → After a call → **What each place gets** has a switch for each part and each place. Audio and video never leave the Mac.
- A list holds at most one Notion place plus any destinations. A type that goes only to destinations skips Notion, so you can use the recorder with no Notion at all.
- The recorder sends these itself, after Claude has written the notes. Claude gets no tool for them, so nothing said or shown on a call can send the notes anywhere else.
- If a destination fails (the folder's drive isn't mounted, the webhook is down), the call is still filed, and only that destination is tried again: after 20 minutes, then 40, 60 and 80, and each time the app starts. A webhook that refuses the call (a 4xx answer other than 408 or 429) isn't tried again until its settings change.
- **Rolling notes** (a `folder` or `apple-notes` destination): besides one note per call, one note that collects your action items from every call, and a note per person (for your 1:1s, or everyone you meet), each call adding a block. In a folder they are `Action items.md` and `People/1-1 · Dana Cohen.md`, with `- [ ]` checkboxes you tick as you go:

  ```json
  "vault": { "type": "folder", "path": "~/Documents/Obsidian/Work/Calls",
             "rollingNotes": { "actionItems": { "title": "Action items" }, "people": { "who": "1:1" } } }
  ```

  A person's note gets a 1:1's summary, subjects and items, and, from a group call with them, its one line and their items. Who was on a call comes from the calendar invite or the Contacts card, never from what was said, so a call with neither adds to no one's note. You choose which items go in, the titles, where new blocks go and how each one looks (heading, parts, the words it uses): [docs/DETAILS.md](DETAILS.md#destinations-outside-notion). For Apple Notes, add the small shortcut **Set up with Claude** offers, so each call only adds to these notes rather than Notes rewriting them (it also makes the items real checklists, if you like).
- Each note and webhook says who the call was for (`shared`, `private`, `local` or a database's name; after an `ask`, your answer), so a webhook can keep private calls out of what teammates see.

### Adding a category

Call types are yours to define. Tell Claude in **Set up with Claude…** something like *"add a board-meeting category and file those in our Board database"*, or add two lines to the settings file:

```json
"callTypes":       { "board_meeting": "meeting or call with the company's board of directors", ... },
"notionDatabases": { "board": "https://www.notion.so/<the board database>" },
"sharing":         { "board_meeting": "board", ... }
```

The description is what Claude uses to recognise the call, so write it the way you'd explain it to a colleague.

About once a week Claude also looks at the titles and one-line descriptions of the calls filed in the last two months. When at least three are a kind of call with no type of its own, Settings suggests one, with **Add** and **Dismiss**. Nothing changes until you click Add, and Add only adds the type: where those calls go follows `sharingDefault` until you pick a place. Claude gets no tools for this and sees nothing else (`pipeline/suggest_types.py`).

The **Call types and where they go** card (**Settings → After a call**) lists every type on one line with where it goes; click a type to edit its description, coaching or remove it, or add a type, without Claude. It shows the place a type really goes to: a type sent to a database that isn't set up says where its calls go for now. Places are the ones you have set up; for a new database, or several places for one type, use **Change with Claude…** (`pipeline/calltypes.py`).

## Set up by talking to Claude

Right after install, Claude starts on this by itself in the background (`setup-with-claude.sh --auto`): from your Notion, your calendar and `~/.claude/CLAUDE.md` it fills in what you do, your call types, coaching and languages, and a notification says what it set. It also turns on the brief's Notion and email lookups when those connectors are connected, and picks where follow-up emails open. It never chooses where calls are filed and creates nothing in Notion: that waits for you. It runs once, while nothing is set up yet.

Which lookup tools the brief may use is never Claude's choice. The recorder itself (`pipeline/discover_tools.py`) lists the tools in your other connectors and turns on the read-only ones whose names say they are about people, companies, deals, conversations or meetings, at most 10 a connector and 30 in all. It does that at this first setup, whose notification names them, and again with the setup check (on the first run, when Settings opens, and when the window opens more than ten minutes after the last check; at most once an hour), so a connector you add later joins the brief the same way. Each connector has its off switch in **Settings → Before a call → Other sources**; one turned off stays off.

**Your own context.** Under **Other sources → Add your own source** you can add, without a conversation: a *tool server* (an MCP server your CRM, notes app or archive offers; give it a short name and either the command that starts it, with any keys it needs as `KEY=value` lines, or its web address), which Recall adds to Claude Code (`claude mcp add --scope user`) or Codex (`codex mcp add`) and then looks through like any connector, by the same read-only rule; and *your own program* (`briefCommand`), which gets the meeting as JSON and prints what the brief should know. **Test** runs it once with a made-up meeting. Keys you type go only into the AI's own settings. **Remove** takes out only servers added here. Tools that may cost money (a paid data service, or an unknown server that only looks people and companies up) wait for **Use**; tools for sign-ins, bank, payment or payroll records, or health records are never offered or turned on.

**Set up with Claude…** in **Settings → After a call** (**Change with Claude…** once it is set up) opens a Claude Code session that asks about your work and writes the settings for you: what your calls are about, your call types and which get coaching, where each type goes, your team's Notion database (and a private one it can create), destinations outside Notion, and the language of your calls and notes. For a single change, run `scripts/setup-with-claude.sh "add a hiring category, kept on this Mac"`. Claude edits a private copy of the settings; when the session ends, every change except a few wording and timing keys (`aboutUs`, call type descriptions, shortcuts, card timings) is shown in full and taken only after you answer y (`pipeline/setup_review.py`). If the window closes first, those changes wait in `config.pending.json` and the next setup run asks about them.

It reads your Notion, your calendar and your `CLAUDE.md`; anything beyond that needs your OK on screen. It can edit only the settings file, create your private database (after you OK it) and run the settings check; it can't read the update key, the app's signing keychain or your voice key. **Settings → After a call** lists what Claude set, with **Change with Claude…**, and you can always edit the settings by hand (**Settings → AI and updates → Edit settings file…**).

### Using OpenAI (Codex) instead of Claude

Everything works the same way with [Codex](https://developers.openai.com/codex), OpenAI's command line agent, signed in with your ChatGPT account (or an API key). Recall uses whichever of the two is installed; with both, the first run and the **Settings** page ask which one (`"aiProvider": "claude"` or `"openai"` in the settings). Optional: `openaiModel` (and `openaiFastModel` for the live keys, `openaiFilingModel` for filing in Notion) pick the model; by default Codex's own.

The same limits apply as with Claude. Codex's own shell, web search and plugins are turned off for every session, and so are your ChatGPT apps except the ones a session is given (below); files are read and written through Recall's own small tool server with the same rules (`pipeline/callrec_mcp.py`), a web search runs only after the same check and in a separate session that sees nothing but the query, and Notion writes go through the same guard. `pipeline/codex_shim.py` explains how. Codex still loads your own global instructions, hooks and skills from `~/.codex` (as Claude Code loads your `~/.claude/CLAUDE.md`), so keep anything there that should not shape call notes out of it.

Connections are Codex MCP servers instead of claude.ai connectors: **Connect…** in Settings adds Notion's server (`https://mcp.notion.com/mcp`) and signs in. For Gmail and Google Calendar, the easy way is ChatGPT's own apps: signed in to Codex with ChatGPT, connect Gmail and Google Calendar at chatgpt.com → Settings → Apps and Recall uses them as they are (the brief's email history, your email style, Gmail drafts, the calendar for the Join card). Google's own servers work too but need a free OAuth client of your own first ([Google's steps](https://developers.google.com/workspace/guides/configure-mcp-servers)); Connect walks you through it and asks only for read access, so Gmail drafts go through the ChatGPT Gmail app whenever you have it. Calendar is optional either way: the app reads invites from the Mac's Calendar too. Other tools (a CRM) can be ChatGPT apps too, found and offered for the brief like Claude's connectors and named `mcp__codex_apps_<app>__<tool>`, or servers added with `codex mcp add`, named `mcp__<server>__<tool>`, in `extraTools` or `briefTools`. A session gets only the apps it uses; Codex turns an app on whole, so every tool of it that the session wasn't given is refused, and so is anything the app marks destructive.

Only one thing stays Claude-only: opening LinkedIn profiles in your Chrome for the brief (`briefLinkedIn`) needs the Claude in Chrome extension.


### Using a local model

Codex can run the notes on a model on your own Mac instead of OpenAI's: [Ollama](https://ollama.com) (0.13.3 or newer) or [LM Studio](https://lmstudio.ai) (0.3.29 or newer), or any server that speaks OpenAI's Responses API. Install Codex (no ChatGPT sign-in needed), pull a model, then set it in **Settings → AI → Local model** (`"localModel": "gpt-oss:20b"`, the name as the server lists it, `"localServer": "ollama"`, `"lmstudio"` or the server's `http://` address, and `"localVision": true` only if the model can see images). **Check everything** says whether the server answers and has the model. Every session keeps the same guards; only the model changes.

What you give up:

- **Quality depends on the model.** Filing to Notion takes many tool calls in a row, and small models (under about 20B) often get it wrong or stop halfway. gpt-oss-20b, Qwen3-30B or bigger is the realistic floor; filing to a folder or Obsidian is the safest.
- **No web search** (it is OpenAI's own tool), so guests' roles aren't looked up.
- **No ChatGPT apps.** The brief's email history, Gmail drafts and the calendar read need a Gmail or Google Calendar server added to Codex itself (`codex mcp add`).
- **No screenshots** unless `localVision` is on: a text-only model is told to go on without them, and no key screenshots are kept with the notes.
- **Slower.** A long call needs 64k or more of context and can take many minutes on a laptop; the live answers and the brief at the start of a call may run out of time.
- **A server that isn't on this Mac** gets the call's text; **Check everything** says so. An `http://` address works only for this Mac or your own network (a private address, a `.local` name); a server further away needs `https://`, so the text never crosses the internet unencrypted. A `localServer` that isn't an address stops the calls rather than sending them to OpenAI.

**Redo with another AI.** For a second opinion on a call's notes, choose **Redo with another AI…** in its **…** menu on Home (a filed call that isn't personal). Pick Claude, OpenAI (Codex) or your local model, whichever this Mac has, and a model if you like. You see the transcript that will be sent and can cut lines out first; the new notes are made only from what is left (then the audio statistics go without their quotes or the lines about a cut line's time, and screen stills from that time stay out). Besides the transcript, the invite, any LinkedIn matches, earlier-call notes and the app's usual instructions for notes go (they hold your name, what you wrote about your company, your voice-print notes and the addresses of your Notion databases); the review step lists them. Nothing goes to Notion, your calendar or the web, and nothing changes until you decide. The new summary, coaching and follow-up draft show beside the current ones. **Keep the new notes** files the call again from the start with them: its Notion page from before goes to the Notion trash (restorable there for 30 days) and the call gets a new page, so links to the old one stop working; folders and Apple Notes get the new version, and webhooks get it as `call.updated`. Calls with personal remarks flagged, or a sharing choice about them, can't be redone, since their transcript still holds those remarks. Thanks to Julian Levy for the idea.

**Some tasks on OpenAI.** Under **Models by task**, tick **OpenAI** beside a task (separate call analysis, filing, re-filing, live explanation, live summary) to run just that task on OpenAI's models, signed in to Codex, while the rest stay local (`localCloudTasks`). A call analysed and filed by one session counts as filing; key screenshots come back only when both analysis and filing are ticked. That task gets web search again, and the call's text for it goes to OpenAI. **Check everything** checks the Codex sign-in then.

### Connections

Settings lists everything Recall can connect to, each in the part of a call it is for (**Before a call**, **After a call**, **AI and updates**), and shows for each one whether it is connected (green), not connected (grey) or set up but not working (red). **Connect…** or **Change…** opens Set up with Claude about just that integration (`setup-with-claude.sh --connect <id>`); a claude.ai connector opens claude.ai's connector settings. **Connect something else…** asks Claude whether, and how, Recall can use any other tool. The list is `pipeline/integrations.py`: see [CONTRIBUTING.md](../CONTRIBUTING.md#adding-an-integration) to add one.

## Using it

The menu bar icon (a phone with a sound wave) shows the status; while recording it's a red ● with a REC timer, and a small red REC badge sits in the top-right corner (kept out of screen shares where the sharing app honours it; click it for the menu, drag it aside, or turn it off at **REC badge** in **Settings → Recording**; it hides by itself while Zoom, Meet in Chrome, Edge, Arc, Brave or Firefox, Teams, Webex or Slack shares your screen; Meet in Safari isn't detected, and detection uses the Screen Recording permission the app already has). **⌃⌥R** opens its menu at the pointer, handy when the notch hides menu bar icons. Open the window any time from Spotlight or **Open Recall…** (⌘,) in the menu.

- **⌃E** explains the last 30 seconds; **⌃S** summarizes the last minute. Press either again within 15 seconds to go twice as far back (up to 16 minutes). Change keys with `shortcuts`, or ask Claude to.
- **Join card**: shows a minute before a calendar meeting with a link and closes after 3 minutes (`joinPopupSeconds`); turn it off at **Join card** in **Settings → Before a call**. Where it finds your meetings is the **Your calendar** card at the top of that page: the Mac's Calendar app (any account added in Internet Accounts; the one to try first), Google Calendar through your AI's connector, or a calendar's secret iCal link (Join card only), each with its state and one button.
- **Brief**: shows when a call starts recording, for 4 minutes (`briefSeconds`). A first line says who they are, then short sections, each left out when there is nothing specific to say: **About** (what their company does and its recent news, their background, how you met), **Where things stand** (why this meeting was set, last time, what you wrote each other lately, an open deal, what's open on each side) and **To raise** (two or three points). `brief.log` in the logs folder lists, for each brief, which lookups ran and how much each returned (never what they said). Who the call is with comes from the calendar event going on now or the contact of a WhatsApp or FaceTime call; when neither says, there is no card. macOS is asked to leave it out of screen sharing, but not every app honours that, so mind it when you share your whole screen.
- **Ready card**: when a call's notes are ready, a card offers **Review**, **Notion** and the follow-up email; it closes after a minute (`readyPopupSeconds`; 0 turns it off, and a notification says it instead). It is the one signal after a call: the "Filed" notification goes quietly into Notification Center, without a banner. If the card closes by itself and you never touched it, that notification is shown as a normal one, so you see it when you are back.
- **Follow-up email**: never opens by itself. **Follow-up** on the ready card opens the draft for you to check and send, and so do a call's **Follow-up** button on Home, its submenu under **Recent calls** in the menu, and the review page's Notes tab. Pick where it opens at **Follow-up email** in **Settings → After a call**.
- **A guest hasn't joined**: five minutes into a calendar meeting with someone from outside your company, if none of the guests is on the call, a card offers to email them: are they still joining, or would they rather reschedule? You see the whole email first; **Send email** sends it from your Gmail, **Edit first** opens it as a draft, and the card goes away by itself if they join. When it comes, whether one guest of several is enough, the button and the words are under **When a guest hasn't joined** in **Settings → Recording**.
- **Next call**: Home and the menu show your next meeting with someone else on the invite (from the Mac's Calendar or the Google Calendar connector, while the Join card or the brief is on): when, who, **Join**, and **View brief** once its brief is written.
- **Stop recording**, **Record now**, or **Pause auto-recording** for an hour, three hours, until tomorrow, or until you resume.
- **Recent calls**: ✓ filed, ? waiting for your "file to team?" answer, ✗ failed. On Home, click a call to watch it with the transcript; its **…** menu opens it in Notion, as a note or in Finder, and changes its type. A failed one, or one that is retrying, has *Try filing again*.
- **All calls** (in the window's sidebar, and beside Recent calls on Home once that list is full): every call on this Mac, not only the newest ten. Pick a call type, or type words to find: a call matches when every word appears (as part of a word too) in its title, its one-line summary, its type, the people on it (the notes' participants, the Contacts card, the calendar invitees or their email, the guest) or its subjects. Case, accents and punctuation don't matter. It reads the call folders on this Mac when you open it, again when a call is added, and keeps the rows on screen up to date; nothing is sent anywhere and no index is kept. Each row has the same buttons and **…** menu as on Home.
- **Delete call data…** (in a call's **…** menu on Home and in All calls): choose the recording and screenshots, everything but the notes, the whole call, or pick from audio and video, screenshots, transcript, notes and brief. You see what will go before you confirm. It is deleted for good, not moved to the Trash. The call's page in Notion and notes in your other places stay, with links to open them, and so do the session records Claude Code or Codex keeps itself. A call without its transcript or notes can't be filed again; while a call is still being filed only the whole of it can go.
- **Ask about your calls** (in **All calls**): a question in plain words about the calls listed, all of them or the ones your search and type filter leave. The answer names the calls it came from; click one to open its review page, or ask a follow-up. It is answered by the AI you chose in Settings (with a local model, nothing leaves your network) with `explainModel` (with Codex, `openaiModel`), from the calls' notes (`summary.md`), never a recording or transcript. With more calls than fit in one go it first picks the ones to read from a list of their dates, titles, people and subjects (the 300 that share most words with your question, 50 with a local model; search first to ask about older ones), and the line under each answer says how many it read and the tokens used. Personal calls, and calls with personal remarks you haven't answered about, are never included. The AI gets no tools, so it can draft but not send or change anything, and closing the window clears the conversation.
- **Tokens per call**: Home shows how many AI tokens each call used (tokens, not money: what they cost depends on your plan). Hover over it to see each step: the notes, filing, the brief, Explain and Summarize. The call's review page shows it too.
- **Check everything** (in Settings) runs the setup check: your settings, transcription, your AI's sign-in, each connection and database, and a test that a filing session can write a call's files (**Filing a call**), with a fix button next to anything that's wrong.
- **Suggest a feature…** (in the menu, and **Settings → AI and updates**): say in plain words what you'd like; **Write it up with Claude** (or Codex) turns it into a clear request, which you edit, then **Open on GitHub** fills in a new issue for you to post. **See others' ideas** opens the project's Ideas, where you vote with a 👍 instead of asking twice. **Build it myself…** has your own Claude Code or Codex build the idea in Terminal, in a fresh copy of the project: it writes the code, runs the tests and reviews its own change for bugs, sandboxed away from your recordings and settings. You see the whole change, and a check flags anything personal in it (emails, phone numbers, names, keys); only your typed yes forks the project and opens a draft pull request from your GitHub account (needs `git` and GitHub's `gh`, signed in). **Report a bug…** works the same way for something that goes wrong. **Write it up with Claude** first looks for the cause: it reads copies of this Mac's logs, a list of your latest calls, which settings are on, and the app's code, then says in the report what the logs show and the likely cause, or that it didn't find one. People, companies and titles found in your latest calls are replaced before it reads anything (a name only a log mentions can stay, so read the report), it gets no recording or transcript, the copies are deleted after, and you edit the report before you post it. Or **Fix it myself**, where your AI reads copies of this Mac's logs (the app's logs and the latest calls' `pipeline.log`, never a recording or transcript; deleted when it's done), finds the cause, fixes it with a test and reviews the fix, and any line copied from your logs into the change is flagged before you send it. What you build there never reaches your own app: updates still come only from signed releases.
- Problems such as a missing permission or Claude being signed out show at the top of the menu, each with the one click that fixes it. To keep notifications on screen until you close them, choose **Alerts** for Recall (**Settings → Choose Alerts…**).

### Live transcript

During a recording choose **Live transcript** in the menu. The floating preview starts from that point. It uses the installed Whisper model on this Mac. The microphone and system labels identify audio tracks. Several people can share a track. Times are approximate and start at zero when the preview opens. Turn off **Follow** to read earlier lines. Keep this window outside shared screens.

Whisper works at pauses or after six seconds of continuous speech. It can lag while the model loads or another job uses Whisper. If it falls more than 15 seconds behind, the panel reports a gap and resumes with the latest second. Closing the panel clears the preview, including any unfinished utterance. The existing recording and final transcript continue independently.

Closing the window or stopping the recording ends it.

### Live feed for your own tools

Turn on **Settings → Recording → Live feed for your own tools** (`liveFeed`, off by default) to build live tools of your own: a prompter, a note-taker, an agent that follows the meeting. While a call records, each line said is transcribed on this Mac and written to `~/Library/Application Support/CallRecorder/live/feed.jsonl` (only you can read it; a new file for each call, deleted about 30 seconds after the recording stops, at once when you pause the feed or turn it off, and when Call Recorder quits or starts). **Choose program…** (`liveFeedCommand`, a full path) also starts your program once per call and gives it the same lines on its input. Call Recorder never sends them anywhere; what your program does with them is up to you.

Each line is one JSON object: `{"kind": "start", "call", "at"}` first, then `{"kind": "line", "track": "mic" | "system", "start", "end", "text", "at"}` for each thing said (`start` and `end` in seconds since the feed began; `mic` is you and anyone in the room with you, `system` is everyone on the call), `{"kind": "gap", "track"}` when transcription fell behind and skipped audio, and `{"kind": "end", "at"}`. A program that reads too slowly gets `{"kind": "skipped", "lines": N}` instead of the oldest lines, and never holds up transcription. Try it with `tail -F ~/Library/Application\ Support/CallRecorder/live/feed.jsonl` (capital F: it follows the next call's new file too).

Whether a call is personal is only known after it, and live lines can't be checked for personal remarks first, so for a private call choose **Pause the live feed for this call** in the menu (the setting stays on for the next call; turning it off in Settings stops it at once). Pausing also deletes the file, with what was fed so far. Lines are sent as they are heard, so the last seconds that a recording trims off its end may already be in the feed. The feed runs its own Whisper at each pause, so with it on the Mac works harder during calls.

## Updates

The Mac checks the repo every 3 hours and installs a new version only while no call is being recorded or filed. It installs **only releases signed by the maintainers' keys**, which are pinned on your Mac at install and never changed by an update, so a compromised GitHub account alone can't push code to your Mac. After an update it shows **What's new**, which stays in its window. Turn automatic updates off in **Settings → AI and updates** (then only **Check now** installs a new version), or remove the updater with `scripts/install.sh --no-auto-update`. How releases are signed, and how a signing key is changed, is in [SECURITY.md](../SECURITY.md).


## What leaves your Mac

**And what does leave your Mac, plainly.** "The AI" below is Claude (Anthropic) on your claude.ai login, or OpenAI when you use Codex.

- **Each call, to the AI:** the transcript and still images from the call video, to write the notes; what your earlier calls' notes on this Mac say about the same people (`rememberEarlierCalls`, on by default); for a WhatsApp or FaceTime call, the other person's card from your Contacts when their saved name matches the call (name, company, job title, phones, emails: the app reads it on your Mac, and it goes to the AI with the call and onto the filed page); when `linkedinConnections` is set, the rows of your LinkedIn export that match the call's guests (the file is read on your Mac and only those rows go to the AI, without email addresses); and the last stretch of the call, as text, when you press ⌃E or ⌃S. Calls set to `local` and personal calls are read this way too, but are never filed to Notion, a folder or a webhook (personal calls only where you chose a place for them).
- **The notes:** to Notion, a folder or a webhook, only if you choose one. A filed page gets a **Before the call** section from the brief you saw (`briefInNotes`, on by default): the whole brief only when the call's notes can only go to your private database or stay on this Mac; when they can reach the team (the team database, another database, a destination such as a webhook), only who the guest is and what their company does.
- **Before a call, for the brief:** the names, email addresses and companies of the people on the invite go to the AI, with what your earlier calls with them say. To look them up, their names and companies go into a web search (`webLookup`, on by default; their company's name also with a few fixed words such as "funding" or "news"), and their names and addresses into a search of your Notion and your Gmail when those are connected to your AI (turned on at install when the connector is there: `briefNotion`, `briefEmail`).
- **Tools you connected to your AI for other reasons:** Recall finds the read-only lookups in them (a CRM, contacts, a messages archive) and **turns them on for the brief by itself**. The guests' names and addresses then go to each of those tools, and what the tools return (deal data, messages) goes to the AI. It is shown only on your screen; only the brief written from it reaches the call's notes, as the next point says. A connector you add later is picked up the same way. Each has its own off switch in **Settings → Before a call → Other sources**, and one you turn off stays off. Tools that may cost money wait for your **Use** there: a paid data service, or a server Recall doesn't know that only looks people and companies up. Tools whose names say they read sign-ins or other secrets, bank, payment or payroll records, or health records, and every tool of a password manager, cloud account, bank, payroll or health service, are never offered or turned on (a payment service's plain customer list still is). To use one anyway, add its name to `briefTools` yourself.
- **Your own sent email:** while follow-up drafts and the brief's email lookup are on, about once a week the AI reads up to 20 of your sent email threads through your Gmail connector to learn how you write. Only a short description of your style is kept, on this Mac (`followUpLearnStyle`, on by default; `false` stops it).
- **An email to a guest who hasn't joined:** only when you press **Send email** or **Edit first** on its card: their address and the text on the card go through your Gmail connector and the AI that runs it. Telling whether they joined happens on the Mac.
- **Your calendar:** when the Mac's Calendar app has no meetings with a link, the next 12 hours of your Google Calendar (titles, times, links, descriptions, guests) go to the AI on a timer, through your Google Calendar connector, so the Join card and the brief know your meetings (`calendarConnector`, on by default; `false` stops it).
- **Now and then:** about once a week the titles and one-line descriptions of your recent calls go to the AI, to suggest call types; and setup reads your Notion, your calendar and your `CLAUDE.md`.
- **Your voice print** (numbers, not audio) is shared with teammates through the team's Notion database unless you set `shareVoicePrint` to false.

## Privacy and security

- Audio and video stay on your Mac. The transcript, stills from the video and the notes go to Anthropic (Claude), or to OpenAI when you use Codex, and to Notion when a call is filed, and the notes to any other destination you set (a folder, a webhook). Calls set to `local` and personal calls are still read by Claude to write their notes, but are never filed anywhere (personal calls only where you chose a place for them).
- The brief sends the names and email addresses of the people on the invite to the AI and to every lookup that is on: the web search, your Notion and Gmail when connected, and the read-only tools found in your other connectors, which are turned on by themselves (off switches in **Settings → Before a call → Other sources**; tools that may cost money wait for **Use**, and tools for sign-ins, bank, payment or payroll records, or health records are never offered or turned on). What those lookups return goes to the AI and is shown only on your screen. What a connected tool returns is someone else's text: the session that reads it can only look things up, and the brief is written from it as data.
- About once a week, while follow-up drafts and the brief's email lookup are on, the AI reads up to 20 of your sent email threads to learn your style; only a short description is kept, on this Mac (`followUpLearnStyle`). The whole list of what leaves the Mac is under [Why you can trust it](#what-leaves-your-mac).
- The filing session can't be talked into anything by a guest. The tools it may use are fixed by the app, not by the model or the settings: it can read and write files only in that call's folder, read your calendar, and read and write pages in Notion. It can't run commands, browse the web, send messages or delete anything, except its own duplicate page when two Macs race to file the same call. A second session that writes the summary and coaching at the same time has even less: it can read that call's folder and write only into its `analysis/` subfolder, with no Notion, calendar or any other connector. Its only way out is the guarded web search for guests' roles (`webLookup`).
- Your voice print (192 numbers, made on your Mac from your own mic in calls on two days that agree, and shared only after it has recognised you on three more days; or from a recording with `pipeline/speakers.py enroll <name> <file>` if you prefer) goes only on pages filed in the team's Notion database, so teammates' recorders can name you. Whoever can open that database can read it; it can't be turned back into audio. Each print is signed with a key that never leaves your Mac, and a teammate's Mac keeps a name bound to the key it first saw, so nobody can swap in someone else's voice. Prints are read only from pages in the team database, by the recorder itself, never from what a guest shows or says. A teammate's print is forgotten 60 days after their last page. Voices this Mac learns from your calls (people named in two calls) never leave it. `"shareVoicePrint": false` keeps yours on your Mac. **Forget** on an automatic print of your voice deletes it from this Mac for good: your voice is not learned from calls again unless you record a sample (`speakers.py enroll`), and copies already on filed team pages stay there. **Watch with transcript** is a page in the call's folder that plays the local files; nothing is uploaded.
- The update channel is signed (see above), and the app is signed with a key that is created on your Mac. What that does and doesn't protect against is in [SECURITY.md](../SECURITY.md).
- The app sends one kind of email, and only when you press **Send email** on it: the one to a guest who hasn't joined, shown in full on the card, from your own Gmail. Follow-up emails and briefs are never sent anywhere by the app. A follow-up opens as a draft that you send yourself, only to addresses from the invite or your Contacts card, never one that was only said on the call. A brief is shown on your screen and kept in the support folder; the call's page gets a **Before the call** section from it, cut to what the page's readers may see (`briefInNotes`), and the follow-up draft never uses it.

## Settings reference

`~/Library/Application Support/CallRecorder/config.json`. You rarely need to edit it: Set up with Claude and the Settings page cover most of it. Open the full list:

<details>
<summary><b>All settings</b></summary>

| Key | What it does |
|---|---|
| `ownerName` | Your first name: labels your microphone, and is who the coaching is for. |
| `aboutUs` | A few sentences on what you do and what your calls are about. |
| `callTypes` | Your call types: name → one-line description. |
| `feedbackCallTypes`, `feedbackHeading` | Which types get coaching (`[]` for none), and the section's title. |
| `sharing`, `sharingDefault` | Call type → `shared` / `private` / `ask` / `local`, a name from `notionDatabases` or `destinations`, or a list (one Notion place plus destinations). When left out: sales and internal calls `shared`, investor `private`, partner and other business `private`, and `sharingDefault` `private`. |
| `destinations` | Places outside Notion by name: a `folder` of Markdown notes, `apple-notes` or a `webhook` (see *Not using Notion*). |
| `notionDatabases` | More Notion databases by name (name → link), for categories with their own audience. |
| `notionCallsURL` | The team's Notion database. |
| `privateNotionURL` | Your private Notion database. |
| `callLanguage` | `auto`, or a code such as `he` or `en` to force one language. |
| `outputLanguage` | `English`, `Hebrew`, … or `match` to write each call's notes in its own language. |
| `appModes` | What **Settings → Recording → What gets recorded** set for each app: `"record"`, `"ask"` or `"off"`, by the app's name (and `"Browser meetings"`). Every call app records by default; WhatsApp and FaceTime ask every call. |
| `callApps`, `askApps`, `ignoredApps`, `browserMeetingTitles`, `browserMeetingURLs` | What counts as a call: recorded by itself, recorded after asking (WhatsApp and FaceTime by default), or never (none by default). |
| `recordAskedCallsFromStart` | Off by default. On: a call that asks first is held in memory (never on disk, at most the last 5 minutes) from the moment it is noticed, and Record adds it to the front; Skip or no answer throws it away. The other person isn't told; some places require everyone's consent. |
| `callWindowTitles` | For apps whose call has a window of its own: pieces of that window's title (bundle id → list). Only that window is filmed. WhatsApp and Zoom by default. |
| `recordScreen`, `minimumCallSeconds`, `deleteVideoAfterDays` | Video on/off, shortest call kept, video retention. |
| `lowSpaceWarnMB`, `lowSpaceStopMB` | Free space on the recordings drive (MB) at which a recording warns (5000) and stops early, saved but not filed until File now (1000; 0 turns the stop off). |
| `keyFrames` | On by default. The few frames of the screen recording with important information (slides, demos, dashboards, charts, documents; never just faces), up to 20 a call, saved with the notes: an **On screen** section on the Notion page and in local notes, a `screens` list in webhooks, and marked in the summary and transcript. Also a switch in Settings → Recording. |
| `autoUpdate` | On by default. New signed releases install by themselves (checked every 3 hours, only while no call is recording or filing). `false`: nothing is installed until you click **Check now**. Also a switch in Settings → AI and updates. |
| `shareVoicePrint`, `voicePrints` | Share your voice print with teammates through the team database (default on); add a print by hand (rarely needed). |
| `shortcuts` | Keys for `explain`, `summarize` and `menu`, e.g. `{"explain": "ctrl+E", "summarize": "ctrl+S", "menu": "ctrl+opt+R"}`. Also `"⌃⌥E"`, `"cmd+shift+1"` or `"F5"`; `""` turns one off. A letter or digit needs ctrl, opt or cmd. |
| `readyPopupSeconds` | How long the "ready to review" card stays when a call is filed (default 60; 0 for none). |
| `calendarLinks` | Secret iCal (ICS) addresses of calendars that aren't in macOS Calendar, for the Join card; read every 10 minutes by this Mac only. They sit in `config.json`, which Set up with Claude and the Connect buttons show to Claude (or Codex). Easiest from **Settings → Before a call → Your calendar → Calendar link**. |
| `calendarConnector` | When the Mac's Calendar app doesn't have that Google account or its meetings (even when it has other meetings), or there is no calendar access, and no calendar link is read, the Join card and the brief read your Google Calendar through your claude.ai Google Calendar connector: about every 15 minutes near a meeting, less often otherwise, never while you're away. One read finds out whether the Mac's Calendar already has it; when it does, it isn't read, only checked again once a week (the same account) or after 6 hours to a day (the same meetings). Each read is a short Claude session that can only list events, and sends the next 12 hours of your calendar to Claude. Default on; `false` stops it and deletes the last read. With Codex it reads through your ChatGPT Google Calendar app or Google's own server, and the events go to OpenAI. |
| `joinPopup`, `joinPopupMinutesBefore`, `joinPopupSeconds` | The Join card before calendar meetings with a Meet, Zoom, Teams, Webex or Whereby link (default on; also a switch in Settings), how many minutes before the start it shows (default 1), and after how many seconds it closes itself (default 180; 0 turns the card off). |
| `brief`, `briefSeconds` | The brief when a call starts (default on; also a switch in Settings), and after how many seconds it closes itself (default 240; 0 turns it off). Its web search of each guest's role follows `webLookup`. |
| `vocabulary`, `transcriptionHints` | Words transcription should spell right (product names, jargon), given to it after the call's people's names, which it gets from the invite and Contacts card; `transcriptionHints: false` gives it none (default on). Both are in **Settings → Recording**. |
| `briefNotion`, `briefEmail` | Let the brief search your Notion (pages about the guest) and your Gmail (recent threads with them), read-only. Off until set, but the first setup turns each on when its connector is connected; switches in **Settings → Before a call**. |
| `briefLinkedIn` | Let the brief look each guest up on LinkedIn in your signed-in Chrome (Claude in Chrome): one people search and one profile a guest, read only, never a click or message (default off; needs `webLookup` and Claude Code). The guest may see that you viewed their profile, and the tab opens in your real Chrome, so it is never used while a call is recorded: only for a brief written ahead between calls. A guest's page text is kept for 7 days and reused instead of opening LinkedIn again. Switched in **Settings → Before a call**. |
| `rememberEarlierCalls` | Give the notes and coaching what your earlier calls on this Mac say (a **Since last time** line, open items, your progress), only from earlier calls that went where this call's notes can go (default on; `false` turns it off; also a switch in **Settings → After a call**). |
| `teammates` | Names or emails of people on your side (co-founders, colleagues), like `["Alex Kim", "alex@yourco.com"]`. The brief is never about them when someone else is on the call, and a meeting with only them (or only people at your own company's email domain, as the invite marks your address; never shared mail like Gmail) gets no brief at all. Anyone on most of your recent calls is also left out of the brief beside others, without setting it. When other Macs file into your database, a call whose invite names none of them is filed without the usual few minutes' wait for those Macs. |
| `briefTools` | Other read-only lookup tools Claude calls for the brief, such as a CRM search or your own contacts or messages archive (full MCP tool names, the same rule as `extraTools`). The recorder fills this in by itself from the tools you connected to Claude or Codex (see *Set up by talking to Claude*); a connector's switch under **Other sources** takes its tools out and keeps them out, and you can add names by hand. The people on the invite are sent to each tool listed. With a CRM, the brief adds a "Deal" line (stage, amount, next step, last activity) when it finds an open deal that is clearly theirs. What they return goes only into the brief, which is kept in `briefs/` in the support folder (and on the call's page as `briefInNotes` says). |
| `briefCommand`, `briefCommandSeconds` | Your own program for the brief (full path, or `["/path", "--flag"]`): it gets `{"title", "event", "meetingURL", "people": [{"name", "email", …}]}` as JSON on stdin and prints notes on stdout within `briefCommandSeconds` (default 15). For a home-grown CRM, notes folder or database. |
| `briefModel` | Model for the brief (default: `explainModel`). |
| `filingModel` | Model for the session that files a call in Notion (calendar, page, copying in the summary): `sonnet` by default, to use less of your plan. The summary and coaching are written by a second session on your account's default model. `"default"` puts filing on that model too. With Codex: low reasoning effort, and `openaiFilingModel` picks its model. |
| `briefInNotes` | Put the brief you saw before a call on its filed page, as a **Before the call** section, with a line on what the call confirmed or changed (default on; `false` turns it off). The whole brief goes in only when the call's notes can only go to your private database or stay on this Mac; when they can reach the team (the team database, another database, a destination such as a webhook) only who the guest is and what their company does. Never in the follow-up draft, and never for a personal call. Needs the two filing sessions side by side (`parallelFiling`, on by default). |
| `trimBeforeGuest` | Leave out the talk before the guest joined (default on): when the calendar invite names someone from outside (not in `teammates`, not at your own or a teammate's company domain), the AI reads the first 20 minutes of the transcript and finds where the meeting with them begins, and the talk before it (you and your teammates waiting, banter) is left out of the transcript, the notes, the coaching and the follow-up, with one line saying how much was left out. Never past a line the guest's own voice said or the first new voice heard after the first 30 seconds, and only when at least 30 seconds go and 3 minutes stay, so when the app can't tell the voices apart (everyone on the call audio as one "Other side"), nothing is left out. Colleagues are told from guests by your `teammates` and your own address's domain on the invite; with neither known, nothing is left out. The whole transcript stays in the call folder (`.transcript-untrimmed.md`). Turning it off applies to calls filed from then on: a call already trimmed stays trimmed. Switched in **Settings → After a call → Start when the guest joins**. |
| `lateGuest` | The card when a guest hasn't joined a calendar meeting (default on; `false` turns it off). |
| `lateGuestMinutes` | Minutes after the meeting's start before it asks (default 5). |
| `lateGuestFor` | `noneJoined` (default): one guest on the call is enough. `anyMissing`: ask about each guest who isn't there; it goes by the names shown in the meeting, so it asks only when it can read them. |
| `lateGuestSend` | `true` (default): the card's button sends the email from your Gmail, through your Gmail connector in Claude. `false`: it only opens a draft. With Codex, or a connector that can't send, it is always a draft. |
| `lateGuestSeconds` | How long the card stays (default 300; 0 for no card). |
| `lateGuestSubject`, `lateGuestMessage` | Your own words for the email, with `{names}` (the guests' first names), `{meeting}` and `{owner}`. Empty: the standard text. |
| `briefAheadMinutes` | For a meeting in macOS Calendar with someone else on the invite, the brief is written this many minutes before it starts (default 10; 0 = only once the call starts), so it shows the moment you join. It is shown when you press **Join**, when the meeting's recording starts, or at the meeting's start if nothing is recording yet (a minute before for one with no meeting link, such as in person, when `briefNoLink` is on), once, and deleted once the meeting is over. An invite you haven't answered counts only when a teammate (`teammates`, by address) sent it. |
| `briefNoLink` | Write the brief ahead for a calendar meeting with no video link too (in person, a phone call), shown a minute before it starts (default off). Off: only meetings with a video link (Meet, Zoom, Teams, Webex, Whereby), and calls being recorded, get one. Switched in **Settings → Before a call → Meetings with no video link**. |
| `hideBriefDetails` | A brief card that opens by itself (when a call starts, or the one written ahead when you join) says only "Your brief is ready" until you click **Show details**, so guest names and the brief stay off your screen until you choose (default off). Brief cards are already left out of screen sharing, but not every sharing app honours that. A brief you open yourself, and the brief kept with the call, are not affected. Switched in **Settings → Before a call → Hide details in automatic briefs**. |
| `followUpOpenIn` | Where the follow-up email draft opens: `auto` (default), `mail`, `outlook`, `default` (whatever opens email links), `gmail`, `outlookWeb`, `copy` (clipboard), or `off` for no drafts. `auto` uses your default email app when you chose one, else Gmail or Outlook on the web when `followUpAccount` is such an address, else Mail; a contact with only a phone number gets WhatsApp. |
| `followUpGmailDraft` | With Gmail as the place, clicking **Follow-up** saves the draft in your Gmail Drafts through your Gmail connector (claude.ai's, or with Codex your ChatGPT Gmail app; formatted, right to left where it should be, with your signature) and opens it. Nothing is made before you click. A Gmail connector with read-only access can't make drafts: then, and with `false` opens a plain compose link instead (default on). |
| `followUpAccount` | Your own email address: picks the Gmail or Outlook account in the browser. Never a recipient. |
| `followUpCallTypes`, `followUpStyle` | Which call types get a draft (default all but personal); your own wishes for the emails in a sentence (tone, length, how you sign). |
| `followUpLearnStyle` | With `briefEmail` on, learn how you write from your own sent mail about once a week, so drafts sound like you (default on; `false` turns it off). Only a short description is kept; see or edit it under **Follow-up email** in **Settings → After a call**, and forget it in **What it has learned**. |
| `extraTools` | Optional read-only lookup tools (for example a CRM search, or a contacts archive that holds your LinkedIn connections) the filing session uses to add each guest's professional background (role, company, earlier roles, with source and date) to the page and summary. Only a confident match is used, and never message content or private notes. |
| `linkedinConnections` | Path of `Connections.csv` from your own LinkedIn data export (or the unzipped folder). A guest who is one of your connections gets their role and company from it. Only the rows matching a call's guests are given to Claude, without email addresses. |
| `feedbackRepo` | The GitHub repo (`owner/name`) **Suggest a feature** sends ideas and pull requests to. By default the repo this Mac takes its updates from. |
| `webLookup` | Web-search each guest's name and company for their role and background (default on). Each query is rebuilt by the recorder from the attendees' names, companies and email domains, at most 12 words. |

</details>

Check a settings file with `~/Library/Application\ Support/CallRecorder/venv/bin/python pipeline/cfg.py check`. More detail on how each part works is in [docs/DETAILS.md](DETAILS.md).


## Uninstall

```bash
~/Documents/recall/scripts/uninstall.sh            # add --dry-run to see what it would remove
```

It removes the app, both LaunchAgents, `~/Library/Application Support/CallRecorder` (settings, Whisper, the update copy and key, the app's signing keychain, your voice key) and the logs. It asks before deleting your recordings in `~/CallRecordings`, and keeps them unless you type `delete`; even then it deletes only the call folders Recall made, and anything else in that folder stays. Claude Code keeps its own record of each session that filed a call, with the transcript it read, in `~/.claude/projects`: the uninstaller lists those folders and asks before deleting them too (Codex keeps none). It prints the commands that reset the macOS permissions and the app's preferences (`tccutil reset All org.callrecorder.app; defaults delete org.callrecorder.app`) and that delete the Whisper model from Hugging Face's shared cache (`~/.cache/huggingface`, about 1.5 GB) instead of running them.


## Local models by task

With Codex using a local server, open **Settings → AI → Local model → Models by task**. Choose model IDs available on that server. A blank entry inherits the default model. A combined analysis and filing session uses the filing assignment. Separate analysis sessions use the analysis assignment. Refiling, live explanations and live summaries each have their own choice.

The server and vision setting apply to every assignment. The setup check tests the default model only, so try a task once after assigning it a model. To stop using local models, clear the assignments (**Reset all tasks to default**, then **Save**) before clearing the default model.
