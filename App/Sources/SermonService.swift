import AppKit
import KSSCore
import SwiftUI

/// Keeps sermons from Logos on the Kindle Scribe and brings the notes from the Scribe back.
///
/// Reads Logos' database (read-only) every minute when it changed, decides with `SermonPlan`
/// what to send, renders a Scribe PDF and hands it to the Send-to-Kindle queue. With notes in a
/// notebook, older versions this app sent are removed from the Kindle library once the newer one
/// is there. Nothing is ever deleted that could carry the user's handwriting.
@MainActor
@Observable
final class SermonService {
    enum Source: Equatable {
        case searching
        case notFound
        case ok(db: URL, readAt: Date)
        case failed(String)
    }

    private(set) var sermons: [Sermon] = []
    private(set) var state: SermonSyncState
    private(set) var source: Source = .searching
    private(set) var decisions: [String: SermonPlan.Action] = [:]
    private(set) var rendering: Set<String> = []
    private(set) var lastError: String?

    let store: SermonStore
    private let log: EventLog
    @ObservationIgnored private weak var sender: SendToKindleService?
    @ObservationIgnored private weak var library: KindleLibraryService?
    @ObservationIgnored private var lastRead: (url: URL, date: Date)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var hashes: [String: String] = [:]
    @ObservationIgnored private var working = false
    @ObservationIgnored private var cleanupAt = Date.distantPast
    /// Notebooks with notes (id, title, folder) – set by the app model.
    @ObservationIgnored var notebooks: () -> [NotebookRecord] = { [] }
    /// Reads handwriting images with the local model (set by the app model; nil = not now).
    @ObservationIgnored var recognizeImages: (([Data], String) async throws -> [String])?
    private(set) var importing: Set<String> = []
    @ObservationIgnored private var importCheckedAt = Date.distantPast

    init(root: URL, log: EventLog, sender: SendToKindleService, library: KindleLibraryService) {
        store = SermonStore(root: root)
        state = store.load()
        self.log = log
        self.sender = sender
        self.library = library
    }

    var libraryRoot: URL { store.url.deletingLastPathComponent() }
    var folder: URL { libraryRoot.appendingPathComponent("Sermons", isDirectory: true) }
    var settings: SermonSyncSettings { state.settings }
    var isAvailable: Bool { if case .ok = source { return true } else { return false } }
    static var english: Bool { Loc.current == "en" }

    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.sermons.refresh() }
        }
    }

    // MARK: settings and choices

    func update(_ change: @escaping (inout SermonSyncState) -> Void) {
        do { try store.update(change) } catch { lastError = error.localizedDescription }
        state = store.load()
        replan()
    }

    func setMode(_ id: String, _ mode: SermonRecord.Mode) {
        update { $0.records[id, default: SermonRecord()].mode = mode }
        refresh(force: true)
    }

    func confirmFirstSend() {
        update { $0.settings.confirmed = true }
        log.log(.app, L("Predigten: Versand an den Scribe freigegeben"))
        refresh(force: true)
    }

    // MARK: reading Logos

    var roots: [URL] {
        if let env = ProcessInfo.processInfo.environment["SCRIBE_SYNC_LOGOS_DIR"] { return [URL(fileURLWithPath: env)] }
        if let custom = state.settings.logosFolder { return [URL(fileURLWithPath: custom)] }
        return LogosSermons.defaultRoots()
    }

    /// Read Logos again if its database changed (or `force`), then decide and act.
    func refresh(force: Bool = false) {
        guard !working else { return }
        let dbs = roots.flatMap { LogosSermons.databases(root: $0) }
        guard let db = dbs.first else {
            source = .notFound
            sermons = []
            return
        }
        let changed = LogosSermons.modificationDate(db)
        if !force, let last = lastRead, last.url == db, last.date == changed {
            replan()
            act()
            Task { await scanImports() }
            return
        }
        working = true
        let english = Self.english
        Task {
            defer { working = false }
            let result = await Task.detached(priority: .utility) { () -> Result<[Sermon], Error> in
                Result { try LogosSermons.read(db: db, english: english) }
            }.value
            switch result {
            case .success(let list):
                if lastRead == nil || lastRead?.url != db {
                    log.log(.app, L("Logos gefunden: %ld Predigten (%@)", list.count, db.deletingLastPathComponent().path))
                }
                lastRead = (db, changed)
                sermons = list
                source = .ok(db: db, readAt: Date())
                observe()
                replan()
                act()
                await scanImports()
            case .failure(let error):
                // busy: Logos is saving – keep what we have and try on the next tick
                if case LogosError.busy = error { return }
                source = .failed(error.localizedDescription)
                log.log(.app, L("Predigten aus Logos: %@", error.localizedDescription), level: .warning)
            }
        }
    }

    /// Remember the content as read now (for the "same content on two reads" check) and titles.
    private func observe() {
        let now = Date()
        var hashes: [String: String] = [:]
        for s in sermons { hashes[s.id] = SermonPlan.contentHash(s) }
        self.hashes = hashes
        let present = Set(sermons.map(\.id))
        update { st in
            for s in self.sermons {
                var r = st.records[s.id] ?? SermonRecord()
                SermonPlan.observe(hashes[s.id] ?? "", record: &r, now: now)
                r.title = s.title
                r.goneSince = nil
                st.records[s.id] = r
            }
            for (id, var r) in st.records where !present.contains(id) && r.goneSince == nil {
                r.goneSince = now
                st.records[id] = r
            }
        }
    }

    var selection: [Sermon] { SermonPlan.selection(sermons, records: state.records, settings: state.settings) }

    /// Notebook ↔ sermon matches by title, worked out once per change (not on every redraw).
    @ObservationIgnored private var matchCache: [String: String]?

    /// Counts library changes, so views that show matched notebooks notice them.
    private var libraryChanges = 0

    func notebooksChanged() { matchCache = nil; libraryChanges += 1 }

    private func replan() {
        matchCache = nil
        let selected = Set(selection.map(\.id))
        let now = Date()
        var d: [String: SermonPlan.Action] = [:]
        for s in sermons {
            d[s.id] = SermonPlan.decide(s, hash: hashes[s.id] ?? SermonPlan.contentHash(s), record: state.records[s.id] ?? SermonRecord(),
                                        selected: selected.contains(s.id), settings: state.settings, now: now)
        }
        decisions = d
    }

    // MARK: sending

    private func act() {
        guard state.settings.enabled else { return }
        for s in sermons where decisions[s.id] == .send && !rendering.contains(s.id) {
            Task { await send(s) }
        }
        Task { await cleanUp() }
    }

    /// Send the sermon as it is now (also on request, outside the selection).
    func send(_ s: Sermon, force: Bool = false) async {
        guard let sender, !rendering.contains(s.id) else { return }
        guard sender.isReady else {
            lastError = sender.readinessHint ?? L("„An Kindle senden“ ist noch nicht eingerichtet.")
            return
        }
        let hash = hashes[s.id] ?? SermonPlan.contentHash(s)
        let record = state.records[s.id] ?? SermonRecord()
        if !force, record.latest?.hash == hash { return }
        rendering.insert(s.id)
        defer { rendering.remove(s.id) }
        let title = SermonPlan.kindleTitle(s, stamp: s.modified, english: Self.english)

        // another Mac (same Logos account) may have sent this very version already
        if let lib = library, lib.phase == .loaded, lib.documents.contains(where: { $0.title == title }) {
            update { $0.records[s.id, default: SermonRecord()].versions.append(
                SentVersion(hash: hash, kindleTitle: title, stamp: s.modified, sentAt: Date(), state: .sent)) }
            log.log(.app, L("„%@“ ist schon auf dem Kindle", title))
            return
        }
        do {
            let file = try await renderFile(s, kindleTitle: title, fileName: AppModel.safeFileName(title) + ".pdf")
            update { $0.records[s.id, default: SermonRecord()].versions.append(
                SentVersion(hash: hash, kindleTitle: title, stamp: s.modified, sentAt: Date(), state: .sending)) }
            let id = s.id
            sender.enqueue([file], title: title, author: s.series ?? "Logos") { [weak self] ok in
                Task { @MainActor in self?.finished(id, title: title, ok: ok) }
            }
            log.log(.app, L("Predigt „%@“ geht an den Scribe", title))
        } catch {
            lastError = error.localizedDescription
            update { $0.records[s.id, default: SermonRecord()].versions.append(
                SentVersion(hash: hash, kindleTitle: title, stamp: s.modified, sentAt: Date(), state: .failed,
                            error: error.localizedDescription)) }
        }
    }

    private func finished(_ id: String, title: String, ok: Bool) {
        update { st in
            guard let i = st.records[id]?.versions.lastIndex(where: { $0.kindleTitle == title && $0.state == .sending }) else { return }
            st.records[id]?.versions[i].state = ok ? .sent : .failed
            if !ok { st.records[id]?.versions[i].error = L("Versand fehlgeschlagen") }
        }
        if ok { cleanupAt = .distantPast; Task { await cleanUp() } }
    }

    /// The Scribe PDF for a sermon, as it would go out now. A sent version's file is the original
    /// its handwriting is compared with later – it is written once and kept while the version is on
    /// the Kindle; previews go to their own file.
    func renderFile(_ s: Sermon, kindleTitle: String, fileName: String) async throws -> URL {
        let st = state.settings
        let notebook = notebookTitle(for: s)
        let html = SermonRenderer.html(s, layout: st.layout, context: .init(
            stamp: s.modified, notebookHint: st.workflow == .notebook ? (notebook ?? s.title) : nil,
            english: Self.english, replacedOnChange: st.workflow == .notebook, shareHint: st.workflow == .onPDF))
        let ruled = st.workflow == .onPDF && st.layout.margin != .none
        let footer = kindleTitle
        let out = try await SermonPDF.render(html: html, layout: st.layout, footer: footer, ruledMargin: ruled)
        let dir = folder.appendingPathComponent(LibraryStore.safeID(s.id), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName)
        try out.data.write(to: url, options: .atomic)
        // files of versions no longer on the Kindle are not needed any more
        let keep = Set((state.records[s.id]?.versions ?? []).filter { $0.state != .removed }
            .map { AppModel.safeFileName($0.kindleTitle) + ".pdf" } + [fileName, "preview.pdf"])
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where f.pathExtension == "pdf" && !keep.contains(f.lastPathComponent) {
            try? FileManager.default.removeItem(at: f)
        }
        return url
    }

    /// A preview of the PDF as it would be sent now.
    func preview(_ s: Sermon) async -> URL? {
        let title = SermonPlan.kindleTitle(s, stamp: s.modified, english: Self.english)
        return try? await renderFile(s, kindleTitle: title, fileName: "preview.pdf")
    }

    func originalFile(sermonID: String, kindleTitle: String) -> URL {
        folder.appendingPathComponent(LibraryStore.safeID(sermonID), isDirectory: true)
            .appendingPathComponent(AppModel.safeFileName(kindleTitle) + ".pdf")
    }

    // MARK: drafts shared back from the Scribe

    /// Google Drive / OneDrive folders on this Mac (or the folder chosen by hand).
    var importRoots: [URL] {
        if let f = state.settings.importFolder { return [URL(fileURLWithPath: f)] }
        return Self.cloudFolders()
    }

    static func cloudFolders() -> [URL] {
        let cloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil)) ?? []
        var out: [URL] = []
        for e in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = e.lastPathComponent
            if name.hasPrefix("GoogleDrive") {
                let drives = ["My Drive", "Meine Ablage"].map { e.appendingPathComponent($0, isDirectory: true) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                out += drives.isEmpty ? [e] : drives
            } else if name.hasPrefix("OneDrive") {
                out.append(e)
            }
        }
        return out
    }

    /// Look for shared drafts in the cloud folder (every minute; a few levels deep, recent PDFs only).
    func scanImports(force: Bool = false) async {
        guard force || Date().timeIntervalSince(importCheckedAt) > 50 else { return }
        importCheckedAt = Date()
        let versions = state.records.flatMap { id, r in r.versions.filter { $0.state != .failed }.map { (sermonID: id, kindleTitle: $0.kindleTitle) } }
        guard !versions.isEmpty else { return }
        let done = Set(state.records.values.flatMap(\.importedFiles))
        let cutoff = Date().addingTimeInterval(-90 * 86_400)
        for root in importRoots {
            for file in Self.pdfs(in: root, depth: 3) {
                let v = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let date = v?.contentModificationDate ?? .distantPast
                guard date > cutoff else { continue }
                let key = "\(file.lastPathComponent)|\(v?.fileSize ?? 0)|\(Int(date.timeIntervalSince1970))"
                guard !done.contains(key), let match = DraftImport.match(fileName: file.lastPathComponent, versions: versions) else { continue }
                await importDraft(file, key: key, sermonID: match.sermonID, version: match.kindleTitle)
            }
        }
        await recognizePendingNotes()
    }

    static func pdfs(in root: URL, depth: Int) -> [URL] {
        guard depth >= 0, let items = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for item in items {
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                out += pdfs(in: item, depth: depth - 1)
            } else if item.pathExtension.lowercased() == "pdf" {
                out.append(item)
            }
        }
        return out
    }

    /// Take in one shared draft: keep a copy, find the handwriting, then (if wanted) remove it from the cloud.
    func importDraft(_ file: URL, key: String, sermonID: String, version: String) async {
        guard !importing.contains(key) else { return }
        importing.insert(key)
        defer { importing.remove(key) }
        let original = originalFile(sermonID: sermonID, kindleTitle: version)
        guard FileManager.default.fileExists(atPath: original.path) else {
            log.log(.app, L("„%@“: das gesendete Original fehlt – Notizen können nicht zugeordnet werden", version), level: .warning)
            update { $0.records[sermonID, default: SermonRecord()].importedFiles.append(key) }
            return
        }
        let dir = folder.appendingPathComponent(LibraryStore.safeID(sermonID), isDirectory: true)
        let copy = dir.appendingPathComponent("annotated", isDirectory: true).appendingPathComponent(file.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            // reading through a file coordinator makes Drive / OneDrive download an online-only file first
            var readError: NSError?
            var copied: Error?
            NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &readError) { url in
                do {
                    try? FileManager.default.removeItem(at: copy)
                    try FileManager.default.copyItem(at: url, to: copy)
                } catch { copied = error }
            }
            if let e = readError ?? copied { throw e }
            let found = try await Task.detached(priority: .utility) { try DraftAnnotations.extract(original: original, annotated: copy) }.value
            let sermon = sermons.first { $0.id == sermonID }
            let notesDir = dir.appendingPathComponent("notes", isDirectory: true)
            try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
            let now = Date()
            let notes: [DraftNote] = found.compactMap { f in
                let id = UUID().uuidString
                let rel = "Sermons/\(LibraryStore.safeID(sermonID))/notes/\(id).png"
                guard (try? f.png.write(to: libraryRoot.appendingPathComponent(rel))) != nil else { return nil }
                return DraftNote(id: id, versionTitle: version, page: f.page, box: f.box, context: f.context,
                                 section: sermon.flatMap { Self.section(in: $0, near: f.context) }, text: nil, imageFile: rel, importedAt: now)
            }
            update { st in
                var r = st.records[sermonID] ?? SermonRecord()
                r.draftNotes = SermonPlan.mergeDraftNotes(r.draftNotes, new: notes, version: version)
                r.importedFiles.append(key)
                if let i = r.versions.lastIndex(where: { $0.kindleTitle == version }) { r.versions[i].notesImportedAt = now }
                st.records[sermonID] = r
            }
            log.log(.app, L("Notizen aus „%@“ übernommen: %ld Stellen", version, notes.count))
            if state.settings.deleteAfterImport {
                // into the Mac's trash (and so out of the cloud) – the copy stays in the app
                try? FileManager.default.trashItem(at: file, resultingItemURL: nil)
            }
        } catch {
            lastError = error.localizedDescription
            log.log(.app, L("Geteilter Entwurf „%@“ nicht gelesen: %@", file.lastPathComponent, error.localizedDescription), level: .warning)
        }
    }

    /// The section heading in front of the printed text a note sits next to.
    static func section(in s: Sermon, near context: String) -> String? {
        let probe = String(context.replacingOccurrences(of: "…", with: "").prefix(28)).trimmingCharacters(in: .whitespaces)
        guard probe.count >= 6 else { return nil }
        var heading: String?
        for b in s.blocks {
            if case .heading = b.kind { heading = b.plainText }
            let flat = b.plainText.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            if flat.contains(probe) || (flat.count >= 6 && probe.contains(flat.prefix(20))) { return heading }
        }
        return nil
    }

    /// Notes whose text the AI has not read yet (the model may have been busy or on battery).
    func recognizePendingNotes() async {
        guard let recognize = recognizeImages else { return }
        let pending = state.records.flatMap { id, r in r.draftNotes.filter { $0.text == nil }.map { (id, $0) } }
        guard !pending.isEmpty else { return }
        let images = pending.compactMap { try? Data(contentsOf: libraryRoot.appendingPathComponent($0.1.imageFile)) }
        guard images.count == pending.count else { return }
        do {
            let texts = try await recognize(images, sermons.first { $0.id == pending[0].0 }?.title ?? "")
            update { st in
                for ((sid, note), text) in zip(pending, texts) {
                    guard let i = st.records[sid]?.draftNotes.firstIndex(where: { $0.id == note.id }) else { continue }
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    st.records[sid]?.draftNotes[i].text = (t.isEmpty || t == "(leere Seite)") ? "" : t
                }
            }
        } catch {
            // not now (model missing, battery, busy) – the next check tries again
        }
    }

    func copyDraftNotes(_ s: Sermon, onlyNew: Bool) {
        let notes = (state.records[s.id]?.draftNotes ?? []).filter { !onlyNew || !$0.integrated }
        let text = notes.map { n in
            var head = L("S. %ld", n.page + 1)
            if let sec = n.section { head += " · " + sec }
            if !n.context.isEmpty { head += " · " + L("bei „%@“", String(n.context.prefix(60))) }
            return head + "\n" + (n.text ?? L("(noch nicht erkannt)"))
        }.joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func setIntegrated(_ s: Sermon, noteIDs: Set<String>?, _ value: Bool) {
        update { st in
            guard var r = st.records[s.id] else { return }
            for i in r.draftNotes.indices where noteIDs?.contains(r.draftNotes[i].id) ?? true { r.draftNotes[i].integrated = value }
            st.records[s.id] = r
        }
    }

    /// Take a version off the Kindle by hand (writing on the PDF: never automatic).
    func removeVersion(_ s: Sermon, _ v: SentVersion) async {
        guard let library else { return }
        if library.phase != .loaded { await library.reload() }
        guard library.phase == .loaded else {
            lastError = L("Die Kindle-Bibliothek ist nicht verbunden.")
            return
        }
        do {
            for item in library.documents where item.title == v.kindleTitle && item.kind == .document { try await library.delete(item) }
            update { st in
                if let i = st.records[s.id]?.versions.firstIndex(where: { $0.id == v.id }) { st.records[s.id]?.versions[i].state = .removed }
            }
            log.log(.app, L("Fassung „%@“ vom Kindle entfernt", v.kindleTitle))
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: removing replaced versions

    /// With notes in a notebook: take older versions off the Kindle once the newest one is in the
    /// Kindle library. Needs the Kindle library connected; without it nothing is removed.
    func cleanUp() async {
        guard state.settings.workflow == .notebook, let library, Date().timeIntervalSince(cleanupAt) > 300 else { return }
        let work = state.records.filter { !SermonPlan.removable($0.value, settings: state.settings).isEmpty }
        guard !work.isEmpty else { return }
        cleanupAt = Date()
        if library.phase != .loaded { await library.reload() }
        guard library.phase == .loaded else { return }
        for (id, record) in work {
            guard let newest = record.versions.last(where: { $0.state == .sent }),
                  library.documents.contains(where: { $0.title == newest.kindleTitle }) else { continue }   // not arrived yet
            for old in SermonPlan.removable(record, settings: state.settings) {
                let items = library.documents.filter { $0.title == old.kindleTitle && $0.kind == .document }
                do {
                    for item in items { try await library.delete(item) }
                    update { st in
                        if let i = st.records[id]?.versions.firstIndex(where: { $0.id == old.id }) { st.records[id]?.versions[i].state = .removed }
                    }
                    if !items.isEmpty { log.log(.app, L("Ältere Fassung „%@“ vom Kindle entfernt", old.kindleTitle)) }
                } catch {
                    log.log(.app, L("Ältere Fassung „%@“ nicht entfernt: %@", old.kindleTitle, error.localizedDescription), level: .warning)
                }
            }
        }
    }

    var cleanupBlocked: Bool {
        guard state.settings.workflow == .notebook, let library else { return false }
        let pending = state.records.values.contains { !SermonPlan.removable($0, settings: state.settings).isEmpty }
        return pending && (library.phase == .needsSignIn || library.phase == .idle)
    }

    // MARK: notes from the Scribe

    /// The notebook holding the notes on a sermon: chosen by hand, or found by its title.
    func notebook(for s: Sermon) -> NotebookRecord? {
        _ = libraryChanges
        let r = state.records[s.id]
        if r?.noNotebook == true { return nil }
        let all = notebooks()
        if let id = r?.notebookID { return all.first { $0.id == id } }
        if matchCache == nil {
            matchCache = SermonNotebooks.match(
                sermons: sermons.map { ($0.id, $0.title) },
                notebooks: all.filter { nb in !state.records.values.contains { $0.notebookID == nb.id } }
                    .map { SermonNotebooks.Candidate(id: $0.id, title: $0.title, folder: $0.folderPath) })
        }
        return matchCache?[s.id].flatMap { id in all.first { $0.id == id } }
    }

    func notebookTitle(for s: Sermon) -> String? { notebook(for: s)?.title }

    func link(_ s: Sermon, notebookID: String?) {
        update { st in
            st.records[s.id, default: SermonRecord()].notebookID = notebookID
            st.records[s.id, default: SermonRecord()].noNotebook = notebookID == nil
        }
    }

    func unlinkToAutomatic(_ s: Sermon) {
        update { st in
            st.records[s.id, default: SermonRecord()].notebookID = nil
            st.records[s.id, default: SermonRecord()].noNotebook = false
        }
    }

    struct NotePage: Identifiable {
        let page: PageRecord
        let text: String
        let isNew: Bool
        var id: Int { page.index }
    }

    func notes(for s: Sermon) -> [NotePage] {
        guard let nb = notebook(for: s) else { return [] }
        let done = state.records[s.id]?.integrated ?? [:]
        return nb.pages.filter { $0.status == .recognized }.compactMap { p in
            let text = AppModel.pageText(p).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text != "(leere Seite)" else { return nil }
            return NotePage(page: p, text: text, isNew: done["\(nb.id)#\(p.index)"] != SermonPlan.fnv1a(text))
        }
    }

    func newNoteCount(_ s: Sermon) -> Int {
        notes(for: s).filter(\.isNew).count + (state.records[s.id]?.draftNotes.filter { !$0.integrated && $0.text != "" }.count ?? 0)
    }

    func copyNotes(_ s: Sermon, onlyNew: Bool) {
        let pages = notes(for: s).filter { !onlyNew || $0.isNew }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pages.map(\.text).joined(separator: "\n\n"), forType: .string)
    }

    func markIntegrated(_ s: Sermon) {
        guard let nb = notebook(for: s) else { return }
        let pages = notes(for: s)
        update { st in
            for p in pages { st.records[s.id, default: SermonRecord()].integrated["\(nb.id)#\(p.page.index)"] = SermonPlan.fnv1a(p.text) }
        }
    }

    // MARK: texts for the list

    func status(_ s: Sermon) -> (text: String, symbol: String, tint: Color) {
        if rendering.contains(s.id) { return (L("Wird vorbereitet …"), "hourglass", .secondary) }
        let r = state.records[s.id] ?? SermonRecord()
        if let v = r.versions.last, v.state == .sending { return (L("Wird gesendet …"), "paperplane", Theme.accent) }
        switch decisions[s.id] ?? .notSelected {
        case .upToDate:
            return (L("Auf dem Scribe · %@", r.latest.map { Self.short($0.stamp ?? $0.sentAt) } ?? ""), "checkmark.circle", Theme.accent)
        case .wait(let until):
            let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60)))
            return (r.latest == nil ? L("Geht in %ld Min. an den Scribe", mins) : L("Neue Fassung in %ld Min.", mins), "clock", Theme.warm)
        case .send: return (L("Wird gesendet …"), "paperplane", Theme.accent)
        case .retryLater: return (L("Versand fehlgeschlagen – neuer Versuch gleich"), "exclamationmark.triangle", Theme.warm)
        case .needsConfirmation: return (L("Bereit für den Scribe"), "paperplane", Theme.warm)
        case .empty: return (L("Noch leer"), "doc", .secondary)
        case .notSelected:
            if let v = r.latest { return (L("Zuletzt gesendet %@ · wird nicht mehr aktualisiert", Self.short(v.stamp ?? v.sentAt)), "pause.circle", .secondary) }
            return (r.mode == .never ? L("Nie auf den Scribe") : L("Nicht auf dem Scribe"), "minus.circle", .secondary)
        }
    }

    static func short(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Loc.locale
        f.setLocalizedDateFormatFromTemplate("dMMMHHmm")
        return f.string(from: d)
    }

    var pendingConfirmation: [Sermon] { sermons.filter { decisions[$0.id] == .needsConfirmation } }

    var badgeCount: Int { sermons.reduce(0) { $0 + newNoteCount($1) } }
}
