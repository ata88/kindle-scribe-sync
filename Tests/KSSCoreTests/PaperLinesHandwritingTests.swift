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
