import Foundation

/// Platform image operations (CoreGraphics on macOS, fakes in tests).
public protocol ImageTools: Sendable {
    /// Hash of the decoded pixels, so re-encoded identical pages compare equal.
    func pixelHash(_ png: Data) -> String?
    func pixelSize(_ png: Data) -> (width: Int, height: Int)?
    /// Crop a figure; implementations may tighten the box to the ink inside it.
    func cropFigure(_ png: Data, box: NormRect) -> (png: Data, box: NormRect)?
    /// The page as an 8-bit gray image of the given width (for measuring its lines); nil if not available.
    func grayscale(_ png: Data, width: Int) -> InkDiff.Gray?
    /// A horizontal part of the page (0…1 from the top) in full resolution; nil if not available.
    func strip(_ png: Data, top: Double, bottom: Double) -> Data?
}

extension ImageTools {
    public func grayscale(_ png: Data, width: Int) -> InkDiff.Gray? { nil }
    public func strip(_ png: Data, top: Double, bottom: Double) -> Data? { nil }
}

/// Writes a notebook into Apple Notes and returns the note's id.
public protocol NotesPublisher: Sendable {
    /// `images`: the files the HTML references; the publisher makes them readable for Notes.
    func publish(html: String, images: [URL], existingNoteID: String?, folderPath: [String]) async throws -> String
}

public struct SyncSettings: Sendable {
    public var renderSize = RenderSize()
    public var notesEnabled = true
    public var notesRootFolder = "Kindle Scribe"
    public var attachPageImages = false
    /// A small grey "Page 2" where a page starts (off: pages simply follow each other).
    public var pageLabels = false
    public init() {}
}

public struct SyncProgress: Sendable, Equatable {
    public enum Phase: String, Sendable { case idle, listing, downloading, recognizing, publishing }
    public var phase: Phase
    /// Notebook title the phase works on ("" while listing).
    public var detail: String
    public var done: Int
    public var total: Int
    public var notebookID: String?
    public var pageIndex: Int?

    public init(phase: Phase, detail: String, done: Int, total: Int, notebookID: String? = nil, pageIndex: Int? = nil) {
        self.phase = phase; self.detail = detail; self.done = done; self.total = total
        self.notebookID = notebookID; self.pageIndex = pageIndex
    }

    public static let idle = SyncProgress(phase: .idle, detail: "", done: 0, total: 0)
}

public struct SyncReport: Sendable {
    public var checked = 0
    public var downloadedNotebooks: [String] = []
    public var recognizedPages = 0
    public var deferredPages = 0
    public var published: [String] = []
    public var deleted: [String] = []
    public var errors: [String] = []
}

public actor SyncEngine {
    private let store: LibraryStore
    private let source: NotebookSource
    private let recognizer: PageRecognizer
    private let images: ImageTools
    private let notes: NotesPublisher?
    private let log: EventLog
    private var settings: SyncSettings
    private let recognitionAllowed: @Sendable () -> (Bool, String)
    private let onProgress: @Sendable (SyncProgress) -> Void
    private let onChange: @Sendable (NotebookRecord) -> Void
    private let onPartialText: @Sendable (String, Int, String) -> Void
    private let learning: LearningStore?
    private var running = false

    public init(store: LibraryStore, source: NotebookSource, recognizer: PageRecognizer, images: ImageTools,
                notes: NotesPublisher?, log: EventLog, settings: SyncSettings = SyncSettings(),
                recognitionAllowed: @escaping @Sendable () -> (Bool, String) = { (true, "") },
                onProgress: @escaping @Sendable (SyncProgress) -> Void = { _ in },
                onChange: @escaping @Sendable (NotebookRecord) -> Void = { _ in },
                onPartialText: @escaping @Sendable (String, Int, String) -> Void = { _, _, _ in },
                learning: LearningStore? = nil) {
        self.store = store; self.source = source; self.recognizer = recognizer; self.images = images
        self.notes = notes; self.log = log; self.settings = settings
        self.recognitionAllowed = recognitionAllowed; self.onProgress = onProgress; self.onChange = onChange
        self.onPartialText = onPartialText
        self.learning = learning
    }

    public func update(settings: SyncSettings) { self.settings = settings }
    public var isRunning: Bool { running }

    // MARK: full pass

    public func run(force: Bool = false) async throws -> SyncReport {
        guard !running else {
            log.log(.sync, L("Abgleich läuft bereits – übersprungen"))
            return SyncReport()
        }
        running = true
        defer { running = false; onProgress(.idle) }
        var report = SyncReport()
        log.log(.sync, force ? L("Vollständiger Neuabgleich gestartet") : L("Abgleich gestartet"))

        onProgress(SyncProgress(phase: .listing, detail: "", done: 0, total: 0))
        let items = try await source.listItems()
        log.log(.amazon, L("%ld Notizbücher in der Amazon-Cloud", items.count))
        // An empty answer while we know notebooks may be a hiccup on Amazon's side: only
        // believe "everything was deleted" when it comes twice in a row.
        let emptyMarker = store.root.appendingPathComponent(".empty-listing")
        var trustDeletions = true
        if items.isEmpty && !store.all().isEmpty {
            trustDeletions = FileManager.default.fileExists(atPath: emptyMarker.path)
            if !trustDeletions {
                FileManager.default.createFile(atPath: emptyMarker.path, contents: nil)
                log.log(.amazon, L("Amazon meldet keine Notizbücher – wird beim nächsten Abgleich bestätigt"), level: .warning)
            }
        } else {
            try? FileManager.default.removeItem(at: emptyMarker)
        }

        // phase 1: download changed notebooks
        for (n, item) in items.enumerated() {
            try Task.checkCancellation()
            report.checked += 1
            onProgress(SyncProgress(phase: .downloading, detail: item.title, done: n, total: items.count, notebookID: item.id))
            do {
                if try await fetch(item, force: force) {
                    report.downloadedNotebooks.append(item.title)
                }
            } catch let e as AmazonError {
                if case .authExpired = e { throw e }
                report.errors.append("\(item.title): \(e.localizedDescription)")
                log.log(.amazon, "\(item.title): \(e.localizedDescription)", level: .error)
            }
        }

        // phase 2: recognize every pending page in one batch (model loaded once)
        let (recognized, deferred, _) = try await recognizePending(&report)
        report.recognizedPages = recognized
        report.deferredPages = deferred

        // phase 3: publish every notebook whose note is missing or out of date – also ones that did
        // not change in this pass (a failed earlier write, or a newer app version that renders notes
        // differently). publishIfNeeded only writes when the rendered content differs.
        for nb in store.all() {
            try Task.checkCancellation()
            if let title = try await publishIfNeeded(nb.id, report: &report) { report.published.append(title) }
        }

        // deleted on the Scribe: keep our copy and the note, just mark it
        let remote = Set(items.map(\.id))
        for var nb in store.all() where trustDeletions && !remote.contains(nb.id) {
            nb.status = .deleted
            try store.save(nb)
            onChange(nb)
            report.deleted.append(nb.title)
            log.log(.sync, L("„%@“ existiert nicht mehr auf dem Scribe (Kopie und Notiz bleiben erhalten)", nb.title))
        }

        log.log(.sync, L("Abgleich fertig: %ld geprüft, %ld geladen, %ld Seiten erkannt", report.checked,
                         report.downloadedNotebooks.count, report.recognizedPages)
                + (report.deferredPages > 0 ? L(", %ld zurückgestellt", report.deferredPages) : "")
                + (report.errors.isEmpty ? "" : L(", %ld Fehler", report.errors.count)),
                level: report.errors.isEmpty ? .info : .warning)
        return report
    }

    /// Download a notebook if it changed. Returns true if anything changed.
    private func fetch(_ item: RemoteItem, force: Bool) async throws -> Bool {
        var nb = store.notebook(item.id) ?? NotebookRecord(id: item.id, title: item.title, folderPath: item.folderPath)
        var renamed = nb.title != item.title || nb.folderPath != item.folderPath
        if nb.status == .deleted {
            // back on the Scribe (or the earlier listing was incomplete)
            nb.status = nb.pages.contains { $0.status != .recognized } ? .recognizing : .done
            renamed = true
        }
        nb.title = item.title
        nb.folderPath = item.folderPath
        // images are complete locally (pages may still wait for recognition – that is fine)
        let settled = !nb.modificationTime.isEmpty && ![.new, .downloading, .error].contains(nb.status)

        if !force, settled, let hint = item.modifiedHint, hint == nb.modificationTime {
            if renamed { try store.save(nb); onChange(nb) }
            return renamed
        }
        let meta = try await source.openNotebook(item.id)
        let mtime = item.modifiedHint ?? meta.modificationTime
        if !force, settled, mtime == nb.modificationTime, meta.totalPages == nb.pages.count {
            if renamed { try store.save(nb); onChange(nb) }
            return renamed
        }

        log.log(.amazon, L("„%@“: %ld Seite(n) werden geladen", item.title, meta.totalPages))
        nb.status = .downloading
        onChange(nb)
        let pngs = try await source.renderNotebook(item.id, meta: meta, size: settings.renderSize)

        let old = nb.pages
        let byHash = Dictionary(old.filter { $0.status == .recognized }.map { ($0.imageHash, $0) },
                                uniquingKeysWith: { a, _ in a })
        var pages: [PageRecord] = []
        var newOrChanged = 0
        let hashes = pngs.map { images.pixelHash($0) ?? String($0.hashValue) }
        let present = Set(hashes)
        for (i, png) in pngs.enumerated() {
            let hash = hashes[i]
            let name = String(format: "page-%04d.png", i + 1)
            if !force, i < old.count, old[i].imageHash == hash, old[i].status == .recognized {
                pages.append(old[i]); continue
            }
            let file = try store.writeImage(png, notebookID: item.id, name: name)
            if !force, var moved = byHash[hash] {
                // same page content moved to another position: reuse transcript + corrections
                moved.index = i
                moved.imageFile = file
                moved.figures = try relocateFigures(moved.figures, png: png, notebookID: item.id, page: i)
                pages.append(moved)
                continue
            }
            newOrChanged += 1
            // a page that is still there elsewhere was moved (a new one was put in front of it): its text
            // and corrections do not belong to this page
            if i < old.count, old[i].ocrText != nil, force || !present.contains(old[i].imageHash) {
                // the page was extended/changed: keep old text and corrections for the merge
                var p = old[i]
                p.imageHash = hash; p.imageFile = file; p.status = .pending; p.error = nil; p.attempts = nil
                pages.append(p)
            } else {
                pages.append(PageRecord(index: i, imageHash: hash, imageFile: file))
            }
        }
        for gone in old where gone.index >= pngs.count {
            store.removeImage(gone.imageFile)
            gone.figures.compactMap(\.imageFile).forEach(store.removeImage)
        }
        nb.pages = pages
        nb.modificationTime = mtime
        nb.status = pages.contains { $0.status != .recognized } ? .recognizing : .done
        nb.error = nil
        nb.syncedAt = Date()
        try store.save(nb)
        onChange(nb)
        log.log(.amazon, L("„%@“: %ld neue oder geänderte Seite(n)", item.title, newOrChanged))
        return true
    }

    private func relocateFigures(_ figures: [Figure], png: Data, notebookID: String, page: Int) throws -> [Figure] {
        try figures.map { f in
            var f = f
            if let crop = images.cropFigure(png, box: f.box) {
                f.imageFile = try store.writeImage(crop.png, notebookID: notebookID,
                                                   name: String(format: "fig-%04d-%d.png", page + 1, f.id))
            }
            return f
        }
    }

    // MARK: recognition

    private func recognizePending(_ report: inout SyncReport) async throws -> (Int, Int, Set<String>) {
        let queue = store.all().flatMap { nb in nb.pages.filter(\.needsReading).map { (nb.id, $0.index) } }
        guard !queue.isEmpty else { return (0, 0, []) }
        let (allowed, reason) = recognitionAllowed()
        guard allowed else {
            log.log(.power, L("%ld Seite(n) warten auf Texterkennung: %@", queue.count, reason))
            return (0, queue.count, [])
        }

        log.log(.model, L("Lade KI-Modell %@ für %ld Seite(n)", recognizer.modelName, queue.count))
        let started = Date()
        do {
            try await recognizer.prepare()
        } catch {
            log.log(.model, L("Modell konnte nicht geladen werden: %@", error.localizedDescription), level: .error)
            report.errors.append(L("KI-Modell: %@", error.localizedDescription))
            return (0, queue.count, [])
        }
        var done = 0
        var notebooks = Set<String>()
        // what was learned from corrections so far: hints for the model, fixes for its reading
        let profile = learning?.profile(library: store)
        if let profile, profile.activeRuleCount > 0 || !profile.vocabulary.isEmpty {
            log.log(.model, L("Gelerntes wird genutzt: %ld Regeln aktiv, %ld Wörter im Wörterbuch",
                              profile.activeRuleCount, profile.vocabulary.count))
        }
        do {
            for (n, (nbID, idx)) in queue.enumerated() {
                try Task.checkCancellation()
                guard var nb = store.notebook(nbID), let pi = nb.pages.firstIndex(where: { $0.index == idx }) else { continue }
                onProgress(SyncProgress(phase: .recognizing, detail: nb.title, done: n, total: queue.count, notebookID: nbID, pageIndex: idx))
                let ok = await recognize(&nb, pageIndex: pi, profile: profile)
                if ok { done += 1 } else { report.errors.append(L("„%@“ Seite %ld nicht erkannt", nb.title, idx + 1)) }
                if !nb.pages.contains(where: { $0.status == .pending }) {
                    nb.status = nb.pages.contains { $0.status == .failed } ? .partial : .done
                }
                try store.save(nb)
                onChange(nb)
                notebooks.insert(nbID)
            }
        } catch {
            await recognizer.release()
            log.log(.model, L("Modell entladen (abgebrochen)"))
            throw error
        }
        await recognizer.release()
        let secs = Int(Date().timeIntervalSince(started))
        log.log(.model, L("%ld Seite(n) in %ld s erkannt – Modell aus dem Arbeitsspeicher entfernt", done, secs))
        return (done, 0, notebooks)
    }

    private func recognize(_ nb: inout NotebookRecord, pageIndex pi: Int, profile: LearningProfile? = nil) async -> Bool {
        var page = nb.pages[pi]
        guard let png = store.readImage(page.imageFile) else {
            page.status = .failed; page.error = L("Seitenbild fehlt"); nb.pages[pi] = page
            return false
        }
        // read, but a part is missing: only that part is read, the text there is stays
        let onlyMissing = page.status == .recognized && page.incomplete == true
        let previousTail = pi > 0 ? String(nb.pages[pi - 1].text.suffix(300)) : ""
        // the model sees what it read last time (not the user's corrections): then its new reading
        // differs from the old one only by what was written since, and the corrections merge cleanly
        let earlier = page.ocrText
        let ctx = RecognitionContext(notebookTitle: nb.title, pageNumber: page.index + 1, pageCount: nb.pages.count,
                                     previousPageTail: previousTail, earlierText: earlier,
                                     personalHints: profile?.promptHints() ?? "")
        do {
            let nbID = nb.id, pageIdx = page.index, partial = onPartialText
            var result = onlyMissing
                ? RecognitionResult(markdown: page.rawText ?? page.ocrText ?? "", figures: page.figures)
                : try await recognizer.recognize(png: png, context: ctx) { text in partial(nbID, pageIdx, text) }
            result.markdown = Merge.separateGluedContinuation(result.markdown, earlier: [page.ocrText, page.userText])
            // blank lines as on the paper (the model likes to add one under a title)
            if let gray = images.grayscale(png, width: 900) {
                if onlyMissing || Completeness.isDoubtful(result.markdown, gray: gray, figures: result.figures.map(\.box), usual: usualDensity()) {
                    result = try await completed(result, png: png, gray: gray, context: ctx, title: nb.title)
                }
                let boxes = result.figures.map(\.box)
                page.writing = Completeness.amount(gray, figures: boxes)
                if let fixed = PaperLines.apply(result.markdown, gray: gray, figures: boxes) { result.markdown = fixed }
                // and the list marks, should the model have left them all out
                if let fixed = ListMarks.fromPaper(result.markdown, gray: gray, figures: boxes) { result.markdown = fixed }
            }
            // learned corrections: the raw reading is kept, so learning keeps seeing the model's mistakes
            page.rawText = nil
            page.autoFixes = nil
            if let profile, profile.overrides.autoApply {
                let fixed = profile.apply(result.markdown)
                if !fixed.fixes.isEmpty {
                    page.rawText = result.markdown
                    page.autoFixes = fixed.fixes
                    result.markdown = fixed.text
                    log.log(.model, L("„%@“ Seite %ld: %ld gelernte Korrektur(en) angewendet", nb.title, page.index + 1,
                                      fixed.fixes.reduce(0) { $0 + $1.count }))
                }
            }
            // keep manual corrections: merge them onto the new reading
            if let user = page.userText, let base = page.ocrText {
                // same blank-line rules as everywhere else (one blank line, none at the ends)
                let merged = MarkdownBlocks.normalizedText(Merge.threeWay(base: base, ours: user, theirs: result.markdown))
                page.userText = merged == result.markdown ? nil : merged
                log.log(.sync, L("„%@“ Seite %ld: manuelle Korrekturen übernommen", nb.title, page.index + 1))
            }
            page.ocrText = result.markdown
            // old figure crops of this page are replaced
            page.figures.compactMap(\.imageFile).forEach(store.removeImage)
            page.figures = result.figures.map { f in
                var f = f
                if let crop = images.cropFigure(png, box: f.box),
                   let file = try? store.writeImage(crop.png, notebookID: nb.id,
                                                    name: String(format: "fig-%04d-%d.png", page.index + 1, f.id)) {
                    f.box = crop.box
                    f.imageFile = file
                }
                return f
            }
            page.status = .recognized
            page.incomplete = nil
            page.error = nil
            page.attempts = nil
            page.model = recognizer.modelName
            page.recognizedAt = Date()
            nb.pages[pi] = page
            return true
        } catch is CancellationError {
            return false   // stopped by the user: not the page's fault, try again next time
        } catch where onlyMissing {
            // the text there is stays as it is
            page.attempts = (page.attempts ?? 0) + 1
            nb.pages[pi] = page
            log.log(.model, L("„%@“ Seite %ld: %@", nb.title, page.index + 1, error.localizedDescription), level: .error)
            return false
        } catch {
            page.status = .failed
            page.error = error.localizedDescription
            page.attempts = (page.attempts ?? 0) + 1
            nb.pages[pi] = page
            log.log(.model, L("„%@“ Seite %ld: %@", nb.title, page.index + 1, error.localizedDescription), level: .error)
            return false
        }
    }

    /// The page read once more in parts, and the lines missing in the first reading put in their places.
    private func completed(_ first: RecognitionResult, png: Data, gray: InkDiff.Gray, context: RecognitionContext,
                           title: String) async throws -> RecognitionResult {
        let parts = Completeness.parts(gray)
        guard parts.count > 1 else { return first }
        log.log(.model, L("„%@“ Seite %ld: Text scheint unvollständig – die Seite wird in Abschnitten gelesen", title, context.pageNumber))
        var text = "", figures: [Figure] = []
        var nextID = (first.figures.map(\.id).max() ?? 0) + 1
        for part in parts {
            try Task.checkCancellation()
            guard let strip = images.strip(png, top: part.top, bottom: part.bottom) else { return first }
            var ctx = context
            ctx.previousPageTail = ""; ctx.earlierText = nil
            let r = try await recognizer.recognize(png: strip, context: ctx) { _ in }
            guard r.markdown != "(leere Seite)" else { continue }
            var md = r.markdown
            for f in r.figures.sorted(by: { $0.id > $1.id }) {
                let height = part.bottom - part.top
                let box = NormRect(x0: f.box.x0, y0: part.top + f.box.y0 * height, x1: f.box.x1, y1: part.top + f.box.y1 * height)
                // the sketches of the first reading stay; new ones get numbers of their own
                let known = first.figures.contains { min($0.box.y1, box.y1) > max($0.box.y0, box.y0) && min($0.box.x1, box.x1) > max($0.box.x0, box.x0) }
                let keep = !known && box.isUsable
                md = md.replacingOccurrences(of: "[[Grafik \(f.id)]]", with: keep ? "[[Grafik #\(nextID)]]" : "")
                if keep { figures.append(Figure(id: nextID, box: box)); nextID += 1 }
            }
            text += (text.isEmpty ? "" : part.gap ? "\n\n" : "\n") + md.replacingOccurrences(of: "[[Grafik #", with: "[[Grafik ")
        }
        let empty = first.markdown.isEmpty || first.markdown == "(leere Seite)"
        guard !text.isEmpty, let full = empty ? MarkdownBlocks.normalizedText(text) : Merge.completed(first.markdown, with: text) else {
            log.log(.model, L("„%@“ Seite %ld: nichts fehlt", title, context.pageNumber))
            return first
        }
        let lines = PaperLines.Transcript(full).lines.count - (empty ? 0 : PaperLines.Transcript(first.markdown).lines.count)
        log.log(.model, L("„%@“ Seite %ld: %ld fehlende Zeile(n) ergänzt", title, context.pageNumber, lines))
        return RecognitionResult(markdown: full, figures: first.figures + figures.filter { full.contains("[[Grafik \($0.id)]]") })
    }

    /// How densely the user writes, from the pages read so far.
    private func usualDensity() -> Double? {
        Completeness.usual(store.all().flatMap(\.pages).compactMap { p in
            guard p.status == .recognized, p.incomplete != true, let w = p.writing, w > 0 else { return nil }
            return Completeness.characters(p.ocrText ?? "") / w
        })
    }

    /// Look for pages already read whose text leaves out a part of the page. What is missing is read in the
    /// next pass. Returns the number of such pages.
    @discardableResult
    public func findIncompletePages() throws -> Int {
        for var nb in store.all() {
            for i in nb.pages.indices {
                let p = nb.pages[i]
                guard p.status == .recognized, let png = store.readImage(p.imageFile), let g = images.grayscale(png, width: 900) else { continue }
                nb.pages[i].writing = Completeness.amount(g, figures: p.figures.map(\.box))
            }
            try store.save(nb)
        }
        let usual = usualDensity()
        var found = 0
        for var nb in store.all() {
            var changed = false
            for i in nb.pages.indices {
                let p = nb.pages[i]
                guard p.status == .recognized, p.incomplete != true, let ocr = p.ocrText,
                      let png = store.readImage(p.imageFile), let g = images.grayscale(png, width: 900) else { continue }
                let boxes = p.figures.map(\.box)
                // a text the user has completed by hand is complete
                guard Completeness.isDoubtful(ocr, gray: g, figures: boxes, usual: usual),
                      p.userText.map({ Completeness.isDoubtful($0, gray: g, figures: boxes, usual: usual) }) ?? true else { continue }
                nb.pages[i].incomplete = true
                nb.pages[i].attempts = nil
                changed = true
                found += 1
                log.log(.sync, L("„%@“ Seite %ld: Text scheint unvollständig – wird nachgelesen", nb.title, p.index + 1))
            }
            if changed { try store.save(nb); onChange(nb) }
        }
        return found
    }

    // MARK: Apple Notes

    /// Publish if content or folder changed. Returns the title when written.
    private func publishIfNeeded(_ id: String, report: inout SyncReport) async throws -> String? {
        guard settings.notesEnabled, let notes, var nb = store.notebook(id), nb.status != .deleted else { return nil }
        guard !nb.pages.isEmpty, !nb.pages.contains(where: { $0.status == .pending }) else { return nil }
        let folder = [settings.notesRootFolder] + nb.folderPath
        let folderKey = folder.joined(separator: "/")
        let store = self.store
        let out = NotesRenderer.render(nb, figureURL: { _, fig in
            fig.imageFile.map { store.url(for: $0) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        }, pageURL: settings.attachPageImages ? { store.url(for: $0.imageFile) } : nil, pageLabels: settings.pageLabels)
        if nb.noteID != nil, nb.publishedHash == out.contentHash, nb.noteFolder == folderKey { return nil }
        onProgress(SyncProgress(phase: .publishing, detail: nb.title, done: 0, total: 1))
        do {
            let noteID = try await notes.publish(html: out.html, images: out.images, existingNoteID: nb.noteID, folderPath: folder)
            let verb = nb.noteID == nil ? L("angelegt") : (noteID == nb.noteID ? L("aktualisiert") : L("neu angelegt (alte Notiz nicht mehr vorhanden)"))
            nb.noteID = noteID
            nb.noteFolder = folderKey
            nb.publishedHash = out.contentHash
            try store.save(nb)
            onChange(nb)
            log.log(.notes, L("„%@“ in Notizen %@", nb.title, verb))
            return nb.title
        } catch {
            report.errors.append(L("Notizen „%@“: %@", nb.title, error.localizedDescription))
            log.log(.notes, L("„%@“: %@", nb.title, error.localizedDescription), level: .error)
            return nil
        }
    }

    // MARK: user actions

    /// Save a manual correction of a page and push it to Apple Notes.
    public func saveCorrection(notebookID: String, pageIndex: Int, text: String) async throws {
        guard var nb = store.notebook(notebookID), let pi = nb.pages.firstIndex(where: { $0.index == pageIndex }) else { return }
        var p = nb.pages[pi]
        let before = p.text
        if text == p.ocrText {
            p.userText = nil          // back to the reading: nothing the user corrected remains
            p.edits = nil
        } else {
            // log what the user changed right now – learning learns from this, never from merges
            let r = Learning.recordEdits(Self.editLog(p), before: before, after: text, autoFixes: p.autoFixes ?? [], date: Date())
            p.userText = text
            p.edits = r.edits
            if !r.rejected.isEmpty {
                p.rejectedFixes = (p.rejectedFixes ?? []) + r.rejected
                p.autoFixes = p.autoFixes?.filter { !r.rejected.contains($0) }
                if p.autoFixes?.isEmpty == true { p.autoFixes = nil }
            }
        }
        p.correctedAt = Date()
        nb.pages[pi] = p
        try store.save(nb)
        onChange(nb)
        log.log(.sync, L("„%@“ Seite %ld: Korrektur gespeichert", nb.title, pageIndex + 1))
        var report = SyncReport()
        _ = try await publishIfNeeded(notebookID, report: &report)
        if let e = report.errors.first { throw NSError(domain: "Notes", code: 1, userInfo: [NSLocalizedDescriptionKey: e]) }
    }

    /// Crop every stored figure again with the current crop logic (after an update
    /// that improved it). Uses the stored box as the hint; no recognition needed.
    /// Returns the number of figures that changed.
    @discardableResult
    public func recropAllFigures() throws -> Int {
        var changedFigures = 0
        for var nb in store.all() {
            var changed = false
            for i in nb.pages.indices where !nb.pages[i].figures.isEmpty {
                guard let png = store.readImage(nb.pages[i].imageFile) else { continue }
                for j in nb.pages[i].figures.indices {
                    let f = nb.pages[i].figures[j]
                    guard let crop = images.cropFigure(png, box: f.box), crop.box != f.box || f.imageFile == nil else { continue }
                    nb.pages[i].figures[j].imageFile = try store.writeImage(
                        crop.png, notebookID: nb.id, name: String(format: "fig-%04d-%d.png", nb.pages[i].index + 1, f.id))
                    nb.pages[i].figures[j].box = crop.box
                    changed = true
                    changedFigures += 1
                }
            }
            if changed { try store.save(nb); onChange(nb) }
        }
        if changedFigures > 0 { log.log(.sync, L("%ld Grafik(en) neu ausgeschnitten", changedFigures)) }
        return changedFigures
    }

    /// One-time repair after the merge fix: restore text written below a corrected
    /// paragraph that the old merge dropped. Returns the number of pages repaired.
    @discardableResult
    public func repairDroppedAdditions() async throws -> Int {
        var repaired = 0
        for var nb in store.all() {
            var changed = false
            for i in nb.pages.indices {
                guard let user = nb.pages[i].userText, let ocr = nb.pages[i].ocrText,
                      let fixed = Merge.restoreDroppedEnding(corrected: user, reading: ocr) else { continue }
                nb.pages[i].userText = fixed
                changed = true
                repaired += 1
                log.log(.sync, L("„%@“ Seite %ld: später dazugeschriebenen Text wiederhergestellt", nb.title, nb.pages[i].index + 1))
            }
            if changed {
                try store.save(nb)
                onChange(nb)
                var report = SyncReport()
                _ = try await publishIfNeeded(nb.id, report: &report)
            }
        }
        return repaired
    }

    // MARK: learning

    /// Apply what was learned to pages already read (and undo fixes of rules switched off since).
    /// Pages the user corrected are left alone. Returns (pages changed, fixes now in place).
    @discardableResult
    public func applyLearning(dryRun: Bool = false) async throws -> (pages: Int, fixes: Int) {
        guard let learning else { return (0, 0) }
        let profile = learning.profile(library: store)
        var pages = 0, fixes = 0
        for var nb in store.all() {
            var changed = false
            for i in nb.pages.indices {
                let p = nb.pages[i]
                guard p.status == .recognized, p.userText == nil, let ocr = p.ocrText else { continue }
                let raw = p.rawText ?? ocr
                let applied: (text: String, fixes: [AutoFix]) = profile.overrides.autoApply ? profile.apply(raw) : (raw, [])
                guard applied.text != ocr else { continue }
                pages += 1
                fixes += applied.fixes.reduce(0) { $0 + $1.count }
                guard !dryRun else { continue }
                nb.pages[i].ocrText = applied.text
                nb.pages[i].rawText = applied.fixes.isEmpty ? nil : raw
                nb.pages[i].autoFixes = applied.fixes.isEmpty ? nil : applied.fixes
                changed = true
            }
            if changed {
                try store.save(nb)
                onChange(nb)
                var report = SyncReport()
                _ = try await publishIfNeeded(nb.id, report: &report)
            }
        }
        if !dryRun && pages > 0 { log.log(.sync, L("Gelerntes auf %ld vorhandene Seite(n) angewendet", pages)) }
        return (pages, fixes)
    }

    /// Undo one learned correction on a page. The page then counts as corrected back to the
    /// reading – evidence against the rule.
    public func revertAutoFix(notebookID: String, pageIndex: Int, fix: AutoFix) async throws {
        guard var nb = store.notebook(notebookID), let pi = nb.pages.firstIndex(where: { $0.index == pageIndex }) else { return }
        var p = nb.pages[pi]
        var text = p.text
        switch fix.kind {
        case .word:
            text = Learning.replaceWord(in: text, fix.to, with: fix.from).0
        case .style:
            // the raw reading's lines of that kind come back where the text still matches
            if let raw = p.rawText { text = Learning.restoreStyle(fix, in: text, raw: raw) }
        }
        p.edits = Self.editLog(p)   // the undo is no correction of the user's – only a rejection
        p.userText = text == p.ocrText ? nil : text
        p.correctedAt = Date()
        p.rejectedFixes = (p.rejectedFixes ?? []) + [fix]
        p.autoFixes = p.autoFixes?.filter { $0 != fix }
        if p.autoFixes?.isEmpty == true { p.autoFixes = nil }
        nb.pages[pi] = p
        try store.save(nb)
        onChange(nb)
        log.log(.sync, L("„%@“ Seite %ld: gelernte Korrektur „%@“ → „%@“ rückgängig gemacht", nb.title, pageIndex + 1,
                         fix.from, fix.to))
        var report = SyncReport()
        _ = try await publishIfNeeded(notebookID, report: &report)
    }

    /// Pages (other than the given one) that contain `from` as a word.
    public func pages(containing from: String, except: (String, Int)?) -> [(notebookID: String, pageIndex: Int, count: Int)] {
        var out: [(String, Int, Int)] = []
        for nb in store.all() {
            for p in nb.pages where p.status == .recognized {
                if let e = except, e.0 == nb.id, e.1 == p.index { continue }
                let n = Learning.replaceWord(in: p.text, from, with: from).1
                if n > 0 { out.append((nb.id, p.index, n)) }
            }
        }
        return out
    }

    /// Correct the same misreading on other pages too. Returns the number of pages changed.
    @discardableResult
    public func replaceEverywhere(_ changes: [(from: String, to: String)], except: (String, Int)?) async throws -> Int {
        var pagesChanged = 0
        let occasion = UUID().uuidString   // one decision of the user, however many pages
        for var nb in store.all() {
            var changed = false
            for i in nb.pages.indices where nb.pages[i].status == .recognized {
                if let e = except, e.0 == nb.id, e.1 == nb.pages[i].index { continue }
                var text = nb.pages[i].text
                for c in changes { text = Learning.replaceWord(in: text, c.from, with: c.to).0 }
                guard text != nb.pages[i].text else { continue }
                let r = Learning.recordEdits(Self.editLog(nb.pages[i]), before: nb.pages[i].text, after: text,
                                             autoFixes: nb.pages[i].autoFixes ?? [], date: Date(), occasion: occasion)
                nb.pages[i].edits = r.edits
                nb.pages[i].userText = text == nb.pages[i].ocrText ? nil : text
                nb.pages[i].correctedAt = Date()
                changed = true
                pagesChanged += 1
            }
            if changed {
                try store.save(nb)
                onChange(nb)
                var report = SyncReport()
                _ = try await publishIfNeeded(nb.id, report: &report)
            }
        }
        if pagesChanged > 0 {
            log.log(.sync, L("Korrektur auf %ld weiteren Seite(n) übernommen", pagesChanged))
        }
        return pagesChanged
    }

    /// The page's correction log; for a page corrected before the log existed, derived once from
    /// what the user was shown and what they kept.
    static func editLog(_ p: PageRecord) -> [CorrectionEdit] {
        if let e = p.edits { return e }
        guard let user = p.userText, let ocr = p.ocrText else { return [] }
        return Learning.derivedEdits(shown: ocr, final: user, date: p.correctedAt)
    }

    /// Forget a learned rule: its evidence (the logged corrections and undone fixes) is removed,
    /// and its automatic fixes on pages the user did not correct are taken back.
    public func forgetRule(from: String, to: String) async throws {
        let id = LearnedRule.id(from, to)
        for var nb in store.all(includeDeleted: true) {
            var changed = false
            for i in nb.pages.indices {
                var p = nb.pages[i]
                if p.userText != nil || p.edits != nil {
                    let log = Self.editLog(p)
                    let kept = log.filter { LearnedRule.id($0.from, $0.to) != id }
                    if kept.count != log.count || p.edits == nil { p.edits = kept; changed = changed || kept.count != log.count }
                }
                if let r = p.rejectedFixes, r.contains(where: { LearnedRule.id($0.from, $0.to) == id }) {
                    p.rejectedFixes = r.filter { LearnedRule.id($0.from, $0.to) != id }
                    changed = true
                }
                nb.pages[i] = p
            }
            if changed { try store.save(nb) }
        }
        log.log(.sync, L("Regel „%@“ → „%@“ vergessen", from, to))
        try await applyLearning()
    }

    /// Set the blank lines of pages already read to those of the paper. On corrected pages only the
    /// blank lines the user left as the model had set them. Returns the number of pages changed.
    @discardableResult
    public func applyPaperLines() async throws -> Int {
        var changed = 0
        for var nb in store.all() {
            var touched = false
            for i in nb.pages.indices {
                let p = nb.pages[i]
                guard p.status == .recognized, let ocr = p.ocrText,
                      let png = store.readImage(p.imageFile), let gray = images.grayscale(png, width: 900) else { continue }
                let boxes = p.figures.map(\.box)
                let fixed = PaperLines.apply(ocr, gray: gray, figures: boxes)
                let user = p.userText.flatMap { PaperLines.apply(corrected: $0, reading: ocr, gray: gray, figures: boxes) }
                guard fixed != nil || user != nil else { continue }
                if let fixed { nb.pages[i].ocrText = fixed }
                if let user { nb.pages[i].userText = user }
                if let raw = p.rawText { nb.pages[i].rawText = PaperLines.apply(raw, gray: gray, figures: boxes) ?? raw }
                touched = true
                changed += 1
            }
            if touched {
                try store.save(nb)
                onChange(nb)
                var report = SyncReport()
                _ = try await publishIfNeeded(nb.id, report: &report)
            }
        }
        if changed > 0 { log.log(.sync, L("Leerzeilen auf %ld Seite(n) an das Papier angepasst", changed)) }
        return changed
    }

    /// Give pages already read the bullets back that the model had written as full stops or left out.
    /// Returns the number of pages changed.
    @discardableResult
    public func applyListMarks() async throws -> Int {
        var changed = 0
        for var nb in store.all() {
            var touched = false
            for i in nb.pages.indices {
                let p = nb.pages[i]
                let texts = [p.ocrText, p.userText, p.rawText]
                var fixed = texts.map { $0.map(ListMarks.normalized) }
                // the reading decides whether marks were lost: a list the user took apart stays as it is
                if p.status == .recognized, let ocr = fixed[0], let png = store.readImage(p.imageFile),
                   let gray = images.grayscale(png, width: 900) {
                    let boxes = p.figures.map(\.box)
                    if let found = ListMarks.fromPaper(ocr, gray: gray, figures: boxes) {
                        fixed[0] = found
                        for t in 1...2 { fixed[t] = fixed[t].map { ListMarks.fromPaper($0, gray: gray, figures: boxes) ?? $0 } }
                    }
                }
                guard fixed != texts else { continue }
                (nb.pages[i].ocrText, nb.pages[i].userText, nb.pages[i].rawText) = (fixed[0], fixed[1], fixed[2])
                if fixed[1] == fixed[0] { nb.pages[i].userText = nil }   // the bullets were all the user had corrected
                touched = true
                changed += 1
            }
            if touched {
                try store.save(nb)
                onChange(nb)
                var report = SyncReport()
                _ = try await publishIfNeeded(nb.id, report: &report)
            }
        }
        if changed > 0 { log.log(.sync, L("Aufzählungspunkte auf %ld Seite(n) wiederhergestellt", changed)) }
        return changed
    }

    /// Discard the recognition of one page and read it again on the next pass.
    public func requeue(notebookID: String, pageIndex: Int) throws {
        guard var nb = store.notebook(notebookID), let pi = nb.pages.firstIndex(where: { $0.index == pageIndex }) else { return }
        nb.pages[pi].status = .pending
        nb.pages[pi].attempts = nil
        nb.status = .recognizing
        try store.save(nb)
        onChange(nb)
    }

    public func republish(notebookID: String) async throws {
        guard var nb = store.notebook(notebookID) else { return }
        nb.publishedHash = nil
        try store.save(nb)
        var report = SyncReport()
        _ = try await publishIfNeeded(notebookID, report: &report)
    }
}
