#!/usr/bin/env python3
"""Builds mock_payloads.json: made-up iMessage syncs in the exact shape the Relay
Messages Shortcut sends on iOS 27.3, so tests (and the app's sample chats) go through
the same parsing and import code as a real sync.

    python3 RelayCore/Fixtures/make_mock_payloads.py

The real shape, as read on an iPhone 17 Pro Max (iOS 27.3):
  - one JSON object per line, every value a string;
  - chatId is always empty (conversationGUID isn't filled in), so chats are told
    apart by chatName (the display name);
  - from is empty for your own messages and the contact's name (or number) otherwise;
  - date is seconds since 1970, with a fraction;
  - members is filled on the first message of a chat only, and only for the first
    N chats (newest first): text of one JSON object per person, numbers joined by
    new lines.
Messages here carry minutes_ago instead of a date; MockPayloads renders real dates.
No real people or messages: every number is a 555 number, every name made up.
"""
import json, os

HERE = os.path.dirname(os.path.abspath(__file__))
OWNER = {"name": "Alex", "number": "+15550100000"}


def person(name, *phones, email=""):
    return {"name": name, "phones": "\n".join(phones), "emails": email}


# The eval's chats, with the people's numbers, plus chats picked to break things.
base = json.load(open(os.path.join(HERE, "synthetic_chats.json")))
chats = []
for c in base["conversations"]:
    people = []
    for i, p in enumerate(c["participants"]):
        h = p.get("handle") or "+1555019%04d" % (len(chats) * 10 + i)
        people.append(person(p["name"], email=h) if "@" in h else person(p["name"], h))
    chats.append({"name": c["name"], "members": people,
                  "messages": [{"from": "" if m["from"] == "me" else m["from"], "text": m["text"],
                                "minutes_ago": m["minutes_ago"]} for m in c["messages"]]})

me = ""
chats += [
    # A number not saved in Contacts: Shortcuts calls the person "No Name".
    {"name": "+1 (416) 555-0142", "members": [person("No Name", "+14165550142")], "messages": [
        {"from": "+1 (416) 555-0142", "text": "hey is this alex? its marco from the climbing gym", "minutes_ago": 1500},
        {"from": me, "text": "yea hey marco whats up", "minutes_ago": 1490},
        {"from": "+1 (416) 555-0142", "text": "we're doing a bouldering night thurs if you're in", "minutes_ago": 1480}]},
    # Emoji in the name, quotes, new lines and a backslash in the text.
    {"name": "José 🌮", "members": [person("José 🌮", "+15550100031")], "messages": [
        {"from": "José 🌮", "text": "tacos tonight?? 🌮🌮", "minutes_ago": 300},
        {"from": me, "text": "yea down", "minutes_ago": 295},
        {"from": "José 🌮", "text": "he said \"bring salsa\"\nand chips \\ whatever", "minutes_ago": 290}]},
    # A group named in Chinese, mixed-language texts.
    {"name": "家人", "members": [person("妈妈", "+15550100041"), person("爸爸", "+15550100042")], "messages": [
        {"from": "妈妈", "text": "周末回家吃饭吗", "minutes_ago": 800},
        {"from": me, "text": "回 sat night ok", "minutes_ago": 790},
        {"from": "爸爸", "text": "好的 👍", "minutes_ago": 780}]},
    # One person with two numbers: Relay sends to the first.
    {"name": "Grandpa Joe", "members": [person("Grandpa Joe", "+15550100051", "+15550100052")], "messages": [
        {"from": "Grandpa Joe", "text": "Did you get the birthday card I mailed?", "minutes_ago": 2000},
        {"from": me, "text": "yea got it thank you!! love you", "minutes_ago": 1990}]},
    # Another Chris, in a one-on-one chat (there's one in Brunch club too).
    {"name": "Chris Park", "members": [person("Chris Park", "+15550100061")], "messages": [
        {"from": "Chris Park", "text": "you still have my drill?", "minutes_ago": 3100},
        {"from": me, "text": "yea ill drop it off tmrw", "minutes_ago": 3090}]},
    # A photo with no text, and a tapback, as Find Messages returns them.
    {"name": "Nina Alvarez", "members": [person("Nina Alvarez", "+15550100071")], "messages": [
        {"from": "Nina Alvarez", "text": "", "minutes_ago": 4000},
        {"from": me, "text": "omg where is this", "minutes_ago": 3990},
        {"from": "Nina Alvarez", "text": "Loved “omg where is this”", "minutes_ago": 3985}]},
    # A group with no name: chatName comes back empty, so there's nothing to tell it
    # apart by. Relay rejects these rather than merging them with other chats.
    {"name": "", "members": [person("Ana", "+15550100081"), person("Leo Martin", "+15550100082")], "messages": [
        {"from": "Ana", "text": "who's driving saturday", "minutes_ago": 5000},
        {"from": me, "text": "i can", "minutes_ago": 4990}]},
    # Your own number: texts to yourself are all "from you".
    {"name": "+1 (555) 010-0000", "members": [person("No Name", OWNER["number"])], "messages": [
        {"from": me, "text": "reminder: dentist 3pm wed", "minutes_ago": 6000}]},
    # Older chats, so there are more than 15 and the cap is exercised.
    {"name": "Dentist Office", "members": [person("Dentist Office", "+15550100091")], "messages": [
        {"from": "Dentist Office", "text": "Reminder: your cleaning is Wed at 3:00 PM. Reply C to confirm.", "minutes_ago": 9000},
        {"from": me, "text": "C", "minutes_ago": 8990}]},
    {"name": "Coach Ray", "members": [person("Coach Ray", "+15550100101")], "messages": [
        {"from": "Coach Ray", "text": "practice moved to 7 this week", "minutes_ago": 12000}]},
    {"name": "89203", "members": [person("No Name", "89203")], "messages": [
        {"from": "89203", "text": "Your code is 482913. Don't share it with anyone.", "minutes_ago": 15000}]},
    # A nickname with nothing saved: "tell johnny…" should find him. Two of your texts, so
    # step 4's voice picks pass him by.
    {"name": "Jonathan Smith", "members": [person("Jonathan Smith", "+15550100121")], "messages": [
        {"from": "Jonathan Smith", "text": "you around this weekend?", "minutes_ago": 25000},
        {"from": me, "text": "yea prob", "minutes_ago": 24990},
        {"from": "Jonathan Smith", "text": "bbq at mine saturday if ur free", "minutes_ago": 24980},
        {"from": me, "text": "will do", "minutes_ago": 24970}]},
    # A friend you text in emoji runs. Spelled right, so she isn't step 4's casual pick.
    {"name": "Tia Brooks", "members": [person("Tia Brooks", "+15550100131")], "messages": [
        {"from": "Tia Brooks", "text": "did you see the video", "minutes_ago": 30000},
        {"from": me, "text": "yes 😂😂😂", "minutes_ago": 29990},
        {"from": "Tia Brooks", "text": "im crying", "minutes_ago": 29980},
        {"from": me, "text": "no way 💀💀💀", "minutes_ago": 29970},
        {"from": "Tia Brooks", "text": "love you", "minutes_ago": 29960},
        {"from": me, "text": "love you more 🥹❤️✨", "minutes_ago": 29950},
        {"from": "Tia Brooks", "text": "are we still on for brunch?", "minutes_ago": 29940}]},
    {"name": "Kevin (landlord)", "members": [person("Kevin (landlord)", "+15550100111")], "messages": [
        {"from": "Kevin (landlord)", "text": "Plumber coming Tuesday between 9 and 12", "minutes_ago": 20000},
        {"from": me, "text": "sounds good thanks", "minutes_ago": 19990}]},
]

CAP = 15  # the first sync's chat cap (ShortcutBridge.firstChats)


def payload(messages, cap):
    """Newest first, members on the first message of each of the first `cap` chats."""
    out, seen = [], []
    for m in sorted(messages, key=lambda m: m["minutes_ago"]):
        key = m["chatName"]
        members = ""
        if key not in seen and len(seen) < cap:
            seen.append(key)
            members = m["_members"]
        out.append({k: v for k, v in m.items() if k != "_members"} | {"members": members})
    return out


def flat(chat_list):
    return [{"text": m["text"], "minutes_ago": m["minutes_ago"], "from": m["from"], "chatId": "",
             "chatName": c["name"], "_members": c["members"]}
            for c in chat_list for m in c["messages"]]


first = payload(flat(chats), CAP)
newest = sorted(first, key=lambda m: m["minutes_ago"])[:3]

# Later syncs run `at_minutes` after the first; minutes_ago counts back from then, so
# a message read again keeps its time (and its ID).
later = [
    {"label": "Mom texts twice, a new person texts, and the overlap re-reads three messages", "at_minutes": 5,
     "messages": payload([{**m, "minutes_ago": m["minutes_ago"] + 5, "_members": []} for m in newest] + flat([
         {"name": "Mom", "members": [person("Mom", "+15550100002")], "messages": [
             {"from": "Mom", "text": "are you coming sunday", "minutes_ago": 3},
             {"from": "Mom", "text": "dad is making ribs", "minutes_ago": 2}]},
         {"name": "Priya Shah", "members": [person("Priya Shah", "+15550100201")], "messages": [
             {"from": "Priya Shah", "text": "hey! got your number from dan, this is priya", "minutes_ago": 1}]},
     ]), 30)},
    {"label": "A contact is renamed in Contacts (Sam Lee to Samuel Lee): it shows up as a new chat", "at_minutes": 6,
     "messages": payload(flat([
         {"name": "Samuel Lee", "members": [person("Samuel Lee", "+15550100003")], "messages": [
             {"from": "Samuel Lee", "text": "still on for climbing?", "minutes_ago": 0.5}]}]), 30)},
]

# "10 people text you": new texts arriving one by one, `delay_s` seconds after the start,
# for the app's Mock messages screen. Chats are the ones above, plus someone new.
busy = [
    (0, "Mom", "Mom", "are you still coming sunday?"),
    (4, "Jordan Reyes", "Jordan Reyes", "yo you around? need a belay partner tmrw"),
    (8, "Work crew", "Dan Kim", "prod is down again 🙃"),
    (10, "Work crew", "Priya Shah", "on it, rolling back"),
    (14, "Dana Whitfield", "Dana Whitfield", "Hi Alex, could you send over your availability for a call next week?"),
    (18, "Sam Lee", "Sam Lee", "coffee still on for thursday?"),
    (21, "Sam Ortiz", "Sam Ortiz", "did you get my email about the lease"),
    (25, "Mom", "Mom", "dad is making ribs"),
    (28, "Brunch club", "Maya", "brunch sunday 11am at the usual?"),
    (31, "Brunch club", "Chris", "im in"),
    (35, "Grandpa Joe", "Grandpa Joe", "Call me when you get a chance. Love, Grandpa"),
    (39, "+1 (416) 555-0142", "+1 (416) 555-0142", "bouldering night still on thurs?"),
    (43, "José 🌮", "José 🌮", "salsa or guac? 🥑"),
    (47, "Leah Park", "Leah Park", "hey! it's leah from the conference, great meeting you"),
    (50, "Jordan Reyes", "Jordan Reyes", "lmk soon"),
    (54, "Work crew", "Dan Kim", "rollback worked, we're good"),
    (58, "Mom", "Mom", "call me back when you can"),
]
new_people = {"Leah Park": [person("Leah Park", "+15550100301")]}
seen_new = set()
scenario = []
for delay, chat, sender, text in busy:
    members = ""
    if chat in new_people and chat not in seen_new:
        seen_new.add(chat)
        members = new_people[chat]
    scenario.append({"delay_s": delay, "text": text, "from": sender, "chatId": "", "chatName": chat, "members": members})

out = {"note": __doc__.strip().splitlines()[0] + " Generated by make_mock_payloads.py; edit that, not this.",
       "owner": OWNER, "first_import": first, "later_syncs": later,
       "scenario": {"label": "10 people text you", "messages": scenario}}
path = os.path.join(HERE, "mock_payloads.json")
json.dump(out, open(path, "w"), ensure_ascii=False, indent=1)
print(f"{len(chats)} chats, {len(first)} messages in the first import -> {path}")
