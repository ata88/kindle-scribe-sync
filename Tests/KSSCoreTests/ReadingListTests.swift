import Foundation
import Testing
@testable import KSSCore

@Suite struct ReadingListTests {
    let day: TimeInterval = 86_400

    func item(_ id: String, sentDaysAgo: Double?, state: ReadingItem.State = .sent, pinned: Bool = false, now: Date) -> ReadingItem {
        var i = ReadingItem(id: id, url: "https://example.com/\(id)", title: id, state: state, pinned: pinned)
        i.sentAt = sentDaysAgo.map { now.addingTimeInterval(-$0 * day) }
        i.kindleTitle = id
        return i
    }

    @Test func cleanupTakesOnlyOldUnpinnedSentPages() {
        let now = Date()
        let items = [
            item("old", sentDaysAgo: 15, now: now),
            item("fresh", sentDaysAgo: 3, now: now),
            item("pinned", sentDaysAgo: 40, pinned: true, now: now),
            item("sending", sentDaysAgo: 40, state: .sending, now: now),
            item("removed", sentDaysAgo: 40, state: .removed, now: now),
            item("failed", sentDaysAgo: nil, state: .failed, now: now),
        ]
        #expect(ReadingPlan.due(items, keepDays: 14, now: now).map(\.id) == ["old"])
        #expect(ReadingPlan.due(items, keepDays: 30, now: now).isEmpty)
        #expect(ReadingPlan.due(items, keepDays: 0, now: now).isEmpty, "0 = never clean up")
        #expect(ReadingPlan.due(items, keepDays: 7, now: now).map(\.id) == ["old"])
        let at = items[1].cleanupDate(keepDays: 14)!
        #expect(abs(at.timeIntervalSince(now) - 11 * day) < 1)
    }

    @Test func removedPagesLeaveTheListLater() {
        let now = Date()
        var gone = item("gone", sentDaysAgo: 90, state: .removed, now: now)
        gone.removedAt = now.addingTimeInterval(-61 * day)
        var recent = item("recent", sentDaysAgo: 20, state: .removed, now: now)
        recent.removedAt = now.addingTimeInterval(-6 * day)
        #expect(ReadingPlan.expired([gone, recent], now: now).map(\.id) == ["gone"])
    }

    @Test func uniqueKindleTitles() {
        #expect(ReadingPlan.kindleTitle("Der gute Hirte", site: "x.de", taken: []) == "Der gute Hirte")
        #expect(ReadingPlan.kindleTitle("Der gute Hirte", site: "x.de", taken: ["Der gute Hirte"]) == "Der gute Hirte (2)")
        #expect(ReadingPlan.kindleTitle("Der gute Hirte", site: "x.de", taken: ["Der gute Hirte", "Der gute Hirte (2)"]) == "Der gute Hirte (3)")
        #expect(ReadingPlan.kindleTitle("  ", site: "x.de", taken: []) == "x.de")
        #expect(ReadingPlan.kindleTitle(String(repeating: "a", count: 300), site: "", taken: []).count <= 110)
    }

    @Test func findsWebAddresses() {
        #expect(ReadingPlan.webURL(in: "https://example.com/a?b=1")?.absoluteString == "https://example.com/a?b=1")
        #expect(ReadingPlan.webURL(in: "Lies mal das: https://zeit.de/artikel/123. Gut!")?.absoluteString == "https://zeit.de/artikel/123")
        #expect(ReadingPlan.webURL(in: "zeit.de/artikel")?.absoluteString == "https://zeit.de/artikel")
        #expect(ReadingPlan.webURL(in: "nur Text ohne Link") == nil)
        #expect(ReadingPlan.webURL(in: "file:///etc/passwd") == nil)
        #expect(ReadingPlan.webURL(in: "javascript:alert(1)") == nil)
        let scheme = URL(string: "scribesync://read?url=" + "https://example.com/x y".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
        #expect(ReadingPlan.urlFromScheme(scheme)?.host == "example.com")
        #expect(ReadingPlan.urlFromScheme(URL(string: "scribesync://other?url=https://a.de")!) == nil)
        #expect(ReadingPlan.site(of: URL(string: "https://www.spiegel.de/x")!) == "spiegel.de")
    }

    @Test func titlesLoseTheSiteName() {
        let u = URL(string: "https://blog.example.com/x")!
        #expect(ReadingPlan.cleanTitle("Langsam lesen | Beispielblog", siteName: "Beispielblog", url: u) == "Langsam lesen")
        #expect(ReadingPlan.cleanTitle("SPIEGEL – Die Lage am Morgen", siteName: nil, url: URL(string: "https://www.spiegel.de/a")!) == "Die Lage am Morgen")
        #expect(ReadingPlan.cleanTitle("Warum wir lesen - ZEIT ONLINE", siteName: "ZEIT ONLINE", url: URL(string: "https://www.zeit.de/a")!) == "Warum wir lesen")
        #expect(ReadingPlan.cleanTitle("Gnade – und was sie kostet", siteName: "Blog", url: u) == "Gnade – und was sie kostet", "a dash in the title stays")
    }

    @Test func readerPageIsSafeAndMarginFree() {
        let a = ReaderArticle(title: "Ein <Titel>", byline: "Anna Beispiel", siteName: "Beispiel",
                              published: "2026-11-03T08:00:00Z",
                              content: "<div><p onclick=\"steal()\">Hallo <a href=\"javascript:alert(1)\">x</a></p><script>bad()</script><iframe src=\"https://x\"></iframe><img src=\"https://e.com/a.jpg\" loading=\"lazy\"></div>",
                              url: URL(string: "https://example.com/post")!)
        let html = ReaderHTML.document(a, fontSize: 12)
        #expect(!html.contains("onclick") && !html.contains("<script") && !html.contains("<iframe") && !html.contains("javascript:"))
        #expect(!html.contains("loading=\"lazy\""))
        #expect(html.contains("Ein &lt;Titel&gt;"))
        #expect(html.contains("Anna Beispiel · Beispiel · 3. November 2026 · 1 Min. Lesezeit"))
        #expect(html.contains("https://example.com/post"))
        let noImages = ReaderHTML.document(a, images: false)
        #expect(!noImages.contains("<img"))
        #expect(ReaderHTML.prepareScript.contains("classList.add('blk')"))
    }

    @Test func storeRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReadingListStore(root: dir)
        #expect(store.load().settings.keepDays == 14)
        try store.update { $0.items.append(ReadingItem(url: "https://a.de", title: "A")); $0.settings.keepDays = 7 }
        let s = store.load()
        #expect(s.items.count == 1 && s.settings.keepDays == 7 && s.items[0].state == .fetching)
        // older files without settings still load
        try Data(#"{"items":[]}"#.utf8).write(to: store.url)
        #expect(store.load().settings.keepDays == 14)
    }

    @Test func libraryMatchesOnlyOurPage() {
        let now = Date()
        var i = item("Der gute Hirte", sentDaysAgo: 15, now: now)
        i.kindleTitle = "Der gute Hirte"
        func doc(_ t: String, _ a: String, _ kind: KindleLibraryItem.Kind = .document, daysAgo: Double = 15) -> KindleLibraryItem {
            KindleLibraryItem(asin: UUID().uuidString, title: t, author: a, kind: kind, category: "KindlePDoc",
                              acquired: now.addingTimeInterval(-daysAgo * day), acquiredText: "")
        }
        let ours = doc("Der gute Hirte", "Leseliste")
        let book = doc("Der gute Hirte", "Max Lucado", .book)
        let other = doc("Der gute Hirte", "Max Lucado")
        let other2 = doc("Anderes", "Leseliste")
        #expect(ReadingPlan.libraryMatches(i, in: [ours, book, other, other2]).map(\.asin) == [ours.asin])
        // Amazon shows no author: only a document added around the time we sent it
        let noAuthor = doc("Der gute Hirte", "")
        let oldNoAuthor = doc("Der gute Hirte", "", daysAgo: 200)
        #expect(ReadingPlan.libraryMatches(i, in: [noAuthor, oldNoAuthor, other]).map(\.asin) == [noAuthor.asin])
        #expect(ReadingPlan.libraryMatches(i, in: [other, book]).isEmpty, "someone else's document is never touched")
    }
}
