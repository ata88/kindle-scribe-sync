import Foundation
import Testing
@testable import KSSCore

/// Pages whose "PNG" is their text: drawn as handwriting for measuring, cut in parts by rows.
private struct WrittenPages: ImageTools {
    static func rows(_ png: Data) -> [String] { String(decoding: png, as: UTF8.self).components(separatedBy: "\n") }
    static let top = 110.0, pitch = 44.0

    static func draw(_ png: Data) -> InkDiff.Gray {
        var p = Handwriting(seed: 7)
        for (i, l) in rows(png).enumerated() where !l.isEmpty {
            let bullet = l.hasPrefix("- ")
            if bullet { for a in 0..<7 { let y = p.top + (Double(i) - 0.2) * p.pitch; p.stroke(140 + Double(a), y - 3, y + 3, slant: 0) } }
            p.write(bullet ? String(l.dropFirst(2)) : l, row: i, x: bullet ? 162 : 140)
        }
        return p.g
    }
    func pixelHash(_ png: Data) -> String? { String(decoding: png, as: UTF8.self) }
    func pixelSize(_ png: Data) -> (width: Int, height: Int)? { (900, 1200) }
    func cropFigure(_ png: Data, box: NormRect) -> (png: Data, box: NormRect)? { nil }
    func grayscale(_ png: Data, width: Int) -> InkDiff.Gray? { Self.draw(png) }
    func strip(_ png: Data, top: Double, bottom: Double) -> Data? {
        let part = Self.rows(png).enumerated().filter { let y = (Self.top + (Double($0.offset) - 0.2) * Self.pitch) / 1200; return y >= top && y < bottom }
        return Data(("PART\n" + part.map(\.element).joined(separator: "\n")).utf8)
    }
}

/// Stops at a line of the page, as if nothing came after it; reads parts of a page completely.
private final class StoppingRecognizer: PageRecognizer, @unchecked Sendable {
    let modelName = "stops"
    var stopsAt: String?
    var calls: [String] = []
    var failsOnParts = false
    func prepare() async throws {}
    func release() async {}
    func recognize(png: Data, context: RecognitionContext, onPartial: @escaping @Sendable (String) -> Void) async throws -> RecognitionResult {
        var rows = WrittenPages.rows(png)
        let part = rows.first == "PART"
        calls.append(part ? "part" : "page")
        if part { rows.removeFirst() }
        if part, failsOnParts { throw NSError(domain: "x", code: 1) }
        if !part, let stopsAt, let i = rows.firstIndex(of: stopsAt) { rows = Array(rows[..<i]) }
        return RecognitionPrompt.parse("<text>\n" + rows.joined(separator: "\n") + "\n</text>\n<grafiken>[]</grafiken>")
    }
}

@Suite struct CompletenessTests {
    static let whole = """
    Psalm 115, 57-64
    - Gottes Wort zu meinem Weg
    - und so weiter lesen
    - Vertrauen auf den Herrn
    - Hilfe und Schild sein

    Anwendung
    - Geduld mit den Kindern
    - Frage an die Gemeinde stellen
    - Anna wegen Termin anrufen
    - Dank für den guten Tag
    """
    static let half = whole.components(separatedBy: "\n\nAnwendung")[0]
    static let others = [
        "Einkauf für Samstag\n- Milch und frisches Brot\n- Kartoffeln vom Hof\n- Blumen für Mutter\n- Eier und Butter",
        "Sitzung am Montag\n- Termin mit Müller klären\n- Angebot noch einmal prüfen\n- Raum für Herbst buchen",
        "Predigt im Advent\n- Warten lernen wie Simeon\n- Licht kommt in die Welt\n- Beispiel mit dem Bergführer\n- Lied danach singen",
        "Hauskreis am Abend\n- Wer bringt Kuchen mit\n- Text gemeinsam lesen\n- Zeit zum Beten lassen",
    ]

    private struct Setup {
        let store: LibraryStore, source = FakeSource(), notes = FakeNotes(), recognizer = StoppingRecognizer()
        init() throws { store = try LibraryStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("kss-\(UUID().uuidString)")) }
        var engine: SyncEngine {
            SyncEngine(store: store, source: source, recognizer: recognizer, images: WrittenPages(), notes: notes, log: EventLog(),
                       recognitionAllowed: { (true, "") }, learning: nil)
        }
    }

    @Test func aMissingHalfIsNoticed() throws {
        let gray = WrittenPages.draw(page(Self.whole))
        let usual = Completeness.usual(try Self.others.map { try #require(Completeness.density($0, gray: WrittenPages.draw(page($0)), figures: [])) })
        #expect(!Completeness.isDoubtful(Self.whole, gray: gray, figures: [], usual: usual))
        #expect(Completeness.isDoubtful(Self.half, gray: gray, figures: [], usual: usual))
        #expect(Completeness.isDoubtful("(leere Seite)", gray: gray, figures: [], usual: usual))
        #expect(!Completeness.isDoubtful("(leere Seite)", gray: InkDiff.Gray(width: 900, height: 1200), figures: [], usual: usual))
        for o in Self.others { #expect(!Completeness.isDoubtful(o, gray: WrittenPages.draw(page(o)), figures: [], usual: usual)) }
    }

    @Test func partsAreCutBetweenTheLines() {
        let parts = Completeness.parts(WrittenPages.draw(page(Self.whole)))
        #expect(parts.count == 2 && parts[0].top == 0 && parts[1].bottom == 1 && parts[0].bottom == parts[1].top)
        #expect(parts.last?.gap == true)   // at the free line
    }

    @Test func whatTheModelLeftOutIsReadAndAdded() async throws {
        let s = try Setup()
        s.recognizer.stopsAt = "Anwendung"
        s.source.set("o", .init(title: "Andere", folder: [], mtime: 1, pages: Self.others.map { page($0) }))
        _ = try await s.engine.run()
        #expect(s.recognizer.calls == ["page", "page", "page", "page"])
        s.source.set("a", .init(title: "Stille Zeit", folder: [], mtime: 1, pages: [page(Self.whole)]))
        _ = try await s.engine.run()
        #expect(s.recognizer.calls.suffix(3) == ["page", "part", "part"])
        #expect(s.store.notebook("a")?.pages[0].text == Self.whole)
    }

    @Test func pagesAlreadyReadAreCompletedAndCorrectionsStay() async throws {
        let s = try Setup()
        s.source.set("o", .init(title: "Andere", folder: [], mtime: 1, pages: Self.others.map { page($0) }))
        s.source.set("a", .init(title: "Stille Zeit", folder: [], mtime: 1, pages: [page(Self.whole)]))
        _ = try await s.engine.run()
        var nb = try #require(s.store.notebook("a"))
        nb.pages[0].ocrText = Self.half
        nb.pages[0].userText = Self.half.replacingOccurrences(of: "Hilfe und Schild sein", with: "Er ist Hilfe und Schild")
        try s.store.save(nb)
        let before = s.recognizer.calls.count
        #expect(try await s.engine.findIncompletePages() == 1)
        #expect(s.store.notebook("a")?.pages[0].status == .recognized)
        // a failure leaves the text alone, and it is tried again
        s.recognizer.failsOnParts = true
        _ = try await s.engine.run()
        #expect(s.store.notebook("a")?.pages[0].text == nb.pages[0].userText)
        s.recognizer.failsOnParts = false
        _ = try await s.engine.run()
        #expect(!s.recognizer.calls.dropFirst(before).contains("page"))
        let p = try #require(s.store.notebook("a")?.pages[0])
        #expect(p.text == Self.whole.replacingOccurrences(of: "Hilfe und Schild sein", with: "Er ist Hilfe und Schild"))
        #expect(p.ocrText == Self.whole && p.incomplete == nil && !p.needsReading)
        #expect(s.notes.notes.values.contains { $0.html.contains("Anna wegen Termin anrufen") })
        #expect(try await s.engine.findIncompletePages() == 0)
    }

    @Test func aNewPageInFrontDoesNotGetTheNextPagesTextAndCorrections() async throws {
        let h = try Harness()
        h.source.set("a", .init(title: "Heft", folder: [], mtime: 1, pages: [page("p1"), page("p2")]))
        _ = try await h.engine().run()
        try await h.engine().saveCorrection(notebookID: "a", pageIndex: 1, text: "Text: p2 verbessert")
        h.source.mutate("a") { $0.pages = [page("p1"), page("neu"), page("p2")]; $0.mtime = 2 }
        _ = try await h.engine().run()
        let nb = try #require(h.store.notebook("a"))
        #expect(nb.pages.map(\.text) == ["Text: p1", "Text: neu", "Text: p2 verbessert"])
        #expect(h.recognizer.contexts.last?.earlierText == nil)
    }

    // MARK: putting lines in their places

    @Test func missingLinesGoWhereTheyBelong() {
        #expect(Merge.completed("a eins\nb zwei\nf sechs", with: "a eins\nb zwei\n\nc drei drei\n- d vier vier\nf sechs") == "a eins\nb zwei\n\nc drei drei\n- d vier vier\nf sechs")
        #expect(Merge.completed("Titel oben\n- Milch", with: "Titel oben\n- Milch") == nil)
        // read differently is not missing
        #expect(Merge.completed("Titel oben\n- Xylophon\n- Brot", with: "Titel oben\n- Kaffee\n- Brot") == nil)
        #expect(Merge.completed("Unten steht das", with: "Oben ist mehr\n\nUnten steht das") == "Oben ist mehr\n\nUnten steht das")
        #expect(Merge.completed("Text hier\n\n[[Grafik 1]]", with: "Text hier\n\nNoch ein Absatz\n\n[[Grafik 2]]") == "Text hier\n\n[[Grafik 1]]\n\nNoch ein Absatz\n\n[[Grafik 2]]")
    }

    @Test func newLinesAreNeverTornApartByCorrections() {
        let base = "# Psalm 115\n- Hilfe stellen Wort Weg Vertrauen Gnade"
        let ours = "# Psalm 115\n- Hilfe stellex Worr Weg Vertrauer Gnadr"
        let new = "\n\nGebet\n- Anna Gottes Bergführer Herrn\n- ist Weg Beispiel Termin\n- Gottes Gottes Vertrauen mit und mit\n- Gnade zu"
        #expect(Merge.threeWay(base: base, ours: ours, theirs: base + new) == ours + new)
        // typed in the app because it was missing: not twice
        #expect(Merge.threeWay(base: base, ours: base + "\n- Anna Gottes Bergfuhrer Herrn", theirs: base + "\n- Anna Gottes Bergführer Herrn\n- Gnade zu")
                == base + "\n- Anna Gottes Bergfuhrer Herrn\n- Gnade zu")
    }

    /// Many random corrections against many random additions: no crash, no lost line.
    @Test func randomCorrectionsLoseNoNewLine() {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func random(_ n: Int) -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(seed % UInt64(n)) }
        let words = ["Gottes", "Wort", "zu", "meinem", "Weg", "und", "weiter", "Hilfe", "Schild", "Vertrauen", "auf", "den", "Herrn", "Gebet", "Dank", "Anna", "Termin", "Gnade"]
        func line(_ from: Int) -> String { "- " + (0..<(from + random(4))).map { _ in words[random(words.count)] }.joined(separator: " ") }
        var lost = 0
        for n in 0..<400 {
            let base = ["# Titel"] + (0..<(1 + random(5))).map { _ in line(1) }
            var user = base
            for _ in 0...random(3) where user.count > 1 {
                let i = 1 + random(user.count - 1)
                switch random(3) {
                case 0: user[i] = String(user[i].dropLast()) + "x"
                case 1: user.insert(line(1), at: i)
                default: user.remove(at: i)
                }
            }
            let new = ["Abschnitt \(n)"] + (0..<4).map { "- Neu\(n)\($0) " + line(2).dropFirst(2) }
            let merged = Merge.threeWay(base: base.joined(separator: "\n"), ours: user.joined(separator: "\n"),
                                        theirs: (base + [""] + new).joined(separator: "\n")).components(separatedBy: "\n")
            let gone = new.filter { !merged.contains($0) }
            lost += gone.count
            if lost < 4, !gone.isEmpty { Issue.record("\(gone) base \(base) user \(user) merged \(merged)") }
        }
        #expect(lost == 0)
    }
}
