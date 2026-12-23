import Foundation

/// List marks as they are written by hand – a dot, a dash, a small circle – and as the model writes them down.
/// A dot drawn low on the line often comes back as a full stop (". Gottes Wort"), for the whole page at once;
/// that is no list in Markdown, and the page loses its bullets. Here such lines become "- …" again.
public enum ListMarks {
    /// Never anything but a list mark at the start of a line.
    nonisolated(unsafe) private static let certain = /^(?:[·∙⋅●○◦‣▪▫■►▸➤]\s*|•(?=\S)|\.\s+)(?=[^\s.])/
    /// A dash, or a mark without a space behind it: a list when more than one line begins like that.
    nonisolated(unsafe) private static let likely = /^(?:[–—‒]\s+|[-–—.](?=\p{L})|\*(?=\p{L}[^*]*$))/

    public static func normalized(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        var marks: [(line: Int, rest: String, sure: Bool)] = []
        for (i, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.contains(where: { $0.isLetter || $0.isNumber }), !MarkdownBlocks.isSeparator(t) else { continue }
            if let m = t.prefixMatch(of: certain) { marks.append((i, String(t[m.range.upperBound...]), true)) }
            else if let m = t.prefixMatch(of: likely) { marks.append((i, String(t[m.range.upperBound...]), false)) }
        }
        guard !marks.isEmpty else { return text }
        var out = lines
        for m in marks where m.sure || marks.count > 1 {
            out[m.line] = lines[m.line].prefix { $0 == " " || $0 == "\t" } + "- " + m.rest
        }
        return out.joined(separator: "\n")
    }

    // MARK: marks the model left out

    /// The transcript with a "- " where the page has a list mark in front of a line and the model wrote none,
    /// or nil when nothing needs to be changed. A mark is small, stands on its own in the middle of the line,
    /// a little in front of the text – and has another one like it above or below: one alone proves nothing.
    ///
    /// Measured on 1,410 generated pages in eleven handwritings: 86 of 100 marks are found, none is made up
    /// on pages without a list, and on pages with one 7 of 1,000 other lines get a mark.
    public static func fromPaper(_ markdown: String, gray: InkDiff.Gray, figures: [NormRect]) -> String? {
        let page = PaperLines.Transcript(markdown)
        // the model loses the marks of a whole page or none: where it wrote some, the other lines have none
        guard page.lines.filter(mayMissMark).count >= 2, !page.lines.contains(where: isListItem),
              let ink = PaperLines.Ink(gray, ignoring: figures), let place = PaperLines.place(page, ink) else { return nil }
        let marks = page.lines.indices.map { i in mark(ink, row: place.rows[i], pitch: place.pitch, line: i) }
        var missing = Set<Int>()
        for i in page.lines.indices where mayMissMark(page.lines[i]) {
            guard let m = marks[i] else { continue }
            let alike = page.lines.indices.contains { j in
                guard j != i, abs(j - i) <= 8, !page.lines[j].isTitle, let other = marks[j] else { return false }
                return abs(other.x - m.x) < 0.45 && abs(other.width - m.width) < 0.12 && abs(other.height - m.height) < 0.12
                    && abs(other.middle - m.middle) < 0.2
            }
            if alike { missing.insert(i) }
        }
        guard missing.count >= 2 else { return nil }
        // now that it is known what the marks of this page look like and where they are, look closer at the rest
        let known = missing.compactMap { marks[$0] }
        for i in page.lines.indices where mayMissMark(page.lines[i]) && !missing.contains(i) {
            guard let near = known.indices.min(by: { abs(known[$0].line - i) < abs(known[$1].line - i) }) else { continue }
            if mark(ink, row: place.rows[i], pitch: place.pitch, line: i, like: known[near]) != nil { missing.insert(i) }
        }
        // the lines of the transcript in their order: blank lines and sketches in between stay where they are
        var n = 0
        let raws = page.lines.map(\.raw)
        return markdown.components(separatedBy: "\n").map { line in
            guard n < raws.count, line == raws[n] else { return line }
            defer { n += 1 }
            guard missing.contains(n) else { return line }
            return line.prefix { $0 == " " || $0 == "\t" } + "- " + line.trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }

    private static func isListItem(_ l: PaperLines.Transcript.Line) -> Bool {
        l.raw.trimmingCharacters(in: .whitespaces).prefixMatch(of: /[-*•]\s/) != nil
    }

    private static func mayMissMark(_ l: PaperLines.Transcript.Line) -> Bool {
        guard !l.isTitle, !l.isDate, !l.isDated else { return false }
        let t = l.raw.trimmingCharacters(in: .whitespaces)
        return t.first.map { $0.isLetter || $0.isNumber || "\"„“(".contains($0) } == true
            && t.prefixMatch(of: /\d+[.)]\s/) == nil && t != "(leere Seite)"
    }

    /// A list mark, measured in line distances.
    private struct Mark { var line: Int, x, width, height, middle: Double }
    private struct Shape { var x0: Int, x1: Int, y0: Int, y1: Int, area: Int }

    /// Where the list mark in front of the text on this row begins, if there is one.
    private static func mark(_ ink: PaperLines.Ink, row: Double, pitch: Double, line: Int, like known: Mark? = nil) -> Mark? {
        let w = ink.width, top = max(0, Int(row - 0.62 * pitch)), bottom = min(ink.height - 1, Int(row + 0.62 * pitch))
        guard bottom > top else { return nil }
        // connected strokes on this row, from the left
        let rows = bottom - top + 1
        var seen = [Bool](repeating: false, count: w * rows)
        var shapes: [Shape] = []
        var stack: [(Int, Int)] = []
        for x in 0..<w {
            for y in 0..<rows where !seen[y * w + x] && ink.written[(y + top) * w + x] {
                var s = Shape(x0: x, x1: x, y0: y, y1: y, area: 0)
                seen[y * w + x] = true
                stack.append((x, y))
                while let (a, b) = stack.popLast() {
                    s.area += 1
                    s.x0 = min(s.x0, a); s.x1 = max(s.x1, a); s.y0 = min(s.y0, b); s.y1 = max(s.y1, b)
                    for (c, d) in [(a - 1, b - 1), (a, b - 1), (a + 1, b - 1), (a - 1, b), (a + 1, b), (a - 1, b + 1), (a, b + 1), (a + 1, b + 1)]
                    where c >= 0 && c < w && d >= 0 && d < rows && !seen[d * w + c] && ink.written[(d + top) * w + c] {
                        seen[d * w + c] = true
                        stack.append((c, d))
                    }
                }
                // tails and tops of the lines above and below, specks
                let middle = Double(s.y0 + s.y1) / 2 / pitch - (row - Double(top)) / pitch
                if s.area >= 5, abs(middle) < 0.42 { shapes.append(s) }
            }
        }
        shapes.sort { $0.x0 < $1.x0 }
        for (n, s) in shapes.enumerated() {
            let width = Double(s.x1 - s.x0 + 1) / pitch, height = Double(s.y1 - s.y0 + 1) / pitch
            let middle = (Double(s.y0 + s.y1) / 2 + Double(top) - row) / pitch, x = Double(s.x0) / pitch
            if let known {
                if x < known.x - 0.5 { continue }     // something in the margin
                guard x < known.x + 0.5 else { return nil }
                guard abs(width - known.width) < 0.06, abs(height - known.height) < 0.06, abs(middle - known.middle) < 0.25 else { continue }
            } else {
                guard n == 0, width < 0.5, height < 0.3, middle > -0.24, middle < 0.36 else { return nil }
            }
            // what follows is writing: clearly higher than the mark, with a little room in between
            guard let next = shapes.dropFirst(n + 1).first else { return nil }
            let gap = Double(next.x0 - s.x1) / pitch
            guard gap > (known == nil ? 0.1 : 0.04), gap < 1.3 else { return nil }
            let text = shapes.dropFirst(n + 1).prefix { Double($0.x0 - next.x0) < 1.5 * pitch }
            let tall = text.map { Double($0.y1 - $0.y0 + 1) / pitch }.max() ?? 0
            guard tall > 0.33, tall > 1.5 * height else { return nil }
            return Mark(line: line, x: x, width: width, height: height, middle: middle)
        }
        return nil
    }
}
