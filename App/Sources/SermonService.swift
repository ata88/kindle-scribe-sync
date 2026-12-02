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
final class SermonService: ObservableObject {
    enum Source: Equatable {
        case searching
        case notFound
        case ok(db: URL, readAt: Date)
        case failed(String)
    }

    @Published private(set) var sermons: [Sermon] = []
    @Published private(set) var state: SermonSyncState
    @Published private(set) var source: Source = .searching
    @Published private(set) var decisions: [String: SermonPlan.Action] = [:]
    @Published private(set) var rendering: Set<String> = []
    @Published private(set) var lastError: String?

    let store: SermonStore
    private let log: EventLog
    private weak var sender: SendToKindleService?
    private weak var library: KindleLibraryService?
    private var lastRead: (url: URL, date: Date)?
    private var timer: Timer?
    private var hashes: [String: String] = [:]
    private var working = false
    private var cleanupAt = Date.distantPast
    /// Notebooks with notes (id, title, folder) – set by the app model.
    var notebooks: () -> [NotebookRecord] = { [] }

    init(root: URL, log: EventLog, sender: SendToKindleService, library: KindleLibraryService) {
        store = SermonStore(root: root)
        state = store.load()
        self.log = log
        self.sender = sender
        self.library = library
    }

    var folder: URL { store.url.deletingLastPathComponent().appendingPathComponent("Sermons", isDirectory: true) }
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
    private var matchCache: [String: String]?

    func notebooksChanged() { matchCache = nil; objectWillChange.send() }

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
            let file = try await renderFile(s, kindleTitle: title)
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

    /// The Scribe PDF for a sermon, as it would go out now.
    func renderFile(_ s: Sermon, kindleTitle: String) async throws -> URL {
        let st = state.settings
        let notebook = notebookTitle(for: s)
        let html = SermonRenderer.html(s, layout: st.layout, context: .init(
            stamp: s.modified, notebookHint: st.workflow == .notebook ? (notebook ?? s.title) : nil,
            english: Self.english, replacedOnChange: st.workflow == .notebook))
        let ruled = st.workflow == .onPDF && st.layout.margin != .none
        let footer = kindleTitle
        let out = try await SermonPDF.render(html: html, layout: st.layout, footer: footer, ruledMargin: ruled)
        let dir = folder.appendingPathComponent(LibraryStore.safeID(s.id), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(AppModel.safeFileName(kindleTitle) + ".pdf")
        try out.data.write(to: url, options: .atomic)
        // keep only the last few files per sermon
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .sorted { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast
                > (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast }
        files.dropFirst(5).forEach { try? FileManager.default.removeItem(at: $0) }
        return url
    }

    /// A preview of the PDF as it would be sent now.
    func preview(_ s: Sermon) async -> URL? {
        let title = SermonPlan.kindleTitle(s, stamp: s.modified, english: Self.english)
        return try? await renderFile(s, kindleTitle: title)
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

    func newNoteCount(_ s: Sermon) -> Int { notes(for: s).filter(\.isNew).count }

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
