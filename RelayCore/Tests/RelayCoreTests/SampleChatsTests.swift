import XCTest
@testable import RelayCore

final class SampleChatsTests: XCTestCase {
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Fixtures/mock_payloads.json").standardized

    func testSampleSendsOnlyReachYou() throws {
        let store = try MessageStore.inMemory()
        let n = try SampleChats.install(json: Data(contentsOf: fixture), store: store, mine: "+16475550123", second: "me@example.com")
        XCTAssertEqual(n, 15, "every named chat; the nameless group is rejected as in a real sync")
        let people = try store.conversations().flatMap(\.participants)
        XCTAssertEqual(Set(people.map(\.handle)), ["+16475550123", "me@example.com"], "every member is you, each with a number")
        // A group send goes to you once, not once per made-up member.
        let work = try XCTUnwrap(store.conversations().first { $0.name == "Work crew" })
        XCTAssertTrue(work.isGroup)
        _ = try store.enqueue(conversationID: work.id, text: "running late")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try ShortcutBridge.nextSend(store: store).utf8)) as? [String: Any])
        XCTAssertEqual(obj["to"] as? [String], ["+16475550123"])
    }

    func testFakeTextsFromAnyone() throws {
        let store = try MessageStore.inMemory()
        let json = try Data(contentsOf: fixture)
        try SampleChats.install(json: json, store: store, mine: "+16475550123")
        // Someone already there, a group member, and someone new.
        try SampleChats.receive(text: "you up?", from: "Jordan Reyes", json: json, store: store, mine: "+16475550123")
        try SampleChats.receive(text: "standup's cancelled", from: "Dan Kim", chat: "Work crew", json: json, store: store, mine: "+16475550123")
        try SampleChats.receive(text: "hi it's rosa", from: "Rosa Diaz", json: json, store: store, mine: "+16475550123")
        let chats = try store.conversations()
        let jordan = try XCTUnwrap(chats.first { $0.name == "Jordan Reyes" })
        XCTAssertEqual(try store.messages(conversationID: jordan.id, limit: 1).first?.text, "you up?")
        let work = try XCTUnwrap(chats.first { $0.name == "Work crew" })
        XCTAssertEqual(try store.messages(conversationID: work.id, limit: 1).first?.senderName, "Dan Kim")
        XCTAssertEqual(work.participants.count, 3, "a member's text doesn't add a member")
        let rosa = try XCTUnwrap(chats.first { $0.name == "Rosa Diaz" })
        XCTAssertTrue(rosa.id.hasPrefix(SampleChats.prefix))
        XCTAssertEqual(rosa.participants.map(\.handle), ["+16475550123"])
    }

    func testScenarioTenPeopleTextYou() throws {
        let store = try MessageStore.inMemory()
        let json = try Data(contentsOf: fixture)
        try SampleChats.install(json: json, store: store, mine: "+16475550123")
        let before = try store.stats().messages
        let steps = try SampleChats.scenario(json: json)
        XCTAssertGreaterThanOrEqual(Set(steps.map { $0.message["from"] as? String }).count, 10)
        for s in steps { try SampleChats.deliver([s.message], json: json, store: store, mine: "+16475550123") }
        XCTAssertEqual(try store.stats().messages, before + steps.count)
        XCTAssertNotNil(try store.conversations().first { $0.name == "Leah Park" })
        // Every chat can still be texted: no member without a number.
        XCTAssertFalse(try store.conversations().flatMap(\.participants).contains { $0.handle == nil })
        // All at once gives the same texts, in order.
        let again = try MessageStore.inMemory()
        try SampleChats.install(json: json, store: again, mine: "+16475550123")
        try SampleChats.deliver(steps.map(\.message), json: json, store: again, mine: "+16475550123")
        let mom = try XCTUnwrap(again.conversations().first { $0.name == "Mom" })
        XCTAssertEqual(try again.messages(conversationID: mom.id, limit: 1).first?.text, "call me back when you can")
    }

    func testSimulatedTextsArriveOnceAndSamplesComeOutCleanly() throws {
        let store = try MessageStore.inMemory()
        let real = IncomingMessage(guid: "r1", conversationID: "c", isFromMe: false, text: "hi", date: Date().addingTimeInterval(-86_400))
        try store.importMessages([real], source: "shortcut")
        let json = try Data(contentsOf: fixture)
        try SampleChats.install(json: json, store: store, mine: "+16475550123")
        let added = try SampleChats.simulateNewTexts(json: json, store: store, mine: "+16475550123")
        XCTAssertEqual(added.inserted, 3, "Mom twice, Priya once")
        XCTAssertNotNil(try store.conversations().first { $0.name == "Priya Shah" })
        XCTAssertEqual(try XCTUnwrap(store.syncCursor()).timeIntervalSince1970, real.date.timeIntervalSince1970, accuracy: 0.001,
                       "made-up messages never make the sync skip real ones")
        try SampleChats.remove(store: store)
        XCTAssertEqual(try store.conversations().map(\.id), ["c"])
        XCTAssertEqual(try store.stats().messages, 1)
    }

    func testSampleChatsLendTheirVoicesUntilTheyGo() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages(["lol ok", "omw", "see u soon"].enumerated().map {
            IncomingMessage(guid: "s\($0)", conversationID: "sam", conversationName: "Sam", isFromMe: true, text: $1, date: Date())
        } + [IncomingMessage(guid: "b", conversationID: "boss", conversationName: "Boss", senderName: "Boss", isFromMe: false,
                             text: "Thanks.", date: Date())], source: "test")
        try Register.setReferences(casual: "sam", professional: nil, store: store)
        try Register.setGuide("sam's guide", for: .casual, from: "sam", store: store)

        try SampleChats.install(json: Data(contentsOf: fixture), store: store, mine: "+16475550123")
        let picks = try SampleChats.useVoices(store: store)
        let casual = try XCTUnwrap(Register.reference(.casual, store: store)), pro = try XCTUnwrap(Register.reference(.professional, store: store))
        XCTAssertTrue(casual.id.hasPrefix(SampleChats.prefix) && pro.id.hasPrefix(SampleChats.prefix))
        XCTAssertEqual([casual.id, pro.id], [picks.casual?.id, picks.professional?.id])
        XCTAssertNotEqual(casual.id, pro.id)
        XCTAssertNil(Register.guide(.casual, store: store), "sam's guide isn't for the sample chat")
        try Register.setGuide("sample guide", for: .casual, from: casual.id, store: store)
        try SampleChats.useVoices(store: store)  // again: sam stays the one kept aside

        // The user picks a real chat by hand while the samples are in: that pick stays.
        try Register.setReferences(casual: casual.id, professional: "boss", store: store)
        try SampleChats.remove(store: store)
        XCTAssertEqual(Register.reference(.casual, store: store)?.id, "sam")
        XCTAssertEqual(Register.guide(.casual, store: store), "sam's guide")
        XCTAssertEqual(Register.label("sam", store: store), .casual)
        XCTAssertNil(Register.label(casual.id, store: store))
        XCTAssertEqual(Register.reference(.professional, store: store)?.id, "boss")
    }
}
