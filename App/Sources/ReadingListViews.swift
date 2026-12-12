import AppKit
import KSSCore
import SwiftUI

/// The reading list: web pages on the Scribe, newest first, with an address field on top.
struct ReadingListView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var service: ReadingListService
    @State private var dropping = false

    private var filtered: [ReadingItem] {
        let q = model.search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return service.items }
        return service.items.filter { $0.title.lowercased().contains(q) || $0.site.lowercased().contains(q) || $0.url.lowercased().contains(q) }
    }

    var body: some View {
        let list = filtered
        List(selection: $service.selectedID) {
            let current = list.filter { $0.state != .removed }
            if !current.isEmpty {
                Section(L("Auf dem Scribe")) { ForEach(current) { ReadingRow(item: $0, keepDays: service.settings.keepDays).tag($0.id) } }
            }
            let gone = list.filter { $0.state == .removed }
            if !gone.isEmpty {
                Section(L("Aufgeräumt")) { ForEach(gone) { ReadingRow(item: $0, keepDays: service.settings.keepDays).tag($0.id) } }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let item = service.items.first(where: { $0.id == id }) { ReadingItemMenu(service: service, item: item) }
        } primaryAction: { ids in
            if let id = ids.first, let item = service.items.first(where: { $0.id == id }), let url = URL(string: item.url) {
                NSWorkspace.shared.open(url)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { AddressBar(service: service) }
        .overlay {
            if service.items.isEmpty {
                ContentUnavailableView {
                    Label(L("Webseiten auf dem Scribe lesen"), systemImage: "eyeglasses")
                } description: {
                    Text(L("Link oben einfügen, hierher ziehen – oder im Browser das Lesezeichen „Auf dem Scribe lesen“ antippen. Scribe Sync holt den Artikel ohne Werbung und Menüs und schickt ihn als ruhiges PDF ohne Rand an deinen Scribe."))
                }
            }
        }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Theme.accent.opacity(0.06))
                    .padding(8)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let web = urls.filter { !$0.isFileURL }
            web.forEach { service.add($0.absoluteString) }
            return !web.isEmpty
        } isTargeted: { t in withAnimation(.easeOut(duration: 0.15)) { dropping = t } }
        .navigationTitle(L("Leseliste"))
        .navigationSubtitle(subtitle)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: service.items.map(\.id))
    }

    private var subtitle: String {
        let n = service.items.filter { $0.state == .sent }.count
        return n == 1 ? L("1 Seite auf dem Scribe") : L("%ld Seiten auf dem Scribe", n)
    }
}

/// Paste a link, or take the one on the clipboard.
struct AddressBar: View {
    @ObservedObject var service: ReadingListService
    @State private var text = ""
    @State private var clipboard: URL?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "link").foregroundStyle(.secondary)
                TextField(L("Webadresse einfügen …"), text: $text)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit(send)
                    // the column decides the width, never the field: a focused field reports a width of its
                    // own, and in 1.5.0 the list column asked for 518 px (its maximum is 440) – SwiftUI then
                    // widened the window by 44 px each layout pass until AppKit gave up
                    .frame(minWidth: 40, maxWidth: .infinity)
                Button(action: send) { Image(systemName: "paperplane.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(text.isEmpty ? Color.secondary : Theme.accent)
                    .disabled(ReadingPlan.webURL(in: text) == nil)
                    .help(L("Auf dem Scribe lesen"))
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(focused ? Theme.accent.opacity(0.7) : Theme.hairline, lineWidth: focused ? 1.5 : 0.5))
            if let clipboard, text.isEmpty {
                Button {
                    service.add(clipboard.absoluteString)
                    self.clipboard = nil
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.clipboard")
                        Text(L("Aus der Zwischenablage: %@", ReadingPlan.site(of: clipboard) + clipboard.path.prefix(28)))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text(L("Senden")).fontWeight(.semibold).foregroundStyle(Theme.accent)
                    }
                    .font(.caption)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Theme.accent.opacity(0.09)))
                }
                .buttonStyle(.plain)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let err = service.lastError {
                Label(err, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warm)
                    .lineLimit(2)
            }
        }
        .padding(10)
        .background(.bar)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: clipboard)
        .onAppear(perform: checkClipboard)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in checkClipboard() }
    }

    private func send() {
        guard service.add(text) else { return }
        text = ""
    }

    /// A link that was copied and isn't on the list yet.
    private func checkClipboard() {
        guard let s = NSPasteboard.general.string(forType: .string), s.count < 2000,
              let url = ReadingPlan.webURL(in: s), s.contains("://"),
              !service.state.items.contains(where: { $0.url == url.absoluteString }) else { clipboard = nil; return }
        clipboard = url
    }
}

struct ReadingRow: View {
    let item: ReadingItem
    let keepDays: Int

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.accent.opacity(0.10)).frame(width: 30, height: 38)
                Text(String(item.site.prefix(1)).uppercased()).font(.system(size: 15, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.accent)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title.isEmpty ? item.site : item.title).font(.body.weight(.medium)).lineLimit(2)
                HStack(spacing: 6) {
                    Text(item.site)
                    if let w = item.words { Text("·"); Text(L("%ld Min.", max(1, w / 220))) }
                }
                .font(.caption).foregroundStyle(.secondary)
                status
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder private var status: some View {
        switch item.state {
        case .fetching:
            HStack(spacing: 5) { ProgressView().controlSize(.mini); Text(L("Artikel wird geholt …")) }
                .font(.caption).foregroundStyle(.secondary)
        case .sending:
            HStack(spacing: 5) { ProgressView().controlSize(.mini); Text(L("Geht an den Scribe …")) }
                .font(.caption).foregroundStyle(.secondary)
        case .sent:
            if item.pinned {
                Pill(text: L("Behalten"), systemImage: "pin", tint: Theme.accent)
            } else if let at = item.cleanupDate(keepDays: keepDays) {
                Pill(text: L("räumt auf am %@", at.formatted(.dateTime.day().month(.abbreviated))), systemImage: "clock.arrow.circlepath",
                     tint: at < Date().addingTimeInterval(2 * 86_400) ? Theme.warm : .secondary)
            } else {
                Pill(text: L("auf dem Scribe"), systemImage: "checkmark", tint: Theme.accent)
            }
        case .removed:
            Text(L("vom Kindle entfernt %@", (item.removedAt ?? item.addedAt).formatted(.relative(presentation: .named))))
                .font(.caption).foregroundStyle(.tertiary)
        case .failed:
            Label(item.error ?? L("Fehlgeschlagen"), systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.red).lineLimit(2)
        }
    }
}

struct ReadingItemMenu: View {
    @ObservedObject var service: ReadingListService
    let item: ReadingItem

    var body: some View {
        if let url = URL(string: item.url) {
            Button(L("Im Browser öffnen")) { NSWorkspace.shared.open(url) }
            Button(L("Link kopieren")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url, forType: .string)
            }
        }
        if let pdf = service.pdfURL(item) { Button(L("PDF in Vorschau öffnen")) { NSWorkspace.shared.open(pdf) } }
        Divider()
        if item.state == .sent {
            Button(item.pinned ? L("Nicht mehr behalten") : L("Behalten (nicht aufräumen)")) { service.togglePin(item) }
        }
        if item.state == .failed || item.state == .removed {
            Button(L("Erneut senden")) { service.retry(item) }
        }
        Divider()
        if item.state == .sent || item.state == .sending {
            Button(L("Jetzt vom Kindle entfernen"), role: .destructive) { Task { await service.remove(item) } }
        } else {
            Button(L("Aus der Liste löschen"), role: .destructive) { service.forget(item) }
        }
    }
}

// MARK: - detail

struct ReadingDetailView: View {
    @ObservedObject var service: ReadingListService

    var body: some View {
        if let id = service.selectedID, let item = service.state.items.first(where: { $0.id == id }) {
            ReadingItemDetail(service: service, item: item).id(item.id)
        } else {
            ReadingListSettingsView(service: service)
        }
    }
}

struct ReadingItemDetail: View {
    @ObservedObject var service: ReadingListService
    let item: ReadingItem

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(item.site.uppercased()).font(.caption.weight(.semibold)).tracking(0.6).foregroundStyle(.secondary)
                Text(item.title.isEmpty ? item.url : item.title).font(.system(size: 22, weight: .bold)).lineLimit(3)
                if let e = item.excerpt { Text(e).foregroundStyle(.secondary).lineLimit(3) }
                HStack(spacing: 8) {
                    if let p = item.pages { Label(p == 1 ? L("1 Seite") : L("%ld Seiten", p), systemImage: "doc") }
                    if let w = item.words { Label(L("%ld Min. Lesezeit", max(1, w / 220)), systemImage: "clock") }
                    if let s = item.sentAt { Label(L("gesendet %@", s.formatted(date: .abbreviated, time: .shortened)), systemImage: "paperplane") }
                }
                .font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if item.state == .sent {
                        Toggle(isOn: Binding(get: { item.pinned }, set: { _ in service.togglePin(item) })) {
                            Label(L("Behalten"), systemImage: "pin")
                        }
                        .toggleStyle(.button)
                        .help(L("Wird nicht automatisch vom Kindle entfernt"))
                    }
                    Menu { ReadingItemMenu(service: service, item: item) } label: { Text(L("Mehr")) }.fixedSize()
                    Spacer()
                    if item.state == .failed || item.state == .removed {
                        Button(L("Erneut senden")) { service.retry(item) }.buttonStyle(.borderedProminent).tint(Theme.accent)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if let pdf = service.pdfURL(item) {
                PDFKitView(url: pdf)
            } else if item.state == .fetching || item.state == .sending {
                ProgressView(L("Artikel wird für den Scribe gesetzt …")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if item.state == .failed {
                ContentUnavailableView(L("Nicht gesendet"), systemImage: "exclamationmark.triangle",
                                       description: Text(item.error ?? ""))
            } else {
                ContentUnavailableView(L("Vom Kindle entfernt"), systemImage: "checkmark.circle",
                                       description: Text(L("Das PDF wurde mit aufgeräumt.")))
            }
        }
    }
}

struct ReadingListSettingsView: View {
    @ObservedObject var service: ReadingListService
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(L("Leseliste"), systemImage: "eyeglasses").font(.system(size: 24, weight: .bold))
                    Text(L("Artikel aus dem Web, ruhig gesetzt für den Scribe: nur der Text und seine Bilder, ohne Werbung, Menüs und Rand – über die ganze Breite."))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Surface(padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(L("Aufräumen"), systemImage: "clock.arrow.circlepath").font(.headline)
                        Picker(L("Vom Kindle entfernen nach"), selection: Binding(get: { service.settings.keepDays },
                                                                              set: { v in service.update { $0.settings.keepDays = v } })) {
                            ForEach(ReadingListSettings.keepChoices, id: \.self) { d in
                                Text(d == 0 ? L("nie") : L("%ld Tagen", d)).tag(d)
                            }
                        }
                        .fixedSize()
                        Text(L("Entfernt wird nur, was die Leseliste selbst geschickt hat – erkannt am genauen Titel und am Autor „Leseliste“. Mit „Behalten“ bleibt eine Seite, solange du willst. Braucht die verbundene Kindle-Bibliothek."))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if service.cleanupBlocked {
                            Label(L("Die Kindle-Bibliothek ist nicht verbunden – bis dahin wird nichts entfernt."), systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(Theme.warm)
                        }
                    }
                }
                Surface(padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(L("Schrift und Bilder"), systemImage: "textformat.size").font(.headline)
                        HStack {
                            Text(L("Schriftgröße"))
                            Slider(value: Binding(get: { service.settings.fontSize }, set: { v in service.update { $0.settings.fontSize = v } }),
                                   in: 10...16, step: 0.5)
                                .frame(maxWidth: 220)
                            Text("\(service.settings.fontSize, specifier: "%.1f") pt").monospacedDigit().foregroundStyle(.secondary)
                        }
                        Toggle(L("Bilder mitnehmen"), isOn: Binding(get: { service.settings.images }, set: { v in service.update { $0.settings.images = v } }))
                    }
                }
                Surface(padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(L("Aus dem Browser senden"), systemImage: "safari").font(.headline)
                        Text(L("1. Lesezeichen kopieren und in Safari, Chrome oder Firefox als neues Lesezeichen anlegen (als Adresse einfügen)."))
                        Text(L("2. Auf einer Seite das Lesezeichen antippen – sie landet sofort auf dem Scribe."))
                        Text(L("Oder: Link markieren › Rechtsklick › Dienste › „Auf dem Scribe lesen“."))
                        HStack {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(ReadingPlan.bookmarklet, forType: .string)
                                withAnimation { copied = true }
                                Haptics.tap()
                            } label: {
                                Label(copied ? L("Kopiert") : L("Lesezeichen kopieren"), systemImage: copied ? "checkmark" : "bookmark")
                                    .contentTransition(.symbolEffect(.replace))
                            }
                            Text(ReadingPlan.bookmarklet).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .font(.callout)
                }
                Surface(padding: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(L("Gut zu wissen"), systemImage: "info.circle").font(.headline)
                        Text(L("Amazon lässt Sammlungen auf dem Kindle nicht von außen anlegen. Alle Seiten der Leseliste haben deshalb den Autor „Leseliste“ – nach Autor sortiert stehen sie auf dem Scribe zusammen, und hier siehst du sie alle an einem Ort."))
                        Text(L("Die Seite wird ohne deine Cookies geladen. Artikel hinter einer Bezahlschranke kommen deshalb meist nur als Anriss an."))
                    }
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(28)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}
