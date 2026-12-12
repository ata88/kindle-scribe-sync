import AppKit
import KSSCore
import SwiftUI

struct ReaderView: View {
    @EnvironmentObject var model: AppModel
    let notebook: NotebookRecord
    @State private var visiblePage: Int?
    /// The first pages appear at once, the rest a moment later: opening a long notebook feels instant.
    @State private var revealed = 3
    /// A page that was jumped to glows softly for a moment.
    @State private var flashPage: Int?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy on purpose: a LazyVStack re-estimates the height of pages as they
                // render (images, live preview) and can loop until AppKit gives up
                // ("more Update Constraints in Window passes than there are views") – a crash.
                VStack(alignment: .leading, spacing: 0) {
                    ReaderHeader(notebook: notebook)
                        .padding(.bottom, 18)
                    // each page only redraws when its own content changes – not on every
                    // progress tick, log line or scroll position of the app
                    let ref = NotebookRef(id: notebook.id, title: notebook.title, pageCount: notebook.pages.count)
                    let labels = model.settings.pageLabels
                    let vocab = model.learning.vocabulary.count
                    ForEach(notebook.pages.prefix(model.scrollTarget != nil ? Int.max : revealed)) { page in
                        PageSection(notebook: ref, page: page, isLast: page.index == notebook.pages.last?.index,
                                    pageLabels: labels, vocabularyVersion: vocab, live: model.live,
                                    highlighted: flashPage == page.index)
                            .equatable()
                            .id(page.index)
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: Theme.readingWidth)
                .padding(.horizontal, 44)
                .padding(.vertical, 30)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition(id: $visiblePage, anchor: .top)
            .defaultScrollAnchor(.top)
            .background(Theme.paper)
            .onAppear {
                model.readerVisiblePage = nil
                model.inspectorPage = model.scrollTarget ?? 0
                jump(proxy)
            }
            .task {
                guard revealed < notebook.pages.count else { return }
                try? await Task.sleep(for: .milliseconds(80))
                revealed = Int.max
            }
            .onChange(of: visiblePage) { _, page in
                // remembered quietly; the original picks it up when it opens
                model.readerVisiblePage = page
                // follow the reader – only while the original is shown (an app-wide change on every
                // scrolled page would redraw far too much), and not right after a page was picked
                // in the inspector (a short notebook cannot scroll page 2 to the top)
                guard model.showInspector, let page, Date().timeIntervalSince(model.inspectorPickedAt) > 1.5,
                      model.inspectorPage != page else { return }
                model.inspectorPage = page
            }
            .onChange(of: model.scrollTarget) { _, _ in jump(proxy) }
        }
        .overlay(alignment: .bottom) {
            if let p = model.propagation {
                PropagationBanner(propagation: p)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: model.propagation)
        .navigationTitle(notebook.title)
        .navigationSubtitle(notebook.folderPath.joined(separator: " › "))
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    NotebookActions(notebook: notebook)
                } label: {
                    Label(L("Teilen"), systemImage: "square.and.arrow.up")
                }
                .help(L("Kopieren, exportieren oder in Notizen öffnen"))
                Button {
                    withAnimation(.snappy) { model.showInspector.toggle() }
                } label: {
                    Label(L("Original"), systemImage: "sidebar.right")
                }
                .help(L("Originalseite zeigen (⌥⌘I)"))
                .keyboardShortcut("i", modifiers: [.command, .option])
            }
        }
        .inspector(isPresented: $model.showInspector) {
            ScanInspector(notebook: notebook, page: model.inspectorPage)
                .inspectorColumnWidth(min: 260, ideal: 360, max: 560)
        }
    }

    private func jump(_ proxy: ScrollViewProxy) {
        guard let target = model.scrollTarget else { return }
        withAnimation(.snappy) { proxy.scrollTo(target, anchor: .top) }
        DispatchQueue.main.async { model.scrollTarget = nil }
        guard notebook.pages.count > 1 else { return }
        withAnimation(.easeOut(duration: 0.2)) { flashPage = target }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            withAnimation(.easeOut(duration: 0.7)) { if flashPage == target { flashPage = nil } }
        }
    }
}

struct ReaderHeader: View {
    @EnvironmentObject var model: AppModel
    let notebook: NotebookRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(notebook.title)
                .font(.system(size: 30, weight: .bold))
                .textSelection(.enabled)
            HStack(spacing: 10) {
                if !notebook.folderPath.isEmpty {
                    Label(notebook.folderPath.joined(separator: " › "), systemImage: "folder")
                }
                Label(notebook.pages.count == 1 ? L("1 Seite") : L("%ld Seiten", notebook.pages.count),
                      systemImage: "doc.on.doc")
                if let d = notebook.syncedAt {
                    Label { Text(d, format: .relative(presentation: .named).locale(Loc.locale)) }
                        icon: { Image(systemName: "clock") }
                }
                if notebook.noteID != nil {
                    Button { model.openInNotes(notebook) } label: {
                        Label(L("In Notizen"), systemImage: "note.text")
                    }
                    .buttonStyle(.link)
                    .help(L("Diese Notiz in der App Notizen öffnen"))
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
        }
    }
}

// MARK: - Page

/// What a page needs to know about its notebook (not the whole record: a change on another
/// page must not count as a change of this one).
struct NotebookRef: Equatable {
    let id: String
    let title: String
    let pageCount: Int
}

struct PageSection: View, Equatable {
    let notebook: NotebookRef
    let page: PageRecord
    let isLast: Bool
    let pageLabels: Bool
    let vocabularyVersion: Int
    let live: LivePreview
    var highlighted = false
    /// Actions go to the app model without observing it.
    private var model: AppModel { AppModel.shared }

    static func == (a: PageSection, b: PageSection) -> Bool {
        a.notebook == b.notebook && a.page == b.page && a.isLast == b.isLast && a.pageLabels == b.pageLabels
            && a.vocabularyVersion == b.vocabularyVersion && a.highlighted == b.highlighted
    }

    @State private var editing = false
    @State private var draft = ""
    @State private var editorHeight: CGFloat = 160
    @State private var misspelled: Set<String> = []
    @State private var suggestions: [WordSuggestion] = []
    @State private var showLearned = false
    @State private var hovering = false


    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            content
            if !isLast {
                Divider().padding(.top, 22).padding(.bottom, 10)
            }
        }
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.accent.opacity(highlighted ? 0.10 : 0))
                .padding(.horizontal, -14).padding(.vertical, -4)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .task(id: "\(page.text)|\(vocabularyVersion)") {
            guard page.status == .recognized else { misspelled = []; suggestions = []; return }
            // words from the personal vocabulary are not spelling mistakes
            let personal = Set(model.learning.vocabulary.map { $0.word.lowercased() })
            misspelled = await SpellService.misspelled(in: page.text).subtracting(personal)
            suggestions = Self.suggestions(in: page.text, misspelled: misspelled, profile: model.learning)
        }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 8) {
            if notebook.pageCount > 1 && pageLabels {
                Text(L("Seite %ld", page.index + 1).uppercased())
                    .font(.caption.weight(.semibold)).tracking(0.6)
                    .foregroundStyle(.tertiary)
            }
            if page.isCorrected { Pill(text: L("korrigiert"), systemImage: "pencil.line", tint: .blue) }
            if !editing, learnedCount > 0 || !suggestions.isEmpty {
                Button { showLearned.toggle() } label: {
                    Pill(text: learnedCount > 0 ? L("%ld gelernt", learnedCount) : (suggestions.count == 1 ? L("1 Vorschlag") : L("%ld Vorschläge", suggestions.count)),
                         systemImage: "brain.head.profile", tint: Theme.accent)
                }
                .buttonStyle(.plain)
                .help(L("Automatisch korrigiert oder vorgeschlagen – aus deinen früheren Korrekturen gelernt"))
                .popover(isPresented: $showLearned, arrowEdge: .bottom) {
                    if let nb = model.notebook(notebook.id) {
                        LearnedFixesPopover(notebook: nb, page: page, suggestions: suggestions, isPresented: $showLearned)
                            .environmentObject(model)
                    }
                }
            }
            if !editing, page.status == .recognized { BibleRefsPill(text: page.text) }
            if !misspelled.isEmpty && !editing {
                Pill(text: misspelled.count == 1 ? L("1 Hinweis") : L("%ld Hinweise", misspelled.count),
                     systemImage: "textformat.abc.dottedunderline", tint: .red)
                    .help(L("Mögliche Rechtschreibfehler – Doppelklick zum Korrigieren"))
            }
            Spacer()
            if editing {
                Button(L("Abbrechen")) { cancel() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Fertig")) { save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent).tint(Theme.accent)
                    .help(L("Sichern (⌘S oder ⌘↩)"))
                    .background {   // ⌘↩ saves as well
                        Button("") { save() }.keyboardShortcut(.return, modifiers: .command).hidden()
                    }
            } else if page.status == .recognized {
                HStack(spacing: 2) {
                    iconButton("pencil", L("Bearbeiten (Doppelklick)")) { startEditing() }
                    iconButton("doc.on.doc", L("Text kopieren")) { copy() }
                    iconButton("photo", L("Original zeigen")) { model.showOriginal(page: page.index) }
                    Menu {
                        Button(L("Seite neu erkennen")) { model.rerecognize(notebookID: notebook.id, page: page.index) }
                        if page.isCorrected {
                            Button(L("Korrekturen zurücksetzen")) {
                                Task { await model.revertCorrection(notebookID: notebook.id, page: page.index) }
                            }
                        }
                        if let m = page.model, let d = page.recognizedAt {
                            Divider()
                            Text(L("Erkannt mit %@, %@", m, d.formatted(date: .abbreviated, time: .shortened)))
                        }
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
                .opacity(hovering ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: hovering)
            }
        }
        .frame(minHeight: 24)
    }

    private var learnedCount: Int { (page.autoFixes ?? []).reduce(0) { $0 + $1.count } }

    /// Unknown words that are probably a misreading of a word from the personal vocabulary.
    static func suggestions(in text: String, misspelled: Set<String>, profile: LearningProfile) -> [WordSuggestion] {
        var seen = Set<String>()
        // learned corrections that are only suggested (valid words in a matching context, misreadings seen once)
        var out: [WordSuggestion] = profile.ruleSuggestions(in: text).compactMap { s in
            seen.insert(s.word).inserted ? WordSuggestion(word: s.word, replacement: s.replacement) : nil
        }
        guard !misspelled.isEmpty, !profile.vocabulary.isEmpty else { return out }
        for raw in text.split(whereSeparator: { $0.isWhitespace }) {
            let w = raw.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
            guard misspelled.contains(w.lowercased()), seen.insert(w).inserted,
                  let r = profile.suggestion(for: w) else { continue }
            out.append(WordSuggestion(word: w, replacement: r))
        }
        return Array(out.prefix(8))
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 24, height: 22) }
            .buttonStyle(.borderless)
            .help(help)
    }

    // MARK: content

    @ViewBuilder private var content: some View {
        if editing {
            PageEditor(text: $draft, height: $editorHeight)
                .frame(height: editorHeight)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent.opacity(0.5), lineWidth: 1))
                .onChange(of: draft) { _, t in model.activeEdit = (notebook.id, page.index, t) }
        } else {
            switch page.status {
            case .recognized:
                BlockStack(notebook: notebook, page: page, misspelled: misspelled)
                    .onTapGesture(count: 2) { startEditing() }
                    .transition(.opacity)
            case .pending:
                PendingPageView(notebook: notebook, page: page, waitingText: waitingText, live: live)
            case .failed:
                Surface {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(L("Texterkennung fehlgeschlagen"), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.warm).font(.callout.weight(.semibold))
                        if let e = page.error { Text(e).font(.caption).foregroundStyle(.secondary) }
                        Text(page.waitsForRecognition
                             ? L("Wird beim nächsten Abgleich automatisch erneut versucht.")
                             : L("Nach %ld Versuchen wird nicht mehr automatisch erneut versucht.", PageRecord.automaticAttempts))
                            .font(.caption).foregroundStyle(.secondary)
                        Button(L("Erneut versuchen")) { model.rerecognize(notebookID: notebook.id, page: page.index) }
                            .controlSize(.small)
                    }
                }
                if page.ocrText != nil { BlockStack(notebook: notebook, page: page, misspelled: []) }
            }
        }
    }

    private var waitingText: String {
        let policy = AppModel.recognitionPolicy(modelID: model.settings.modelID)
        return policy.0 ? L("Wartet auf Texterkennung") : policy.1
    }

    // MARK: actions

    private func startEditing() {
        guard page.status != .pending else { return }
        draft = page.text
        withAnimation(.snappy) { editing = true }
    }

    private func cancel() {
        withAnimation(.snappy) { editing = false }
        model.activeEdit = nil
    }

    private func save() {
        let text = draft
        withAnimation(.snappy) { editing = false }
        model.activeEdit = nil
        guard text != page.text else { return }
        Task { await model.saveCorrection(notebookID: notebook.id, page: page.index, text: text) }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AppModel.pageText(page), forType: .string)
        model.toast(L("Text kopiert"), symbol: "doc.on.doc")
    }
}

/// A page that is waiting for / being read by the model. Only this view observes
/// the live text, so the rest of the reader does not redraw five times a second.
struct PendingPageView: View {
    let notebook: NotebookRef
    let page: PageRecord
    let waitingText: String
    @ObservedObject var live: LivePreview

    private var text: String? {
        guard let p = live.value, p.notebookID == notebook.id, p.page == page.index, !p.text.isEmpty else { return nil }
        return p.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let text {
                Text(text).font(Theme.bodyFont).lineSpacing(Theme.bodyLineSpacing)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.interpolate)
                    .animation(.easeOut(duration: 0.25), value: text)
                Label(L("Die KI liest diese Seite …"), systemImage: "sparkles")
                    .font(.caption).foregroundStyle(Theme.accent)
                    .symbolEffect(.pulse)
            } else if page.ocrText != nil {
                BlockStack(notebook: notebook, page: page, misspelled: []).opacity(0.55)
                Label(L("Seite wurde ergänzt – wird neu erkannt"), systemImage: "hourglass")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                SkeletonLines()
                Label(waitingText, systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Rendered markdown

struct BlockStack: View {
    let notebook: NotebookRef
    let page: PageRecord
    let misspelled: Set<String>

    var body: some View {
        let blocks = MarkdownParser.blocks(page.text)
        // lines follow each other closely; a blank line on the paper is one full empty line here
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(for block: MDBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(InlineStyler.attributed(text, misspelled: misspelled))
                .font(level == 1 ? .system(size: 22, weight: .bold) : level == 2 ? .system(size: 18, weight: .semibold)
                      : .system(size: 16, weight: .semibold))
                .padding(.top, level == 1 ? 6 : 4)
        case .paragraph(let text):
            Text(InlineStyler.attributed(text, misspelled: misspelled))
                .font(Theme.bodyFont).lineSpacing(Theme.bodyLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        case .item(let indent, let marker, let text, let line):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                switch marker {
                case .bullet:
                    Text("•").font(Theme.bodyFont).foregroundStyle(.secondary)
                case .number(let n):
                    Text("\(n).").font(Theme.bodyFont.monospacedDigit()).foregroundStyle(.secondary)
                case .check(let done):
                    Button {
                        AppModel.shared.setTask(TaskItem(notebookID: notebook.id, notebookTitle: notebook.title,
                                                         pageIndex: page.index, line: line, text: text, done: done), done: !done)
                    } label: {
                        Image(systemName: done ? "checkmark.square.fill" : "square")
                            .foregroundStyle(done ? Theme.accent : .secondary)
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.bounce, value: done)
                    }
                    .buttonStyle(.plain)
                    .help(done ? L("Als offen markieren") : L("Als erledigt markieren"))
                }
                Text(InlineStyler.attributed(text, misspelled: misspelled))
                    .font(Theme.bodyFont).lineSpacing(Theme.bodyLineSpacing)
                    .strikethrough({ if case .check(true) = marker { return true } else { return false } }(),
                                   color: .secondary)
                    .foregroundStyle({ if case .check(true) = marker { return Color.secondary } else { return Color.primary } }())
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(indent) * 20)
        case .quote(let text):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(Theme.accent.opacity(0.6)).frame(width: 3)
                Text(InlineStyler.attributed(text, misspelled: misspelled))
                    .font(Theme.bodyFont).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .table(let rows):
            // plain Grid on purpose: a sideways ScrollView with fixed-size cells inside the reader's
            // ScrollView sent SwiftUI into a layout loop (CI stress test)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(InlineStyler.attributed(cell, misspelled: misspelled))
                                .font(i == 0 ? Theme.bodyFont.weight(.semibold) : Theme.bodyFont)
                        }
                    }
                    if i == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
        case .figure(let id):
            FigureView(page: page, figureID: id)
        case .spacer:
            Color.clear.frame(height: 14)
        }
    }
}

/// A cropped sketch, centred, at the width it has on the page.
struct FigureView: View {
    private var model: AppModel { AppModel.shared }
    let page: PageRecord
    let figureID: Int
    @State private var zoom = false

    var body: some View {
        if let fig = page.figures.first(where: { $0.id == figureID }), let file = fig.imageFile {
            let fraction = min(1, max(0.32, fig.box.width * 1.05))
            CachedImage(url: model.store.url(for: file), maxPixel: 900,
                        placeholderAspect: max(0.2, fig.box.width / max(0.01, fig.box.height) * 0.707),
                        revision: "\(page.imageHash)|\(fig.box.x0),\(fig.box.y0),\(fig.box.x1),\(fig.box.y1)")
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.scanBackground))
                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                .frame(maxWidth: Theme.readingWidth * fraction)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 6)
                .onTapGesture { zoom = true }
                .help(L("Klicken zum Vergrößern"))
                .popover(isPresented: $zoom) {
                    ZoomableImage(url: model.store.url(for: file))
                        .frame(width: 720, height: 520)
                }
        } else {
            Label(L("Grafik %ld", figureID), systemImage: "scribble").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Inspector with the original scan

struct ScanInspector: View {
    @EnvironmentObject var model: AppModel
    let notebook: NotebookRecord
    let page: Int

    /// The page actually shown (falls back to the first if the notebook changed).
    private var shown: PageRecord? { notebook.pages.first(where: { $0.index == page }) ?? notebook.pages.first }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(L("Original")).font(.headline)
                Spacer()
                if let p = shown, notebook.pages.count > 1 {
                    Button { step(-1) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.borderless).disabled(p.index == notebook.pages.first?.index)
                        .help(L("Vorherige Seite"))
                    Text("\(p.index + 1) / \(notebook.pages.count)")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                        .fixedSize()
                        .help(L("Seite %ld von %ld", p.index + 1, notebook.pages.count))
                    Button { step(1) } label: { Image(systemName: "chevron.right") }
                        .buttonStyle(.borderless).disabled(p.index == notebook.pages.last?.index)
                        .help(L("Nächste Seite"))
                }
            }
            .padding(12)
            Divider()
            if let p = shown {
                ZoomableImage(url: model.store.url(for: p.imageFile))
                    .id(p.imageFile + p.imageHash)
            }
            Divider()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(notebook.pages) { p in
                        CachedImage(url: model.store.url(for: p.imageFile), maxPixel: 80, contentMode: .fill, revision: p.imageHash)
                            .frame(width: 44, height: 62)
                            .background(Theme.scanBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(p.index == shown?.index ? Theme.accent : Theme.hairline,
                                              lineWidth: p.index == shown?.index ? 2 : 0.5))
                            .onTapGesture { model.showOriginal(page: p.index) }
                            .help(L("Seite %ld zeigen", p.index + 1))
                    }
                }
                .padding(10)
            }
            .frame(height: 82)
        }
    }

    private func step(_ delta: Int) {
        guard let p = shown, let i = notebook.pages.firstIndex(where: { $0.index == p.index }) else { return }
        let j = min(max(0, i + delta), notebook.pages.count - 1)
        model.showOriginal(page: notebook.pages[j].index)
    }
}

/// NSScrollView with pinch/scroll zoom – smooth on large scans. Starts fitted
/// to the width and aligned to the top of the page.
struct ZoomableImage: NSViewRepresentable {
    let url: URL

    final class FlippedImageView: NSImageView {
        override var isFlipped: Bool { true }
    }

    final class FittingScrollView: NSScrollView {
        var imageSize: NSSize = .zero
        private var fitted = false

        override func layout() {
            super.layout()
            fitIfNeeded()
        }

        func fitIfNeeded(force: Bool = false) {
            guard imageSize.width > 0, contentSize.width > 10, !fitted || force else { return }
            fitted = true
            let fit = max(minMagnification, contentSize.width / imageSize.width)
            magnification = fit
            documentView?.scroll(.zero)   // flipped: (0,0) is the top-left corner
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = FittingScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.1
        scroll.maxMagnification = 6
        scroll.backgroundColor = .white
        scroll.drawsBackground = true
        let imageView = FlippedImageView()
        imageView.imageScaling = .scaleAxesIndependently
        scroll.documentView = imageView
        Task { @MainActor in
            guard let img = await ImageCache.shared.image(at: url, maxPixel: 2400) else { return }
            let size = NSSize(width: img.width, height: img.height)
            imageView.image = NSImage(cgImage: img, size: size)
            imageView.frame = NSRect(origin: .zero, size: size)
            scroll.imageSize = size
            scroll.fitIfNeeded(force: true)
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}

    /// Takes the space it is offered, like the PDF preview: a view that fits its content to its width
    /// must never report a size of its own, or the window grows with it.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        func finite(_ v: CGFloat?, _ fallback: CGFloat) -> CGFloat {
            guard let v, v.isFinite else { return fallback }
            return max(0, v)
        }
        return CGSize(width: finite(proposal.width, 320), height: finite(proposal.height, 420))
    }
}

// MARK: - Editor

/// Plain-text editor with continuous spell checking (red dotted underline,
/// suggestions on right-click). Grows with its text.
struct PageEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextView {
        let tv = NSTextView()
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.font = .systemFont(ofSize: 15)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 4
        tv.defaultParagraphStyle = para
        tv.typingAttributes = [.font: NSFont.systemFont(ofSize: 15), .paragraphStyle: para,
                               .foregroundColor: NSColor.textColor]
        tv.textColor = .textColor
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 2, height: 4)
        tv.isContinuousSpellCheckingEnabled = true
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = true
        tv.string = text
        DispatchQueue.main.async {
            tv.window?.makeFirstResponder(tv)
            context.coordinator.updateHeight(tv)
        }
        return tv
    }

    func updateNSView(_ tv: NSTextView, context: Context) {
        context.coordinator.parent = self
        if tv.string != text { tv.string = text }
        context.coordinator.updateHeight(tv)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PageEditor
        init(_ parent: PageEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            parent.text = tv.string
            updateHeight(tv)
        }

        func updateHeight(_ tv: NSTextView) {
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            lm.ensureLayout(for: tc)
            let h = ceil(lm.usedRect(for: tc).height + tv.textContainerInset.height * 2 + 8)
            if abs(parent.height - h) > 1 {
                DispatchQueue.main.async { self.parent.height = max(80, h) }
            }
        }
    }
}

// MARK: - Spell checking for the read-only view

enum SpellService {
    private static let cache = NSCache<NSString, NSSet>()

    /// Lower-cased words macOS' spell checker does not know (language detected automatically).
    @MainActor static func misspelled(in text: String) async -> Set<String> {
        let key = text as NSString
        if let hit = cache.object(forKey: key) as? Set<String> { return hit }
        // drop markdown syntax and placeholders before checking
        let clean = text
            .replacingOccurrences(of: #"\[\[Grafik \d+\]\]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[(\?|x|X| |unleserlich)\]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[#*`>|]"#, with: " ", options: .regularExpression)
        let checker = NSSpellChecker.shared
        let tag = NSSpellChecker.uniqueSpellDocumentTag()
        defer { checker.closeSpellDocument(withTag: tag) }
        let results: [NSTextCheckingResult] = await withCheckedContinuation { cont in
            _ = checker.requestChecking(of: clean, range: NSRange(location: 0, length: (clean as NSString).length),
                                    types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                                    options: nil, inSpellDocumentWithTag: tag) { @Sendable _, results, _, _ in
                // called on a background queue: must not be isolated to the main actor
                cont.resume(returning: results)
            }
        }
        let ns = clean as NSString
        let words = Set(results.map { ns.substring(with: $0.range).lowercased() }
            .filter { $0.count > 1 && !$0.contains(where: \.isNumber) })
        cache.setObject(words as NSSet, forKey: key)
        return words
    }
}

/// The Bible passages of a page as one pill: opens them in Logos and shows sermons on the same passages.
struct BibleRefsPill: View {
    let text: String

    var body: some View {
        let refs = BibleRefsCache.passages(in: text)
        if !refs.isEmpty {
            let english = Loc.current == "en"
            Menu {
                Section(L("In Logos öffnen")) {
                    ForEach(refs, id: \.self) { r in
                        Button(r.display(english: english)) { BibleLinks.open(r) }
                    }
                }
                let sermons = AppModel.shared.sermons.sermons.filter { s in
                    let p = s.passages
                    return refs.contains { r in p.contains { $0.overlaps(r) } }
                }
                if !sermons.isEmpty {
                    Section(L("Predigten zu diesen Stellen")) {
                        ForEach(sermons.prefix(6), id: \.id) { s in
                            Button(s.title) { AppModel.shared.selectedSermonID = s.id; AppModel.shared.sidebar = .sermons }
                        }
                    }
                }
            } label: {
                Pill(text: refs.count == 1 ? refs[0].display(english: english) : L("%ld Bibelstellen", refs.count),
                     systemImage: "book.closed", tint: .brown)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(L("Bibelstellen auf dieser Seite"))
        }
    }
}

enum BibleRefsCache {
    private final class Box { let value: [BibleRange]; init(_ v: [BibleRange]) { value = v } }
    private static let cache: NSCache<NSString, Box> = { let c = NSCache<NSString, Box>(); c.countLimit = 2000; return c }()

    static func passages(in text: String) -> [BibleRange] {
        if let hit = cache.object(forKey: text as NSString) { return hit.value }
        let v = BibleRefs.passages(in: text)
        cache.setObject(Box(v), forKey: text as NSString)
        return v
    }
}
