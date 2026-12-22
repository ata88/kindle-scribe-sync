import AppKit
import NaturalLanguage

/// Whether the macOS spell checker knows a word – in the language of the text around it
/// ("fur" is English, but no German word). Learning uses it to tell a misreading ("Muller")
/// from a valid word that may be meant elsewhere ("Rad" vs. "Rat").
final class KnownWords: @unchecked Sendable {
    static let shared = KnownWords()
    private let lock = NSLock()
    private var cache: [String: Bool] = [:]

    func isKnown(_ word: String, context: String) -> Bool {
        let w = word.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard w.count >= 2, w.contains(where: \.isLetter) else { return false }
        let lang = Self.language(of: context.isEmpty ? w : context)
        let key = lang + ":" + w
        if let hit = lock.withLock({ cache[key] }) { return hit }
        let check = { () -> Bool in
            let r = NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0, language: lang, wrap: false,
                                                        inSpellDocumentWithTag: 0, wordCount: nil)
            return r.location == NSNotFound
        }
        // the spell checker belongs to the main thread; learning runs in the background and lets everything
        // the user does go first
        if !Thread.isMainThread { UserActivity.shared.giveWay(atMost: 3) }
        let known = Thread.isMainThread ? check() : DispatchQueue.main.sync(execute: check)
        lock.withLock { cache[key] = known }
        return known
    }

    /// German unless the text is clearly English.
    static func language(of text: String) -> String {
        let r = NLLanguageRecognizer()
        r.languageConstraints = [.german, .english]
        r.processString(text)
        return r.dominantLanguage == .english ? "en" : "de"
    }
}
