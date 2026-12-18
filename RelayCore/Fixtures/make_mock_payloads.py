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
Here every chat has members (the lab texts them all); MockSyncTests rebuilds the cap.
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
        {"from": me, "text": "Thanks for reaching out . The role sounds interesting, would it be open to remote candidates in Canada ?", "minutes_ago": 2880},
        {"from": "+1 (416) 555-0142", "text": "Good question, let me check with the client and get back to you.", "minutes_ago": 2870},
        {"from": me, "text": "Just following up in regards to the role . Any updates ?", "minutes_ago": 200},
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
    # A manager who texts casually: your texts to her are your work voice: capitalized, full
    # words, no shorthand. Two asks wait: look at the deck, and is 2 still on.
    {"name": "Rachel Torres", "members": [person("Rachel Torres", "+15550100141")], "messages": [
        {"from": "Rachel Torres", "text": "hey can you take a look at the deck before tomorrow's client call", "minutes_ago": 1500},
        {"from": me, "text": "For sure , I'll go through it tonight and send notes", "minutes_ago": 1490},
        {"from": "Rachel Torres", "text": "amazing thank you 🙏", "minutes_ago": 1480},
        {"from": me, "text": "No problem , I'll have them to you by 9", "minutes_ago": 1475},
        {"from": "Rachel Torres", "text": "sent over the updated deck, let me know what you think", "minutes_ago": 60},
        {"from": "Rachel Torres", "text": "also are we still on for 2?", "minutes_ago": 55}]},
    # A client with history, waiting on you: "tell him no I'm busy, maybe tomorrow" should
    # come out polite.
    {"name": "Daniel Price", "members": [person("Daniel Price", "+15550100151")], "messages": [
        {"from": "Daniel Price", "text": "Hi Alex, thanks for the proposal. The team is reviewing it this week.", "minutes_ago": 2600},
        {"from": me, "text": "Thanks , let me know if you have any questions", "minutes_ago": 2590},
        {"from": "Daniel Price", "text": "Will do. Could you send the updated timeline by Friday?", "minutes_ago": 2000},
        {"from": me, "text": "For sure , I'll have it to you by Friday", "minutes_ago": 1995},
        {"from": "Daniel Price", "text": "Can you hop on a quick call right now? Have a question about the timeline.", "minutes_ago": 45}]},
    # A property manager's first text, none of yours.
    {"name": "Grace Lin", "members": [person("Grace Lin", "+15550100161")], "messages": [
        {"from": "Grace Lin", "text": "Hi Alex, this is Grace from Parkview Property Management. We need to schedule your unit's annual inspection. Would Tuesday between 10 AM and 12 PM work?", "minutes_ago": 150}]},
    # A contractor from a number not in Contacts, none of yours.
    {"name": "+1 (905) 555-0163", "members": [person("No Name", "+19055550163")], "messages": [
        {"from": "+1 (905) 555-0163", "text": "Hi, this is Dave from Brightline Plumbing confirming your appointment tomorrow at 9 AM. Please reply to confirm.", "minutes_ago": 130}]},
    # A friend on a new number, not saved yet, texting about stocks.
    {"name": "+1 (613) 555-0118", "members": [person("No Name", "+16135550118")], "messages": [
        {"from": "+1 (613) 555-0118", "text": "yo its mike, new number", "minutes_ago": 2000},
        {"from": me, "text": "ayy saved", "minutes_ago": 1995},
        {"from": "+1 (613) 555-0118", "text": "u still holding nvda", "minutes_ago": 300},
        {"from": me, "text": "ya barely lol", "minutes_ago": 295},
        {"from": "+1 (613) 555-0118", "text": "sold everything, all in on VOO now 😤", "minutes_ago": 65}]},
    # A friend saved with a handle-style name, sharing a last name with tom Chen: "text
    # chen" could be either.
    {"name": "j.chen", "members": [person("j.chen", "+15550100171")], "messages": [
        {"from": "j.chen", "text": "saw ur post, demos like that are blowing up on X rn", "minutes_ago": 500},
        {"from": me, "text": "lol its just a side project", "minutes_ago": 490},
        {"from": "j.chen", "text": "fr u should post more of it", "minutes_ago": 420}]},
    # Family saved with a lowercase first name; his reply has a stray backslash.
    {"name": "tom Chen", "members": [person("tom Chen", "+15550100181")], "messages": [
        {"from": me, "text": "u want anything from costco?", "minutes_ago": 1510},
        {"from": "tom Chen", "text": "no\\", "minutes_ago": 1500}]},
    # Someone not in Contacts, in the middle of a thread.
    {"name": "+1 (647) 555-0193", "members": [person("No Name", "+16475550193")], "messages": [
        {"from": me, "text": "did they say if the move is this weekend?", "minutes_ago": 700},
        {"from": "+1 (647) 555-0193", "text": "idk if they ask me", "minutes_ago": 600}]},
    # A dental office's reminder, none of your texts.
    {"name": "Lakeshore Dental", "members": [person("Lakeshore Dental", "+15550100191")], "messages": [
        {"from": "Lakeshore Dental", "text": "Hi Alex, this is a reminder of your cleaning on Thursday at 11 AM. Please reply if you need to reschedule.", "minutes_ago": 900}]},
    # A hiring manager after the recruiter's intro.
    {"name": "Sophia Martin", "members": [person("Sophia Martin", "+15550100201")], "messages": [
        {"from": "Sophia Martin", "text": "Hi Alex, Sophia here, I'm the hiring manager for the platform role. Great to e-meet you!", "minutes_ago": 2900},
        {"from": me, "text": "Great to meet you too , looking forward to chatting", "minutes_ago": 2880},
        {"from": "Sophia Martin", "text": "Looking forward to Thursday. Is there anything you'd like me to send ahead of time?", "minutes_ago": 240}]},
    # A coworker one on one, also in Work crew: "tell dan…" could be either. Somewhere
    # between casual and formal.
    {"name": "Dan Kim", "members": [person("Dan Kim", "+15550190021")], "messages": [
        {"from": "Dan Kim", "text": "hey can you review my PR before standup", "minutes_ago": 1000},
        {"from": me, "text": "yep , will take a look in a bit", "minutes_ago": 995},
        {"from": "Dan Kim", "text": "standup at 10 or 10:30 tmrw?", "minutes_ago": 150}]},
    # A family group, with Mom in it: "tell mom…" has her own chat too.
    {"name": "Fam 🥟", "members": [person("Mom", "+15550100002"), person("Dad", "+15550100061"), person("Lily", "+15550100062")],
     "messages": [
        {"from": "Dad", "text": "anyone home tonight? mom isnt feeling great", "minutes_ago": 340},
        {"from": me, "text": "ill be back around 8", "minutes_ago": 335},
        {"from": "Lily", "text": "should i bring soup", "minutes_ago": 320},
        {"from": "Lily", "text": "nvm mom says she's fine now", "minutes_ago": 305}]},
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


# Every mock chat gets its members, so the lab can text all of them; MockSyncTests builds
# the real cap from these (15 with members, older ones without).
first = payload(flat(chats), len(chats))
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

out = {"note": __doc__.strip().splitlines()[0] + " Generated by make_mock_payloads.py; edit that, not this.",
       "owner": OWNER, "first_import": first, "later_syncs": later}
path = os.path.join(HERE, "mock_payloads.json")
json.dump(out, open(path, "w"), ensure_ascii=False, indent=1)
print(f"{len(chats)} chats, {len(first)} messages in the first import -> {path}")
