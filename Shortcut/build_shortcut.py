#!/usr/bin/env python3
"""Builds "Relay Messages.shortcut": the one Shortcut Relay needs.

    python3 Shortcut/build_shortcut.py      # writes and signs Shortcut/Relay Messages.shortcut

What the Shortcut does, top to bottom:
  1. Send: asks Relay for a text waiting to be sent. If there is one, sends it with
     Messages' Send Message action, then tells Relay it was sent.
  2. Sync: asks Relay which dates to fetch, runs Find Messages for that range (at setup,
     once per chat: Find Conversation lists the chats, see ShortcutBridge.Window.byChat), turns each
     message into a dictionary of plain fields (members only the first time a chat comes
     up, and only for the N most recent chats Relay asks for) and saves them all to Relay
     as one text.
  3. Before the sync, it counts your shortcuts named Relay Messages (numbered copies too)
     and hands Relay one word, "ok", "many" or "renamed", so Relay can warn about
     duplicates. No shortcut names leave the shortcut, so Shortcuts asks nothing.
It carries two automations: "a notification from Messages or Relay arrives" (a new text,
or Relay asking to send) and "Relay or Messages is opened" (catches texts you typed).
Nothing in it talks to the network.
"""
import os, plistlib, subprocess, sys, uuid

APP = {"BundleIdentifier": "dev.alexwengg.relay", "Name": "Relay", "TeamIdentifier": "LQASNXF5ZN"}
MESSAGES = {"BundleIdentifier": "com.apple.MobileSMS", "Name": "Messages", "TeamIdentifier": "0000000000"}
NAME = "Relay Messages"


def uid():
    return str(uuid.uuid4()).upper()


# MARK: Variable references

def out(action_uuid, name, *aggs):
    ref = {"Type": "ActionOutput", "OutputUUID": action_uuid, "OutputName": name}
    if aggs:
        ref["Aggrandizements"] = list(aggs)
    return ref


def prop(name):
    """A property of an app entity (a message, a conversation, a person)."""
    return {"Type": "WFPropertyVariableAggrandizement", "PropertyName": name,
            "PropertyUserInfo": {"WFLinkEntityContentPropertyUserInfoPropertyIdentifier": name}}


def field(name):
    """A property of a built-in content type, e.g. a contact's Phone Numbers."""
    return {"Type": "WFPropertyVariableAggrandizement", "PropertyName": name}


def as_(cls):
    return {"Type": "WFCoercionVariableAggrandizement", "CoercionItemClass": cls}


def key(k):
    return {"Type": "WFDictionaryValueVariableAggrandizement", "DictionaryKey": k}


TEXT, NUMBER, CONTACT = "WFStringContentItem", "WFNumberContentItem", "WFContactContentItem"


def attachment(ref):
    return {"Value": ref, "WFSerializationType": "WFTextTokenAttachment"}


def text(*parts):
    """A text field mixing literal strings and variables."""
    s, att = "", {}
    for p in parts:
        if isinstance(p, str):
            s += p
        else:
            att["{%d, 1}" % (len(s.encode("utf-16-le")) // 2)] = p  # NSRange, in UTF-16 units
            s += "￼"
    value = {"string": s}
    if att:
        value["attachmentsByRange"] = att
    return {"Value": value, "WFSerializationType": "WFTextTokenString"}


# MARK: Actions

actions = []


def add(identifier, **params):
    actions.append({"WFWorkflowActionIdentifier": identifier, "WFWorkflowActionParameters": params})
    return params.get("UUID")


def relay(intent, **params):
    u = uid()
    add(f"dev.alexwengg.relay.{intent}", UUID=u, AppIntentDescriptor={
        **APP, "AppIntentIdentifier": intent, "ActionRequiresAppInstallation": True}, **params)
    return u


def comment(s):
    add("is.workflow.actions.comment", WFCommentActionText=s)


def get_dictionary(ref):
    u = uid()
    add("is.workflow.actions.detect.dictionary", UUID=u, WFInput=attachment(ref))
    return u


comment("Relay uses this shortcut to copy your messages into Relay's database on this iPhone, "
        "and to send texts you asked Relay's assistant to send. It runs entirely on your iPhone. "
        "Please don't edit it.")

# What to do after the send: "sync" unless this is the run Relay started to send while
# it's on screen, which ConfirmSent answers "done". That run skips the sync, so Shortcuts
# is on screen for a moment, not seconds; coming back to Relay runs the "opened" automation.
AFTER = {"Type": "Variable", "VariableName": "RelayAfterSend"}
after_start = uid()
add("is.workflow.actions.gettext", UUID=after_start, WFTextActionText=text("sync"))
add("is.workflow.actions.setvariable", UUID=uid(), WFVariableName="RelayAfterSend", WFInput=attachment(out(after_start, "Text")))

# 1. Send a waiting text, if any.
comment("Send: Relay hands over at most one text you approved. If there is none, this step does nothing.")
pending = relay("GetPendingTextIntent")
group = uid()
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=group, WFControlFlowMode=0,
    WFCondition=5, WFConditionalActionString="none",
    WFInput={"Type": "Variable", "Variable": attachment(out(pending, "Text to Send", as_(TEXT)))})
send = get_dictionary(out(pending, "Text to Send", as_(TEXT)))
# The text and the recipients each come from their own action, so Shortcuts' "send a text"
# prompt shows just the address and the text, not Relay's handoff (id, JSON).
body = relay("GetMessageTextIntent", requestID=text(out(send, "Dictionary", key("id"))))
to = relay("GetMessageRecipientsIntent", requestID=text(out(send, "Dictionary", key("id"))))
add("is.workflow.actions.sendmessage", UUID=uid(), ShowWhenRun=False,
    WFSendMessageActionRecipients=attachment(out(to, "Recipients")),
    WFSendMessageContent=text(out(body, "Text", as_(TEXT))))
confirmed = relay("ConfirmSentIntent", requestID=text(out(send, "Dictionary", key("id"))))
add("is.workflow.actions.setvariable", UUID=uid(), WFVariableName="RelayAfterSend", WFInput=attachment(out(confirmed, "Result")))
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=group, WFControlFlowMode=2)

# 2. Sync: fetch the date range Relay asks for and save it.
comment("When Relay runs this only to send while it's open, stop here: it syncs when you're back in Relay.")
sync_block = uid()
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=sync_block, WFControlFlowMode=0,
    WFCondition=5, WFConditionalActionString="done",
    WFInput={"Type": "Variable", "Variable": attachment(AFTER)})
comment("Sync: Relay says which dates to read. The first time, your chats from the last 30 days, a few texts "
        "from each, of which Relay keeps 10 per chat; after that, only what's new. Each message becomes a few plain "
        "fields, saved on this iPhone.")
VERSION = "12"  # ShortcutBridge.shortcutVersion: bump both when the Shortcut changes
# Copies of this shortcut: adding it twice keeps both ("Relay Messages", or "Relay Messages 1"),
# each with its own automations. The count stays in here: Relay gets one fixed word, so
# Shortcuts doesn't ask to share the user's list of shortcuts with Relay.
comment("Checks for copies of this shortcut. Relay is told only ok, many or renamed: no shortcut names leave here.")
mine, names, every, exact, n_every, n_exact = uid(), uid(), uid(), uid(), uid(), uid()
add("is.workflow.actions.getmyworkflows", UUID=mine)
add("is.workflow.actions.text.combine", UUID=names, text=attachment(out(mine, "My Shortcuts")), WFTextSeparator="New Lines")
add("is.workflow.actions.text.match", UUID=every, text=text(out(names, "Combined Text")),
    WFMatchTextPattern=r"(?m)^Relay Messages( \d+)?$", WFMatchTextCaseSensitive=True)
add("is.workflow.actions.count", UUID=n_every, Input=attachment(out(every, "Matches")), WFCountType="Items")
add("is.workflow.actions.text.match", UUID=exact, text=text(out(names, "Combined Text")),
    WFMatchTextPattern=r"(?m)^Relay Messages$", WFMatchTextCaseSensitive=True)
add("is.workflow.actions.count", UUID=n_exact, Input=attachment(out(exact, "Matches")), WFCountType="Items")
# Compare against Number actions, not typed-in numbers: a literal "2" in an If read as
# nothing on iOS 27.3, so one copy came out as "many". The chats cap above compares
# against a variable the same way, and works.
few, named, few_end, named_end, two, one = uid(), uid(), uid(), uid(), uid(), uid()
add("is.workflow.actions.number", UUID=two, WFNumberActionNumber=2)
add("is.workflow.actions.number", UUID=one, WFNumberActionNumber=1)
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=few, WFControlFlowMode=0,
    WFInput={"Type": "Variable", "Variable": attachment(out(n_every, "Count"))}, WFCondition=0, WFNumberValue=text(out(two, "Number")))
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=named, WFControlFlowMode=0,
    WFInput={"Type": "Variable", "Variable": attachment(out(n_exact, "Count"))}, WFCondition=0, WFNumberValue=text(out(one, "Number")))
add("is.workflow.actions.gettext", UUID=uid(), WFTextActionText=text("renamed"))
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=named, WFControlFlowMode=1)
add("is.workflow.actions.gettext", UUID=uid(), WFTextActionText=text("ok"))
add("is.workflow.actions.conditional", UUID=named_end, GroupingIdentifier=named, WFControlFlowMode=2)
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=few, WFControlFlowMode=1)
add("is.workflow.actions.gettext", UUID=uid(), WFTextActionText=text("many"))
add("is.workflow.actions.conditional", UUID=few_end, GroupingIdentifier=few, WFControlFlowMode=2)
window = relay("GetSyncWindowIntent", version=text(VERSION), copies=text(out(few_end, "If Result", as_(TEXT))))
wdict = get_dictionary(out(window, "Sync Window", as_(TEXT)))
start, end = uid(), uid()
add("is.workflow.actions.date", UUID=start, WFDateActionMode="Specified Date",
    WFDateActionDate=text(out(wdict, "Dictionary", key("start"))))
add("is.workflow.actions.date", UUID=end, WFDateActionMode="Specified Date",
    WFDateActionDate=text(out(wdict, "Dictionary", key("end"))))


def find_messages(uuid, *ranges, limit):
    """Find Messages: the newest `limit` texts dated inside every one of `ranges` (start, end)."""
    add("com.apple.MobileSMS.MessageEntity", UUID=uuid,
        AppIntentDescriptor={**MESSAGES, "AppIntentIdentifier": "MessageEntity", "ActionRequiresAppInstallation": True},
        WFContentItemFilter={"WFSerializationType": "WFContentPredicateTableTemplate", "Value": {
            "WFActionParameterFilterPrefix": 1, "WFContentPredicateBoundedDate": False,
            "WFActionParameterFilterTemplates": [{
                "Property": "date", "Operator": 1003, "Removable": True,
                "Values": {"Date": attachment(a), "AnotherDate": attachment(b)}} for a, b in ranges]}},
        WFContentItemSortProperty="date", WFContentItemSortOrder="Latest First",
        WFContentItemLimitEnabled=True, WFContentItemLimitNumber=limit)


# Everything read this run, as one list of messages.
READ = {"Type": "Variable", "VariableName": "RelayRead"}
CURSOR = {"Type": "Variable", "VariableName": "RelayCursor"}
limit = text(out(wdict, "Dictionary", key("limit")))
by_chat = uid()
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=by_chat, WFControlFlowMode=0,
    WFCondition=4, WFConditionalActionString="1",
    WFInput={"Type": "Variable", "Variable": attachment(out(wdict, "Dictionary", key("byChat"), as_(TEXT)))})  # as text, or the value is dropped
# Setup: chat by chat. Find Messages can't ask for one chat's texts, so for each chat
# active in the window (newest first) it reads a few texts ending at that chat's last one:
# texts come in bursts, so those are mostly the chat's own. Each read also stops where the
# one before it ended (RelayCursor), so no text is read twice.
comment("Setup only: lists your chats from the window, then reads a few texts ending at each chat's last one.")
add("is.workflow.actions.setvariable", UUID=uid(), WFVariableName="RelayCursor", WFInput=attachment(out(end, "Date")))
zero, chats = uid(), uid()
add("is.workflow.actions.number", UUID=zero, WFNumberActionNumber=0)
add("com.apple.MobileSMS.ConversationEntity", UUID=chats,
    AppIntentDescriptor={**MESSAGES, "AppIntentIdentifier": "ConversationEntity", "ActionRequiresAppInstallation": True},
    WFContentItemFilter={"WFSerializationType": "WFContentPredicateTableTemplate", "Value": {
        "WFActionParameterFilterPrefix": 1, "WFContentPredicateBoundedDate": False,
        "WFActionParameterFilterTemplates": [{
            "Property": "dateLastActive", "Operator": 1003, "Removable": True,
            "Values": {"Date": attachment(out(start, "Date")), "AnotherDate": attachment(out(end, "Date"))}}]}},
    WFContentItemSortProperty="dateLastActive", WFContentItemSortOrder="Latest First",
    WFContentItemLimitEnabled=True, WFContentItemLimitNumber=text(out(wdict, "Dictionary", key("chats"))))
each_chat, last_active, chat_read, n_read, some, oldest = uid(), uid(), uid(), uid(), uid(), uid()
add("is.workflow.actions.repeat.each", UUID=each_chat, GroupingIdentifier=each_chat, WFControlFlowMode=0,
    WFInput=attachment(out(chats, "Conversations")))
# A minute past the chat's last text, in case its date and the chat's differ slightly.
add("is.workflow.actions.adjustdate", UUID=last_active, WFAdjustOperation="Add",
    WFDate=text(out(each_chat, "Repeat Item", prop("dateLastActive"))),
    WFDuration={"Value": {"Magnitude": "1", "Unit": "min"}, "WFSerializationType": "WFQuantityFieldValue"})
find_messages(chat_read, (out(start, "Date"), out(last_active, "Adjusted Date")), (out(start, "Date"), CURSOR), limit=limit)
add("is.workflow.actions.appendvariable", UUID=uid(), WFVariableName="RelayRead", WFInput=attachment(out(chat_read, "Messages")))
add("is.workflow.actions.count", UUID=n_read, Input=attachment(out(chat_read, "Messages")), WFCountType="Items")
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=some, WFControlFlowMode=0,
    WFInput={"Type": "Variable", "Variable": attachment(out(zero, "Number"))}, WFCondition=0, WFNumberValue=text(out(n_read, "Count")))
add("is.workflow.actions.getitemfromlist", UUID=oldest, WFInput=attachment(out(chat_read, "Messages")), WFItemSpecifier="Last Item")
add("is.workflow.actions.setvariable", UUID=uid(), WFVariableName="RelayCursor",
    WFInput=attachment(out(oldest, "Item from List", prop("date"))))
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=some, WFControlFlowMode=2)
add("is.workflow.actions.repeat.each", UUID=uid(), GroupingIdentifier=each_chat, WFControlFlowMode=2)
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=by_chat, WFControlFlowMode=1)
# Later syncs: one read of everything new.
found = uid()
find_messages(found, (out(start, "Date"), out(end, "Date")), limit=limit)
add("is.workflow.actions.appendvariable", UUID=uid(), WFVariableName="RelayRead", WFInput=attachment(out(found, "Messages")))
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=by_chat, WFControlFlowMode=2)

# Chats whose members were already looked up this run, as "|id|id|", and how many.
SEEN = {"Type": "Variable", "VariableName": "RelaySeenChats"}
COUNT = {"Type": "Variable", "VariableName": "RelayChatCount"}
seen_start, count_start = uid(), uid()
add("is.workflow.actions.gettext", UUID=seen_start, WFTextActionText=text("|"))
add("is.workflow.actions.setvariable", UUID=uid(), WFVariableName="RelaySeenChats", WFInput=attachment(out(seen_start, "Text")))
add("is.workflow.actions.number", UUID=count_start, WFNumberActionNumber=0)
add("is.workflow.actions.setvariable", UUID=uid(), WFVariableName="RelayChatCount", WFInput=attachment(out(count_start, "Number")))
loop, results = uid(), uid()
add("is.workflow.actions.repeat.each", UUID=loop, GroupingIdentifier=loop, WFControlFlowMode=0,
    WFInput=attachment(READ))


def message(*aggs):
    return out(loop, "Repeat Item", *aggs)


# The chat's members, one dictionary per person, so a name stays next to its numbers.
# Relay sends to these numbers, which is why each person's are kept together.
# Looked up once per chat, not per message, and for the window's "chats" most recent chats
# only (messages come newest first): each member is a Contacts item, and Shortcuts refuses
# to hand an app hundreds of them ("trying to share 771 Contacts items").
# Chats are told apart by display name, as Misento does: conversationGUID comes back
# empty from Find Messages on iOS 27.3.
chat_id = message(prop("conversation"), prop("displayName"), as_(TEXT))
check, check_end, room, room_end = uid(), uid(), uid(), uid()
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=check, WFControlFlowMode=0,
    WFInput={"Type": "Variable", "Variable": attachment(SEEN)},
    WFCondition=99, WFConditionalActionString=text("|", chat_id, "|"))
add("is.workflow.actions.nothing", UUID=uid())
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=check, WFControlFlowMode=1)
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=room, WFControlFlowMode=0,
    WFInput={"Type": "Variable", "Variable": attachment(COUNT)},
    WFCondition=0, WFNumberValue=text(out(wdict, "Dictionary", key("chats"))))  # is less than
seen_more, count_more = uid(), uid()
add("is.workflow.actions.gettext", UUID=seen_more, WFTextActionText=text(SEEN, chat_id, "|"))
add("is.workflow.actions.setvariable", UUID=uid(), WFVariableName="RelaySeenChats", WFInput=attachment(out(seen_more, "Text")))
add("is.workflow.actions.math", UUID=count_more, WFInput=attachment(COUNT), WFMathOperation="+", WFMathOperand=1)
add("is.workflow.actions.setvariable", UUID=uid(), WFVariableName="RelayChatCount", WFInput=attachment(out(count_more, "Calculation Result")))
members, member_results = uid(), uid()
add("is.workflow.actions.repeat.each", UUID=members, GroupingIdentifier=members, WFControlFlowMode=0,
    WFInput=attachment(message(prop("conversation"), prop("recipients"))))


def member(*aggs):
    return out(members, "Repeat Item 2", prop("person"), *aggs)


def dictionary(pairs):
    add("is.workflow.actions.dictionary", UUID=uid(), WFItems={"WFSerializationType": "WFDictionaryFieldValue", "Value": {
        "WFDictionaryFieldValueItems": [{"WFItemType": 0, "WFKey": text(k), "WFValue": text(*v)} for k, v in pairs]}})


dictionary([
    ("name", [member(as_(TEXT))]),
    ("phones", [member(as_(CONTACT), field("Phone Numbers"), as_(TEXT))]),
    ("emails", [member(as_(CONTACT), field("Email Addresses"), as_(TEXT))]),
])
add("is.workflow.actions.repeat.each", UUID=member_results, GroupingIdentifier=members, WFControlFlowMode=2)
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=room, WFControlFlowMode=1)
add("is.workflow.actions.nothing", UUID=uid())
add("is.workflow.actions.conditional", UUID=room_end, GroupingIdentifier=room, WFControlFlowMode=2)
add("is.workflow.actions.conditional", UUID=check_end, GroupingIdentifier=check, WFControlFlowMode=2)

dictionary([
    ("text", [message(prop("body"), as_(TEXT))]),
    ("date", [message(prop("date"), as_(NUMBER))]),
    ("from", [message(prop("author"), as_(TEXT))]),
    ("chatId", [message(prop("conversation"), prop("conversationGUID"), as_(TEXT))]),
    ("chatName", [message(prop("conversation"), prop("displayName"), as_(TEXT))]),
    ("members", [out(check_end, "If Result", as_(TEXT))]),
])
add("is.workflow.actions.repeat.each", UUID=results, GroupingIdentifier=loop, WFControlFlowMode=2)
# One block of text, not 150 items: Shortcuts refuses to hand a long list to an app
# ("You can allow this in Settings") unless Allow Sharing Large Amounts of Data is on.
combined = uid()
add("is.workflow.actions.text.combine", UUID=combined, text=attachment(out(results, "Repeat Results")),
    WFTextSeparator="New Lines")
relay("ImportMessagesIntent", messages=attachment(out(combined, "Combined Text")), source=text("shortcut"))
add("is.workflow.actions.conditional", UUID=uid(), GroupingIdentifier=sync_block, WFControlFlowMode=2)
# End on nothing. When Relay runs this shortcut (a send while Relay is on screen, or
# Setup), Shortcuts hands the last action's result back to Relay through x-success, and
# asks first: that result is built from messages and contacts, so the prompt read "share
# 176 messages and 8 people with Relay" on a later run. Relay never reads it.
comment("Done. This shortcut returns nothing, so nothing goes back to Relay when it finishes.")
add("is.workflow.actions.nothing", UUID=uid())

shortcut = {
    "WFWorkflowActions": actions,
    "WFWorkflowClientVersion": "5206.0.6.502",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowIcon": {"WFWorkflowIconStartColor": 463140863, "WFWorkflowIconGlyphNumber": 59414},
    "WFWorkflowImportQuestions": [],
    "WFWorkflowTypes": [],
    "WFQuickActionSurfaces": [],
    "WFWorkflowInputContentItemClasses": ["WFStringContentItem"],
    "WFWorkflowOutputContentItemClasses": [],
    "WFWorkflowHasOutputFallback": False,
    "WFWorkflowHasShortcutInputVariables": False,
    "WFWorkflowTriggers": [
        {"WFTriggerIdentifier": "WFNotificationTrigger", "WFTriggerUUID": uid(),
         "WFTriggerSerializedParameters": {"SelectedApps": [MESSAGES, APP],
                                           "selectedBundleIdentifiers": [MESSAGES["BundleIdentifier"], APP["BundleIdentifier"]]}},
        {"WFTriggerIdentifier": "WFAppInFocusTrigger", "WFTriggerUUID": uid(),
         "WFTriggerSerializedParameters": {"WFSelectedApps": [APP, MESSAGES]}},
    ],
}

here = os.path.dirname(os.path.abspath(__file__))
build = os.path.normpath(os.path.join(here, "..", "build"))
os.makedirs(build, exist_ok=True)
unsigned = os.path.join(build, f"{NAME} (unsigned).shortcut")
signed = os.path.join(here, f"{NAME}.shortcut")
with open(unsigned, "wb") as f:
    plistlib.dump(shortcut, f, fmt=plistlib.FMT_BINARY)
print(f"{len(actions)} actions -> {unsigned}")
if "--no-sign" not in sys.argv:
    # Sign to a new file and move it into place: `shortcuts sign` won't overwrite, and it
    # fails now and then, which must not leave the app without its shortcut. One retry.
    fresh = os.path.join(build, f"{NAME} (signed).shortcut")
    for attempt in range(2):
        if os.path.exists(fresh):
            os.remove(fresh)
        if subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", unsigned, "--output", fresh]).returncode == 0:
            break
    else:
        sys.exit("signing failed twice; the old signed shortcut is untouched")
    os.replace(fresh, signed)
    print(f"signed -> {signed}")
