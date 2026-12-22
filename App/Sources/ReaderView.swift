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
                         vocabulary: model.learningVersion, target: notebook == nil ? nil : model.scrollTarget)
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

/// What a page needs to know about its notebook.
struct NotebookRef: Equatable {
    let id: String
    let title: String
    let pageCount: Int
}

/// A page the model could not read, with the text it had before.
struct FailedPageView: View {
    let notebook: NotebookRef
    let page: PageRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Surface {
                VStack(alignment: .leading, spacing: 8) {
                    Label(L("Texterkennung fehlgeschlagen"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.warm).font(.callout.weight(.semibold))
                    if let e = page.error { Text(e).font(.caption).foregroundStyle(.secondary) }
                    Text(page.waitsForRecognition
                         ? L("Wird beim nächsten Abgleich automatisch erneut versucht.")
                         : L("Nach %ld Versuchen wird nicht mehr automatisch erneut versucht.", PageRecord.automaticAttempts))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(L("Erneut versuchen")) { AppModel.shared.rerecognize(notebookID: notebook.id, page: page.index) }
                        .controlSize(.small)
                }
            }
            if page.ocrText != nil { BlockStack(notebook: notebook, page: page) }
        }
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
                // The system's own spinner. No endless SwiftUI animation here or in the waiting pages: a
                // notebook being read has dozens of them, and scrolling through it stood still for seconds.
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(L("Die KI liest diese Seite …"))
                }
                .font(.caption).foregroundStyle(Theme.accent)
            } else if page.ocrText != nil {
                BlockStack(notebook: notebook, page: page).opacity(0.55)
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

/// The text of a page that is not in its final state (being read again, reading failed). Finished pages are
/// native views: `PageView`.
struct BlockStack: View {
    let notebook: NotebookRef
    let page: PageRecord

    var body: some View {
        VStack(alignment: .leading, spacing: PageLayout.spacing) {
            ForEach(Array(PageTextStyle.parts(page.text).enumerated()), id: \.offset) { _, part in
                view(for: part)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(for part: PageTextStyle.Part) -> some View {
        switch part {
        case .text(let blocks):
            PageText(text: PageTextStyle.attributed(blocks))
        case .quote(let blocks):
            PageText(text: PageTextStyle.attributed(blocks))
                .padding(.leading, PageLayout.quote)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Theme.accent.opacity(0.6)).frame(width: 3)
                }
        case .table(let rows):
            TableBlock(rows: rows, misspelled: [])
        case .figure(let id):
            FigureView(page: page, figureID: id)
        case .gap:
            Color.clear.frame(height: PageLayout.blank)
        }
    }
}

struct TableBlock: View {
    let rows: [[String]]
    let misspelled: Set<String>
    var edit: (() -> Void)?

    var body: some View {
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
            let ask = { checker.requestChecking(of: text, range: NSRange(location: 0, length: (text as NSString).length),
                                        types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                                        options: nil, inSpellDocumentWithTag: tag) { @Sendable _, results, _, _ in
                // called on a background queue: must not be isolated to the main actor
                cont.resume(returning: results)
            } }
            _ = PerfTest.timed("spelling", ask)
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
