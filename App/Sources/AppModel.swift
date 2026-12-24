import AppKit
import KSSCore
import SwiftUI
import UniformTypeIdentifiers

/// Live recognition text, observed only by the few views that display it.
@MainActor
@Observable
final class LivePreview {
    var value: (notebookID: String, page: Int, text: String)?
}

enum SidebarItem: Hashable {
    case all, recent, tasks, review
    case folder(String)
    case sendToKindle, kindleLibrary
    case learning
    case sermons
    case readingList

    var title: String {
        switch self {
        case .all: return L("Alle Notizbücher")
        case .recent: return L("Zuletzt geändert")
        case .tasks: return L("Aufgaben")
        case .review: return L("Zu prüfen")
        case .folder(let path): return path.components(separatedBy: "/").last ?? path
        case .sendToKindle: return L("An Kindle senden")
        case .kindleLibrary: return L("Kindle-Bibliothek")
        case .learning: return L("Lernen")
        case .sermons: return L("Predigten")
        case .readingList: return L("Leseliste")
        }
    }

    var symbol: String {
        switch self {
        case .all: return "books.vertical"
        case .recent: return "clock"
        case .tasks: return "checklist"
        case .review: return "text.badge.checkmark"
        case .folder: return "folder"
        case .sendToKindle: return "paperplane"
        case .kindleLibrary: return "books.vertical.circle"
        case .learning: return "brain.head.profile"
        case .sermons: return "book.pages"
        case .readingList: return "eyeglasses"
        }
    }
}

/// Something the user should know or do – shown in the sidebar status area.
enum Attention: Hashable, Identifiable {
    case signIn(String)
    case modelMissing
    case error(String)
    var id: String {
        switch self {
        case .signIn: return "signIn"
        case .modelMissing: return "model"
        case .error(let e): return "error-\(e)"
        }
    }
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let log = EventLog(capacity: 3000, fileURL: AppPaths.logFile)
    let settings = AppSettings()
    let auth: AmazonAuth
    let models: ModelManager
    let sendToKindle: SendToKindleService
    let kindleLibrary: KindleLibraryService
    let sermons: SermonService
    let readingList: ReadingListService
    let updater = UpdaterController()
    let store: LibraryStore
    let learningStore: LearningStore
    let power = PowerManager()
    let notifier = Notifier()
    private let scheduler = SyncScheduler()

    // navigation
    var sidebar: SidebarItem? = .all { didSet { if sidebar != oldValue { updateList() } } }
    var selectedNotebookID: String?
    /// Page the reader should scroll to (set by tasks, search, notifications).
    var scrollTarget: Int?
    var search = "" { didSet { if search != oldValue { runSearch() } } }
    /// The original opens on the page the reader shows. The page is set before the inspector opens,
    /// in the same change: switching it while the split view folds the column out made AppKit lay the
    /// window out again and again at the narrowest width (the hang in the 1.5.0 stress test).
    var showInspector = false {
        willSet {
            guard newValue, !showInspector, let page = readerVisiblePage,
                  Date().timeIntervalSince(inspectorPickedAt) > 1.5, inspectorPage != page else { return }
            inspectorPage = page
        }
    }
    /// Page shown in the original-scan inspector – chosen there or by scrolling the reader.
    var inspectorPage = 0
    /// Page at the top of the reader – not published: scrolling must not redraw the app.
    @ObservationIgnored var readerVisiblePage: Int?
    /// When the user last picked a page in the inspector; scrolling right after it does not override.
    @ObservationIgnored var inspectorPickedAt = Date.distantPast

    func showOriginal(page: Int) {
        inspectorPage = page
        inspectorPickedAt = Date()
        showInspector = true
        scrollTarget = page
    }

    // library + sync state
    private(set) var notebooks: [NotebookRecord] = [] { didSet { recomputeDerived() } }
    /// False until the library was read from disk at launch.
    private(set) var libraryLoaded = false
    /// Computed once per library change, not on every redraw.
    private(set) var folders: [String] = []
    private(set) var folderCounts: [String: Int] = [:]
    /// Notebooks of the current sidebar entry, filtered by the search field.
    private(set) var listedNotebooks: [NotebookRecord] = []
    private(set) var allTasks: [TaskItem] = []
    private(set) var reviewCount = 0
    @ObservationIgnored private var newestFirst: [NotebookRecord] = []
    @ObservationIgnored private var reviewIDs: Set<String> = []
    /// Notebooks with the search text in them; nil: no search.
    @ObservationIgnored private var searchHits: Set<String>?
    @ObservationIgnored private let index = LibraryIndex()
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    private(set) var progress: SyncProgress = .idle
    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    private(set) var lastSyncResult = ""
    private(set) var lastError: String?
    private(set) var modelLoaded = false
    /// The activity log lives in its own object: a new log line must not redraw the whole app.
    let activity = ActivityFeed()
    /// Short confirmations at the bottom of the window ("Text kopiert").
    private(set) var toastMessage: Toast?
    /// Text the model has read so far – separate object so only the views that show it redraw.
    let live = LivePreview()
    /// A page currently being edited (for the quit prompt).
    var activeEdit: (notebookID: String, page: Int, text: String)?

    @ObservationIgnored private var syncTask: Task<Void, Never>?
    /// A sync was requested while one was running (e.g. model finished downloading).
    @ObservationIgnored private var resyncRequested = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var started = false

    private init() {
        auth = AmazonAuth(log: log)
        models = ModelManager(log: log)
        sendToKindle = SendToKindleService(log: log)
        kindleLibrary = KindleLibraryService(log: log, sender: sendToKindle)
        if let s = try? LibraryStore(root: AppPaths.library) {
            store = s
        } else {
            store = try! LibraryStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("ScribeSync"))
        }
        learningStore = LearningStore(root: store.root, knownWord: { w, c in KnownWords.shared.isKnown(w, context: c) })
        sermons = SermonService(root: store.root, log: log, sender: sendToKindle, library: kindleLibrary)
        readingList = ReadingListService(root: store.root, log: log, sender: sendToKindle, library: kindleLibrary)
        log.observe { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                self.activity.append(event)
            }
        }
    }

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        started = true
        activity.events = log.events
        let loading = Task {
            // read off the main thread: the window is there at once, the list follows
            let store = self.store
            _ = await Task.detached(priority: .userInitiated) { store.all() }.value
            reloadNotebooks()
            refreshLearning()
            if selectedNotebookID == nil { selectedNotebookID = listedNotebooks.first?.id }
            if settings.spotlight { SpotlightIndex.index(notebooks) }
        }
        sermons.notebooks = { [weak self] in self?.notebooks ?? [] }
        sermons.recognizeImages = { [weak self] images, title in
            guard let self else { return [] }
            return try await self.recognizeImages(images, title: title)
        }
        sermons.start()
        readingList.start()
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        log.log(.app, L("Scribe Sync %@ gestartet · %ld GB RAM · %@", v, ModelCatalog.physicalRAMGB, power.state.description))

        power.keepAwakeOnAC = settings.keepAwakeOnAC
        power.onChange = { [weak self] state in
            guard let self else { return }
            self.log.log(.power, L("Stromquelle: %@", state.description))
            if !state.onBattery { self.syncNow(reason: L("Netzteil angeschlossen")) }
        }
        power.start()
        settings.onKeepAwakeChange = { [weak self] on in self?.power.keepAwakeOnAC = on }

        notifier.setUp()
        notifier.onOpenNotebook = { [weak self] id in self?.open(notebookID: id, page: nil) }
        models.onInstalled = { [weak self] info in
            guard let self else { return }
            self.log.log(.model, L("%@ bereit – Texterkennung startet", info.title))
            self.syncNow(reason: L("Modell bereit"))
        }

        scheduler.start(interval: { [weak self] in
            TimeInterval(max(1, self?.settings.syncIntervalMinutes ?? 5) * 60)
        }, tick: { [weak self] in
            await self?.runSync(reason: L("Zeitplan"))
        })

        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.power.refresh()
                self.log.log(.power, L("Mac aufgewacht (%@)", self.power.state.description))
                try? await Task.sleep(for: .seconds(15))
                self.syncNow(reason: L("nach dem Aufwachen"))
            }
        })
        let moving = Task { await self.moveSignIns() }
        Task {
            await loading.value
            await self.recropFiguresAfterUpdate()
            await self.repairDroppedAdditionsOnce()
            await self.applyListMarksOnce()
            await self.cleanUpLearningOnce()
            await self.applyPaperLinesOnce()
            await self.findIncompletePagesOnce()
            await moving.value
            try? await Task.sleep(for: .seconds(1.5))
            self.syncNow(reason: L("Programmstart"))
        }
    }

    @ObservationIgnored private var movingSignIns = false

    /// Up to 1.6.0 the sign-ins were in the keychain, which gives them to an updated app only for the Mac's
    /// password. Get them out once, with as few password windows as possible – after that there are none.
    private func moveSignIns() async {
        let session = AmazonSession.account, stk = SendToKindleService.account
        guard SecretStore.isWaiting(session) || SecretStore.isWaiting(stk) else { return }
        movingSignIns = true
        defer { movingSignIns = false }
        // the notebook sign-in can usually be renewed from the web view's own cookies, without any question
        if SecretStore.isWaiting(session) { _ = await auth.silentRefresh(moving: true) }
        let left = [session, stk].filter(SecretStore.isWaiting)
        if !left.isEmpty {
            let alert = NSAlert()
            alert.messageText = L("Ein letztes Mal: macOS fragt nach deinem Passwort")
            alert.informativeText = L("Scribe Sync bewahrt deine Amazon-Anmeldung ab jetzt so auf, dass Updates keine Passwortfenster mehr auslösen. Die alte Anmeldung gibt macOS nur noch einmal gegen das Passwort deines Macs heraus. Ein Klick auf „Erlauben“ genügt. Anzahl der Fenster: %ld.", left.count)
            alert.addButton(withTitle: L("Weiter"))
            alert.addButton(withTitle: L("Lieber neu anmelden"))
            alert.addButton(withTitle: L("Später"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                // waits for the answer to macOS' window: not on the main thread
                for account in left { _ = await Task.detached { SecretStore.moveAsking(account) }.value }
            case .alertSecondButtonReturn:
                left.forEach(SecretStore.delete)
            default: break
            }
        }
        if AmazonSession.load() == nil { auth.state = .needsLogin(L("Noch nicht angemeldet")) }
        sendToKindle.reloadRegistration()
    }

    /// Crop logic of this version; stored figures from older versions are cropped again once.
    private static let figureCropVersion = 2

    private func recropFiguresAfterUpdate() async {
        let key = "figureCropVersion"
        guard UserDefaults.standard.integer(forKey: key) < Self.figureCropVersion else { return }
        do {
            try await makeEngine(offline: true).recropAllFigures()
            UserDefaults.standard.set(Self.figureCropVersion, forKey: key)
            reloadNotebooks()
        } catch {
            log.log(.sync, error.localizedDescription, level: .warning)
        }
    }

    /// 1.2.2: text written below a corrected paragraph was dropped by the old merge – restore it once.
    /// 1.5: blank lines of pages already read are set to those of the paper once.
    /// 1.5.2: again, now that margin lines and underlines no longer hide the lines of a page.
    /// 1.6: again, with the text laid over the page; now on corrected pages as well.
    /// 1.6.1: again – 1.6 took out many blank lines above the headings of a page, they come back.
    private func applyPaperLinesOnce() async {
        let key = "paperLinesRevision"
        let revision = 4
        guard UserDefaults.standard.integer(forKey: key) < revision else { return }
        do {
            try await makeEngine(offline: true).applyPaperLines()
            UserDefaults.standard.set(revision, forKey: key)
            reloadNotebooks()
        } catch {
            log.log(.sync, error.localizedDescription, level: .warning)
        }
    }

    /// 1.6.3: bullets the model had written as full stops.
    private func applyListMarksOnce() async {
        let key = "listMarksRevision"
        guard UserDefaults.standard.integer(forKey: key) < 1 else { return }
        do {
            try await makeEngine(offline: true).applyListMarks()
            UserDefaults.standard.set(1, forKey: key)
            reloadNotebooks()
        } catch {
            log.log(.sync, error.localizedDescription, level: .warning)
        }
    }

    /// 1.6.4: pages of which the model had left out a part; the next pass reads what is missing.
    private func findIncompletePagesOnce() async {
        let key = "completenessRevision"
        guard UserDefaults.standard.integer(forKey: key) < 1 else { return }
        do {
            try await makeEngine(offline: true).findIncompletePages()
            UserDefaults.standard.set(1, forKey: key)
            reloadNotebooks()
        } catch {
            log.log(.sync, error.localizedDescription, level: .warning)
        }
    }

    private func repairDroppedAdditionsOnce() async {
        let key = "repairedDroppedAdditions"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try await makeEngine(offline: true).repairDroppedAdditions()
            UserDefaults.standard.set(true, forKey: key)
            reloadNotebooks()
        } catch {
            log.log(.sync, error.localizedDescription, level: .warning)
        }
    }

    /// 1.3.1: rules learned from merge artifacts and valid-word rules applied everywhere –
    /// take their automatic fixes back on pages the user did not correct.
    /// 1.6.3: again, a learned preference no longer takes bullets away.
    private func cleanUpLearningOnce() async {
        let key = "learningRevision"
        guard UserDefaults.standard.integer(forKey: key) < 3 else { return }
        do {
            let r = try await makeEngine(offline: true).applyLearning()
            if r.pages > 0 { log.log(.sync, L("Gelernte Korrekturen überprüft: %ld Seite(n) angepasst", r.pages)) }
            UserDefaults.standard.set(3, forKey: key)
            reloadNotebooks()
            refreshLearning()
        } catch {
            log.log(.sync, error.localizedDescription, level: .warning)
        }
    }

    func shutdown() {
        scheduler.stop()
        syncTask?.cancel()
        power.stop()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        log.log(.app, L("Scribe Sync beendet – keine Hintergrundaktivität mehr"))
    }

    var nextScheduledSync: Date? { scheduler.nextRun }

    // MARK: navigation

    /// Files dropped on the Dock icon, opened with the app, or dropped on the sidebar entry.
    func sendToKindle(_ urls: [URL]) {
        sidebar = .sendToKindle
        lastSendRejections = sendToKindle.enqueue(urls)
        showMainWindow()
    }

    var lastSendRejections: [String] = []

    /// A web page to read on the Scribe (bookmarklet, Services menu, dropped link, address field).
    func readOnScribe(_ text: String) {
        sidebar = .readingList
        readingList.add(text)
        showMainWindow()
    }

    // Kindle library
    enum LibraryAction: Equatable {
        case rename(KindleLibraryItem), delete(KindleLibraryItem)
        var isRename: Bool { if case .rename = self { return true } else { return false } }
        var isDelete: Bool { if case .delete = self { return true } else { return false } }
    }
    var selectedLibraryItem: String?
    var selectedSermonID: String?
    /// ⌘K quick open.
    var showQuickOpen = false
    var showSermonSettings = false

    // learning from corrections
    private(set) var learning: LearningProfile = .empty {
        didSet { if learning.rules != oldValue.rules || learning.vocabulary != oldValue.vocabulary { learningVersion += 1 } }
    }
    /// Counts changes of the learned words and rules.
    private(set) var learningVersion = 0
    var learningCategory: LearningCategory? = .overview
    /// After a correction: the same misreading on other pages, offered to fix there too.
    var propagation: Propagation?
    @ObservationIgnored private var learningTask: Task<Void, Never>?
    var libraryAction: LibraryAction?
    var libraryError: String?

    /// Sections with notebooks: the reader is beside the list.
    var showsReader: Bool {
        switch sidebar {
        case .sendToKindle, .kindleLibrary, .learning, .sermons, .readingList: return false
        default: return true
        }
    }

    func open(notebookID: String, page: Int?) {
        if notebook(notebookID)?.status == .deleted { return }
        if case .tasks = sidebar { } else if case .review = sidebar { } else { sidebar = .all }
        selectedNotebookID = notebookID
        scrollTarget = page
        showMainWindow()
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { ($0.identifier?.rawValue ?? "").hasPrefix("main") }) {
            w.makeKeyAndOrderFront(nil)
        }
    }

    private func recomputeDerived() {
        // newest first, like Notes
        let keyed: [(date: Date, title: String, nb: NotebookRecord)] = notebooks.map { nb in
            (nb.syncedAt ?? Date.distantPast, nb.title.lowercased(), nb)
        }
        let sorted = keyed.sorted { a, b in
            if a.date != b.date { return a.date > b.date }
            return a.title < b.title
        }
        newestFirst = sorted.map { $0.nb }
        var counts: [String: Int] = [:]
        for nb in notebooks where !nb.folderPath.isEmpty { counts[nb.folderPath.joined(separator: "/"), default: 0] += 1 }
        if counts != folderCounts {
            folderCounts = counts
            folders = counts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        updateList()
        sermons.notebooksChanged()
        // tasks, pages to check and the search text come from the whole text: worked out in the background
        let all = notebooks, index = self.index
        indexTask?.cancel()
        indexTask = Task {
            let summary = await index.update(all)
            guard !Task.isCancelled else { return }
            if summary.tasks != allTasks { allTasks = summary.tasks }
            reviewIDs = summary.review
            if reviewCount != summary.review.count { reviewCount = summary.review.count }
            if sidebar == .review { updateList() }
            if searchHits != nil { runSearch() }
        }
    }

    private func updateList() {
        var list: [NotebookRecord]
        switch sidebar ?? .all {
        case .all, .tasks, .sendToKindle, .kindleLibrary, .learning, .sermons, .readingList: list = newestFirst
        case .recent:
            let cutoff = Date().addingTimeInterval(-14 * 86_400)
            list = newestFirst.filter { ($0.syncedAt ?? .distantPast) > cutoff }
        case .review: list = newestFirst.filter { reviewIDs.contains($0.id) }
        case .folder(let path): list = newestFirst.filter { $0.folderPath.joined(separator: "/") == path }
        }
        if let hits = searchHits { list = list.filter { hits.contains($0.id) } }
        if list != listedNotebooks { listedNotebooks = list }
    }

    /// Searching all pages runs in the background; typing never waits for it.
    private func runSearch() {
        searchTask?.cancel()
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else {
            if searchHits != nil { searchHits = nil; updateList() }
            return
        }
        let index = self.index
        searchTask = Task {
            let hits = await index.notebooks(containing: q)
            guard !Task.isCancelled else { return }
            searchHits = hits
            updateList()
        }
    }

    nonisolated static func needsReview(_ p: PageRecord) -> Bool {
        p.status == .failed || p.text.contains("[?]") || p.text.contains("[unleserlich]")
    }

    var taskItems: [TaskItem] {
        let items = allTasks
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? items : items.filter { $0.text.lowercased().contains(q) || $0.notebookTitle.lowercased().contains(q) }
    }

    var openTaskCount: Int { allTasks.filter { !$0.done }.count }

    // MARK: attention

    var attention: [Attention] {
        var list: [Attention] = []
        if case .needsLogin(let why) = auth.state { list.append(.signIn(why)) }
        if !models.hasModel(settings.modelID) && models.downloading == nil { list.append(.modelMissing) }
        if let e = lastError, !isSyncing { list.append(.error(e)) }
        return list
    }

    // MARK: sync

    func syncNow(reason: String, force: Bool = false) {
        guard !isSyncing else { resyncRequested = true; return }
        syncTask = Task { await runSync(reason: reason, force: force) }
    }

    func cancelSync() { syncTask?.cancel() }

    /// Thread-safe (called from the sync engine): reads UserDefaults and IOKit directly.
    nonisolated static func recognitionPolicy(modelID: String) -> (Bool, String) {
        let d = UserDefaults.standard
        let p = PowerState.current()
        if !ModelManager.isInstalled(modelID) { return (false, L("KI-Modell nicht installiert")) }
        guard p.onBattery else { return (true, "") }
        let mode = BatteryMode(rawValue: d.string(forKey: "batteryMode") ?? "") ?? .normal
        if mode != .normal { return (false, L("Akkubetrieb – Erkennung startet am Netzteil")) }
        if p.lowPowerMode { return (false, L("Stromsparmodus aktiv")) }
        let minPct = d.integer(forKey: "minBatteryPercent")
        if let pct = p.batteryPercent, pct < minPct { return (false, L("Akku unter %ld %%", minPct)) }
        return (true, "")
    }

    static let fallbackUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private func makeEngine(offline: Bool = false) -> SyncEngine {
        let source: NotebookSource
        if !offline, let session = AmazonSession.load() {
            source = AmazonClient(jar: session.jar, marketplaceID: session.marketplaceID,
                                  userAgent: session.userAgent.isEmpty ? Self.fallbackUA : session.userAgent,
                                  onSessionChange: { jar, mp in
                                      var s = AmazonSession.load() ?? session
                                      s.jar = jar
                                      if let mp { s.marketplaceID = mp }
                                      s.save()
                                  })
        } else {
            source = OfflineSource()
        }
        let info = ModelCatalog.info(settings.modelID)
        let recognizer = MLXRecognizer(model: info) { loaded in
            Task { @MainActor in AppModel.shared.modelLoaded = loaded }
        }
        let account = settings.notesAccount
        return SyncEngine(
            store: store, source: source, recognizer: recognizer, images: MacImageTools(),
            notes: settings.notesEnabled ? NotesScripting(accountName: { account }) : nil,
            log: log, settings: settings.syncSettings,
            recognitionAllowed: { [modelID = info.id] in AppModel.recognitionPolicy(modelID: modelID) },
            onProgress: { p in Task { @MainActor in AppModel.shared.progress = p } },
            onChange: { nb in Task { @MainActor in AppModel.shared.receive(nb) } },
            onPartialText: { id, page, text in Task { @MainActor in AppModel.shared.publishPreview(id, page, text) } },
            learning: learningStore)
    }

    private struct OfflineSource: NotebookSource {
        func listItems() async throws -> [RemoteItem] { throw AmazonError.authExpired("offline") }
        func openNotebook(_ id: String) async throws -> RemoteNotebookMeta { throw AmazonError.authExpired("offline") }
        func renderNotebook(_ id: String, meta: RemoteNotebookMeta, size: RenderSize) async throws -> [Data] { [] }
    }

    /// The text read so far. It stands still while the user scrolls: every new line would move the page
    /// under their fingers. The next one follows a moment later.
    func publishPreview(_ id: String, _ page: Int, _ text: String) {
        guard !UserActivity.shared.isActive else { return }
        live.value = (id, page, text)
    }

    /// Notebooks changed by a running sync, held back while the user scrolls (three seconds at most).
    @ObservationIgnored private var arriving: [String: NotebookRecord] = [:]
    @ObservationIgnored private var delivery: Task<Void, Never>?

    func receive(_ nb: NotebookRecord) {
        guard delivery != nil || (isSyncing && UserActivity.shared.isActive) else { return updateNotebook(nb) }
        arriving[nb.id] = nb
        guard delivery == nil else { return }
        delivery = Task {
            let start = Date()
            while UserActivity.shared.isActive, Date().timeIntervalSince(start) < 3 { try? await Task.sleep(for: .milliseconds(100)) }
            let all = arriving
            arriving = [:]
            delivery = nil
            all.values.forEach(updateNotebook)
        }
    }

    /// The model is in use for notes from a sermon draft – the sync waits instead of loading it twice.
    @ObservationIgnored private var imageRecognitionRunning = false

    /// Read handwriting images (notes on a sermon draft) with the local model – one model load for all.
    func recognizeImages(_ images: [Data], title: String) async throws -> [String] {
        let policy = Self.recognitionPolicy(modelID: settings.modelID)
        guard policy.0 else { throw NSError(domain: "ScribeSync", code: 2, userInfo: [NSLocalizedDescriptionKey: policy.1]) }
        // never two models in memory: wait for a running sync
        while isSyncing || imageRecognitionRunning { try await Task.sleep(for: .seconds(5)) }
        imageRecognitionRunning = true
        defer { imageRecognitionRunning = false }
        let info = ModelCatalog.info(settings.modelID)
        let recognizer = MLXRecognizer(model: info) { loaded in Task { @MainActor in AppModel.shared.modelLoaded = loaded } }
        log.log(.model, L("Lade KI-Modell %@ für %ld Notiz(en) aus Predigten", info.title, images.count))
        do {
            try await recognizer.prepare()
            var out: [String] = []
            for img in images {
                let r = try await recognizer.recognize(png: img, context: RecognitionContext(notebookTitle: title, pageNumber: 1, pageCount: 1)) { _ in }
                out.append(r.markdown)
            }
            await recognizer.release()
            return out
        } catch {
            await recognizer.release()
            throw error
        }
    }

    func runSync(reason: String, force: Bool = false) async {
        guard !isSyncing else { return }
        while imageRecognitionRunning { try? await Task.sleep(for: .seconds(5)) }
        power.refresh()
        if power.state.onBattery && settings.batteryMode == .pause && reason == L("Zeitplan") {
            log.log(.power, L("Akkubetrieb – automatischer Abgleich pausiert"))
            return
        }
        guard !movingSignIns else { return }   // the sync at launch follows
        guard AmazonSession.load() != nil else {
            auth.state = .needsLogin(L("Noch nicht angemeldet"))
            return
        }
        isSyncing = true
        lastError = nil
        defer {
            isSyncing = false; progress = .idle; live.value = nil
            if resyncRequested {
                resyncRequested = false
                syncNow(reason: L("Nachholen"))
            }
        }
        let recognizedBefore = Dictionary(uniqueKeysWithValues: notebooks.map {
            ($0.id, $0.pages.filter { $0.status == .recognized }.map(\.imageHash))
        })
        log.log(.sync, L("Abgleich (%@)", reason))
        for attempt in 0..<2 {
            let engine = makeEngine()
            do {
                let report = try await engine.run(force: force)
                lastSync = Date()
                auth.state = .signedIn
                lastSyncResult = summary(report)
                if !report.errors.isEmpty { lastError = report.errors.first }
                reloadNotebooks()
                refreshLearning()
                afterSync(recognizedBefore: recognizedBefore)
                return
            } catch let e as AmazonError {
                if case .authExpired = e, attempt == 0, await auth.silentRefresh() { continue }
                lastError = e.localizedDescription
                if case .authExpired = e {
                    auth.state = .needsLogin(L("Anmeldung abgelaufen"))
                    if settings.notifications {
                        notifier.notifyAttention(L("Amazon-Anmeldung abgelaufen"), L("Bitte in Scribe Sync neu anmelden."))
                    }
                }
                log.log(.sync, e.localizedDescription, level: .error)
                return
            } catch is CancellationError {
                log.log(.sync, L("Abgleich abgebrochen"))
                return
            } catch {
                lastError = error.localizedDescription
                log.log(.sync, error.localizedDescription, level: .error)
                return
            }
        }
    }

    private func afterSync(recognizedBefore: [String: [String]]) {
        if settings.spotlight { SpotlightIndex.index(notebooks) }
        guard settings.notifications else { return }
        let fresh = notebooks.compactMap { nb -> (id: String, title: String, pages: Int)? in
            let before = Set(recognizedBefore[nb.id] ?? [])
            let new = nb.pages.filter { $0.status == .recognized && !before.contains($0.imageHash) }.count
            return new > 0 ? (nb.id, nb.title, new) : nil
        }
        if !fresh.isEmpty && !NSApp.isActive { notifier.notifyRecognized(fresh) }
    }

    private func summary(_ r: SyncReport) -> String {
        var parts: [String] = []
        if r.recognizedPages > 0 { parts.append(L("%ld Seite(n) erkannt", r.recognizedPages)) }
        if r.deferredPages > 0 { parts.append(L("%ld warten", r.deferredPages)) }
        if !r.published.isEmpty { parts.append(L("%ld Notiz(en) aktualisiert", r.published.count)) }
        return parts.isEmpty ? L("Alles aktuell") : parts.joined(separator: " · ")
    }

    // MARK: library

    func reloadNotebooks() {
        let all = store.all()   // from memory
        if all != notebooks { notebooks = all }
        if !libraryLoaded { libraryLoaded = true }
    }

    private func updateNotebook(_ nb: NotebookRecord) {
        if let i = notebooks.firstIndex(where: { $0.id == nb.id }) {
            if nb.status == .deleted { notebooks.remove(at: i) } else if notebooks[i] != nb { notebooks[i] = nb }
        } else if nb.status != .deleted {
            notebooks = store.all()
        }
        if selectedNotebookID == nil { selectedNotebookID = nb.id }
    }

    func notebook(_ id: String?) -> NotebookRecord? { notebooks.first { $0.id == id } }

    /// `offerElsewhere`: look for the corrected misreading on other pages (not for undo or ticking a box).
    func saveCorrection(notebookID: String, page: Int, text: String, offerElsewhere: Bool = true) async {
        let before = notebook(notebookID)?.pages.first(where: { $0.index == page })?.text
        let activeBefore = Set(learning.rules.filter { $0.state == .active }.map(\.id))
        // show it right away; saving and the Apple Notes update follow in the background
        if let ni = notebooks.firstIndex(where: { $0.id == notebookID }),
           let pi = notebooks[ni].pages.firstIndex(where: { $0.index == page }) {
            var nb = notebooks[ni]
            nb.pages[pi].userText = text == nb.pages[pi].ocrText ? nil : text
            notebooks[ni] = nb
        }
        let engine = makeEngine(offline: true)
        do {
            try await engine.saveCorrection(notebookID: notebookID, pageIndex: page, text: text)
            if offerElsewhere && settings.notesEnabled { toast(L("Gesichert · in Notizen aktualisiert"), symbol: "checkmark.circle.fill") }
        } catch {
            lastError = error.localizedDescription
        }
        reloadNotebooks()
        await refreshLearningNow()
        if settings.spotlight { SpotlightIndex.index(notebooks) }
        if offerElsewhere, let before {
            // say so when this correction made a rule automatic – nothing should change silently
            let activated = learning.rules.filter { $0.state == .active && !activeBefore.contains($0.id) }
                .map { Propagation.Change(from: $0.from, to: $0.to, pages: $0.count) }
            await offerPropagation(engine, notebookID: notebookID, page: page, before: before, after: text, activated: activated)
        }
    }

    func revertCorrection(notebookID: String, page: Int) async {
        guard let ocr = notebook(notebookID)?.pages.first(where: { $0.index == page })?.ocrText else { return }
        await saveCorrection(notebookID: notebookID, page: page, text: ocr, offerElsewhere: false)
    }

    // MARK: learning

    func refreshLearningNow() async {
        learningTask?.cancel()
        let store = self.store, learningStore = self.learningStore
        learning = await Task.detached(priority: .userInitiated) { learningStore.profile(library: store) }.value
    }

    func forgetRule(_ rule: LearnedRule) {
        Task {
            do {
                try await makeEngine(offline: true).forgetRule(from: rule.from, to: rule.to)
            } catch {
                lastError = error.localizedDescription
            }
            reloadNotebooks()
            await refreshLearningNow()
        }
    }

    func refreshLearning() {
        learningTask?.cancel()
        let store = self.store, learningStore = self.learningStore
        learningTask = Task {
            let profile = await Task.detached(priority: .utility) { learningStore.profile(library: store) }.value
            guard !Task.isCancelled else { return }
            learning = profile
        }
    }

    func updateLearning(_ change: @escaping (inout LearningOverrides) -> Void) {
        do { try learningStore.update(change) } catch { lastError = error.localizedDescription }
        learning.overrides = learningStore.load()   // switches react at once; the rest follows
        refreshLearning()
    }

    func exportLearning() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = L("Scribe Sync – Gelerntes") + ".json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        do {
            try e.encode(LearningOverrides.exported(from: learning)).write(to: url, options: .atomic)
            log.log(.app, L("Gelerntes exportiert: %@", url.lastPathComponent))
        } catch {
            lastError = error.localizedDescription
        }
    }

    func importLearning() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        do {
            let other = try d.decode(LearningOverrides.self, from: Data(contentsOf: url))
            updateLearning { $0.merge(other) }
            log.log(.app, L("Gelerntes importiert: %ld Regeln, %ld Wörter", other.manualRules.count, other.words.count))
        } catch {
            lastError = L("Datei konnte nicht gelesen werden: %@", error.localizedDescription)
        }
    }

    /// The corrected pages with their scans, as a fine-tuning set (JSONL in the chat format mlx-vlm reads).
    func exportTrainingData() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("Exportieren")
        guard panel.runModal() == .OK, let base = panel.url else { return }
        let dir = base.appendingPathComponent("Scribe Sync Training", isDirectory: true)
        let images = dir.appendingPathComponent("images", isDirectory: true)
        var lines: [String] = []
        do {
            try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
            for nb in notebooks {
                for p in nb.pages where p.status == .recognized && p.userText != nil {
                    let name = LibraryStore.safeID(nb.id) + String(format: "-%04d.png", p.index + 1)
                    let target = images.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.copyItem(at: store.url(for: p.imageFile), to: target)
                    let boxes = p.figures.map { f in
                        "{\"id\": \(f.id), \"box\": [\(Int(f.box.x0 * 1000)), \(Int(f.box.y0 * 1000)), \(Int(f.box.x1 * 1000)), \(Int(f.box.y1 * 1000))]}"
                    }
                    let answer = "<text>\n\(p.text)\n</text>\n<grafiken>\n[\(boxes.joined(separator: ", "))]\n</grafiken>"
                    let ctx = RecognitionContext(notebookTitle: nb.title, pageNumber: p.index + 1, pageCount: nb.pages.count)
                    let userContent: [[String: String]] = [["type": "image"], ["type": "text", "text": RecognitionPrompt.user(ctx)]]
                    let messages: [[String: Any]] = [
                        ["role": "system", "content": RecognitionPrompt.system],
                        ["role": "user", "content": userContent],
                        ["role": "assistant", "content": answer],
                    ]
                    let entry: [String: Any] = ["images": ["images/" + name], "messages": messages]
                    let data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes])
                    lines.append(String(decoding: data, as: UTF8.self))
                }
            }
            try (lines.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("train.jsonl"), atomically: true, encoding: .utf8)
            let readme = L("Trainingsdaten aus Scribe Sync: %ld korrigierte Seiten mit Originalbild.", lines.count) + "\n\n"
                + L("train.jsonl enthält pro Zeile ein Beispiel im Chat-Format (Bild, Anweisung, richtige Antwort). Damit lässt sich ein eigenes Modell feinabstimmen, z. B. mit mlx-vlm (LoRA) auf einem Mac mit Apple Silicon.") + "\n"
            try readme.write(to: dir.appendingPathComponent("LIESMICH.txt"), atomically: true, encoding: .utf8)
            log.log(.app, L("Trainingsdaten exportiert: %ld Seiten", lines.count))
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func offerPropagation(_ engine: SyncEngine, notebookID: String, page: Int, before: String, after: String,
                                  activated: [Propagation.Change]) async {
        guard learningStore.load().learn else { return }
        var seen = Set<String>()
        var changes: [Propagation.Change] = []
        var pages = Set<String>()
        // a valid word ("Rad") may be meant elsewhere – never offered for all pages at once
        for sub in Learning.substitutions(from: before, to: after) where sub.from.count >= 3 && seen.insert(sub.from).inserted
            && !Learning.words(sub.from).allSatisfy({ KnownWords.shared.isKnown($0, context: sub.context) }) {
            let hits = await engine.pages(containing: sub.from, except: (notebookID, page))
            guard !hits.isEmpty else { continue }
            changes.append(.init(from: sub.from, to: sub.to, pages: hits.count))
            hits.forEach { pages.insert("\($0.notebookID)#\($0.pageIndex)") }
        }
        propagation = changes.isEmpty && activated.isEmpty ? nil
            : Propagation(notebookID: notebookID, page: page, changes: Array(changes.prefix(4)), pages: pages.count,
                          activated: activated)
    }

    func applyPropagation() {
        guard let p = propagation, !p.changes.isEmpty else { propagation = nil; return }
        propagation = nil
        Task {
            do {
                try await makeEngine(offline: true).replaceEverywhere(p.changes.map { ($0.from, $0.to) }, except: (p.notebookID, p.page))
            } catch {
                lastError = error.localizedDescription
            }
            reloadNotebooks()
            refreshLearning()
        }
    }

    /// Undo a learned correction on one page; `never` also switches the rule off.
    func revertAutoFix(notebookID: String, page: Int, fix: AutoFix, never: Bool) async {
        if never { updateLearning { $0.disabled.insert(Self.ruleID(fix)) } }
        do {
            try await makeEngine(offline: true).revertAutoFix(notebookID: notebookID, pageIndex: page, fix: fix)
        } catch {
            lastError = error.localizedDescription
        }
        reloadNotebooks()
        refreshLearning()
    }

    static func ruleID(_ fix: AutoFix) -> String {
        fix.kind == .word ? LearnedRule.id(fix.from, fix.to)
            : (fix.from == "**" ? "style:dropBold" : "style:\(fix.from)>\(fix.to)")
    }

    /// A word on a page replaced by its vocabulary match.
    func acceptSuggestion(notebookID: String, page: Int, word: String, replacement: String) async {
        guard let p = notebook(notebookID)?.pages.first(where: { $0.index == page }) else { return }
        let text = Learning.replaceWord(in: p.text, word, with: replacement).0
        await saveCorrection(notebookID: notebookID, page: page, text: text)
    }

    func learningPreview() async -> (pages: Int, fixes: Int) {
        (try? await makeEngine(offline: true).applyLearning(dryRun: true)) ?? (0, 0)
    }

    func applyLearningToLibrary() {
        Task {
            do {
                let r = try await makeEngine(offline: true).applyLearning()
                log.log(.sync, L("%ld Seite(n) mit Gelerntem aktualisiert (%ld Korrekturen)", r.pages, r.fixes))
            } catch {
                lastError = error.localizedDescription
            }
            reloadNotebooks()
            refreshLearning()
        }
    }

    func setTask(_ item: TaskItem, done: Bool) {
        guard let page = notebook(item.notebookID)?.pages.first(where: { $0.index == item.pageIndex }) else { return }
        Haptics.tap()
        let text = Tasks.toggled(page.text, line: item.line, done: done)
        Task { await saveCorrection(notebookID: item.notebookID, page: item.pageIndex, text: text, offerElsewhere: false) }
    }

    func rerecognize(notebookID: String, page: Int) {
        Task {
            try? await makeEngine(offline: true).requeue(notebookID: notebookID, pageIndex: page)
            reloadNotebooks()
            syncNow(reason: L("Seite neu erkennen"))
        }
    }

    func republishAll() {
        Task {
            let engine = makeEngine(offline: true)
            for nb in notebooks { try? await engine.republish(notebookID: nb.id) }
            reloadNotebooks()
            log.log(.notes, L("Alle Notizen neu geschrieben"))
        }
    }

    func openInNotes(_ nb: NotebookRecord) {
        guard let id = nb.noteID else { return }
        Task { await NotesScripting.show(noteID: id) }
    }

    /// Markdown file plus a folder with the sketches next to it, linked at their places.
    func exportMarkdown(_ nb: NotebookRecord) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.safeFileName(nb.title) + ".md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let base = url.deletingPathExtension().lastPathComponent
        let imageDir = url.deletingLastPathComponent().appendingPathComponent(L("%@ – Skizzen", base), isDirectory: true)
        var copied = 0
        let store = self.store
        let md = Self.markdown(nb) { page, fig in
            guard let file = fig.imageFile else { return nil }
            let name = "\(L("Seite %ld", page.index + 1)) – \(L("Grafik %ld", fig.id)).png"
            do {
                try FileManager.default.createDirectory(at: imageDir, withIntermediateDirectories: true)
                let target = imageDir.appendingPathComponent(name)
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.copyItem(at: store.url(for: file), to: target)
                copied += 1
            } catch { return nil }
            let rel = (imageDir.lastPathComponent + "/" + name).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            return "![\(L("Grafik %ld", fig.id))](\(rel))"
        }
        do {
            try md.write(to: url, atomically: true, encoding: .utf8)
            log.log(.app, L("„%@“ als Markdown exportiert (%ld Skizzen)", nb.title, copied))
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// The notebook as Markdown. `figure` turns a sketch into Markdown (e.g. an image link);
    /// without it, sketch placeholders are left out – for the clipboard.
    static func markdown(_ nb: NotebookRecord, figure: ((PageRecord, Figure) -> String?)? = nil) -> String {
        // page starts only if wanted, and then just as a small italic line
        let labels = shared.settings.pageLabels && nb.pages.count > 1
        return "# \(nb.title)\n\n" + nb.pages.map { p in
            (labels ? "*\(L("Seite %ld", p.index + 1))*\n\n" : "") + pageText(p, figure: figure)
        }.joined(separator: "\n\n")
    }

    /// A page's text with the internal `[[Grafik N]]` placeholders replaced (or removed).
    static func pageText(_ p: PageRecord, figure: ((PageRecord, Figure) -> String?)? = nil) -> String {
        var out: [String] = []
        for line in p.text.components(separatedBy: "\n") {
            var l = line
            while let m = l.firstMatch(of: TextPattern.figure) {
                let id = Int(m.1) ?? 0
                let replacement = p.figures.first(where: { $0.id == id }).flatMap { f in figure?(p, f) } ?? ""
                l.replaceSubrange(m.range, with: replacement)
            }
            // a line that only held a placeholder disappears instead of leaving a gap
            if l.trimmingCharacters(in: .whitespaces).isEmpty && !line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            out.append(l)
        }
        // same blank-line rules as the reader and Notes (one blank line, no "---")
        return MarkdownBlocks.normalizedText(out.joined(separator: "\n"))
    }

    static func safeFileName(_ s: String) -> String {
        s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    // MARK: status texts

    var menuBarSymbol: String {
        if isSyncing { return "arrow.triangle.2.circlepath" }
        if !attention.isEmpty { return "exclamationmark.triangle" }
        return "pencil.and.scribble"
    }

    var statusLine: String {
        if isSyncing { return activityLine ?? L("Synchronisiere …") }
        if case .needsLogin = auth.state { return L("Anmeldung erforderlich") }
        if let lastSync {
            let f = RelativeDateTimeFormatter()
            f.locale = Loc.locale
            return L("Aktualisiert %@", f.localizedString(for: lastSync, relativeTo: Date()))
        }
        return L("Bereit")
    }

    var activityLine: String? {
        switch progress.phase {
        case .idle: return nil
        case .listing: return L("Notizbücher werden abgerufen")
        case .downloading: return L("Lade „%@“", progress.detail)
        case .recognizing:
            return L("Erkenne „%@“ · Seite %ld", progress.detail, (progress.pageIndex ?? 0) + 1)
        case .publishing: return L("Notizen: „%@“", progress.detail)
        }
    }

    var progressFraction: Double? {
        guard progress.total > 0 else { return nil }
        return min(1, Double(progress.done) / Double(progress.total))
    }
}


/// The activity log, observed only by the views that show it.
@MainActor
@Observable
final class ActivityFeed {
    var events: [EventLog.Event] = []
    func append(_ e: EventLog.Event) {
        events.append(e)
        if events.count > 3000 { events.removeFirst(500) }
    }
}

struct Toast: Equatable, Identifiable {
    let id = UUID()
    let text: String
    let symbol: String
}

extension AppModel {
    /// A short confirmation that fades out by itself.
    func toast(_ text: String, symbol: String = "checkmark.circle.fill") {
        // no withAnimation here: the toast animates itself (ToastOverlay). A global animated transaction
        // 1.6 s after the action is what crashed 1.5.0 – a window resize inside it made SwiftUI animate
        // the window size, 44 px wider on every pass, until AppKit gave up
        let t = Toast(text: text, symbol: symbol)
        toastMessage = t
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if toastMessage?.id == t.id { toastMessage = nil }
        }
    }
}

/// A light tap on the trackpad for things that happen under the finger (ticking a box …).
enum Haptics {
    static func tap() { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
    static func alignment() { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
}

/// What the lists need to know about the text of all notebooks – kept per notebook, so a change
/// costs only the notebook that changed, and never the main thread.
actor LibraryIndex {
    struct Summary: Sendable { var tasks: [TaskItem]; var review: Set<String> }
    private struct Entry { var record: NotebookRecord; var tasks: [TaskItem]; var review: Bool; var text: NSString }
    private var entries: [String: Entry] = [:]

    func update(_ notebooks: [NotebookRecord]) -> Summary {
        var next: [String: Entry] = [:]
        for nb in notebooks {
            if let e = entries[nb.id], e.record == nb { next[nb.id] = e; continue }
            next[nb.id] = Entry(record: nb, tasks: Tasks.items(in: [nb]), review: nb.pages.contains { AppModel.needsReview($0) },
                                text: ([nb.title] + nb.pages.map(\.text)).joined(separator: "\n").lowercased() as NSString)
        }
        entries = next
        return Summary(tasks: notebooks.flatMap { next[$0.id]?.tasks ?? [] },
                       review: Set(next.filter { $0.value.review }.keys))
    }

    func notebooks(containing query: String) -> Set<String> {
        Set(entries.filter { $0.value.text.range(of: query, options: .literal).location != NSNotFound }.keys)
    }
}
