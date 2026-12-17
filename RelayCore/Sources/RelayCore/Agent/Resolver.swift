import Foundation

/// Works out which conversation a request means ("tell mom…", "reply to sam", "the work
/// chat") on the device, with no model call: names, participants, aliases, relationship
/// words, group words and one-letter typos. The agent puts the winner's chat straight
/// into the first prompt, so the common case needs a single model call.
public struct Resolver {
    public struct Candidate: Sendable {
        public let conversation: Conversation
        public let score: Double
        public let reasons: [String]
        public var reason: String { reasons.joined(separator: ", ") }
    }

    public struct Resolution: Sendable {
        public let candidates: [Candidate]
        /// True when the top candidate clearly beats the rest.
        public let confident: Bool
        public var top: Candidate? { candidates.first }
    }

    /// Minimum score for a confident match, and how far ahead of the second it must be.
    public static let confidentScore: Double = 3
    public static let confidentMargin: Double = 2

    static let stopwords: Set<String> = [
        "to", "the", "a", "an", "my", "i", "im", "me", "you", "u", "and", "or", "for", "of", "in", "on", "at",
        "is", "it", "if", "that", "this", "him", "her", "them", "with", "be", "we", "our", "your", "ur",
        // Command words: "let dana know", "tell sam", "ask the team", "reply to"
        "tell", "ask", "let", "know", "say", "send", "text", "reply", "message", "msg", "respond",
    ]

    static let relationshipFamilies: [[String]] = [
        ["mom", "mum", "mother", "mommy", "mama", "momma"],
        ["dad", "father", "daddy", "papa", "pops"],
        ["bro", "brother"],
        ["sis", "sister"],
        ["grandma", "nana", "granny", "grandmother"],
        ["grandpa", "grandfather", "gramps"],
        ["wife", "wifey"],
        ["husband", "hubby"],
    ]

    /// Common English nicknames, each with the names it's short for: "johnny" finds
    /// Jonathan Smith with nothing saved. Words that are also ordinary words ("will",
    /// "bill", "pat", "rob") are left out, so "i will be late" doesn't find William.
    static let nicknameFamilies: [[String]] = [
        ["john", "jon", "johnny", "jonny", "jonathan", "jack"], ["michael", "mike", "mikey", "mick"],
        ["robert", "robbie", "bob", "bobby"], ["william", "liam", "billy", "willy"], ["james", "jim", "jimmy", "jamie"],
        ["richard", "rick", "ricky"], ["thomas", "tom", "tommy"], ["christopher", "chris", "topher"],
        ["christina", "christine", "chris", "chrissy", "tina"], ["daniel", "dan", "danny"], ["danielle", "dani"],
        ["david", "dave", "davey"], ["joseph", "joe", "joey"], ["joshua", "josh"], ["matthew", "matt", "matty"],
        ["nicholas", "nick", "nicky"], ["nicole", "nikki"], ["anthony", "tony"], ["andrew", "andy", "drew"],
        ["benjamin", "ben", "benny", "benji"], ["samuel", "sam", "sammy"], ["samantha", "sam", "sammy"],
        ["alexander", "alex", "xander"], ["alexandra", "alex", "lexi"], ["alexis", "alex", "lexi"],
        ["elizabeth", "liz", "lizzie", "beth", "eliza", "libby"], ["katherine", "kate", "katie", "kathy", "kat"],
        ["catherine", "kate", "katie", "cathy", "cat"], ["jennifer", "jen", "jenny"], ["jessica", "jess", "jessie"],
        ["margaret", "maggie", "meg", "peggy"], ["rebecca", "becca", "becky"], ["stephen", "steve", "stevie"],
        ["steven", "steve", "stevie"], ["timothy", "tim", "timmy"], ["edward", "eddie", "ted", "teddy"],
        ["theodore", "theo", "ted", "teddy"], ["charles", "charlie", "chuck"], ["gregory", "greg"],
        ["jeffrey", "jeff"], ["kenneth", "kenny"], ["zachary", "zach", "zack"], ["jacob", "jake"],
        ["nathan", "nate"], ["nathaniel", "nate"], ["patrick", "paddy"], ["patricia", "patty", "trish"],
        ["victoria", "vicky", "tori"], ["abigail", "abby"], ["isabella", "izzy", "bella"], ["isabel", "izzy"],
        ["gabriel", "gabe"], ["gabriella", "gabby"], ["gabrielle", "gabby"], ["deborah", "deb", "debbie"],
        ["susan", "suzy"], ["olivia", "liv"], ["natalie", "nat"], ["natasha", "nat", "tasha"],
        ["madison", "maddie"], ["madeline", "maddie"], ["emily", "emmy"], ["kimberly", "kim"],
        ["leonard", "leo", "lenny"], ["lawrence", "larry"], ["ronald", "ronnie"], ["douglas", "doug"],
        ["francesca", "frankie"], ["franklin", "frankie"], ["josephine", "josie"], ["jonah", "jon"],
    ]

    /// True when one name is a nickname of the other ("johnny" and "jonathan").
    static func sameName(_ a: String, _ b: String) -> Bool {
        a != b && nicknameFamilies.contains { $0.contains(a) && $0.contains(b) }
    }

    /// "Reply to that", "respond to this guy", "let them know…", "tell her yes", "what did
    /// he say": the request points at someone without naming them. Relay takes it to mean
    /// the text that came in last, the one you just saw.
    public static func pointsAtLatest(_ request: String) -> Bool {
        let t = tokens(request)
        let pointers: Set<String> = ["that", "this", "them", "him", "her", "it", "they", "last", "latest", "newest"]
        if isQuestion(request) { return !t.filter(["he", "she", "they", "him", "her", "them"].contains).isEmpty }
        let verbs: Set<String> = ["reply", "respond", "answer", "tell", "let", "text", "message", "msg", "ask", "write"]
        guard let v = t.firstIndex(where: verbs.contains) else { return false }
        let skip: Set<String> = ["back", "to", "the", "for", "me"]
        guard let next = t[(v + 1)...].first(where: { !skip.contains($0) }) else { return true }  // "reply for me"
        return pointers.contains(next)
    }

    static let groupWords: Set<String> = [
        "group", "gc", "groupchat", "chat", "team", "crew", "squad", "everyone", "everybody", "guys", "fam", "family",
    ]

    public let conversations: [Conversation]
    public let aliases: [String: String]

    public init(conversations: [Conversation], aliases: [String: String] = [:]) {
        self.conversations = conversations
        self.aliases = aliases
    }

    public func resolve(_ request: String, limit: Int = 5) -> Resolution {
        let reqTokens = Self.tokens(request)
        let reqSet = Set(reqTokens)
        let content = reqSet.subtracting(Self.stopwords)
        let groupIntent = !reqSet.isDisjoint(with: Self.groupWords)
        let groups = conversations.filter(\.isGroup)
        let byRecency = conversations.sorted { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) }
        let recencyRank = Dictionary(uniqueKeysWithValues: byRecency.enumerated().map { ($1.id, $0) })

        var scored: [Candidate] = []
        for conv in conversations {
            var score = 0.0
            var reasons: [String] = []

            // Aliases the user saved: "mom" -> this chat, "work chat" -> that group.
            var aliasTokens = Set<String>()
            for (alias, id) in aliases where id == conv.id {
                let a = Self.tokens(alias)
                aliasTokens.formUnion(a)
                if !a.isEmpty, Self.contains(reqTokens, sequence: a) {
                    score += 10
                    reasons.append("alias '\(alias)'")
                }
            }

            // A 1:1 chat's participants are the person it's named after; a group's members
            // only weakly identify the group ("tell mom" means Mom's chat, not the family group).
            let participantLists = conv.participants.compactMap { $0.name.map(Self.tokens) }
            let nameLists = [Self.tokens(conv.name)] + (conv.isGroup ? [] : participantLists)
            let nameTokens = Set(nameLists.flatMap { $0 }).subtracting(Self.stopwords)
            let memberTokens = conv.isGroup ? Set(participantLists.flatMap { $0 }).subtracting(Self.stopwords) : []

            for t in content.sorted() {
                if nameTokens.contains(t) {
                    score += 4
                    reasons.append("name '\(t)'")
                } else if let n = nameTokens.first(where: { Self.sameName(t, $0) }) {
                    score += 3.5
                    reasons.append("nickname of '\(n)'")
                } else if t.count >= 4, let n = nameTokens.first(where: { $0.count >= 4 && Self.osaDistance(t, $0) == 1 && !Self.isInflection(t, $0) }) {
                    score += 3
                    reasons.append("close to '\(n)'")
                } else if memberTokens.contains(t) {
                    score += 1
                    reasons.append("member '\(t)'")
                }
            }
            for list in nameLists where list.count >= 2 && list.allSatisfy(reqSet.contains) {
                score += 2
                reasons.append("full name")
                break
            }
            for family in Self.relationshipFamilies where !reqSet.isDisjoint(with: family) {
                if !nameTokens.union(aliasTokens).isDisjoint(with: family) {
                    score += 8
                    reasons.append("relationship '\(family[0])'")
                }
            }
            if groupIntent {
                if conv.isGroup {
                    score += groups.count == 1 ? 3 : 2
                    reasons.append("group chat")
                } else if score > 0 {
                    score -= 1
                }
            }
            guard score > 0 else { continue }
            // Break ties toward the chat you talked in most recently.
            let rank = Double(recencyRank[conv.id] ?? conversations.count)
            score += 0.3 * (1 - rank / Double(max(conversations.count, 1)))
            scored.append(Candidate(conversation: conv, score: score, reasons: reasons))
        }
        scored.sort { $0.score > $1.score }
        let top = scored.first
        let second = scored.dropFirst().first
        var confident = top.map { $0.score >= Self.confidentScore && (second == nil || $0.score - second!.score >= Self.confidentMargin) } ?? false
        // The word after the verb names who it's for ("tell tia brunch is still on"): if it
        // doesn't fit the winner, the winner matched on the message itself ("brunch"), so
        // it isn't a clear match.
        if let who = Self.recipientWord(reqTokens) {
            if confident, let top, !fits(who, top.conversation) { confident = false }
            // …and when it fits just one of the strong matches, that's the one, whatever
            // else the message mentions ("tell jordan the brunch club is in").
            let fitting = scored.filter { $0.score >= Self.confidentScore && fits(who, $0.conversation) }
            if !confident, fitting.count == 1, let pick = fitting.first {
                scored.removeAll { $0.conversation.id == pick.conversation.id }
                scored.insert(pick, at: 0)
                confident = true
            }
        }
        return Resolution(candidates: Array(scored.prefix(limit)), confident: confident)
    }

    /// The word right after the command verb, where the person or chat is named: "tia" in
    /// "tell tia brunch is still on", "work" in "ask the work chat…". Nil when there's no
    /// verb, or the word points instead of naming ("that", "them").
    static func recipientWord(_ tokens: [String]) -> String? {
        let verbs: Set<String> = ["tell", "text", "ask", "reply", "respond", "message", "msg", "let", "answer", "write"]
        let skip: Set<String> = ["to", "the", "my", "back", "our"]
        guard let v = tokens.firstIndex(where: verbs.contains),
              let who = tokens[(v + 1)...].first(where: { !skip.contains($0) }) else { return nil }
        let pointers: Set<String> = ["that", "this", "them", "him", "her", "it", "they", "last", "latest", "newest", "me", "everyone", "everybody"]
        return pointers.contains(who) ? nil : who
    }

    /// Two or more 1:1 chats the request's name fits equally ("reply to sam" with Sam Lee
    /// and Sam Ortiz), when that tie is why the match isn't confident. Empty otherwise.
    public func samePerson(_ resolution: Resolution, request: String) -> [Conversation] {
        guard !resolution.confident, let top = resolution.top, top.score >= Self.confidentScore,
              let who = Self.recipientWord(Self.tokens(request)) else { return [] }
        let tied = resolution.candidates.filter { top.score - $0.score < Self.confidentMargin }.map(\.conversation)
        guard tied.count >= 2, tied.allSatisfy({ !$0.isGroup && fits(who, $0) }) else { return [] }
        return tied
    }

    /// "Reply to sam", "text sam back", "answer jordan": an answer to their last text.
    /// What a request is, from its words alone (the glasses have no mode switch): a reply
    /// to a text that came in ("reply to that", "respond to sam", "let them know…"), a new
    /// text the user starts ("tell mom I'm running late"), or a question about a chat.
    public static func kind(_ request: String) -> RequestKind {
        if isQuestion(request) { return .question }
        return isReply(request) || pointsAtLatest(request) ? .reply : .start
    }

    /// Whether a request says what to write, beyond who it's for: "reply to jordan" and
    /// "respond to this guy" don't; "reply to jordan say 11 works" does.
    func hasContent(_ request: String, for conv: Conversation) -> Bool {
        let empty: Set<String> = [
            "reply", "respond", "answer", "back", "text", "texts", "message", "msg", "write", "send", "tell", "let", "know",
            "to", "the", "a", "an", "for", "me", "my", "please", "pls", "hey", "ai", "relay", "can", "you", "u", "just",
            "that", "this", "him", "her", "them", "it", "they", "guy", "dude", "person", "one", "last", "latest", "newest",
            "group", "chat", "gc", "groupchat",
        ]
        return Self.tokens(request).contains { !empty.contains($0) && !fits($0, conv) }
    }

    public static func isReply(_ request: String) -> Bool {
        !Set(tokens(request)).isDisjoint(with: ["reply", "respond", "answer", "back"])
    }

    /// Whether the word names this chat: its name or a nickname of it, one letter off, an
    /// alias, a relationship ("mother" for Mom), a group word for a group, or a group member.
    func fits(_ word: String, _ conv: Conversation) -> Bool {
        let names = Set(([Self.tokens(conv.name)] + conv.participants.compactMap { $0.name.map(Self.tokens) }).flatMap { $0 })
        let aliasWords = Set(aliases.filter { $0.value == conv.id }.keys.flatMap(Self.tokens))
        if names.contains(word) || aliasWords.contains(word) { return true }
        if names.contains(where: { Self.sameName(word, $0) }) { return true }
        if word.count >= 4, names.contains(where: { $0.count >= 4 && Self.osaDistance(word, $0) == 1 }) { return true }
        if Self.relationshipFamilies.contains(where: { $0.contains(word) && !names.union(aliasWords).isDisjoint(with: $0) }) { return true }
        return conv.isGroup && Self.groupWords.contains(word)
    }

    // MARK: Text helpers

    /// Lowercased, accent-folded words, with possessives ("Sam's") and apostrophes removed.
    /// A question about the chats ("what did mom say", "did sam reply?") rather than a
    /// request to text someone ("tell mom…", "can you ask sam…"). Checked in code, so a
    /// question never sends a text, whatever the model does.
    public static func isQuestion(_ request: String) -> Bool {
        let fillers: Set<String> = ["hey", "ok", "okay", "so", "um", "uh", "please", "pls", "can", "could", "would", "will", "you", "u", "quick"]
        let sendVerbs: Set<String> = ["tell", "text", "ask", "reply", "respond", "send", "let", "message", "msg", "say",
                                      "answer", "write", "remind", "invite", "wish", "thank", "congratulate"]
        let questionWords: Set<String> = ["what", "whats", "when", "whens", "did", "didnt", "has", "hasnt", "have", "havent",
                                          "who", "whos", "where", "wheres", "why", "how", "hows", "does", "do", "is", "isnt",
                                          "was", "were", "are", "any", "anything", "which", "summarize", "summarise", "read", "show"]
        let words = request.lowercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
            .split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard let first = words.first(where: { !fillers.contains($0) }) else { return false }
        if sendVerbs.contains(first) { return false }
        return questionWords.contains(first) || request.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
    }

    public static func tokens(_ s: String) -> [String] {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return folded.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).compactMap { raw in
            var t = String(raw)
            if t.hasSuffix("'s") { t.removeLast(2) }
            t.removeAll { $0 == "'" }
            return t.isEmpty ? nil : t
        }
    }

    static func contains(_ tokens: [String], sequence: [String]) -> Bool {
        guard sequence.count <= tokens.count else { return false }
        for i in 0...(tokens.count - sequence.count) where Array(tokens[i..<(i + sequence.count)]) == sequence {
            return true
        }
        return false
    }

    /// Edit distance counting a swap of two neighbouring letters as one edit ("jhon" -> "john").
    /// The group members a request names, when it names neither the group itself nor any
    /// group word: "let dan know…" with Dan only in "Work crew". Sending that to the group
    /// would post a private message to everyone, so the agent asks first.
    public static func membersNamedWithoutGroup(_ request: String, in conv: Conversation, aliases: [String: String] = [:]) -> [String] {
        guard conv.isGroup else { return [] }
        let req = Set(tokens(request))
        if !req.isDisjoint(with: groupWords) { return [] }
        let groupName = Set(tokens(conv.name)).subtracting(stopwords)
        if !req.isDisjoint(with: groupName) { return [] }
        for (alias, id) in aliases where id == conv.id && contains(tokens(request), sequence: tokens(alias)) { return [] }
        return conv.participants.compactMap { p in
            guard let name = p.name else { return nil }
            return req.isDisjoint(with: Set(tokens(name)).subtracting(stopwords)) ? nil : name
        }
    }

    /// "works" vs "work": an ordinary word ending, not a typo of a name.
    static func isInflection(_ a: String, _ b: String) -> Bool {
        let (long, short) = a.count > b.count ? (a, b) : (b, a)
        guard long.hasPrefix(short) else { return false }
        return ["s", "es", "ed", "d", "ing", "y"].contains(String(long.dropFirst(short.count)))
    }

    public static func osaDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
            }
        }
        return d[a.count][b.count]
    }
}
