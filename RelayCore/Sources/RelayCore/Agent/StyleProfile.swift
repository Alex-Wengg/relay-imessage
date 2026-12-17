import Foundation

/// How the user texts, measured from their own messages with plain code: casing,
/// ending punctuation, emoji, laughs, spelling variants ("yea" vs "yeah"), length and
/// whether they split thoughts into several texts. It's built on the device, and only
/// the short rendered summary goes into the prompt.
public struct StyleProfile: Equatable, Sendable {
    /// "this chat" or "all chats".
    public var scope: String
    public var sampleCount = 0
    public var medianWords = 0
    public var lowercaseStartShare = 0.0
    public var endPeriodShare = 0.0
    public var endExclaimShare = 0.0
    public var endQuestionShare = 0.0
    public var noEndPunctuationShare = 0.0
    /// Share of messages containing at least one emoji.
    public var emojiShare = 0.0
    public var topEmojis: [String] = []
    public var laughs: [String: Int] = [:]
    /// Family -> the form this user uses most, e.g. "yeah" -> "yea".
    public var variants: [String: String] = [:]
    /// Of the user's texts with a contraction, the share typed without the apostrophe
    /// ("im", "dont"). Nil with fewer than 2 such texts.
    public var bareContractionShare: Double?
    /// Share of the user's texts sent right after another of their own (within 90 s).
    public var splitShare = 0.0
    /// Recent distinct texts by the user, newest first: this chat first, then other chats.
    public var recentTexts: [String] = []
    /// Set when the user writes noticeably differently in this chat than in others
    /// (e.g. capitalized full sentences with a recruiter, lowercase with friends).
    public var registerNote: String?

    static let variantFamilies: [(family: String, forms: [String])] = [
        ("yeah", ["yea", "yeah", "ya", "yeh", "yep", "yup", "yes"]),
        ("you", ["u", "you"]),
        ("your", ["ur", "your", "youre", "you're"]),
        ("ok", ["k", "kk", "ok", "okay", "okk"]),
        ("right now", ["rn", "right now"]),
        ("on my way", ["omw", "on my way"]),
        ("thanks", ["thx", "ty", "thanks", "thank you", "tysm"]),
        ("going to", ["gonna", "going to"]),
        ("want to", ["wanna", "want to"]),
    ]
    static let chatOnlyThreshold = 2
    static let laughForms = ["lol", "lmao", "lmfao", "haha", "hahaha", "hah", "😂", "💀", "🤣"]

    public init(scope: String) { self.scope = scope }

    /// `chat` is one conversation's messages (any order, both sides); `global` is the
    /// user's own texts across all chats. Features come from this chat when it has at
    /// least 8 of the user's texts, otherwise from this chat plus other chats.
    public static func build(chat: [Message], global: [Message]) -> StyleProfile {
        let chatSorted = chat.sorted { $0.date < $1.date }
        let chatMine = chatSorted.filter { $0.isFromMe && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let globalMine = global.filter { $0.isFromMe && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.date > $1.date }
        let chatIDs = Set(chatMine.map(\.guid))
        var sample = chatMine.map(\.text)
        var profile = StyleProfile(scope: "this chat")
        // Two texts in this chat are enough to set its register: people write to a
        // recruiter and to their friends very differently, so don't dilute it with others.
        let chatOnly = chatMine.count >= chatOnlyThreshold
        let others = globalMine.filter { !chatIDs.contains($0.guid) }
        if !chatOnly {
            profile.scope = chatMine.isEmpty ? "all chats" : "this chat and others"
            sample += others.prefix(60).map(\.text)
        }
        profile.measure(sample)
        if chatOnly, others.count >= 5 {
            var general = StyleProfile(scope: "all chats")
            general.measure(others.prefix(60).map(\.text))
            if profile.lowercaseStartShare <= 0.3, general.lowercaseStartShare >= 0.6 {
                profile.registerNote = "writes more formally here than in other chats: capitalized, full sentences, with punctuation"
            } else if profile.lowercaseStartShare >= 0.6, general.lowercaseStartShare <= 0.3 {
                profile.registerNote = "writes more casually here than in other chats"
            }
        }

        // Splitting: count my texts that follow my own previous text within 90 seconds.
        let ordered = chatMine.count >= 4 ? chatSorted : globalMine.reversed()
        var splits = 0, mine = 0
        var previous: Message?
        for m in ordered {
            if m.isFromMe {
                mine += 1
                if let p = previous, p.isFromMe, p.conversationID == m.conversationID,
                   m.date.timeIntervalSince(p.date) <= 90 { splits += 1 }
            }
            previous = m
        }
        profile.splitShare = mine > 0 ? Double(splits) / Double(mine) : 0

        var seen = Set<String>()
        for text in chatMine.reversed().map(\.text) + (chatOnly ? [] : globalMine.map(\.text)) {
            let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, seen.insert(key.lowercased()).inserted else { continue }
            profile.recentTexts.append(key)
            if profile.recentTexts.count >= 30 { break }
        }
        return profile
    }

    /// The user's most recent distinct texts, for few-shot examples.
    public func examples(_ n: Int) -> [String] { Array(recentTexts.prefix(n)) }

    mutating func measure(_ texts: [String]) {
        let texts = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        sampleCount = texts.count
        guard !texts.isEmpty else { return }
        let n = Double(texts.count)

        let words = texts.map { $0.split(whereSeparator: \.isWhitespace).count }.sorted()
        medianWords = words[words.count / 2]

        var lowerStarts = 0, letterStarts = 0
        var period = 0, exclaim = 0, question = 0, none = 0
        var emojiMessages = 0
        var emojiCounts: [String: Int] = [:]
        var familyCounts: [String: [String: Int]] = [:]
        for text in texts {
            if let first = text.first(where: \.isLetter) {
                letterStarts += 1
                if first.isLowercase { lowerStarts += 1 }
            }
            switch text.last(where: { !$0.isWhitespace && !Self.isEmoji($0) }) {
            case ".": period += 1
            case "!": exclaim += 1
            case "?": question += 1
            default: none += 1
            }
            let emojis = text.filter(Self.isEmoji).map(String.init)
            if !emojis.isEmpty { emojiMessages += 1 }
            for e in emojis { emojiCounts[e, default: 0] += 1 }

            let lower = " " + Resolver.tokens(text).joined(separator: " ") + " "
            let raw = text.lowercased()
            for form in Self.laughForms {
                let hit = form.unicodeScalars.first!.properties.isEmoji ? raw.contains(form) : lower.contains(" \(form) ")
                if hit { laughs[form, default: 0] += 1 }
            }
            for (family, forms) in Self.variantFamilies {
                for form in forms {
                    let key = form.replacingOccurrences(of: "'", with: "")
                    if lower.contains(" \(key) ") { familyCounts[family, default: [:]][form, default: 0] += 1 }
                }
            }
        }
        lowercaseStartShare = letterStarts > 0 ? Double(lowerStarts) / Double(letterStarts) : 0
        let bare = texts.filter(Register.hasBareContraction).count
        let marked = texts.filter { Register.hasApostropheContraction($0) && !Register.hasBareContraction($0) }.count
        bareContractionShare = bare + marked >= 2 ? Double(bare) / Double(bare + marked) : nil
        endPeriodShare = Double(period) / n
        endExclaimShare = Double(exclaim) / n
        endQuestionShare = Double(question) / n
        noEndPunctuationShare = Double(none) / n
        emojiShare = Double(emojiMessages) / n
        topEmojis = emojiCounts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(4).map(\.key)
        for (family, counts) in familyCounts {
            if let best = counts.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }) {
                variants[family] = best.key
            }
        }
    }

    static func isEmoji(_ c: Character) -> Bool {
        guard let first = c.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation || (first.properties.isEmoji && c.unicodeScalars.count > 1)
    }

    static func percent(_ x: Double) -> String { "\(Int((x * 100).rounded()))%" }

    /// A short block for the prompt.
    public func render() -> String {
        guard sampleCount > 0 else { return "No texts from the user yet: write plainly and briefly." }
        var lines: [String] = []
        if let registerNote { lines.append(registerNote) }
        if lowercaseStartShare >= 0.7 {
            lines.append("writes in lowercase (\(Self.percent(lowercaseStartShare)) of texts start lowercase)")
        } else if lowercaseStartShare <= 0.3 {
            lines.append("capitalizes the first word")
        } else {
            lines.append("mixed capitalization (\(Self.percent(lowercaseStartShare)) start lowercase)")
        }
        if noEndPunctuationShare >= 0.6 {
            lines.append("usually no ending punctuation (\(Self.percent(noEndPunctuationShare)))")
        } else if endPeriodShare >= 0.4 {
            lines.append("often ends with a period (\(Self.percent(endPeriodShare)))")
        }
        if endExclaimShare >= 0.2 { lines.append("uses '!' often (\(Self.percent(endExclaimShare)))") }
        if let bare = bareContractionShare {
            if bare >= 0.6 { lines.append("drops the apostrophe in contractions: 'im', 'dont', 'cant' (\(Self.percent(bare)))") }
            else if bare <= 0.2 { lines.append("keeps apostrophes in contractions: \"I'm\", \"don't\"") }
        }
        let preferred = variants.sorted { $0.key < $1.key }.compactMap { family, form -> String? in
            let plain = form.replacingOccurrences(of: "'", with: "")
            return plain == family ? nil : "says '\(form)' not '\(family)'"
        }
        lines += preferred
        if let laugh = laughs.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }) {
            lines.append("laughs with '\(laugh.key)'")
        }
        if emojiShare >= 0.3 {
            lines.append("uses emoji often (\(Self.percent(emojiShare))): \(topEmojis.joined(separator: " "))")
        } else if emojiShare >= 0.1 {
            lines.append("sometimes uses emoji (\(Self.percent(emojiShare))): \(topEmojis.joined(separator: " "))")
        } else {
            lines.append("rarely uses emoji")
        }
        if splitShare >= 0.3 { lines.append("often splits a thought into several short texts") }
        lines.append("typical length \(medianWords) words")
        return "From \(sampleCount) of the user's texts (\(scope)): " + lines.joined(separator: "; ") + "."
    }
}
