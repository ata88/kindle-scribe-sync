import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import KSSCore
import SwiftUI
import Metal
import MLX
import UniformTypeIdentifiers
import os

/// Headless checks run by CI against the built app:
///
///   Scribe Sync --self-test                 basic: AppleScript compiles, image pipeline works
///   Scribe Sync --self-test-recognition     also loads a model from $SCRIBE_SELFTEST_MODEL_DIR,
///                                           reads a synthetic handwritten page and unloads it
enum SelfTest {
    static var requested: Bool {
        CommandLine.arguments.contains("--self-test") || CommandLine.arguments.contains("--self-test-recognition")
            || CommandLine.arguments.contains("--self-test-notes") || CommandLine.arguments.contains("--self-test-stk")
            || CommandLine.arguments.contains("--self-test-secrets")
    }

    static func run() async -> Int32 {
        if CommandLine.arguments.contains("--self-test-notes") { return await notesTest() }
        if let i = CommandLine.arguments.firstIndex(of: "--self-test-stk"), i + 1 < CommandLine.arguments.count {
            return stkSignatureTest(vector: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--self-test-secrets"), i + 1 < CommandLine.arguments.count {
            return secretsTest(afterUpdate: CommandLine.arguments[i + 1] == "after")
        }
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " – \(detail)")")
            if !ok { failures += 1 }
        }

        // 1. AppleScript for Apple Notes compiles
        do {
            try await NotesScripting.compileCheck()
            check("notes-applescript-compiles", true)
        } catch {
            check("notes-applescript-compiles", false, error.localizedDescription)
        }

        // Bible references in the reader are links (to Logos, or ref.ly without it)
        let styled = InlineStyler.attributed("Lies Joh 10,11-14 heute", misspelled: [])
        let links = styled.runs.compactMap { $0.link?.absoluteString }
        check("bible-ref-link", links.count == 1 && links[0].hasSuffix("Jn10.11-10.14"), links.joined(separator: ","))

        // 2. image pipeline on a synthetic page with a transparent background
        let page = syntheticPage()
        let tools = MacImageTools()
        let h1 = tools.pixelHash(page), h2 = tools.pixelHash(page)
        check("pixel-hash-stable", h1 != nil && h1 == h2, h1 ?? "nil")
        let size = tools.pixelSize(page)
        check("pixel-size", size?.width == 1240 && size?.height == 1754, "\(size.map { "\($0.width)x\($0.height)" } ?? "nil")")
        // a part of the page is exactly that part, counted from the top
        if let part = tools.strip(page, top: 0.25, bottom: 0.75), let cut = tools.grayscale(part, width: 1240), let whole = tools.grayscale(page, width: 1240) {
            let first = Int(0.25 * 1754.0), same = first + cut.height <= whole.height
                && Array(whole.pixels[(first * 1240)..<((first + cut.height) * 1240)]) == cut.pixels
            check("page-part", cut.width == 1240 && abs(cut.height - 877) <= 1 && same, "\(cut.width)x\(cut.height), same pixels: \(same)")
        } else {
            check("page-part", false, "nil")
        }
        if let crop = tools.cropFigure(page, box: NormRect(x0: 0.50, y0: 0.55, x1: 0.95, y1: 0.85)) {
            let cs = tools.pixelSize(crop.png)
            check("figure-crop", (cs?.width ?? 0) > 100 && crop.box.x0 > 0.45,
                  "crop \(cs.map { "\($0.width)x\($0.height)" } ?? "?") box \(crop.box)")
        } else {
            check("figure-crop", false, "nil")
        }
        if let flat = tools.flattenedForModel(page) {
            // the transparent background must have become white, not black
            let white = cornerIsWhite(flat)
            check("flatten-white-background", white)
        } else {
            check("flatten-white-background", false, "nil")
        }

        // 3. notes HTML embeds a figure
        var nb = NotebookRecord(id: "t", title: "Selbsttest", pages: [
            PageRecord(index: 0, imageHash: "h", imageFile: "f", ocrText: "Text\n[[Grafik 1]]",
                       figures: [Figure(id: 1, box: NormRect(x0: 0, y0: 0, x1: 0.5, y1: 0.5), imageFile: "x")],
                       status: .recognized)])
        nb.folderPath = ["A"]
        let html = NotesRenderer.render(nb, figureURL: { _, _ in URL(fileURLWithPath: "/tmp/fig 1.png") }).html
        check("notes-html-figure", html.contains("<img src=\"file:///tmp/fig%201.png\" />"))

        // 4. dictionary check used by learning (valid word vs. misreading, in the context's language)
        let kw = KnownWords.shared
        let dict: [(String, String, Bool)] = [
            ("Haus", "Das ist ein Haus am See", true), ("Hasu", "Das ist ein Hasu am See", false),
            ("Rat", "Er gab mir einen guten Rat", true), ("Buro", "Treffen im Buro am Montag", false),
            ("Kubanetes", "Das Kubanetes Cluster läuft wieder", false),
            ("fur", "Termin fur Anna am Montag um zehn", false), ("house", "This is a house by the lake", true),
        ]
        for (w, ctx, expected) in dict {
            let got = kw.isKnown(w, context: ctx)
            check("dictionary-\(w)", got == expected, "\(KnownWords.language(of: ctx)): \(got)")
        }

        // 5. sermons from Logos: read a database in Logos' layout and lay out the Scribe PDF
        failures += await sermonTest()
        failures += await readingListTest()
        failures += await previewSizeTest()

        // 6. optional: real recognition with a small model of the same family
        if CommandLine.arguments.contains("--self-test-recognition") {
            failures += await recognitionTest(page: page)
        }

        print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }

    /// The sign-ins must survive an update without macOS asking for a password. `scripts/test-update-secrets.sh`
    /// runs this twice: "before" with one build of the app, "after" with another one signed the same way.
    private static func secretsTest(afterUpdate: Bool) -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " – \(detail)")")
            if !ok { failures += 1 }
        }
        let secret = Data(String(repeating: "geheim ", count: 900).utf8)
        if !afterUpdate {
            for a in ["selftest-old", "selftest-same"] {
                let status = LegacyKeychain.add(secret, account: a)
                check("secrets-old-entry-\(a)", status == errSecSuccess, "status \(status)")
            }
            // the build that wrote an entry may read it: moves without a question
            check("secrets-moved-silently", SecretStore.load(account: "selftest-same") == secret)
            check("secrets-old-entry-gone", LegacyKeychain.read(account: "selftest-same", mayAsk: false).1 == errSecItemNotFound)
            check("secrets-saved", SecretStore.save(secret, account: "selftest-new"))
            let file = SecretStore.file("selftest-new")
            let raw = (try? Data(contentsOf: file)) ?? Data()
            check("secrets-file-encrypted", raw.count > secret.count && raw.range(of: Data("geheim".utf8)) == nil,
                  raw.first == 1 ? "key in the Secure Enclave" : "no Secure Enclave on this machine")
            let mode = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int
            check("secrets-file-private", mode == 0o600, mode.map { String($0, radix: 8) } ?? "nil")
        } else {
            // the cause of the password windows up to 1.6.0 (–25308: macOS wants to ask, but may not)
            let old = LegacyKeychain.read(account: "selftest-old", mayAsk: false)
            check("secrets-old-entry-needs-password", old.0 == nil && old.1 != errSecItemNotFound, "status \(old.1)")
            check("secrets-old-entry-waits", SecretStore.isWaiting("selftest-old"))
            for a in ["selftest-new", "selftest-same"] {
                check("secrets-after-update-\(a)", SecretStore.load(account: a) == secret)
            }
            SecretStore.delete(account: "selftest-new")
            check("secrets-deleted", SecretStore.load(account: "selftest-new") == nil)
            // "sign in again instead": gone without a question, and never asked for again
            SecretStore.delete(account: "selftest-old")
            print("INFO old entry after deleting: status \(LegacyKeychain.read(account: "selftest-old", mayAsk: false).1)")
            check("secrets-old-entry-settled", !SecretStore.isWaiting("selftest-old"))
        }
        return failures == 0 ? 0 : 1
    }

    /// The PDF preview and the scan in the main window must not ask for more width when they are given
    /// more – a view whose size follows its width would make SwiftUI widen the window again and again
    /// (1.5.0 crashed that way at 6920 px; these two were suspected and measured innocent).
    @MainActor
    private static func previewSizeTest() async -> Int {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " – \(detail)")")
            if !ok { failures += 1 }
        }
        // a one-page PDF and a scan-sized PNG
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kss-preview-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pdfURL = dir.appendingPathComponent("p.pdf")
        var box = CGRect(x: 0, y: 0, width: 420, height: 595)
        if let ctx = CGContext(pdfURL as CFURL, mediaBox: &box, nil) {
            ctx.beginPDFPage(nil); ctx.setFillColor(gray: 0.2, alpha: 1); ctx.fill(CGRect(x: 40, y: 500, width: 300, height: 20))
            ctx.endPDFPage(); ctx.closePDF()
        }

        /// width the view asks for (its minimum) after being laid out at `width`
        func demand<V: View>(_ view: V, at width: CGFloat) async -> CGFloat {
            let host = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 600)
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(150))   // PDFView lays its pages out a moment later
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.width
        }

        // what PDFView itself reports – for the record
        let raw = PDFView(frame: NSRect(x: 0, y: 0, width: 500, height: 600))
        raw.autoScales = true
        raw.document = PDFDocument(url: pdfURL)
        raw.layoutSubtreeIfNeeded()
        let rawNarrow = raw.intrinsicContentSize.width
        raw.frame.size.width = 2000
        raw.layoutSubtreeIfNeeded()
        print("INFO pdfview-intrinsic-width – at 500: \(rawNarrow), at 2000: \(raw.intrinsicContentSize.width)")

        let pdfNarrow = await demand(PDFKitView(url: pdfURL), at: 500)
        let pdfWide = await demand(PDFKitView(url: pdfURL), at: 2000)
        check("pdf-preview-width-demand", pdfNarrow < 400 && pdfWide < 400,
              "laid out at 500: asks \(Int(pdfNarrow)), at 2000: asks \(Int(pdfWide))")

        let png = dir.appendingPathComponent("s.png")
        if let img = CGContext(data: nil, width: 1240, height: 1754, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage(),
           let dest = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
        }
        let scanNarrow = await demand(ZoomableImage(url: png), at: 300)
        let scanWide = await demand(ZoomableImage(url: png), at: 2000)
        check("scan-preview-width-demand", scanNarrow < 400 && scanWide < 400,
              "laid out at 300: asks \(Int(scanNarrow)), at 2000: asks \(Int(scanWide))")
        return failures
    }

    /// A web page with menus, ads and a long article: Readability finds the article, the PDF
    /// is margin-free, breaks between paragraphs and keeps nothing of the page around it.
    @MainActor
    private static func readingListTest() async -> Int {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " – \(detail)")")
            if !ok { failures += 1 }
        }
        check("readability-bundled", Bundle.main.url(forResource: "Readability", withExtension: "js") != nil)
        let paragraphs = (1...40).map { i in
            "<p>Absatz \(i): Wer auf dem Scribe liest, liest langsamer und gründlicher. Ohne Werbung, ohne Menüs, ohne Benachrichtigungen bleibt nur der Gedanke des Autors – und Platz für deinen eigenen.</p>"
        }.joined()
        let page = """
        <html><head><title>Langsam lesen | Beispielblog</title><meta property="og:site_name" content="Beispielblog"></head><body>
        <nav><a href="/">Start</a> <a href="/abo">Abo</a> <a href="/shop">Shop</a></nav>
        <div class="ad">ANZEIGE: Jetzt kaufen!</div>
        <article><h1>Langsam lesen</h1><p class="byline">Von Anna Beispiel</p>
        <h2>Warum Papier anders wirkt</h2>\(paragraphs)
        <h2>Fazit</h2><p>Am Ende zählt, was hängen bleibt.</p></article>
        <footer>Impressum · Datenschutz · Cookie-Einstellungen</footer></body></html>
        """
        do {
            let article = try await WebArticleFetcher.extract(html: page, baseURL: URL(string: "https://blog.example.com/langsam-lesen")!)
            check("readability-article", article.title.contains("Langsam lesen") && article.content.contains("Absatz 40")
                  && !article.content.contains("ANZEIGE") && !article.content.contains("Impressum"),
                  "\(article.title), \(article.words) words")
            var layout = SermonLayout()
            layout.margin = .none
            let html = ReaderHTML.document(article, fontSize: 12)
            let pdf = try await SermonPDF.render(html: html, layout: layout, footer: "blog.example.com · Langsam lesen", ruledMargin: false,
                                                 prepare: ReaderHTML.prepareScript, baseURL: article.url, pageScripts: false)
            let doc = PDFDocumentInfo(pdf.data)
            let flat = doc.text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            check("reader-pdf-pages", pdf.pages >= 3 && doc.pages == pdf.pages, "\(pdf.pages) pages")
            check("reader-pdf-text", flat.contains("Langsam lesen") && flat.contains("Absatz 40") && flat.contains("Fazit")
                  && !flat.contains("ANZEIGE"), String(flat.prefix(200)))
            // no paragraph cut in half: every "Absatz n:" starts on some page and its end is on the same or next page
            let starts = (1...40).filter { n in doc.pageTexts.contains { $0.contains("Absatz \(n):") } }
            check("reader-pdf-complete", starts.count == 40, "\(starts.count) of 40 paragraphs found")
            if let dir = ProcessInfo.processInfo.environment["SCRIBE_SELFTEST_OUT"], let d = PDFDocument(data: pdf.data) {
                let out = URL(fileURLWithPath: dir)
                try? pdf.data.write(to: out.appendingPathComponent("reader-selftest.pdf"))
                for i in 0..<min(2, d.pageCount) {
                    guard let p = d.page(at: i) else { continue }
                    let img = p.thumbnail(of: NSSize(width: ScribePage.width * 2, height: ScribePage.height * 2), for: .mediaBox)
                    if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: out.appendingPathComponent("0-selftest-reader-\(i + 1).png"))
                    }
                }
            }
        } catch {
            check("readability-article", false, error.localizedDescription)
        }
        // the bookmarklet's address reaches the list
        let link = URL(string: "scribesync://read?url=https%3A%2F%2Fblog.example.com%2Fa")!
        check("reading-url-scheme", ReadingPlan.urlFromScheme(link)?.absoluteString == "https://blog.example.com/a")
        return failures
    }

    @MainActor
    private static func sermonTest() async -> Int {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " – \(detail)")")
            if !ok { failures += 1 }
        }
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("logos-selftest-\(UUID().uuidString)")
            let db = try SermonDemo.writeFixture(root: root)
            check("logos-found", LogosSermons.databases(root: root).map { $0.resolvingSymlinksInPath().path } == [db.resolvingSymlinksInPath().path])
            let sermons = try LogosSermons.read(db: db)
            check("logos-read", sermons.count == 4 && sermons.first?.title == "Der gute Hirte", "\(sermons.map(\.title))")
            guard let s = sermons.first else { return failures + 1 }
            var layout = SermonLayout()
            layout.margin = .wide
            layout.noteSpace = true
            let html = SermonRenderer.html(s, layout: layout, context: .init(stamp: s.modified, notebookHint: s.title,
                                                                             english: false, replacedOnChange: true))
            let pdf = try await SermonPDF.render(html: html, layout: layout, footer: "Der gute Hirte – Stand", ruledMargin: true)
            let doc = PDFDocumentInfo(pdf.data)
            check("sermon-pdf-pages", pdf.pages >= 3 && doc.pages == pdf.pages, "\(pdf.pages) pages")
            check("sermon-pdf-size", abs(doc.size.width - ScribePage.width) < 1 && abs(doc.size.height - ScribePage.height) < 1,
                  "\(doc.size)")
            let flat = doc.text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            check("sermon-pdf-text", flat.contains("Der gute Hirte") && flat.contains("Psalm 23,1–4") && flat.contains("finsteren Tal"),
                  "\(doc.pageTexts.map(\.count)) chars per page: " + String(flat.prefix(300)))
            if let dir = ProcessInfo.processInfo.environment["SCRIBE_SELFTEST_OUT"] {
                let out = URL(fileURLWithPath: dir)
                try? pdf.data.write(to: out.appendingPathComponent("sermon-selftest.pdf"))
                // pages as images for the review
                if let d = PDFDocument(data: pdf.data) {
                    for i in 0..<min(3, d.pageCount) {
                        guard let page = d.page(at: i) else { continue }
                        let img = page.thumbnail(of: NSSize(width: ScribePage.width * 2, height: ScribePage.height * 2), for: .mediaBox)
                        if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                           let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: out.appendingPathComponent("0-selftest-sermon-\(i + 1).png"))
                        }
                    }
                }
            }

            // the way back: handwriting on the draft (margin + gap), shared as a PDF – found and placed?
            let original = root.appendingPathComponent("sent.pdf")
            try pdf.data.write(to: original)
            let annotated = root.appendingPathComponent("annotated.pdf")
            try DraftAnnotations.simulateAnnotations(original: original, notes: [
                (page: 0, x: 305, y: 250, text: "Beispiel aus dem Urlaub?"),
                (page: 1, x: 40, y: 330, text: "Frage an die Gemeinde stellen"),
            ], to: annotated)
            let found = try DraftAnnotations.extract(original: original, annotated: annotated)
            check("draft-notes-found", found.count == 2, found.map { "p\($0.page) \($0.box)" }.joined(separator: "; "))
            check("draft-notes-context", found.allSatisfy { !$0.context.isEmpty }, found.map(\.context).joined(separator: " | "))
            let unchanged = try DraftAnnotations.extract(original: original, annotated: original)
            check("draft-unchanged-no-notes", unchanged.isEmpty, "\(unchanged.count)")
        } catch {
            check("sermon", false, error.localizedDescription)
        }
        return failures
    }

    private static func recognitionTest(page: Data) async -> Int {
        guard let dirPath = ProcessInfo.processInfo.environment["SCRIBE_SELFTEST_MODEL_DIR"] else {
            print("FAIL recognition – SCRIBE_SELFTEST_MODEL_DIR not set")
            return 1
        }
        let info = ModelInfo(id: "selftest", title: "Selbsttest-Modell", note: "", approxGB: 0, minRAMGB: 0,
                             stopTokens: ["<|im_end|>"])
        let rec = MLXRecognizer(model: info, directoryOverride: URL(fileURLWithPath: dirPath)) { _ in }
        let before = ProcessMemory.footprint()
        do {
            let t0 = Date()
            try await rec.prepare()
            let loaded = ProcessMemory.footprint()
            print("INFO model loaded in \(Int(Date().timeIntervalSince(t0))) s, footprint \(ProcessMemory.format(before)) → \(ProcessMemory.format(loaded)), MLX active \(ProcessMemory.format(UInt64(Memory.activeMemory)))")
            let t1 = Date()
            let ctx = RecognitionContext(notebookTitle: "Selbsttest", pageNumber: 1, pageCount: 1)
            var f = 0
            let result = try await rec.recognize(png: page, context: ctx) { _ in }
            print("INFO recognized in \(Int(Date().timeIntervalSince(t1))) s")
            print("----- markdown -----\n\(result.markdown)\n----- figures: \(result.figures.map { "\($0.id): \($0.box)" }) -----")
            f += await givingWayTest(rec, page: page, expected: result.markdown)
            await rec.release()
            let after = ProcessMemory.footprint()
            print("INFO after release: footprint \(ProcessMemory.format(after)), MLX active \(ProcessMemory.format(UInt64(Memory.activeMemory))), cache \(ProcessMemory.format(UInt64(Memory.cacheMemory)))")
            let lower = result.markdown.lowercased()
            let readSomething = lower.contains("einkauf") || lower.contains("milch") || lower.contains("brot")
            print("\(readSomething ? "PASS" : "FAIL") recognition-reads-text")
            if !readSomething { f += 1 }
            let freed = Memory.activeMemory < 200 * 1024 * 1024
            print("\(freed ? "PASS" : "FAIL") model-memory-released (MLX active \(ProcessMemory.format(UInt64(Memory.activeMemory))))")
            if !freed { f += 1 }
            return f
        } catch {
            print("FAIL recognition – \(error.localizedDescription)")
            await rec.release()
            return 1
        }
    }

    /// The recognition pauses while the app is being used, reads the same text afterwards, and the graphics
    /// chip answers quickly in the meantime.
    private static func givingWayTest(_ rec: MLXRecognizer, page: Data, expected: String) async -> Int {
        let ctx = RecognitionContext(notebookTitle: "Selbsttest", pageNumber: 1, pageCount: 1)
        let pieces = OSAllocatedUnfairLock(initialState: [Double]())
        @Sendable func now() -> Double { ProcessInfo.processInfo.systemUptime }
        let probe = GPUProbe()
        let idle = await probe?.latency(for: 1.5)
        let reading = Task { try await rec.recognize(png: page, context: ctx) { _ in pieces.withLock { $0.append(now()) } } }
        for _ in 0..<600 where pieces.withLock({ $0.isEmpty }) { try? await Task.sleep(for: .milliseconds(100)) }
        let busy = await probe?.latency(for: 1.5)
        // three seconds of scrolling
        let start = now()
        let scrolling = Task.detached { while !Task.isCancelled { UserActivity.shared.note(); try? await Task.sleep(for: .milliseconds(16)) } }
        try? await Task.sleep(for: .milliseconds(600))
        let paused = await probe?.latency(for: 2)
        try? await Task.sleep(for: .milliseconds(200))
        scrolling.cancel()
        let end = now()
        let result = try? await reading.value
        let during = pieces.withLock { $0.filter { $0 > start + 0.6 && $0 < end }.count }, later = pieces.withLock { $0.filter { $0 >= end }.count }
        print("INFO graphics chip answers after (median / slowest 5 %): idle \(idle ?? "-"), reading \(busy ?? "-"), reading while scrolling \(paused ?? "-")")
        print("INFO pieces of text while scrolling: \(during), afterwards: \(later)")
        var f = 0
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") \(name)"); if !ok { f += 1 } }
        check("recognition-pauses-while-scrolling", during == 0)
        check("recognition-reads-the-same-after-a-pause", result?.markdown == expected)
        return f
    }

    /// Small jobs for the graphics chip, one per frame like the screen's: how long until each is done.
    private final class GPUProbe: @unchecked Sendable {
        private let queue: MTLCommandQueue, buffer: MTLBuffer
        init?() {
            guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(), let b = d.makeBuffer(length: 1 << 20) else { return nil }
            queue = q; buffer = b
        }
        func latency(for seconds: Double) async -> String {
            await withCheckedContinuation { done in
                Thread.detachNewThread { [self] in
                    var ms: [Double] = []
                    let end = ProcessInfo.processInfo.systemUptime + seconds
                    while ProcessInfo.processInfo.systemUptime < end {
                        let t0 = ProcessInfo.processInfo.systemUptime
                        if let c = queue.makeCommandBuffer(), let e = c.makeBlitCommandEncoder() {
                            e.fill(buffer: buffer, range: 0..<buffer.length, value: 1)
                            e.endEncoding(); c.commit(); c.waitUntilCompleted()
                        }
                        ms.append((ProcessInfo.processInfo.systemUptime - t0) * 1000)
                        Thread.sleep(forTimeInterval: 0.008)
                    }
                    ms.sort()
                    done.resume(returning: String(format: "%.1f / %.1f ms", ms[ms.count / 2], ms[ms.count * 95 / 100]))
                }
            }
        }
    }

    /// `--self-test-notes`: writes a note with two sketches through the app's real Notes
    /// code, updates it, and checks that Notes stored the image data at the right places.
    private static func notesTest() async -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " – \(detail)")")
            if !ok { failures += 1 }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Scribe Sync Notes Test/nb 1")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tools = MacImageTools()
        let page = syntheticPage()
        guard let crop = tools.cropFigure(page, box: NormRect(x0: 0.6, y0: 0.55, x1: 0.85, y1: 0.76)) else {
            print("FAIL notes – no crop"); return 1
        }
        let f1 = dir.appendingPathComponent("fig-0001-1.png"), f2 = dir.appendingPathComponent("fig-0001-2.png")
        try? crop.png.write(to: f1); try? crop.png.write(to: f2)
        var nb = NotebookRecord(id: "selftest", title: "Scribe Sync Selbsttest", pages: [
            PageRecord(index: 0, imageHash: "h", imageFile: "f", ocrText: "ERSTER TEXT\n[[Grafik 1]]\nZWEITER TEXT\n[[Grafik 2]]\nDRITTER TEXT",
                       figures: [Figure(id: 1, box: crop.box, imageFile: "1"), Figure(id: 2, box: crop.box, imageFile: "2")],
                       status: .recognized)])
        let notes = NotesScripting(accountName: { "" })
        let watch = await HangWatch()
        defer { watch.stop() }
        func verify(_ id: String, _ label: String) async {
            try? await Task.sleep(for: .seconds(3))
            let body = (try? await NotesScripting.body(noteID: id)) ?? ""
            let empty = body.components(separatedBy: "base64,(null)").count - 1
            let images = body.components(separatedBy: "src=\"data:image").count - 1
            let order = [body.range(of: "ERSTER")?.lowerBound, body.range(of: "data:image")?.lowerBound,
                         body.range(of: "ZWEITER")?.lowerBound, body.range(of: "DRITTER")?.lowerBound]
            let ordered = order.allSatisfy { $0 != nil } && zip(order, order.dropFirst()).allSatisfy { $0! < $1! }
            check("notes-images-\(label)", images == 2 && empty == 0 && ordered,
                  "images \(images), empty \(empty), in order \(ordered)")
        }
        do {
            var out = NotesRenderer.render(nb, figureURL: { _, f in f.imageFile == "1" ? f1 : f2 })
            let id = try await notes.publish(html: out.html, images: out.images, existingNoteID: nil,
                                             folderPath: ["Scribe Sync Selbsttest"])
            check("notes-created", id.hasPrefix("x-coredata"), id)
            await verify(id, "new")
            print("INFO before update: " + (await NotesScripting.debug(noteID: id, folderPath: ["Scribe Sync Selbsttest"])))
            nb.pages[0].ocrText = "ERSTER TEXT geändert\n[[Grafik 1]]\nZWEITER TEXT\n[[Grafik 2]]\nDRITTER TEXT"
            out = NotesRenderer.render(nb, figureURL: { _, f in f.imageFile == "1" ? f1 : f2 })
            let id2 = try await notes.publish(html: out.html, images: out.images, existingNoteID: id,
                                              folderPath: ["Scribe Sync Selbsttest"])
            check("notes-updated-in-place", id2 == id, id2)
            await verify(id2, "updated")
            // a title with the list right below it: no blank line of Notes' own in between
            nb.pages[0].figures = []
            nb.pages[0].ocrText = "# 11.12.26 Psalm 115\n- Erster Punkt\n- Zweiter Punkt\n\nNach der Leerzeile"
            out = NotesRenderer.render(nb, figureURL: { _, _ in nil })
            _ = try await notes.publish(html: out.html, images: [], existingNoteID: id2, folderPath: ["Scribe Sync Selbsttest"])
            try? await Task.sleep(for: .seconds(2))
            let plain = (try? await NotesScripting.plainText(noteID: id2)) ?? ""
            let lines = plain.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces.union(["•", "\t"])) }
            let title = lines.firstIndex { $0.contains("Psalm 115") }
            check("notes-no-blank-line-under-title", title.map { $0 + 1 < lines.count && lines[$0 + 1].contains("Erster Punkt") } ?? false,
                  lines.prefix(12).joined(separator: "⏎"))
            check("notes-blank-line-kept", lines.firstIndex { $0.contains("Nach der") }.map { $0 > 0 && lines[$0 - 1].isEmpty } ?? false)
            try? await NotesScripting.delete(noteID: id2)
            // Notes takes its time – the app must not wait for it
            let stall = watch.take()
            check("notes-main-thread-free", stall.worst < 250, "longest stall \(Int(stall.worst)) ms")
        } catch {
            check("notes-publish", false, error.localizedDescription)
        }
        print(failures == 0 ? "NOTES SELFTEST OK" : "NOTES SELFTEST FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }

    /// `--self-test-stk VECTOR`: the Send-to-Kindle request signature made with the Mac's
    /// crypto must equal the reference made by Python (scripts/stk-vector.py).
    private static func stkSignatureTest(vector: URL) -> Int32 {
        guard let data = try? Data(contentsOf: vector),
              let v = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let pem = v["pem"], let adp = v["adp"], let date = v["date"], let path = v["path"],
              let body = v["body"], let expected = v["header"] else {
            print("FAIL stk-vector – unreadable"); return 1
        }
        let reg = STKRegistration(privateKeyPEM: pem, adpToken: adp, deviceType: "A1K6D1WRW0MALS", userName: "",
                                  userDeviceName: "", homeRegion: nil)
        do {
            let header = try STK.requestDigest(method: "POST", path: path, body: body, date: date,
                                               registration: reg, crypto: MacSTKCrypto())
            let ok = header == expected
            print("\(ok ? "PASS" : "FAIL") stk-request-signature\(ok ? "" : " – got \(header.prefix(24))…, want \(expected.prefix(24))…")")
            // and the body the app builds for that call is byte-identical to the reference client's
            let fmt = ISO8601DateFormatter()
            let req = try STK.apiRequestForSelfTest(path, registration: reg, crypto: MacSTKCrypto(), now: fmt.date(from: date)!)
            let sameBody = String(decoding: req.body ?? Data(), as: UTF8.self) == body
                && req.headers["X-ADP-Request-Digest"] == expected
            print("\(sameBody ? "PASS" : "FAIL") stk-request-complete")
            return ok && sameBody ? 0 : 1
        } catch {
            print("FAIL stk-request-signature – \(error.localizedDescription)")
            return 1
        }
    }

    /// A 1240x1754 page, transparent background, handwriting-style text and a small sketch.
    static func syntheticPage() -> Data {
        syntheticPage(lines: ["Einkaufsliste", "- Milch", "- Brot", "- Äpfel", "Termin mit Anna am Montag"], sketch: true)
    }

    static func syntheticPage(lines: [String], sketch: Bool) -> Data {
        let w = 1240, h = 1754
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        let fontName = NSFont(name: "Noteworthy-Bold", size: 64) != nil ? "Noteworthy-Bold" : "Helvetica"
        for (i, line) in lines.enumerated() {
            let font = CTFontCreateWithName(fontName as CFString, i == 0 ? 80 : 60, nil)
            let attr = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            let ctLine = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 110, y: h - 200 - i * 120)
            CTLineDraw(ctLine, ctx)
        }
        // sketch: a house in the lower right
        if sketch {
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
        ctx.setLineWidth(8)
        ctx.stroke(CGRect(x: 760, y: 420, width: 280, height: 220))
        ctx.move(to: CGPoint(x: 740, y: 640)); ctx.addLine(to: CGPoint(x: 900, y: 790)); ctx.addLine(to: CGPoint(x: 1060, y: 640))
        ctx.strokePath()
        }
        let img = ctx.makeImage()!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    private static func cornerIsWhite(_ img: CGImage) -> Bool {
        var px = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(img.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1))!, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return px[0] > 240 && px[1] > 240 && px[2] > 240
    }
}

/// Page count, size and text of a PDF (for checks).
struct PDFDocumentInfo {
    let pages: Int
    let size: CGSize
    let text: String
    let pageTexts: [String]
    init(_ data: Data) {
        let d = PDFDocument(data: data)
        pages = d?.pageCount ?? 0
        size = d?.page(at: 0)?.bounds(for: .mediaBox).size ?? .zero
        pageTexts = (0..<pages).map { d?.page(at: $0)?.string ?? "" }
        text = pageTexts.joined(separator: "\n")
    }
}
