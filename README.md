# Relay

Relay is an iPhone app that lets an AI read and send your iMessages. You say what to send ("tell mom I'm running late", "reply to Sam"), and Relay finds the chat, writes the text in the way you write in that chat, and sends it. Your messages are kept in a database on the iPhone. Apple gives apps no access to Messages, so Relay reads and sends through one Apple Shortcut.

**Tested on:** iPhone 17 Pro Max, iOS 27.3. Built with Xcode 27.0 on macOS 27.0. The deployment target is iOS 26.0, but no iOS 26 device was tested.

## Setup

You start with only the app installed. Each setup step checks itself, and says what to do when the check fails.

1. **Add the Relay Messages shortcut.** The shortcut is bundled in the app. Tap **Add Shortcut**, add it in Shortcuts, and come back.
2. **Allow reading and sending.** Enter your phone number, pick how many of your newest texts to import and how far back (300 texts and 30 days to start; the slider shows the expected time, about 30 seconds for 300 including your taps), and tap **Start**. Shortcuts opens once. It asks up to 4 times: to run Relay's actions, to send a text, to share Relay's dates with Messages, and, once it has read your messages, to share them with Relay. Tap **Allow** or **Always Allow** each time. The first run imports your newest chats and sends you one test text ("Relay setup test: sending works ✓"), so every permission prompt comes up now and never again. Then it returns to Relay.
3. **Let it run on its own.** Tap **Open Shortcut**. On each of its two automations, tap the circled arrow, then turn **Enabled** on and **Notify** off (Setup shows a picture). Tap **Test**, allow notifications (how Relay hands texts to the shortcut), and leave Relay, for anywhere but Messages, whose "opened" automation runs the shortcut too: iOS runs the automation only while Relay isn't on screen. The test starts when you leave, and a notification says when it passed (or, 20 seconds on, that it didn't run).

After setup, the **Setup** tab shows every requirement with a live check and one fix for it: the shortcut (imported, and only one copy), the automations, notifications, and the model key. To set up again, tap **Reset everything** under Diagnostics. After a confirmation it deletes Relay's messages, chats and settings on the iPhone and starts setup over; the Relay Messages shortcut you delete yourself in Shortcuts (Relay can't), so setup adds it fresh.

The demo build carries an OpenRouter key, so a tester needs no key of their own. A key typed in Setup replaces it. Setup also picks the model: DeepSeek V4.1 Flash (the default) or Inkling 2 Small.

### Building from source

```sh
brew install xcodegen
echo 'OPENROUTER_KEY = sk-or-...' > Secrets.xcconfig   # optional, git-ignored
xcodegen generate
open Relay.xcodeproj                                    # run on an iPhone
```

To build for your own iPhone, first set two values in `project.yml`, then run `xcodegen generate`: `DEVELOPMENT_TEAM` to your Apple team, and `bundleIdPrefix` to your own (bundle IDs are unique across Apple). A free Apple account works, but the app then needs reinstalling every 7 days. Without a key in `Secrets.xcconfig`, add one in Setup.

Shortcuts automations don't run in the Simulator, so use a real iPhone. If you change the shortcut, rebuild and re-sign it with `python3 Shortcut/build_shortcut.py`. This needs macOS's `shortcuts sign`.

## The shortcut

`Shortcut/Relay Messages.shortcut` (built by `Shortcut/build_shortcut.py`) does two jobs:

- **Send.** It asks Relay for a text waiting to go out, sends it with Messages' Send Message action, and tells Relay it was sent.
- **Sync.** It asks Relay which dates to read, runs Find Messages for that window, and hands every message to Relay in one call as plain fields: GUID, text, date, sender, chat, and members the first time a chat comes up.

It ships with two automations:

- "A notification from Messages or Relay arrives": a new text came in, or Relay has a text to send.
- "Messages or Relay is opened": catches texts you typed yourself.

Nothing in the shortcut talks to the network.

## How it works

**Sync.** Relay decides each sync window. Every message's Messages GUID is its primary key, so a repeat is dropped and counted as a duplicate.

- **First import:** one read of your newest texts, as many and as far back as you pick in step 2 (50 to 1,000 texts, a week to a year; 300 and 30 days to start), whichever ends first. Relay keeps every text it read from up to 40 chats (the model still sees only a chat's last 15), and step 2 says how far back that reached. Shortcuts can only read texts by date: Find Messages has no chat filter, and reading chat by chat with Find Conversation didn't work (its last-active dates were stale on iOS 27.3: it listed about 4 of 17 active chats). Shortcuts is slow, and a big import heats the phone.
- **Later syncs:** everything since the newest stored message, re-reading the last 30 minutes. Opening Relay (not coming back from its own send), or a sync while it's open at most once a minute, rechecks further: your newest 150 texts, where older ones are only compared with what Relay has, never added. A text read again with other words at the same moment was edited, and is changed in place; one that doesn't come back, or comes back empty, was unsent or deleted, and is taken out. A sent text's time moves by about 50 ms once Apple's server has it, so the same words from you within 2 seconds count as one text. Find Messages reads newest first, so a read that hits its limit is checked only back to its oldest text. Removal is skipped when a read had an unreadable item or overlapped another run.
- **Older chats:** off by default; a chat that wasn't in the read comes in when someone texts in it. **Setup › Import more in the background** (30 days, a year, or everything) reads older batches of 300 every other sync until the range is in, keeping every text. Until it's done a new text can wait one sync, which is why it's opt-in.
- **Your own sends:** a text Relay sends is stored right away, so the next request already sees it. If the shortcut didn't report the text's GUID, the next sync swaps the real one in instead of storing it twice.

**A request.**

1. Relay shortlists the likely chats on the iPhone, with no model call. It goes by names, members, nicknames, relationship words ("mom"), group words ("the work chat") and one-letter typos. When nothing matches clearly, the user's group chats go on the list too, so "tell the boys…" can find a group whose name doesn't say so.
2. One prompt goes to the model: the request, the top 3 chats with why each matched, and the first one's last 15 messages. The model decides which chat the request means. It has three tools, `search_conversations`, `read_conversation` and `send_message`. Usually it calls `send_message` once; when the chat is only described by what was said ("the guy who went all in on VOO"), it searches the messages first. Search matches other forms of a word ("plumber" finds "Plumbing", "taco" finds "tacos"), puts chats with more of the words first, and shows the text that matched. The last of its 4 calls can only send or ask, so a request it can't place ends in a question.
3. Relay hands the text to the shortcut, which sends it. With Relay in the background (the glasses case), a local notification fires the shortcut's automation, and nothing comes on screen. With Relay on screen, Relay runs the shortcut directly: Shortcuts opens for about a second and comes back. That run only sends; coming back to Relay runs the shortcut's "opened" automation, which syncs in the background.

The Assistant has two modes at the top:

- **Reactive** is a queue of the chats waiting on you (their text is the newest). The bar at the bottom answers the next one ("Tell Rachel Torres…"); answer it and the bar moves on. **Skip** one (the button, or swipe) to answer it later: it moves to **Later** until a newer text brings it back.
- **Proactive** lists every chat. Pick one and say what to send, or pick none and just say it ("ask johnny where the pizza place is"): Relay finds the chat from your words.

In both, tap a chat to see its latest messages; that also points the bar at it.

Under each result the app shows the time from request to sent text, and how many model calls it took. **Diagnostics** keeps the last 200 requests' timings: total, model time and calls, and send time, with the median and the slowest. Timings and outcomes only, no text.

Tap a chat to see its latest texts; **Full chat** shows every text Relay has from it. Manual test requests, real and sample, formal and casual, are in [docs/TEST_SEQUENCES.md](docs/TEST_SEQUENCES.md).

### Sample chats

The **Sample chats** switch in Setup adds the lab's 18 made-up chats for demos, listed with your real ones: formal (Daniel Price, a recruiter) and casual (Jordan Reyes, José). Every member's number is replaced with yours, so a text Relay sends to one of them really goes out through the shortcut, to your own number, and nobody else is texted. Your chat with yourself isn't listed, so those texts don't crowd the top of the list. They never move the sync cursor, and switching it off takes them out.

## Privacy

- **On the iPhone:** messages and participant info (names, numbers) are kept in one SQLite file inside Relay's sandbox. There's no Relay server, account or analytics.
- **To the model:** writing a text sends the request and the chat's recent messages to OpenRouter. Every request requires zero data retention and no prompt collection (`zdr: true`, `data_collection: deny`). Messages are processed there, never stored.
- **Verification codes:** a code from a service (a short code or a number not in Contacts, e.g. "G-482913 is your Google verification code") is dropped at import, never stored, so it can't reach search or the model. Other service texts, like bank alerts, are kept but stay out of Reactive.
- **Logs:** Relay logs counts, keys and statuses only, never message text or names. The Diagnostics screen (request timings, sync counts, shortcut runs) stays on the iPhone.
- **Notifications:** the one Relay posts to trigger a send says only "Sending your text…".

## Design decisions and trade-offs

- **Shortcuts is the only bridge.** It is Apple's only supported way for an app to read and send iMessages, and nothing has to run on a Mac. The cost: Relay depends on the user's automations being on, and a send from the open app flashes Shortcuts.
- **One read at setup, and keep all of it.** Every chat's newest 10 would mean reading every text in between, in more runs, with more asks. One read of the newest 300 covers the people you text most, keeps every ask in setup, and leaves later syncs to new texts only. Everything it read is stored: the cost is the reading, and search finds more.
- **Permissions up front.** The first run sends one text to yourself as well as importing, so the send prompt comes up during setup, not halfway through your first real request.
- **The phone shortlists, the model decides.** Three ways were compared on the mock chats (`relay-lab --identify-eval`, 23 requests × 5): the phone deciding alone, the model picking from the phone's shortlist, and the model searching from scratch. The shortlist was as accurate as the phone alone (109 vs 110 of 115, no wrong sends) at the same speed (0.53 s median, 1.35 model calls), and placed "the boys" in one call; searching from scratch took 3 calls (1.33 s) and sent one text to the wrong chat. 20 more requests that only the messages' words can place (`relay-lab --search-eval`, × 5) went from 89 to 99 of 100 right after the word-form and last-call changes, with no wrong sends.
- **Voice from the chat itself.** Each chat's own recent texts show how you write there. When you haven't texted in a chat, the model goes by the other person's texts, and leans professional when they don't make it clearly casual.
  - An earlier build had a setup step that wrote two voice guides, casual and professional, from two chats it picked. Side by side with and without the guides, the guides made replies worse: they repeated stock phrases ("will do" in 5 of 7 casual chats) and copied lines from one formal chat into another. On a real phone, the step picked a family chat as the "professional" one. So it was removed.
- **Every text sends.** Approval is optional in the brief, so Relay sends without asking. The one exception: if the person you named is only in a group chat with you, Relay asks before sending to the group.
- **Replies judged by hand.** `relay-lab`, a Mac app, runs the same agent on 18 made-up chats. Its patterns come from real chats, with no real names, numbers or companies. You pick a chat, ask for a reply or a new text, and read what it writes.

## Limitations

- iOS 27.3 doesn't run the "notification from Relay" automation while Relay is on screen. Sends from the open app go through Shortcuts for a moment.
- Sync runs only when an automation fires: a Messages notification, or opening Messages or Relay. A text in a chat whose notifications are hidden arrives at the next sync.
- Shortcuts keeps both copies when the shortcut is added twice. Relay runs it by its exact name and warns when there's more than one.
- iOS 27.3 gives the Shortcut no conversation ID, so chats are told apart by display name. When a contact is saved or renamed, a one-on-one chat is matched back to the old one by the person's number or email, so it stays one chat (only for the most recent chats, where the Shortcut reads members). A renamed group chat starts a new chat.
- Shortcuts' message type has no "sent by me" flag. Relay recognizes your texts by your number (entered in setup) and their sender field. Shortcuts gives no sender for a number that isn't in Contacts, so texts from one read as yours ("You:"), and such a chat isn't listed in Reactive. Short-code chats (3 to 6 digits) are the exception, taken as theirs. Verification codes from either are dropped at import whatever the sender says.
- Edits, unsends and deletes are picked up within the 30-minute re-read (which covers iMessage's 15-minute edit and 2-minute unsend limits), or among your newest 150 texts when you open Relay. A text deleted further back stays in Relay.
- Text only, in English. No images, attachments, reactions or voice notes; that matches the brief's scope.
- Known reply problems:
  - A bare "reply" decides what to say: it can accept an invitation, or propose a time you never gave.
  - A first text to a formal contact can read generic (an opening "Hi <name>," or an em dash).
  - Sometimes a reply reuses wording from earlier in the chat.
- The OpenRouter key is built into the demo build, so the build isn't fit to distribute.

## Repository

| Path | What |
|---|---|
| `App/` | The iPhone app: setup, the Assistant (Reactive and Proactive), Setup and Diagnostics, the App Intents the shortcut calls, sending. |
| `RelayCore/` | Swift package: the message store, sync windows, import parsing, the agent, chat resolution, OpenRouter client. |
| `RelayCore/Sources/relay-lab/` | The Mac lab for judging replies on made-up chats. |
| `RelayCore/Fixtures/` | The made-up chats (`make_mock_payloads.py` writes `mock_payloads.json`). |
| `Shortcut/` | The shortcut and the script that builds and signs it. |

```sh
cd RelayCore
swift test                                       # 97 tests
swift build -c release --product relay-lab && .build/release/relay-lab
```

The lab needs an OpenRouter key in `~/.config/relay-openrouter-key`.
