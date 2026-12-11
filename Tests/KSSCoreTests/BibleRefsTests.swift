import Foundation
import Testing
@testable import KSSCore

@Suite struct BibleRefsTests {
    func refs(_ s: String) -> [String] { BibleRefs.find(in: s).map { $0.ref.display(english: false) } }

    @Test func germanHandwrittenForms() {
        #expect(refs("Lesung: Joh 10,11-14 und Ps 23") == ["Johannes 10,11–14", "Psalm 23"])
        #expect(refs("vgl. 1. Kor 13,4 / 1Kor 13 / 1 Kor. 13,13") == ["1. Korinther 13,4", "1. Korinther 13", "1. Korinther 13,13"])
        #expect(refs("Röm 8,28ff., Mt 5,3–12; Lk 2,1") == ["Römer 8,28", "Matthäus 5,3–12", "Lukas 2,1"])
        #expect(refs("1. Mose 1,1 und 2Mo 3,14") == ["1. Mose 1,1", "2. Mose 3,14"])
        #expect(refs("Offb 21,4 · Jes 40,31 · Hebr 11,1") == ["Offenbarung 21,4", "Jesaja 40,31", "Hebräer 11,1"])
        #expect(refs("1. Johannes 4,8 und 1Joh 1,9") == ["1. Johannes 4,8", "1. Johannes 1,9"])
        #expect(refs("Joh 3,16–4,2") == ["Johannes 3,16–4,2"])
        #expect(refs("Ps 23–24") == ["Psalm 23–24"])
    }

    @Test func englishForms() {
        #expect(refs("John 3:16, Rom 8:28 and 1 Cor 13:4-7") == ["Johannes 3,16", "Römer 8,28", "1. Korinther 13,4–7"])
    }

    @Test func wordsAndTimesAreNoReferences() {
        #expect(refs("Am 5 Uhr treffen wir uns").isEmpty, "Am without a verse")
        #expect(refs("am 5,24 gelesen").isEmpty, "lower case")
        #expect(refs("Mi 14:00 Team").isEmpty, "Micha has 7 chapters: a time")
        #expect(refs("Mal 3 probieren").isEmpty)
        #expect(refs("Joh 25,1").isEmpty, "John has 21 chapters")
        #expect(refs("Seite 12, Raum 3").isEmpty)
        #expect(refs("Am 5,24") == ["Amos 5,24"], "with a verse it is Amos")
        #expect(refs("Johannes 3").count == 1, "a whole chapter")
        #expect(refs("Kapitel 1Kor13").count == 1)
    }

    @Test func linksAndOverlap() {
        let r = BibleRefs.find(in: "Joh 10,11-14")[0].ref
        #expect(r.logosURL?.absoluteString == "logosref:Bible.Jn10.11-10.14")
        #expect(r.reflyURL?.absoluteString == "https://ref.ly/Jn10.11-10.14")
        #expect(BibleRange(book: 19, chapter: 23).logosRef == "Ps23")
        let psalm = BibleRange(book: 19, chapter: 23)
        #expect(psalm.overlaps(BibleRange(book: 19, chapter: 23, verse: 4)))
        #expect(!psalm.overlaps(BibleRange(book: 19, chapter: 24, verse: 1)))
        #expect(r.overlaps(BibleRange(book: 64, chapter: 10, verse: 12)))
        #expect(!r.overlaps(BibleRange(book: 64, chapter: 10, verse: 15)))
        #expect(BibleRefs.fromLogos("bible+esv.64.10.11-64.10.14") == BibleRange(book: 64, chapter: 10, verse: 11, endChapter: 10, endVerse: 14))
        #expect(BibleRefs.fromLogos("bible.19.23") == psalm)
    }

    @Test func notesGetLinks() {
        let html = NotesRenderer.markdownToHTML("Lesung **Joh 10,11-14** und Ps 23") { _ in nil }
        #expect(html.contains("<a href=\"https://ref.ly/Jn10.11-10.14\">Joh 10,11-14</a>"))
        #expect(html.contains("<a href=\"https://ref.ly/Ps23\">Ps 23</a>"))
        #expect(BibleRefs.passages(in: "Ps 23, dann Ps 23 und Joh 3,16").count == 2)
    }
}
