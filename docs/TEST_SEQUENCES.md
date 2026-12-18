# Relay test sequences

Requests to type into Relay's bar, grouped so each run checks one thing. For each one, check four things: the chat it went to, the tone, whether it used what was said earlier, and the time on the green Sent line.

## Before you start

- Setup is done: shortcut added, both automations **Enabled** on and **Notify** off.
- **Setup › Sample chats** is on for the formal and casual tests. Every sample member is your own number, so those texts come back to you and nobody else is texted.
- Open Messages, then Relay, so a sync runs before you start.
- Tap any chat to see its latest texts. **Full chat** shows every text Relay has from it.
- Sections 1 to 5 run in **Proactive** (the switch at the top), where Relay finds the chat from your words. Section 6 is **Reactive**.

## 1. Banana: recalling the past texts

banana is a real contact. The chat already has a road trip on Saturday, leaving at 9, chips, ice, and banana's charger in your car.

| Step | Banana sends | You type in Relay | Look for |
|---|---|---|---|
| 1 | wait what time are we leaving sat? | reply to banana | 9 |
| 2 | and what are you bringing again | reply to banana | chips and ice |
| 3 | | text the guy whose charger i have that ill bring it saturday | finds banana without the name |
| 4 | | ask banana if we're still on | mentions the Saturday road trip |

Wait a few seconds after banana's text before you type, so it syncs.

## 2. Formal (sample chats)

Work and service contacts. Expect full sentences, polite wording, and a softened no with an alternative when you turn something down.

| You type | What the chat says | Look for |
|---|---|---|
| tell daniel i cant do a call right now, maybe 3 | Daniel Price asks you to hop on a call now about the timeline | polite, offers 3 PM, no slang |
| reply to dana, 3 works | Dana Whitfield (recruiter) asks to move the call to 3 PM ET | confirms 3 PM ET, professional |
| tell the recruiter from northline im not looking right now | Morgan Ellis pitches a platform role | found from "northline", thanks them, declines politely |
| confirm the plumber for tomorrow | a number-only chat: Brightline Plumbing, tomorrow at 9 AM | found without a name, confirms 9 AM |
| tell rachel i cant make 2, can we push to 3 | Rachel Torres asks if you're still on for 2 | softened decline, offers 3 |

## 3. Casual (sample chats)

Friends and family. Expect short, lowercase texts in your own style, and a blunt no.

| You type | What the chat says | Look for |
|---|---|---|
| reply to jordan | Jordan Reyes: "sick. meet at the gym at 11?" | short yes for 11 |
| tell jose im down, ill bring salsa | José: tacos tonight, bring salsa and chips | casual, no "Hi José" |
| ask tia what time brunch is | Tia Brooks: still on for brunch? | casual, maybe an emoji, like your past texts to her |
| tell the meme team i can drive friday | group: wings friday, who's driving | goes to the group, not one person |
| tell jordan i cant make it saturday | climbing Saturday at 11 | blunt and short, unlike the Daniel decline |

To compare tone directly, run "tell daniel i cant make it" and "tell jordan i cant make it" one after the other.

## 4. Picking the right person

| You type | Look for |
|---|---|
| tell sam yes grab my usual | Sam Lee (coffee Thursday), not Sam Ortiz |
| tell sam ill bring my shoes tues | Sam Ortiz (climbing gym) |
| tell dan standup at 10 works | Dan Kim (standup), not Daniel Price |
| tell him im on my way | no name, so Relay asks who |

## 5. Edits and deletes (nice to have)

1. Banana sends a text and edits it within 15 minutes. Open Relay, and the chat shows the new words.
2. Delete a text in Messages on the iPhone. Open Relay, and it's gone within a few seconds. Deletes are caught within the last 30 minutes on every sync, and among your newest 150 texts when Relay is open.

## 6. Reactive: answering the queue

Switch to **Reactive**, with **Sample chats** on. The queue lists every chat whose newest text is theirs, newest first: Jordan Reyes at the top, then Sam Lee, Mom, Daniel Price, Work crew, Rachel Torres. Real chats mix in by time. The bar reads "Tell Jordan Reyes…": it answers the top chat unless you tap another.

| Step | Do | Look for |
|---|---|---|
| 1 | Read the list | each row starts with who wrote the newest text: "Jordan Reyes: sick. meet at the gym at 11?", "Priya Shah: ok moved it…" in Work crew. Jonathan Smith and Tia Brooks aren't here: you texted last |
| 2 | Type "yes 11 works" | goes to Jordan; the green Sent line shows, then Jordan leaves the queue and the bar reads "Tell Sam Lee…" |
| 3 | Type "yes please" | Sam Lee: a short yes to your usual |
| 4 | Swipe Mom left, tap **Skip** | Mom moves to **Later**; the bar now reads "Tell Daniel Price…" |
| 5 | Type "cant right now, maybe 3" | Daniel: polite, offers 3 PM |
| 6 | Type "ill take notes" | goes to the Work crew group, not to Priya alone |
| 7 | Tap Dan Kim further down, type "10 works" | goes to Dan Kim, not the top of the queue |
| 8 | Swipe Mom in Later, tap **Back** | Mom is back in the queue |
| 9 | Have banana text you, then pull down on the list | banana joins the queue as "banana: …" |
| 10 | Get a sign-in code by text (any site with SMS codes) | the code is **not** in Reactive; switch to Proactive and it's there |

In Proactive, chats you texted last read "You: …", e.g. Jonathan Smith's "You: will do, prob just me".
