import Foundation
import Testing
@testable import KSSCore

/// Writing as it really looks: every letter is a stroke, tall letters reach up into the line above,
/// tails reach down into the line below, lines drift and sit unevenly on the paper. No empty pixel
/// rows separate the lines, so counting bands of ink fails here.
private struct Handwriting {
    var g = InkDiff.Gray(width: 900, height: 1200)
    var pitch = 44.0, top = 110.0, drift = 0.008
    var seed: UInt64

    init(seed: UInt64) { self.seed = seed &* 0x9E3779B97F4A7C15 | 1 }

    mutating func random() -> Double {
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
        return Double(seed % 10_000) / 10_000
    }
    mutating func stroke(_ x: Double, _ y0: Double, _ y1: Double, slant: Double = 0.2) {
        for y in stride(from: y0, through: y1, by: 1) {
            let xx = Int(x + (y1 - y) * slant)
            for d in 0..<3 where xx + d >= 0 && xx + d < 900 && Int(y) >= 0 && Int(y) < 1200 { g[xx + d, Int(y)] = 25 }
        }
    }
    mutating func write(_ text: String, row: Int, x: Double) {
        let base = top + Double(row) * pitch + (random() - 0.5) * 0.16 * pitch
        var cx = x
        for ch in text.lowercased() {
            guard ch != " " else { cx += 14; continue }
            let y = base + (cx - x) * drift
            let up = "bdfhklt0123456789".contains(ch) ? 0.92 : 0.42, down = "gjpqyzß".contains(ch) ? 0.46 : 0
            stroke(cx, y - up * pitch, y + down * pitch)
            stroke(cx + 6, y - 0.42 * pitch, y)
            for q in 0..<7 where Int(cx) + q < 900 { for t in 0..<3 { g[Int(cx) + q, Int(y) - t] = 25 } }
            cx += 12
            if cx > 880 { return }
        }
    }
    mutating func underline(row: Int, from x0: Int = 15, to x1: Int = 800) {
        let y0 = top + Double(row) * pitch + 0.2 * pitch
        for x in x0..<x1 {
            let y = Int(y0 + Double(x - x0) * (drift + 0.004))
            for t in 0..<4 { g[x, y + t] = 25 }
        }
    }
}

@Suite struct PaperLinesHandwritingTests {
    static let bullets = ["Gottes Wort zu meinem Weg", "und so weiter", "Vertrauen und Geduld lesen", "Frage an die Gemeinde"]

    /// Date in the margin, title underlined across the page, bullets right below or after a skipped line.
    private static func page(_ seed: UInt64, skip: Bool) -> InkDiff.Gray {
        var p = Handwriting(seed: seed)
        p.pitch = 36 + Double(seed % 5) * 4
        p.write("11.12.26", row: 0, x: 12)
        p.write("Psalm 115, 57-64", row: 0, x: 140)
        p.underline(row: 0)
        var row = skip ? 2 : 1
        for b in bullets { p.write(b, row: row, x: 160); row += 1 }
        p.write("Nach einer freien Zeile", row: row + 1, x: 140)
        return p.g
    }

    @Test(arguments: 1...12) func bulletsRightUnderTheUnderlinedTitle(seed: Int) {
        let list = Self.bullets.map { "* " + $0 }.joined(separator: "\n")
        for title in ["# 11.12.26 Psalm 115, 57-64", "11.12.26 Psalm 115, 57-64", "**11.12.26**\n# Psalm 115, 57-64"] {
            let md = title + "\n\n" + list + "\n\nNach einer freien Zeile"
            #expect(PaperLines.apply(md, gray: Self.page(UInt64(seed), skip: false), figures: [])
                    == title + "\n" + list + "\n\nNach einer freien Zeile")
        }
    }

    @Test(arguments: 1...12) func aSkippedLineStays(seed: Int) {
        let md = "# 11.12.26 Psalm 115, 57-64\n\n" + Self.bullets.map { "* " + $0 }.joined(separator: "\n") + "\n\nNach einer freien Zeile"
        #expect(PaperLines.apply(md, gray: Self.page(UInt64(seed), skip: true), figures: []) == nil)
    }

    // MARK: list marks the model left out

    enum Drawn: CaseIterable { case dot, dash, star, none }

    private static func list(_ seed: UInt64, _ drawn: Drawn) -> InkDiff.Gray {
        var p = Handwriting(seed: seed)
        p.pitch = 38 + Double(seed % 4) * 4
        p.write("11.12.26", row: 0, x: 12)
        p.write("Psalm 115, 57-64", row: 0, x: 140)
        p.underline(row: 0)
        for (i, b) in bullets.enumerated() {
            let y = p.top + Double(i + 1) * p.pitch - 0.2 * p.pitch
            switch drawn {
            case .dot: for a in 0..<7 { p.stroke(160 + Double(a), y - 3, y + 3, slant: 0) }
            case .dash: for a in 0..<12 { p.stroke(156 + Double(a), y - 1, y + 1, slant: 0) }
            case .star:
                for a in -5...5 { p.stroke(162, y + Double(a), y + Double(a), slant: 0); p.stroke(162 + Double(a), y, y, slant: 0) }
            case .none: break
            }
            p.write(b, row: i + 1, x: drawn == .none ? 160 : 182)
        }
        p.write("Nach einer freien Zeile", row: bullets.count + 2, x: 140)
        return p.g
    }

    @Test(arguments: 1...8, [Drawn.dot, .dash, .star]) func marksOnThePaperComeBack(seed: Int, drawn: Drawn) {
        let title = "# 11.12.26 Psalm 115, 57-64\n", end = "\n\nNach einer freien Zeile"
        let md = title + Self.bullets.joined(separator: "\n") + end
        #expect(ListMarks.fromPaper(md, gray: Self.list(UInt64(seed), drawn), figures: [])
                == title + Self.bullets.map { "- " + $0 }.joined(separator: "\n") + end)
    }

    @Test(arguments: 1...12) func noMarkIsMadeUp(seed: Int) {
        let md = "# 11.12.26 Psalm 115, 57-64\n" + Self.bullets.joined(separator: "\n") + "\n\nNach einer freien Zeile"
        #expect(ListMarks.fromPaper(md, gray: Self.list(UInt64(seed), .none), figures: []) == nil)
        // where the model wrote some marks itself, it is believed about the other lines
        let some = md.replacingOccurrences(of: Self.bullets[0], with: "- " + Self.bullets[0])
        #expect(ListMarks.fromPaper(some, gray: Self.list(UInt64(seed), .dot), figures: []) == nil)
    }

    // MARK: several entries on one page

    enum Style: CaseIterable { case oneLine, twoLines, plainDate }

    /// Three entries: date in the margin, underlined title, notes right below, a skipped line before the
    /// next entry. One note runs over many rows, which the model reads as one line of text.
    private static func journal(_ seed: UInt64, _ style: Style, paragraph: Int) -> (page: InkDiff.Gray, text: String) {
        var p = Handwriting(seed: seed)
        p.pitch = 34 + Double(seed % 4) * 2
        var row = 0, md: [String] = []
        let rows = ["Gottes Wort zu meinem Weg und so", "weiter lesen wir in der Gemeinde", "mit viel Geduld und Vertrauen an", "jedem neuen Tag nach dem anderen", "bis wir am Ziel sind und bleiben"]
        for (n, title) in ["Psalm 115, 57-64", "Gebet für Jgd", "Hauskreis Fragen"].enumerated() {
            if n > 0 { row += 1; md.append("") }
            let date = "\(11 + n).12.26"
            p.write(date, row: row, x: 12); p.write(title, row: row, x: 140); p.underline(row: row, to: 500 + n * 100)
            row += 1
            switch style {
            case .oneLine: md.append("# \(date) \(title)")
            case .twoLines: md += ["**\(date)**", "# \(title)"]
            case .plainDate: md += [date, "**\(title)**"]
            }
            for note in ["und so weiter", "Frage an die Gemeinde"] { p.write(note, row: row, x: 160); row += 1; md.append("- " + note) }
            if n < 2 {
                for r in rows.prefix(paragraph) { p.write(r, row: row, x: 160); row += 1 }
                md.append("- " + rows.prefix(paragraph).joined(separator: " "))
            }
        }
        return (p.g, md.joined(separator: "\n"))
    }

    @Test(arguments: 1...8, Style.allCases) func skippedLinesAboveEveryEntryStay(seed: Int, style: Style) {
        for paragraph in [1, 5] {
            let (page, text) = Self.journal(UInt64(seed), style, paragraph: paragraph)
            #expect(PaperLines.apply(text, gray: page, figures: []) ?? text == text)
        }
    }

    /// The page goes on from the one before; its second line is already the next title.
    @Test(arguments: 1...8) func aPageThatStartsInTheMiddleOfAnEntry(seed: Int) {
        for skip in [true, false] {
            var p = Handwriting(seed: UInt64(seed))
            p.write("und noch ein Rest von gestern", row: 0, x: 160)
            let row = skip ? 2 : 1
            p.write("12.12.26", row: row, x: 12); p.write("Psalm 116", row: row, x: 140); p.underline(row: row, to: 500)
            for (i, b) in Self.bullets.enumerated() { p.write(b, row: row + 1 + i, x: 160) }
            for title in ["# 12.12.26 Psalm 116", "**12.12.26**\n# Psalm 116"] {
                let list = "\n" + Self.bullets.map { "- " + $0 }.joined(separator: "\n")
                let right = "- und noch ein Rest von gestern" + (skip ? "\n\n" : "\n") + title + list
                #expect(PaperLines.apply("- und noch ein Rest von gestern\n\n" + title + "\n" + list, gray: p.g, figures: []) == right)
            }
        }
        // a page image that says nothing: the blank line above the title is not touched
        let empty = InkDiff.Gray(width: 900, height: 1200)
        #expect(PaperLines.apply("- Rest\n\n# Psalm 116\n\n- Gottes Wort", gray: empty, figures: []) == "- Rest\n\n# Psalm 116\n- Gottes Wort")
    }

    /// The model's blank lines under every title go, those above the entries stay.
    @Test(arguments: 1...8, Style.allCases) func onlyTheBlankLinesUnderTheTitlesGo(seed: Int, style: Style) {
        let (page, text) = Self.journal(UInt64(seed), style, paragraph: 4)
        let model = text.replacingOccurrences(of: "\n- und so weiter", with: "\n\n- und so weiter")
        #expect(PaperLines.apply(model, gray: page, figures: []) == text)
    }

    /// Pages from which 1.6.0 had taken the blank lines above the entries get them back from the paper.
    @Test(arguments: 1...8, Style.allCases) func lostLinesComeBack(seed: Int, style: Style) {
        let (page, text) = Self.journal(UInt64(seed), style, paragraph: 3)
        let lost = text.replacingOccurrences(of: "\n\n", with: "\n")
        #expect(PaperLines.apply(lost, gray: page, figures: []) == text)
        // on a corrected page as well, and the correction stays
        let corrected = lost.replacingOccurrences(of: "Jgd", with: "Jugend")
        #expect(PaperLines.apply(corrected: corrected, reading: lost, gray: page, figures: [])
                == text.replacingOccurrences(of: "Jgd", with: "Jugend"))
    }

    @Test func correctedPageFollowsThePaperToo() {
        let g = Self.page(3, skip: false)
        let list = Self.bullets.map { "* " + $0 }.joined(separator: "\n")
        let reading = "# 11.12.26 Psalm 115, 57-64\n\n" + list + "\n\nNach einer freien Zeile"
        // a corrected word: the model's blank line under the title goes, the one further down stays
        let corrected = reading.replacingOccurrences(of: "Geduld", with: "Glaube")
        #expect(PaperLines.apply(corrected: corrected, reading: reading, gray: g, figures: [])
                == corrected.replacingOccurrences(of: "57-64\n\n", with: "57-64\n"))
        // a blank line the user put in themselves is theirs
        let own = "# 11.12.26 Psalm 115, 57-64\n" + list.replacingOccurrences(of: "weiter\n", with: "weiter\n\n") + "\n\nNach einer freien Zeile"
        let plain = own.replacingOccurrences(of: "weiter\n\n", with: "weiter\n")
        #expect(PaperLines.apply(corrected: own, reading: plain, gray: g, figures: []) == nil)
    }

    @Test func linesFindTheirOrigin() {
        #expect(PaperLines.counterparts(["a", "B", "c", "neu"], ["a", "b", "c"]) == [0, 1, 2, nil])
        #expect(PaperLines.counterparts(["x", "a", "c"], ["a", "c"]) == [nil, 0, 1])
        #expect(PaperLines.counterparts([], ["a"]) == [nil].filter { _ in false })
    }
}
