# Relay test sequences

Requests to type into Relay's bar. Banana is the main run; the other sections are two quick checks each. For each request, check four things: the chat it went to, the tone, whether it used what was said earlier, and the time on the green Sent line.

## Before you start

- Setup is done: shortcut added, both automations **Enabled** on and **Notify** off.
- **Setup › Sample chats** is on for sections 2 to 4. Every sample member is your own number, so those texts come back to you and nobody else is texted.
- Open Messages, then Relay, so a sync runs before you start.
- **Reactive** and **Proactive** are the switch at the top. Reactive lists the chats waiting on you and answers the top one; Proactive lists every chat and finds the chat from your words.
- Tap any chat to see its latest texts. **Full chat** shows every text Relay has from it.

## 1. Banana: the main run

banana is a real contact. The chat already has a road trip on Saturday, leaving at 9, chips, ice, and banana's charger in your car.

| Step | Mode | Banana sends | You type in Relay | Look for |
|---|---|---|---|---|
| 1 | Reactive | wait what time are we leaving sat? | reply | banana at the top as "banana: wait what time…"; the reply says 9; banana leaves the queue after Sent |
| 2 | Reactive | and what are you bringing again | reply | chips and ice |
| 3 | Proactive | | text the guy whose charger i have that ill bring it saturday | finds banana without the name |
| 4 | Proactive | | ask banana if we're still on | mentions the Saturday road trip; the row reads "You: …" after |

Wait a few seconds after banana's text before you type, so it syncs; pull down on the list if banana isn't there yet.

## 2. Formal vs casual (sample chats, Proactive)

| You type | What the chat says | Look for |
|---|---|---|
| tell daniel i cant make it | Daniel Price asks you to hop on a call now | polite, softened, offers another time |
| tell jordan i cant make it | Jordan Reyes: "sick. meet at the gym at 11?" | short, lowercase, blunt |

## 3. Picking the right person (sample chats, Proactive)

| You type | Look for |
|---|---|
| tell sam yes grab my usual | Sam Lee (coffee), not Sam Ortiz |
| tell him im on my way | no name, so Relay asks who |

## 4. Reactive queue (sample chats)

| Do | Look for |
|---|---|
| Swipe Mom left, tap **Skip**; then swipe her in **Later**, tap **Back** | Mom moves to Later, then back into the queue |
| Get a sign-in code by text (any site with SMS codes) | the code isn't in Relay at all: Relay never stores codes |

## 5. Edits and deletes (nice to have)

1. Banana sends a text and edits it within 15 minutes. Open Relay, and the chat shows the new words.
2. Delete a text in Messages on the iPhone. Open Relay, and it's gone within a few seconds. Deletes are caught within the last 30 minutes on every sync, and among your newest 150 texts when Relay is open.
