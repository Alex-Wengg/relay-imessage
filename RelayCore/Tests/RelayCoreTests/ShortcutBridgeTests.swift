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

    func testFullWindowLeavesAGapThatIsFilledNext() throws {
        let store = try MessageStore.inMemory()
        try store.setState("sync.limit", "2")
        let now = Date()
        let first = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(first.kind, "new")
        XCTAssertEqual(first.start.timeIntervalSince1970, now.addingTimeInterval(-30 * 86_400).timeIntervalSince1970, accuracy: 1)
        // The window came back full: the oldest message read was 2 days ago.
        try store.importMessages([IncomingMessage(guid: "a", conversationID: "c", isFromMe: false, text: "x", date: now.addingTimeInterval(-60)),
                                  IncomingMessage(guid: "b", conversationID: "c", isFromMe: false, text: "y", date: now.addingTimeInterval(-2 * 86_400))], source: "t")
        try ShortcutBridge.recordImport(store: store, received: 2, oldest: now.addingTimeInterval(-2 * 86_400))
        let gap = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(gap.kind, "gap")
        XCTAssertEqual(gap.start, first.start)
        XCTAssertEqual(gap.end.timeIntervalSince1970, now.addingTimeInterval(-2 * 86_400 + 1).timeIntervalSince1970, accuracy: 0.01)
        try ShortcutBridge.recordImport(store: store, received: 1, oldest: now.addingTimeInterval(-20 * 86_400))
        let next = try ShortcutBridge.nextWindow(store: store, now: now)
        XCTAssertEqual(next.kind, "new", "the gap came back short, so it's closed")
        XCTAssertEqual(next.start.timeIntervalSince1970, now.addingTimeInterval(-60 - 300).timeIntervalSince1970, accuracy: 1)
    }

    func testSetupTestTextGoesToYourNumberOnly() throws {
        let store = try MessageStore.inMemory()
        let item = try ShortcutBridge.queueSetupTest(store: store, to: "+1 416 555 0123")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try ShortcutBridge.nextSend(store: store).utf8)) as? [String: Any])
        XCTAssertEqual(obj["to"] as? [String], ["+1 416 555 0123"])
        try store.markSent(outboxID: item.id, messageGUID: nil)
        XCTAssertEqual(try store.outboxItem(id: item.id)?.status, .sent)
        XCTAssertEqual(try store.stats().messages, 0, "no chat for it until the sync brings it in")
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
