import AppKit
import CoreSpotlight
import KSSCore
import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) var model
    @Environment(\.openWindow) private var openWindow
    @State private var columns = NavigationSplitViewVisibility.all
    /// Too narrow for sidebar, list, text and original side by side.
    @State private var narrow = false
    /// The sidebar made room for the original and comes back with it gone.
    @State private var madeRoom = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } content: {
            Group {
                switch model.sidebar {
                case .tasks: TaskListView()
                case .sendToKindle: SendHistoryView(stk: model.sendToKindle)
                case .kindleLibrary: KindleLibraryListView(lib: model.kindleLibrary)
                case .learning: LearningCategoryList()
                case .sermons: SermonListView(service: model.sermons)
                case .readingList: ReadingListView(service: model.readingList)
                default: NotebookListView()
                }
            }
            .navigationSplitViewColumnWidth(min: 270, ideal: 320, max: 440)
        } detail: {
            DetailRoot()
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 1160 } action: { narrow = $0; makeRoom() }
        .onChange(of: model.showInspector) { makeRoom() }
        .onChange(of: model.sidebar) { makeRoom() }
        .searchable(text: $model.search, placement: .sidebar, prompt: Text(L("Suchen")))
        .overlay { ToastOverlay() }
        .overlay { QuickOpenOverlay() }
        .modifier(LibraryActionsModifier())
        .toolbar {
            ToolbarItem(placement: .primaryAction) { SyncButton() }
        }
        .sheet(isPresented: Binding(get: { model.auth.showLogin }, set: { model.auth.showLogin = $0 })) {
            AmazonLoginView().environment(model)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openDiagnosticsWindow)) { _ in
            openWindow(id: "diagnostics")
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
                model.open(notebookID: id, page: nil)
            }
        }
    }

    /// In a narrow window the original would squeeze the text to nothing: the sidebar steps aside,
    /// and returns when there is room again.
    private func makeRoom() {
        let needed = narrow && model.showInspector && model.showsReader
        if needed, columns == .all, !madeRoom {
            madeRoom = true
            columns = .doubleColumn
        } else if !needed, madeRoom {
            madeRoom = false
            if columns == .doubleColumn { columns = .all }
        }
    }
}

struct SyncButton: View {
    @Environment(AppModel.self) var model

    var body: some View {
        Button {
            model.syncNow(reason: L("manuell"))
        } label: {
            // no symbol effect here: a toolbar item renders its image again on every layout pass, and an
            // animated symbol in it took part in the layout loop of the 1.5.0 stress test
            if model.isSyncing {
                ProgressView().controlSize(.small).frame(width: 18)
            } else {
                Label(L("Synchronisieren"), systemImage: "arrow.triangle.2.circlepath")
            }
        }
        .help(L("Jetzt synchronisieren (⌘R)"))
        .disabled(model.isSyncing)
        .onChange(of: model.isSyncing) { was, now in
            // only when something happened – the every-few-minutes "all up to date" stays quiet
            if was && !now && model.lastError == nil && model.lastSyncResult != L("Alles aktuell") {
                model.toast(model.lastSyncResult, symbol: "checkmark.circle.fill")
            }
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(AppModel.self) var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebar) {
            Section(L("Bibliothek")) {
                row(.all, count: model.notebooks.count)
                row(.recent, count: nil)
                row(.tasks, count: model.openTaskCount)
                row(.review, count: model.reviewCount)
                row(.learning, count: nil)
            }
            Section("Kindle") {
                row(.sendToKindle, count: model.sendToKindle.jobs.filter { $0.state != .sent }.count)
                    .dropDestination(for: URL.self) { urls, _ in model.sendToKindle(urls); return true }
                    .help(L("Dateien hierher ziehen, um sie an den Kindle zu senden"))
                row(.kindleLibrary, count: nil)
                row(.readingList, count: nil)
                    .dropDestination(for: URL.self) { urls, _ in
                        let web = urls.filter { !$0.isFileURL }
                        web.forEach { model.readOnScribe($0.absoluteString) }
                        return !web.isEmpty
                    }
                    .help(L("Links hierher ziehen, um die Webseite auf dem Scribe zu lesen"))
            }
            if model.sermons.source != .notFound || !model.sermons.state.records.isEmpty {
                Section("Logos") {
                    row(.sermons, count: model.sermons.badgeCount)
                        .help(L("Predigten aus Logos auf dem Scribe – mit deinen Notizen zurück"))
                }
            }
            if !model.folders.isEmpty {
                Section(L("Ordner")) {
                    ForEach(model.folders, id: \.self) { path in
                        let depth = path.components(separatedBy: "/").count - 1
                        row(.folder(path), count: model.folderCounts[path])
                            .padding(.leading, CGFloat(depth) * 12)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { SidebarStatus() }
    }

    private func row(_ item: SidebarItem, count: Int?) -> some View {
        Label(item.title, systemImage: item.symbol)
            .badge(count ?? 0)
            .tag(item)
    }
}

/// Bottom of the sidebar: what the app is doing, and anything that needs the user.
struct SidebarStatus: View {
    @Environment(AppModel.self) var model
    @State private var showPanel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.attention) { AttentionCard(item: $0) }
            Button { showPanel.toggle() } label: {
                HStack(spacing: 8) {
                    ZStack {
                        if model.isSyncing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: model.attention.isEmpty ? "checkmark.circle" : "exclamationmark.circle")
                                .foregroundStyle(model.attention.isEmpty ? Theme.accent : Theme.warm)
                        }
                    }
                    .frame(width: 18)
                    VStack(alignment: .leading, spacing: 3) {
                        TimelineView(.periodic(from: .now, by: 30)) { _ in   // keeps "5 min ago" current
                            Text(model.statusLine).font(.callout).lineLimit(1).truncationMode(.middle)
                        }
                        if let f = model.progressFraction, model.isSyncing {
                            ProgressView(value: f).progressViewStyle(.linear).controlSize(.mini)
                        } else if model.modelLoaded {
                            Text(L("KI-Modell aktiv")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.caption2).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.6)))
            .popover(isPresented: $showPanel, arrowEdge: .top) { ActivityPanel().environment(model) }
        }
        .padding(10)
        // the list scrolls underneath: never let its rows show through the cards
        .background(alignment: .top) {
            Rectangle().fill(.regularMaterial).overlay(alignment: .top) { Divider() }
        }
        .animation(.snappy, value: model.attention)
    }
}

struct AttentionCard: View {
    @Environment(AppModel.self) var model
    @Environment(\.openWindow) private var openWindow
    let item: Attention

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(title).font(.callout.weight(.semibold))
            } icon: {
                Image(systemName: icon).foregroundStyle(Theme.warm)
            }
            // No fixedSize here: the split view measures the sidebar at a tiny width, and a
            // vertically fixed text then reports a huge minimum height for the whole window.
            Text(message).font(.caption).foregroundStyle(.secondary)
                .lineLimit(4)
            Button(action: act) { Text(actionTitle).frame(maxWidth: .infinity) }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.warm.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.warm.opacity(0.25), lineWidth: 0.5))
    }

    private var icon: String {
        switch item {
        case .signIn: return "person.crop.circle.badge.exclamationmark"
        case .modelMissing: return "cpu"
        case .error: return "exclamationmark.triangle"
        }
    }
    private var title: String {
        switch item {
        case .signIn: return L("Amazon-Anmeldung nötig")
        case .modelMissing: return L("KI-Modell fehlt")
        case .error: return L("Letzter Abgleich mit Fehler")
        }
    }
    private var message: String {
        switch item {
        case .signIn(let why): return why
        case .modelMissing: return L("Für die Texterkennung wird das Modell einmalig geladen (ca. %ld GB).",
                                     Int(ModelCatalog.info(model.settings.modelID).approxGB.rounded()))
        case .error(let e): return e
        }
    }
    private var actionTitle: String {
        switch item {
        case .signIn: return L("Anmelden …")
        case .modelMissing: return L("Modell laden")
        case .error: return L("Details")
        }
    }
    private func act() {
        switch item {
        case .signIn: model.auth.showLogin = true
        case .modelMissing: model.models.download(ModelCatalog.info(model.settings.modelID))
        case .error: openWindow(id: "diagnostics")
        }
    }
}

/// Popover with everything that is going on right now.
struct ActivityPanel: View {
    @Environment(AppModel.self) var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("Aktivität")).font(.headline)
                Spacer()
                Button(L("Diagnose")) { openWindow(id: "diagnostics") }.controlSize(.small)
            }
            if model.isSyncing {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.activityLine ?? L("Synchronisiere …")).font(.callout)
                    if let f = model.progressFraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                    LiveSnippet(live: model.live)
                    Button(L("Abbrechen")) { model.cancelSync() }.controlSize(.small)
                }
            } else {
                Text(model.lastSyncResult.isEmpty ? model.statusLine : model.lastSyncResult).font(.callout)
            }
            if let downloading = model.models.downloading {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Lade %@", ModelCatalog.info(downloading).title)).font(.callout)
                    ProgressView(value: model.models.progress)
                    Text(model.models.progressText).font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            InfoRow(label: L("Nächster Abgleich"), value: model.nextScheduledSync.map {
                $0.formatted(.dateTime.hour().minute().locale(Loc.locale))
            } ?? "–")
            InfoRow(label: L("Strom"), value: model.power.state.description
                    + (model.power.holdingAwake ? " · " + L("hält wach") : ""))
            InfoRow(label: L("KI-Modell"), value: model.modelLoaded ? L("geladen") : L("nicht im Speicher"))
            Divider()
            Button {
                model.syncNow(reason: L("Aktivität"))
            } label: {
                Label(L("Jetzt synchronisieren"), systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(Theme.accent)
            .disabled(model.isSyncing)
        }
        .padding(16)
        .frame(width: 340)
    }
}

private struct LiveSnippet: View {
    let live: LivePreview
    var body: some View {
        if let v = live.value, !v.text.isEmpty {
            Text(v.text.suffix(220))
                .font(.caption).foregroundStyle(.secondary).lineLimit(4)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
        }
    }
}

// MARK: - Notebook list

struct NotebookListView: View {
    @Environment(AppModel.self) var model

    var body: some View {
        @Bindable var model = model
        let list = model.listedNotebooks
        NotebookTable(notebooks: list, selection: $model.selectedNotebookID)
        .ignoresSafeArea(.container, edges: .top)   // rows slide under the toolbar
        .navigationTitle((model.sidebar ?? .all).title)
        .navigationSubtitle(L("%ld Notizbücher", list.count))
        .overlay {
            if list.isEmpty && model.libraryLoaded {
                ContentUnavailableView(model.search.isEmpty ? L("Keine Notizbücher") : L("Keine Treffer"),
                                       systemImage: model.search.isEmpty ? "book.closed" : "magnifyingglass",
                                       description: Text(model.search.isEmpty
                                                         ? L("Sobald der Scribe synchronisiert hat, erscheinen sie hier.")
                                                         : L("Für „%@“ wurde nichts gefunden.", model.search)))
            }
        }
    }
}

/// The first lines of a notebook for the list, remembered per text.
enum Snippets {
    private static let cache: NSCache<NSString, NSString> = { let c = NSCache<NSString, NSString>(); c.countLimit = 2000; return c }()

    static func of(_ nb: NotebookRecord) -> String {
        guard let text = nb.pages.first(where: { !$0.text.isEmpty })?.text else { return "" }
        let key = (nb.title + "\u{1F}" + text) as NSString
        if let hit = cache.object(forKey: key) { return hit as String }
        var found: [String] = []
        for raw in text.split(separator: "\n") {
            let l = raw.replacingOccurrences(of: #"^\s*(#+|[-*•]\s+(\[[ xX]\]\s+)?|\d+[.)]\s+|>)\s*"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "**", with: "")
            if l.isEmpty || l.hasPrefix("[[") || l == nb.title { continue }
            found.append(l)
            if found.count == 2 { break }
        }
        let snippet = found.joined(separator: " · ")
        cache.setObject(snippet as NSString, forKey: key)
        return snippet
    }
}

/// Shared actions for context menus and the share toolbar menu.
struct NotebookActions: View {
    @Environment(AppModel.self) var model
    let notebook: NotebookRecord

    var body: some View {
        Button(L("Text kopieren")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(AppModel.markdown(notebook), forType: .string)
        }
        Button(L("Als Markdown exportieren …")) { model.exportMarkdown(notebook) }
        Divider()
        Button(L("In Notizen öffnen")) { model.openInNotes(notebook) }
            .disabled(notebook.noteID == nil)
    }
}

// MARK: - Tasks

struct TaskListView: View {
    @Environment(AppModel.self) var model
    @AppStorage("showDoneTasks") private var showDone = false

    var body: some View {
        let items = model.taskItems.filter { showDone || !$0.done }
        let groups = Dictionary(grouping: items, by: \.notebookID)
        TaskTable(rows: model.notebooks.flatMap { nb -> [TaskTable.Row] in
            guard let tasks = groups[nb.id] else { return [] }
            return [.notebook(id: nb.id, title: nb.title)] + tasks.map { .task($0) }
        })
        .ignoresSafeArea(.container, edges: .top)
        .navigationTitle(L("Aufgaben"))
        .navigationSubtitle(L("%ld offen", model.openTaskCount))
        .toolbar {
            ToolbarItem {
                Toggle(isOn: $showDone) { Label(L("Erledigte zeigen"), systemImage: "checkmark.circle") }
                    .help(L("Erledigte Aufgaben zeigen"))
            }
        }
        .overlay {
            if items.isEmpty {
                ContentUnavailableView(L("Keine offenen Aufgaben"), systemImage: "checklist",
                                       description: Text(L("Checkboxen aus deinen Notizbüchern („☐ …“) erscheinen hier.")))
            }
        }
    }
}

// MARK: - Detail

struct DetailRoot: View {
    @Environment(AppModel.self) var model

    private var needsSetup: Bool {
        if case .needsLogin = model.auth.state, model.notebooks.isEmpty { return true }
        return model.notebooks.isEmpty && !model.models.hasModel(model.settings.modelID)
    }

    /// The notebook to read, if that is what the section shows.
    private var reading: NotebookRecord? {
        guard model.libraryLoaded, model.showsReader, !needsSetup, !model.notebooks.isEmpty else { return nil }
        return model.notebook(model.selectedNotebookID)
    }

    var body: some View {
        ReaderView(notebook: reading) { other }
    }

    @ViewBuilder private var other: some View {
        if !model.libraryLoaded {
            Color.clear   // for a moment at launch
        } else {
            switch model.sidebar {
            case .sendToKindle: SendToKindleView(stk: model.sendToKindle)
            case .kindleLibrary: KindleLibraryDetailView(lib: model.kindleLibrary)
            case .learning: LearningDetailView()
            case .sermons: SermonDetailView(service: model.sermons)
            case .readingList: ReadingDetailView(service: model.readingList)
            default:
                if needsSetup || model.notebooks.isEmpty {
                    OnboardingView()
                } else {
                    ContentUnavailableView(L("Kein Notizbuch ausgewählt"), systemImage: "book.closed",
                                           description: Text(L("Wähle ein Notizbuch aus der Liste.")))
                }
            }
        }
    }
}
