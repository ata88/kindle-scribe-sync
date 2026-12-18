import Foundation
import Testing
@testable import KSSCore

/// The page from the report: lined template with a left margin line, the date in the margin,
/// a fully underlined title and bullets directly below it (no skipped line).
private struct ScribePage {
    var g = InkDiff.Gray(width: 900, height: 1200)
    let pitch = 48
    init(marginLine: Bool = true) {
        // ruled lines of the template, light grey
        var y = 100
        while y < 1180 { for x in 0..<900 { g[x, y] = 110 }; y += pitch }
        if marginLine { for yy in 0..<1200 { for x in 118..<121 { g[x, yy] = 110 } } }
    }
    /// handwriting sitting on ruled line `row` (0 = first)
    mutating func line(_ row: Int, from x0: Int = 140, width: Int = 560) {
        let base = 100 + row * pitch
        var x = x0
        while x < x0 + width {
            let top = base - 26 + (x / 30) % 5     // letters of different heights
            for yy in top..<(base - 2) { for xx in x..<min(x + 20, 899) where (xx + yy) % 3 != 0 { g[xx, yy] = 30 } }
            x += 27
        }
    }
    /// a hand-drawn underline, slightly slanted, a few px under ruled line `row`
    mutating func underline(_ row: Int, from x0: Int = 20, to x1: Int = 760, drift: Int = 9) {
        let base = 100 + row * pitch + 3
        for x in x0..<x1 {
            let y = base + (x - x0) * drift / (x1 - x0)
            for yy in y..<(y + 4) { g[x, yy] = 25 }
        }
    }
}

@Suite struct PaperLinesTitleTests {
    static let md = "# 11.12.26 Psalm 115, 57-64\n\n* Gottes Wort zu meinem Weg\n* und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile"

    @Test func underlinedTitleWithDateInMarginOnLinedTemplate() {
        var p = ScribePage()
        p.line(0, from: 20, width: 90)     // date in the margin
        p.line(0, from: 140, width: 420)   // title
        p.underline(0)
        for r in 1...4 { p.line(r) }
        p.line(6)                          // one line skipped
        #expect(PaperLines.bands(p.g).count == 6)
        #expect(PaperLines.apply(Self.md, gray: p.g, figures: [])
                == "# 11.12.26 Psalm 115, 57-64\n* Gottes Wort zu meinem Weg\n* und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile")
    }

    static let fixed = "# 11.12.26 Psalm 115, 57-64\n* Gottes Wort zu meinem Weg\n* und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile"

    private static func page(marginLine: Bool = true, drift: Int = 9, skipAfterTitle: Bool = false) -> ScribePage {
        var p = ScribePage(marginLine: marginLine)
        p.line(0, from: 20, width: 90)
        p.line(0, from: 140, width: 420)
        p.underline(0, drift: drift)
        let first = skipAfterTitle ? 2 : 1
        for r in first..<(first + 4) { p.line(r) }
        p.line(first + 5)
        return p
    }

    @Test func steepUnderlineWithoutMarginLine() {
        let p = Self.page(marginLine: false, drift: 22)
        #expect(PaperLines.bands(p.g).count == 6)
        #expect(PaperLines.apply(Self.md, gray: p.g, figures: []) == Self.fixed)
    }

    @Test func modelDrawsTheUnderlineAsSeparator() {
        let md = "11.12.26 Psalm 115, 57-64\n---\n* Gottes Wort zu meinem Weg\n* und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile"
        #expect(PaperLines.apply(md, gray: Self.page().g, figures: [])
                == "11.12.26 Psalm 115, 57-64\n* Gottes Wort zu meinem Weg\n* und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile")
    }

    @Test func dateInTheMarginAsItsOwnLine() {
        let md = "**11.12.26**\n# Psalm 115, 57-64\n\n* Gottes Wort zu meinem Weg\n* und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile"
        #expect(PaperLines.apply(md, gray: Self.page().g, figures: [])
                == "**11.12.26**\n# Psalm 115, 57-64\n* Gottes Wort zu meinem Weg\n* und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile")
    }

    @Test func titleIsFixedEvenWhenTheRestDoesNotMatch() {
        // the model joined two bullets into one line: the page cannot be matched as a whole,
        // the title can – and the blank line it should keep further down stays
        let md = "# 11.12.26 Psalm 115, 57-64\n\n* Gottes Wort zu meinem Weg und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile"
        #expect(PaperLines.apply(md, gray: Self.page().g, figures: [])
                == "# 11.12.26 Psalm 115, 57-64\n* Gottes Wort zu meinem Weg und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile")
    }

    @Test func aSkippedLineUnderTheTitleStays() {
        let p = Self.page(skipAfterTitle: true)
        #expect(PaperLines.apply(Self.md, gray: p.g, figures: []) == nil)
        let joined = "# 11.12.26 Psalm 115, 57-64\n\n* Gottes Wort zu meinem Weg und so weiter\n* noch ein Punkt\n* und noch einer\n\nNach einer freien Zeile"
        #expect(PaperLines.apply(joined, gray: p.g, figures: []) == nil)
        // and is added when the model left it out
        #expect(PaperLines.apply(Self.fixed, gray: p.g, figures: []) == Self.md)
    }

    @Test func anUnclearPlaceKeepsTheModelsReading() {
        var p = ScribePage()
        p.line(0, from: 140, width: 420); p.underline(0)
        p.line(1); p.line(2)
        // 1.5 lines further down: neither one nor two lines
        let g = p.g
        var q = ScribePage()
        q.g = g
        for x in 140..<700 where x % 27 < 20 { for y in (100 + 3 * 48 + 24 - 26)..<(100 + 3 * 48 + 24 - 2) where (x + y) % 3 != 0 { q.g[x, y] = 30 } }
        q.line(5)
        let md = "# Titel\n\nEins\nZwei\n\nDrei\nVier"
        #expect(PaperLines.bands(q.g).count == 5)
        #expect(PaperLines.apply(md, gray: q.g, figures: []) == "# Titel\nEins\nZwei\n\nDrei\nVier")
    }
}
