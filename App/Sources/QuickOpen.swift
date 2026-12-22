import KSSCore
import SwiftUI

/// ⌘K: find any notebook, page, task or sermon as you type and jump right to it.
struct QuickOpenView: View {
    @Environment(AppModel.self) var model
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    @State private var hits: [Hit] = []

    init(initialQuery: String = "") {
        _query = State(initialValue: initialQuery)
        _hits = State(initialValue: Self.search(initialQuery, model: AppModel.shared))
    }

    struct Hit: Identifiable, Equatable, Sendable {
        enum Kind { case notebook, page, task, sermon }
        let id: String
        let kind: Kind
        let title: String
        let detail: AttributedString
        let notebookID: String?
        let page: Int?
        let sermonID: String?
        let score: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
                TextField(L("Notizen, Aufgaben und Predigten durchsuchen"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 20))
                    .focused($focused)
                    .onSubmit { open(hits) }
                    // handled on the field itself, before it moves its cursor
                    .onKeyPress(.downArrow) { selection = min(selection + 1, max(0, hits.count - 1)); return .handled }
                    .onKeyPress(.upArrow) { selection = max(selection - 1, 0); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            if !hits.isEmpty || !query.isEmpty { Divider() }
            if hits.isEmpty && !query.isEmpty {
                Text(L("Nichts gefunden")).foregroundStyle(.secondary).padding(22)
            } else if !hits.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(Array(hits.enumerated()), id: \.element.id) { i, hit in
                                row(hit, selected: i == selection)
                                    .id(i)
                                    .onTapGesture { selection = i; open(hits) }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 380)
                    .onChange(of: selection) { _, i in withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(i) } }
                }
            }
            HStack(spacing: 14) {
                hint("↑↓", L("Auswählen")); hint("↩", L("Öffnen")); hint("esc", L("Schließen"))
                Spacer()
                if !hits.isEmpty { Text(L("%ld Treffer", hits.count)).font(.caption).foregroundStyle(.tertiary) }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.bar)
        }
        .frame(width: 620)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.regularMaterial))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
        .onAppear { focused = true; selection = 0 }
        .onChange(of: query) { _, _ in selection = 0 }
        // all text of the library, away from the main thread: typing never waits for it
        .task(id: query) {
            let q = query, notebooks = model.notebooks, sermons = model.sermons.sermons
            let found = await Task.detached(priority: .userInitiated) { Self.search(q, notebooks: notebooks, sermons: sermons) }.value
            guard !Task.isCancelled else { return }
            hits = found
            selection = min(selection, max(0, found.count - 1))
        }
    }

    private func hint(_ key: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Text(key).font(.caption2.monospaced().weight(.semibold))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary))
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ hit: Hit, selected: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol(hit.kind))
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(selected ? .white : Theme.accent)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.white.opacity(0.2) : Theme.accent.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                Text(hit.title).font(.body.weight(.medium)).lineLimit(1)
                if !hit.detail.characters.isEmpty {
                    Text(hit.detail).font(.callout).lineLimit(1)
                        .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                }
            }
            Spacer(minLength: 0)
            if selected { Image(systemName: "return").font(.caption).foregroundStyle(.white.opacity(0.8)) }
        }
        .foregroundStyle(selected ? .white : .primary)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selected ? Theme.accent : .clear))
        .contentShape(Rectangle())
    }

    private func symbol(_ k: Hit.Kind) -> String {
        switch k {
        case .notebook: return "book.closed"
        case .page: return "doc.text"
        case .task: return "checklist"
        case .sermon: return "book.pages"
        }
    }

    private func open(_ hits: [Hit]) {
        guard hits.indices.contains(selection) else { return }
        let hit = hits[selection]
        close()
        if let s = hit.sermonID {
            model.selectedSermonID = s
            model.sidebar = .sermons
        } else if let nb = hit.notebookID {
            model.open(notebookID: nb, page: hit.page)
        }
    }

    private func close() { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { model.showQuickOpen = false } }

    // MARK: search

    static func search(_ raw: String, model: AppModel) -> [Hit] {
        search(raw, notebooks: model.notebooks, sermons: model.sermons.sermons)
    }

    nonisolated static func search(_ raw: String, notebooks: [NotebookRecord], sermons: [Sermon]) -> [Hit] {
        let q = raw.trimmingCharacters(in: .whitespaces)
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if q.isEmpty {   // recently changed notebooks
            return notebooks.sorted { ($0.syncedAt ?? .distantPast) > ($1.syncedAt ?? .distantPast) }.prefix(8).map { nb in
                Hit(id: "nb:" + nb.id, kind: .notebook, title: nb.title,
                    detail: AttributedString(nb.folderPath.joined(separator: " › ")), notebookID: nb.id, page: nil, sermonID: nil, score: 0)
            }
        }
        var hits: [Hit] = []
        // a Bible reference („Joh 10“, „Röm 8,28“) finds every page and sermon on that passage
        if let ref = BibleRefs.find(in: q).first, ref.text.count >= q.count - 2 {
            let wanted = ref.ref
            let english = Loc.current == "en"
            for nb in notebooks {
                for p in nb.pages where p.status == .recognized {
                    guard let m = BibleRefs.find(in: p.text).first(where: { $0.ref.overlaps(wanted) }) else { continue }
                    hits.append(Hit(id: "p:\(nb.id)#\(p.index)", kind: .page,
                                    title: nb.pages.count > 1 ? "\(nb.title) · \(L("Seite %ld", p.index + 1))" : nb.title,
                                    detail: snippet(p.text, m.range), notebookID: nb.id, page: p.index, sermonID: nil, score: 400))
                }
            }
            for s in sermons {
                guard let hit = s.passages.first(where: { $0.overlaps(wanted) }) else { continue }
                hits.append(Hit(id: "s:" + s.id, kind: .sermon, title: s.title, detail: AttributedString(hit.display(english: english)),
                                notebookID: nil, page: nil, sermonID: s.id, score: 450))
            }
        }
        for nb in notebooks {
            if let r = nb.title.range(of: q, options: opts) {
                let score = r.lowerBound == nb.title.startIndex ? 300 : 200
                hits.append(Hit(id: "nb:" + nb.id, kind: .notebook, title: nb.title,
                                detail: AttributedString(nb.folderPath.joined(separator: " › ")),
                                notebookID: nb.id, page: nil, sermonID: nil, score: score))
            }
            for p in nb.pages where p.status == .recognized {
                let text = p.text
                guard let r = text.range(of: q, options: opts) else { continue }
                let isTask = text[text.lineRange(for: r)].contains("[ ]") || text[text.lineRange(for: r)].contains("[x]")
                hits.append(Hit(id: "p:\(nb.id)#\(p.index)", kind: isTask ? .task : .page,
                                title: nb.pages.count > 1 ? "\(nb.title) · \(L("Seite %ld", p.index + 1))" : nb.title,
                                detail: snippet(text, r), notebookID: nb.id, page: p.index, sermonID: nil, score: 100))
            }
        }
        for s in sermons {
            if s.title.range(of: q, options: opts) != nil {
                hits.append(Hit(id: "s:" + s.id, kind: .sermon, title: s.title, detail: AttributedString(s.series ?? L("Predigt")),
                                notebookID: nil, page: nil, sermonID: s.id, score: 250))
            } else if let b = s.blocks.first(where: { $0.plainText.range(of: q, options: opts) != nil }),
                      let r = b.plainText.range(of: q, options: opts) {
                hits.append(Hit(id: "s:" + s.id, kind: .sermon, title: s.title, detail: snippet(b.plainText, r),
                                notebookID: nil, page: nil, sermonID: s.id, score: 90))
            }
        }
        var seen = Set<String>()
        return Array(hits.sorted { ($0.score, $1.title) > ($1.score, $0.title) }.filter { seen.insert($0.id).inserted }.prefix(40))
    }

    /// The line around a match, the match in bold.
    nonisolated static func snippet(_ text: String, _ r: Range<String.Index>) -> AttributedString {
        let line = text.lineRange(for: r)
        let before = String(text[line.lowerBound..<r.lowerBound]).replacingOccurrences(of: "^[\\s#>*•-]*(\\[[ xX]\\])?\\s*", with: "", options: .regularExpression)
        let tail = String(text[r.upperBound..<line.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        var a = AttributedString(before.count > 40 ? "…" + before.suffix(38) : before)
        var m = AttributedString(String(text[r]))
        m.inlinePresentationIntent = .stronglyEmphasized
        a += m
        a += AttributedString(tail.count > 80 ? String(tail.prefix(78)) + "…" : tail)
        return a
    }
}

/// The dimmed backdrop and the palette, above everything.
struct QuickOpenOverlay: View {
    @Environment(AppModel.self) var model
    var body: some View {
        ZStack(alignment: .top) {
            if model.showQuickOpen {
                Color.black.opacity(0.18)
                    .ignoresSafeArea()
                    .onTapGesture { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { model.showQuickOpen = false } }
                    .transition(.opacity)
                QuickOpenView()
                    .padding(.top, 80)
                    .transition(.scale(scale: 0.96, anchor: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.showQuickOpen)
    }
}

/// "Text kopiert" – a small capsule that slides in and out.
struct ToastOverlay: View {
    @Environment(AppModel.self) var model
    var body: some View {
        VStack {
            Spacer()
            if let t = model.toastMessage {
                Label(t.text, systemImage: t.symbol)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(Capsule().fill(.regularMaterial))
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
                    .padding(.bottom, 26)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .id(t.id)
            }
        }
        // the animation belongs to the toast alone – never to the window (see AppModel.toast)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.toastMessage?.id)
        .allowsHitTesting(false)
    }
}

/// The palette with a query typed in – for the CI screenshots.
struct QuickOpenSearchPreview: View {
    let query: String
    var body: some View {
        QuickOpenView(initialQuery: query).padding(30)
    }
}
