import Foundation

/// A sermon as one HTML column for the Scribe. The app lays it out in a web view at the content
/// width, cuts it into pages between blocks (`.blk`) and adds margins, note lines and page numbers.
public enum SermonRenderer {
    public struct Context: Sendable {
        public var stamp: Date?
        public var notebookHint: String?
        public var english: Bool
        public var replacedOnChange: Bool
        /// Writing on the draft: tell how the notes come back.
        public var shareHint: Bool
        public init(stamp: Date?, notebookHint: String?, english: Bool, replacedOnChange: Bool, shareHint: Bool = false) {
            self.stamp = stamp; self.notebookHint = notebookHint; self.english = english; self.replacedOnChange = replacedOnChange
            self.shareHint = shareHint
        }
    }

    public static func html(_ s: Sermon, layout: SermonLayout, context c: Context) -> String {
        let width = ScribePage.contentWidth(layout.margin)
        let fs = layout.fontSize
        var body = ""

        // title block
        var kicker: [String] = []
        if let series = s.series { kicker.append(esc(series) + (s.seriesNumber.map { " · \(c.english ? "Part" : "Teil") \($0)" } ?? "")) }
        body += "<header class=\"blk cover\">"
        if !kicker.isEmpty { body += "<div class=\"kicker\">\(kicker.joined())</div>" }
        body += "<h1>\(esc(s.title))</h1>"
        let occ = s.occasions.map { o -> String in
            var parts: [String] = []
            if let d = o.date { parts.append(dateText(d, english: c.english)) } else if let t = o.dateText { parts.append(esc(t)) }
            if let v = o.venue { parts.append(esc(v)) }
            if let sv = o.service { parts.append(esc(sv)) }
            return parts.joined(separator: " · ")
        }.filter { !$0.isEmpty }
        if !occ.isEmpty { body += "<div class=\"meta\">\(occ.joined(separator: "<br>"))</div>" }
        let refs = s.tags.filter { $0.range(of: #"\d"#, options: .regularExpression) != nil }
        if !refs.isEmpty { body += "<div class=\"meta refs\">\(refs.map(esc).joined(separator: " · "))</div>" }
        if let d = s.description { body += "<p class=\"desc\">\(esc(d))</p>" }
        var stamp = c.english ? "From Logos" : "Aus Logos"
        if let st = c.stamp { stamp += c.english ? " · as of \(dateTimeText(st, english: true))" : " · Stand \(dateTimeText(st, english: false))" }
        body += "<div class=\"stamp\">\(stamp)</div>"
        if let nb = c.notebookHint {
            let hint = c.english
                ? "Notes on this sermon: notebook “\(esc(nb))” on the Scribe." + (c.replacedOnChange ? " This reading copy is replaced when the sermon changes." : "")
                : "Notizen zu dieser Predigt: Notizbuch „\(esc(nb))“ auf dem Scribe." + (c.replacedOnChange ? " Diese Lesekopie wird bei Änderungen ersetzt." : "")
            body += "<div class=\"hint\">✎ \(hint)</div>"
        } else if c.shareHint {
            let hint = c.english
                ? "Write right on the draft. Then on the Scribe: Share › Google Drive – Scribe Sync brings your notes to the sermon."
                : "Schreib direkt hinein. Danach auf dem Scribe: Teilen › Google Drive – Scribe Sync holt deine Notizen zur Predigt."
            body += "<div class=\"hint\">✎ \(hint)</div>"
        }
        body += "</header>"

        // blocks
        var section = [0, 0, 0, 0]
        var listNumber = 0
        var openNotes = false
        // ruled lines as elements (a transparent CSS gradient turns black in WebKit's PDF output)
        let notes = "<div class=\"blk notes\">" + String(repeating: "<div class=\"ln\"></div>", count: 5) + "</div>"
        // headings that carry their own numbers ("1. Der Hirte …") get no second number
        let ownNumbers = s.blocks.contains { b in
            if case .heading = b.kind { return b.plainText.range(of: #"^\s*(\d+|[IVXLC]+)[.)]\s"#, options: .regularExpression) != nil }
            return false
        }
        let numbering = layout.numberSections && !ownNumbers
        for b in s.blocks {
            if case .number = b.kind {} else { listNumber = 0 }
            let content = b.paragraphs.map(inline).filter { !$0.isEmpty }
            if content.isEmpty && b.reference == nil { continue }
            let indent = b.indent > 0 ? " style=\"margin-left:\(min(b.indent, 6) * 14)px\"" : ""
            switch b.kind {
            case .heading(let level):
                if level == 1 && layout.noteSpace && openNotes { body += notes }
                if level == 1 { openNotes = true }
                section[level - 1] += 1
                for i in level..<section.count { section[i] = 0 }
                let num = numbering ? "<span class=\"num\">\(section[0..<level].map(String.init).joined(separator: "."))</span>" : ""
                body += "<h\(level + 1) class=\"blk h\">\(num)\(content.joined(separator: " "))</h\(level + 1)>"
            case .bullet:
                body += content.map { "<div class=\"blk li\"\(indent)><span class=\"mk\">•</span><span>\($0)</span></div>" }.joined()
            case .number:
                listNumber += 1
                body += "<div class=\"blk li\"\(indent)><span class=\"mk\">\(listNumber).</span><span>\(content.joined(separator: "<br>"))</span></div>"
            case .quote:
                body += "<blockquote class=\"blk\">\(content.map { "<p>\($0)</p>" }.joined())</blockquote>"
            case .passage:
                let head = [b.reference.map(esc), b.source.map { "<span class=\"src\">\(esc($0))</span>" }].compactMap { $0 }.joined(separator: " ")
                body += "<div class=\"blk passage\">" + (head.isEmpty ? "" : "<div class=\"ref\">\(head)</div>")
                    + content.map { "<p>\($0)</p>" }.joined() + "</div>"
            case .clipping:
                let src = [b.source, b.reference].compactMap { $0 }.map(esc).joined(separator: ", ")
                body += "<div class=\"blk clip\">\(content.map { "<p>\($0)</p>" }.joined())"
                    + (src.isEmpty ? "" : "<div class=\"src\">— \(src)</div>") + "</div>"
            case .illustration:
                body += "<div class=\"blk illu\"><div class=\"label\">\(c.english ? "Illustration" : "Illustration")</div>"
                    + content.map { "<p>\($0)</p>" }.joined() + "</div>"
            case .prompt:
                body += content.map { "<p class=\"blk prompt\"\(indent)>\($0)</p>" }.joined()
            case .paragraph:
                body += content.map { "<p class=\"blk\"\(indent)>\($0)</p>" }.joined()
            }
        }
        if layout.noteSpace { body += notes }

        let css = """
        @font-face { font-family: Body; src: local("Charter"), local("Charter Roman"), local("Iowan Old Style"), local("Georgia"); }
        * { box-sizing: border-box; }
        html, body { margin: 0; padding: 0; background: #fff; color: #000; }
        body { width: \(Int(width))px; font: \(fs)px/1.5 "Charter", "Iowan Old Style", Georgia, serif;
               -webkit-font-smoothing: antialiased; hyphens: auto; -webkit-hyphens: auto; text-align: left; }
        p { margin: 0 0 \(fs * 0.6)px; }
        .cover { padding-bottom: \(fs * 0.9)px; margin-bottom: \(fs * 1.1)px; border-bottom: 1.2px solid #000; }
        .kicker { font: 600 \(fs * 0.78)px/1.3 "Avenir Next", "Helvetica Neue", sans-serif; letter-spacing: .08em;
                  text-transform: uppercase; margin-bottom: 4px; }
        h1 { font: 700 \(fs * 1.9)px/1.15 "Avenir Next", "Helvetica Neue", sans-serif; margin: 0 0 8px; letter-spacing: -.01em; }
        .meta { font: \(fs * 0.86)px/1.45 "Avenir Next", "Helvetica Neue", sans-serif; margin-top: 3px; }
        .refs { font-weight: 600; }
        .desc { font-style: italic; margin-top: 8px; }
        .stamp { font: \(fs * 0.74)px/1.4 "Avenir Next", "Helvetica Neue", sans-serif; margin-top: 8px; color: #333; }
        .hint { font: \(fs * 0.78)px/1.4 "Avenir Next", "Helvetica Neue", sans-serif; margin-top: 8px; padding: 5px 8px;
                border: 1px solid #000; border-radius: 4px; }
        h2, h3, h4, h5 { font-family: "Avenir Next", "Helvetica Neue", sans-serif; line-height: 1.25; margin: \(fs * 1.3)px 0 \(fs * 0.5)px; }
        h2 { font-size: \(fs * 1.35)px; font-weight: 700; }
        h3 { font-size: \(fs * 1.15)px; font-weight: 700; }
        h4, h5 { font-size: \(fs * 1.02)px; font-weight: 600; }
        .num { display: inline-block; min-width: \(fs * 1.6)px; margin-right: 4px; font-weight: 700; }
        .li { display: flex; gap: 6px; margin: 0 0 \(fs * 0.35)px; }
        .mk { flex: none; min-width: \(fs * 1.1)px; font-weight: 600; }
        blockquote { margin: 0 0 \(fs * 0.7)px; padding: 0 0 0 10px; border-left: 2px solid #000; font-style: italic; }
        .passage { margin: \(fs * 0.4)px 0 \(fs * 0.8)px; padding: 6px 10px; border-left: 3px solid #000; background: #f1f1f1; }
        .passage .ref { font: 700 \(fs * 0.86)px/1.3 "Avenir Next", "Helvetica Neue", sans-serif; margin-bottom: 3px; }
        .passage p { margin-bottom: \(fs * 0.3)px; }
        .src { font: 500 \(fs * 0.76)px/1.3 "Avenir Next", "Helvetica Neue", sans-serif; }
        .clip { margin: \(fs * 0.4)px 0 \(fs * 0.8)px; padding-left: 10px; border-left: 1.5px solid #000; }
        .clip p { font-style: italic; }
        .illu { margin: \(fs * 0.4)px 0 \(fs * 0.8)px; padding: 6px 9px; border: 1px solid #000; border-radius: 5px; }
        .illu .label { font: 700 \(fs * 0.7)px/1.3 "Avenir Next", "Helvetica Neue", sans-serif; text-transform: uppercase;
                       letter-spacing: .08em; margin-bottom: 3px; }
        .prompt { font-style: italic; }
        .notes { margin: \(fs * 0.6)px 0 \(fs)px; }
        .notes .ln { height: \(fs * 1.9)px; border-bottom: 0.8px solid #9a9a9a; }
        u { text-decoration-thickness: 1px; text-underline-offset: 2px; }
        """
        return "<!doctype html><html lang=\"\(c.english ? "en" : "de")\"><head><meta charset=\"utf-8\"><title>\(esc(s.title))</title><style>\(css)</style></head><body>\(body)</body></html>"
    }

    static func inline(_ runs: [InlineRun]) -> String {
        runs.map { r in
            var t = esc(r.text).replacingOccurrences(of: "\n", with: "<br>")
            if r.underline { t = "<u>\(t)</u>" }
            if r.italic { t = "<em>\(t)</em>" }
            if r.bold { t = "<strong>\(t)</strong>" }
            return t
        }.joined().trimmingCharacters(in: .whitespaces)
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func dateText(_ d: Date, english: Bool) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: english ? "en_US" : "de_DE")
        f.setLocalizedDateFormatFromTemplate("EEEdMMMMyyyy")
        return f.string(from: d)
    }

    static func dateTimeText(_ d: Date, english: Bool) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: english ? "en_US" : "de_DE")
        f.setLocalizedDateFormatFromTemplate("dMMMyyyyHHmm")
        return f.string(from: d)
    }

    /// The sermon as Markdown (copying, search).
    public static func markdown(_ s: Sermon) -> String {
        var out = ["# " + s.title]
        var n = 0
        for b in s.blocks {
            let text = b.paragraphs.map { $0.map { r -> String in
                var t = r.text
                if r.bold { t = "**\(t)**" }
                if r.italic { t = "*\(t)*" }
                return t
            }.joined() }.joined(separator: "\n")
            if case .number = b.kind {} else { n = 0 }
            let ind = String(repeating: "  ", count: max(0, b.indent))
            switch b.kind {
            case .heading(let l): out.append(String(repeating: "#", count: l + 1) + " " + text)
            case .bullet: out.append(ind + "- " + text)
            case .number: n += 1; out.append(ind + "\(n). " + text)
            case .quote, .clipping: out.append("> " + text.replacingOccurrences(of: "\n", with: "\n> "))
            case .passage: out.append("> **\(b.reference ?? "")** " + text)
            case .illustration, .prompt, .paragraph: out.append(ind + text)
            }
        }
        return out.joined(separator: "\n\n")
    }
}

/// Where to cut the laid-out column into pages: between blocks, never right after a heading,
/// inside a block only when it is taller than a page – and then between two lines.
public enum SermonPagination {
    public struct Block: Sendable {
        public var top: Double
        public var bottom: Double
        public var isHeading: Bool
        /// Bottom edges of the block's lines (for cutting inside a very tall block).
        public var lineBottoms: [Double]
        public init(top: Double, bottom: Double, isHeading: Bool = false, lineBottoms: [Double] = []) {
            self.top = top; self.bottom = bottom; self.isHeading = isHeading; self.lineBottoms = lineBottoms
        }
    }

    /// Page ranges (start, end) covering 0…total.
    public static func pages(_ blocks: [Block], total: Double, pageHeight: Double) -> [(Double, Double)] {
        guard total > 0, pageHeight > 10 else { return [(0, max(total, 1))] }
        var ranges: [(Double, Double)] = []
        var start = 0.0
        var i = 0
        let sorted = blocks.sorted { $0.top < $1.top }
        while start < total - 0.5 {
            let limit = start + pageHeight
            if limit >= total { ranges.append((start, total)); break }
            // advance to the first block that does not fit
            while i < sorted.count && sorted[i].bottom <= limit { i += 1 }
            var cut = limit
            if i < sorted.count {
                let b = sorted[i]
                cut = max(b.top, start)
                // a heading stays with what follows it
                var j = i - 1
                while j >= 0 && sorted[j].isHeading && sorted[j].top > start { cut = sorted[j].top; j -= 1 }
                if cut <= start + 1 {
                    // the block alone is taller than a page: cut between two of its lines
                    cut = b.lineBottoms.filter { $0 > start + 1 && $0 <= limit }.max() ?? limit
                }
            }
            ranges.append((start, cut))
            start = cut
            // blocks that now start on the next page are looked at again
            while i > 0 && sorted[i - 1].bottom > start { i -= 1 }
        }
        return ranges
    }
}
