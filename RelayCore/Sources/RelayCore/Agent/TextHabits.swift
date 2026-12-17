import Foundation

/// A few habits counted from the user's texts in one chat (casing, ending punctuation,
/// emoji, laughs, "yea" vs "yeah", length), for the setup screen's voice cards. The
/// model never sees these: it reads the user's voice from the chat itself.
struct TextHabits {
    var sampleCount = 0
    var medianWords = 0
    var lowercaseStartShare = 0.0
    var endPeriodShare = 0.0
    var endExclaimShare = 0.0
    var noEndPunctuationShare = 0.0
    /// Share of texts with at least one emoji.
    var emojiShare = 0.0
    var topEmojis: [String] = []
    var laughs: [String: Int] = [:]
    /// Family -> the form this user uses most, e.g. "yeah" -> "yea".
    var variants: [String: String] = [:]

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
    static let laughForms = ["lol", "lmao", "lmfao", "haha", "hahaha", "hah", "😂", "💀", "🤣"]

    init(_ texts: [String]) {
        let texts = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        sampleCount = texts.count
        guard !texts.isEmpty else { return }
        let n = Double(texts.count)

        let words = texts.map { $0.split(whereSeparator: \.isWhitespace).count }.sorted()
        medianWords = words[words.count / 2]

        var lowerStarts = 0, letterStarts = 0
        var period = 0, exclaim = 0, none = 0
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
            case "?": break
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
        endPeriodShare = Double(period) / n
        endExclaimShare = Double(exclaim) / n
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
}
