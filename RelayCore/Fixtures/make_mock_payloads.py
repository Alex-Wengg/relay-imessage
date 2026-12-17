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

out = {"note": __doc__.strip().splitlines()[0] + " Generated by make_mock_payloads.py; edit that, not this.",
       "owner": OWNER, "first_import": first, "later_syncs": later}
path = os.path.join(HERE, "mock_payloads.json")
json.dump(out, open(path, "w"), ensure_ascii=False, indent=1)
print(f"{len(chats)} chats, {len(first)} messages in the first import -> {path}")
