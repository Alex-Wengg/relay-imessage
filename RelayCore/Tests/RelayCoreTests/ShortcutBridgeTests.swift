import XCTest
@testable import RelayCore

final class ShortcutBridgeTests: XCTestCase {
    /// What the Shortcut sends for one message: no ID, members as dictionaries in text.
    func shortcutItem(text: String, date: Double, from: String, chat: String = "chat-1", name: String = "Mom",
                      members: String = #"{"name":"Mom","phones":"+1 416 555 0100\n+1 416 555 0199","emails":""}"#) -> String {
        let obj: [String: Any] = ["text": text, "date": String(date), "from": from, "chatId": chat, "chatName": name, "members": members]
        return String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }

    func testMessagesWithoutIDsDedupe() throws {
        let store = try MessageStore.inMemory()
        let items = [shortcutItem(text: "hi", date: 1_781_600_000, from: "Mom"),
                     shortcutItem(text: "hey!", date: 1_781_600_060, from: "")]
        let first = ImportPayload.parse(items)
        XCTAssertEqual(first.messages.count, 2)
        XCTAssertTrue(first.messages[1].isFromMe)
        try store.importMessages(first.messages, source: "shortcut")
        let again = try store.importMessages(ImportPayload.parse(items).messages, source: "shortcut")
        XCTAssertEqual(again.inserted, 0)
        XCTAssertEqual(again.duplicates, 2)
    }

    func testMembersGiveOneNumberEach() throws {
        let members = #"{"name":"Priya Shah","phones":"+1 555 0101","emails":""}"# + "\n" +
                      #"{"name":"Dan Kim","phones":"","emails":"dan@example.com"}"#
        let parsed = ImportPayload.parse([shortcutItem(text: "standup moved?", date: 1_781_600_000, from: "Priya Shah",
                                                       chat: "g1", name: "Work crew", members: members)])
        let m = try XCTUnwrap(parsed.messages.first)
        XCTAssertEqual(m.participants, [Participant(name: "Priya Shah", handle: "+1 555 0101"),
                                        Participant(name: "Dan Kim", handle: "dan@example.com")])
        XCTAssertEqual(m.isGroup, true)
    }

    func testNextSendGivesNumbersAndRefusesPartialGroups() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages(ImportPayload.parse([shortcutItem(text: "hi", date: Date().timeIntervalSince1970, from: "Mom")]).messages, source: "t")
        let item = try store.enqueue(conversationID: "chat-1", text: "on my way")
        let json = try ShortcutBridge.nextSend(store: store)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(obj["id"] as? String, item.id)
        XCTAssertEqual(obj["to"] as? [String], ["+1 416 555 0100"])
        XCTAssertEqual(try ShortcutBridge.nextSend(store: store), ShortcutBridge.none, "a taken text isn't handed out twice")

        // A group where one member has no number: never sent to the rest.
        let members = #"{"name":"Priya","phones":"+1 555 0101"}"# + #"{"name":"Dan"}"#
        try store.importMessages(ImportPayload.parse([shortcutItem(text: "yo", date: Date().timeIntervalSince1970, from: "Priya",
                                                                   chat: "g1", name: "Work crew", members: members)]).messages, source: "t")
        let group = try store.enqueue(conversationID: "g1", text: "pushed the fix")
        XCTAssertEqual(try ShortcutBridge.nextSend(store: store), ShortcutBridge.none)
        XCTAssertEqual(try store.outboxItem(id: group.id)?.status, .failed)
    }

    func testStaleTextsAreNeverSentLate() throws {
        let store = try MessageStore.inMemory()
        let old = try store.enqueue(conversationID: "c", text: "late", now: Date().addingTimeInterval(-600))
        XCTAssertNil(try store.claimNextPending())
        XCTAssertEqual(try store.outboxItem(id: old.id)?.status, .failed)
    }

    func testFirstSyncKeepsTenPerChatThenReadsOnlyWhatsNew() throws {
        let store = try MessageStore.inMemory()
        let now = Date()
        let first = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(first.kind, "first")
        XCTAssertEqual(first.limit, ShortcutBridge.firstLimit)
        // A busy chat with 30 messages and a quiet one with 3.
        let busy = (0..<30).map { IncomingMessage(guid: "b\($0)", conversationID: "busy", isFromMe: $0 % 2 == 0, text: "\($0)",
                                                  date: now.addingTimeInterval(Double(-$0 * 60))) }
        let quiet = (0..<3).map { IncomingMessage(guid: "q\($0)", conversationID: "quiet", isFromMe: false, text: "\($0)",
                                                  date: now.addingTimeInterval(Double(-$0 * 3600))) }
        let kept = try ShortcutBridge.messagesToKeep(busy + quiet, store: store)
        XCTAssertEqual(kept.filter { $0.conversationID == "busy" }.count, 10)
        XCTAssertEqual(Set(kept.filter { $0.conversationID == "busy" }.map(\.guid)), Set((0..<10).map { "b\($0)" }), "the newest ten")
        XCTAssertEqual(kept.filter { $0.conversationID == "quiet" }.count, 3)
        try store.importMessages(kept, source: "t")
        try ShortcutBridge.finishImport(store: store)

        let next = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(next.kind, "new")
        XCTAssertNil(next.perChat)
        XCTAssertEqual(next.start.timeIntervalSince1970, now.addingTimeInterval(-ShortcutBridge.recheck).timeIntervalSince1970, accuracy: 1,
                       "the last half hour is read again, for edits and unsends")
        let fresh = (0..<25).map { IncomingMessage(guid: "n\($0)", conversationID: "busy", isFromMe: false, text: "new",
                                                   date: now.addingTimeInterval(Double($0))) }
        XCTAssertEqual(try ShortcutBridge.messagesToKeep(fresh, store: store).count, 25, "new messages are all kept")
    }

    /// A full batch of `n` messages in `chats` chats, one a minute going back from `from`.
    func batch(_ n: Int, chats: Int, from: Date, tag: String) -> [IncomingMessage] {
        (0..<n).map { i in IncomingMessage(guid: "\(tag)\(i)", conversationID: "c\(i % chats)", conversationName: "Chat \(i % chats)",
                                           isFromMe: i % 3 == 0, text: "\(tag) \(i)", date: from.addingTimeInterval(Double(-i * 60))) }
    }

    func run(_ msgs: [IncomingMessage], _ store: MessageStore) throws {
        let kept = try ShortcutBridge.messagesToKeep(msgs, store: store)
        try store.importMessages(kept, source: "t")
        try ShortcutBridge.finishImport(store: store, read: msgs.count, oldest: msgs.map(\.date).min())
    }

    func testOnlyAWholeReadOfNewTextsCanRemoveAnything() throws {
        let store = try MessageStore.inMemory()
        let now = Date()
        _ = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertNil(try ShortcutBridge.removalRange(store: store, read: 5, rejected: 0, dates: [now]), "not at setup")
        try run(batch(5, chats: 1, from: now, tag: "a"), store)

        let w = try ShortcutBridge.nextWindow(store: store, now: now)
        let range = try XCTUnwrap(try ShortcutBridge.removalRange(store: store, read: 3, rejected: 0, dates: [now]))
        XCTAssertEqual(range.lowerBound, w.start.addingTimeInterval(60))
        XCTAssertEqual(range.upperBound, now)
        XCTAssertNotNil(try ShortcutBridge.removalRange(store: store, read: 0, rejected: 0, dates: []), "everything in it was unsent")
        let full = try XCTUnwrap(try ShortcutBridge.removalRange(store: store, read: w.limit, rejected: 0,
                                                                 dates: [now, now.addingTimeInterval(-600)]))
        XCTAssertEqual(full.lowerBound.timeIntervalSince1970, now.addingTimeInterval(-600).timeIntervalSince1970 + 0.001, accuracy: 0.0001,
                       "a read that hit its limit is whole only back to its oldest text")
        XCTAssertNil(try ShortcutBridge.removalRange(store: store, read: 3, rejected: 1, dates: [now]), "one it couldn't read")
        XCTAssertNil(try ShortcutBridge.removalRange(store: store, read: 3, rejected: 0, dates: [w.start.addingTimeInterval(-86_400)]),
                     "dates from another window")
        // A second run starts before the first is done: neither removes anything.
        _ = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertNil(try ShortcutBridge.removalRange(store: store, read: 3, rejected: 0, dates: [now]))
        try ShortcutBridge.finishImport(store: store)
        _ = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertNotNil(try ShortcutBridge.removalRange(store: store, read: 3, rejected: 0, dates: [now]), "on its own again")
    }

    func testOpeningRelayRechecksFurtherBack() throws {
        let store = try MessageStore.inMemory()
        let now = Date()
        _ = try ShortcutBridge.nextWindow(store: store, now: now)
        try run(batch(5, chats: 1, from: now, tag: "a"), store)
        XCTAssertNil(try ShortcutBridge.nextWindow(store: store, now: now).newFrom, "a background sync reads the last half hour")
        try ShortcutBridge.finishImport(store: store)

        try ShortcutBridge.noteOpened(store: store, now: now)
        let deep = try ShortcutBridge.nextWindow(store: store, now: now.addingTimeInterval(1))
        XCTAssertEqual(deep.kind, "new")
        XCTAssertEqual(deep.limit, ShortcutBridge.deepLimit)
        XCTAssertEqual(deep.start, ShortcutBridge.ImportRange.month.start(now: now.addingTimeInterval(1)))
        XCTAssertEqual(try ShortcutBridge.checkOnlyBefore(store: store), deep.newFrom, "older texts are only compared")
        XCTAssertEqual(deep.newFrom!.timeIntervalSince1970, now.addingTimeInterval(1 - ShortcutBridge.recheck).timeIntervalSince1970, accuracy: 1)
        try ShortcutBridge.finishImport(store: store)
        XCTAssertNil(try ShortcutBridge.nextWindow(store: store, now: now.addingTimeInterval(2)).newFrom, "once per opening")
        try ShortcutBridge.finishImport(store: store)
        // On screen, before the opening is noted: at most once a minute.
        XCTAssertNil(try ShortcutBridge.nextWindow(store: store, now: now.addingTimeInterval(30), onScreen: true).newFrom)
        try ShortcutBridge.finishImport(store: store)
        XCTAssertNotNil(try ShortcutBridge.nextWindow(store: store, now: now.addingTimeInterval(62), onScreen: true).newFrom)
    }

    func testThirtyDaysIsCoveredBySetupWhenTheFirstReadIsShort() throws {
        let store = try MessageStore.inMemory()
        let now = Date()
        _ = try ShortcutBridge.nextWindow(store: store, now: now)
        try run(batch(40, chats: 4, from: now, tag: "a"), store)
        XCTAssertNil(ShortcutBridge.olderBefore(store: store, now: now))
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "new")
        XCTAssertTrue(ShortcutBridge.importStatus(store: store, now: now).hasSuffix("all in, 10 messages per chat."))
    }

    func testAYearFillsInOlderChatsBetweenNewSyncs() throws {
        let store = try MessageStore.inMemory()
        try ShortcutBridge.setRange(.year, store: store)
        let now = Date()
        let first = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(first.kind, "first")
        // The first read is full (150 of 150): there's more before it.
        let firstRead = batch(ShortcutBridge.firstLimit, chats: 5, from: now, tag: "f")
        try run(firstRead, store)
        let oldestFirst = try XCTUnwrap(firstRead.map(\.date).min())
        XCTAssertEqual(try XCTUnwrap(ShortcutBridge.olderBefore(store: store, now: now)).timeIntervalSince1970,
                       oldestFirst.timeIntervalSince1970, accuracy: 0.01)

        // Next run: older, reaching back from where the first stopped, to a year ago.
        let older = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(older.kind, "older")
        XCTAssertEqual(older.end.timeIntervalSince1970, oldestFirst.addingTimeInterval(1).timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(older.start.timeIntervalSince1970, now.addingTimeInterval(-365 * 86_400).timeIntervalSince1970, accuracy: 1)
        // A full batch: the 5 chats from setup already have 10 each; 3 old chats are new.
        var olderRead = batch(ShortcutBridge.olderLimit, chats: 8, from: oldestFirst.addingTimeInterval(-60), tag: "o")
        olderRead = olderRead.map { var m = $0; if Int(m.conversationID.dropFirst())! < 5 { return m }; m.conversationID = "old" + m.conversationID; return m }
        try run(olderRead, store)
        for i in 0..<5 { XCTAssertEqual(try store.conversation(id: "c\(i)")?.messageCount, 10, "a full chat gets nothing older") }
        for i in 5..<8 { XCTAssertEqual(try store.conversation(id: "oldc\(i)")?.messageCount, 10, "an old chat gets its newest ten") }
        XCTAssertNotNil(ShortcutBridge.olderBefore(store: store, now: now), "full batch: more to read")

        // They alternate: new texts, then older again.
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "new")
        try run([], store)
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "older")
        // A short batch: the year is covered.
        try run(batch(12, chats: 2, from: now.addingTimeInterval(-200 * 86_400), tag: "z").map {
            var m = $0; m.conversationID = "ancient" + m.conversationID; return m }, store)
        XCTAssertNil(ShortcutBridge.olderBefore(store: store, now: now))
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "new")
        try run([], store)
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "new", "done: only new texts from now on")
    }

    func testSetupCatchesUpOlderChatsBackToBack() throws {
        let store = try MessageStore.inMemory()
        try ShortcutBridge.setRange(.year, store: store)
        let now = Date()
        try ShortcutBridge.setCatchUp(true, store: store, now: now)
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "first")
        let firstRead = batch(ShortcutBridge.firstLimit, chats: 5, from: now, tag: "f")
        try run(firstRead, store)
        // Older, then older again: no new window in between while setup catches up.
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "older")
        let oldest = try XCTUnwrap(firstRead.map(\.date).min())
        try run(batch(ShortcutBridge.olderLimit, chats: 8, from: oldest.addingTimeInterval(-60), tag: "o"), store)
        XCTAssertNotNil(ShortcutBridge.olderBefore(store: store, now: now))
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "older")
        try run([], store)
        XCTAssertNil(ShortcutBridge.olderBefore(store: store, now: now), "a short batch: the year is in")
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "new")
    }

    func testASetupLeftHalfwayStopsHoldingBackNewTexts() throws {
        let store = try MessageStore.inMemory()
        try ShortcutBridge.setRange(.year, store: store)
        let now = Date()
        try ShortcutBridge.setCatchUp(true, store: store, now: now)
        _ = try ShortcutBridge.nextWindow(store: store, now: now)
        try run(batch(ShortcutBridge.firstLimit, chats: 5, from: now, tag: "f"), store)
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "older")
        try run([], store)
        // The range isn't in yet (an empty read still counts as covered here, so re-open it).
        try ShortcutBridge.setRange(.all, store: store)
        let later = now.addingTimeInterval(ShortcutBridge.catchUpFor + 1)
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: later).kind, "new", "the catch-up has run out: they alternate again")
    }

    func testChangingTheRangeAfterSetupReadsFurtherBack() throws {
        let store = try MessageStore.inMemory()
        let now = Date()
        _ = try ShortcutBridge.nextWindow(store: store, now: now)
        try run(batch(40, chats: 4, from: now, tag: "a"), store)
        XCTAssertNil(ShortcutBridge.olderBefore(store: store, now: now))
        try ShortcutBridge.setRange(.all, store: store)
        XCTAssertNotNil(ShortcutBridge.olderBefore(store: store, now: now))
        XCTAssertEqual(try ShortcutBridge.nextWindow(store: store, now: now).kind, "older")
        try ShortcutBridge.setRange(.week, store: store)
        XCTAssertNil(ShortcutBridge.olderBefore(store: store, now: now), "setup already covered 30 days")
    }

    func testAWeekReadsOnlyAWeekAtSetup() throws {
        let store = try MessageStore.inMemory()
        try ShortcutBridge.setRange(.week, store: store)
        let now = Date()
        let w = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(w.start.timeIntervalSince1970, now.addingTimeInterval(-7 * 86_400).timeIntervalSince1970, accuracy: 1)
    }

    func testSetupTestTextGoesToYourNumberOnly() throws {
        let store = try MessageStore.inMemory()
        let item = try ShortcutBridge.queueSetupTest(store: store, to: "+1 416 555 0123")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try ShortcutBridge.nextSend(store: store).utf8)) as? [String: Any])
        XCTAssertEqual(obj["to"] as? [String], ["+1 416 555 0123"])
        try store.markSent(outboxID: item.id, messageGUID: nil)
        XCTAssertEqual(try store.outboxItem(id: item.id)?.status, .sent)
        XCTAssertEqual(try store.stats().messages, 0, "no chat for it until the sync brings it in")
        let retry = try ShortcutBridge.queueSetupTest(store: store, to: "+1 416 555 0123")
        XCTAssertEqual(retry.id, item.id, "a retry after a failed import doesn't text you again")
        XCTAssertEqual(try ShortcutBridge.nextSend(store: store), "none")
        XCTAssertNotEqual(try ShortcutBridge.queueSetupTest(store: store, to: "+1 647 555 0199").id, item.id, "a new number gets its own test")
    }

    func testCopiesOfTheShortcut() throws {
        let store = try MessageStore.inMemory()
        XCTAssertNil(ShortcutBridge.copiesProblem(store: store), "nothing reported yet")
        try ShortcutBridge.recordCopies("ok", store: store)
        XCTAssertNil(ShortcutBridge.copiesProblem(store: store))
        try ShortcutBridge.recordCopies("many", store: store)
        XCTAssertEqual(ShortcutBridge.copiesProblem(store: store)?.hasPrefix("You have more than one"), true)
        try ShortcutBridge.recordCopies("renamed\n", store: store)
        XCTAssertEqual(ShortcutBridge.copiesProblem(store: store)?.contains("exactly “Relay Messages”"), true)
        try ShortcutBridge.recordCopies(nil, store: store)
        XCTAssertNotNil(ShortcutBridge.copiesProblem(store: store), "an older shortcut that doesn't report keeps the last report")
        try ShortcutBridge.recordCopies("ok", store: store)
        XCTAssertNil(ShortcutBridge.copiesProblem(store: store), "fixed")
    }

    func testMessageTextIsTheTextAlone() throws {
        let store = try MessageStore.inMemory()
        let item = try ShortcutBridge.queueSetupTest(store: store, to: "+1 416 555 0123")
        _ = try ShortcutBridge.nextSend(store: store)
        XCTAssertEqual(try ShortcutBridge.messageText(requestID: item.id, store: store), item.text)
        XCTAssertEqual(try ShortcutBridge.messageRecipients(requestID: item.id, store: store), ["+1 416 555 0123"])
        try store.markSent(outboxID: item.id, messageGUID: nil)
        XCTAssertThrowsError(try ShortcutBridge.messageText(requestID: item.id, store: store), "not sent twice")
        XCTAssertThrowsError(try ShortcutBridge.messageRecipients(requestID: item.id, store: store), "not sent twice")
        XCTAssertThrowsError(try ShortcutBridge.messageText(requestID: "nope", store: store))
    }

    func testOnlyTheRunRelayStartedToSendSkipsTheSync() throws {
        let store = try MessageStore.inMemory()
        XCTAssertEqual(try ShortcutBridge.afterSend(requestID: "a", store: store), "sync", "an automation's send")
        try ShortcutBridge.expectDirectSend(id: "a", store: store)
        XCTAssertEqual(try ShortcutBridge.afterSend(requestID: "b", store: store), "sync", "another text")
        XCTAssertEqual(try ShortcutBridge.afterSend(requestID: "a", store: store), "done")
        XCTAssertEqual(try ShortcutBridge.afterSend(requestID: "a", store: store), "sync", "only once")
    }

    func testTappingStartTwiceQueuesOneTestText() throws {
        let store = try MessageStore.inMemory()
        let first = try ShortcutBridge.queueSetupTest(store: store, to: "+1 416 555 0123")
        let second = try ShortcutBridge.queueSetupTest(store: store, to: "+1 416 555 0123")
        XCTAssertEqual(try store.outboxItem(id: first.id)?.status, .failed)
        XCTAssertNotEqual(try ShortcutBridge.nextSend(store: store), "none")
        XCTAssertEqual(try ShortcutBridge.nextSend(store: store), "none", "only one test text goes out")
        XCTAssertEqual(try store.outboxItem(id: second.id)?.status, .sending)
    }

    func testFirstSyncKeepsOnlyTheMostRecentChats() throws {
        let store = try MessageStore.inMemory()
        let now = Date()
        let w = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(w.chats, ShortcutBridge.firstChats)
        XCTAssertTrue(ShortcutBridge.json(w).contains("\"chats\":\"\(ShortcutBridge.firstChats)\""), "the Shortcut reads the cap")
        // 20 chats, chat i last active i minutes ago.
        let msgs = (0..<20).flatMap { i in (0..<2).map { j in
            IncomingMessage(guid: "c\(i)-\(j)", conversationID: "c\(i)", isFromMe: false, text: "hi",
                            date: now.addingTimeInterval(Double(-i * 60 - j))) } }
        let kept = try ShortcutBridge.messagesToKeep(msgs.shuffled(), store: store)
        XCTAssertEqual(Set(kept.map(\.conversationID)), Set((0..<ShortcutBridge.firstChats).map { "c\($0)" }))
        XCTAssertEqual(kept.count, ShortcutBridge.firstChats * 2)
    }

    func testAnOldShortcutIsCaught() {
        XCTAssertThrowsError(try ShortcutBridge.checkVersion(nil), "a copy from before versions existed")
        XCTAssertThrowsError(try ShortcutBridge.checkVersion("2"))
        XCTAssertNoThrow(try ShortcutBridge.checkVersion(String(ShortcutBridge.shortcutVersion)))
    }

    func testAllMessagesInOneTextAreSplit() throws {
        let a = #"{"text":"see you at 6","date":"1765900000","from":"Mom","chatId":"c1","chatName":"","members":"{\"name\":\"Mom\",\"phones\":\"+1 416 555 0100\"}"}"#
        let b = #"{"text":"ok","date":"1765900060","from":"","chatId":"c1","chatName":"","members":""}"#
        let parsed = ImportPayload.parse([a + "\n" + b], ownerNames: ["Alex"])
        XCTAssertEqual(parsed.messages.count, 2)
        XCTAssertEqual(parsed.rejected, [])
        XCTAssertEqual(parsed.messages.map(\.isFromMe), [false, true])
    }

    func testOldDatabaseGetsTheNewColumn() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("relay-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let old = try Database(path: path)
        try old.execute("CREATE TABLE outbox(id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL, text TEXT NOT NULL, status TEXT NOT NULL, created_at REAL NOT NULL, sent_at REAL, message_guid TEXT, error TEXT)")
        let store = try MessageStore(path: path)
        let item = try ShortcutBridge.queueSetupTest(store: store, to: "me@example.com")
        XCTAssertEqual(try store.outboxItem(id: item.id)?.recipients, ["me@example.com"])
    }
}
