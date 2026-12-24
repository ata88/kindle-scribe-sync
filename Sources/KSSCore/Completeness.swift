import Foundation

/// Is everything on the page in the transcript?
///
/// The model sometimes stops in the middle of a page, or leaves a part of it out, without saying so. The page
/// image shows it: every written row of the paper needs text of about its length. The lines of the transcript
/// are laid over the rows in their order; rows left over, several in a row, are writing nobody has read.
public enum Completeness {
    /// Does the text leave out a part of what is written? `usual`: the writer's own characters per line
    /// distance (see `density`), known once a few pages were read.
    ///
    /// Measured on 660 generated pages in eleven handwritings: a missing half is noticed on 97 of 100 pages,
    /// a missing third on 80; 1 to 3 of 100 complete pages are suspected without need, which costs a second look.
    public static func isDoubtful(_ markdown: String, gray: InkDiff.Gray, figures: [NormRect], usual: Double?) -> Bool {
        if let usual, let own = density(markdown, gray: gray, figures: figures), own < 0.75 * usual { return true }
        return !gaps(markdown, gray: gray, figures: figures, density: usual).isEmpty
    }

    /// How much is written on the page, in line distances laid end to end; nil when there is too little to tell.
    public static func amount(_ gray: InkDiff.Gray, figures: [NormRect]) -> Double? {
        guard let ink = PaperLines.Ink(gray, ignoring: figures), let pitch = pitch(ink) else { return nil }
        let rows = written(ink, pitch: pitch)
        return rows.count >= 4 ? rows.reduce(0) { $0 + $1.width } : nil
    }

    public static func characters(_ markdown: String) -> Double {
        Double(PaperLines.Transcript(markdown).lines.reduce(0) { $0 + ($1.raw.contains("(leere Seite)") ? 0 : $1.length) })
    }

    /// Characters per line distance.
    public static func density(_ markdown: String, gray: InkDiff.Gray, figures: [NormRect]) -> Double? {
        amount(gray, figures: figures).map { characters(markdown) / $0 }
    }

    /// The writer's usual density: the middle one of the pages read so far.
    public static func usual(_ pages: [Double]) -> Double? {
        pages.count >= 4 ? pages.sorted()[pages.count / 2] : nil
    }

    /// The page in two or three parts, cut where nothing is written: a part the model cannot skip.
    /// `gap`: a line is free in front of the part.
    public static func parts(_ gray: InkDiff.Gray) -> [(top: Double, bottom: Double, gap: Bool)] {
        guard let ink = PaperLines.Ink(gray, ignoring: []), let pitch = pitch(ink) else { return [] }
        let rows = written(ink, pitch: pitch), h = Double(ink.height)
        guard rows.count >= 2 else { return [] }
        let count = rows.count > 14 ? 3 : 2
        var cuts: [(y: Double, gap: Bool)] = []
        for k in 1..<count {
            let ideal = Double(rows.count * k) / Double(count)
            // the widest space between two rows near the ideal place
            func rank(_ i: Int) -> Double { min(2.2, (rows[i].y - rows[i - 1].y) / pitch) - 0.25 * abs(Double(i) - ideal) }
            let at = (1..<rows.count).max { rank($0) < rank($1) }!
            let a = Int(rows[at - 1].y), b = Int(rows[at].y)
            // the pixel row with the least ink in between
            let middle = Double(a + b) / 2
            let y = (a...b).min { (ink.rows[$0], abs(Double($0) - middle)) < (ink.rows[$1], abs(Double($1) - middle)) }!
            if cuts.last.map({ Double(y) > $0.y + pitch }) ?? true { cuts.append((Double(y), Double(b - a) > 1.5 * pitch)) }
        }
        var out: [(top: Double, bottom: Double, gap: Bool)] = [], top = 0.0, gap = false
        for c in cuts + [(h, false)] { out.append((top / h, c.y / h, gap)); top = c.y; gap = c.gap }
        return out
    }

    /// A part of the page that is missing in the transcript.
    public struct Gap: Equatable, Sendable {
        /// Number of written lines of the transcript above it (0: the page begins with it).
        public var afterLine: Int
        /// Top and bottom on the page, 0…1.
        public var top, bottom: Double
        public var rows: Int
    }

    /// The line distance of the page, from the image alone: a text with half of the page missing would suggest a wrong one.
    static func pitch(_ ink: PaperLines.Ink) -> Double? {
        if let p = ink.ruledPitch { return p }
        let h = ink.height
        var sum = [0.0]
        for v in ink.rows { sum.append(sum.last! + v.squareRoot()) }
        var best: (score: Double, pitch: Double)?
        for p in ink.pitches() {
            let r = max(1, Int(0.17 * p))
            func at(_ y: Double) -> Double {
                let a = max(0, Int(y) - r), b = min(h, Int(y) + r + 1)
                return b > a ? (sum[b] - sum[a]) / Double(b - a) : 0
            }
            // much on the lines, little between them: twice the distance has writing in between, half has empty lines
            for q in stride(from: 0.96 * p, through: 1.04 * p, by: max(0.1, 0.01 * p)) {
                for start in stride(from: 0, to: q, by: q / 16) {
                    var on = 0.0, y = start
                    while y < Double(h) { on += at(y) - at(y + q / 2); y += q }
                    if best == nil || on > best!.score { best = (on, q) }
                }
            }
        }
        return best?.pitch
    }

    struct Row { var y: Double, width: Double }

    public static func gaps(_ markdown: String, gray: InkDiff.Gray, figures: [NormRect], density: Double? = nil) -> [Gap] {
        let page = PaperLines.Transcript(markdown)
        guard let ink = PaperLines.Ink(gray, ignoring: figures) else { return [] }
        let blank = page.lines.isEmpty || page.lines.allSatisfy { $0.raw.contains("(leere Seite)") }
        guard let pitch = pitch(ink) else { return [] }
        let rows = written(ink, pitch: pitch)
        guard rows.count >= 2 else { return [] }
        // a date in the margin and the title next to it are one row of the paper
        var texts: [(length: Double, lines: Int)] = []
        if !blank {
            for i in page.lines.indices {
                if page.sharesRow(i), !texts.isEmpty { texts[texts.count - 1].length += Double(page.lines[i].length); texts[texts.count - 1].lines += 1 }
                else { texts.append((Double(page.lines[i].length), 1)) }
            }
        }
        let missed = unread(rows.map(\.width), texts.map(\.length), density: density).missed
        var out: [Gap] = [], i = 0
        while i < rows.count {
            guard let after = missed[i] else { i += 1; continue }
            var j = i
            while j + 1 < rows.count, missed[j + 1] == after { j += 1 }
            let part = rows[i...j]
            if part.count >= 2, part.reduce(0, { $0 + $1.width }) >= 5 {
                let h = Double(ink.height)
                out.append(Gap(afterLine: texts.prefix(after).reduce(0) { $0 + $1.lines },
                               top: max(0, (rows[i].y - 0.75 * pitch) / h), bottom: min(1, (rows[j].y + 0.75 * pitch) / h), rows: part.count))
            }
            i = j + 1
        }
        return out
    }

    /// The rows of the paper that are written on, with the width of the writing in line distances.
    static func written(_ ink: PaperLines.Ink, pitch: Double) -> [Row] {
        let w = ink.width, h = ink.height, half = Int(0.3 * pitch)
        // ink per pixel row, smoothed over the height of small letters; its peaks are the rows
        var sum = [0.0]
        for v in ink.rows { sum.append(sum.last! + v.squareRoot()) }
        let r = max(1, Int(0.2 * pitch))
        let smooth = (0..<h).map { (y: Int) -> Double in
            let a = max(0, y - r), b = min(h, y + r + 1)
            return (sum[b] - sum[a]) / Double(2 * r + 1)
        }
        let sorted = smooth.filter { $0 > 0.3 }.sorted()
        guard sorted.count > 4 else { return [] }
        let dense = sorted[sorted.count * 9 / 10]
        let order = (0..<h).sorted { (a: Int, b: Int) -> Bool in smooth[a] != smooth[b] ? smooth[a] > smooth[b] : a < b }
        var out: [Row] = [], taken = [Bool](repeating: false, count: h)
        for y in order where !taken[y] {
            guard smooth[y] > 0.16 * dense else { break }
            for k in max(0, y - Int(0.62 * pitch))...min(h - 1, y + Int(0.62 * pitch)) { taken[k] = true }
            // columns with ink on this row; the spaces between words belong to the writing
            var width = 0, last = -1
            for x in 0..<w {
                var dark = false
                for q in max(0, y - half)...min(h - 1, y + half) where ink.written[q * w + x] { dark = true; break }
                guard dark else { continue }
                width += last >= 0 && Double(x - last) < 0.7 * pitch ? x - last : 1
                last = x
            }
            if Double(width) > 0.3 * pitch { out.append(Row(y: Double(y), width: Double(width) / pitch)) }
        }
        return out.sorted { $0.y < $1.y }
    }

    /// For each row nil when a text accounts for it, else how many texts stand above it.
    static func unread(_ rows: [Double], _ texts: [Double], density: Double?) -> (missed: [Int?], density: Double) {
        guard !texts.isEmpty else { return (Array(repeating: 0, count: rows.count), 0) }
        var best: (cost: Double, missed: [Int?])?, found = 0.0
        for k in 0...24 {   // characters per line distance, from very wide to very narrow handwriting
            let c = 1.1 * pow(4.6 / 1.1, Double(k) / 24)
            var r = lay(rows, texts.map { $0 / c })
            let x = Foundation.log(c / (density ?? typical)) / (density == nil ? 0.4 : 0.15)
            r.cost += x * x / 2 * prior
            if best == nil || r.cost < best!.cost { best = r; found = c }
        }
        return (best!.missed, found)
    }
    private static let typical = 2.3, prior = 0.6, skip = 0.55

    private static func lay(_ rows: [Double], _ texts: [Double]) -> (cost: Double, missed: [Int?]) {
        let n = rows.count, m = texts.count, inf = Double.infinity
        var cost = [[Double]](repeating: [Double](repeating: inf, count: m + 1), count: n + 1)
        var step = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)   // rows taken; 0: row unread, -1: text without a row
        cost[0][0] = 0
        for i in 0...n {
            for j in 0...m {
                if i == 0 && j == 0 { continue }
                var v = inf, s = 0
                if i > 0 { let x = cost[i - 1][j] + skip * min(1, 0.4 + rows[i - 1] / 8); if x < v { v = x; s = 0 } }
                if j > 0 { let x = cost[i][j - 1] + 0.9; if x < v { v = x; s = -1 } }
                if i > 0, j > 0 {
                    var width = 0.0
                    for r in 1...min(i, 12) {
                        width += rows[i - r]
                        if width > 2 * texts[j - 1] + 3 { break }
                        guard cost[i - r][j - 1] < inf else { continue }
                        let off = abs(Foundation.log((width + 0.5) / (texts[j - 1] + 0.5)))
                        let x = cost[i - r][j - 1] + min(2, off * off * 2.5) + 0.12 * Double(r - 1)
                        if x < v { v = x; s = r }
                    }
                }
                cost[i][j] = v; step[i][j] = s
            }
        }
        var missed = [Int?](repeating: nil, count: n), i = n, j = m
        while i > 0 || j > 0 {
            switch step[i][j] {
            case 0: i -= 1; missed[i] = j
            case -1: j -= 1
            case let r: i -= r; j -= 1
            }
        }
        return (cost[n][m], missed)
    }
}
