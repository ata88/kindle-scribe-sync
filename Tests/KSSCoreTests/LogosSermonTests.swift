import Foundation
import Testing
@testable import KSSCore

private func tempDB() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("logos-\(UUID().uuidString)")
        .appendingPathComponent("Documents/abc123.p1/Documents/Sermon/Sermon.db")
}

@Suite struct LogosReaderTests {
    @Test func readsSermonsLikeLogosStoresThem() throws {
        let db = tempDB()
        try LogosFixture.write([
            .init(id: 1, title: "Der gute Hirte", series: "Psalmen", modified: "2026-11-30T10:00:00Z",
                  occasions: #"[{"date":"2026-12-07T10:00:00Z","venue":"Gemeinde Mitte","service":"Gottesdienst"}]"#,
                  tags: #"{"referenceTags":["Ps 23"],"topicTags":[{"title":"Vertrauen"}]}"#,
                  blocks: [
                    .init("heading1", LogosFixture.xaml("Einleitung")),
                    .init("text", #"<Paragraph><Run Text="Der Herr ist " /><Run FontWeight="Bold" Text="mein Hirte" /><Run Text=" – &quot;nichts&quot; fehlt." /></Paragraph><Paragraph><Run FontStyle="Italic" Text="Zweiter Absatz" /></Paragraph>"#),
                    .init("bullet", LogosFixture.xaml("Punkt eins"), indent: 1),
                    .init("passage", LogosFixture.xaml("Der HERR ist mein Hirte, mir wird nichts mangeln."),
                          passage: #"{"reference":{"raw":"bible+lut.19.23.1-19.23.3"},"resource":{"abbreviatedTitle":"LUT"}}"#),
                    .init("clipping", LogosFixture.xaml("Ein Zitat aus einem Kommentar."),
                          clipping: #"{"resource":{"title":"Kommentar zu den Psalmen"}}"#),
                  ]),
            .init(id: 2, title: "Älter", modified: "2026-11-01T10:00:00Z", blocks: [.init("text", LogosFixture.xaml("x"))]),
            .init(id: 3, title: "Gelöscht", modified: "2026-12-01T10:00:00Z", deleted: true, blocks: []),
            .init(id: 4, title: "Vorlage", modified: "2026-12-01T10:00:00Z", template: true, blocks: []),
        ], to: db)

        #expect(LogosSermons.databases(root: db.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) == [db])
        let sermons = try LogosSermons.read(db: db)
        #expect(sermons.map(\.title) == ["Der gute Hirte", "Älter"], "newest first, no deleted sermons, no templates")
        let s = sermons[0]
        #expect(s.id == "abc123.p1/1" && s.series == "Psalmen")
        #expect(s.occasions.first?.venue == "Gemeinde Mitte" && s.occasions.first?.date != nil)
        #expect(s.tags == ["Ps 23", "Vertrauen"])
        #expect(s.blocks.map(\.kind) == [.heading(1), .paragraph, .bullet, .passage, .clipping])
        #expect(s.blocks[1].paragraphs == [[InlineRun("Der Herr ist "), InlineRun("mein Hirte", bold: true),
                                             InlineRun(" – \"nichts\" fehlt.")], [InlineRun("Zweiter Absatz", italic: true)]])
        #expect(s.blocks[2].indent == 1)
        #expect(s.blocks[3].reference == "Psalm 23,1–3" && s.blocks[3].source == "LUT")
        #expect(s.blocks[3].passage == BibleRange(book: 19, chapter: 23, verse: 1, endChapter: 23, endVerse: 3))
        #expect(s.passages.contains(BibleRange(book: 19, chapter: 23)), "the tag „Ps 23“ counts as well")
        #expect(!s.passages.contains(BibleRange(book: 19, chapter: 23, verse: 1, endChapter: 23, endVerse: 3)),
                "Ps 23,1–3 lies within Ps 23")
        #expect(s.blocks[4].source == "Kommentar zu den Psalmen")
    }

    @Test func unknownFormatIsReportedNotGuessed() throws {
        let url = tempDB()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let w = try SQLiteDB(path: url.path, readOnly: false)
        try w.execute("CREATE TABLE Documents (Key TEXT, Name TEXT)")
        try w.execute("CREATE TABLE Blocks (DocumentId INTEGER, Content TEXT)")
        #expect(throws: LogosError.unknownFormat("Documents.Id")) { try LogosSermons.read(db: url) }
    }

    @Test func readingNeverChangesTheFile() throws {
        let db = tempDB()
        try LogosFixture.write([.init(id: 1, title: "A", modified: "2026-11-30T10:00:00Z", blocks: [.init("text", LogosFixture.xaml("x"))])], to: db)
        let before = try Data(contentsOf: db)
        _ = try LogosSermons.read(db: db)
        #expect(try Data(contentsOf: db) == before)
        let ro = try SQLiteDB(path: db.path)
        #expect(throws: SQLiteDB.SQLiteError.self) { try ro.execute("DELETE FROM Documents") }
    }

    @Test func richTextVariants() {
        #expect(RichText.parse("Nur Text\nZweite Zeile") == [[InlineRun("Nur Text")], [InlineRun("Zweite Zeile")]])
        #expect(RichText.parse(#"<Paragraph><Bold><Run Text="fett" /></Bold> und <Run>innen</Run></Paragraph>"#)
                == [[InlineRun("fett", bold: true), InlineRun(" und innen")]])
        #expect(RichText.parse(#"<Paragraph><Run Text="a&nbsp;b" TextDecorations="Underline" /></Paragraph>"#)
                == [[InlineRun("a\u{00A0}b", underline: true)]])
        // not well-formed: still the text
        #expect(RichText.parse(#"<Paragraph><Run Text="kaputt" ></Paragraph>"#).first?.first?.text == "kaputt")
    }

    @Test func dates() {
        #expect(LogosSermons.date(.text("2026-11-30T10:00:00Z")) != nil)
        #expect(LogosSermons.date(.text("2026-11-30T10:00:00.1234567")) != nil)
        #expect(LogosSermons.date(.text("2026-11-30 10:00:00")) != nil)
        #expect(LogosSermons.date(.int(1_790_000_000)) == Date(timeIntervalSince1970: 1_790_000_000))
        #expect(LogosSermons.date(.int(1_790_000_000_000)) == Date(timeIntervalSince1970: 1_790_000_000))
        #expect(LogosSermons.date(.text("kein Datum")) == nil)
    }

    @Test func bibleReferences() {
        #expect(BibleReference.format("bible+esv.64.3.16", english: false) == "Johannes 3,16")
        #expect(BibleReference.format("bible.64.3.16-64.3.18", english: false) == "Johannes 3,16–18")
        #expect(BibleReference.format("bible.64.3.16-64.4.2", english: false) == "Johannes 3,16–4,2")
        #expect(BibleReference.format("bible.19.23", english: false) == "Psalm 23")
        #expect(BibleReference.format("bible.1.1.1-2.1.1", english: false) == "1. Mose 1,1–2. Mose 1,1")
        #expect(BibleReference.format("bible.64.3.16", english: true) == "John 3:16")
        #expect(BibleReference.format("page.9-13", english: false) == nil)
    }
}

@Suite struct SermonPlanTests {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    func sermon(_ id: String, minutesAgo: Double, text: String = "Inhalt") -> Sermon {
        Sermon(id: id, title: "Predigt \(id)", modified: now.addingTimeInterval(-minutesAgo * 60),
               blocks: [SermonBlock(kind: .paragraph, paragraphs: [[InlineRun(text)]])])
    }

    @Test func selectionIsTheThreeMostRecentPlusAlways() {
        let s = (1...6).map { sermon("\($0)", minutesAgo: Double($0) * 100) }
        var records: [String: SermonRecord] = [:]
        records["2"] = { var r = SermonRecord(); r.mode = .never; return r }()
        records["6"] = { var r = SermonRecord(); r.mode = .always; return r }()
        let sel = SermonPlan.selection(s, records: records, settings: SermonSyncSettings())
        #expect(sel.map(\.id) == ["6", "1", "3", "4"])
        var off = SermonSyncSettings()
        off.enabled = false
        #expect(SermonPlan.selection(s, records: records, settings: off).isEmpty)
        let empty = Sermon(id: "e", title: "Leer", modified: now)
        #expect(SermonPlan.selection([empty], records: [:], settings: SermonSyncSettings()).isEmpty)
    }

    @Test func waitsWhileBeingWrittenAndForASecondIdenticalRead() {
        var settings = SermonSyncSettings()
        settings.confirmed = true
        let s = sermon("1", minutesAgo: 3)
        let hash = SermonPlan.contentHash(s)
        var r = SermonRecord()
        // edited 3 minutes ago: wait until 10 minutes after the edit
        SermonPlan.observe(hash, record: &r, now: now)
        #expect(SermonPlan.decide(s, hash: hash, record: r, selected: true, settings: settings, now: now)
                == .wait(until: now.addingTimeInterval(7 * 60)))
        // edited long ago, but read for the first time just now: one more identical read needed
        let old = sermon("1", minutesAgo: 120)
        var r2 = SermonRecord()
        SermonPlan.observe(hash, record: &r2, now: now)
        #expect(SermonPlan.decide(old, hash: hash, record: r2, selected: true, settings: settings, now: now)
                == .wait(until: now.addingTimeInterval(60)))
        #expect(SermonPlan.decide(old, hash: hash, record: r2, selected: true, settings: settings, now: now.addingTimeInterval(61)) == .send)
    }

    @Test func firstSendNeedsConfirmationAndUnchangedContentIsNotSentAgain() {
        let s = sermon("1", minutesAgo: 120)
        let hash = SermonPlan.contentHash(s)
        var r = SermonRecord()
        r.seenHash = hash
        r.seenAt = now.addingTimeInterval(-600)
        #expect(SermonPlan.decide(s, hash: hash, record: r, selected: true, settings: SermonSyncSettings(), now: now) == .needsConfirmation)
        var settings = SermonSyncSettings()
        settings.confirmed = true
        r.versions = [SentVersion(hash: hash, kindleTitle: "t", stamp: nil, sentAt: now, state: .sent)]
        // only the date changed in Logos (no content change): nothing to send
        var touched = s
        touched.modified = now.addingTimeInterval(-30 * 60)
        #expect(SermonPlan.contentHash(touched) == hash)
        #expect(SermonPlan.decide(touched, hash: hash, record: r, selected: true, settings: settings, now: now) == .upToDate)
    }

    @Test func failedSendIsRetriedAfterAPause() {
        var settings = SermonSyncSettings()
        settings.confirmed = true
        let s = sermon("1", minutesAgo: 120)
        let hash = SermonPlan.contentHash(s)
        var r = SermonRecord()
        r.seenHash = hash
        r.seenAt = now.addingTimeInterval(-600)
        r.versions = [SentVersion(hash: hash, kindleTitle: "t", stamp: nil, sentAt: now.addingTimeInterval(-60), state: .failed)]
        #expect(SermonPlan.decide(s, hash: hash, record: r, selected: true, settings: settings, now: now)
                == .retryLater(until: now.addingTimeInterval(14 * 60)))
        #expect(SermonPlan.decide(s, hash: hash, record: r, selected: true, settings: settings, now: now.addingTimeInterval(15 * 60)) == .send)
    }

    @Test func oldVersionsAreOnlyRemovedWithNotesInANotebook() {
        var r = SermonRecord()
        r.versions = [
            SentVersion(hash: "a", kindleTitle: "v1", stamp: nil, sentAt: now, state: .sent),
            SentVersion(hash: "b", kindleTitle: "v2", stamp: nil, sentAt: now, state: .removed),
            SentVersion(hash: "c", kindleTitle: "v3", stamp: nil, sentAt: now, state: .sent),
            SentVersion(hash: "d", kindleTitle: "v4", stamp: nil, sentAt: now, state: .sending),
        ]
        var notebook = SermonSyncSettings()
        notebook.workflow = .notebook
        #expect(SermonPlan.removable(r, settings: notebook).map(\.kindleTitle) == ["v1"], "v3 stays until v4 has arrived")
        var onPDF = SermonSyncSettings()
        onPDF.workflow = .onPDF
        #expect(SermonPlan.removable(r, settings: onPDF).isEmpty, "handwriting on the PDF belongs to each version")
    }

    @Test func kindleTitleIsTheSameOnEveryMac() {
        let s = sermon("1", minutesAgo: 0)
        let stamp = Date(timeIntervalSince1970: 1_790_000_000)
        let utc = TimeZone(identifier: "UTC")!
        #expect(SermonPlan.kindleTitle(s, stamp: stamp, english: false, timeZone: utc) == "Predigt 1 – Stand 21.9., 14:13")
        #expect(SermonPlan.kindleTitle(s, stamp: stamp, english: false, timeZone: utc) == SermonPlan.kindleTitle(s, stamp: stamp, english: false, timeZone: utc))
        #expect(SermonPlan.contentHash(s) != SermonPlan.contentHash(sermon("1", minutesAgo: 0, text: "Anders")))
    }

    @Test func stateSurvivesSavingAndOlderFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sermons-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = SermonStore(root: dir)
        try store.update { $0.records["x"] = { var r = SermonRecord(); r.mode = .always; r.title = "X"; return r }() }
        #expect(store.load().records["x"]?.mode == .always)
        try Data(#"{"settings":{"recentCount":5}}"#.utf8).write(to: store.url)
        let s = store.load()
        #expect(s.settings.recentCount == 5 && s.settings.workflow == .onPDF && s.settings.quietMinutes == 10)
        #expect(s.settings.layout.margin == .wide && s.settings.layout.noteSpace && s.settings.deleteAfterImport)
    }
}

@Suite struct SermonNotebookTests {
    @Test func matchesOnlyWhereClear() {
        let sermons = [(id: "a", title: "Der gute Hirte"), (id: "b", title: "Psalm 23"), (id: "c", title: "Gnade")]
        let notebooks = [
            SermonNotebooks.Candidate(id: "n1", title: "Predigt: Der gute Hirte", folder: ["Predigten"]),
            SermonNotebooks.Candidate(id: "n2", title: "psalm 23 notizen", folder: []),
            SermonNotebooks.Candidate(id: "n3", title: "Einkauf", folder: []),
            SermonNotebooks.Candidate(id: "n4", title: "Gnade", folder: []),
            SermonNotebooks.Candidate(id: "n5", title: "Gnade", folder: []),
        ]
        let m = SermonNotebooks.match(sermons: sermons, notebooks: notebooks)
        #expect(m["a"] == "n1" && m["b"] == "n2")
        #expect(m["c"] == nil, "two notebooks fit equally well: ask instead of guessing")
    }
}

@Suite struct SermonRendererTests {
    @Test func htmlForTheScribe() {
        let s = Sermon(id: "x", title: "Der gute Hirte <1>", series: "Psalmen", seriesNumber: 2, blocks: [
            SermonBlock(kind: .heading(1), paragraphs: [[InlineRun("Einleitung")]]),
            SermonBlock(kind: .paragraph, paragraphs: [[InlineRun("Text "), InlineRun("fett", bold: true)]]),
            SermonBlock(kind: .heading(2), paragraphs: [[InlineRun("Unterpunkt")]]),
            SermonBlock(kind: .passage, paragraphs: [[InlineRun("Bibeltext")]], reference: "Psalm 23,1", source: "LUT"),
            SermonBlock(kind: .heading(1), paragraphs: [[InlineRun("Hauptteil")]]),
        ])
        var layout = SermonLayout()
        layout.margin = .narrow
        layout.noteSpace = true
        let html = SermonRenderer.html(s, layout: layout, context: .init(stamp: Date(), notebookHint: "Der gute Hirte",
                                                                          english: false, replacedOnChange: true))
        #expect(html.contains("Der gute Hirte &lt;1&gt;"))
        #expect(html.contains("<span class=\"num\">1</span>Einleitung") && html.contains("<span class=\"num\">1.1</span>Unterpunkt")
                && html.contains("<span class=\"num\">2</span>Hauptteil"))
        #expect(html.contains("<strong>fett</strong>"))
        #expect(html.contains("Psalm 23,1 <span class=\"src\">LUT</span>"))
        #expect(html.components(separatedBy: "class=\"blk notes\"").count - 1 == 2, "note space after each main section")
        #expect(html.contains("Diese Lesekopie wird bei Änderungen ersetzt"))
        #expect(html.contains("width: \(Int(ScribePage.contentWidth(.narrow)))px"))
        #expect(SermonRenderer.markdown(s).contains("## Einleitung"))
        #expect(!html.contains("gradient"), "no gradients: WebKit's PDF turns them black")
        #expect(html.components(separatedBy: "class=\"ln\"").count - 1 == 10)
    }

    @Test func headingsWithTheirOwnNumbersAreNotNumberedAgain() {
        let s = Sermon(id: "x", title: "T", blocks: [
            SermonBlock(kind: .heading(1), paragraphs: [[InlineRun("1. Der Hirte kennt den Weg")]]),
            SermonBlock(kind: .heading(1), paragraphs: [[InlineRun("2. Der Hirte bleibt")]]),
        ])
        let html = SermonRenderer.html(s, layout: SermonLayout(), context: .init(stamp: nil, notebookHint: nil, english: false, replacedOnChange: false))
        #expect(!html.contains("class=\"num\""))
    }
}

@Suite struct SermonPaginationTests {
    typealias B = SermonPagination.Block

    @Test func cutsBetweenBlocksAndKeepsHeadingsWithTheirText() {
        let blocks = [B(top: 0, bottom: 80), B(top: 90, bottom: 180), B(top: 190, bottom: 210, isHeading: true),
                      B(top: 215, bottom: 300), B(top: 310, bottom: 390)]
        let pages = SermonPagination.pages(blocks, total: 390, pageHeight: 250)
        #expect(pages.map(\.0) == [0, 190], "the heading at 190 moves to the next page with its paragraph")
        #expect(pages.last?.1 == 390)
    }

    @Test func tallBlockIsCutBetweenLines() {
        let lines = stride(from: 20.0, through: 600, by: 20).map { $0 }
        let pages = SermonPagination.pages([B(top: 0, bottom: 600, lineBottoms: lines)], total: 600, pageHeight: 250)
        #expect(pages.map(\.0) == [0, 240, 480])
        #expect(pages.allSatisfy { $0.1 - $0.0 <= 250 })
    }

    @Test func everythingIsCoveredOnce() {
        let blocks = (0..<40).map { B(top: Double($0) * 37, bottom: Double($0) * 37 + 30, isHeading: $0 % 7 == 0) }
        let total = 40.0 * 37
        let pages = SermonPagination.pages(blocks, total: total, pageHeight: 519)
        #expect(pages.first?.0 == 0 && pages.last?.1 == total)
        for (a, b) in zip(pages, pages.dropFirst()) { #expect(a.1 == b.0) }
        #expect(pages.allSatisfy { $0.1 - $0.0 <= 519 && $0.1 > $0.0 })
    }
}

@Suite struct DraftNoteMergeTests {
    @Test func reimportKeepsWhatWasTakenOver() {
        let box = NormRect(x0: 0.7, y0: 0.2, x1: 0.95, y1: 0.3)
        var old = DraftNote(id: "1", versionTitle: "v1", page: 0, box: box, context: "a", section: nil, text: "alt",
                            imageFile: "x", importedAt: Date())
        old.integrated = true
        let other = DraftNote(id: "2", versionTitle: "v0", page: 0, box: box, context: "", section: nil, text: "andere",
                              imageFile: "y", importedAt: Date())
        let again = DraftNote(id: "3", versionTitle: "v1", page: 0, box: NormRect(x0: 0.7, y0: 0.2, x1: 0.95, y1: 0.31),
                              context: "a", section: nil, text: nil, imageFile: "z", importedAt: Date())
        let added = DraftNote(id: "4", versionTitle: "v1", page: 1, box: box, context: "b", section: nil, text: nil,
                              imageFile: "w", importedAt: Date())
        let m = SermonPlan.mergeDraftNotes([old, other], new: [again, added], version: "v1")
        #expect(m.map(\.id) == ["2", "3", "4"])
        #expect(m[1].integrated && m[1].text == "alt" && !m[2].integrated)
    }
}
