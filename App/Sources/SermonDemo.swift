import Foundation
import KSSCore

/// A small Logos data folder with sermons – for the self-test and the CI screenshots (never Logos' own files).
enum SermonDemo {
    @discardableResult
    static func writeFixture(root: URL) throws -> URL {
        let db = root.appendingPathComponent("Documents/demo.p1/Documents/Sermon/Sermon.db")
        let x = LogosFixture.xaml
        let iso = ISO8601DateFormatter()
        func ago(_ h: Double) -> String { iso.string(from: Date().addingTimeInterval(-h * 3600)) }
        let psalm = #"{"reference":{"raw":"bible+lut.19.23.1-19.23.4"},"resource":{"abbreviatedTitle":"LUT 2017"}}"#
        let john = #"{"reference":{"raw":"bible+lut.64.10.11-64.10.14"},"resource":{"abbreviatedTitle":"LUT 2017"}}"#
        var main: [LogosFixture.Block] = [
            .init("heading1", x("Einleitung: Wem vertraue ich?")),
            .init("text", x("Wir leben in einer Zeit, in der Vertrauen knapp geworden ist. Wem glauben wir noch – Nachrichten, Experten, Freunden? Der **23. Psalm** setzt einen ganz anderen Anfang.")),
            .init("passage", x("Der HERR ist mein Hirte, mir wird nichts mangeln. Er weidet mich auf einer grünen Aue und führet mich zum frischen Wasser. Er erquicket meine Seele. Er führet mich auf rechter Straße um seines Namens willen. Und ob ich schon wanderte im finstern Tal, fürchte ich kein Unglück; denn du bist bei mir, dein Stecken und Stab trösten mich."), passage: psalm),
            .init("heading1", x("1. Der Hirte kennt den Weg")),
            .init("text", x("David war selbst Hirte. Er wusste: Schafe sehen nicht weit. Sie brauchen jemanden, der vorausgeht.")),
            .init("bullet", x("Grüne Aue: Versorgung, nicht Überfluss")),
            .init("bullet", x("Frisches Wasser: Ruhe, die erfrischt")),
            .init("bullet", x("Rechte Straße: Richtung, wenn ich sie selbst nicht sehe"), indent: 1),
            .init("heading2", x("Anwendung")),
            .init("number", x("Wo laufe ich gerade voraus, statt zu folgen?")),
            .init("number", x("Welche „grüne Aue“ übersehe ich in dieser Woche?")),
            .init("illustration", x("Die Bergführerin, die beim Abstieg im Nebel als Einzige den Weg kannte – und darum ganz vorn ging, nicht ganz hinten.")),
            .init("heading1", x("2. Der Hirte bleibt im finsteren Tal")),
            .init("passage", x("Ich bin der gute Hirte. Der gute Hirte lässt sein Leben für die Schafe. Ich bin der gute Hirte und kenne die Meinen und die Meinen kennen mich."), passage: john),
            .init("clipping", x("Der Psalm verspricht nicht, dass das Tal ausbleibt – er verspricht, dass wir darin nicht allein sind."), clipping: #"{"resource":{"title":"Kommentar zu den Psalmen"}}"#),
            .init("prompt", x("Hier eine persönliche Geschichte einfügen?")),
            .init("heading1", x("Schluss")),
            .init("text", x("Der gute Hirte geht voraus, bleibt bei uns und bringt uns nach Hause: *„Ich werde bleiben im Hause des HERRN immerdar.“*")),
        ]
        // a longer body for the page-breaking check
        for i in 1...6 {
            main.insert(.init("text", x("Gedanke \(i): Vertrauen wächst nicht im Kopf, sondern auf dem Weg. Wer dem Hirten folgt, lernt ihn kennen – Schritt für Schritt, auch dann, wenn der Weg nicht so verläuft, wie wir es geplant hatten. Genau dort zeigt sich, ob wir wirklich glauben, dass er den Weg kennt.")), at: 6)
        }
        try LogosFixture.write([
            .init(id: 11, title: "Der gute Hirte", series: "Psalmen, die tragen", modified: ago(2),
                  occasions: #"[{"date":"2026-12-07T10:00:00Z","venue":"Gemeinde Mitte","service":"Gottesdienst"}]"#,
                  tags: #"{"referenceTags":["Ps 23","Joh 10,11-14"],"topicTags":[{"title":"Vertrauen"}]}"#, blocks: main),
            .init(id: 12, title: "Advent: Warten lernen", series: "Advent", modified: ago(26),
                  blocks: [.init("heading1", x("Warten ist nicht Nichtstun")), .init("text", x("Gedanken zu Jesaja 40."))]),
            .init(id: 13, title: "Gnade für Müde", modified: ago(80),
                  blocks: [.init("text", x("Kommt her zu mir, alle, die ihr mühselig und beladen seid."))]),
            .init(id: 14, title: "Erntedank 2026", modified: ago(24 * 60),
                  blocks: [.init("text", x("Dankbarkeit als Haltung."))]),
            .init(id: 15, title: "Vorlage Predigt", modified: ago(1), template: true, blocks: []),
        ], to: db)
        return db
    }
}
