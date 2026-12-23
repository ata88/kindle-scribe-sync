import Foundation

/// Blank lines as they are on the paper, measured on the page image.
///
/// The model decides on its own where a blank line goes – under a title it adds one most of the
/// time, because Markdown is usually written that way. The page image knows better. Counting
/// separate bands of ink does not work on real handwriting (the tails of one line reach into the
/// next), so the transcript is laid over the page instead: every line of text gets a row on the
/// paper, neighbouring rows are one line distance apart, and where two rows are only plausible
/// two distances apart – with nothing written between them – a line was skipped. All rows sit on
/// the same grid, the lines of the paper; a paragraph takes as many rows as its text needs, and a
/// date in the margin shares its row with the title next to it, in every entry of the page.
///
/// What counts as evidence: a row should hold about as much ink as its text is long; text on a row
/// without ink is as good as impossible; ink no line of text accounts for is a mistake; the model's
/// own blank lines are believed above a new entry, a little in running text, and not under a title.
public enum PaperLines {
    static let inkThreshold: UInt8 = 140

    /// The transcript with the paper's blank lines, or nil when nothing needs to be changed.
    public static func apply(_ markdown: String, gray: InkDiff.Gray, figures: [NormRect]) -> String? {
        let page = Transcript(markdown)
        guard page.lines.count >= 2 else { return nil }
        let blanks: [Bool]
        if let ink = Ink(gray, ignoring: figures), let found = align(page, ink) {
            blanks = found
        } else {
            // the page says nothing: only the blank line the model adds under a title is taken out
            blanks = page.lines.indices.map { page.lines[$0].blankBefore && !page.followsTitle($0) }
        }
        let result = page.rebuilt(blanks)
        return result == markdown ? nil : result
    }

    /// The same for a text the user corrected: blank lines they added or removed stay theirs, those
    /// they left as the model (`reading`) had set them follow the paper.
    public static func apply(corrected: String, reading: String, gray: InkDiff.Gray, figures: [NormRect]) -> String? {
        guard let fixed = apply(corrected, gray: gray, figures: figures) else { return nil }
        let user = Transcript(corrected), paper = Transcript(fixed), model = Transcript(reading)
        guard user.lines.count == paper.lines.count else { return nil }
        let source = counterparts(user.lines.map(\.raw), model.lines.map(\.raw))
        let blanks = user.lines.indices.map { i -> Bool in
            let own = user.lines[i].blankBefore
            guard i > 0, let a = source[i - 1], let b = source[i], b == a + 1, model.lines[b].blankBefore == own else { return own }
            return paper.lines[i].blankBefore
        }
        let result = user.rebuilt(blanks)
        return result == corrected ? nil : result
    }

    /// For each line of `new` the line of `old` it came from: equal lines, and between them edited
    /// lines one by one where as many were taken out as put in.
    static func counterparts(_ new: [String], _ old: [String]) -> [Int?] {
        if new.count == old.count { return Array(old.indices) }
        var removed = Set<Int>(), inserted = Set<Int>()
        for c in new.difference(from: old) {
            switch c {
            case .remove(let i, _, _): removed.insert(i)
            case .insert(let i, _, _): inserted.insert(i)
            }
        }
        var out = [Int?](repeating: nil, count: new.count)
        var i = 0, j = 0
        while i < new.count || j < old.count {
            let i0 = i, j0 = j
            while i < new.count, inserted.contains(i) { i += 1 }
            while j < old.count, removed.contains(j) { j += 1 }
            if i - i0 == j - j0 { for k in 0..<(i - i0) { out[i0 + k] = j0 + k } }
            if i < new.count, j < old.count { out[i] = j; i += 1; j += 1 }
        }
        return out
    }

    // MARK: the transcript

    struct Transcript {
        struct Line {
            var raw: String
            var blankBefore: Bool
            /// Sketches between the previous line and this one (with their placeholder lines).
            var figuresBefore: [String]
            /// Lines that are not on the paper (a table's |---|) and stay right in front of this one.
            var attached: [String]
            var isTitle: Bool
            var isDate: Bool
            /// Begins with a date: "11.12.26 Psalm 115".
            var isDated: Bool
            /// Written characters – how much ink to expect.
            var length: Int
        }
        var lines: [Line] = []
        var trailing: [String] = []

        init(_ markdown: String) {
            var gap = false
            var figures: [String] = [], attached: [String] = []
            for raw in markdown.components(separatedBy: "\n") {
                let t = raw.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || MarkdownBlocks.isSeparator(t) { gap = true; continue }
                if t.range(of: #"^\[\[Grafik \d+\]\]$"#, options: .regularExpression) != nil { figures.append(raw); gap = false; continue }
                if t.range(of: #"^\|[\s:|-]+\|$"#, options: .regularExpression) != nil { attached.append(raw); continue }
                let isTitle = t.hasPrefix("#") || t.range(of: #"^\*\*[^*]+\*\*:?$"#, options: .regularExpression) != nil
                let text = t.replacingOccurrences(of: #"^(#+|[-*•]|\d+[.)])\s+|\*\*|\[[ xX]\]\s|\|"#, with: "", options: .regularExpression)
                let isDate = text.range(of: #"^\D{0,4}\d{1,2}\s?[./-]\s?\d{1,2}\s?([./-]\s?(\d{2,4})?)?$"#, options: .regularExpression) != nil
                let isDated = text.range(of: #"^\d{1,2}\s?[./]\s?\d{1,2}\s?[./]\s?\d{2,4}\b"#, options: .regularExpression) != nil
                lines.append(Line(raw: raw, blankBefore: gap && !lines.isEmpty, figuresBefore: figures, attached: attached,
                                  isTitle: isTitle, isDate: isDate, isDated: isDated, length: max(1, text.count)))
                figures = []; attached = []; gap = false
            }
            trailing = figures + attached
        }

        /// The place where the model's blank line is a habit rather than an observation: under a heading,
        /// an underlined line, the first line of the page, or a date on its own at the top.
        func followsTitle(_ i: Int) -> Bool {
            guard i > 0, lines[i].figuresBefore.isEmpty, !startsEntry(i) else { return false }
            return i == 1 || lines[i - 1].isTitle || lines[i - 1].isDate || lines[i - 1].isDated || (i == 2 && lines[0].isDate)
        }

        /// A heading or a dated line further down: a new entry, usually set off by a skipped line.
        func startsEntry(_ i: Int) -> Bool {
            i > 0 && (lines[i].isTitle || lines[i].isDate || lines[i].isDated) 
                && !lines[i - 1].isTitle && !lines[i - 1].isDate && !lines[i - 1].isDated
        }

        /// A date in the margin and the title next to it, read as two lines.
        func sharesRow(_ i: Int) -> Bool {
            i > 0 && lines[i - 1].isDate && !lines[i].isDate && lines[i].figuresBefore.isEmpty
        }

        func rebuilt(_ blanks: [Bool]) -> String {
            var out: [String] = []
            for (i, l) in lines.enumerated() {
                if !l.figuresBefore.isEmpty {   // a sketch always stands free
                    for f in l.figuresBefore { if !out.isEmpty { out.append("") }; out.append(f) }
                    out.append("")
                } else if i > 0 && blanks[i] {
                    out.append("")
                }
                out += l.attached
                out.append(l.raw)
            }
            for t in trailing {
                if t.contains("[[Grafik") && !out.isEmpty { out.append("") }
                out.append(t)
            }
            return out.joined(separator: "\n")
        }
    }

    // MARK: the paper

    /// How much is written in each pixel row – without sketches, template lines and underlines.
    struct Ink {
        var rows: [Double]
        /// Rows covered by a sketch: nothing can be said about lines there.
        var sketch: [Bool]
        var height: Int { rows.count }
        var ruledPitch: Double?
        let width: Int
        /// The writing itself, pixel by pixel.
        var written: [Bool]

        init?(_ g: InkDiff.Gray, ignoring boxes: [NormRect]) {
            let w = g.width, h = g.height
            guard w > 50, h > 50 else { return nil }
            width = w
            written = [Bool](repeating: false, count: w * h)
            var masked = [Bool](repeating: false, count: w * h)
            sketch = [Bool](repeating: false, count: h)
            for b in boxes {
                let x0 = max(0, Int((b.x0 - 0.01) * Double(w))), x1 = min(w - 1, Int((b.x1 + 0.01) * Double(w)))
                let y0 = max(0, Int((b.y0 - 0.01) * Double(h))), y1 = min(h - 1, Int((b.y1 + 0.01) * Double(h)))
                guard x0 <= x1, y0 <= y1 else { continue }
                for y in y0...y1 {
                    sketch[y] = true
                    for x in x0...x1 { masked[y * w + x] = true }
                }
            }
            rows = [Double](repeating: 0, count: h)
            var ruled: [Int] = []
            let long = max(20, w / 14)   // handwriting does not run this far in one pixel row without a break
            g.pixels.withUnsafeBufferPointer { px in
                // a column dark over most of the page is the template's margin line
                var columns = [Int](repeating: 0, count: w)
                for y in 0..<h { let r = y * w; for x in 0..<w where px[r + x] < inkThreshold { columns[x] += 1 } }
                for y in 0..<h {
                    let r = y * w
                    var n = 0, run = 0, light = 0
                    for x in 0...w {
                        if x < w, px[r + x] < 225 { light += 1 }
                        if x < w, px[r + x] < inkThreshold, !masked[r + x], columns[x] <= h / 2 { run += 1; continue }
                        if run < long {   // longer: an underline or a ruled line
                            n += run
                            for q in (x - run)..<x { written[r + q] = true }
                        }
                        run = 0
                    }
                    rows[y] = Double(n)
                    if light > w * 8 / 10 { ruled.append(y) }
                }
            }
            // the template's ruled lines give the line distance directly
            var starts: [Int] = []
            for y in ruled where y - (ruled.last(where: { $0 < y }) ?? -9) > 2 { starts.append(y) }
            let steps = zip(starts, starts.dropFirst()).map { Double($1 - $0) }.sorted()
            if steps.count >= 5 {
                let m = steps[steps.count / 2]
                if m > Double(h) / 80, steps.filter({ abs($0 - m) <= 2 }).count * 10 >= steps.count * 7 { ruledPitch = m }
            }
        }

        /// Line distances worth trying, from how the ink repeats down the page.
        func pitches() -> [Double] {
            if let ruledPitch { return [ruledPitch] }
            let q = rows.map { $0.squareRoot() }
            guard let first = q.firstIndex(where: { $0 > 1.5 }), let last = q.lastIndex(where: { $0 > 1.5 }), last > first else { return [] }
            let lo = max(10, height / 60), hi = min(height / 9, last - first)
            guard lo + 2 < hi else { return [] }
            let part = Array(q[first...last])
            let mean = part.reduce(0, +) / Double(part.count)
            let c = part.map { $0 - mean }
            var r = [Double](repeating: 0, count: hi + 1)
            for lag in lo...hi {
                var s = 0.0
                for i in 0..<max(0, c.count - lag) { s += c[i] * c[i + lag] }
                r[lag] = s / Double(max(1, c.count - lag / 2))
            }
            var peaks: [(lag: Int, r: Double)] = []
            for lag in (lo + 1)..<hi where r[lag] > 0 && r[lag] >= r[lag - 1] && r[lag] > r[lag + 1] { peaks.append((lag, r[lag])) }
            guard let best = peaks.map(\.r).max() else { return [] }
            // the strongest repeat is often every second or third line: their fractions are candidates too
            var out: [Double] = []
            for p in peaks.filter({ $0.r > best * 0.35 }).sorted(by: { $0.r > $1.r }).prefix(4) {
                for part in 1...3 {
                    let v = Double(p.lag) / Double(part)
                    if v >= Double(lo), !out.contains(where: { abs($0 - v) < 1.5 }) { out.append(v) }
                }
            }
            return Array(out.prefix(9))
        }
    }

    // MARK: laying the text over the page

    /// The lines of the paper: one distance and one starting point for the whole page, placed where
    /// the writing is densest. Neighbouring lines alone say little when a line sits high or low;
    /// on the grid of the whole page a skipped line is plain to see.
    struct Grid {
        var pitch: Double, start = 0.0

        init(_ row: [Double], near p: Double) {
            pitch = p
            guard p > 4, row.count > Int(p) * 2 else { return }
            var best = -Double.infinity
            let slots = Double(row.count) / p, fine = 0.08 * p / slots
            for q in stride(from: p * 0.95, through: p * 1.05, by: max(0.02, fine)) {
                for s in stride(from: 0, to: q, by: q / 24) {
                    var on = 0.0, y = s
                    while y < Double(row.count) {
                        let k = Int(y)
                        on += row[k]
                        let between = Int(y + q / 2)
                        if between < row.count { on -= row[between] }
                        y += q
                    }
                    if on > best { best = on; pitch = q; start = s }
                }
            }
        }

        /// How many lines of the paper are written on.
        func written(_ row: [Double]) -> Int {
            var n = 0, y = start
            while y < Double(row.count) {
                let k = Int(y), r = Int(0.12 * pitch)
                if row[max(0, k - r)...min(row.count - 1, k + r)].max() ?? 0 > 0.22 { n += 1 }
                y += pitch
            }
            return n
        }

        /// How far a row is from the next line of the paper, in line distances.
        func distance(_ k: Int) -> Double {
            let x = (Double(k) - start) / pitch
            return abs(x - x.rounded())
        }
    }

    /// For every line of the transcript: is there a skipped line in front of it?
    static func align(_ page: Transcript, _ ink: Ink) -> [Bool]? { place(page, ink)?.blanks }

    /// Where the lines of the transcript are on the page.
    struct Placement {
        var cost: Double
        /// Is there a skipped line in front of it?
        var blanks: [Bool]
        /// The pixel row through the middle of the small letters, of the first row each line fills.
        var rows: [Double]
        var pitch: Double
    }

    static func place(_ page: Transcript, _ ink: Ink) -> Placement? {
        var best: Placement?
        for p in ink.pitches() {
            guard let r = align(page, ink, pitch: p) else { continue }
            if best == nil || r.cost < best!.cost { best = r }
        }
        guard let best, best.cost / Double(page.lines.count) < 5 else { return nil }
        return best
    }

    /// How many characters fill a row of the paper: so many that the text needs the rows written on.
    static func fullRow(_ page: Transcript, written: Int) -> Double {
        let lengths = page.lines.indices.map { i in (page.lines[i].length, page.sharesRow(i)) }
        var full = Double(max(12, lengths.map(\.0).max() ?? 12))
        while full > 14 {
            let rows = lengths.reduce(0) { $1.1 ? $0 : $0 + max(1, Int((Double($1.0) / full - 0.1).rounded(.up))) }
            if rows >= written { break }
            full -= max(0.5, full * 0.02)
        }
        return full
    }

    private static func align(_ page: Transcript, _ ink: Ink, pitch: Double) -> Placement? {
        let step = 2, h = ink.height, m = h / step, n = page.lines.count
        // ink per row, averaged over the height of small letters; the root keeps short lines visible
        var sum = [0.0]
        for v in ink.rows { sum.append(sum.last! + v.squareRoot()) }
        func mean(_ a: Double, _ b: Double) -> Double {
            let i = max(0, min(h, Int(a))), j = max(0, min(h, Int(b)))
            return j > i ? (sum[j] - sum[i]) / Double(j - i) : 0
        }
        var row = [Double](repeating: 0, count: m)
        for k in 0..<m {
            let y = Double(k * step)
            let core = mean(y - 0.17 * pitch, y + 0.17 * pitch)
            let around = (mean(y - 0.55 * pitch, y - 0.35 * pitch) + mean(y + 0.35 * pitch, y + 0.55 * pitch)) / 2
            row[k] = max(0, core - 0.45 * around)
        }
        let sorted = row.filter { $0 > 0.3 }.sorted()
        guard sorted.count > 4 else { return nil }
        let dense = sorted[min(sorted.count - 1, sorted.count * 92 / 100)]
        row = row.map { min(1.25, $0 / dense) }
        var level = [0.0]   // running sum: ink no line accounts for
        for v in row { level.append(level.last! + v) }
        func unexplained(_ a: Int, _ b: Int) -> Double {
            let i = max(0, a), j = min(m, b)
            return j > i ? (level[j] - level[i]) * Double(step) / (0.45 * pitch) : 0
        }

        let weight = 4.0, grid = Grid(row, near: pitch / Double(step)), P = grid.pitch
        // writing sits on the lines of the paper; the cost is capped, a line may stray once
        let off = (0..<m).map { k -> Double in let x = grid.distance(k) / 0.13; return min(3, x * x / 2) }
        let full = fullRow(page, written: grid.written(row))
        let expected = page.lines.map { min(1, (Double($0.length) / full).squareRoot()) }
        // next to a date there may be a title: more ink than the date alone is no surprise
        let most = page.lines.indices.map { i -> Double in
            guard i + 1 < n, page.sharesRow(i + 1) else { return expected[i] }
            return min(1, (Double(page.lines[i].length + page.lines[i + 1].length) / full).squareRoot())
        }
        func misfit(_ i: Int, _ ink: Double) -> Double {
            // text on a line without ink is as good as impossible
            let none = max(0, 1 - ink / (0.4 * expected[i]))
            return max(0, expected[i] - ink, ink - most[i]) + 2 * none
        }
        let inf = Double.infinity
        // state: line i sits at row k; from: previous row, whether a line was skipped
        var cost = [Double](repeating: inf, count: m)
        // ink above the first line hardly ever is anything but the first line
        for k in 0..<m { cost[k] = off[k] + weight * misfit(0, row[k]) + 3 * weight * unexplained(0, k - Int(0.7 * P)) }
        var back = [[Int32]](), skipped = [[Bool]](), above = [[Int32]]()   // above: the row the step came from
        let near = Int(0.62 * P), far = Int(4.2 * P)

        // one written row further within the same line of the transcript: a paragraph is one line of
        // text there, however many rows it fills on the paper
        func continued(_ c: [Double], _ from: inout [Int32]) -> [Double] {
            var out = [Double](repeating: inf, count: m)
            for k in 0..<m {
                let own = off[k] + weight * (max(0, 0.3 - row[k]) + 2 * max(0, 1 - row[k] / 0.15))
                for d in Int(0.75 * P)...max(Int(0.75 * P), Int(1.3 * P)) where k - d >= 0 && c[k - d] < inf {
                    let x = (Double(d) / P - 1) / 0.14
                    let v = c[k - d] + x * x / 2 + own
                    if v < out[k] { out[k] = v; from[k] = Int32(k - d) }
                }
            }
            return out
        }

        /// Where line i may end, over all numbers of rows its text can fill.
        func ends(_ i: Int, _ starts: [Double]) -> (cost: [Double], origin: [Int32]) {
            let rows = Double(page.lines[i].length) / full
            func penalty(_ r: Int) -> Double { 2.5 * max(0, rows / 1.15 - Double(r), Double(r) - rows / 0.75 - 1) }
            var origin = (0..<m).map(Int32.init), best = starts.map { $0 + penalty(1) }
            var layer = starts, from = origin
            for r in 2...max(2, min(30, Int((rows / 0.75).rounded(.up)) + 2)) {
                var f = (0..<m).map(Int32.init)
                layer = continued(layer, &f)
                from = f.map { from[Int($0)] }
                let p = penalty(r)
                for k in 0..<m where layer[k] + p < best[k] { best[k] = layer[k] + p; origin[k] = from[k] }
            }
            return (best, origin)
        }

        for i in 1..<n {
            let line = page.lines[i]
            let (prev, origin) = ends(i - 1, cost)
            let title = page.followsTitle(i), sketch = !line.figuresBefore.isEmpty
            // how much the model's own reading counts here
            let entry = !title && page.startsEntry(i)
            let ifBlank = title ? 0.4 : line.blankBefore || entry ? 0 : 1
            let ifNot = title ? 0 : line.blankBefore ? (entry ? 4 : 1) : entry ? 1.5 : 0
            // a date in the margin shares its row with the title, in every entry of the page
            let same = page.sharesRow(i) ? 0 : 5.0
            var next = [Double](repeating: inf, count: m)
            var b = [Int32](repeating: -1, count: m), s = [Bool](repeating: false, count: m), u = [Int32](repeating: -1, count: m)
            for k in 0..<m {
                let own = off[k] + weight * misfit(i, row[k])
                for d in 0...(sketch ? m : far) where k - d >= 0 {
                    if d > 0 && d < near && d > Int(0.25 * P) { continue }
                    let c = prev[k - d]
                    guard c < inf else { continue }
                    let ratio = Double(d) / P
                    var t: Double, gap = false
                    if sketch { t = ratio < 0.7 ? 6 : 0.5 }
                    else if ratio <= 0.25 { t = same }
                    else {
                        let one = (ratio - 1) / 0.14
                        let single = one * one / 2 + ifNot
                        t = single
                        if ratio > 1.4 {
                            let x = ratio < 2 ? (ratio - 2) / 0.17 : (ratio - 2) / 0.8
                            let two = x * x / 2 + ifBlank + weight * unexplained(k - d + Int(0.65 * P), k - Int(0.65 * P))
                            if two < single { t = two; gap = true }
                        }
                    }
                    let v = c + t + (ratio <= 0.25 && !sketch ? 0 : own)
                    if v < next[k] { next[k] = v; b[k] = origin[k - d]; s[k] = gap; u[k] = Int32(k - d) }
                }
            }
            back.append(b); skipped.append(s); above.append(u)
            cost = next
        }
        // ink below the last line counts against the reading
        let (last, origin) = ends(n - 1, cost)
        var end = -1, total = inf
        for k in 0..<m where last[k] < inf {
            let v = last[k] + min(12, weight * unexplained(k + Int(0.7 * P), m))
            if v < total { total = v; end = Int(origin[k]) }
        }
        guard end >= 0 else { return nil }
        /// The middle of the writing a row belongs to.
        func middle(_ k: Int) -> Double {
            var c = Double(k)
            for _ in 0..<3 {   // looked for again from there: the row may lie at the edge of the writing
                var sum = 0.0, at = 0.0
                for j in max(0, Int(c - 0.4 * P))...min(m - 1, Int(c + 0.4 * P)) { sum += row[j]; at += row[j] * Double(j) }
                if sum > 0 { c = at / sum }
            }
            return c
        }
        var blanks = [Bool](repeating: false, count: n), rows = [Double](repeating: 0, count: n)
        var k = end
        rows[n - 1] = middle(k) * Double(step)
        for i in stride(from: n - 1, to: 0, by: -1) {
            // about one and a half lines further down is neither one nor two: the model's reading stands
            let from = Int(above[i - 1][k])
            let distance = from >= 0 ? (middle(k) - middle(from)) / P : 0
            let undecided = distance > 1.35 && distance < 1.65 && !page.followsTitle(i) && !page.startsEntry(i)
            blanks[i] = undecided ? page.lines[i].blankBefore : skipped[i - 1][k]
            k = Int(back[i - 1][k])
            guard k >= 0 else { return nil }
            rows[i - 1] = middle(k) * Double(step)
        }
        return Placement(cost: total, blanks: blanks, rows: rows, pitch: P * Double(step))
    }
}
