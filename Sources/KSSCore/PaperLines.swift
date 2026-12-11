import Foundation

/// Blank lines as they are on the paper, measured on the page image.
///
/// The model decides on its own where a blank line goes – after an underlined title it likes to
/// add one even when the next line follows directly. The page image knows better: every written
/// line is a horizontal band of ink, and a skipped ruled line shows as a gap of about twice the
/// usual line distance. When the bands match the transcript line for line (and the handwriting is
/// regular enough to be sure), the transcript's blank lines are set to those of the paper.
/// Otherwise nothing is changed.
public enum PaperLines {
    public struct Band: Equatable, Sendable {
        public var top: Int
        public var bottom: Int
        public var center: Double { Double(top + bottom) / 2 }
        public var height: Int { bottom - top + 1 }
    }

    static let inkThreshold: UInt8 = 140

    /// The written lines on a page, top to bottom (sketches and ruled lines left out; an
    /// underline belongs to the line above it).
    public static func bands(_ g: InkDiff.Gray, ignoring boxes: [NormRect] = []) -> [Band] {
        let w = g.width, h = g.height
        guard w > 50, h > 50 else { return [] }
        // sketches are not lines of text
        var masked = [Bool](repeating: false, count: w * h)
        for b in boxes {
            let x0 = max(0, Int((b.x0 - 0.01) * Double(w))), x1 = min(w - 1, Int((b.x1 + 0.01) * Double(w)))
            let y0 = max(0, Int((b.y0 - 0.01) * Double(h))), y1 = min(h - 1, Int((b.y1 + 0.01) * Double(h)))
            guard x0 <= x1, y0 <= y1 else { continue }
            for y in y0...y1 { for x in x0...x1 { masked[y * w + x] = true } }
        }
        var rowInk = [Int](repeating: 0, count: h)
        for y in 0..<h {
            var n = 0
            for x in 0..<w where g.pixels[y * w + x] < inkThreshold && !masked[y * w + x] { n += 1 }
            // a dark row across most of the page is a ruled line of the template, not writing
            rowInk[y] = n > w * 55 / 100 ? 0 : n
        }
        let minInk = max(2, w / 400)
        var runs: [Band] = []
        var start: Int?
        var lastInk = -100
        let join = max(2, h / 400)
        for y in 0..<h {
            if rowInk[y] >= minInk {
                if start == nil { start = y } else if y - lastInk > join + 1 {
                    runs.append(Band(top: start!, bottom: lastInk)); start = y
                }
                lastInk = y
            }
        }
        if let s = start { runs.append(Band(top: s, bottom: lastInk)) }
        // specks
        runs = runs.filter { r in r.height >= 3 || (r.top...r.bottom).reduce(0) { $0 + rowInk[$1] } >= w / 100 }
        guard runs.count > 1 else { return runs }
        // thin bands right under a line (an underline, a stray descender) belong to that line
        let heights = runs.map(\.height).sorted()
        let typical = Double(heights[heights.count / 2])
        var merged: [Band] = []
        for r in runs {
            if var last = merged.last, Double(r.height) < typical * 0.45, Double(r.top - last.bottom) < typical * 0.8 {
                last.bottom = r.bottom
                merged[merged.count - 1] = last
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    /// For each band: is there a skipped line in front of it? nil when the line distances are too
    /// irregular to tell (then nothing should be changed).
    public static func blankBefore(_ bands: [Band]) -> [Bool]? {
        guard bands.count >= 3 else { return nil }
        let steps = zip(bands, bands.dropFirst()).map { $1.center - $0.center }
        let sorted = steps.sorted()
        let pitch = sorted[sorted.count / 3]   // the common line distance (most steps are single)
        guard pitch > 4 else { return nil }
        var out = [false]
        for s in steps {
            let ratio = s / pitch
            if ratio < 0.6 { return nil }                  // two bands within one line: not sure
            if ratio > 1.45 && ratio < 1.6 { return nil }  // neither one nor two lines: not sure
            out.append(ratio >= 1.6)
        }
        return out
    }

    /// The transcript with the paper's blank lines, or nil when it cannot be matched safely.
    public static func apply(_ markdown: String, gray: InkDiff.Gray, figures: [NormRect]) -> String? {
        let lines = markdown.components(separatedBy: "\n")
        func isFigure(_ t: String) -> Bool { t.range(of: #"^\[\[Grafik \d+\]\]$"#, options: .regularExpression) != nil }
        func isWritten(_ t: String) -> Bool {
            !t.isEmpty && !isFigure(t) && !MarkdownBlocks.isSeparator(t)
                && t.range(of: #"^\|[\s:|-]+\|$"#, options: .regularExpression) == nil   // a table's |---| line is not on paper
        }
        let written = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter(isWritten)
        let found = bands(gray, ignoring: figures)
        guard written.count == found.count, let blanks = blankBefore(found) else { return nil }
        var out: [String] = []
        var i = 0
        var pendingFigureGap = false
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if isFigure(t) {
                if !out.isEmpty { out.append("") }
                out.append(line)
                pendingFigureGap = true
                continue
            }
            if isWritten(t) {
                if pendingFigureGap || (i > 0 && blanks[i]) { out.append("") }
                pendingFigureGap = false
                i += 1
            }
            out.append(line)
        }
        let result = out.joined(separator: "\n")
        return result == markdown ? nil : result
    }
}
