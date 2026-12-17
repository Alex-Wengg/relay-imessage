import Foundation

/// Made-up chats for trying Relay on the phone without texting anyone: the mock syncs
/// in Fixtures/mock_payloads.json, run through the same parsing and import as a real
/// sync, with every number replaced by one of the user's own. Their IDs start with
/// "sample:", so they never move the sync cursor and come out cleanly.
public enum SampleChats {
    public static let prefix = "sample:"

    /// Adds the sample chats. Emails go to `second` when given (another address of
    /// yours), everything else to `mine`. Returns how many chats were added.
    @discardableResult
    public static func install(json: Data, store: MessageStore, mine: String, second: String? = nil, now: Date = Date()) throws -> Int {
        let file = try MockPayloads.load(json)
        // The Shortcut looks up members for the newest chats only; here every chat gets
        // one (its own name, your number), so all of them can be texted.
        var messages = file.firstImport
        let withMembers = Set(messages.filter { ($0["members"] as? [Any])?.isEmpty == false }.compactMap { $0["chatName"] as? String })
        var added = Set<String>()
        for i in messages.indices {
            guard let chat = messages[i]["chatName"] as? String, !chat.isEmpty, !withMembers.contains(chat),
                  added.insert(chat).inserted else { continue }
            messages[i]["members"] = [["name": chat, "phones": mine, "emails": ""]]
        }
        let text = MockPayloads.render(messages, now: now, mapHandle: map(mine: mine, second: second))
        let msgs = parse(text, file: file, mine: mine)
        try store.importMessages(msgs, source: "sample")
        return Set(msgs.map(\.conversationID)).count
    }

    /// New texts in the sample chats, as the next sync would bring them: Mom texts
    /// twice and someone new (Priya) texts for the first time.
    @discardableResult
    public static func simulateNewTexts(json: Data, store: MessageStore, mine: String, second: String? = nil, now: Date = Date()) throws -> ImportResult {
        let file = try MockPayloads.load(json)
        guard let batch = file.laterSyncs.first else { return ImportResult() }
        // Only what's new in that sync; the messages it reads again are already here.
        let fresh = batch.messages.filter { (($0["minutes_ago"] as? NSNumber)?.doubleValue ?? 0) < batch.atMinutes }
        let text = MockPayloads.render(fresh, now: now, mapHandle: map(mine: mine, second: second))
        return try store.importMessages(parse(text, file: file, mine: mine), source: "sample")
    }

    /// A made-up text arriving now, from `sender` in the sample chat named `chat`, or in a
    /// 1:1 chat with `sender` (new if there's none yet) when `chat` is nil.
    @discardableResult
    public static func receive(text: String, from sender: String, chat: String? = nil, json: Data, store: MessageStore,
                               mine: String, now: Date = Date()) throws -> ImportResult {
        let name = (chat ?? sender).trimmingCharacters(in: .whitespaces)
        let isNew = try store.conversation(id: prefix + "name:" + name) == nil
        let msg: [String: Any] = ["text": text, "from": sender.trimmingCharacters(in: .whitespaces), "chatId": "", "chatName": name,
                                  "minutes_ago": 0, "members": isNew ? [["name": sender, "phones": mine, "emails": ""]] : ""]
        return try deliver([msg], json: json, store: store, mine: mine, now: now)
    }

    /// The scenario's texts (see Fixtures/mock_payloads.json), in order, with when each arrives.
    public static func scenario(json: Data) throws -> [(delay: Double, message: [String: Any])] {
        try MockPayloads.load(json).scenario.messages
            .map { ((($0["delay_s"] as? NSNumber)?.doubleValue ?? 0), $0) }
            .sorted { $0.0 < $1.0 }
    }

    /// Texts arriving now, through the same parsing and import as a sync. Several at once
    /// keep their order, a second apart.
    @discardableResult
    public static func deliver(_ messages: [[String: Any]], json: Data, store: MessageStore, mine: String, second: String? = nil,
                               now: Date = Date()) throws -> ImportResult {
        let file = try MockPayloads.load(json)
        let n = messages.count
        let timed = messages.enumerated().map { i, m -> [String: Any] in
            var m = m
            m["minutes_ago"] = Double(n - 1 - i) / 60
            return m
        }
        let text = MockPayloads.render(timed, now: now, mapHandle: map(mine: mine, second: second))
        return try store.importMessages(parse(text, file: file, mine: mine), source: "sample")
    }

    public static func remove(store: MessageStore) throws {
        try store.removeConversations(prefix: prefix)
        try restoreVoices(store: store)
    }

    /// While the sample chats are in, the voice picks are two of them (Relay's guess among
    /// them), so both voices can be tried on made-up chats. The user's own picks and
    /// guides are kept aside, and come back when the samples go.
    @discardableResult
    public static func useVoices(store: MessageStore, knows: (String) -> Bool = { _ in true }) throws
        -> (casual: Conversation?, professional: Conversation?) {
        let picks = Register.guess(store: store, knows: knows, samples: true)
        for r in Register.allCases where try store.state(savedKey(r)) == nil {
            let ref = try store.state(Register.referenceKey(r))
            guard ref?.hasPrefix(prefix) != true else { continue }
            try store.setState(savedKey(r), ref ?? "")
            try store.setState(savedKey(r) + ".guide", try store.state(Register.guideKey(r)))
            try store.setState(savedKey(r) + ".guide.from", try store.state(Register.guideSourceKey(r)))
        }
        try Register.setReferences(casual: picks.casual?.id, professional: picks.professional?.id, store: store)
        return picks
    }

    static func savedKey(_ r: Register) -> String { "sample.saved.voice.\(r.rawValue)" }

    /// Each pick that's still a sample chat goes back to the user's own, with its guide.
    static func restoreVoices(store: MessageStore) throws {
        var refs: [Register: String?] = [:]
        for r in Register.allCases {
            let now = try store.state(Register.referenceKey(r))
            let saved = try store.state(savedKey(r))
            refs[r] = now?.hasPrefix(prefix) == true ? saved?.nonEmpty : now
            if now?.hasPrefix(prefix) == true, saved != nil {
                try Register.setGuide(store.state(savedKey(r) + ".guide"), for: r, from: store.state(savedKey(r) + ".guide.from"), store: store)
            }
            for suffix in ["", ".guide", ".guide.from"] { try store.setState(savedKey(r) + suffix, nil) }
        }
        try Register.setReferences(casual: refs[.casual] ?? nil, professional: refs[.professional] ?? nil, store: store)
    }

    static func map(mine: String, second: String?) -> (String) -> String {
        let second = second?.trimmingCharacters(in: .whitespaces).nonEmpty
        return { $0.contains("@") ? (second ?? mine) : mine }
    }

    static func parse(_ text: String, file: MockPayloads.File, mine: String) -> [IncomingMessage] {
        // Every member now has your number, and the parser rightly merges people who share
        // one: put each group's made-up members back, so it stays a group.
        var groups: [String: [String]] = [:]
        for m in file.firstImport + file.laterSyncs.flatMap(\.messages) {
            if let people = m["members"] as? [[String: String]], people.count > 1, let chat = m["chatName"] as? String {
                groups[chat] = people.compactMap { $0["name"] }
            }
        }
        return ImportPayload.parse([text], ownerNames: [file.ownerName]).messages.map { m in
            var m = m
            // A sender shown as a number (someone not in Contacts, a short code) has had
            // that number swapped for yours too: say so, so it isn't taken for a second person.
            if let s = m.senderName, MessageStore.handleKey(s) != nil { m.senderHandle = mine }
            if let names = groups[m.conversationName ?? ""], !m.participants.isEmpty {
                m.participants = names.map { Participant(name: $0, handle: mine) }
                m.isGroup = true
            }
            m.guid = prefix + m.guid
            m.conversationID = prefix + m.conversationID
            return m
        }
    }
}
