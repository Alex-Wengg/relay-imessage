import XCTest
@testable import RelayCore

final class SampleChatsTests: XCTestCase {
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Fixtures/mock_payloads.json").standardized

    func testSampleSendsOnlyReachYou() throws {
        let store = try MessageStore.inMemory()
        let n = try SampleChats.install(json: Data(contentsOf: fixture), store: store, mine: "+16475550123", second: "me@example.com")
        XCTAssertEqual(n, 19, "every mock chat")
        let people = try store.conversations().flatMap(\.participants)
        XCTAssertEqual(Set(people.map(\.handle)), ["+16475550123", "me@example.com"], "every member is you, each with a number")
        // A group send goes to you once, not once per made-up member.
        let work = try XCTUnwrap(store.conversations().first { $0.name == "Work crew" })
        XCTAssertTrue(work.isGroup)
        _ = try store.enqueue(conversationID: work.id, text: "running late")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try ShortcutBridge.nextSend(store: store).utf8)) as? [String: Any])
        XCTAssertEqual(obj["to"] as? [String], ["+16475550123"])
    }

    func testSampleTextsNeverMoveTheSyncAndComeOutCleanly() throws {
        let store = try MessageStore.inMemory()
        let real = IncomingMessage(guid: "r1", conversationID: "c", isFromMe: false, text: "hi", date: Date().addingTimeInterval(-86_400))
        try store.importMessages([real], source: "shortcut")
        let json = try Data(contentsOf: fixture)
        try SampleChats.install(json: json, store: store, mine: "+16475550123")
        XCTAssertEqual(try XCTUnwrap(store.syncCursor()).timeIntervalSince1970, real.date.timeIntervalSince1970, accuracy: 0.001,
                       "made-up messages never make the sync skip real ones")
        try SampleChats.remove(store: store)
        XCTAssertEqual(try store.conversations().map(\.id), ["c"])
        XCTAssertEqual(try store.stats().messages, 1)
    }

}
