import Foundation
import Testing
@testable import KSSCore

/// A lined page with handwriting-like bands of ink.
private struct Page {
    var g = InkDiff.Gray(width: 600, height: 900)
    mutating func line(_ y: Int, width: Int = 420, height: Int = 18) {
        // a "word" every 30 px, so the row profile looks like writing, not a solid bar
        var x = 40
        while x < 40 + width {
            for yy in y..<(y + height) { for xx in x..<min(x + 22, 599) { g[xx, yy] = 20 } }
            x += 30
        }
    }
    mutating func underline(_ y: Int) { for yy in y..<(y + 3) { for xx in 40..<300 { g[xx, yy] = 20 } } }
    mutating func ruled(every pitch: Int) {
        var y = pitch
        while y < 900 { for xx in 0..<600 { g[xx, y] = 60 }; y += pitch }
    }
    mutating func blob(_ x: Int, _ y: Int, _ w: Int, _ h: Int) { for yy in y..<(y + h) { for xx in x..<(x + w) { g[xx, yy] = 0 } } }
}

@Suite struct PaperLinesTests {
    @Test func underlinedTitleWithoutGapGetsNoBlankLine() {
        var p = Page()
        p.ruled(every: 40)
        p.line(52, width: 240)        // title
        p.underline(74)               // its underline
        p.line(92)                    // the next ruled line – no line skipped
        p.line(132)
        p.line(212)                   // one ruled line skipped
        let md = "# Einkauf\n\n- Milch\n- Brot\n\nBäcker anrufen"
        #expect(PaperLines.bands(p.g).count == 4)
        #expect(PaperLines.apply(md, gray: p.g, figures: []) == "# Einkauf\n- Milch\n- Brot\n\nBäcker anrufen")
    }

    @Test func missingBlankLineIsAdded() {
        var p = Page()
        p.line(52); p.line(92); p.line(172); p.line(212)
        #expect(PaperLines.apply("Eins\nZwei\nDrei\nVier", gray: p.g, figures: []) == "Eins\nZwei\n\nDrei\nVier")
    }

    @Test func nothingChangesWhenItDoesNotMatch() {
        var p = Page()
        p.line(52); p.line(92); p.line(132)
        // the model joined two lines into one: counts differ → leave it
        #expect(PaperLines.apply("Eins Zwei\nDrei", gray: p.g, figures: []) == nil)
        // already right → nil (nothing to change)
        #expect(PaperLines.apply("Eins\nZwei\nDrei", gray: p.g, figures: []) == nil)
        // irregular distances (1.5 lines): not sure → leave it
        var q = Page()
        q.line(52); q.line(92); q.line(152); q.line(192)
        #expect(PaperLines.apply("A\nB\nC\nD", gray: q.g, figures: []) == nil)
    }

    @Test func sketchesAreLeftOut() {
        var p = Page()
        p.line(52); p.line(92)
        p.blob(100, 200, 300, 200)    // a drawing
        p.line(452); p.line(492)
        let md = "Eins\nZwei\n\n[[Grafik 1]]\n\nDrei\nVier"
        let box = NormRect(x0: 100.0 / 600, y0: 200.0 / 900, x1: 400.0 / 600, y1: 400.0 / 900)
        #expect(PaperLines.bands(p.g, ignoring: [box]).count == 4)
        // the gap around the sketch is the sketch's – kept as it is
        #expect(PaperLines.apply(md, gray: p.g, figures: [box]) == nil)
    }
}
