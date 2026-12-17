import RelayCore
import UIKit

/// Misspellings, from the iPhone's own dictionary (the one that underlines typos as you
/// type). On the device, nothing sent anywhere. Our thesis: people don't fix typos when
/// texting friends, so a misspelling points to a casual chat. The rules for what counts
/// (not names, shorthand, or a contraction missing only its apostrophe) are in
/// Register.countsAsTypo. UITextChecker runs on the main thread only.
@MainActor enum TypoChecker {
    private static let checker = UITextChecker()
    private static let language = "en_US"

    static func hasTypo(_ text: String) -> Bool {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var offset = 0
        while offset < ns.length {
            let r = checker.rangeOfMisspelledWord(in: text, range: full, startingAt: offset, wrap: false, language: language)
            guard r.location != NSNotFound, r.length > 0 else { return false }
            offset = r.location + r.length
            let before = ns.substring(to: r.location).trimmingCharacters(in: .whitespaces)
            let startsSentence = before.last.map { ".!?\n".contains($0) } ?? true
            let guesses = checker.guesses(forWordRange: r, in: text, language: language) ?? []
            if Register.countsAsTypo(ns.substring(with: r), guesses: guesses, startsSentence: startsSentence) { return true }
        }
        return false
    }

    static func flagged(_ texts: [String]) -> Set<String> { Set(texts.filter(hasTypo)) }

    /// For code already on the main thread that takes a plain check.
    static let check: Register.TypoCheck = { text in MainActor.assumeIsolated { hasTypo(text) } }
}
