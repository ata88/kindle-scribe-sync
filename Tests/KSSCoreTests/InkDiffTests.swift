import Foundation
import Testing
@testable import KSSCore

/// Draws "print" (blocks of text lines) and "handwriting" (strokes) into gray images.
private struct Canvas {
    var g: InkDiff.Gray
    init(_ w: Int, _ h: Int) { g = InkDiff.Gray(width: w, height: h) }
    mutating func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ v: UInt8 = 0) {
        for yy in max(0, y)..<min(g.height, y + h) { for xx in max(0, x)..<min(g.width, x + w) { g[xx, yy] = v } }
    }
    /// Text lines: rows of small "letters" with anti-aliased (gray) edges.
    mutating func printLines(x: Int, y: Int, width: Int, lines: Int) {
        for l in 0..<lines {
            var xx = x
            while xx < x + width {
                rect(xx, y + l * 22, 7, 12)
                rect(xx - 1, y + l * 22, 1, 12, 170)   // soft edge
                xx += 11
            }
        }
    }
    /// A diagonal pen stroke.
    mutating func stroke(_ x0: Int, _ y0: Int, length: Int, thick: Int = 3) {
        for i in 0..<length { rect(x0 + i, y0 + i / 3, thick, thick) }
    }
}

@Suite struct InkDiffTests {
    @Test func findsHandwritingAndIgnoresThePrint() {
        var original = Canvas(600, 800)
        original.printLines(x: 40, y: 60, width: 380, lines: 10)
        original.printLines(x: 40, y: 400, width: 380, lines: 6)
        var annotated = original
        annotated.stroke(460, 90, length: 90)       // margin note at the first paragraph
        annotated.stroke(470, 110, length: 70)
        annotated.stroke(60, 640, length: 200)      // a line written below the text
        let r = InkDiff.extract(original: original.g, annotated: annotated.g)
        #expect(r.notes.count == 2, "\(r.notes)")
        #expect(r.notes[0].x0 >= 455 && r.notes[0].y0 >= 85 && r.notes[0].y1 <= 150)
        #expect(r.notes[1].y0 >= 635)
        // the printed text is not in the ink image
        #expect(r.ink[45, 65] == 255 && r.ink[470, 95] == 0)
        // the display image keeps the handwriting black and fades the print
        #expect(r.display[470, 95] == 0 && r.display[45, 65] > 200)
    }

    @Test func toleratesAShiftedExport() {
        var original = Canvas(600, 800)
        original.printLines(x: 40, y: 60, width: 500, lines: 25)
        var shifted = Canvas(600, 800)
        shifted.printLines(x: 43, y: 62, width: 500, lines: 25)   // the export sits 3 px right, 2 px down
        shifted.stroke(300, 700, length: 120)
        let r = InkDiff.extract(original: original.g, annotated: shifted.g)
        #expect(r.offset.dx == 3 && r.offset.dy == 2)
        #expect(r.notes.count == 1 && r.notes[0].y0 >= 690)
    }

    @Test func writingAcrossPrintStaysCompleteInTheDisplayImage() {
        var original = Canvas(400, 300)
        original.printLines(x: 20, y: 40, width: 350, lines: 6)
        var annotated = original
        annotated.rect(30, 60, 300, 3)            // a stroke right through the printed lines
        annotated.stroke(30, 200, length: 120)     // and something below, so there is a note
        let r = InkDiff.extract(original: original.g, annotated: annotated.g)
        // inside a printed letter the stroke is faded with the print, between letters it is black
        #expect(r.display[38, 61] == 0, "the stroke between two letters")
        #expect(!r.notes.isEmpty)
    }

    @Test func unchangedPageHasNoNotes() {
        var original = Canvas(400, 500)
        original.printLines(x: 20, y: 30, width: 350, lines: 18)
        var noisy = original
        noisy.rect(200, 200, 1, 1)      // a speck
        noisy.rect(100, 480, 2, 2)
        let r = InkDiff.extract(original: original.g, annotated: noisy.g)
        #expect(r.notes.isEmpty && r.coverage == 0)
    }

    @Test func cropIsClamped() {
        let g = InkDiff.Gray(width: 10, height: 10, fill: 0)
        let (c, box) = InkDiff.crop(g, InkDiff.Box(x0: 7, y0: 7, x1: 9, y1: 9), padding: 5)
        #expect(box == InkDiff.Box(x0: 2, y0: 2, x1: 9, y1: 9) && c.width == 8 && c.height == 8)
    }
}

@Suite struct DraftImportTests {
    let versions = [(sermonID: "a", kindleTitle: "Der gute Hirte – Stand 2.12., 14:32"),
                    (sermonID: "a", kindleTitle: "Der gute Hirte – Stand 3.12., 09:10"),
                    (sermonID: "b", kindleTitle: "Advent: Warten lernen – Stand 1.12., 18:00")]

    @Test func sharedFileFindsItsVersion() {
        #expect(DraftImport.match(fileName: "Der gute Hirte – Stand 3.12., 09:10.pdf", versions: versions)?.kindleTitle
                == "Der gute Hirte – Stand 3.12., 09:10")
        // file systems and Amazon change punctuation
        #expect(DraftImport.match(fileName: "Der gute Hirte - Stand 2.12., 14_32.pdf", versions: versions)?.kindleTitle
                == "Der gute Hirte – Stand 2.12., 14:32")
        #expect(DraftImport.match(fileName: "Advent Warten lernen Stand 1.12. 18 00 (annotated).pdf", versions: versions)?.sermonID == "b")
        #expect(DraftImport.match(fileName: "Steuererklärung 2025.pdf", versions: versions) == nil)
    }
}
