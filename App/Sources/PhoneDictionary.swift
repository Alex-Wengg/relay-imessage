import UIKit

/// The iPhone's own spelling dictionary (the one that underlines typos as you type), for
/// the word error rate behind Relay's casual and professional picks. On the device;
/// nothing is sent anywhere. UITextChecker runs on the main thread only.
@MainActor enum PhoneDictionary {
    private static let checker = UITextChecker()
    private static var cache: [String: Bool] = [:]

    /// Whether the dictionary knows a word, as written. A contraction missing only its
    /// apostrophe ("dont" for "don't") counts as known: people skip apostrophes in
    /// professional texts too.
    static func knows(_ word: String) -> Bool {
        if let hit = cache[word] { return hit }
        let range = NSRange(location: 0, length: (word as NSString).length)
        let miss = checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: "en_US")
        var known = miss.location == NSNotFound
        if !known {
            let guesses = checker.guesses(forWordRange: miss, in: word, language: "en_US") ?? []
            known = guesses.contains { g in
                let bare = g.lowercased().filter { $0 != "'" && $0 != "\u{2019}" }
                return bare.count < g.count && bare == word.lowercased()
            }
        }
        cache[word] = known
        return known
    }

    static let check: (String) -> Bool = { word in MainActor.assumeIsolated { knows(word) } }
}
