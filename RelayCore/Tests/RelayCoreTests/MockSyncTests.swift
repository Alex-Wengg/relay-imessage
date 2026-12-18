import XCTest
@testable import RelayCore

/// Replays Fixtures/mock_payloads.json, made-up syncs in the exact shape the Shortcut
/// sends on iOS 27.3, through the same code a real sync runs.
final class MockSyncTests: XCTestCase {
    var file: MockPayloads.File!
    var store: MessageStore!
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    /// The mock payloads were made with the Shortcut looking up members for 15 chats.
    let cap = 15

    override func setUpWithError() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/mock_payloads.json").standardized
        file = try MockPayloads.load(Data(contentsOf: url))
        store = try MessageStore.inMemory()
    }

    /// What ImportMessagesIntent does with one run's text.
    @discardableResult
    func sync(_ messages: [[String: Any]], at time: Date) throws -> (ImportResult, ImportPayload.Parsed) {
        var w = try ShortcutBridge.nextWindow(store: store, now: time)
        if w.kind == "first" { w.chats = cap; try ShortcutBridge.save(w, "sync.window", store) }
        let parsed = ImportPayload.parse([MockPayloads.render(messages, now: time)], ownerNames: [file.ownerName, file.ownerNumber])
        let kept = try ShortcutBridge.messagesToKeep(parsed.messages, store: store)
        let result = try store.importMessages(kept, rejected: parsed.rejected.count, source: "shortcut")
        try ShortcutBridge.finishImport(store: store)
        return (result, parsed)
    }

    /// The mock chats plus what a real first sync also brings and nobody would text: a
    /// group with no name, texts to yourself, and older chats past the 15 the Shortcut
    /// looks up members for (so they come with none).
    var firstImport: [[String: Any]] {
        func m(_ chat: String, _ from: String, _ text: String, _ minutes: Double, _ members: Any = "") -> [String: Any] {
            ["text": text, "from": from, "chatId": "", "chatName": chat, "minutes_ago": minutes, "members": members]
        }
        // Thirteen mock chats, to leave room for the extras in the 15.
        let thirteen: Set = ["Jordan Reyes", "Mom", "Work crew", "Dana Whitfield", "Rachel Torres", "Sam Lee", "Sam Ortiz",
                             "+1 (416) 555-0142", "José 🌮", "Grandpa Joe", "Morgan Ellis", "Jonathan Smith", "Tia Brooks"]
        let mock = file.firstImport.filter { thirteen.contains($0["chatName"] as? String ?? "") }
        let withMembers = Set(mock.filter { ($0["members"] as? [Any])?.isEmpty == false }.compactMap { $0["chatName"] as? String })
        // The 15: the mock chats, the nameless group and your own number.
        precondition(withMembers.count == cap - 2)
        var extra = [
            m("", "Ana", "who's driving saturday", 5000),
            m("", "", "i can", 4990, [["name": "Ana", "phones": "+15550100081", "emails": ""],
                                      ["name": "Leo Martin", "phones": "+15550100082", "emails": ""]]),
            m("+1 (555) 010-0000", "", "reminder: dentist 3pm wed", 6000, [["name": "No Name", "phones": file.ownerNumber, "emails": ""]]),
        ]
        for i in 1...3 { extra.append(m("Old Friend \(i)", "Old Friend \(i)", "long time no see", 40_000 + Double(i) * 100)) }
        return mock + extra
    }

    func chat(_ name: String) throws -> Conversation {
        try XCTUnwrap(store.conversations().first { $0.name == name }, "no chat named \(name)")
    }

    func testFirstImport() throws {
        let (result, parsed) = try sync(firstImport, at: now)

        // The group with no name can't be told apart from other chats: rejected, not merged.
        XCTAssertEqual(parsed.rejected.count, 2)
        // The Shortcut looked up members for the 15 newest chats, the nameless group among
        // them: the other 14 are kept, every text of theirs, each with a number.
        let chats = try store.conversations()
        XCTAssertEqual(chats.count, cap - 1)
        for c in chats {
            XCTAssertFalse(c.participants.compactMap(\.handle).isEmpty, "\(c.name) has no number")
        }
        XCTAssertNil(chats.first { $0.name == "Old Friend 1" }, "older than the 15 the Shortcut looked up")
        XCTAssertEqual(result.inserted, try store.stats().messages)

        // Your own texts: from is empty.
        let mom = try chat("Mom")
        let momMessages = try store.messages(conversationID: mom.id, limit: 50)
        XCTAssertEqual(momMessages.count, 11, "every text the read brought in")
        XCTAssertTrue(momMessages.contains { $0.isFromMe } && momMessages.contains { !$0.isFromMe })
        XCTAssertTrue(try store.messages(conversationID: chat("+1 (555) 010-0000").id, limit: 5).allSatisfy(\.isFromMe))

        // Groups, an unsaved number, two numbers for one person, an email-only contact.
        let work = try chat("Work crew")
        XCTAssertTrue(work.isGroup)
        XCTAssertEqual(Set(work.participants.compactMap(\.name)), ["Priya Shah", "Dan Kim", "Leo Martin"])
        XCTAssertFalse(try chat("Mom").isGroup)
        // Someone not in Contacts: the sender (their number, written out) is the member, not a second person.
        XCTAssertEqual(try chat("+1 (416) 555-0142").participants.map(\.handle), ["+14165550142"])
        XCTAssertEqual(try chat("Grandpa Joe").participants.first?.handle, "+15550100051", "the first of two numbers")
        XCTAssertEqual(try chat("Dana Whitfield").participants.first?.handle, "dana@example.com")

        // Text comes through exactly: emoji, quotes, new lines, a backslash.
        let jose = try store.messages(conversationID: chat("José 🌮").id, limit: 5).map(\.text)
        XCTAssertTrue(jose.contains("he said \"bring salsa\"\nand chips \\ whatever"))
    }

    func testTheSameMessagesReadAgainAreDuplicates() throws {
        let (first, _) = try sync(firstImport, at: now)
        // A rerun of the first sync reads the same messages a little later.
        _ = try store.setState("sync.window", nil)
        let again = ImportPayload.parse([MockPayloads.render(firstImport, now: now)], ownerNames: [file.ownerName])
        let result = try store.importMessages(again.messages, source: "shortcut")
        XCTAssertEqual(result.inserted, again.messages.count - first.inserted, "only the chats past the cap are new")
        XCTAssertEqual(result.duplicates, first.inserted)
    }

    func testLaterSyncs() throws {
        try sync(firstImport, at: now)
        let before = try store.stats().messages

        // Mom texts twice, Nora (new) texts once, and the overlap re-reads three.
        let later = now.addingTimeInterval(file.laterSyncs[0].atMinutes * 60)
        let (result, _) = try sync(file.laterSyncs[0].messages, at: later)
        XCTAssertEqual(result.duplicates, 3)
        XCTAssertEqual(result.inserted, 3)
        XCTAssertEqual(try store.stats().messages, before + 3)
        XCTAssertEqual(try store.messages(conversationID: chat("Mom").id, limit: 1).first?.text, "dad is making ribs")
        let nora = try chat("Nora Kim")
        XCTAssertEqual(nora.participants.first?.handle, "+15550100201", "a new person comes with a number")

        // Renamed in Contacts: a new display name, but the same number, so the same chat.
        let sam = try chat("Sam Lee")
        try sync(file.laterSyncs[1].messages, at: now.addingTimeInterval(file.laterSyncs[1].atMinutes * 60))
        XCTAssertEqual(try chat("Samuel Lee").id, sam.id)
        XCTAssertFalse(try store.conversations().contains { $0.name == "Sam Lee" })
        XCTAssertEqual(try store.messages(conversationID: sam.id, limit: 1).first?.text, "still on for coffee thursday?")
    }

    func testATextRelaySentIsStoredOnceWhenItSyncsBack() throws {
        try sync(firstImport, at: now)
        let mom = try chat("Mom")
        let item = try store.enqueue(conversationID: mom.id, text: "running 10 late", now: now)
        try store.markSent(outboxID: item.id, messageGUID: nil, at: now)
        let count = try store.messages(conversationID: mom.id, limit: 50).count

        let echo: [[String: Any]] = [["text": "running 10 late", "minutes_ago": -0.1, "from": "", "chatId": "", "chatName": "Mom", "members": ""]]
        let (result, _) = try sync(echo, at: now.addingTimeInterval(30))
        XCTAssertEqual(result.reconciled, 1)
        XCTAssertEqual(try store.messages(conversationID: mom.id, limit: 50).count, count, "not stored twice")
    }
}
