import AppKit
import KSSCore
import SwiftUI

/// The pages of a notebook in a native scroll view. Only what is in sight (and a little around it) is
/// built; everything else is just a height. That keeps opening a notebook, scrolling and switching
/// equally fast for one page and for three hundred.
///
/// Laid out by hand instead of with a LazyVStack: that one re-estimates the heights of its rows while
/// they render and could loop until AppKit gave up – a crash in earlier versions. Here a page's height
/// never depends on its frame, so nothing can feed back.
struct ReaderCanvas: NSViewRepresentable {
    /// nil: out of sight, until a notebook is shown again.
    let notebook: NotebookRecord?
    let pageLabels: Bool
    /// Number of words in the personal vocabulary – pages check their spelling again when it changes.
    let vocabulary: Int
    /// Page to scroll to (from tasks, search, the original).
    let target: Int?

    func makeNSView(context: Context) -> ReaderScrollView { ReaderScrollView() }

    func updateNSView(_ view: ReaderScrollView, context: Context) {
        if view.isHidden != (notebook == nil) { view.isHidden = notebook == nil }
        guard let notebook else { return }
        view.show(notebook, pageLabels: pageLabels, vocabulary: vocabulary, target: target)
    }

    static func dismantleNSView(_ view: ReaderScrollView, coordinator: ()) { view.close() }
}

/// What stands at one place of the canvas, as SwiftUI content as wide as its frame that reports its height.
struct ReaderSlot: View {
    enum Content: Equatable {
        case header(NotebookRecord)
        case page(NotebookRef, PageRecord, isLast: Bool, labels: Bool, vocabulary: Int, highlighted: Bool)
    }
    let content: Content
    let resized: (CGSize) -> Void

    var body: some View {
        Group {
            switch content {
            case .header(let nb):
                ReaderHeader(notebook: nb)
            case .page(let ref, let page, let isLast, let labels, let vocabulary, let highlighted):
                PageSection(notebook: ref, page: page, isLast: isLast, pageLabels: labels, vocabularyVersion: vocabulary,
                            live: AppModel.shared.live, highlighted: highlighted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { resized($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(AppModel.shared)
        .tint(Theme.accent)
    }
}

final class ReaderScrollView: NSScrollView {
    private final class Canvas: NSView {
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }

        /// Page keys and space scroll, once the reader was clicked.
        override func keyDown(with event: NSEvent) {
            guard let scroll = enclosingScrollView as? ReaderScrollView else { return super.keyDown(with: event) }
            switch event.keyCode {
            case 116: scroll.move(pages: -0.9)
            case 121: scroll.move(pages: 0.9)
            case 49: scroll.move(pages: event.modifierFlags.contains(.shift) ? -0.9 : 0.9)
            case 115: scroll.move(pages: -.infinity)
            case 119: scroll.move(pages: .infinity)
            default: super.keyDown(with: event)
            }
        }
    }

    private struct Item {
        private(set) var content: ReaderSlot.Content
        var height: CGFloat = 0
        var y: CGFloat = 0
        var controller: NSHostingController<ReaderSlot>?
        /// Fingerprint of the text, and the bytes per line (-1: a drawing) – read once, enough to guess the
        /// height for any width.
        private(set) var key = 0
        private(set) var lines: [Int32] = []

        init(_ content: ReaderSlot.Content) { self.content = content; read() }
        mutating func set(_ new: ReaderSlot.Content) { content = new; read() }
        var pageIndex: Int? { if case .page(_, let p, _, _, _, _) = content { return p.index } else { return nil } }

        private mutating func read() {
            lines = []
            guard case .page(let ref, let p, let isLast, _, _, _) = content else { key = 0; return }
            var hash: UInt64 = 14695981039346656037   // FNV-1a over the bytes: strings hash slowly with umlauts
            var length: Int32 = 0, first = false, figure = false
            for byte in p.text.utf8 {
                hash = (hash ^ UInt64(byte)) &* 1099511628211
                if byte == 10 {
                    lines.append(figure ? -1 : length)
                    length = 0; figure = false
                    continue
                }
                if length == 1, first, byte == 91 { figure = true }   // "[[Grafik …]]"
                first = length == 0 && byte == 91
                length += 1
            }
            lines.append(figure ? -1 : length)
            var h = Hasher()
            h.combine(hash); h.combine(p.status); h.combine(isLast); h.combine(ref.pageCount)
            key = h.finalize()
        }
    }

    private let canvas = Canvas()
    private var items: [Item] = []
    private var notebookID: String?
    private var notebook: NotebookRecord?
    private var labels = false, vocabulary = 0
    private var contentWidth: CGFloat = 0
    private var laidOutSize = NSSize.zero
    private var fillScheduled = false
    private var widthChanged = Date.distantPast
    private var visiblePage: Int?
    private var preparing: Task<Void, Never>?
    private var flash: Int?
    /// Heights seen before, so a notebook opened again has its exact length at once.
    private static var heights: [String: (key: Int, width: CGFloat, height: CGFloat)] = [:]

    private static let top: CGFloat = 30, bottom: CGFloat = 40
    /// The margin left and right of the text, smaller when there is little room.
    private var side: CGFloat { contentSize.width < 480 ? 24 : 44 }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        hasVerticalScroller = true
        autohidesScrollers = true
        // The paper lies behind this view (ReaderView). With a background of its own, macOS would put a white
        // strip behind the toolbar; without one the strip takes the colour of the paper.
        drawsBackground = false
        documentView = canvas
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: contentView)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: content

    func show(_ nb: NotebookRecord, pageLabels: Bool, vocabulary: Int, target: Int?) {
        if nb.id != notebookID {
            open(nb, pageLabels: pageLabels, vocabulary: vocabulary, target: target)
        } else if nb != notebook || pageLabels != labels || vocabulary != self.vocabulary {
            labels = pageLabels
            self.vocabulary = vocabulary
            notebook = nb
            update(contents(nb))
        }
        if let target, !items.isEmpty {
            // cleared in the next turn: this runs inside a view update
            DispatchQueue.main.async { [self] in
                guard AppModel.shared.scrollTarget == target else { return }
                AppModel.shared.scrollTarget = nil
                jump(to: target)
            }
        }
    }

    private func open(_ nb: NotebookRecord, pageLabels: Bool, vocabulary: Int, target: Int?) {
        keepEdit()
        notebookID = nb.id
        notebook = nb
        labels = pageLabels
        self.vocabulary = vocabulary
        visiblePage = nil
        flash = nil
        items.forEach { $0.controller?.view.removeFromSuperview() }
        items = contents(nb).map { var i = Item($0); i.height = height(of: i); return i }
        place()
        contentView.scroll(to: NSPoint(x: 0, y: -contentInsets.top))
        reflectScrolledClipView(contentView)
        fill(atOnce: 2)   // title and first page now, the rest of the screen in the next moments
        let page = target ?? 0
        DispatchQueue.main.async {
            let model = AppModel.shared
            model.readerVisiblePage = nil
            if model.inspectorPage != page { model.inspectorPage = page }
        }
        preparing?.cancel()
        let texts = nb.pages.map(\.text)
        preparing = Task.detached(priority: .utility) { await PageTextStyle.prepare(texts) }
    }

    /// A correction being typed when another notebook is opened is kept, not lost.
    private func keepEdit() {
        let model = AppModel.shared
        guard let edit = model.activeEdit, edit.notebookID == notebookID else { return }
        let before = notebook?.pages.first { $0.index == edit.page }?.text
        DispatchQueue.main.async {
            model.activeEdit = nil
            if edit.text != before { Task { await model.saveCorrection(notebookID: edit.notebookID, page: edit.page, text: edit.text) } }
        }
    }

    func close() {
        keepEdit()
        preparing?.cancel()
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        fillScheduled = false
        NotificationCenter.default.removeObserver(self)
        items.forEach { $0.controller?.view.removeFromSuperview() }
        items = []
        notebookID = nil
    }

    private func contents(_ nb: NotebookRecord) -> [ReaderSlot.Content] {
        let ref = NotebookRef(id: nb.id, title: nb.title, pageCount: nb.pages.count)
        let last = nb.pages.last?.index
        return [.header(nb)] + nb.pages.map {
            .page(ref, $0, isLast: $0.index == last, labels: labels, vocabulary: vocabulary, highlighted: $0.index == flash)
        }
    }

    /// The same notebook with something changed: only the pages concerned are touched.
    private func update(_ contents: [ReaderSlot.Content]) {
        if contents.count < items.count {
            items[contents.count...].forEach { $0.controller?.view.removeFromSuperview() }
            items.removeSubrange(contents.count...)
        }
        for (i, c) in contents.enumerated() {
            if i >= items.count { var new = Item(c); new.height = height(of: new); items.append(new); continue }
            guard items[i].content != c else { continue }
            items[i].set(c)
            if let host = items[i].controller {
                host.rootView = slot(i)   // reports its new height itself
            } else {
                items[i].height = height(of: items[i])
            }
        }
        place()
        fill()
    }

    // MARK: layout

    override func viewDidUnhide() {
        super.viewDidUnhide()
        needsLayout = true
        fill()
    }

    override func layout() {
        super.layout()
        guard !isHiddenOrHasHiddenAncestor else { return }   // caught up with when shown again
        guard frame.size != laidOutSize else { return }
        laidOutSize = frame.size
        let width = max(200, min(Theme.readingWidth, contentSize.width - 2 * side))
        if width != contentWidth, !items.isEmpty {
            // keep the line being read in place while the window gets narrower
            let anchor = firstVisible()
            let offset = anchor.map { visibleTop - items[$0].y } ?? 0
            contentWidth = width
            widthChanged = Date()
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(resizeEnded), object: nil)
            perform(#selector(resizeEnded), with: nil, afterDelay: 0.35, inModes: [.common])
            let sight = contentView.bounds
            for i in items.indices {
                if let host = items[i].controller {
                    // out of sight: built again when needed, instead of on every step of the resize
                    if !isEdited(i), items[i].y > sight.maxY || items[i].y + items[i].height < sight.minY {
                        host.view.removeFromSuperview()
                        items[i].controller = nil
                        items[i].height = height(of: items[i])
                        continue
                    }
                    items[i].height = measure(host)
                } else {
                    items[i].height = height(of: items[i])
                }
            }
            place()
            if let anchor, offset > 0 { scroll(toY: items[anchor].y + offset) }
        } else {
            contentWidth = width
            place()
        }
        fill()
    }

    @objc private func resizeEnded() { fill() }

    private var visibleTop: CGFloat { contentView.bounds.minY + contentInsets.top }

    private func firstVisible() -> Int? {
        items.firstIndex { $0.y + $0.height > visibleTop + 1 }
    }

    private func place() {
        guard contentWidth > 0 else { return }
        var y = Self.top
        let x = max(side, ((contentSize.width - contentWidth) / 2).rounded())
        for i in items.indices {
            items[i].y = y
            if let v = items[i].controller?.view {
                let f = NSRect(x: x, y: y, width: contentWidth, height: items[i].height)
                if v.frame != f { v.frame = f }
            }
            y += items[i].height + (i == 0 ? 18 : 0)
        }
        let size = NSSize(width: contentSize.width, height: max(y + Self.bottom, contentSize.height - contentInsets.top))
        if canvas.frame.size != size { canvas.setFrameSize(size) }
    }

    /// For the automatic tests: how often something in sight or above it had to move.
    var corrections = 0

    /// Changes the height of one item; what is being read stays where it is.
    private func setHeight(_ i: Int, _ h: CGFloat) {
        let delta = h - items[i].height
        guard abs(delta) > 0.5 else { return }
        let above = items[i].y + items[i].height <= visibleTop + 1
        if items[i].y < contentView.bounds.maxY { corrections += 1 }
        items[i].height = h
        if let p = items[i].pageIndex, let nb = notebookID { Self.heights["\(nb)#\(p)"] = (items[i].key, contentWidth, h) }
        place()
        if above { scroll(toY: visibleTop + delta) }
    }

    private func scroll(toY y: CGFloat) {
        let limit = max(0, canvas.frame.height - contentView.bounds.height)
        contentView.setBoundsOrigin(NSPoint(x: 0, y: min(max(-contentInsets.top, y - contentInsets.top), limit)))
        reflectScrolledClipView(contentView)
    }

    // MARK: building what is in sight

    @objc private func scrolled() {
        guard !items.isEmpty else { return }
        fill()
        // the page at the top of the reader – the original follows it while it is shown
        let y = visibleTop + min(120, contentView.bounds.height / 4)
        let page = items.last { $0.y <= y }?.pageIndex ?? items.dropFirst().first?.pageIndex
        guard page != visiblePage else { return }
        visiblePage = page
        let model = AppModel.shared
        model.readerVisiblePage = page
        // not right after a page was picked in the inspector (a short notebook cannot scroll page 2 to the top)
        guard model.showInspector, let page, Date().timeIntervalSince(model.inspectorPickedAt) > 1.5, model.inspectorPage != page else { return }
        model.inspectorPage = page
    }

    /// Builds the items in sight now, the ones around them one by one when nothing else is to do, and
    /// lets go of those far away.
    private func fill(atOnce: Int = .max) {
        guard contentWidth > 0, !items.isEmpty else { return }
        let sight = contentView.bounds
        guard sight.height > 1 else { return }
        var i = 0, built = 0
        while i < items.count, built < atOnce {   // heights may change on the way: look at each item where it is now
            let top = items[i].y, end = top + items[i].height
            if top > contentView.bounds.maxY { break }
            if end >= contentView.bounds.minY, items[i].controller == nil { build(i); built += 1 }
            i += 1
        }
        let far = sight.insetBy(dx: 0, dy: -4 * sight.height)
        for i in items.indices where items[i].controller != nil {
            guard items[i].y > far.maxY || items[i].y + items[i].height < far.minY, !isEdited(i) else { continue }
            items[i].controller?.view.removeFromSuperview()
            items[i].controller = nil
        }
        scheduleFill()
    }

    private func isEdited(_ i: Int) -> Bool {
        guard let edit = AppModel.shared.activeEdit else { return false }
        return edit.notebookID == notebookID && edit.page == items[i].pageIndex
    }

    /// The next item just out of sight, if one is missing – below first.
    private func nextAhead() -> Int? {
        let sight = contentView.bounds
        func missing(_ from: CGFloat, _ to: CGFloat) -> Int? {
            items.indices.first { items[$0].controller == nil && items[$0].y < to && items[$0].y + items[$0].height > from }
        }
        if let i = missing(sight.minY, sight.maxY) { return i }
        guard Date().timeIntervalSince(widthChanged) > 0.3 else { return nil }   // while resizing only what is in sight
        return missing(sight.maxY, sight.maxY + 1.5 * sight.height) ?? missing(sight.minY - sight.height, sight.minY)
    }

    private func scheduleFill() {
        guard !fillScheduled, nextAhead() != nil else { return }
        fillScheduled = true
        // one per turn of the run loop, also while scrolling
        perform(#selector(fillAhead), with: nil, afterDelay: 0.004, inModes: [.common])
    }

    @objc private func fillAhead() {
        fillScheduled = false
        guard window != nil, !isHidden, let i = nextAhead() else { return }
        build(i)
        scheduleFill()
    }

    private func build(_ i: Int) {
        let host = NSHostingController(rootView: slot(i))
        host.sizingOptions = []       // frames are set here; the content never sizes the window
        host.safeAreaRegions = []     // the toolbar above is the scroll view's business
        items[i].controller = host
        setHeight(i, measure(host))
        host.view.frame = NSRect(x: max(side, ((contentSize.width - contentWidth) / 2).rounded()), y: items[i].y,
                                 width: contentWidth, height: items[i].height)
        canvas.addSubview(host.view)
    }

    private func measure(_ host: NSHostingController<ReaderSlot>) -> CGFloat {
        // Height 0 on purpose: the slot fills whatever height it is offered (`maxHeight: .infinity`), so a
        // generous offer would come back as the answer and push the next page out of sight. Offered
        // nothing, it answers with the height of its content.
        ceil(host.sizeThatFits(in: CGSize(width: contentWidth, height: 0)).height)
    }

    /// For the automatic tests: what is wrong with the layout right now, if anything.
    var problem: String? {
        guard contentWidth > 0, !items.isEmpty else { return "nothing laid out (width \(contentWidth), \(items.count) items)" }
        var end: CGFloat = 0
        for (i, item) in items.enumerated() {
            let inSight = item.y < contentView.bounds.maxY && item.y + item.height > contentView.bounds.minY
            guard let host = item.controller else {
                if inSight { return "item \(i) in sight but not built" }
                continue
            }
            let real = measure(host)
            if abs(real - item.height) > 2 { return "item \(i) is \(Int(item.height)) high, its content \(Int(real))" }
            if real < 10 { return "item \(i) is empty" }
            if abs(host.view.frame.minY - item.y) > 1 || abs(host.view.frame.height - item.height) > 1 {
                return "item \(i) at \(host.view.frame), expected y \(item.y), height \(item.height)"
            }
            if item.y + 1 < end { return "item \(i) overlaps the one above" }
            end = item.y + item.height
        }
        return nil
    }

    private func slot(_ i: Int) -> ReaderSlot {
        let id = notebookID, page = items[i].pageIndex
        return ReaderSlot(content: items[i].content) { [weak self] size in
            // reported during SwiftUI's layout: act on it afterwards
            DispatchQueue.main.async {
                // a report from before the last change of width says nothing any more
                guard let self, self.notebookID == id, abs(size.width - self.contentWidth) < 1,
                      let i = self.items.firstIndex(where: { $0.pageIndex == page }), self.items[i].controller != nil else { return }
                self.setHeight(i, ceil(size.height))
                self.fill()
            }
        }
    }

    // MARK: heights of pages not built yet

    /// The height seen before, or an estimate good enough for the scroll bar.
    private func height(of item: Item) -> CGFloat {
        guard case .page(let ref, let p, let isLast, _, _, _) = item.content else { return 70 }
        if let known = Self.heights["\(ref.id)#\(p.index)"], known.key == item.key, known.width == contentWidth { return known.height }
        let h: CGFloat = 24 + 12 + 12 + (isLast ? 0 : 45)
        guard p.status == .recognized || p.ocrText != nil else { return h + 150 }
        let perLine = max(20, contentWidth / 7.4)
        return item.lines.reduce(h) { $0 + ($1 < 0 ? 260 : max(1, (CGFloat($1) / perLine).rounded(.up)) * 22) }
    }

    // MARK: moving

    func move(pages: CGFloat) {
        let y = pages == -.infinity ? 0 : pages == .infinity ? canvas.frame.height : visibleTop + pages * contentSize.height
        animate(toY: y)
    }

    private func jump(to page: Int) {
        guard let i = items.firstIndex(where: { $0.pageIndex == page }) else { return }
        // far away: skip the way, then glide the last bit – like Preview and Pages do
        let distance = items[i].y - visibleTop, near = contentSize.height * 0.8
        if abs(distance) > near { scroll(toY: items[i].y - (distance > 0 ? near : -near)); fill() }
        if items[i].controller == nil { build(i) }
        let first = items.firstIndex { $0.pageIndex != nil } == i
        animate(toY: first ? 0 : items[i].y - 8) { [weak self] in
            // pages built on the way may have moved it
            guard let self, let i = self.items.firstIndex(where: { $0.pageIndex == page }), !first else { return }
            if abs(self.items[i].y - 8 - self.visibleTop) > 1 { self.scroll(toY: self.items[i].y - 8) }
        }
        glow(page)
    }

    private func animate(toY y: CGFloat, then: (() -> Void)? = nil) {
        let limit = max(-contentInsets.top, canvas.frame.height - contentView.bounds.height)
        let target = NSPoint(x: 0, y: min(max(-contentInsets.top, y - contentInsets.top), limit))
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            contentView.setBoundsOrigin(target); reflectScrolledClipView(contentView); then?(); return
        }
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.28
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            contentView.animator().setBoundsOrigin(target)
        } completionHandler: { [self] in
            reflectScrolledClipView(contentView)
            then?()
        }
    }

    /// The page jumped to glows softly for a moment.
    private func glow(_ page: Int) {
        guard let nb = notebook, nb.pages.count > 1 else { return }
        flash = page
        update(contents(nb))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
            guard let self, self.flash == page else { return }
            self.flash = nil
            if let nb = self.notebook { self.update(self.contents(nb)) }
        }
    }
}
