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

    /// The marked text is exactly the reference: no word before it, none after it, and nothing of it left out.
    @Test func theMarkCoversExactlyTheReference() {
        func marked(_ s: String) -> [String] { BibleRefs.find(in: s).map(\.text) }
        #expect(marked("Joh 10,11b heute") == ["Joh 10,11b"])
        #expect(marked("Röm 8,28a-30b und mehr") == ["Röm 8,28a-30b"])
        #expect(marked("Joh 3 V. 16 lesen, Ps 23 Vers 4") == ["Joh 3 V. 16", "Ps 23 Vers 4"])
        #expect(marked("Joh 3.16 lesen") == ["Joh 3.16"])
        #expect(marked("Joh 3,16 - 3 Gedanken") == ["Joh 3,16"])
        #expect(marked("Ps 23 - 5 Dinge") == ["Ps 23"])
        #expect(marked("Lies Jesaja\n40 Tage") == [], "a number in the next line")
        #expect(marked("Ps 23\n- 24 Leute") == ["Ps 23"])
        #expect(marked("Joh 3,16\n17 Leute") == ["Joh 3,16"])
        #expect(marked("Joh 3,16 für alle, Joh 3,16 am Abend") == ["Joh 3,16", "Joh 3,16"])
        #expect(marked("Röm 8,28ff. trägt") == ["Röm 8,28ff."])
        #expect(marked("11.12.26 Psalm 115, 57-64") == ["Psalm 115, 57-64"])
        #expect(marked("am 3.1. Joh 10,11") == ["Joh 10,11"], "a date before it")
        #expect(marked("PSALM 23 und JOH 3,16") == ["PSALM 23", "JOH 3,16"])
        #expect(marked("Raum 3 MT 5 frei, MT 5 auch") == [], "capitals without a verse")
        #expect(marked("Teil 2 Petrus 1,3 und Kapitel 1 Kor 13") == ["2 Petrus 1,3", "1 Kor 13"], "a number after another word")
        #expect(marked("Joh 3.1.26").isEmpty || marked("Joh 3.1.26") == ["Joh 3"], "a date is no verse")
    }

    @Test func furtherPassagesOfTheSameBook() {
        #expect(refs("Joh 3,16; 4,2-5 und Mt 5,3.5") == ["Johannes 3,16", "Johannes 4,2–5", "Matthäus 5,3", "Matthäus 5,5"])
        #expect(refs("Joh 3,16 + 17") == ["Johannes 3,16", "Johannes 3,17"])
        #expect(refs("Joh 3,16. 5 Punkte") == ["Johannes 3,16"])
    }

    @Test func numbersInFrontBelongToTheirList() {
        #expect(refs("Punkt 1 Joh 3,16") == ["Johannes 3,16"])
        #expect(refs("1. Joh 10,11") == ["Johannes 10,11"], "1 John has 5 chapters")
        #expect(refs("1. Joh 3,16\n2. Röm 8,28") == ["Johannes 3,16", "Römer 8,28"], "a list")
        #expect(refs("1. Joh 3,16\nund weiter") == ["1. Johannes 3,16"])
        #expect(MarkdownBlocks.parse("1. Mose 3,14 brennt") == [.paragraph("1. Mose 3,14 brennt")])
        #expect(MarkdownBlocks.parse("2. Kor 5,17") == [.paragraph("2. Kor 5,17")])
        #expect(MarkdownBlocks.parse("1. Joh 3,16\n2. Röm 8,28") == [.item(indent: 0, marker: .number(1), text: "Joh 3,16", line: 0),
                                                                     .item(indent: 0, marker: .number(2), text: "Röm 8,28", line: 1)])
        #expect(MarkdownBlocks.parse("1. Mose war Hirte") == [.item(indent: 0, marker: .number(1), text: "Mose war Hirte", line: 0)])
        #expect(NotesRenderer.markdownToHTML("1. Johannes 4,8") { _ in nil }.contains("https://ref.ly/1Jn4.8"))
    }

    @Test func abbreviationsAreNoSpellingMistakes() {
        #expect(BibleRefs.words(in: "Röm 8,28 und 1. Kor 13, Hirte") == ["röm", "kor"])
    }
}
