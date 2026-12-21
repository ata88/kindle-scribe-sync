import AppKit
import KSSCore
import SwiftUI

/// The page's Markdown as blocks – the same reading Apple Notes and copy/export use
/// (`MarkdownBlocks` in KSSCore), cached per text.
typealias MDBlock = MarkdownBlocks.Block

enum MarkdownParser {
    private static let cache = NSCache<NSString, Box>()
    private final class Box { let blocks: [MDBlock]; init(_ b: [MDBlock]) { blocks = b } }

    static func blocks(_ md: String) -> [MDBlock] {
        let key = md as NSString
        if let hit = cache.object(forKey: key) { return hit.blocks }
        let parsed = MarkdownBlocks.parse(md)
        cache.setObject(Box(parsed), forKey: key)
        return parsed
    }
}

/// Compiled once (a regex literal is compiled every time its line runs).
enum TextPattern {
    nonisolated(unsafe) static let styled = #/(\*\*[^*]+\*\*)|(\*[^*\s][^*]*\*)|(`[^`]+`)/#
    nonisolated(unsafe) static let word = #/[\p{L}\p{M}'’-]+/#
    nonisolated(unsafe) static let uncertain = #/\S*\[\?\]|\[unleserlich\]|\[illegible\]/#
    nonisolated(unsafe) static let figure = #/\[\[Grafik (\d+)\]\]/#
}

/// Inline formatting (**bold**, *italic*, `code`, uncertain words) plus the
/// red dotted underline for words the spell checker does not know.
enum InlineStyler {
    private final class Box { let value: AttributedString; init(_ v: AttributedString) { value = v } }
    private static let cache: NSCache<NSString, Box> = { let c = NSCache<NSString, Box>(); c.countLimit = 4000; return c }()

    /// Cached: long notebooks lay out the same lines again on every scroll and resize.
    static func attributed(_ text: String, misspelled: Set<String>, base: Font = Theme.bodyFont) -> AttributedString {
        let key = (misspelled.isEmpty ? text : text + "\u{1F}" + misspelled.sorted().joined(separator: ",")) as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        let value = build(text, misspelled: misspelled)
        cache.setObject(Box(value), forKey: key)
        return value
    }

    private static func build(_ text: String, misspelled: Set<String>) -> AttributedString {
        var result = AttributedString()
        var rest = Substring(text)
        // tokens: **bold**, *italic*, `code`
        let pattern = TextPattern.styled
        while let m = rest.firstMatch(of: pattern) {
            result += styledWords(String(rest[..<m.range.lowerBound]), misspelled: misspelled)
            let token = String(rest[m.range])
            if token.hasPrefix("**") {
                var a = styledWords(String(token.dropFirst(2).dropLast(2)), misspelled: misspelled)
                a.inlinePresentationIntent = .stronglyEmphasized
                result += a
            } else if token.hasPrefix("`") {
                var a = AttributedString(String(token.dropFirst().dropLast()))
                a.font = .system(size: 14, design: .monospaced)
                result += a
            } else {
                var a = styledWords(String(token.dropFirst().dropLast()), misspelled: misspelled)
                a.inlinePresentationIntent = .emphasized
                result += a
            }
            rest = rest[m.range.upperBound...]
        }
        result += styledWords(String(rest), misspelled: misspelled)
        return result
    }

    /// Marks misspelled words and "[?]" uncertainty markers.
    private static func styledWords(_ s: String, misspelled: Set<String>) -> AttributedString {
        var a = AttributedString(s)
        guard !s.isEmpty else { return a }
        if !misspelled.isEmpty {
            for m in s.matches(of: TextPattern.word) {
                let word = String(s[m.range])
                guard misspelled.contains(word.lowercased()),
                      let r = Range(m.range, in: a) else { continue }
                a[r].underlineStyle = Text.LineStyle(pattern: .dot, color: .red)
            }
        }
        for ref in BibleRefs.find(in: s) {
            guard let r = Range(ref.range, in: a), let url = BibleLinks.url(for: ref.ref) else { continue }
            a[r].link = url
            a[r].foregroundColor = Color.accentColor
            a[r].underlineStyle = Text.LineStyle(pattern: .solid, color: Color.accentColor.opacity(0.35))
        }
        for m in s.matches(of: TextPattern.uncertain) {
            if let r = Range(m.range, in: a) {
                a[r].backgroundColor = Color.yellow.opacity(0.28)
            }
        }
        return a
    }
}

/// Where a Bible reference opens: in Logos when it is installed, otherwise on ref.ly (which hands over to
/// Logos or Faithlife on any device).
enum BibleLinks {
    static let logosInstalled: Bool = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "logosref:Bible.Jn3.16")!) != nil

    static func url(for ref: BibleRange) -> URL? { logosInstalled ? ref.logosURL : ref.reflyURL }

    static func open(_ ref: BibleRange) {
        if let url = url(for: ref) { NSWorkspace.shared.open(url) }
    }
}
