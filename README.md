# Relay

Relay is an iPhone app that lets an AI read and send your iMessages. You say what to send ("tell mom I'm running late", "reply to Sam"); Relay finds the chat, writes the text the way you write in that chat, and sends it. Apple gives apps no access to Messages, so Relay reads and sends through one Apple Shortcut, and keeps your messages in a database on the iPhone.

**Tested on:** iPhone 17 Pro Max, iOS 27.3 (Xcode 27.0, macOS 27.0). The deployment target is iOS 26.0, but no iOS 26 device was tested.

## Setup

You start with only the app installed. Each step checks itself and says what to do when the check fails.

1. **Add the shortcut.** Tap **Add Shortcut**, choose **Shortcuts**, tap **Add Shortcut**, and come back to Relay.
2. **Allow reading and sending.** Enter your phone number, pick how many of your newest texts to import and how far back (300 texts and 30 days to start; the slider shows the expected time, about 30 seconds for 300), and tap **Start**. Shortcuts asks 4 times: to run Relay's actions, to send, to share dates with Messages, and to share the messages it read with Relay. Tap **Always Allow** each time. The run imports your texts and sends you one test text ("Relay setup test: sending works ✓"), so every prompt comes up now and never again.
3. **Turn on the automations.** Tap **Open Shortcut**. On each of its two automations, tap the circled arrow, turn **Enabled** on and **Notify** off (Relay shows a picture). Tap **Test**, allow notifications, and leave Relay. A notification says when the test passed.

**When something is missing:** the **Setup** tab shows a live check for each requirement (the shortcut, only one copy of it, the automations, notifications, the model key) with one fix for each.

**If you tapped Don't Allow:** Shortcuts remembers it. Relay shows the way back: in Shortcuts, press and hold **Relay Messages** › **Details** › **Privacy**, allow Messages and Relay (or **Reset Privacy**), then tap **Start** again.

**To start over:** Setup › Diagnostics › **Reset everything**, then delete the Relay Messages shortcut in Shortcuts.

### Building from source

```sh
brew install xcodegen
echo 'OPENROUTER_KEY = sk-or-...' > Secrets.xcconfig   # optional, git-ignored
xcodegen generate
open Relay.xcodeproj                                    # run on an iPhone
```

To build for your own iPhone, first set two values in `project.yml`, then run `xcodegen generate`: `DEVELOPMENT_TEAM` to your Apple team, and `bundleIdPrefix` to your own (bundle IDs are unique across Apple). A free Apple account works, but the app then needs reinstalling every 7 days. Without a key in `Secrets.xcconfig`, add one in Setup.

Shortcuts automations don't run in the Simulator, so use a real iPhone. If you change the shortcut, rebuild and re-sign it with `python3 Shortcut/build_shortcut.py`. This needs macOS's `shortcuts sign`.

## How it works

**The shortcut** (`Shortcut/Relay Messages.shortcut`) does two jobs. *Send:* it asks Relay for a text waiting to go out, sends it with Send Message, and tells Relay it was sent. *Sync:* it asks Relay which dates to read, runs Find Messages, and hands the messages to Relay in one call. Two automations run it: a notification from Messages or Relay (a new text, or a text to send), and opening Messages or Relay. Nothing in the shortcut talks to the network.

**Sync.**

- **Setup** reads your newest texts once (up to the count and days you picked) and keeps every text it read, from up to 40 chats.
- **Later syncs** read everything since the newest stored text, re-reading the last 30 minutes to catch edits and unsends. Opening Relay rechecks your newest 150.
- **No duplicates:** each message has a stable ID, so a repeat is skipped. A text Relay sends is stored right away, so the next read already includes it.
- **Older chats** come in when someone texts. **Setup › Import more in the background** (off by default) fills in older ones.

**Tools.** The model gets three tools: `search_conversations` (by name or by what was said), `read_conversation`, and `send_message`. Each returns a clear status. Before the model is called, the phone shortlists the likely chats (names, nicknames, "mom", group words), so most requests take one model call and about 1-2 seconds. The last of 4 calls can only send or ask, so a request it can't place ends in a question, not an error.

**Two modes.** **Reactive** is a queue of the chats waiting on you; the bar answers the next one, or skip it for later. **Proactive** lists every chat; pick one, or just say who ("ask johnny where the pizza place is").

**Sample chats.** Setup › **Sample chats** adds 18 made-up chats for demos. Every member is your own number, so a text Relay sends to one comes back to you.

**Diagnostics** keeps each request's timing (total, model, send) and each sync's read time. Timings and counts only, no text.

## Privacy

- **On the iPhone:** messages and participant info live in one SQLite file in Relay's sandbox. No Relay server, account or analytics.
- **To the model:** a request sends the chat's recent messages to OpenRouter with zero data retention and no prompt collection (`zdr: true`, `data_collection: deny`).
- **Logs:** counts, keys and statuses only, never message text or names.
- **Verification codes** from services are dropped at import, never stored.

## Design decisions and trade-offs

- **Shortcuts is the only bridge.** It is Apple's only supported way for an app to read and send iMessages, with no Mac needed. The cost: Relay depends on the automations being on, and a send from the open app flashes Shortcuts.
- **One read at setup, and keep all of it.** Shortcuts can only read texts by date, not by chat, and reading is slow. One read of your newest 300 covers the people you text most and keeps every permission prompt in setup.
- **Permissions up front.** Setup sends one text to yourself as well as importing, so the send prompt comes up during setup, not in your first real request.
- **The phone shortlists, the model decides.** Compared on made-up chats, this was as accurate as the phone alone at the same speed, and handled "the boys" in one call; letting the model search from scratch took 3 calls and sent one text to the wrong chat.
- **Voice from the chat itself.** Each chat's own recent texts show how you write there, casual or professional.
- **Every text sends.** Approval is optional in the brief. The one exception: when the person is only in a group chat with you, Relay asks first.

## Known limitations

- iOS 27.3 doesn't run the "notification from Relay" automation while Relay is on screen, so sends from the open app go through Shortcuts for a moment.
- Sync runs only when an automation fires. A text in a chat with hidden notifications arrives at the next sync.
- Shortcuts gives no conversation ID, so chats are told apart by display name. A renamed group chat starts a new chat.
- Shortcuts has no "sent by me" flag and gives no sender for a number that isn't in Contacts, so texts from such a number read as yours ("You:"). Short-code chats (3 to 6 digits) are taken as theirs.
- Edits, unsends and deletes are caught within 30 minutes, or among your newest 150 texts when Relay opens.
- Text only, in English: no images, attachments, reactions or voice notes.
- A bare "reply" decides what to say, and can accept an invitation or propose a time you never gave.

## Repository

| Path | What |
|---|---|
| `App/` | The iPhone app: setup, Reactive and Proactive, Setup and Diagnostics, the App Intents the shortcut calls. |
| `RelayCore/` | Swift package: message store, sync, import parsing, the agent and its tools, chat resolution, OpenRouter client. |
| `RelayCore/Sources/relay-lab/` | A Mac app for judging replies on the made-up chats. |
| `Shortcut/` | The shortcut and the script that builds and signs it. |
| `docs/TEST_SEQUENCES.md` | Manual test runs, with banana as the main one. |

```sh
cd RelayCore
swift test                                       # 97 tests
swift build -c release --product relay-lab && .build/release/relay-lab
```

The lab needs an OpenRouter key in `~/.config/relay-openrouter-key`.
