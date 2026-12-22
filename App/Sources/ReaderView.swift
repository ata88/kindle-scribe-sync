import AppKit
import KSSCore
import SwiftUI

/// The reader with the original beside it. It stays when another section is picked and is only hidden:
/// taking the inspector down and setting it up again lays out the whole window each time.
struct ReaderView<Other: View>: View {
    @Environment(AppModel.self) var model
    /// nil: another section is shown.
    let notebook: NotebookRecord?
    @ViewBuilder var other: Other

    var body: some View {
        ZStack {
            if notebook != nil { Theme.paper.ignoresSafeArea() }   // one sheet of paper up to the window's edge
            // the toolbar and the inspector stay when another notebook is picked – only the pages change
            ReaderCanvas(notebook: notebook, pageLabels: model.settings.pageLabels,
                         vocabulary: model.learning.vocabulary.count, target: notebook == nil ? nil : model.scrollTarget)
                .ignoresSafeArea(.container, edges: .top)   // pages slide under the toolbar, as in Notes
            if let notebook {
                ReaderChrome(notebook: notebook)
            } else {
                other.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .inspector(isPresented: Binding(get: { model.showInspector && notebook != nil },
                                        set: { if notebook != nil { model.showInspector = $0 } })) {
            Group {
                if let notebook { ScanInspector(notebook: notebook, page: model.inspectorPage) } else { Color.clear }
            }
            .inspectorColumnWidth(min: 260, ideal: 360, max: 560)
        }
    }
}

/// Title, toolbar and banner of the reader.
private struct ReaderChrome: View {
    @Environment(AppModel.self) var model
    let notebook: NotebookRecord

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0).allowsHitTesting(false)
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
    }
}

struct ReaderHeader: View {
    private var model: AppModel { AppModel.shared }
    let notebook: NotebookRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(notebook.title)
                .font(.system(size: 30, weight: .bold))
                .textSelection(.enabled)
            ViewThatFits(in: .horizontal) {   // on two lines in a narrow column
                HStack(spacing: 10) { place; dates }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) { place }
                    HStack(spacing: 10) { dates }
                }
            }
            .lineLimit(1)
            .font(.callout)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
        }
    }

    @ViewBuilder private var place: some View {
        if !notebook.folderPath.isEmpty {
            Label(notebook.folderPath.joined(separator: " › "), systemImage: "folder")
        }
        Label(notebook.pages.count == 1 ? L("1 Seite") : L("%ld Seiten", notebook.pages.count),
              systemImage: "doc.on.doc")
    }

    @ViewBuilder private var dates: some View {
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
    /// The buttons are built when the pointer first comes near – not for every page scrolled past.
    @State private var showActions = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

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
                .animation(.easeOut(duration: highlighted ? 0.2 : 0.7), value: highlighted)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0; if $0 { showActions = true } }
        .task(id: "\(page.text)|\(vocabularyVersion)") {
            guard page.status == .recognized else { misspelled = []; suggestions = []; return }
            let text = page.text, profile = model.learning
            // pages rushed past while scrolling or clicking through notebooks are not worth a check
            if !SpellService.knows(text) {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            let unknown = await SpellService.misspelled(in: text)
            // comparing with the vocabulary takes a while with many words: in the background
            let found = await Task.detached(priority: .utility) {
                // words from the personal vocabulary are not spelling mistakes
                let words = unknown.subtracting(profile.vocabulary.map { $0.word.lowercased() })
                return (words, Self.suggestions(in: text, misspelled: words, profile: profile))
            }.value
            guard !Task.isCancelled else { return }
            if misspelled != found.0 { misspelled = found.0 }
            if suggestions != found.1 { suggestions = found.1 }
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
                            .environment(model)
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
            } else if page.status == .recognized, showActions || voiceOver {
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
                .opacity(hovering || voiceOver ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: hovering)
            }
        }
        .frame(minHeight: 24)
    }

    private var learnedCount: Int { (page.autoFixes ?? []).reduce(0) { $0 + $1.count } }

    /// Unknown words that are probably a misreading of a word from the personal vocabulary.
    nonisolated static func suggestions(in text: String, misspelled: Set<String>, profile: LearningProfile) -> [WordSuggestion] {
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
                BlockStack(notebook: notebook, page: page, misspelled: misspelled, edit: startEditing)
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
        model.activeEdit = (notebook.id, page.index, page.text)   // the reader keeps this page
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
    let live: LivePreview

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
                // the system's own spinner: it turns without the app drawing anything
                HStack(spacing: 6) {
                    if PerfTest.oldAnimations {
                        Image(systemName: "sparkles").symbolEffect(.pulse)
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                    Text(L("Die KI liest diese Seite …"))
                }
                .font(.caption).foregroundStyle(Theme.accent)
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

/// A page's text: one native text view per stretch of text, so a selection runs across paragraphs and
/// list items, with sketches and tables in between.
struct BlockStack: View {
    let notebook: NotebookRef
    let page: PageRecord
    let misspelled: Set<String>
    var edit: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(PageTextStyle.parts(page.text).enumerated()), id: \.offset) { _, part in
                view(for: part)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(for part: PageTextStyle.Part) -> some View {
        switch part {
        case .text(let blocks):
            PageText(text: PageTextStyle.attributed(blocks, misspelled: misspelled), edit: edit) { line in
                guard let item = Tasks.items(in: page, notebookID: notebook.id, notebookTitle: notebook.title).first(where: { $0.line == line }) else { return }
                AppModel.shared.setTask(item, done: !item.done)
            }
        case .quote(let blocks):
            PageText(text: PageTextStyle.attributed(blocks, misspelled: misspelled), edit: edit)
                .padding(.leading, 13)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Theme.accent.opacity(0.6)).frame(width: 3)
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
            .textSelection(.enabled)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
            .onTapGesture(count: 2) { edit?() }
        case .figure(let id):
            FigureView(page: page, figureID: id)
        case .gap:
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
    private var model: AppModel { AppModel.shared }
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
                LazyHStack(spacing: 8) {   // all the same size: only the ones in sight are built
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

    static func knows(_ text: String) -> Bool { cache.object(forKey: text as NSString) != nil }

    /// Lower-cased words macOS' spell checker does not know (language detected automatically).
    nonisolated static func misspelled(in text: String) async -> Set<String> {
        let key = text as NSString
        if let hit = cache.object(forKey: key) as? Set<String> { return hit }
        // drop markdown syntax and placeholders before checking
        let clean = text
            .replacingOccurrences(of: #"\[\[Grafik \d+\]\]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[(\?|x|X| |unleserlich)\]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[#*`>|]"#, with: " ", options: .regularExpression)
        let results = await check(clean)
        let ns = clean as NSString
        let words = Set(results.map { ns.substring(with: $0.range).lowercased() }
            .filter { $0.count > 1 && !$0.contains(where: \.isNumber) })
        cache.setObject(words as NSSet, forKey: key)
        return words
    }

    /// Asks on the main thread (the checker belongs to it); the checking itself happens elsewhere.
    @MainActor private static func check(_ text: String) async -> [NSTextCheckingResult] {
        let checker = NSSpellChecker.shared
        let tag = NSSpellChecker.uniqueSpellDocumentTag()
        defer { checker.closeSpellDocument(withTag: tag) }
        return await withCheckedContinuation { cont in
            _ = checker.requestChecking(of: text, range: NSRange(location: 0, length: (text as NSString).length),
                                        types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                                        options: nil, inSpellDocumentWithTag: tag) { @Sendable _, results, _, _ in
                // called on a background queue: must not be isolated to the main actor
                cont.resume(returning: results)
            }
        }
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
