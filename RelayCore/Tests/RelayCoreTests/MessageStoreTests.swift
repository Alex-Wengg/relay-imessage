import XCTest
@testable import RelayCore

final class MessageStoreTests: XCTestCase {
    func msg(_ guid: String, _ text: String, fromMe: Bool = false, at t: TimeInterval, chat: String = "chat-1") -> IncomingMessage {
        IncomingMessage(guid: guid, conversationID: chat, conversationName: "Sam", senderName: fromMe ? nil : "Sam",
                        senderHandle: fromMe ? nil : "+1555000111\(chat.last!)", isFromMe: fromMe, text: text,
                        date: Date(timeIntervalSince1970: t))
    }

    func testImportTwiceKeepsOneCopy() throws {
        let store = try MessageStore.inMemory()
        let batch = [msg("a", "hey", at: 100), msg("b", "yea one sec", fromMe: true, at: 110)]
        let first = try store.importMessages(batch, source: "import")
        XCTAssertEqual(first.inserted, 2)
        let second = try store.importMessages(batch + [msg("c", "ok", at: 120)], source: "sync")
        XCTAssertEqual(second.inserted, 1)
        XCTAssertEqual(second.duplicates, 2)
        XCTAssertEqual(try store.stats().messages, 3)
        XCTAssertEqual(try store.messages(conversationID: "chat-1").map(\.guid), ["a", "b", "c"])
    }

    func testSentMessageIsReadableAndReconciledWithSync() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "you coming?", at: 1_000)], source: "import")
        let item = try store.enqueue(conversationID: "chat-1", text: "yea omw")
        // The Send shortcut returned no GUID: the message is stored under a provisional ID.
        try store.markSent(outboxID: item.id, messageGUID: nil, at: Date(timeIntervalSince1970: 1_010))
        XCTAssertEqual(try store.messages(conversationID: "chat-1").last?.text, "yea omw")
        // The next sync brings the real copy: it replaces the provisional one, no duplicate.
        let r = try store.importMessages([msg("real-guid", "yea omw", fromMe: true, at: 1_012)], source: "sync")
        XCTAssertEqual(r.reconciled, 1)
        XCTAssertEqual(r.inserted, 0)
        let msgs = try store.messages(conversationID: "chat-1")
        XCTAssertEqual(msgs.count, 2)
        XCTAssertEqual(msgs.last?.guid, "real-guid")
    }

    func testASyncReportsTheChatsWithATextThatJustCameIn() throws {
        let store = try MessageStore.inMemory()
        func text(_ guid: String, _ chat: String, _ name: String, fromMe: Bool = false, ago: TimeInterval) -> IncomingMessage {
            IncomingMessage(guid: guid, conversationID: chat, conversationName: name, senderName: fromMe ? nil : name,
                            isFromMe: fromMe, text: "hi", date: Date().addingTimeInterval(-ago))
        }
        let first = try store.importMessages([
            text("a", "jordan", "Jordan Reyes", ago: 30),
            text("b", "sam", "Sam Lee", ago: 3600),              // an hour old: not just in
            text("c", "mom", "Mom", fromMe: true, ago: 10),       // the user's own
            text("d", "mom", "Mom", ago: 5),
            text("e", "jordan", "Jordan Reyes", ago: 2),
        ], source: "test")
        XCTAssertEqual(first.justIn, ["Mom", "Jordan Reyes"], "newest last, each chat once")
        let again = try store.importMessages([text("e", "jordan", "Jordan Reyes", ago: 2)], source: "test")
        XCTAssertEqual(again.justIn, [], "a text already stored isn't new")
    }

    func testASentTextCanBeTakenBack() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "you coming?", at: 1_000)], source: "import")
        let before = try XCTUnwrap(store.conversation(id: "chat-1")?.lastMessageAt)
        let item = try store.enqueue(conversationID: "chat-1", text: "yea omw")
        try store.markSent(outboxID: item.id, messageGUID: nil, at: Date(timeIntervalSince1970: 1_010))
        XCTAssertEqual(try store.searchText("omw").count, 1)

        try store.removeSent(outboxID: item.id)
        XCTAssertEqual(try store.messages(conversationID: "chat-1").map(\.text), ["you coming?"])
        XCTAssertTrue(try store.searchText("omw").isEmpty)
        XCTAssertNil(try store.outboxItem(id: item.id))
        XCTAssertEqual(try store.conversation(id: "chat-1")?.lastMessageAt, before)
    }

    func testSentWithRealGUIDDedupesAgainstSync() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "hi", at: 1_000)], source: "import")
        let item = try store.enqueue(conversationID: "chat-1", text: "hello")
        try store.markSent(outboxID: item.id, messageGUID: "g-1", at: Date(timeIntervalSince1970: 1_010))
        try store.markSent(outboxID: item.id, messageGUID: "g-1", at: Date(timeIntervalSince1970: 1_010)) // retried callback
        let r = try store.importMessages([msg("g-1", "hello", fromMe: true, at: 1_010)], source: "sync")
        XCTAssertEqual(r.duplicates, 1)
        XCTAssertEqual(try store.stats().messages, 2)
    }

    func testATextSyncedBeforeItsConfirmIsStoredOnce() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "hi", at: 1_000)], source: "import")
        let first = try store.enqueue(conversationID: "chat-1", text: "omw")
        let second = try store.enqueue(conversationID: "chat-1", text: "omw")
        // Another run's sync reads both texts in before either send is confirmed.
        try store.importMessages([msg("g-1", "omw", fromMe: true, at: 1_010), msg("g-2", "omw", fromMe: true, at: 1_020)], source: "sync")
        try store.markSent(outboxID: first.id, messageGUID: nil, at: Date(timeIntervalSince1970: 1_011))
        try store.markSent(outboxID: second.id, messageGUID: nil, at: Date(timeIntervalSince1970: 1_021))
        XCTAssertEqual(try store.messages(conversationID: "chat-1").map(\.text), ["hi", "omw", "omw"], "two texts, each once")
        XCTAssertEqual(Set(try store.outbox(limit: 10).compactMap(\.messageGUID)), ["g-1", "g-2"])
    }

    func testAnEditedTextIsChangedInPlace() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "dinner at marcos", at: 1_000.25), msg("b", "ok", fromMe: true, at: 1_010)], source: "sync")
        let r = try store.importMessages([msg("a2", "dinner at luigis", at: 1_000.25), msg("b", "ok", fromMe: true, at: 1_010)], source: "sync")
        XCTAssertEqual(r.edited, 1)
        XCTAssertEqual(r.inserted, 0)
        XCTAssertEqual(try store.messages(conversationID: "chat-1").map(\.text), ["dinner at luigis", "ok"])
        XCTAssertEqual(try store.searchText("marcos").count, 0, "search finds the new words only")
        XCTAssertEqual(try store.searchText("luigis").count, 1)
    }

    func testTwoTextsAtOneMomentStayTwo() throws {
        let store = try MessageStore.inMemory()
        // A photo's caption and a text sent with it can share a time to the millisecond.
        let both = [msg("a", "look", fromMe: true, at: 1_000), msg("b", "isnt this cute", fromMe: true, at: 1_000)]
        try store.importMessages([both[0]], source: "sync")
        let r = try store.importMessages(both, source: "sync")
        XCTAssertEqual(r.edited, 0)
        XCTAssertEqual(try store.importMessages(both, source: "sync").edited, 0)
        XCTAssertEqual(Set(try store.messages(conversationID: "chat-1").map(\.text)), ["look", "isnt this cute"])
    }

    func testASentTextWhoseTimeMovedIsStoredOnce() throws {
        let store = try MessageStore.inMemory()
        // Read just after sending, then again once Apple's server has it, 50 ms later.
        try store.importMessages([msg("early", "omw", fromMe: true, at: 1_000.926)], source: "sync")
        let r = try store.importMessages([msg("late", "omw", fromMe: true, at: 1_000.979)], source: "sync")
        XCTAssertEqual(r.inserted, 0)
        let kept = try store.messages(conversationID: "chat-1")
        XCTAssertEqual(kept.map(\.guid), ["late"])
        XCTAssertEqual(kept[0].date.timeIntervalSince1970, 1_000.979, accuracy: 0.0001)
        // The same words sent twice a second apart are two texts.
        let twice = [msg("x", "ok", fromMe: true, at: 2_000), msg("y", "ok", fromMe: true, at: 2_001)]
        try store.importMessages(twice, source: "sync")
        try store.importMessages(twice, source: "sync")
        XCTAssertEqual(try store.messages(conversationID: "chat-1").map(\.text), ["omw", "ok", "ok"])
    }

    func testAnUnsentTextIsTakenOut() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "hey", at: 1_000), msg("b", "wrong chat lol", fromMe: true, at: 1_060),
                                  msg("c", "bet", at: 1_120)], source: "sync")
        let range = Date(timeIntervalSince1970: 900)...Date(timeIntervalSince1970: 1_200)
        // Gone from Messages: the read doesn't bring it back.
        var r = try store.importMessages([msg("a", "hey", at: 1_000), msg("c", "bet", at: 1_120)], source: "sync", removeMissingIn: range)
        XCTAssertEqual(r.removed, 1)
        XCTAssertEqual(try store.messages(conversationID: "chat-1").map(\.text), ["hey", "bet"])
        XCTAssertEqual(try store.searchText("wrong").count, 0)
        XCTAssertEqual(try store.syncLog(limit: 1).first?.note, "edited 0, removed 1")
        // Or it comes back with no words.
        r = try store.importMessages([msg("a", "hey", at: 1_000), msg("c2", "", at: 1_120)], source: "sync")
        XCTAssertEqual(r.removed, 1)
        XCTAssertEqual(try store.messages(conversationID: "chat-1").map(\.text), ["hey"])
        XCTAssertEqual(try store.conversation(id: "chat-1")?.lastMessageAt?.timeIntervalSince1970, 1_000)
        // Without a range, a text the read leaves out stays: the read may have stopped short.
        r = try store.importMessages([], source: "sync")
        XCTAssertEqual(try store.messages(conversationID: "chat-1").count, 1)
    }

    func testARecheckOnlyComparesOlderTexts() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "dinner at marcos", at: 100), msg("b", "deleted later", at: 200),
                                  msg("c", "hey", at: 2_000)], source: "sync")
        let r = try store.importMessages([msg("a2", "dinner at luigis", at: 100), msg("old", "never imported", at: 150),
                                          msg("c", "hey", at: 2_000), msg("d", "new one", at: 2_100)],
                                         source: "sync", removeMissingIn: Date(timeIntervalSince1970: 50)...Date(timeIntervalSince1970: 2_200),
                                         checkOnlyBefore: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(r.edited, 1)
        XCTAssertEqual(r.removed, 1)
        XCTAssertEqual(r.inserted, 1, "only the new text is added")
        XCTAssertEqual(try store.messages(conversationID: "chat-1").map(\.text), ["dinner at luigis", "hey", "new one"])
    }

    func testSavingAContactKeepsOneChat() throws {
        let store = try MessageStore.inMemory()
        let email = "friend@example.com"
        func text(_ guid: String, chat: String, from: String?, me: Bool = false, _ body: String, at t: TimeInterval) -> IncomingMessage {
            IncomingMessage(guid: guid, conversationID: "name:\(chat)", conversationName: chat,
                            participants: [Participant(name: chat == email ? nil : chat, handle: email)],
                            senderName: me ? nil : from, isFromMe: me, text: body, date: Date(timeIntervalSince1970: t))
        }
        // Before the contact is saved, the chat is called by the email.
        try store.importMessages([text("h1", chat: email, from: email, "yo you still have my charger?", at: 1),
                                  text("h2", chat: email, from: nil, me: true, "ya its in my car", at: 2)], source: "sync")
        // After, it's "banana": the same chat, and a text read again isn't stored twice.
        let r = try store.importMessages([text("h3", chat: "banana", from: "banana", "yo you still have my charger?", at: 1),
                                          text("h4", chat: "banana", from: "banana", "9 works. bring snacks", at: 3)], source: "sync")
        XCTAssertEqual(r.inserted, 1)
        XCTAssertEqual(r.duplicates, 1)
        let chats = try store.conversations()
        XCTAssertEqual(chats.map(\.name), ["banana"])
        XCTAssertEqual(try store.messages(conversationID: chats[0].id).map(\.text),
                       ["yo you still have my charger?", "ya its in my car", "9 works. bring snacks"])
    }

    func testAGroupWithTheSamePersonStaysItsOwnChat() throws {
        let store = try MessageStore.inMemory()
        let friend = Participant(name: "Sam", handle: "+15550001111")
        try store.importMessages([IncomingMessage(guid: "a", conversationID: "name:Sam", conversationName: "Sam", participants: [friend],
                                                  senderName: "Sam", isFromMe: false, text: "hi", date: Date(timeIntervalSince1970: 1)),
                                  IncomingMessage(guid: "b", conversationID: "name:Trip", conversationName: "Trip", isGroup: true,
                                                  participants: [friend, Participant(name: "Lee", handle: "+15550002222")],
                                                  senderName: "Sam", isFromMe: false, text: "hi all", date: Date(timeIntervalSince1970: 2))],
                                 source: "sync")
        XCTAssertEqual(Set(try store.conversations().map(\.name)), ["Sam", "Trip"])
    }

    func testCursorIgnoresProvisionalRows() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "hi", at: 1_000)], source: "import")
        let item = try store.enqueue(conversationID: "chat-1", text: "later")
        try store.markSent(outboxID: item.id, messageGUID: nil, at: Date(timeIntervalSince1970: 5_000))
        XCTAssertEqual(try store.syncCursor()?.timeIntervalSince1970, 1_000)
    }

    func testSearchText() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([msg("a", "pizza at 7?", at: 1), msg("b", "ok", at: 2, chat: "chat-2")], source: "import")
        XCTAssertEqual(try store.searchText("where's the pizza").first?.conversationID, "chat-1")
    }

    func testSearchFindsOtherFormsOfAWord() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([
            msg("a", "Hi, this is Dave from Brightline Plumbing", at: 1),
            msg("b", "tacos tonight??", at: 2, chat: "chat-2"),
            msg("c", "anyone seeing 502s on staging?", at: 3, chat: "chat-3"),
            msg("d", "hey its sam from the climbing gym", at: 4, chat: "chat-4"),
            msg("e", "José says hi", at: 5, chat: "chat-5"),
        ], source: "import")
        for (query, chat) in [("plumber", "chat-1"), ("taco", "chat-2"), ("502", "chat-3"), ("climber", "chat-4"), ("jose", "chat-5")] {
            XCTAssertEqual(try store.searchText(query).map(\.conversationID), [chat], query)
        }
        XCTAssertTrue(try store.searchText("the guy").isEmpty, "only words that say something")
    }

    func testSearchPutsTheChatWithMoreOfTheWordsFirst() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([
            msg("a", "u down for climbing saturday", at: 1),
            msg("b", "climbing again? climbing is life", at: 2),
            msg("c", "sam from the climbing gym. bring ur shoes this time", at: 3, chat: "chat-2"),
        ], source: "import")
        let hits = try store.searchText("climber shoes")
        XCTAssertEqual(hits.map(\.conversationID), ["chat-2", "chat-1"])
        XCTAssertEqual(hits.first?.words, 2)
    }
    func testAChatsNewestTextSaysWhoWroteIt() throws {
        let store = try MessageStore.inMemory()
        let t = Date()
        try store.importMessages([
            IncomingMessage(guid: "1", conversationID: "g", conversationName: "Trip", isGroup: true, senderName: "Sam", isFromMe: false, text: "when?", date: t),
            IncomingMessage(guid: "2", conversationID: "d", conversationName: "Jo", isFromMe: true, text: "omw", date: t),
        ], source: "test")
        let lines = Dictionary(uniqueKeysWithValues: try store.conversations().map { ($0.id, $0.lastMessageLine) })
        XCTAssertEqual(lines["g"], "Sam: when?")
        XCTAssertEqual(lines["d"], "You: omw")
    }

    func testCodesAndServiceTextsAreNotWaitingOnAReply() throws {
        func chat(_ name: String, _ text: String, contact: String? = nil, group: Bool = false) -> Conversation {
            Conversation(id: name, name: name, isGroup: group, participants: [Participant(name: contact, handle: name)],
                         lastMessageAt: nil, lastMessagePreview: text, messageCount: 1)
        }
        XCTAssertTrue(chat("72975", "Your bank: purchase of $40 approved").isNoReply, "short code")
        XCTAssertTrue(chat("+1 (650) 555-0101", "G-482913 is your Google verification code.").isNoReply)
        XCTAssertTrue(chat("+16505550101", "Your Uber code: 4821. Never share this code.").isNoReply)
        XCTAssertFalse(chat("+16505550101", "Hi, this is Dave confirming tomorrow at 9").isNoReply, "a person not in Contacts")
        XCTAssertFalse(chat("Sam", "door code is 4821", contact: "Sam").isNoReply, "a contact's code is a real text")
        XCTAssertFalse(chat("Trip", "code 1234 for the airbnb", group: true).isNoReply)
        XCTAssertFalse(chat("+16505550101", "see you at 1130").isNoReply)
    }

    func testEachSyncLogsHowLongItsReadTook() throws {
        let store = try MessageStore.inMemory()
        let now = Date()
        _ = try ShortcutBridge.nextWindow(store: store, now: now)
        let open = try XCTUnwrap(ShortcutBridge.openWindow(store: store, now: now.addingTimeInterval(12.5)))
        XCTAssertEqual(open.kind, "first")
        XCTAssertEqual(try XCTUnwrap(open.seconds), 12.5, accuracy: 0.01)
        try store.importMessages([IncomingMessage(guid: "a", conversationID: "c", isFromMe: false, text: "hi", date: now)],
                                 source: "shortcut", kind: open.kind, readSeconds: open.seconds)
        let e = try XCTUnwrap(store.syncLog().first)
        XCTAssertEqual(e.kind, "first")
        XCTAssertEqual(try XCTUnwrap(e.readSeconds), 12.5, accuracy: 0.01)
    }

    func testRequestTimingsAreLoggedNewestFirst() throws {
        let store = try MessageStore.inMemory()
        try store.logRequest(outcome: "sent", totalMs: 1100, modelMs: [600], sendMs: 450, at: Date(timeIntervalSince1970: 100))
        try store.logRequest(outcome: "reply", totalMs: 2200, modelMs: [700, 900], sendMs: nil, at: Date(timeIntervalSince1970: 200))
        let log = try store.requestLog()
        XCTAssertEqual(log.map(\.outcome), ["reply", "sent"])
        XCTAssertEqual(log[0].modelCalls, 2)
        XCTAssertEqual(log[0].modelMs, 1600)
        XCTAssertNil(log[0].sendMs)
        XCTAssertEqual(log[1].sendMs, 450)
    }

    func testTheRequestLogKeepsOnlyTheNewest() throws {
        let store = try MessageStore.inMemory()
        for i in 0..<(MessageStore.requestLogKeep + 5) {
            try store.logRequest(outcome: "sent", totalMs: Double(i), modelMs: [], sendMs: nil)
        }
        let log = try store.requestLog(limit: 1000)
        XCTAssertEqual(log.count, MessageStore.requestLogKeep)
        XCTAssertEqual(log.first?.totalMs, Double(MessageStore.requestLogKeep + 4))
    }

    func testResetLeavesNothing() throws {
        let store = try MessageStore.inMemory()
        _ = try store.importMessages([msg("g1", "hi there", at: 100)], source: "shortcut")
        try store.setState("owner.handle", "+15550100000")
        try store.logRequest(outcome: "sent", totalMs: 900, modelMs: [500], sendMs: 300)
        try store.resetAll()
        XCTAssertTrue(try store.conversations().isEmpty)
        XCTAssertEqual(try store.stats().messages, 0)
        XCTAssertNil(try store.state("owner.handle"))
        XCTAssertTrue(try store.syncLog().isEmpty)
        XCTAssertTrue(try store.requestLog().isEmpty)
        XCTAssertTrue(try store.searchText("there").isEmpty)
    }

}

final class ImportPayloadTests: XCTestCase {
    func testParsesShortcutDictionaries() {
        let items = [
            #"{"id":"g1","text":"yea","date":"2026-12-16T17:03:00-05:00","from":"","chatId":"c1","chatName":"Sam Lee"}"#,
            #"{"GUID":"g2","Body":"you free?","Date":"Dec 16, 2026 at 5:04 PM","Author":"Sam Lee","Conversation":"Sam Lee"}"#,
            #"[{"id":"g3","text":"x","date":"1765922640","isFromMe":true,"chatId":"c1"}]"#,
            "not json",
        ]
        let parsed = ImportPayload.parse(items, ownerNames: ["Alex"])
        XCTAssertEqual(parsed.messages.count, 3)
        XCTAssertEqual(parsed.rejected.count, 1)
        XCTAssertTrue(parsed.messages[0].isFromMe)
        XCTAssertFalse(parsed.messages[1].isFromMe)
        XCTAssertEqual(parsed.messages[1].conversationID, "name:Sam Lee")
        XCTAssertTrue(parsed.messages[2].isFromMe)
    }

}
