import AppKit
import KSSCore
import SwiftUI

/// The text of a page as attributed strings for native text views – built once per text, also ahead
/// of time in the background, so showing a page is little more than drawing it.
enum PageTextStyle {
    enum Part: Hashable {
        case text([MDBlock]), quote([MDBlock]), table([[String]]), figure(Int)
        /// A blank line next to a sketch or table (inside a text it is an empty line of the text).
        case gap
    }

    private final class PartsBox { let value: [Part]; init(_ v: [Part]) { value = v } }
    private static let partsCache: NSCache<NSString, PartsBox> = { let c = NSCache<NSString, PartsBox>(); c.countLimit = 1000; return c }()

    /// The page cut where something other than text stands between the lines.
    static func parts(_ md: String) -> [Part] {
        if let hit = partsCache.object(forKey: md as NSString) { return hit.value }
        var out: [Part] = []
        var run: [MDBlock] = [], quoted = false
        func flush() {
            let before = run.first == .spacer, after = run.count > 1 && run.last == .spacer
            if before { run.removeFirst(); out.append(.gap) }
            if after { run.removeLast() }
            if !run.isEmpty { out.append(quoted ? .quote(run) : .text(run)); run = [] }
            if after { out.append(.gap) }
        }
        for block in MarkdownParser.blocks(md) {
            switch block {
            case .table(let rows): flush(); out.append(.table(rows))
            case .figure(let id): flush(); out.append(.figure(id))
            case .quote:
                if !quoted { flush(); quoted = true }
                run.append(block)
            default:
                if quoted { flush(); quoted = false }
                run.append(block)
            }
        }
        flush()
        partsCache.setObject(PartsBox(out), forKey: md as NSString)
        return out
    }

    // MARK: attributed text

    private struct Key: Hashable { let blocks: [MDBlock]; let misspelled: Set<String> }
    private final class KeyBox: NSObject {
        let key: Key
        init(_ k: Key) { key = k }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? KeyBox)?.key == key }
    }
    private static let cache: NSCache<KeyBox, NSAttributedString> = {
        let c = NSCache<KeyBox, NSAttributedString>(); c.countLimit = 1000; return c
    }()

    static func attributed(_ blocks: [MDBlock]) -> NSAttributedString {
        let key = KeyBox(Key(blocks: blocks, misspelled: []))
        if let hit = cache.object(forKey: key) { return hit }
        let out = NSMutableAttributedString()
        for (i, block) in blocks.enumerated() {
            let p = paragraph(block)
            out.append(p)
            guard i < blocks.count - 1 else { break }
            // the line break belongs to its line: an empty line is as high as a line of text
            var end: [NSAttributedString.Key: Any] = [.font: body, .paragraphStyle: plainStyle]
            if p.length > 0 { end = p.attributes(at: p.length - 1, effectiveRange: nil).filter { $0.key == .font || $0.key == .paragraphStyle } }
            out.append(NSAttributedString(string: "\n", attributes: end))
        }
        let result = NSAttributedString(attributedString: out)
        cache.setObject(result, forKey: key)
        return result
    }

    private final class RangesBox { let value: [NSRange]; init(_ v: [NSRange]) { value = v } }
    private static let marksCache: NSCache<KeyBox, RangesBox> = { let c = NSCache<KeyBox, RangesBox>(); c.countLimit = 1000; return c }()

    /// Where the unknown words stand in the text of `attributed`.
    static func marks(_ blocks: [MDBlock], misspelled: Set<String>) -> [NSRange] {
        guard !misspelled.isEmpty else { return [] }
        let key = KeyBox(Key(blocks: blocks, misspelled: misspelled))
        if let hit = marksCache.object(forKey: key) { return hit.value }
        let plain = attributed(blocks).string
        let found = plain.matches(of: TextPattern.word).filter { misspelled.contains(plain[$0.range].lowercased()) }.map { NSRange($0.range, in: plain) }
        marksCache.setObject(RangesBox(found), forKey: key)
        return found
    }

    static let body = NSFont.systemFont(ofSize: 15)
    private static let lineSpacing: CGFloat = 4
    private static let plainStyle: NSParagraphStyle = { let s = NSMutableParagraphStyle(); s.lineSpacing = lineSpacing; return s }()
    private static func font(_ f: NSFont, _ trait: NSFontDescriptor.SymbolicTraits) -> NSFont {
        NSFont(descriptor: f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(trait)), size: f.pointSize) ?? f
    }

    private static func paragraph(_ block: MDBlock) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        switch block {
        case .heading(let level, let text):
            style.paragraphSpacingBefore = level == 1 ? 6 : 4
            let font = level == 1 ? NSFont.systemFont(ofSize: 22, weight: .bold)
                : NSFont.systemFont(ofSize: level == 2 ? 18 : 16, weight: .semibold)
            return inline(text, font: font, color: .labelColor, style: style)
        case .paragraph(let text):
            return inline(text, font: body, color: .labelColor, style: style)
        case .quote(let text):
            return inline(text, font: body, color: .secondaryLabelColor, style: style)
        case .item(let indent, let marker, let text, let line):
            let left = CGFloat(indent) * 20
            var width: CGFloat = 16
            let head = NSMutableAttributedString()
            var color = NSColor.labelColor, done = false
            switch marker {
            case .bullet:
                head.append(NSAttributedString(string: "•", attributes: [.font: body, .foregroundColor: NSColor.secondaryLabelColor]))
            case .number(let n):
                let font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .regular)
                let label = NSAttributedString(string: "\(n).", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
                width = ceil(label.size().width) + 8
                head.append(label)
            case .check(let d):
                done = d
                if d { color = .secondaryLabelColor }
                let box = NSTextAttachment()
                box.image = d ? checked : unchecked
                let size = box.image?.size ?? NSSize(width: 16, height: 16)   // never stretched
                box.bounds = NSRect(x: 0, y: -3, width: size.width, height: size.height)
                head.append(NSAttributedString(attachment: box))
                head.addAttributes([.link: taskURL(line), .font: body, .cursor: NSCursor.pointingHand,
                                    .toolTip: d ? L("Als offen markieren") : L("Als erledigt markieren")],
                                   range: NSRange(location: 0, length: head.length))
                width = 24
            }
            head.append(NSAttributedString(string: "\t", attributes: [.font: body]))
            style.firstLineHeadIndent = left
            style.headIndent = left + width
            style.tabStops = [NSTextTab(textAlignment: .left, location: left + width)]
            head.append(inline(text, font: body, color: color, style: style))
            if done {
                head.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: NSColor.secondaryLabelColor],
                                   range: NSRange(location: 2, length: max(0, head.length - 2)))
            }
            head.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: head.length))
            return head
        case .spacer:
            return NSAttributedString()
        case .table, .figure:
            return NSAttributedString()
        }
    }

    static func taskURL(_ line: Int) -> URL { URL(string: "scribesync-task:\(line)")! }
    static func taskLine(_ link: Any) -> Int? {
        guard let url = link as? URL, url.scheme == "scribesync-task" else { return nil }
        return Int(url.absoluteString.dropFirst("scribesync-task:".count))
    }

    private static func symbol(_ name: String, _ colors: NSColor...) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular).applying(.init(paletteColors: colors)))
    }
    private static let unchecked = symbol("square", .secondaryLabelColor)
    private static let checked = symbol("checkmark.square.fill", .white, NSColor(Theme.accent))   // tick, box

    /// **bold**, *italic*, `code`, Bible references, uncertain and unknown words.
    private static func inline(_ text: String, font: NSFont, color: NSColor, style: NSParagraphStyle) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: Substring, _ font: NSFont) {
            guard !s.isEmpty else { return }
            out.append(NSAttributedString(string: String(s), attributes: [.font: font]))
        }
        if text.contains(where: { $0 == "*" || $0 == "`" }) {
            var rest = Substring(text)
            while let m = rest.firstMatch(of: TextPattern.styled) {
                add(rest[..<m.range.lowerBound], font)
                let token = rest[m.range]
                if token.hasPrefix("**") {
                    add(token.dropFirst(2).dropLast(2), Self.font(font, .bold))
                } else if token.hasPrefix("`") {
                    add(token.dropFirst().dropLast(), .monospacedSystemFont(ofSize: 14, weight: .regular))
                } else {
                    add(token.dropFirst().dropLast(), Self.font(font, .italic))
                }
                rest = rest[m.range.upperBound...]
            }
            add(rest, font)
        } else {
            add(Substring(text), font)
        }
        let all = NSRange(location: 0, length: out.length)
        out.addAttributes([.foregroundColor: color, .paragraphStyle: style], range: all)
        let plain = out.string
        if plain.contains(where: \.isNumber) {
            for ref in BibleRefs.find(in: plain) {
                guard let url = BibleLinks.url(for: ref.ref) else { continue }
                out.addAttributes([.link: url, .foregroundColor: NSColor(Theme.accent), .underlineStyle: NSUnderlineStyle.single.rawValue,
                                   .underlineColor: NSColor(Theme.accent).withAlphaComponent(0.35), .cursor: NSCursor.pointingHand],
                                  range: NSRange(ref.range, in: plain))
            }
        }
        if plain.contains("[") {
            for m in plain.matches(of: TextPattern.uncertain) {
                out.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.28), range: NSRange(m.range, in: plain))
            }
        }
        return out
    }
}

/// Text to read and select, drawn by AppKit: selecting across lines, looking up words, dragging and the
/// services menu work as in any Mac app. A double click starts editing, a click on a box ticks it.
struct PageText: NSViewRepresentable {
    let text: NSAttributedString
    var edit: (() -> Void)?
    var tick: ((Int) -> Void)?

    func makeNSView(context: Context) -> TextView {
        let v = TextView.make()
        v.show(text)
        return v
    }

    func updateNSView(_ v: TextView, context: Context) {
        v.edit = edit
        v.tick = tick
        v.show(text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TextView, context: Context) -> CGSize? {
        let w = min(max(proposal.width ?? Theme.readingWidth, 40), 4000)
        return CGSize(width: w, height: nsView.height(for: w))
    }

    final class TextView: NSTextView, NSTextViewDelegate {
        var edit: (() -> Void)?
        var tick: ((Int) -> Void)?
        /// Heights by width: SwiftUI asks for the same few again and again.
        private var measured: [CGFloat: CGFloat] = [:]
        private var marked: [NSRange] = []
        private var measuring = false

        static func make() -> TextView {
            // TextKit 1: exact heights at once, and these texts are short
            let v = TextView(usingTextLayoutManager: false)
            v.frame = NSRect(x: 0, y: 0, width: 400, height: 20)
            v.textContainer?.lineFragmentPadding = 0
            v.textContainer?.widthTracksTextView = false
            v.textContainer?.heightTracksTextView = false
            v.isEditable = false
            v.isSelectable = true
            v.drawsBackground = false
            v.textContainerInset = .zero
            v.isVerticallyResizable = false
            v.isHorizontallyResizable = false
            v.linkTextAttributes = [:]   // links bring their own look
            v.delegate = v
            return v
        }
        func show(_ text: NSAttributedString) {
            guard let textStorage, !textStorage.isEqual(to: text) else { return }
            mark([])
            textStorage.setAttributedString(text)
            measured = [:]
            needsDisplay = true
        }

        /// A red dotted line under the words the dictionary does not know, drawn on top of the text: showing it
        /// needs no new layout.
        func mark(_ ranges: [NSRange]) {
            guard ranges != marked, let layoutManager, let length = textStorage?.length else { return }
            for r in marked where NSMaxRange(r) <= length {
                layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: r)
                layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: r)
            }
            for r in ranges where NSMaxRange(r) <= length {
                layoutManager.addTemporaryAttributes([.underlineStyle: NSUnderlineStyle([.single, .patternDot]).rawValue,
                                                      .underlineColor: NSColor.systemRed], forCharacterRange: r)
            }
            marked = ranges
        }

        /// For the automatic tests: measure again.
        func forget() { measured = [:] }

        func height(for width: CGFloat) -> CGFloat {
            if let known = measured[width] { return known }
            guard let layoutManager, let textContainer else { return 0 }
            // the view answers a new width by sizing itself, which would put the old width back
            measuring = true
            defer { measuring = false }
            textContainer.size = NSSize(width: width, height: .greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: textContainer)
            let h = ceil(layoutManager.usedRect(for: textContainer).height)
            if measured.count > 40 { measured = [:] }
            measured[width] = h
            return h
        }

        override func setFrameSize(_ newSize: NSSize) {
            guard !measuring else { return }
            super.setFrameSize(newSize)
            fitContainer()
        }

        /// Measuring for another width leaves the text wrapped for that one: before drawing it goes back.
        private func fitContainer() {
            guard let textContainer, bounds.width > 40, abs(textContainer.size.width - bounds.width) > 0.5 else { return }
            textContainer.size = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        }

        override func viewWillDraw() {
            fitContainer()
            super.viewWillDraw()
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2, let edit { edit(); return }
            super.mouseDown(with: event)
        }

        /// One selection at a time: it goes when another text is clicked.
        override func resignFirstResponder() -> Bool {
            let ok = super.resignFirstResponder()
            if ok, selectedRange().length > 0 { setSelectedRange(NSRange(location: 0, length: 0)) }
            return ok
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let line = PageTextStyle.taskLine(link) else { return false }   // Bible passages open as usual
            tick?(line)
            return true
        }
    }
}
