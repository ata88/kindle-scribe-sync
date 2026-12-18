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
        // a column dark over most of the page is a margin line of the template, not writing –
        // left in, it would join every line of the page into one band
        for x in 0..<w {
            var n = 0
            for y in 0..<h where g.pixels[y * w + x] < inkThreshold { n += 1 }
            if n > h / 2 { for y in 0..<h { masked[y * w + x] = true } }
        }
        // long straight strokes (an underline, a ruled line, a line drawn across) are not
        // writing either: handwriting never runs this far without a break in one pixel row
        let longStroke = max(20, w / 8)
        var rowInk = [Int](repeating: 0, count: h)
        for y in 0..<h {
            var n = 0, run = 0, inRuns = 0
            for x in 0...w {
                let ink = x < w && g.pixels[y * w + x] < inkThreshold && !masked[y * w + x]
                if ink { n += 1; run += 1; continue }
                if run >= longStroke { inRuns += run }
                run = 0
            }
            n -= inRuns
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

    /// For each band: is there a skipped line in front of it? An entry is nil where the distance
    /// lies between one and two lines (then that place is left as the model read it); the whole
    /// result is nil when the bands cannot be lines of text (two of them within one line).
    public static func blankBefore(_ bands: [Band]) -> [Bool?]? {
        guard bands.count >= 3, let pitch = pitch(bands) else { return nil }
        var out: [Bool?] = [false]
        for (a, b) in zip(bands, bands.dropFirst()) {
            let ratio = (b.center - a.center) / pitch
            if ratio < 0.6 { return nil }                      // two bands within one line: not sure
            out.append(ratio >= 1.6 ? true : ratio > 1.45 ? nil : false)
        }
        return out
    }

    /// The common line distance – most steps are single lines. nil when there is none to be sure of.
    static func pitch(_ bands: [Band]) -> Double? {
        let steps = zip(bands, bands.dropFirst()).map { $1.center - $0.center }
        guard steps.count >= 2 else { return nil }
        let pitch = steps.sorted()[steps.count / 3]
        guard pitch > 4 else { return nil }
        // at least half of the steps must really be about one line apart
        let single = steps.filter { $0 / pitch > 0.8 && $0 / pitch < 1.25 }.count
        return single * 2 >= steps.count ? pitch : nil
    }

    static func isFigure(_ t: String) -> Bool { t.range(of: #"^\[\[Grafik \d+\]\]$"#, options: .regularExpression) != nil }
    static func isWritten(_ t: String) -> Bool {
        !t.isEmpty && !isFigure(t) && !MarkdownBlocks.isSeparator(t)
            && t.range(of: #"^\|[\s:|-]+\|$"#, options: .regularExpression) == nil   // a table's |---| line is not on paper
    }

    /// The transcript with the paper's blank lines, or nil when nothing can or needs to be changed.
    public static func apply(_ markdown: String, gray: InkDiff.Gray, figures: [NormRect]) -> String? {
        let lines = markdown.components(separatedBy: "\n")
        let written = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter(isWritten)
        let found = bands(gray, ignoring: figures)
        let blanks: [Bool?]
        if written.count == found.count, let b = blankBefore(found) {
            blanks = b
        } else if let b = titleOnly(written, found) {
            blanks = b
        } else {
            return nil
        }
        // what the transcript has now in front of each written line (a "---" stands for a blank line)
        var current: [Bool] = []
        var gap = false
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || MarkdownBlocks.isSeparator(t) { gap = true; continue }
            if isWritten(t) { current.append(gap && !current.isEmpty) }
            gap = false
        }
        var out: [String] = []
        var i = 0
        var pendingFigureGap = false
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || MarkdownBlocks.isSeparator(t) { continue }
            if isFigure(t) {
                if !out.isEmpty { out.append("") }
                out.append(line)
                pendingFigureGap = true
                continue
            }
            if isWritten(t) {
                let blank = i > 0 && (blanks[i] ?? current[i])
                if pendingFigureGap || blank { out.append("") }
                pendingFigureGap = false
                i += 1
            }
            out.append(line)
        }
        let result = out.joined(separator: "\n")
        return result == markdown ? nil : result
    }

    /// When the page as a whole cannot be matched line for line, its title still can: the topmost
    /// band is the first written line. Only the place right under the title is decided then (the
    /// model's favourite wrong blank line); everything else stays as it was read.
    /// A date written in the margin next to the title may come out as a line of its own – then the
    /// transcript has exactly one line more than the paper, and the title is its second line.
    static func titleOnly(_ written: [String], _ found: [Band]) -> [Bool?]? {
        guard found.count >= 3, written.count >= 2, let pitch = pitch(found) else { return nil }
        let ratio = (found[1].center - found[0].center) / pitch
        guard ratio >= 0.6 else { return nil }
        let below: Bool? = ratio >= 1.6 ? true : ratio > 1.45 ? nil : false
        var out = [Bool?](repeating: nil, count: written.count)
        out[0] = false
        let marginDate = #"^\**\d{1,2}[./-]\d{1,2}([./-]\d{2,4})?\**$"#
        if written.count == found.count + 1, written[0].range(of: marginDate, options: .regularExpression) != nil {
            out[1] = false            // date and title share the first line of the paper
            if written.count > 2 { out[2] = below }
        } else {
            out[1] = below
        }
        return out
    }
}
