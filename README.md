# Relay

Relay means to pass something along in stages—whether that's a message, a signal, a shift of workers, or a baton in a race.

Relay is an iPhone app that lets an AI read and send your iMessages. You say what to send ("tell mom I'm running late", "reply to Sam"); Relay finds the chat, writes the text the way you write in that chat, and sends it. Apple gives apps no access to Messages, so Relay reads and sends through one Apple Shortcut, and keeps your messages in a database on the iPhone.

**Tested on:** iPhone 17 Pro Max, iOS 27.3 (Xcode 27.0, macOS 27.0). The deployment target is iOS 26.0, but no iOS 26 device was tested.

App setup is designed around smart glasses integration, developer feedback, and an intuitive user experience.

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

Built to work with smart glasses input in mind. For scope and time, Relay's input is assumed to come from transcriptions.

- **Reactive:** A user with smart glasses should be able to respond to a queue of chats, sorted by newest. The bar answers the next one, with that chat already loaded: "reply", "tell her 9 works". Skip a chat to answer it later; a newer text brings it back. 
- **Proactive:** every chat. Pick one, or just say who it's for ("ask johnny where the pizza place is", "text the guy whose charger I have"), and Relay finds the chat.

**Tools.** The model writes each text with three tools:

| Tool | Input | What it does | Result |
|---|---|---|---|
| `search_conversations` | `query` | Finds chats by name, nickname, relationship ("mom"), group name, or words in the messages ("plumber" finds "Plumbing"). | Up to 5 chats: ID, name, members, why it matched (with the matching text), last message, last active. |
| `read_conversation` | `conversation_id`, `limit` (1-50) | Reads a chat's latest messages, oldest first; yours are labelled "Me". | The messages. |
| `send_message` | `conversation_id`, `text` | Sends one text, exactly as given, through the shortcut, and stores it right away so the next read includes it. | `sent`, with the chat and text. |

Every result has a status (`ok`, `sent` or `error`). An error says what went wrong and what to do next, e.g. "unknown conversation_id: call search_conversations to get an ID", or "send failed: the message was not sent; tell the user".

**A request.** Before the model is called, the phone shortlists the likely chats (names, nicknames, "mom", group words, typos), so most requests take one model call and about 1-2 seconds:

1. **Proactive:** find the chat (shortlist, or `search_conversations` when only what was said identifies it), read it, write and send. **Reactive:** the chat is already known, so read and send.
2. The prompt carries the chat's last 15 messages, so `read_conversation` is only needed for more.
3. At most 4 model calls; the last can only send or ask, so a request Relay can't place ends in a question, not an error.

**The shortcut** (`Shortcut/Relay Messages.shortcut`) does two jobs. *Send:* it asks Relay for a text waiting to go out, sends it with Send Message, and tells Relay it was sent. *Sync:* it asks Relay which dates to read, runs Find Messages, and hands the messages to Relay in one call. Two automations run it: a notification from Messages or Relay (a new text, or a text to send), and opening Messages or Relay. Nothing in the shortcut talks to the network.

**Sync.**

- **Setup** reads your newest texts once (up to the count and days you picked) and keeps every text it read, from up to 40 chats.
- **Later syncs** read everything since the newest stored text, re-reading the last 30 minutes to catch edits and unsends. Opening Relay rechecks your newest 150.
- **No duplicates:** each message has a stable ID, so a repeat is skipped. A text Relay sends is stored right away, so the next read already includes it.
- **Older chats** come in when someone texts. **Setup › Import more in the background** (off by default) fills in older ones.

**Sample chats.** Setup › **Sample chats** adds 18 made-up chats for demos. Every member is your own number, so a text Relay sends to one comes back to you.

**Diagnostics** keeps each request's timing (total, model, send) and each sync's read time. Timings and counts only, no text.

## Privacy

- **On the iPhone:** messages and participant info live in one SQLite file in Relay's sandbox. No Relay server, account or analytics.
- **To the model:** a request sends the chat's recent messages to OpenRouter with zero data retention and no prompt collection (`zdr: true`, `data_collection: deny`).
- **Logs:** counts, keys and statuses only, never message text or names.
- **Verification codes** from services are dropped at import, never stored.

## Design decisions and trade-offs

- **Shortcuts is the only bridge.** It is Apple's only supported way for an app to read and send iMessages, with no Mac needed. The cost: Relay depends on the automations being on, and a send from the open app flashes Shortcuts.
- **One read at setup, and keep all of it.** I found Shortcuts can only read texts by date, not by chat, and reading is slow. One read of your newest 300 covers the people you text most and keeps every permission prompt in setup.
- **Permissions up front.** Setup sends one text to yourself as well as importing, so the send prompt comes up during setup, not in your first real request.
- **The phone shortlists, the model decides.** Compared on made-up chats, this was as accurate as the phone alone at the same speed, and handled "the boys" in one call; letting the model search from scratch took 3 calls and sent one text to the wrong chat.
- **Two voices: casual and professional.** Professional has a general, universal style (full sentences, minimal miscommunication), and more importantly keeps the model from saying the wrong thing, so it's used for strangers and anywhere uncertain. Casual is for people the user knows well, and is about matching the user's own style. Each chat's recent texts show how you write there. There are more variations by relationship (semi-formal, intimate, strangers), which the chat's history fills in.
- **Latency** (request to sent text, iPhone 17 Pro Max): 6 requests in the demo averaged 1.4 s (median 1.15 s): one-call requests (naming the person, or answering a Reactive chat) averaged 1.22 s over 5, and the one search 2.1 s. An earlier run on the same phone stayed within 1.0-1.8 s, except a search at 2.2 s. Naming the person or answering a Reactive chat takes one model call. In Proactive, search quality and time drive the slower cases: finding a chat by what was said (2.1 s), reading further back, or an unclear request (up to 4 calls, ending in a question). The first request after launch took 1.6 s, likely the first connection.

## Known limitations

- iOS 27.3 doesn't run the "notification from Relay" automation while Relay is on screen, so sends from the open app go through Shortcuts for a moment.
- Sync runs only when an automation fires. A text in a chat with hidden notifications arrives at the next sync.
- Shortcuts gives no conversation ID, so chats are told apart by display name. A renamed group chat starts a new chat.
- Shortcuts has no "sent by me" flag and gives no sender for a number that isn't in Contacts, so texts from such a number read as yours ("You:"). Short-code chats (3 to 6 digits) are taken as theirs.
- Edits, unsends and deletes are caught when a sync runs within 30 minutes of the text being sent (iMessage allows edits within 15 minutes and unsends within 2), or among your newest 150 texts when Relay opens; anything older stays as it was. Unit-tested, but not yet tested in production.
- Text only, in English: no images, attachments, reactions or voice notes.
- A bare "reply" decides what to say, and can accept an invitation or propose a time you never gave.
- Designed around brief conversations and speed: the model's output is capped at 300 tokens (`maxTokens` in `RelayCore/Sources/RelayCore/Agent/OpenRouterClient.swift`), about 200 words, to keep replies short and fast. A long reply (e.g. to a multi-paragraph HR message) could be cut off and fail to send.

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
