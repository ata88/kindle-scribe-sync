import AppKit
import KSSCore
import SwiftUI

/// Web pages on the Scribe: fetched, laid out as a margin-free reading PDF, sent with the author
/// "Leseliste" and taken off the Kindle again after the chosen number of days.
@MainActor
@Observable
final class ReadingListService {
    private(set) var state: ReadingListState
    var lastError: String?
    var selectedID: String?

    let store: ReadingListStore
    private let log: EventLog
    @ObservationIgnored private weak var sender: SendToKindleService?
    @ObservationIgnored private weak var library: KindleLibraryService?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var cleaning = false

    init(root: URL, log: EventLog, sender: SendToKindleService, library: KindleLibraryService) {
        store = ReadingListStore(root: root)
        state = store.load()
        self.log = log
        self.sender = sender
        self.library = library
        try? FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        // pages that were half-way when the app quit
        for item in state.items where item.state == .fetching { Task { await process(item.id) } }
    }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.cleanUp() }
        }
        Task { try? await Task.sleep(nanoseconds: 20_000_000_000); await cleanUp() }
    }

    var settings: ReadingListSettings { state.settings }
    var items: [ReadingItem] { state.items.sorted { $0.addedAt > $1.addedAt } }
    var onKindleCount: Int { state.items.filter { $0.state == .sent || $0.state == .sending || $0.state == .fetching }.count }

    func update(_ change: (inout ReadingListState) -> Void) {
        do { state = try store.update(change) } catch {
            change(&state)
            lastError = error.localizedDescription
        }
    }

    func setItem(_ id: String, _ change: (inout ReadingItem) -> Void) {
        update { st in if let i = st.items.firstIndex(where: { $0.id == id }) { change(&st.items[i]) } }
    }

    func pdfURL(_ item: ReadingItem) -> URL? {
        item.fileName.map { store.folder.appendingPathComponent($0) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    // MARK: adding

    /// From the bookmarklet, the Services menu, a dropped link or the address field.
    @discardableResult
    func add(_ text: String) -> Bool {
        guard let url = ReadingPlan.webURL(in: text) else {
            lastError = L("Das ist keine Webadresse.")
            return false
        }
        lastError = nil
        // the same page again: send it once more instead of a second entry
        if let same = state.items.first(where: { $0.url == url.absoluteString && $0.state != .removed && $0.state != .failed }) {
            selectedID = same.id
            AppModel.shared.toast(L("Schon in der Leseliste"), symbol: "eyeglasses")
            return true
        }
        let item = ReadingItem(url: url.absoluteString, title: "", site: ReadingPlan.site(of: url))
        update { $0.items.append(item) }
        selectedID = item.id
        Haptics.tap()
        Task { await process(item.id) }
        return true
    }

    func retry(_ item: ReadingItem) {
        setItem(item.id) { $0.state = .fetching; $0.error = nil; $0.removedAt = nil }
        Task { await process(item.id) }
    }

    private func process(_ id: String) async {
        guard let item = state.items.first(where: { $0.id == id }), let url = URL(string: item.url) else { return }
        guard let sender, sender.isReady else {
            setItem(id) { $0.state = .failed; $0.error = sender?.readinessHint ?? L("„An Kindle senden“ ist noch nicht eingerichtet.") }
            return
        }
        do {
            let file: URL
            let title: String
            let taken = Set(state.items.filter { $0.id != id && $0.state != .removed }.compactMap(\.kindleTitle))
            switch try await WebArticleFetcher.fetch(url) {
            case .article(let a):
                title = ReadingPlan.kindleTitle(a.title, site: ReadingPlan.site(of: a.url), taken: taken)
                let html = ReaderHTML.document(a, fontSize: settings.fontSize, images: settings.images, english: Loc.current == "en")
                var layout = SermonLayout()
                layout.margin = .none
                layout.noteSpace = false
                let out = try await SermonPDF.render(html: html, layout: layout, footer: ReadingPlan.site(of: a.url) + " · " + title,
                                                     ruledMargin: false, prepare: ReaderHTML.prepareScript,
                                                     baseURL: a.url, pageScripts: false)
                file = store.folder.appendingPathComponent(id + ".pdf")
                try out.data.write(to: file, options: .atomic)
                setItem(id) {
                    $0.title = a.title; $0.site = ReadingPlan.site(of: a.url); $0.byline = a.byline
                    $0.excerpt = a.excerpt; $0.words = a.words; $0.pages = out.pages
                }
            case .pdf(let data, let name):
                title = ReadingPlan.kindleTitle(name, site: ReadingPlan.site(of: url), taken: taken)
                file = store.folder.appendingPathComponent(id + ".pdf")
                try data.write(to: file, options: .atomic)
                setItem(id) { $0.title = name; $0.pages = nil }
            }
            setItem(id) { $0.kindleTitle = title; $0.fileName = file.lastPathComponent; $0.state = .sending; $0.error = nil }
            let rejected = sender.enqueue([file], title: title, author: ReadingPlan.author) { [weak self] ok in
                Task { @MainActor in self?.finished(id, ok: ok) }
            }
            if let r = rejected.first { throw NSError(domain: "ReadingList", code: 1, userInfo: [NSLocalizedDescriptionKey: r]) }
            log.log(.app, L("„%@“ geht zum Lesen an den Scribe", title))
        } catch {
            setItem(id) { $0.state = .failed; $0.error = error.localizedDescription }
            log.log(.app, L("Webseite nicht gesendet: %@", error.localizedDescription), level: .warning)
        }
    }

    private func finished(_ id: String, ok: Bool) {
        setItem(id) { item in
            if ok { item.state = .sent; item.sentAt = Date() } else { item.state = .failed; item.error = L("Versand fehlgeschlagen") }
        }
        if ok, let item = state.items.first(where: { $0.id == id }) {
            AppModel.shared.toast(L("Auf dem Scribe: %@", item.title.isEmpty ? item.site : item.title), symbol: "eyeglasses")
        }
    }

    // MARK: keeping and removing

    func togglePin(_ item: ReadingItem) { setItem(item.id) { $0.pinned.toggle() } }

    /// Take it off the Kindle now (or just forget it if it never got there).
    func remove(_ item: ReadingItem) async {
        if item.state == .sent || item.state == .sending {
            guard await deleteFromKindle([item]) else { return }
        } else {
            discardFile(item)
            update { $0.items.removeAll { $0.id == item.id } }
        }
    }

    /// Forget an entry that is no longer on the Kindle.
    func forget(_ item: ReadingItem) {
        discardFile(item)
        update { $0.items.removeAll { $0.id == item.id } }
    }

    var cleanupBlocked: Bool {
        guard let library, settings.keepDays > 0 else { return false }
        let soon = state.items.contains { $0.cleanupDate(keepDays: settings.keepDays).map { $0 < Date().addingTimeInterval(86_400) } ?? false }
        return soon && (library.phase == .needsSignIn || library.phase == .idle)
    }

    /// Takes pages off the Kindle once their time is up. Only what this list sent, by its exact
    /// title and the author „Leseliste“ – nothing else in the library is ever touched.
    func cleanUp() async {
        guard !cleaning else { return }
        cleaning = true
        defer { cleaning = false }
        let gone = ReadingPlan.expired(state.items)
        if !gone.isEmpty {
            gone.forEach(discardFile)
            update { st in st.items.removeAll { i in gone.contains { $0.id == i.id } } }
        }
        let due = ReadingPlan.due(state.items, keepDays: settings.keepDays)
        guard !due.isEmpty else { return }
        if await deleteFromKindle(due) {
            log.log(.app, due.count == 1 ? L("Leseliste: „%@“ vom Kindle aufgeräumt", due[0].kindleTitle ?? due[0].title)
                                         : L("Leseliste: %ld Seiten vom Kindle aufgeräumt", due.count))
        }
    }

    @discardableResult
    private func deleteFromKindle(_ items: [ReadingItem]) async -> Bool {
        guard let library else { return false }
        if library.phase != .loaded { await library.reload() }
        guard library.phase == .loaded else {
            lastError = L("Die Kindle-Bibliothek ist nicht verbunden – ohne sie kann nichts vom Kindle entfernt werden.")
            return false
        }
        var allOK = true
        for item in items {
            guard let title = item.kindleTitle else { continue }
            let matches = ReadingPlan.libraryMatches(item, in: library.documents)
            // not in the library yet: still on its way – try again later
            if matches.isEmpty, item.state == .sending || (item.sentAt.map { Date().timeIntervalSince($0) < 86_400 } ?? true) {
                allOK = false
                continue
            }
            do {
                for m in matches { try await library.delete(m) }
                discardFile(item)
                setItem(item.id) { $0.state = .removed; $0.removedAt = Date() }
            } catch {
                allOK = false
                lastError = error.localizedDescription
                log.log(.app, L("„%@“ nicht vom Kindle entfernt: %@", title, error.localizedDescription), level: .warning)
            }
        }
        return allOK
    }

    private func discardFile(_ item: ReadingItem) {
        if let url = pdfURL(item) { try? FileManager.default.removeItem(at: url) }
    }
}

/// The Services menu entry „Auf dem Scribe lesen“ (a selected link, or text with a link in it).
final class ReadingListServiceProvider: NSObject {
    @objc func readOnScribe(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let text = pboard.string(forType: .URL) ?? pboard.string(forType: .string) ?? ""
        Task { @MainActor in
            if !AppModel.shared.readingList.add(text) {
                AppModel.shared.toast(L("Kein Link gefunden"), symbol: "exclamationmark.triangle")
            } else {
                AppModel.shared.sidebar = .readingList
                AppModel.shared.showMainWindow()
            }
        }
    }
}
