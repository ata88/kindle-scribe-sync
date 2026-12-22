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
    /// Version of the learned words and rules – pages check their spelling again when it changes.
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

    private enum Content: Equatable {
        case header(NotebookRecord), page(PageContent)
    }

    private struct Item {
        private(set) var content: Content
        var height: CGFloat = 0
        var y: CGFloat = 0
        var view: ReaderRow?
        /// Fingerprint of the text, and the bytes per line (-1: a drawing) – read once, enough to guess the
        /// height for any width.
        private(set) var key = 0
        private(set) var lines: [Int32] = []

        init(_ content: Content) { self.content = content; read() }
        mutating func set(_ new: Content) { content = new; read() }
        var page: PageContent? { if case .page(let p) = content { return p } else { return nil } }
        var pageIndex: Int? { page?.page.index }

        private mutating func read() {
            lines = []
            guard let c = page else { key = 0; return }
            let p = c.page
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
            h.combine(hash); h.combine(p.status); h.combine(c.isLast); h.combine(p.figures)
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
    /// Works out heights and spelling of all pages in the background.
    private var preparing: [Task<Void, Never>] = []
    private var scrolledAt = Date.distantPast
    /// Another page came to the top since the original was last turned.
    private var turned = false
    /// Pages whose spelling is ready, shown as soon as the reader rests.
    private var looks: Set<Int> = []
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
        items.forEach { $0.view?.removeFromSuperview() }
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
        prepare()
    }

    /// Whether the reader moved a moment ago: whatever can wait, waits.
    private var isMoving: Bool { Date().timeIntervalSince(scrolledAt) < 0.15 }

    /// Before a page comes into sight: its exact height, its finished text, its spelling.
    private func prepare() {
        preparing.forEach { $0.cancel() }
        preparing = []
        looks = []
        guard contentWidth > 0 else { return }
        let width = contentWidth
        let pages = items.compactMap { i in i.page.map { (content: $0, key: i.key, known: i.view != nil || seen(i) != nil) } }
        let unknown = pages.filter { !$0.known }
        preparing.append(Task.detached(priority: .userInitiated) { [weak self] in
            for start in stride(from: 0, to: unknown.count, by: 12) {
                var found: [(page: Int, key: Int, height: CGFloat)] = []
                for p in unknown[start..<min(start + 12, unknown.count)] {
                    if Task.isCancelled { return }
                    _ = BibleRefsCache.passages(in: p.content.page.text)
                    guard let h = PageLayout.height(of: p.content.page, isLast: p.content.isLast, width: width) else { continue }
                    found.append((p.content.page.index, p.key, h))
                }
                await self?.take(found, width: width)
            }
        })
        let profile = AppModel.shared.learning
        preparing.append(Task.detached(priority: .utility) { [weak self] in
            // notebooks clicked through in passing are not worth a check
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            for p in pages where p.content.page.status == .recognized {
                let text = p.content.page.text, vocabulary = p.content.vocabulary
                if Task.isCancelled { return }
                if PageLooks.known(text, vocabulary: vocabulary) == nil {
                    // the spell checker is asked on the main thread: not while someone scrolls or types
                    while UserActivity.shared.isActive {
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    }
                    await PageLooks.prepare(text, vocabulary: vocabulary, profile: profile)
                    if Task.isCancelled { return }
                }
                await self?.lookReady(p.content.page.index)
            }
        })
    }

    /// Exact heights from the background, for pages not built yet.
    private func take(_ found: [(page: Int, key: Int, height: CGFloat)], width: CGFloat) {
        guard width == contentWidth, let nb = notebookID, !found.isEmpty else { return }
        let anchor = firstVisible(), before = anchor.map { items[$0].y } ?? 0
        var changed = false
        for f in found {
            guard let i = items.firstIndex(where: { $0.pageIndex == f.page }), items[i].view == nil, items[i].key == f.key else { continue }
            Self.heights["\(nb)#\(f.page)"] = (f.key, width, f.height)
            if items[i].height != f.height { items[i].height = f.height; changed = true }
        }
        guard changed else { return }
        place()
        if let anchor, items[anchor].y != before { scroll(toY: visibleTop + items[anchor].y - before) }
        fill()
    }

    private func lookReady(_ page: Int) {
        looks.insert(page)
        if !isMoving { NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(rest), object: nil); perform(#selector(rest), with: nil, afterDelay: 0.03, inModes: [.common]) }
    }

    /// The reader stands still: time for what had to wait.
    @objc private func rest() {
        guard !isMoving else { return waitForRest() }
        followInOriginal()
        // the pages in sight first, a few at a time
        let sight = contentView.bounds
        let ready = items.filter { $0.view != nil && $0.pageIndex.map(looks.contains) == true }
            .sorted { abs($0.y + $0.height / 2 - sight.midY) < abs($1.y + $1.height / 2 - sight.midY) }
        for i in ready.prefix(2) {
            PerfTest.timed("look") { (i.view as? PageView)?.applyLook() }
            looks.remove(i.pageIndex ?? -1)
        }
        if ready.count > 2 { perform(#selector(rest), with: nil, afterDelay: 0.01, inModes: [.common]) }
        scheduleFill()
    }

    private func waitForRest() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(rest), object: nil)
        perform(#selector(rest), with: nil, afterDelay: 0.16, inModes: [.common])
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
        preparing.forEach { $0.cancel() }
        preparing = []
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        fillScheduled = false
        NotificationCenter.default.removeObserver(self)
        items.forEach { $0.view?.removeFromSuperview() }
        items = []
        notebookID = nil
    }

    private func contents(_ nb: NotebookRecord) -> [Content] {
        let ref = NotebookRef(id: nb.id, title: nb.title, pageCount: nb.pages.count)
        let last = nb.pages.last?.index
        return [.header(nb)] + nb.pages.map {
            .page(PageContent(notebook: ref, page: $0, isLast: $0.index == last, labels: labels, vocabulary: vocabulary, highlighted: $0.index == flash))
        }
    }

    /// The same notebook with something changed: only the pages concerned are touched.
    private func update(_ contents: [Content]) {
        if contents.count < items.count {
            items[contents.count...].forEach { $0.view?.removeFromSuperview() }
            items.removeSubrange(contents.count...)
        }
        var stale = contents.count != items.count
        for (i, c) in contents.enumerated() {
            if i >= items.count { var new = Item(c); new.height = height(of: new); items.append(new); continue }
            guard items[i].content != c else { continue }
            let before = items[i]
            items[i].set(c)
            if before.key != items[i].key || before.page?.vocabulary != items[i].page?.vocabulary { stale = true }
            let sight = contentView.bounds
            if let view = items[i].view, before.key != items[i].key, !isEdited(i),
               items[i].y > sight.maxY || items[i].y + items[i].height < sight.minY {
                // out of sight: built again when there is time
                view.removeFromSuperview()
                items[i].view = nil
            }
            if let view = items[i].view {
                show(items[i], in: view)
                setHeight(i, view.height(for: contentWidth))
            } else {
                items[i].height = height(of: items[i])
            }
        }
        place()
        fill()
        if stale { prepare() }
    }

    private func show(_ item: Item, in view: ReaderRow) {
        switch item.content {
        case .header(let nb): (view as? HostedRow)?.show(ReaderHeader(notebook: nb))
        case .page(let p): (view as? PageView)?.show(p)
        }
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
                if let view = items[i].view {
                    // out of sight: built again when needed, instead of on every step of the resize
                    if !isEdited(i), items[i].y > sight.maxY || items[i].y + items[i].height < sight.minY {
                        view.removeFromSuperview()
                        items[i].view = nil
                        items[i].height = height(of: items[i])
                        continue
                    }
                    items[i].height = view.height(for: width)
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

    @objc private func resizeEnded() { fill(); prepare() }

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
            if let v = items[i].view {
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
        scrolledAt = Date()
        fill()
        waitForRest()
        // the page at the top of the reader – the original follows it while it is shown
        let y = visibleTop + min(120, contentView.bounds.height / 4)
        let page = items.last { $0.y <= y }?.pageIndex ?? items.dropFirst().first?.pageIndex
        guard page != visiblePage else { return }
        visiblePage = page
        let model = AppModel.shared
        model.readerVisiblePage = page
        turned = true
    }

    /// The original beside the text turns to the page being read – once the reader rests: every page run past
    /// would be decoded and drawn at full size.
    private func followInOriginal() {
        guard turned else { return }
        turned = false
        let model = AppModel.shared
        // not right after a page was picked in the inspector (a short notebook cannot scroll page 2 to the top)
        guard model.showInspector, let page = visiblePage, Date().timeIntervalSince(model.inspectorPickedAt) > 1.5, model.inspectorPage != page else { return }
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
            if end >= contentView.bounds.minY, items[i].view == nil { build(i); built += 1 }
            i += 1
        }
        let far = sight.insetBy(dx: 0, dy: -12 * sight.height)
        for i in items.indices where items[i].view != nil {
            guard items[i].y > far.maxY || items[i].y + items[i].height < far.minY, !isEdited(i) else { continue }
            items[i].view?.removeFromSuperview()
            items[i].view = nil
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
            items.indices.first { items[$0].view == nil && items[$0].y < to && items[$0].y + items[$0].height > from }
        }
        if let i = missing(sight.minY, sight.maxY) { return i }
        guard Date().timeIntervalSince(widthChanged) > 0.3 else { return nil }   // while resizing only what is in sight
        // while moving just enough to stay ahead, the rest when there is time
        let ahead: CGFloat = isMoving ? 2 : 8
        return missing(sight.maxY, sight.maxY + ahead * sight.height) ?? missing(sight.minY - ahead / 2 * sight.height, sight.minY)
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
        PerfTest.timed("build") { build(i) }
        scheduleFill()
    }

    private func build(_ i: Int) {
        let id = notebookID, page = items[i].pageIndex
        // a page grew by itself (the editor, text just being read)
        let resized: () -> Void = { [weak self] in
            guard let self, self.notebookID == id, let i = self.items.firstIndex(where: { $0.pageIndex == page }), let view = self.items[i].view else { return }
            self.setHeight(i, view.height(for: self.contentWidth))
            self.fill()
        }
        let view: ReaderRow
        switch items[i].content {
        case .header(let nb): view = HostedRow(ReaderHeader(notebook: nb), resized: resized)
        case .page(let p): view = PageView(p, resized: resized) { [weak self] in self?.isMoving ?? false }
        }
        items[i].view = view
        setHeight(i, view.height(for: contentWidth))
        view.frame = NSRect(x: max(side, ((contentSize.width - contentWidth) / 2).rounded()), y: items[i].y,
                            width: contentWidth, height: items[i].height)
        canvas.addSubview(view)
    }

    /// For the automatic tests.
    func pageView(_ page: Int) -> PageView? { items.first { $0.pageIndex == page }?.view as? PageView }

    /// For the automatic tests: what is wrong with the layout right now, if anything.
    var problem: String? {
        guard contentWidth > 0, !items.isEmpty else { return "nothing laid out (width \(contentWidth), \(items.count) items)" }
        var end: CGFloat = 0
        for (i, item) in items.enumerated() {
            let inSight = item.y < contentView.bounds.maxY && item.y + item.height > contentView.bounds.minY
            guard let view = item.view else {
                if inSight { return "item \(i) in sight but not built" }
                continue
            }
            if let wrong = (view as? PageView)?.wrongParts(), !wrong.isEmpty { return "item \(i): \(wrong.joined(separator: ", "))" }
            let real = view.height(for: contentWidth)
            if abs(real - item.height) > 2 { return "item \(i) is \(Int(item.height)) high, its content \(Int(real))" }
            if real < 10 { return "item \(i) is empty" }
            if abs(view.frame.minY - item.y) > 1 || abs(view.frame.height - item.height) > 1 {
                return "item \(i) at \(view.frame), expected y \(item.y), height \(item.height)"
            }
            if item.y + 1 < end { return "item \(i) overlaps the one above" }
            end = item.y + item.height
        }
        return nil
    }

    // MARK: heights of pages not built yet

    private func seen(_ item: Item) -> CGFloat? {
        guard let c = item.page, let known = Self.heights["\(c.notebook.id)#\(c.page.index)"],
              known.key == item.key, known.width == contentWidth else { return nil }
        return known.height
    }

    /// The height seen before, or an estimate good enough for the scroll bar.
    private func height(of item: Item) -> CGFloat {
        guard let c = item.page else { return 70 }
        if let known = seen(item) { return known }
        let p = c.page, h = PageLayout.total(body: 0, isLast: c.isLast)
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
        if items[i].view == nil { build(i) }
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
