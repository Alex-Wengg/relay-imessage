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
        "ppl", "exp", "gg", "ggwp", "nvm", "smh", "imo", "ofc", "prolly", "prob", "tho", "rly", "convo", "bday",
    ]
    static let politePhrases = ["please", "could you", "would you", "let me know", "looking forward", "happy to",
                                "kindly", "would be great", "i appreciate", "appreciate it"]
    static let signOffs = ["thank you", "regards", "sincerely", "best wishes", "many thanks"]
    static let greetings = ["hi", "hello", "dear", "good morning", "good afternoon", "good evening"]

    /// One text's score: +1 for each polite signal (a greeting, a sign-off, a capital
    /// and an ending mark, 8+ words, a polite phrase), -1 for each casual one (starts
    /// lowercase, no ending mark, shorthand like "u" or "tmrw", emoji, "!!" or stretched
    /// words like "sooo"). Spelling doesn't count. A chat is judged by the median of its texts.
    public static func score(_ text: String) -> Int {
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
        if t.contains(where: StyleProfile.isEmoji) { s -= 1 }
        if t.contains("!!") || t.contains("??") || hasStretch(t) { s -= 1 }
        return s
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
    public static func detect(_ messages: [Message]) -> Register? {
        let mine = texts(messages, fromMe: true), theirs = texts(messages, fromMe: false)
        if mine.count >= 2 || (theirs.isEmpty && !mine.isEmpty) { return median(mine.map(score)) >= 2 ? .professional : .casual }
        if !theirs.isEmpty { return median(theirs.map(score)) >= 3 ? .professional : .casual }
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
    public static func of(_ conv: Conversation, store: MessageStore) -> Register {
        label(conv.id, store: store) ?? automatic(conv, store: store)
    }

    /// What Relay would pick for a chat with no label.
    public static func automatic(_ conv: Conversation, store: MessageStore) -> Register {
        if Resolver.tokens(conv.name).contains(where: familyWords.contains) { return .casual }
        return detect((try? store.messages(conversationID: conv.id, limit: 30)) ?? []) ?? .professional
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

    /// A text's word errors, for the picks: shorthand on the list ("u", "lol", "ppl"),
    /// or a word the phone's dictionary doesn't know ("teh", "ggwp"). Never errors:
    /// capitalized words (people and companies: "Okafor", "Plaud"), numbers, words with
    /// an apostrophe, links and email addresses. `knows` is the iPhone's dictionary, in the app.
    public static func wordErrors(_ text: String, knows: (String) -> Bool) -> (errors: Int, words: Int) {
        let words = text.replacingOccurrences(of: "\u{2019}", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .filter { !isLinkOrEmail($0) }
            .flatMap { $0.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }) }
            .filter { $0.contains(where: \.isLetter) }
        var errors = 0
        for w in words {
            let lower = w.lowercased()
            if slang.contains(lower) || lower.hasPrefix("haha") { errors += 1; continue }
            if w.contains(where: \.isNumber) || w.contains("'") { continue }
            if w.first?.isUppercase == true { continue }
            if !knows(String(w)) { errors += 1 }  // as written: "Thursday" is a word, "thursday" isn't
        }
        return (errors, words.count)
    }

    /// "https://…", "www.…", "linkedin.com/jobs", "alex@gmail.com".
    static func isLinkOrEmail(_ piece: Substring) -> Bool {
        let p = piece.lowercased()
        if p.contains("@") || p.contains("://") || p.hasPrefix("www.") { return true }
        // A dot between letters, as in a domain; not "end.Next" at a sentence break.
        let core = p.trimmingCharacters(in: .punctuationCharacters)
        return core.split(separator: ".").count >= 2 && [".com", ".org", ".net", ".io", ".ai", ".co", ".ca", ".dev", ".app"]
            .contains { core.contains($0) }
    }

    /// Relay's starting picks, which the user can change. Each chat's word error rate
    /// comes from the user's texts in its last 10 messages: the most errors is the
    /// casual pick, the fewest the professional one. Only chats with 3 or more of the
    /// user's texts and someone else in them count, and real chats come before samples.
    public static func guess(store: MessageStore, knows: (String) -> Bool = { _ in true })
        -> (casual: Conversation?, professional: Conversation?) {
        struct Rated { var conv: Conversation; var rate: Double; var words: Int }
        var rated: [Rated] = []
        for c in (try? store.conversations(limit: 1000)) ?? [] where c.id != "setup-test" {
            let msgs = (try? store.messages(conversationID: c.id, limit: 10)) ?? []
            let mine = texts(msgs, fromMe: true)
            guard mine.count >= 3, msgs.contains(where: { !$0.isFromMe }) else { continue }
            let counts = mine.map { wordErrors($0, knows: knows) }
            let words = counts.reduce(0) { $0 + $1.words }
            guard words > 0 else { continue }
            rated.append(Rated(conv: c, rate: Double(counts.reduce(0) { $0 + $1.errors }) / Double(words), words: words))
        }
        let real = rated.filter { !$0.conv.id.hasPrefix(SampleChats.prefix) }
        let sorted = (real.isEmpty ? rated : real).sorted { $0.rate != $1.rate ? $0.rate < $1.rate : $0.words > $1.words }
        // One chat: casual, since most chats are.
        guard sorted.count >= 2 else { return (sorted.first?.conv, nil) }
        return (sorted.last!.conv, sorted.first!.conv)
    }

    // MARK: Setup screen

    /// A few words per habit, from the user's texts in one chat: "lowercase", "'yea'",
    /// "😂 often", or "opens with 'Hi …,'", "signs off 'Thanks'".
    public static func card(_ texts: [String]) -> [String] {
        var p = StyleProfile(scope: "")
        p.measure(texts)
        guard p.sampleCount > 0 else { return [] }
        var out: [String] = []
        let n = Double(p.sampleCount)
        let greets = texts.filter { t in greetings.contains { (" " + Resolver.tokens(t).joined(separator: " ") + " ").hasPrefix(" \($0) ") } }.count
        if Double(greets) / n >= 0.25 { out.append("opens with “Hi …,”") }
        if p.lowercaseStartShare >= 0.6 { out.append("lowercase") } else if p.lowercaseStartShare <= 0.3 { out.append("Capitalized") }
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

    /// What casual and professional texting look like, for every prompt that writes as
    /// the user or describes how they write.
    public static let definitions = """
    Casual and professional chats:
    - Casual optimizes for speed: lowercase starts, dropped apostrophes, shorthand, emoji reactions, and \
    rapid-fire bursts of short texts.
    - Professional optimizes for clarity and impression: one coherent thought in a single message, standard \
    capitalization, basic punctuation, and few slang terms or typos.
    These describe kinds of chat, not this user: every word comes from the user's own texts, which decide \
    where they differ.
    """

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

    /// The model writes the guide from up to 20 of the user's texts in the picked chat:
    /// how they write, their words, and what to avoid. Then 4 of those texts verbatim,
    /// picked by code (the model can't invent them), with the chat's names replaced by
    /// "[name]" so "Hi Dana" doesn't turn up in a text to someone else. `names` are the
    /// chat's name and its people's names.
    public static func writeGuide(register: Register, examples: [String], names: [String] = [],
                                  model: ModelClient) async throws -> String {
        let who = register == .casual ? "a friend or family member" : "a professional contact, like a recruiter or a client"
        let texts = examples.prefix(guideTextLimit).map { "- \($0)" }.joined(separator: "\n")
        let r = try await model.complete(messages: [
            .system(guideSystemPrompt(register)),
            .user("Their texts to \(who), newest first:\n\(texts)"),
        ], tools: [])
        let own = examples.prefix(guideTextLimit).joined(separator: "\n")
        var guide = hideNames(keepOwnQuotes(cleanGuide(r.text ?? ""), texts: own), names: names)
        let picked = samples(Array(examples.prefix(guideTextLimit)), names: names)
        if !picked.isEmpty {
            guide += "\nSamples (their own texts, for rhythm and wording, not facts):\n" + picked.map { "- \($0)" }.joined(separator: "\n")
        }
        return guide
    }

    static let guideHeadings = ["How they write:", "Their words:", "Avoid:"]

    static func guideSystemPrompt(_ r: Register) -> String {
        let side = r == .casual ? "casual side, from their texts to a friend or family member"
                                : "professional side, from their texts to a recruiter, client or colleague"
        return """
        You study how one person texts, so another writer can reply as them. Relay keeps two profiles per \
        person, because people write differently to friends and to work contacts: this one covers their \
        \(side).

        Read the texts and describe the patterns that make them sound like themselves, so a writer can \
        follow them in a new situation: a different request, or someone else of the same kind. Describe \
        tendencies, not fixed rules, and say when there are too few texts to tell.

        How they write:
        - how they capitalize, end their texts, write contractions, use exclamation marks and emoji, how \
        long their texts run, and whether a thought goes in one text or several.
        Their words:
        - words and phrases they reuse to greet, agree, acknowledge, thank, sign off or soften a request, \
        copied exactly from the texts. If there are none, write "- None in these texts".
        Avoid:
        - things a generic assistant would add that this person doesn't, such as greetings, sign-offs, \
        emoji, exclamation marks or extra politeness. Describe each as a habit, like no sign-off, rather \
        than quoting phrases they never use. Add one line on their tone, like warm and chatty or brief \
        and to the point.

        Every line must come from the texts, and quote only words that appear in them. Describe how they \
        write, not what they wrote about: no names, places, plans or other facts. Spelling mistakes aren't \
        habits. Output only the three sections.
        """
    }

    /// The headings and their lines, as "- " bullets; a preamble or closing remark the
    /// model added is dropped. In a format this doesn't recognize, the text as it came.
    static func cleanGuide(_ s: String) -> String {
        let lines = s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var out: [String] = []
        for line in lines {
            if let h = heading(line) { out.append(h) } else if let body = bulletBody(line) { out.append("- " + body) }
        }
        guard out.contains(where: { $0.hasPrefix("- ") }) else { return lines.prefix(20).joined(separator: "\n") }
        return out.prefix(20).joined(separator: "\n")
    }

    /// Drops every line that quotes a phrase the user never wrote: an invented signature
    /// phrase, or a "never say …" that would only put the phrase in front of the model
    /// writing replies. A heading left with no lines goes too.
    static func keepOwnQuotes(_ guide: String, texts: String) -> String {
        let corpus = texts.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let quote = try! NSRegularExpression(pattern: #"["“]([^"”\n]{1,40})["”]"#)
        var kept: [String] = []
        for line in guide.split(separator: "\n").map(String.init) {
            let ns = line as NSString
            let quoted = quote.matches(in: line, range: NSRange(location: 0, length: ns.length)).map {
                ns.substring(with: $0.range(at: 1)).trimmingCharacters(in: CharacterSet(charactersIn: ",.!?;: "))
                    .lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            }.filter { !$0.isEmpty }
            if quoted.allSatisfy(corpus.contains) { kept.append(line) }
        }
        // Headings with nothing under them.
        return kept.enumerated().filter { i, line in
            guard guideHeadings.contains(line) else { return true }
            return i + 1 < kept.count && !guideHeadings.contains(kept[i + 1])
        }.map(\.element).joined(separator: "\n")
    }

    /// "**How they write**", "### 1. How they write", "How they write (casual):"; not "3. Avoid emoji".
    static func heading(_ line: String) -> String? {
        let plain = line.filter { !"*#_".contains($0) }.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "0123456789.) "))
        for h in guideHeadings {
            let name = h.lowercased().dropLast()
            guard plain.hasPrefix(name) else { continue }
            let rest = plain.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty || rest == ":" || (rest.hasPrefix("(") && (rest.hasSuffix(")") || rest.hasSuffix("):"))) { return h }
        }
        return nil
    }

    /// The text of a "- ", "• ", "* ", "– ", "1. " or "1) " line.
    static func bulletBody(_ line: String) -> String? {
        for m in ["- ", "• ", "* ", "– ", "— ", "· "] where line.hasPrefix(m) {
            return line.dropFirst(m.count).trimmingCharacters(in: .whitespaces)
        }
        if let r = line.range(of: #"^\d{1,2}[.)]\s+"#, options: .regularExpression) { return String(line[r.upperBound...]) }
        return nil
    }

    /// The chat's names, as whole words, replaced by "[name]".
    static func hideNames(_ text: String, names: [String]) -> String {
        let words = Set(names.flatMap { $0.split(whereSeparator: { !$0.isLetter }) }
            .filter { $0.count >= 2 && $0.first?.isUppercase == true }.map(String.init))
        var out = text
        for w in words {
            out = out.replacingOccurrences(of: "\\b\(NSRegularExpression.escapedPattern(for: w))\\b", with: "[name]",
                                           options: [.regularExpression, .caseInsensitive])
        }
        return out
    }

    /// Up to 4 of the user's texts, newest first, verbatim: distinct, 2 to 30 words, with
    /// the chat's names replaced by "[name]".
    static func samples(_ texts: [String], names: [String], count: Int = 4) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for t in texts {
            let words = t.split(whereSeparator: \.isWhitespace).count
            guard (2...30).contains(words), seen.insert(t.lowercased()).inserted else { continue }
            out.append(hideNames(t, names: names))
            if out.count == count { break }
        }
        return out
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
            .system("You write one iMessage as the user. Match their texts exactly: casing, punctuation, spelling variants, slang, emoji habits and length. Don't add facts. Output only the message.\n\n"
                    + definitions + voiceSection(register, guide: guide)),
            .user(prompt),
        ], tools: [])
        return (r.text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\"“” \n"))
    }
}
