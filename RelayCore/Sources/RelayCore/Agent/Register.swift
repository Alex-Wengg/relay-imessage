import Foundation

/// Casual or professional. Mom and friends forgive a "yea" or one emoji too many; a
/// recruiter doesn't. So Relay sends casual texts right away, and writes professional
/// ones with care, as a draft for the user to approve.
public enum Register: String, Sendable, CaseIterable {
    case casual, professional

    // MARK: Scoring

    static let slang: Set<String> = [
        "yea", "ya", "yeh", "u", "ur", "tmrw", "tmr", "lol", "lmao", "lmfao", "gonna", "wanna", "omg", "idk", "rn",
        "omw", "k", "kk", "bro", "dude", "yo", "nah", "thx", "pls", "plz", "bc", "cuz", "wyd", "hbu", "ngl", "tbh", "fr",
    ]
    static let politePhrases = ["please", "could you", "would you", "let me know", "looking forward", "happy to",
                                "kindly", "would be great", "i appreciate", "appreciate it"]
    static let signOffs = ["thank you", "regards", "sincerely", "best wishes", "many thanks"]
    static let greetings = ["hi", "hello", "dear", "good morning", "good afternoon", "good evening"]

    /// Whether a text has a misspelling, from the phone's dictionary (UITextChecker, in
    /// the app; it only runs on the main thread, so the app checks and passes the answer).
    public typealias TypoCheck = (String) -> Bool
    public static let noTypos: TypoCheck = { _ in false }

    /// One text's score: +1 for each polite signal (a greeting, a sign-off, a capital
    /// and an ending mark, 8+ words, a polite phrase), -1 for each casual one (starts
    /// lowercase, no ending mark, shorthand like "u" or "tmrw", a misspelling like "teh",
    /// emoji, "!!" or stretched words like "sooo"). Misspellings only ever point to
    /// casual: people don't fix typos for friends, but clean spelling proves nothing
    /// (autocorrect, dictation). Missing apostrophes don't count: they're common in
    /// professional texts too. A chat is judged by the median of its texts.
    public static func score(_ text: String, hasTypo: Bool = false) -> Int {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return 0 }
        let tokens = Resolver.tokens(t)
        let padded = " " + tokens.joined(separator: " ") + " "
        func has(_ phrase: String) -> Bool { padded.contains(" \(phrase) ") }
        let firstLetter = t.first(where: \.isLetter)
        let last = t.last(where: { !$0.isWhitespace && !StyleProfile.isEmoji($0) })
        let endsWithMark = last.map { ".!?".contains($0) } ?? false

        var s = 0
        if greetings.contains(where: { padded.hasPrefix(" \($0) ") }) { s += 1 }
        if signOffs.contains(where: has) { s += 1 }
        if firstLetter?.isUppercase == true, endsWithMark { s += 1 }
        if tokens.count >= 8 { s += 1 }
        if politePhrases.contains(where: has) { s += 1 }

        if firstLetter?.isLowercase == true { s -= 1 }
        if let last, !endsWithMark, last.isLetter || last.isNumber { s -= 1 }
        if tokens.contains(where: { slang.contains($0) || $0.hasPrefix("haha") }) { s -= 1 }
        if hasTypo { s -= 1 }
        if t.contains(where: StyleProfile.isEmoji) { s -= 1 }
        if t.contains("!!") || t.contains("??") || hasStretch(t) { s -= 1 }
        return s
    }

    /// Whether a word the dictionary flagged is a real misspelling for this purpose. Not:
    /// names (capitalized mid-sentence), short words, words with digits or non-English
    /// letters, shorthand and laughs (counted on their own), stretched words ("sooo"),
    /// and contractions missing only the apostrophe ("dont", when "don't" is a guess).
    public static func countsAsTypo(_ word: String, guesses: [String], startsSentence: Bool) -> Bool {
        guard word.count >= 3, word.allSatisfy({ $0.isASCII && $0.isLetter }) else { return false }
        if word.first?.isUppercase == true, !startsSentence { return false }
        let lower = word.lowercased()
        if slang.contains(lower) || lower.hasPrefix("haha") || hasStretch(lower) { return false }
        let apostropheFixes = guesses.contains { $0.contains("'") || $0.contains("\u{2019}") }
            && guesses.contains { $0.lowercased().filter { $0 != "'" && $0 != "\u{2019}" } == lower }
        return !apostropheFixes
    }

    static func hasStretch(_ s: String) -> Bool {
        var run = 1
        var previous: Character?
        for c in s.lowercased() {
            if c.isLetter, c == previous { run += 1; if run >= 3 { return true } } else { run = 1 }
            previous = c
        }
        return false
    }

    static func median(_ xs: [Int]) -> Double {
        let s = xs.sorted()
        guard !s.isEmpty else { return 0 }
        return s.count % 2 == 1 ? Double(s[s.count / 2]) : Double(s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    static func texts(_ messages: [Message], fromMe: Bool) -> [String] {
        messages.filter { $0.isFromMe == fromMe }.map(\.text).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// What a chat's texts say: the user's own when there are 2 or more (professional
    /// from a median of +2), otherwise how the other side writes (from +3, a higher bar,
    /// since it's only a hint), otherwise the user's one text. Nil when there's nothing.
    public static func detect(_ messages: [Message], typos: TypoCheck = noTypos) -> Register? {
        let mine = texts(messages, fromMe: true), theirs = texts(messages, fromMe: false)
        let scored = { (t: String) in score(t, hasTypo: typos(t)) }
        if mine.count >= 2 || (theirs.isEmpty && !mine.isEmpty) { return median(mine.map(scored)) >= 2 ? .professional : .casual }
        if !theirs.isEmpty { return median(theirs.map(scored)) >= 3 ? .professional : .casual }
        return nil
    }

    // MARK: Per chat

    public static func labelKey(_ conversationID: String) -> String { "register.\(conversationID)" }
    public static func referenceKey(_ r: Register) -> String { "voice.\(r.rawValue)" }

    static let familyWords: Set<String> = Set(Resolver.relationshipFamilies.flatMap { $0 } + ["family", "fam", "grandpa", "grandma"])

    /// The register Relay uses for a chat: the user's own label, then family words in
    /// its name ("Mom", "Grandpa Joe"), then its texts. A chat with nothing to go on is
    /// professional: a careful text to a friend is harmless, a careless one to a
    /// recruiter isn't.
    public static func of(_ conv: Conversation, store: MessageStore, typos: TypoCheck = noTypos) -> Register {
        label(conv.id, store: store) ?? automatic(conv, store: store, typos: typos)
    }

    /// The texts a chat is judged by.
    public static func textsToJudge(_ conv: Conversation, store: MessageStore) -> [String] {
        ((try? store.messages(conversationID: conv.id, limit: 30)) ?? []).map(\.text)
    }

    /// What Relay would pick for a chat with no label.
    public static func automatic(_ conv: Conversation, store: MessageStore, typos: TypoCheck = noTypos) -> Register {
        if Resolver.tokens(conv.name).contains(where: familyWords.contains) { return .casual }
        return detect((try? store.messages(conversationID: conv.id, limit: 30)) ?? [], typos: typos) ?? .professional
    }

    /// The label the user set for a chat, or nil for automatic.
    public static func label(_ conversationID: String, store: MessageStore) -> Register? {
        ((try? store.state(labelKey(conversationID))) ?? nil).flatMap(Register.init(rawValue:))
    }

    public static func setLabel(_ r: Register?, for conversationID: String, store: MessageStore) throws {
        try store.setState(labelKey(conversationID), r?.rawValue)
    }

    // MARK: Reference voices

    /// The chat whose texts are the user's voice for this register, if one was picked.
    public static func reference(_ r: Register, store: MessageStore) -> Conversation? {
        guard let id = (try? store.state(referenceKey(r))) ?? nil else { return nil }
        return try? store.conversation(id: id)
    }

    /// Saves the picks (nil clears one) and labels the picked chats.
    public static func setReferences(casual: String?, professional: String?, store: MessageStore) throws {
        // A chat that's no longer a pick goes back to automatic, unless the user labeled it otherwise.
        for (r, new) in [(Register.casual, casual), (.professional, professional)] {
            if let old = (try? store.state(referenceKey(r))) ?? nil, old != new, label(old, store: store) == r {
                try setLabel(nil, for: old, store: store)
            }
        }
        try store.setState(referenceKey(.casual), casual)
        try store.setState(referenceKey(.professional), professional)
        if let casual { try setLabel(.casual, for: casual, store: store) }
        if let professional { try setLabel(.professional, for: professional, store: store) }
    }

    /// Relay's guess at a casual and a professional chat: the most active chat whose
    /// texts score clearly casual, and the most clearly polite one. Only chats with 3
    /// or more of the user's texts and someone else in them count, and real chats come
    /// before sample ones.
    public static func guess(store: MessageStore, typos: TypoCheck = noTypos) -> (casual: Conversation?, professional: Conversation?) {
        struct Scored { var conv: Conversation; var median: Double; var mine: Int }
        var scored: [Scored] = []
        for c in (try? store.conversations(limit: 1000)) ?? [] where c.id != "setup-test" {
            let msgs = (try? store.messages(conversationID: c.id, limit: 50)) ?? []
            let mine = texts(msgs, fromMe: true)
            guard mine.count >= 3, msgs.contains(where: { !$0.isFromMe }) else { continue }
            scored.append(Scored(conv: c, median: median(mine.map { score($0, hasTypo: typos($0)) }), mine: mine.count))
        }
        func pick(_ fits: (Scored) -> Bool, _ better: (Scored, Scored) -> Bool) -> Conversation? {
            let real = scored.filter { !$0.conv.id.hasPrefix(SampleChats.prefix) }
            let samples = scored.filter { $0.conv.id.hasPrefix(SampleChats.prefix) }
            for pool in [real, samples] {
                if let best = pool.filter(fits).max(by: { better($1, $0) }) { return best.conv }
            }
            return nil
        }
        let casual = pick({ $0.median <= 0 }) { a, b in
            a.mine != b.mine ? a.mine > b.mine : (a.conv.lastMessageAt ?? .distantPast) > (b.conv.lastMessageAt ?? .distantPast)
        }
        let professional = pick({ $0.median >= 2 }) { a, b in a.median != b.median ? a.median > b.median : a.mine > b.mine }
        return (casual, professional)
    }

    // MARK: Setup screen

    /// A few words per habit, from the user's texts in one chat: "lowercase", "'yea'",
    /// "😂 often", or "opens with 'Hi …,'", "signs off 'Thanks'".
    public static func card(_ texts: [String], typos: TypoCheck = noTypos) -> [String] {
        var p = StyleProfile(scope: "")
        p.measure(texts)
        guard p.sampleCount > 0 else { return [] }
        var out: [String] = []
        let n = Double(p.sampleCount)
        let greets = texts.filter { t in greetings.contains { (" " + Resolver.tokens(t).joined(separator: " ") + " ").hasPrefix(" \($0) ") } }.count
        if Double(greets) / n >= 0.25 { out.append("opens with “Hi …,”") }
        if p.lowercaseStartShare >= 0.6 { out.append("lowercase") } else if p.lowercaseStartShare <= 0.3 { out.append("Capitalized") }
        let typoShare = Double(texts.filter(typos).count) / n
        if typoShare >= 0.2 { out.append("typos left in") }
        if p.noEndPunctuationShare >= 0.6 { out.append("no end punctuation") }
        else if p.endPeriodShare >= 0.4 { out.append("ends with periods") }
        else if p.endExclaimShare >= 0.3 { out.append("lots of !") }
        out += p.variants.sorted { $0.key < $1.key }.compactMap { family, form in
            form.replacingOccurrences(of: "'", with: "") == family ? nil : "“\(form)”"
        }.prefix(3)
        if let laugh = p.laughs.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }) { out.append("“\(laugh.key)”") }
        let thanks = texts.filter { t in let k = Resolver.tokens(t); return k.contains("thanks") || k.contains("thank") }.count
        if Double(thanks) / n >= 0.25 { out.append("says thanks") }
        if p.emojiShare >= 0.3 { out.append("\(p.topEmojis.prefix(2).joined()) often") }
        else if p.emojiShare >= 0.1 { out.append("some emoji") } else { out.append("no emoji") }
        if p.splitShare >= 0.3 { out.append("several short texts") }
        out.append("~\(p.medianWords) words")
        return out
    }

    // MARK: Voice guides

    /// For each register, a few lines the model wrote from the user's texts in the chat
    /// they picked for it, on how they write there. Every reply in that register gets it
    /// in its system prompt. Kept with the chat it came from, so a guide written for an
    /// earlier pick is never used.
    public static func guideKey(_ r: Register) -> String { "voice.guide.\(r.rawValue)" }
    public static func guideSourceKey(_ r: Register) -> String { "voice.guide.\(r.rawValue).from" }
    public static let guideTextLimit = 20

    /// The guide for this register, if it was written from the chat picked for it now.
    public static func guide(_ r: Register, store: MessageStore) -> String? {
        guard let ref = (try? store.state(referenceKey(r))) ?? nil else { return nil }
        return guide(r, from: ref, store: store)
    }

    /// The guide for this register, if it was written from this chat.
    public static func guide(_ r: Register, from conversationID: String, store: MessageStore) -> String? {
        guard ((try? store.state(guideSourceKey(r))) ?? nil) == conversationID,
              let text = (try? store.state(guideKey(r))) ?? nil, !text.isEmpty else { return nil }
        return text
    }

    public static func setGuide(_ text: String?, for r: Register, from conversationID: String?, store: MessageStore) throws {
        try store.setState(guideKey(r), text)
        try store.setState(guideSourceKey(r), text == nil ? nil : conversationID)
    }

    /// The model writes the guide from up to 20 of the user's texts in the picked chat.
    public static func writeGuide(register: Register, examples: [String], model: ModelClient) async throws -> String {
        let who = register == .casual ? "a friend or family member" : "a professional contact, like a recruiter or a client"
        let texts = examples.prefix(guideTextLimit).map { "- \($0)" }.joined(separator: "\n")
        let r = try await model.complete(messages: [
            .system(guideSystemPrompt(register)),
            .user("The user's texts to \(who), newest first:\n\(texts)"),
        ], tools: [])
        return cleanGuide(r.text ?? "")
    }

    static func guideSystemPrompt(_ r: Register) -> String {
        """
        You write a short guide so another writer can text exactly like this person in their \(r.rawValue) chats. \
        Write 4 to 7 lines, each starting with "- ". Cover only what the texts show: capitalization, ending \
        punctuation, greetings and sign-offs, the slang and short forms they use (quote them), emoji and laughs, \
        how long their texts are, and their tone. Describe habits, not content: no names, places, plans or other \
        facts from the texts. Typos aren't habits: leave them out. Output only the lines.
        """
    }

    static func cleanGuide(_ s: String) -> String {
        let lines = s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let bullets = lines.filter { $0.hasPrefix("-") || $0.hasPrefix("•") }
            .map { "- " + $0.dropFirst().trimmingCharacters(in: .whitespaces) }
        return (bullets.isEmpty ? lines : bullets).prefix(8).joined(separator: "\n")
    }

    /// The system prompt for writing as the user in one register: the guide, when
    /// there is one, after the fixed instructions.
    public static func voiceSection(_ r: Register, guide: String?) -> String {
        guard let guide else { return "" }
        return "\n\nThe user's \(r.rawValue) voice, written from their texts in a chat they picked as their \(r.rawValue) voice. "
            + "Where it differs from their own texts in the chat you're writing to, their texts win:\n\(guide)"
    }

    /// The same request in one of the user's voices, for the setup screen. With no
    /// examples for this register, it's the user's general voice, cleaned up for a
    /// professional contact.
    public static func preview(_ request: String, register: Register, examples: [String], guide: String? = nil,
                               model: ModelClient) async throws -> String {
        var prompt = ""
        if examples.isEmpty {
            prompt = "The user has no professional texts yet. Write it in plain, polished English: full sentences, capitalized, no slang, no emoji.\n"
        } else {
            prompt = "The user's \(register.rawValue) texts, newest first:\n" + examples.prefix(8).map { "- \($0)" }.joined(separator: "\n") + "\n"
            prompt += "Copy their style (casing, punctuation, shorthand) but never their typos: spell every word correctly.\n"
        }
        prompt += "\nWrite this as one text message from the user to \(register == .professional ? "a professional contact (a recruiter)" : "a close friend"): \"\(request)\""
        let r = try await model.complete(messages: [
            .system("You write one iMessage as the user. Match their texts exactly: casing, punctuation, spelling variants, slang, emoji habits and length. Don't add facts. Output only the message."
                    + voiceSection(register, guide: guide)),
            .user(prompt),
        ], tools: [])
        return (r.text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\"“” \n"))
    }
}
