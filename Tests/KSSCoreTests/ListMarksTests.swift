import Foundation
import Testing
@testable import KSSCore

@Suite struct ListMarksTests {
    /// As the standard model really answered for a page with dots in front of the lines.
    @Test func dotsReadAsFullStopsAreBullets() {
        let r = RecognitionPrompt.parse("""
        <text>
        12.11.26 Joh 10, 11-14
        . Himmel gehört dem Herrn
        . Geduld mit den Kindern

        6.11.26 Hauskreis Fragen
        . und so weiter lesen
          . Beispiel mit dem Bergführer
        </text>
        <grafiken>[]</grafiken>
        """)
        #expect(r.markdown == """
        12.11.26 Joh 10, 11-14
        - Himmel gehört dem Herrn
        - Geduld mit den Kindern

        6.11.26 Hauskreis Fragen
        - und so weiter lesen
          - Beispiel mit dem Bergführer
        """)
        let bullets = MarkdownBlocks.parse(r.markdown).filter { if case .item(_, .bullet, _, _) = $0 { true } else { false } }
        #expect(bullets.count == 4)
    }

    @Test(arguments: ["·", "∙", "●", "◦", "▪", "‣", "►"]) func otherMarks(mark: String) {
        #expect(ListMarks.normalized("Titel\n\(mark) Milch\n\(mark)Brot") == "Titel\n- Milch\n- Brot")
        #expect(ListMarks.normalized("\(mark) nur eine") == "- nur eine")
    }

    @Test func dashesAndMarksWithoutASpace() {
        #expect(ListMarks.normalized("– Milch\n– Brot") == "- Milch\n- Brot")
        #expect(ListMarks.normalized("-Milch\n-Brot") == "- Milch\n- Brot")
        #expect(ListMarks.normalized("*Milch\n*Brot") == "- Milch\n- Brot")
        #expect(ListMarks.normalized(".Milch\n.Brot") == "- Milch\n- Brot")
        #expect(ListMarks.normalized("•Milch") == "- Milch")
    }

    @Test(arguments: [
        "- Milch\n* Brot\n• Eier", "1. Milch\n2) Brot", "- [ ] Milch", "# Titel\nText", "12.11.26 Psalm 115", "...\nund weiter",
        "… und weiter", ". . .", "-5 Grad\n-3 Grad", "– Goethe", "*kursiv* und mehr\n*kursiv*", "**fett**\n**auch**", "→ Pfeil\n→ noch einer",
        "| a | b |\n|---|---|", "> . Zitat", "[[Grafik 1]]", ".5 Liter", "–––", "",
    ]) func everythingElseStays(text: String) {
        #expect(ListMarks.normalized(text) == text)
    }

    @Test func pagesAlreadyReadGetTheirBulletsBack() async throws {
        let h = try Harness()
        h.source.set("a", .init(title: "Stille Zeit", folder: [], mtime: 1, pages: [page("p1"), page("p2"), page("p3")]))
        let engine = h.engine()
        _ = try await engine.run()
        var nb = try #require(h.store.notebook("a"))
        nb.pages[0].ocrText = "Psalm 115\n. Gottes Wort\n. Muller"
        nb.pages[0].userText = "Psalm 115\n. Gottes Wort\n. Müller"
        nb.pages[1].ocrText = "Psalm 116\n. Gottes Wort\n. und so weiter"
        nb.pages[1].userText = "Psalm 116\n- Gottes Wort\n- und so weiter"
        try h.store.save(nb)
        #expect(try await engine.applyListMarks() == 2)
        let now = try #require(h.store.notebook("a"))
        #expect(now.pages[0].text == "Psalm 115\n- Gottes Wort\n- Müller")
        #expect(now.pages[0].ocrText == "Psalm 115\n- Gottes Wort\n- Muller")
        #expect(now.pages[1].text == "Psalm 116\n- Gottes Wort\n- und so weiter" && now.pages[1].userText == nil)
        #expect(now.pages[2].text == nb.pages[2].text)
        #expect(h.notes.notes.values.first?.html.contains("<li>Müller</li>") == true)
        #expect(try await engine.applyListMarks() == 0)
    }
}
