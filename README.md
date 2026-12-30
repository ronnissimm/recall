<div align="center">

# 📞 Recall

### The call assistant that lives on your Mac, not in your meeting.

**It records your calls, writes the notes, drafts the follow-up and coaches you.**<br>
**No bot joins the call. Your recordings never leave your Mac.**

The call intelligence big sales teams buy from tools like Gong, built for one person,<br>
open source, and running on the Claude or ChatGPT plan you already have.

🚫 No bot &nbsp;·&nbsp; 💻 Recordings stay local &nbsp;·&nbsp; 🔑 Your own Claude, ChatGPT or local model &nbsp;·&nbsp; 📖 Free and open source

<sub>macOS 15+ · Apple silicon · English, Hebrew and mixed calls · Apache-2.0</sub>

</div>

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ronnissimm/recall/main/install)"
```
<sub>One line in Terminal. It checks that the release is signed before installing anything. [What it installs](#install)</sub>

<p align="center"><img src="docs/images/review.png" width="900" alt="Watch with transcript: the call video beside its transcript, with coaching notes on the lines they are about"></p>
<p align="center"><sub>A demo call with made-up people. Every call gets this page: the video, the transcript, notes and coaching, all on your Mac.</sub></p>

> [!IMPORTANT]
> **Tell people you are recording.** Recording laws differ by place, and some require everyone's consent. Ask at the start of the call.

## Your next call, handled

1. **Before:** a card offers **Join** a minute before the meeting, and a brief tells you who they are, what their company does, why you're meeting, what's still open and what to raise.
2. **During:** recording starts by itself. Lost the thread? **⌃E** explains the last 30 seconds and **⌃S** sums up the last minute, on a card only you see.
3. **After:** a few minutes after you leave, the notes are ready: summary, action items with owners and dates, the slides that were shown, a follow-up email in your own tone and honest coaching, filed where you keep your work.

Nothing to start, nothing to stop, nobody to invite.

## Why it's different

| | |
|---|---|
| 🚫 **Nothing joins your call** | It records your Mac's own screen, microphone and call audio. No extra guest in the meeting. |
| 💻 **Your recordings stay yours** | Audio and video are saved on your Mac and never uploaded. Transcription runs on the Mac too, with Whisper. |
| 🔑 **Your own AI, no middleman** | It runs on Claude Code with your claude.ai login, or on OpenAI's Codex with your ChatGPT login, or on a model on your own Mac. No API key, no extra account, no server of ours. |
| 🧱 **A guest can't turn it against you** | Each AI session gets fixed tools chosen by the app, not the model: it can't run commands, send messages or post your notes anywhere. Emails are only drafts you send. The guards: [`notion_guard.py`](pipeline/notion_guard.py), [`search_guard.py`](pipeline/search_guard.py), [`session_settings.py`](pipeline/session_settings.py). |
| 🧠 **It gets smarter every call** | It learns your voice, the names you meet, how you write and what was left open. All kept on your Mac, each piece with **Forget**. |

## What you get

<p align="center"><img src="docs/images/live-cards.png" width="900" alt="Three cards in the top-right corner: Join a minute before the meeting, a brief as the call starts, and Explain during the call"></p>

### Before the call: walk in prepared

| | |
|---|---|
| 🚪 **One-click Join** | A minute before a meeting with a Meet, Zoom, Teams, Webex or Whereby link, a card offers **Join**. From macOS Calendar, Google Calendar or an iCal link. |
| 🧾 **A brief as you join** | Who they are, what their company does and its recent news, why you're meeting, what you discussed last time, what's still open on both sides and what to raise, in short sections that are quick to scan. It's written a few minutes ahead, so it's there the moment you press **Join**. It shows only on your screen; the call's notes get a **Before the call** section from it, the whole brief only when the notes stay yours. |
| 🔎 **Uses the tools you already connected** | Beyond your earlier calls and a web search, the brief reads your Notion, Gmail and the read-only lookups it finds in tools you connected to your AI, such as a CRM's open deal. A **Checked:** line says where it looked. Each source has an off switch; paid ones wait for your **Use**, and sign-in, bank and health tools are never used. |

### During the call: never lose the thread

| | |
|---|---|
| 🎙️ **Records by itself** | Zoom, Teams, Webex, Slack huddles, Discord and browser meetings (Meet, Zoom web, Teams web, Whereby, Jitsi…) start recording when they use the mic. WhatsApp calls ask first. A red REC badge makes it obvious. |
| 🚪 **Stops when you leave** | Leave a Meet, Zoom or calendar meeting and recording stops within seconds, so filing starts right away. Rejoin the same meeting and both parts are filed as one call. |
| 🪟 **Films only the call** | In Zoom, WhatsApp and the browser, only the call's window is filmed, not your chats or other tabs. |
| 💬 **Explain that: ⌃E** | Lost an acronym, a product or a name? A card explains the last 30 seconds. |
| 🧭 **Summarize: ⌃S** | Drifted off? The last minute in a few lines. Press either key again to look twice as far back, up to 16 minutes. |

### After the call: the work is already done

| | |
|---|---|
| 📝 **Notes worth reading** | Who was there, the substance in tight bullets, action items with owners and dates, each linked to its moment, plus the full transcript. |
| 🖼️ **Key screenshots** | The slides, demos, dashboards and charts shown on the call are saved with the notes, so you needn't replay the video. |
| ✉️ **The follow-up, drafted** | The recap and next step, in your own tone. One click saves a Gmail draft (right to left for Hebrew) or opens Mail or Outlook. Nothing is sent by itself. |
| 🎯 **Honest coaching** | What went well and what didn't, talk share, pace and interruptions, scored with timestamps, and your progress call to call. |
| ▶️ **Watch with transcript** | Replay any call with the transcript beside the video. Click a line to jump there, search, skip silences. |
| 🗂️ **Filed where you work** | Notion (a team database, your private one, or one per category), Obsidian or any folder of Markdown notes, Apple Notes, or a webhook to Zapier, Make, n8n or your own server. Notion is optional. |

<p align="center"><img src="docs/images/review-notes.png" width="900" alt="The Notes tab: participants, core subjects, action items with owners and due dates, and follow-ups, each with the moment it came up"></p>

## Gets smarter every call

| | |
|---|---|
| 🧑‍🤝‍🧑 **Knows who spoke** | Your voice print builds itself from your first calls. Guests are named from the invite and the call; an unknown voice stays "Speaker 2" rather than a guess. |
| 🔤 **Spells names right** | The names on the invite and the words you list (your product, your jargon) are spelled right in the transcript. |
| 🔁 **Remembers last time** | With someone you've met before, the notes get a **Since last time** line on what was left open. |
| ✍️ **Writes like you** | Follow-ups learn your style from your sent mail. |
| 💡 **Learns your call types** | It asks a call's type only when unsure, and suggests new types as patterns appear. |
| 🧠 **Shows what it learned** | **Settings → What it has learned** lists everything, each with **Forget**. |

## Make it yours

| | |
|---|---|
| 🗣️ **Set up by talking** | Say *"add a hiring category, kept on this Mac"* and Claude writes the settings, after your OK. |
| 🔒 **Your sharing rules** | Per call type: the team, your private database, its own database, "ask me after the call", or never leave the Mac. Personal calls stay on this Mac unless you pick a place for them, and a missing place falls back to the more private one. A team just shares one Notion database. |
| 🛠️ **Suggest a feature, or build it** | **Suggest a feature…** and **Report a bug…** write it up with your AI and post it on GitHub. Or **Build it myself** / **Fix it myself**: your own AI writes, tests and reviews the change, and opens a pull request only after you say yes. |
| 🏠 **Claude, ChatGPT or local** | Same features and guards on Claude Code or Codex. With Codex, a model on your Mac (Ollama, LM Studio) can write the notes; it's slower, has no web search, and Notion filing needs a capable model. [Details](docs/GUIDE.md#using-a-local-model). |
| 🔢 **Tokens per call** | Home shows how many AI tokens each call used, step by step. |
| 🩺 **Keeps itself healthy** | **Check everything** tests setup, sign-in, connections and filing, with a fix button where something's wrong. Signed updates install between calls (or on **Check now**). |

## What leaves your Mac

Audio and video never do. These are the main things that do, plainly. "The AI" is Claude (Anthropic) on your claude.ai login, or OpenAI when you use Codex.

| What | Where it goes | Off switch |
|---|---|---|
| Each call's transcript and stills from the video, to write the notes. Calls set to `local` and personal calls are read too, but never filed. | The AI | none, unless you use a local model |
| What earlier calls' notes say about the same people | The AI | `rememberEarlierCalls` |
| The guests' names, emails and companies, for the brief | The AI, a web search, your Notion and Gmail, and the read-only tools it found in your connectors | `webLookup`, `briefNotion`, `briefEmail`, **Other sources** |
| Up to 20 of your sent email threads, about once a week | The AI, through your Gmail connector | `followUpLearnStyle` |
| The next 12 hours of your Google Calendar, when macOS Calendar doesn't have it | The AI, through your calendar connector | `calendarConnector` |
| The notes; a Notion page also gets the brief you saw (all of it only when the page stays yours; on a team page only who they are and what their company does) | Notion, a folder, Apple Notes or a webhook, only where you choose | your sharing rules, `briefInNotes` |
| Your voice print (numbers, not audio) | The team's Notion database | `shareVoicePrint` |

The complete list is in [the guide](docs/GUIDE.md#what-leaves-your-mac), and the limits of what is protected in [SECURITY.md](SECURITY.md).

## Recall and typical cloud call recorders

| | Recall | A typical cloud call recorder |
|---|---|---|
| **On the call** | Nothing joins. It records on your Mac. | A bot usually joins as a participant. |
| **Recordings** | Stay on your Mac. | Stored on the vendor's servers. |
| **AI** | Claude, ChatGPT or a local model, on your own login. | The vendor's AI, on the vendor's cloud. |
| **Cost** | Free and open source, on the plan you already have. | Usually priced per seat. |
| **Built for** | One person, or a small team sharing a Notion database. | Usually whole teams, rolled out by an admin. |
| **Your notes** | Notion, Markdown, Apple Notes or your own webhook. | Mostly inside the vendor's app. |
| **The code** | Open. Read every line. | Closed. |

<sub>Gong is a trademark of its owner. Recall is an independent open-source project and is not affiliated with, endorsed by or connected to Gong or any other vendor. Cloud products differ, so check theirs for specifics. If you need org-wide dashboards, forecasting or admin controls, a cloud product is the right tool. This one is for you.</sub>

## Install

**You need** an Apple-silicon Mac on macOS 15 or newer, and a claude.ai account (Claude Code) or a ChatGPT account (Codex). Connecting Google Calendar and Notion to your AI is optional.

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ronnissimm/recall/main/install)"
```

No git needed. The line installs Apple's command line tools if they're missing, downloads Recall to `~/Documents/recall` (on your Mac the app is called CallRecorder), checks that the newest release is signed by the maintainers' key, and only then runs its installer. Read it first if you like: it's one short file, [`install`](install). It asks which AI to use and signs you in, then does the rest by itself: Python if your Mac has none new enough, local Whisper and signed updates. Claude sets itself up from your Notion, calendar and `CLAUDE.md`, macOS asks for recording permissions, and your next call is recorded and written up.

Notes are kept on your Mac until you choose a place for them. If Claude finds a calls database in your Notion, Home offers it in one click, and the calls you already have go there too.

Joining a team, installing with git, a fork, a zip, or checking a release's signature yourself: see [Install options](docs/GUIDE.md#install-options).

**Uninstall:** `~/Documents/recall/scripts/uninstall.sh` (add `--dry-run` to see what it would remove). It keeps your recordings unless you type `delete`. [More](docs/GUIDE.md#uninstall).

## Learn more

- [The guide](docs/GUIDE.md): how it works, where calls go, Codex and local models, using it, updates, privacy and every setting.
- [DETAILS](docs/DETAILS.md), [SECURITY](SECURITY.md), [ARCHITECTURE](ARCHITECTURE.md) and [CONTRIBUTING](CONTRIBUTING.md).

## Built on

Nothing below is shipped in this repo: the installer gets the packages from PyPI and the models from Hugging Face.

| Part | Licence |
|---|---|
| [mlx-whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper), with OpenAI's Whisper large-v3-turbo weights (`mlx-community/whisper-large-v3-turbo`) | MIT |
| [Silero VAD](https://github.com/snakers4/silero-vad) | MIT |
| [SpeechBrain](https://speechbrain.github.io) and its ECAPA speaker model (`speechbrain/spkrec-ecapa-voxceleb`) | Apache-2.0 |
| PyTorch and torchaudio | BSD-style |
| [PyAV](https://github.com/PyAV-Org/PyAV) (its wheels bundle FFmpeg, LGPL) | BSD-3-Clause |
| Pillow | MIT-CMU |
| NumPy | BSD-3-Clause |
| cryptography | Apache-2.0 or BSD-3-Clause |
| huggingface_hub | Apache-2.0 |

## License

[Apache License 2.0](LICENSE); see also [NOTICE](NOTICE). Contributions are welcome under the same license; see [CONTRIBUTING.md](CONTRIBUTING.md). Report security problems privately, as [SECURITY.md](SECURITY.md) describes.
