import AppKit
import KSSCore
import PDFKit
import SwiftUI

// MARK: - middle column

struct SermonListView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var service: SermonService

    private var filtered: [Sermon] {
        let q = model.search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return service.sermons }
        return service.sermons.filter {
            $0.title.lowercased().contains(q) || ($0.series ?? "").lowercased().contains(q)
                || $0.blocks.contains { $0.plainText.lowercased().contains(q) }
        }
    }

    var body: some View {
        let onScribe = Set(service.selection.map(\.id))
        let list = filtered
        List(selection: $model.selectedSermonID) {
            let top = list.filter { onScribe.contains($0.id) }
            if !top.isEmpty {
                Section(L("Auf dem Scribe")) { ForEach(top) { row($0) } }
            }
            let rest = list.filter { !onScribe.contains($0.id) }
            if !rest.isEmpty {
                Section(L("Weitere Predigten")) { ForEach(rest) { row($0) } }
            }
        }
        .listStyle(.inset)
        .safeAreaInset(edge: .top, spacing: 0) { SermonBanner(service: service) }
        .overlay { overlay }
        .navigationTitle(L("Predigten"))
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem {
                Button { service.refresh(force: true) } label: { Label(L("Neu einlesen"), systemImage: "arrow.clockwise") }
                    .help(L("Predigten aus Logos neu einlesen"))
            }
            ToolbarItem {
                Button { model.showSermonSettings = true } label: { Label(L("Einstellungen"), systemImage: "gearshape") }
                    .help(L("Einstellungen für Predigten auf dem Scribe"))
            }
        }
        .sheet(isPresented: $model.showSermonSettings) { SermonSettingsView(service: service).environmentObject(model) }
        .onAppear { service.refresh() }
    }

    private var subtitle: String {
        switch service.source {
        case .ok: return L("aus Logos")
        case .searching: return ""
        case .notFound: return L("Logos nicht gefunden")
        case .failed: return L("Fehler")
        }
    }

    private func row(_ s: Sermon) -> some View {
        let st = service.status(s)
        let mode = service.state.records[s.id]?.mode ?? .auto
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(s.title).font(.body.weight(.medium)).lineLimit(1)
                if mode == .always { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                Spacer(minLength: 4)
                let n = service.newNoteCount(s)
                if n > 0 { Pill(text: n == 1 ? L("1 neue Notiz") : L("%ld neue Notizen", n), systemImage: "pencil.and.scribble", tint: Theme.accent) }
            }
            Text([s.series, s.modified.map { L("bearbeitet %@", SermonService.short($0)) }].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Label(st.text, systemImage: st.symbol).font(.caption).foregroundStyle(st.tint).lineLimit(1)
        }
        .padding(.vertical, 3)
        .tag(s.id)
        .contextMenu {
            Button(L("Jetzt an den Scribe senden")) { Task { await service.send(s, force: true) } }
            Divider()
            Picker(L("Auf dem Scribe"), selection: Binding(get: { mode }, set: { service.setMode(s.id, $0) })) {
                Text(L("Automatisch (wenn unter den letzten %ld)", service.settings.recentCount)).tag(SermonRecord.Mode.auto)
                Text(L("Immer")).tag(SermonRecord.Mode.always)
                Text(L("Nie")).tag(SermonRecord.Mode.never)
            }
        }
    }

    @ViewBuilder private var overlay: some View {
        switch service.source {
        case .notFound:
            ContentUnavailableView {
                Label(L("Logos nicht gefunden"), systemImage: "book.closed")
            } description: {
                Text(L("Scribe Sync sucht die Predigten im Datenordner von Logos. Läuft Logos auf diesem Mac, wähle den Ordner in den Einstellungen."))
            } actions: {
                Button(L("Einstellungen …")) { model.showSermonSettings = true }
            }
        case .failed(let e):
            ContentUnavailableView(L("Predigten nicht gelesen"), systemImage: "exclamationmark.triangle", description: Text(e))
        default:
            if service.sermons.isEmpty, case .ok = service.source {
                ContentUnavailableView(L("Noch keine Predigten"), systemImage: "book.pages",
                                       description: Text(L("Lege im Predigteditor von Logos eine Predigt an.")))
            }
        }
    }
}

/// First send to confirm, missing setup, cleanup waiting for the Kindle library.
struct SermonBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var service: SermonService

    var body: some View {
        VStack(spacing: 8) {
            if !service.pendingConfirmation.isEmpty {
                card(symbol: "paperplane", tint: Theme.accent,
                     title: service.pendingConfirmation.count == 1 ? L("1 Predigt bereit für den Scribe")
                        : L("%ld Predigten bereit für den Scribe", service.pendingConfirmation.count),
                     text: L("Ab jetzt hält Scribe Sync deine zuletzt bearbeiteten Predigten auf dem Scribe aktuell. Einmal bestätigen:"),
                     action: L("Senden starten")) { service.confirmFirstSend() }
            }
            if let hint = model.sendToKindle.readinessHint, service.isAvailable {
                card(symbol: "exclamationmark.circle", tint: Theme.warm, title: L("„An Kindle senden“ einrichten"), text: hint,
                     action: L("Einrichten …")) { model.sidebar = .sendToKindle }
            }
            if service.cleanupBlocked {
                card(symbol: "books.vertical", tint: Theme.warm, title: L("Ältere Fassungen bleiben vorerst"),
                     text: L("Zum Ersetzen braucht Scribe Sync Zugriff auf deine Kindle-Bibliothek."),
                     action: L("Verbinden …")) { model.sidebar = .kindleLibrary }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, service.pendingConfirmation.isEmpty && !service.cleanupBlocked
                 && (model.sendToKindle.readinessHint == nil || !service.isAvailable) ? 0 : 8)
        .background(.bar)
    }

    private func card(symbol: String, tint: Color, title: String, text: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint).font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold))
                Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                Button(action, action: perform).controlSize(.small).buttonStyle(.borderedProminent).tint(tint)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(tint.opacity(0.10)))
    }
}

// MARK: - detail

struct SermonDetailView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var service: SermonService
    @AppStorage("sermonDetailTab") private var tab = "overview"

    var body: some View {
        if let s = service.sermons.first(where: { $0.id == model.selectedSermonID }) {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    Text(L("Übersicht")).tag("overview")
                    Text(L("Vorschau")).tag("preview")
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 260).padding(.vertical, 8)
                Divider()
                if tab == "preview" {
                    SermonPreview(service: service, sermon: s).id(s.id + (service.state.records[s.id]?.seenHash ?? ""))
                } else {
                    SermonOverview(service: service, sermon: s)
                }
            }
            .background(Theme.paper)
            .navigationTitle(s.title)
        } else {
            ContentUnavailableView(L("Keine Predigt ausgewählt"), systemImage: "book.pages",
                                   description: Text(L("Wähle eine Predigt aus der Liste.")))
        }
    }
}

struct SermonOverview: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var service: SermonService
    let sermon: Sermon

    var body: some View {
        let record = service.state.records[sermon.id] ?? SermonRecord()
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                statusCard(record)
                notesCard(record)
                versionsCard(record)
            }
            .padding(28)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let series = sermon.series {
                Text(series + (sermon.seriesNumber.map { " · " + L("Teil %ld", $0) } ?? ""))
                    .font(.caption.weight(.semibold)).textCase(.uppercase).foregroundStyle(.secondary)
            }
            Text(sermon.title).font(.system(size: 26, weight: .bold))
            HStack(spacing: 12) {
                if let m = sermon.modified { Label(L("bearbeitet %@", SermonService.short(m)), systemImage: "pencil") }
                ForEach(Array(sermon.occasions.prefix(2).enumerated()), id: \.offset) { _, o in
                    Label([o.date.map { $0.formatted(date: .abbreviated, time: .omitted) }, o.venue].compactMap { $0 }.joined(separator: " · "),
                          systemImage: "calendar")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func statusCard(_ record: SermonRecord) -> some View {
        let st = service.status(sermon)
        return Surface(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Label(st.text, systemImage: st.symbol).foregroundStyle(st.tint).font(.callout.weight(.semibold))
                HStack(spacing: 10) {
                    Button {
                        Task { await service.send(sermon, force: true) }
                    } label: { Label(L("Jetzt an den Scribe senden"), systemImage: "paperplane") }
                        .disabled(service.rendering.contains(sermon.id))
                    Picker(L("Auf dem Scribe"), selection: Binding(get: { record.mode }, set: { service.setMode(sermon.id, $0) })) {
                        Text(L("Automatisch")).tag(SermonRecord.Mode.auto)
                        Text(L("Immer")).tag(SermonRecord.Mode.always)
                        Text(L("Nie")).tag(SermonRecord.Mode.never)
                    }
                    .fixedSize()
                }
                Text(explanation(record.mode)).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
        }
    }

    private func explanation(_ mode: SermonRecord.Mode) -> String {
        switch mode {
        case .auto: return L("Solange sie zu deinen %ld zuletzt bearbeiteten Predigten gehört, kommt jede Änderung %ld Minuten nach deiner letzten Bearbeitung auf den Scribe.", service.settings.recentCount, service.settings.quietMinutes)
        case .always: return L("Bleibt immer auf dem Scribe aktuell, auch wenn du länger nicht daran arbeitest.")
        case .never: return L("Wird nicht automatisch gesendet. „Jetzt senden“ geht trotzdem.")
        }
    }

    private func notesCard(_ record: SermonRecord) -> some View {
        let nb = service.notebook(for: sermon)
        let pages = service.notes(for: sermon)
        return Surface(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(L("Notizen vom Scribe"), systemImage: "pencil.and.scribble").font(.headline)
                    Spacer()
                    Menu {
                        Button(L("Automatisch nach Titel zuordnen")) { service.unlinkToAutomatic(sermon) }
                        Divider()
                        ForEach(model.notebooks) { n in
                            Button(n.title) { service.link(sermon, notebookID: n.id) }
                        }
                        Divider()
                        Button(L("Kein Notizbuch")) { service.link(sermon, notebookID: nil) }
                    } label: { Text(nb?.title ?? L("Notizbuch wählen")) }
                        .fixedSize()
                }
                if let nb {
                    Text(record.notebookID == nil ? L("Gefunden: Notizbuch „%@“ (gleicher Titel).", nb.title)
                         : L("Notizbuch „%@“, von dir zugeordnet.", nb.title))
                        .font(.caption).foregroundStyle(.secondary)
                    if pages.isEmpty {
                        Text(L("Noch keine erkannten Notizen darin.")).font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(pages) { p in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(L("Seite %ld", p.page.index + 1)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    if p.isNew { Pill(text: L("neu"), systemImage: nil, tint: Theme.accent) }
                                }
                                Text(p.text).font(.callout).textSelection(.enabled).lineLimit(12)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
                        }
                        HStack(spacing: 8) {
                            let newCount = pages.filter(\.isNew).count
                            Button(newCount > 0 ? L("Neue Notizen kopieren") : L("Alle Notizen kopieren")) {
                                service.copyNotes(sermon, onlyNew: newCount > 0)
                            }
                            .help(L("In die Zwischenablage – dann im Predigteditor von Logos einfügen"))
                            Button(L("Als übernommen markieren")) { service.markIntegrated(sermon) }
                                .disabled(newCount == 0)
                            Button(L("Notizbuch öffnen")) { model.open(notebookID: nb.id, page: nil) }
                                .buttonStyle(.link)
                        }
                    }
                } else {
                    Text(service.settings.workflow == .notebook
                         ? L("Lege auf dem Scribe ein Notizbuch mit dem Namen der Predigt an, zum Beispiel „%@“ – Scribe Sync findet es nach dem nächsten Abgleich von selbst. Oder wähle oben ein vorhandenes.", sermon.title)
                         : L("Du schreibst direkt auf das PDF. Deine Handschrift bleibt auf dem Kindle; über „Teilen“ auf dem Scribe kannst du das beschriebene PDF per E-Mail exportieren."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func versionsCard(_ record: SermonRecord) -> some View {
        Surface(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Label(L("Fassungen auf dem Kindle"), systemImage: "clock.arrow.circlepath").font(.headline)
                if record.versions.isEmpty {
                    Text(L("Noch keine gesendet.")).font(.callout).foregroundStyle(.secondary)
                }
                ForEach(record.versions.reversed()) { v in
                    HStack(spacing: 8) {
                        Image(systemName: icon(v.state)).foregroundStyle(v.state == .failed ? Theme.warm : .secondary)
                        Text(v.kindleTitle).font(.callout).lineLimit(1)
                        Spacer()
                        Text(label(v)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(service.settings.workflow == .notebook
                     ? L("Ältere Fassungen entfernt Scribe Sync vom Kindle, sobald die neue angekommen ist – deine Notizen liegen ja im Notizbuch.")
                     : L("Alle Fassungen bleiben auf dem Kindle, weil deine Handschrift darauf steht. Nicht mehr benötigte löschst du in der Kindle-Bibliothek."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func icon(_ s: SentVersion.State) -> String {
        switch s {
        case .sending: return "paperplane"
        case .sent: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle"
        case .removed: return "trash"
        }
    }

    private func label(_ v: SentVersion) -> String {
        switch v.state {
        case .sending: return L("wird gesendet")
        case .sent: return L("auf dem Kindle")
        case .failed: return v.error ?? L("fehlgeschlagen")
        case .removed: return L("ersetzt")
        }
    }
}

/// The PDF exactly as it goes to the Scribe.
struct SermonPreview: View {
    @ObservedObject var service: SermonService
    let sermon: Sermon
    @State private var url: URL?
    @State private var failed = false

    var body: some View {
        Group {
            if let url {
                VStack(spacing: 0) {
                    PDFKitView(url: url)
                    HStack {
                        Text(L("So sieht die Predigt auf dem Scribe aus.")).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("Im Finder zeigen")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Button(L("In Vorschau öffnen")) { NSWorkspace.shared.open(url) }
                    }
                    .controlSize(.small)
                    .padding(10)
                }
            } else if failed {
                ContentUnavailableView(L("Vorschau nicht möglich"), systemImage: "exclamationmark.triangle",
                                       description: Text(service.lastError ?? ""))
            } else {
                ProgressView(L("PDF wird erstellt …"))
            }
        }
        .task {
            url = await service.preview(sermon)
            failed = url == nil
        }
    }
}

struct PDFKitView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.backgroundColor = .underPageBackgroundColor
        v.document = PDFDocument(url: url)
        return v
    }
    func updateNSView(_ v: PDFView, context: Context) {
        if v.document?.documentURL != url { v.document = PDFDocument(url: url) }
    }
}

// MARK: - settings

struct SermonSettingsView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var service: SermonService
    @Environment(\.dismiss) private var dismiss

    private func binding<T>(_ key: WritableKeyPath<SermonSyncSettings, T>) -> Binding<T> {
        Binding(get: { service.settings[keyPath: key] }, set: { v in service.update { $0.settings[keyPath: key] = v } })
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(L("Predigten auf dem Scribe aktuell halten"), isOn: binding(\.enabled))
                    Stepper(value: binding(\.recentCount), in: 0...10) {
                        Text(L("Die %ld zuletzt bearbeiteten Predigten", service.settings.recentCount))
                    }
                    Picker(L("Senden, wenn ich nicht mehr daran schreibe seit"), selection: binding(\.quietMinutes)) {
                        ForEach([5, 10, 15, 30, 60], id: \.self) { Text(L("%ld Minuten", $0)).tag($0) }
                    }
                } footer: {
                    Text(L("Predigten auf „Immer“ kommen zusätzlich dazu. Was aus dieser Auswahl fällt, bleibt auf dem Kindle, wird aber nicht mehr aktualisiert."))
                }
                Section(L("Deine Notizen")) {
                    Picker(L("Notizen"), selection: binding(\.workflow)) {
                        Text(L("In einem eigenen Notizbuch (empfohlen)")).tag(SermonSyncSettings.Workflow.notebook)
                        Text(L("Direkt auf dem PDF")).tag(SermonSyncSettings.Workflow.onPDF)
                    }
                    .pickerStyle(.radioGroup)
                    Text(service.settings.workflow == .notebook
                         ? L("Das PDF ist eine saubere Lesekopie und wird bei Änderungen ersetzt. Deine Handschrift liegt sicher im Notizbuch; Scribe Sync erkennt sie und zeigt sie neben der Predigt.")
                         : L("Jede Fassung bleibt auf dem Kindle, damit nichts von deiner Handschrift verloren geht. Zurück auf den Mac kommt sie nur über „Teilen“ auf dem Scribe."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Section(L("Gestaltung")) {
                    Picker(L("Notizrand"), selection: binding(\.layout.margin)) {
                        Text(L("Keiner")).tag(SermonLayout.Margin.none)
                        Text(L("Schmal")).tag(SermonLayout.Margin.narrow)
                        Text(L("Breit, mit Linien")).tag(SermonLayout.Margin.wide)
                    }
                    Toggle(L("Platz für Notizen nach jedem Hauptteil"), isOn: binding(\.layout.noteSpace))
                    Toggle(L("Abschnitte nummerieren (1, 1.1 …)"), isOn: binding(\.layout.numberSections))
                    Picker(L("Schriftgröße"), selection: binding(\.layout.fontSize)) {
                        ForEach([10.0, 11.0, 12.0, 13.0, 14.0], id: \.self) { Text(L("%ld pt", Int($0))).tag($0) }
                    }
                }
                Section(L("Logos")) {
                    LabeledContent(L("Datenordner")) {
                        Text(service.settings.logosFolder ?? L("automatisch")).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    HStack {
                        Button(L("Ordner wählen …")) { choose() }
                        if service.settings.logosFolder != nil {
                            Button(L("Automatisch suchen")) { service.update { $0.settings.logosFolder = nil }; service.refresh(force: true) }
                        }
                    }
                    Text(L("Scribe Sync liest die Predigten nur – in Logos wird nie etwas verändert."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(L("Fertig")) { dismiss(); service.refresh(force: true) }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 520, height: 640)
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.directoryURL = LogosSermons.defaultRoots().first
        p.message = L("Den Ordner „Logos4“ (oder „Verbum“) in „Library/Application Support“ wählen")
        guard p.runModal() == .OK, let url = p.url else { return }
        service.update { $0.settings.logosFolder = url.path }
        service.refresh(force: true)
    }
}
