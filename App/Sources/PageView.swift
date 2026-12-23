import AppKit
import KSSCore
import SwiftUI

/// What the reader shows of one page. Not the whole notebook: a change on another page must not count
/// as a change of this one.
struct PageContent: Equatable {
    let notebook: NotebookRef
    let page: PageRecord
    let isLast: Bool
    /// "Page 2" above the text.
    let labels: Bool
    /// Version of the learned words and rules – pages check their spelling again when it changes.
    var vocabulary: Int
    let highlighted: Bool
}

/// The measures of a page, known without building it: the length of a notebook is right from the start
/// and nothing moves while scrolling.
enum PageLayout {
    static let margin: CGFloat = 6, header: CGFloat = 24, gap: CGFloat = 12, spacing: CGFloat = 4
    static let quote: CGFloat = 13, blank: CGFloat = 14
    /// Line to the next page with the room around it.
    static let divider: CGFloat = 45

    static func total(body: CGFloat, isLast: Bool) -> CGFloat {
        margin + header + gap + body + (isLast ? 0 : divider) + margin
    }

    static func stacked(_ heights: [CGFloat]) -> CGFloat {
        heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1))
    }

    /// A sketch, centred, at the width it has on the paper: size of the card, and height with the room around it.
    static func figure(_ figure: Figure?, width: CGFloat) -> (card: CGSize, height: CGFloat) {
        guard let figure, figure.imageFile != nil else { return (.zero, 16) }
        let share = CGFloat(min(1, max(0.32, figure.box.width * 1.05)))
        let aspect = CGFloat(max(0.2, figure.box.width / max(0.01, figure.box.height) * 0.707))
        let w: CGFloat = min(width, Theme.readingWidth * share)
        let h: CGFloat = (max(20, w - 20) / aspect).rounded() + 20
        return (CGSize(width: w, height: h), h + 12)
    }

    /// The exact height of a page of text; nil when it takes the real thing to know (tables, pages being
    /// read). For any thread.
    static func height(of page: PageRecord, isLast: Bool, width: CGFloat) -> CGFloat? {
        guard page.status == .recognized else { return nil }
        var heights: [CGFloat] = []
        for part in PageTextStyle.parts(page.text) {
            switch part {
            case .text(let blocks): heights.append(textHeight(PageTextStyle.attributed(blocks), width: width))
            case .quote(let blocks): heights.append(textHeight(PageTextStyle.attributed(blocks), width: width - quote))
            case .figure(let id): heights.append(figure(page.figures.first { $0.id == id }, width: width).height)
            case .gap: heights.append(blank)
            case .table: return nil
            }
        }
        return ceil(total(body: stacked(heights), isLast: isLast))
    }

    private static func textHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        // A tick box is lower than its line and a tab follows it: a letter in its place is just as high.
        // The real one may be on the screen at this moment and belongs to the main thread.
        let copy = NSMutableAttributedString(attributedString: text)
        var boxes: [NSRange] = []
        copy.enumerateAttribute(.attachment, in: NSRange(location: 0, length: copy.length)) { value, range, _ in
            if value != nil { boxes.append(range) }
        }
        for r in boxes {
            copy.removeAttribute(.attachment, range: r)
            copy.mutableString.replaceCharacters(in: r, with: String(repeating: "x", count: r.length))
        }
        let storage = NSTextStorage(attributedString: copy), manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        return ceil(manager.usedRect(for: container).height)
    }
}

// MARK: - spelling and suggestions, worked out beforehand

struct PageLook: Equatable, Sendable {
    var misspelled: Set<String> = []
    var suggestions: [WordSuggestion] = []
}

enum PageLooks {
    private final class Box { let value: PageLook; init(_ v: PageLook) { value = v } }
    private static let cache: NSCache<NSString, Box> = { let c = NSCache<NSString, Box>(); c.countLimit = 2000; return c }()

    static func known(_ text: String, vocabulary: Int) -> PageLook? {
        cache.object(forKey: "\(vocabulary)|\(text)" as NSString)?.value
    }

    /// Everything that takes time: spelling, comparing with the learned words, and the finished text.
    static func prepare(_ text: String, vocabulary: Int, profile: LearningProfile) async {
        let unknown = await SpellService.misspelled(in: text)
        guard !Task.isCancelled else { return }
        // words from the personal vocabulary are not spelling mistakes
        // … and neither are the abbreviations of Bible passages ("Röm 8,28")
        let words = unknown.subtracting(profile.vocabulary.map { $0.word.lowercased() }).subtracting(BibleRefs.words(in: text))
        let look = PageLook(misspelled: words, suggestions: suggestions(in: text, misspelled: words, profile: profile))
        for part in PageTextStyle.parts(text) {
            switch part {
            case .text(let blocks), .quote(let blocks): _ = PageTextStyle.marks(blocks, misspelled: words)
            default: break
            }
        }
        _ = BibleRefsCache.passages(in: text)
        cache.setObject(Box(look), forKey: "\(vocabulary)|\(text)" as NSString)
    }

    /// Unknown words that are probably a misreading of a word from the personal vocabulary.
    private static func suggestions(in text: String, misspelled: Set<String>, profile: LearningProfile) -> [WordSuggestion] {
        var seen = Set<String>()
        // learned corrections that are only suggested (valid words in a matching context, misreadings seen once)
        var out: [WordSuggestion] = profile.ruleSuggestions(in: text).compactMap { s in
            seen.insert(s.word).inserted ? WordSuggestion(word: s.word, replacement: s.replacement) : nil
        }
        guard !misspelled.isEmpty, !profile.vocabulary.isEmpty else { return Array(out.prefix(8)) }
        for raw in text.split(whereSeparator: { $0.isWhitespace }) {
            let w = raw.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
            guard misspelled.contains(w.lowercased()), seen.insert(w).inserted,
                  let r = profile.suggestion(for: w) else { continue }
            out.append(WordSuggestion(word: w, replacement: r))
        }
        return Array(out.prefix(8))
    }
}

// MARK: - rows of the reader

/// What stands at one place of the reader. Its frame is set by the reader, its height depends on the width only.
protocol ReaderRow: NSView {
    func height(for width: CGFloat) -> CGFloat
}

/// SwiftUI content as wide as its frame that reports when its height changes.
final class HostedRow: NSView, ReaderRow {
    private struct Root: View {
        let content: AnyView
        let resized: (CGSize) -> Void

        var body: some View {
            content
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { resized($0) }
                .frame(maxHeight: .infinity, alignment: .top)
                .environment(AppModel.shared)
                .tint(Theme.accent)
        }
    }

    private let host: NSHostingController<Root>
    private var measured: (width: CGFloat, height: CGFloat)?
    private let resized: () -> Void
    override var isFlipped: Bool { true }

    init<V: View>(_ content: V, resized: @escaping () -> Void) {
        self.resized = resized
        host = NSHostingController(rootView: Root(content: AnyView(content), resized: { _ in }))
        super.init(frame: .zero)
        host.sizingOptions = []       // frames are set here; the content never sizes the window
        host.safeAreaRegions = []     // the toolbar above is the scroll view's business
        show(content)
        addSubview(host.view)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show<V: View>(_ content: V) {
        measured = nil
        host.rootView = Root(content: AnyView(content)) { [weak self] size in
            // reported during SwiftUI's layout: act on it afterwards
            DispatchQueue.main.async { self?.reported(size) }
        }
    }

    /// For the automatic tests: measure again.
    func forget() { measured = nil }

    private func reported(_ size: CGSize) {
        // a report from before the last change of width says nothing any more
        guard abs(size.width - bounds.width) < 1, abs(ceil(size.height) - height(for: bounds.width)) > 0.5 else { return }
        measured = (bounds.width, ceil(size.height))
        resized()
    }

    func height(for width: CGFloat) -> CGFloat {
        if let measured, measured.width == width { return measured.height }
        // Height 0 on purpose: the content fills whatever height it is offered (`maxHeight: .infinity`), so a
        // generous offer would come back as the answer and push the next page out of sight. Offered
        // nothing, it answers with the height of its content.
        let h = ceil(host.sizeThatFits(in: CGSize(width: width, height: 0)).height)
        measured = (width, h)
        return h
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        host.view.frame = bounds
    }
}

extension PageText.TextView: ReaderRow {}

/// A blank line next to a sketch or table.
private final class GapRow: NSView, ReaderRow {
    func height(for width: CGFloat) -> CGFloat { PageLayout.blank }
}

private final class QuoteRow: NSView, ReaderRow {
    let text = PageText.TextView.make()
    private let bar = NSView()
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(Theme.accent).withAlphaComponent(0.6).cgColor
        bar.layer?.cornerRadius = 1.5
        addSubview(bar)
        addSubview(text)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func height(for width: CGFloat) -> CGFloat { text.height(for: width - PageLayout.quote) }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        bar.frame = NSRect(x: 0, y: 0, width: 3, height: newSize.height)
        text.frame = NSRect(x: PageLayout.quote, y: 0, width: max(0, newSize.width - PageLayout.quote), height: newSize.height)
    }
}

/// A cropped sketch on a white card. Its size comes from the place it has on the paper, so nothing moves
/// when the picture arrives.
final class FigureCard: NSView, ReaderRow {
    private final class Picture: NSView {
        var image: CGImage? { didSet { needsDisplay = true } }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            layer?.contentsGravity = .resizeAspect
            layer?.contents = image
        }
    }
    private final class Card: NSView {
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            layer?.backgroundColor = NSColor.white.cgColor
            layer?.cornerRadius = 10
            layer?.cornerCurve = .continuous
        }
    }

    private let card = Card(), picture = Picture()
    private var missing: NSTextField?
    private var figure: Figure?
    private var file: URL?
    private var loaded = ""
    private var loading: Task<Void, Never>?
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        card.wantsLayer = true
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.08)
        shadow.shadowBlurRadius = 6
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        card.shadow = shadow
        card.addSubview(picture)
        addSubview(card)
        card.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(enlarge)))
        card.toolTip = L("Klicken zum Vergrößern")
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.image)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ page: PageRecord, id: Int) {
        figure = page.figures.first { $0.id == id }
        card.setAccessibilityLabel(L("Grafik %ld", id))
        guard let figure, let name = figure.imageFile else {
            card.isHidden = true
            if missing == nil {
                let label = NSTextField(labelWithString: L("Grafik %ld", id))
                label.font = .preferredFont(forTextStyle: .caption1)
                label.textColor = .secondaryLabelColor
                addSubview(label)
                missing = label
            }
            return
        }
        card.isHidden = false
        missing?.removeFromSuperview(); missing = nil
        let url = AppModel.shared.store.url(for: name)
        file = url
        let version = "\(name)|\(page.imageHash)|\(figure.box.x0),\(figure.box.y0),\(figure.box.x1),\(figure.box.y1)"
        guard version != loaded else { return }
        loaded = version
        loading?.cancel()
        loading = Task { [weak self] in
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            let image = await ImageCache.shared.image(at: url, maxPixel: Int(900 * scale))
            guard !Task.isCancelled else { return }
            self?.picture.image = image
        }
        needsLayout = true
    }

    func height(for width: CGFloat) -> CGFloat { PageLayout.figure(figure, width: width).height }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        arrange()
    }

    override func layout() {
        super.layout()
        arrange()
    }

    private func arrange() {
        let size = PageLayout.figure(figure, width: bounds.width).card
        card.frame = NSRect(x: ((bounds.width - size.width) / 2).rounded(), y: 6, width: size.width, height: size.height)
        picture.frame = card.bounds.insetBy(dx: 10, dy: 10)
        missing?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 16)
        // without a path the shadow is worked out from the pixels, on every frame
        card.layer?.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: 10, cornerHeight: 10, transform: nil)
    }

    @objc private func enlarge() {
        guard let file else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 720, height: 520)
        popover.contentViewController = NSHostingController(rootView: ZoomableImage(url: file).frame(width: 720, height: 520))
        popover.show(relativeTo: card.bounds, of: card, preferredEdge: .maxY)
    }
}

/// The same sketch between SwiftUI content (pages being read again).
struct FigureView: NSViewRepresentable {
    let page: PageRecord
    let figureID: Int

    func makeNSView(context: Context) -> FigureCard { FigureCard() }
    func updateNSView(_ view: FigureCard, context: Context) { view.show(page, id: figureID) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FigureCard, context: Context) -> CGSize? {
        let w = min(max(proposal.width ?? Theme.readingWidth, 40), 4000)
        return CGSize(width: w, height: nsView.height(for: w))
    }
}

/// Small capsule above a page ("corrected", "3 hints" …). A picture drawn once per text: symbols are slow
/// to draw, and every page has some.
final class PillButton: NSView {
    private let text: String, symbol: String
    private let tint: NSColor
    private let pressed: ((PillButton) -> Void)?
    private var down = false { didSet { if down != oldValue { needsDisplay = true } } }

    private static let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .medium)
    private static var pictures: [String: CGImage] = [:]
    private static var sizes: [String: NSSize] = [:]

    init(_ text: String, symbol: String, tint: NSColor, help: String? = nil, pressed: ((PillButton) -> Void)? = nil) {
        self.text = text
        self.symbol = symbol
        self.tint = tint
        self.pressed = pressed
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        toolTip = help
        setAccessibilityElement(true)
        setAccessibilityRole(pressed == nil ? .staticText : .button)
        setAccessibilityLabel(text)
        if pressed == nil { setAccessibilityValue(text) }
        let key = symbol + "|" + text
        if let known = Self.sizes[key] {
            frame.size = known
        } else {
            let words = self.label.size(), sign = self.icon?.size.width ?? -4
            frame.size = NSSize(width: ceil(words.width + sign) + 4 + 14, height: ceil(words.height) + 4)
            Self.sizes[key] = frame.size
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var label: NSAttributedString { NSAttributedString(string: text, attributes: [.font: Self.font, .foregroundColor: tint]) }
    private var icon: NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: Self.font.pointSize, weight: .medium, scale: .small).applying(.init(paletteColors: [tint])))
    }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let key = "\(symbol)|\(text)|\(dark)|\(scale)|\(down)"
        if Self.pictures[key] == nil {
            if Self.pictures.count > 400 { Self.pictures = [:] }
            effectiveAppearance.performAsCurrentDrawingAppearance { Self.pictures[key] = picture(scale) }
        }
        layer?.contentsScale = scale
        layer?.contents = Self.pictures[key]
    }

    private func picture(_ scale: CGFloat) -> CGImage? {
        let size = bounds.size
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        tint.withAlphaComponent(down ? 0.24 : 0.12).setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: size.height / 2, yRadius: size.height / 2).fill()
        var x: CGFloat = 7
        if let icon {
            icon.draw(in: NSRect(x: x, y: ((size.height - icon.size.height) / 2).rounded(), width: icon.size.width, height: icon.size.height))
            x += icon.size.width + 4
        }
        label.draw(at: NSPoint(x: x, y: 2))
        return ctx.makeImage()
    }

    // MARK: a button as any other

    override func mouseDown(with event: NSEvent) { if pressed == nil { super.mouseDown(with: event) } else { down = true } }
    override func mouseUp(with event: NSEvent) {
        guard down else { return super.mouseUp(with: event) }
        down = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { pressed?(self) }
    }
    override func accessibilityPerformPress() -> Bool { pressed?(self); return pressed != nil }
    override var acceptsFirstResponder: Bool { pressed != nil && NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func keyDown(with event: NSEvent) { if event.keyCode == 49, let pressed { pressed(self) } else { super.keyDown(with: event) } }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill() }
}

private final class ActionItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(perform_), keyEquivalent: "")
        target = self
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    @objc private func perform_() { run() }
}

// MARK: - a page

/// One page in the reader. Text, labels and sketches are plain AppKit views: building one is a matter of a
/// millisecond or two, less than a frame. SwiftUI takes over where it is worth it – while editing, for
/// tables, for pages being read.
final class PageView: NSView, ReaderRow {
    private(set) var content: PageContent
    private var look: PageLook
    /// The height changed for a reason of its own (the editor grew, a table was laid out).
    var resized: (() -> Void)?
    /// Whether the reader is moving: nothing that can wait is built then.
    var isMoving: () -> Bool = { false }

    private var parts: [(part: Part, view: ReaderRow)] = []
    private var pills: [PillButton] = []
    private var pageLabel: NSTextField?
    private var line: NSBox?
    private var glow: NSView?
    private var actions: NSHostingView<PageActions>?
    private var hovering = false
    private var draft: PageDraft?
    private var popover: NSPopover?
    private var model: AppModel { AppModel.shared }
    private var page: PageRecord { content.page }
    override var isFlipped: Bool { true }

    private enum Part: Equatable {
        case text([MDBlock]), quote([MDBlock]), figure(Int), gap, table([[String]]), editor, pending, failed
    }

    init(_ content: PageContent, resized: @escaping () -> Void, isMoving: @escaping () -> Bool) {
        self.content = content
        self.resized = resized
        self.isMoving = isMoving
        look = PageLooks.known(content.page.text, vocabulary: content.vocabulary) ?? PageLook()
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        buildParts()
        buildHeader()
        showHighlight()
        if NSWorkspace.shared.isVoiceOverEnabled { showActions() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ new: PageContent) {
        guard new != content else { return }
        let old = content
        content = new
        // only the learned words changed: the look comes when it is ready
        var same = new
        same.vocabulary = old.vocabulary
        if same == old { return }
        if let known = PageLooks.known(new.page.text, vocabulary: new.vocabulary) { look = known }
        else if new.page.text != old.page.text { look = PageLook() }
        if new.highlighted != old.highlighted { showHighlight() }
        buildParts()
        buildHeader()
        refreshActions()
        arrange()
    }

    /// Spelling and suggestions are ready. The text stays as high as it was.
    func applyLook() {
        guard let known = PageLooks.known(page.text, vocabulary: content.vocabulary), known != look else { return }
        let before = height(for: bounds.width)
        look = known
        buildParts()
        buildHeader()
        arrange()
        if height(for: bounds.width) != before { resized?() }   // a table: its cells are laid out again
    }

    // MARK: body

    private func wantedParts() -> [Part] {
        if draft != nil { return [.editor] }
        switch page.status {
        case .pending: return [.pending]
        case .failed: return [.failed]
        case .recognized:
            return PageTextStyle.parts(page.text).map {
                switch $0 {
                case .text(let b): return .text(b)
                case .quote(let b): return .quote(b)
                case .figure(let id): return .figure(id)
                case .table(let rows): return .table(rows)
                case .gap: return .gap
                }
            }
        }
    }

    /// Views that show the same kind of thing at the same place are kept: a ticked box does not flicker.
    private func buildParts() {
        let wanted = wantedParts()
        var new: [(Part, ReaderRow)] = []
        for (i, part) in wanted.enumerated() {
            let old = i < parts.count ? parts[i].view : nil
            let view = fill(part, old)
            if view !== old { old?.removeFromSuperview(); addSubview(view) }
            new.append((part, view))
        }
        if parts.count > wanted.count { parts[wanted.count...].forEach { $0.view.removeFromSuperview() } }
        parts = new.map { (part: $0.0, view: $0.1) }
    }

    private func fill(_ part: Part, _ old: ReaderRow?) -> ReaderRow {
        switch part {
        case .text(let blocks):
            let v = old as? PageText.TextView ?? PageText.TextView.make()
            show(blocks, in: v)
            v.tick = { [weak self] in self?.tick(line: $0) }
            return v
        case .quote(let blocks):
            let v = old as? QuoteRow ?? QuoteRow()
            show(blocks, in: v.text)
            return v
        case .figure(let id):
            let v = old as? FigureCard ?? FigureCard()
            v.show(page, id: id)
            return v
        case .gap:
            return old as? GapRow ?? GapRow()
        case .table(let rows):
            return hosted(TableBlock(rows: rows, misspelled: look.misspelled) { [weak self] in self?.startEditing() }, old)
        case .editor:
            guard let draft else { return GapRow() }
            if let old = old as? HostedRow, old.identifier == Self.editorID { return old }   // keeps the cursor
            let v = hosted(EditorBlock(draft: draft), nil)
            v.identifier = Self.editorID
            return v
        case .pending:
            return hosted(PendingPageView(notebook: content.notebook, page: page, waitingText: waitingText, live: model.live), old)
        case .failed:
            return hosted(FailedPageView(notebook: content.notebook, page: page), old)
        }
    }

    private static let editorID = NSUserInterfaceItemIdentifier("editor")

    private func hosted<V: View>(_ view: V, _ old: ReaderRow?) -> HostedRow {
        if let old = old as? HostedRow, old.identifier != Self.editorID { old.show(view); return old }
        return HostedRow(view) { [weak self] in
            self?.arrange()
            self?.resized?()
        }
    }

    private func show(_ blocks: [MDBlock], in view: PageText.TextView) {
        view.show(PageTextStyle.attributed(blocks))
        view.mark(PageTextStyle.marks(blocks, misspelled: look.misspelled))
        view.edit = { [weak self] in self?.startEditing() }
    }

    private func tick(line: Int) {
        guard let item = Tasks.items(in: page, notebookID: content.notebook.id, notebookTitle: content.notebook.title)
            .first(where: { $0.line == line }) else { return }
        model.setTask(item, done: !item.done)
    }

    private var waitingText: String {
        let policy = AppModel.recognitionPolicy(modelID: model.settings.modelID)
        return policy.0 ? L("Wartet auf Texterkennung") : policy.1
    }

    // MARK: header

    private func buildHeader() {
        let wantsLabel = content.notebook.pageCount > 1 && content.labels
        if wantsLabel, pageLabel == nil {
            let l = NSTextField(labelWithString: "")
            addSubview(l)
            pageLabel = l
        } else if !wantsLabel {
            pageLabel?.removeFromSuperview(); pageLabel = nil
        }
        pageLabel?.attributedStringValue = NSAttributedString(string: L("Seite %ld", page.index + 1).uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .semibold),
            .kern: 0.6, .foregroundColor: NSColor.tertiaryLabelColor])
        pageLabel?.sizeToFit()

        pills.forEach { $0.removeFromSuperview() }
        pills = []
        if page.isCorrected { pills.append(PillButton(L("korrigiert"), symbol: "pencil.line", tint: .systemBlue)) }
        if draft == nil {
            let learned = (page.autoFixes ?? []).reduce(0) { $0 + $1.count }, suggested = look.suggestions.count
            if learned > 0 || suggested > 0 {
                pills.append(PillButton(learned > 0 ? L("%ld gelernt", learned) : suggested == 1 ? L("1 Vorschlag") : L("%ld Vorschläge", suggested),
                                        symbol: "brain.head.profile", tint: NSColor(Theme.accent),
                                        help: L("Automatisch korrigiert oder vorgeschlagen – aus deinen früheren Korrekturen gelernt")) { [weak self] in
                    self?.showLearned(from: $0)
                })
            }
            if page.status == .recognized {
                let refs = BibleRefsCache.passages(in: page.text)
                if !refs.isEmpty {
                    pills.append(PillButton(refs.count == 1 ? refs[0].display(english: Loc.current == "en") : L("%ld Bibelstellen", refs.count),
                                            symbol: "book.closed", tint: .systemBrown, help: L("Bibelstellen auf dieser Seite")) { [weak self] in
                        self?.showPassages(refs, from: $0)
                    })
                }
            }
            if !look.misspelled.isEmpty {
                let n = look.misspelled.count
                pills.append(PillButton(n == 1 ? L("1 Hinweis") : L("%ld Hinweise", n), symbol: "textformat.abc.dottedunderline", tint: .systemRed,
                                        help: L("Mögliche Rechtschreibfehler – Doppelklick zum Korrigieren")))
            }
        }
        pills.forEach(addSubview)

        if !content.isLast, line == nil {
            let l = NSBox()
            l.boxType = .separator
            addSubview(l)
            line = l
        } else if content.isLast {
            line?.removeFromSuperview(); line = nil
        }
    }

    private func showLearned(from pill: PillButton) {
        guard let nb = model.notebook(content.notebook.id) else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        let shown = Binding<Bool>(get: { [weak popover] in popover?.isShown ?? false }, set: { [weak popover] in if !$0 { popover?.close() } })
        popover.contentViewController = NSHostingController(rootView:
            LearnedFixesPopover(notebook: nb, page: page, suggestions: look.suggestions, isPresented: shown).environment(model).tint(Theme.accent))
        popover.show(relativeTo: pill.bounds, of: pill, preferredEdge: .maxY)
        self.popover = popover
    }

    /// The Bible passages of the page: opens them in Logos and shows sermons on the same passages.
    private func showPassages(_ refs: [BibleRange], from pill: PillButton) {
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: L("In Logos öffnen")))
        for r in refs { menu.addItem(ActionItem(r.display(english: Loc.current == "en")) { BibleLinks.open(r) }) }
        let sermons = model.sermons.sermons.filter { s in
            let p = s.passages
            return refs.contains { r in p.contains { $0.overlaps(r) } }
        }
        if !sermons.isEmpty {
            menu.addItem(.sectionHeader(title: L("Predigten zu diesen Stellen")))
            for s in sermons.prefix(6) {
                menu.addItem(ActionItem(s.title) { AppModel.shared.selectedSermonID = s.id; AppModel.shared.sidebar = .sermons })
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: pill.bounds.maxY + 4), in: pill)
    }

    // MARK: buttons at the right, once the pointer rests on the page

    override func mouseEntered(with event: NSEvent) { pointerCame() }

    func pointerCame() {
        hovering = true
        waitForRest()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(pointerRests), object: nil)
        fadeActions()
    }

    private func waitForRest() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(pointerRests), object: nil)
        perform(#selector(pointerRests), with: nil, afterDelay: 0.1)
    }

    /// Pages running past under the pointer build nothing.
    @objc private func pointerRests() {
        guard hovering, window != nil else { return }
        if isMoving() { waitForRest(); return }
        showActions()
        fadeActions()
    }

    private func showActions() {
        guard actions == nil, draft != nil || page.status == .recognized else { return }
        let v = NSHostingView(rootView: PageActions(page: page, editing: draft != nil, view: self))
        v.sizingOptions = [.intrinsicContentSize]
        v.safeAreaRegions = []
        v.alphaValue = draft != nil || NSWorkspace.shared.isVoiceOverEnabled ? 1 : 0
        addSubview(v)
        actions = v
        arrange()
    }

    private func refreshActions() {
        guard let actions else { return }
        if draft == nil, page.status != .recognized { actions.removeFromSuperview(); self.actions = nil; return }
        actions.rootView = PageActions(page: page, editing: draft != nil, view: self)
        fadeActions()
    }

    private func fadeActions() {
        guard let actions else { return }
        let alpha: CGFloat = hovering || draft != nil || NSWorkspace.shared.isVoiceOverEnabled ? 1 : 0
        guard actions.alphaValue != alpha else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; actions.animator().alphaValue = alpha }
    }

    // MARK: layout

    func height(for width: CGFloat) -> CGFloat {
        ceil(PageLayout.total(body: PageLayout.stacked(parts.map { $0.view.height(for: width) }), isLast: content.isLast))
    }

    /// For the automatic tests: the parts that are not as high as they were taken to be.
    func wrongParts() -> [String] {
        parts.enumerated().compactMap { i, p in
            let before = p.view.height(for: bounds.width)
            (p.view as? PageText.TextView)?.forget()
            (p.view as? QuoteRow)?.text.forget()
            (p.view as? HostedRow)?.forget()
            let now = p.view.height(for: bounds.width)
            return now == before ? nil : "part \(i) \(type(of: p.view)) \(Int(before)) → \(Int(now))"
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { arrange() }
    }

    private func arrange() {
        let w = bounds.width
        guard w > 0 else { return }
        var right = w
        if let actions {
            let size = actions.fittingSize
            actions.frame = NSRect(x: w - size.width, y: PageLayout.margin + ((PageLayout.header - size.height) / 2).rounded(), width: size.width, height: size.height)
            if draft != nil { right = w - size.width - 8 }
        }
        var x: CGFloat = 0
        var row: [NSView] = pills
        if let pageLabel { row.insert(pageLabel, at: 0) }
        for v in row {
            let s = v.frame.size
            v.frame.origin = NSPoint(x: x, y: PageLayout.margin + ((PageLayout.header - s.height) / 2).rounded())
            v.isHidden = x > 0 && x + s.width > right   // no room in a narrow column
            x += s.width + 8
        }
        var y = PageLayout.margin + PageLayout.header + PageLayout.gap
        for (_, v) in parts {
            let f = NSRect(x: 0, y: y, width: w, height: v.height(for: w))
            if v.frame != f { v.frame = f }
            y = f.maxY + PageLayout.spacing
        }
        if !parts.isEmpty { y -= PageLayout.spacing }
        line?.frame = NSRect(x: 0, y: y + PageLayout.gap + 22, width: w, height: 1)
        glow?.frame = bounds.insetBy(dx: -14, dy: -4)
    }

    /// The page jumped to glows softly for a moment.
    private func showHighlight() {
        if content.highlighted, glow == nil {
            let g = NSView(frame: bounds.insetBy(dx: -14, dy: -4))
            g.wantsLayer = true
            g.layer?.backgroundColor = NSColor(Theme.accent).withAlphaComponent(0.10).cgColor
            g.layer?.cornerRadius = 12
            g.layer?.cornerCurve = .continuous
            g.alphaValue = 0
            addSubview(g, positioned: .below, relativeTo: subviews.first)
            glow = g
        }
        guard let glow else { return }
        let on = content.highlighted
        NSAnimationContext.runAnimationGroup { $0.duration = on ? 0.2 : 0.7; glow.animator().alphaValue = on ? 1 : 0 }
    }

    // MARK: actions

    func startEditing() {
        guard page.status != .pending, draft == nil else { return }
        let id = content.notebook.id, index = page.index
        draft = PageDraft(page.text) { AppModel.shared.activeEdit = (id, index, $0) }
        model.activeEdit = (id, index, page.text)   // the reader keeps this page
        editingChanged()
    }

    func cancelEditing() {
        draft = nil
        model.activeEdit = nil
        editingChanged()
    }

    func saveEditing() {
        guard let text = draft?.text else { return }
        cancelEditing()
        guard text != page.text else { return }
        let id = content.notebook.id, index = page.index
        Task { await AppModel.shared.saveCorrection(notebookID: id, page: index, text: text) }
    }

    private func editingChanged() {
        buildParts()
        buildHeader()
        if actions == nil { showActions() } else { refreshActions() }
        arrange()
        resized?()
    }

    func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AppModel.pageText(page), forType: .string)
        model.toast(L("Text kopiert"), symbol: "doc.on.doc")
    }

    func showOriginal() { model.showOriginal(page: page.index) }
    func readAgain() { model.rerecognize(notebookID: content.notebook.id, page: page.index) }
    func revert() {
        let id = content.notebook.id, index = page.index
        Task { await AppModel.shared.revertCorrection(notebookID: id, page: index) }
    }
}

/// The text being edited.
@Observable final class PageDraft {
    var text: String { didSet { changed(text) } }
    var height: CGFloat = 160
    @ObservationIgnored private let changed: (String) -> Void
    init(_ text: String, changed: @escaping (String) -> Void) { self.text = text; self.changed = changed }
}

private struct EditorBlock: View {
    @Bindable var draft: PageDraft

    var body: some View {
        PageEditor(text: $draft.text, height: $draft.height)
            .frame(height: draft.height)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent.opacity(0.5), lineWidth: 1))
    }
}

struct PageActions: View {
    let page: PageRecord
    let editing: Bool
    weak var view: PageView?

    var body: some View {
        Group {
            if editing {
                HStack(spacing: 8) {
                    Button(L("Abbrechen")) { view?.cancelEditing() }
                        .keyboardShortcut(.cancelAction)
                    Button(L("Fertig")) { view?.saveEditing() }
                        .keyboardShortcut("s", modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .help(L("Sichern (⌘S oder ⌘↩)"))
                        .background {   // ⌘↩ saves as well
                            Button("") { view?.saveEditing() }.keyboardShortcut(.return, modifiers: .command).hidden()
                        }
                }
            } else {
                HStack(spacing: 2) {
                    iconButton("pencil", L("Bearbeiten (Doppelklick)")) { view?.startEditing() }
                    iconButton("doc.on.doc", L("Text kopieren")) { view?.copyText() }
                    iconButton("photo", L("Original zeigen")) { view?.showOriginal() }
                    Menu {
                        Button(L("Seite neu erkennen")) { view?.readAgain() }
                        if page.isCorrected { Button(L("Korrekturen zurücksetzen")) { view?.revert() } }
                        if let m = page.model, let d = page.recognizedAt {
                            Divider()
                            Text(L("Erkannt mit %@, %@", m, d.formatted(date: .abbreviated, time: .shortened)))
                        }
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
            }
        }
        .fixedSize()
        .tint(Theme.accent)
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 24, height: 22) }
            .buttonStyle(.borderless)
            .help(help)
    }
}
