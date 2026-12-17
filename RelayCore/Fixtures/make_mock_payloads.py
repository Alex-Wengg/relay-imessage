#!/usr/bin/env python3
"""Builds mock_payloads.json: made-up iMessage syncs in the exact shape the Relay
Messages Shortcut sends on iOS 27.3, so tests and the evals' mock chats go through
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


# The eval's chats, with the people's numbers, plus the ones the reference evals need.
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
# The eval's chats end with your text (the hide-one-reply eval hides it). Here most chats
# end the way a phone's do when Relay is needed: someone texted you and is waiting.
waiting = {
    "Jordan Reyes": ("Jordan Reyes", "sick. meet at the gym at 11?", 20),
    "Sam Lee": ("Sam Lee", "perfect, want me to grab ur usual?", 30),
    "Mom": ("Mom", "She'll be so happy. Don't forget!", 40),
    "Work crew": ("Priya Shah", "ok moved it. can someone take notes tmrw?", 50),
    "Dana Whitfield": ("Dana Whitfield", "Hi Alex, quick heads up, the hiring manager would like to join. Could we push it to 3 PM ET?", 100),
    "Brunch club": ("Maya", "fine 12 it is. who's booking?", 190),
    "Sam Ortiz": ("Sam Ortiz", "bet. bring ur shoes this time", 285),
}
for c in chats:
    if c["name"] in waiting:
        sender, text, minutes = waiting[c["name"]]
        c["messages"].append({"from": sender, "text": text, "minutes_ago": minutes})

chats += [
    # A recruiter texting from a number not saved in Contacts: Shortcuts calls the person
    # "No Name"; "tell chris…" should find him. Formal: you asked, followed up, and he's waiting.
    {"name": "+1 (416) 555-0142", "members": [person("No Name", "+14165550142")], "messages": [
        {"from": "+1 (416) 555-0142", "text": "Hi Alex, this is Chris Ward from Harbor Search. I'm hiring an ML Infrastructure Engineer for a client in New York and your background stood out. Interested in hearing more?", "minutes_ago": 2900},
        {"from": me, "text": "hi Chris, thanks for reaching out . the role sounds interesting, would it be open to remote candidates in Canada ?", "minutes_ago": 2880},
        {"from": "+1 (416) 555-0142", "text": "Good question, let me check with the client and get back to you.", "minutes_ago": 2870},
        {"from": me, "text": "hi Chris , just following up in regards to the role . any updates ?\n\nbest,\nAlex", "minutes_ago": 200},
        {"from": "+1 (416) 555-0142", "text": "Thanks for following up, Alex. Good news, the client is open to remote in Canada. Are you free for a call tomorrow at 11 AM ET?", "minutes_ago": 180}]},
    # Emoji in the name, quotes, new lines and a backslash in the text.
    {"name": "José 🌮", "members": [person("José 🌮", "+15550100031")], "messages": [
        {"from": "José 🌮", "text": "tacos tonight?? 🌮🌮", "minutes_ago": 300},
        {"from": me, "text": "yea down", "minutes_ago": 295},
        {"from": "José 🌮", "text": "he said \"bring salsa\"\nand chips \\ whatever", "minutes_ago": 290}]},
    # One person with two numbers: Relay sends to the first.
    {"name": "Grandpa Joe", "members": [person("Grandpa Joe", "+15550100051", "+15550100052")], "messages": [
        {"from": "Grandpa Joe", "text": "Did you get the birthday card I mailed?", "minutes_ago": 2000},
        {"from": me, "text": "yea got it thank you!! love you", "minutes_ago": 1990},
        {"from": "Grandpa Joe", "text": "Good. Call me this weekend, I want to hear about the new job.", "minutes_ago": 1980}]},
    # A recruiter's first text, none of yours: the voice comes from step 4's pick, and
    # it should be the professional one.
    {"name": "Morgan Ellis", "members": [person("Morgan Ellis", "+15550100101")], "messages": [
        {"from": "Morgan Ellis", "text": "Hi Alex, I'm Morgan with Northline Talent. I'm hiring a Senior Platform Engineer for a Series B fintech, remote across Canada, $170-210K CAD + equity. Would you be open to a quick call this week?", "minutes_ago": 75}]},
    # A family group named in Chinese, with Mom in it: "tell mom…" has her own chat too.
    {"name": "饺子🥟", "members": [person("Mom", "+15550100002"), person("Dad", "+15550100061"), person("Lily", "+15550100062")],
     "messages": [
        {"from": "Dad", "text": "anyone home tonight? mom isnt feeling great", "minutes_ago": 340},
        {"from": me, "text": "ill be back around 8", "minutes_ago": 335},
        {"from": "Lily", "text": "should i bring soup", "minutes_ago": 320},
        {"from": "Lily", "text": "nvm mom says she's fine now", "minutes_ago": 305}]},
    # A verification code from a short code: nobody to reply to.
    {"name": "48213", "members": [person("No Name", "48213")], "messages": [
        {"from": "48213", "text": "Your verification code is 604117. It expires in 15 minutes. Don't share this code with anyone.",
         "minutes_ago": 395}]},
    # A nickname with nothing saved: "tell johnny…" should find him. Two of your texts, so
    # step 4's voice picks pass him by.
    {"name": "Jonathan Smith", "members": [person("Jonathan Smith", "+15550100121")], "messages": [
        {"from": "Jonathan Smith", "text": "you around this weekend?", "minutes_ago": 25000},
        {"from": me, "text": "yea prob", "minutes_ago": 24990},
        {"from": "Jonathan Smith", "text": "bbq at mine saturday if ur free", "minutes_ago": 24980},
        {"from": me, "text": "will do", "minutes_ago": 24970},
        {"from": "Jonathan Smith", "text": "cool lmk if ur bringing anyone", "minutes_ago": 24960}]},
    # A friend you text in emoji runs. Spelled right, so she isn't step 4's casual pick.
    {"name": "Tia Brooks", "members": [person("Tia Brooks", "+15550100131")], "messages": [
        {"from": "Tia Brooks", "text": "did you see the video", "minutes_ago": 30000},
        {"from": me, "text": "yes 😂😂😂", "minutes_ago": 29990},
        {"from": "Tia Brooks", "text": "im crying", "minutes_ago": 29980},
        {"from": me, "text": "no way 💀💀💀", "minutes_ago": 29970},
        {"from": "Tia Brooks", "text": "love you", "minutes_ago": 29960},
        {"from": me, "text": "love you more 🥹❤️✨", "minutes_ago": 29950},
        {"from": "Tia Brooks", "text": "are we still on for brunch?", "minutes_ago": 29940}]},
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
         {"name": "Nora Kim", "members": [person("Nora Kim", "+15550100201")], "messages": [
             {"from": "Nora Kim", "text": "hey! got your number from dan, this is nora", "minutes_ago": 1}]},
     ]), 30)},
    {"label": "A contact is renamed in Contacts (Sam Lee to Samuel Lee): it shows up as a new chat", "at_minutes": 6,
     "messages": payload(flat([
         {"name": "Samuel Lee", "members": [person("Samuel Lee", "+15550100003")], "messages": [
             {"from": "Samuel Lee", "text": "still on for coffee thursday?", "minutes_ago": 0.5}]}]), 30)},
]

# "10 people text you": new texts arriving one by one, `delay_s` seconds after the start,
# for the whole-phone eval. Chats are the ones above, plus someone new.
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
    (39, "+1 (416) 555-0142", "+1 (416) 555-0142", "Hi Alex, just checking that tomorrow at 11 AM ET still works for our call?"),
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
