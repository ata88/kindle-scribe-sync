import AppKit
import KSSCore
import SwiftUI

// The two lists people click through all day, as real Mac tables. A SwiftUI List builds and measures a view
// for every row whenever it appears – a noticeable pause with each click in the sidebar. A table with cells
// that are reused appears at once and brings arrow keys, type-ahead and smooth scrolling along.

// MARK: - Shared

/// A label for table cells: never wider than its frame, colours follow the selection.
@MainActor
private func label(_ size: CGFloat, _ weight: NSFont.Weight = .regular, _ color: NSColor, lines: Int = 1) -> NSTextField {
    let f = lines == 1 ? NSTextField(labelWithString: "") : NSTextField(wrappingLabelWithString: "")
    f.font = .systemFont(ofSize: size, weight: weight)
    f.textColor = color
    f.maximumNumberOfLines = lines
    f.isSelectable = false
    if lines == 1 {
        f.lineBreakMode = .byTruncatingTail
    } else {
        f.lineBreakMode = .byWordWrapping
        f.cell?.truncatesLastVisibleLine = true
    }
    return f
}

private final class ActionItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(ActionItem.fire), keyEquivalent: "")
        target = self
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

/// A table in a scroll view, set up like the lists of the system apps.
@MainActor
private func makeTable(_ table: NSTableView) -> NSScrollView {
    let column = NSTableColumn(identifier: .init("main"))
    column.resizingMask = .autoresizingMask
    table.addTableColumn(column)
    table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    table.headerView = nil
    table.style = .inset
    table.rowSizeStyle = .custom
    table.intercellSpacing = NSSize(width: 0, height: 0)
    table.allowsMultipleSelection = false
    table.focusRingType = .none
    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = true
    scroll.backgroundColor = .controlBackgroundColor
    table.backgroundColor = .controlBackgroundColor
    return scroll
}

/// Brings the rows from `old` to `new`: a few changes slide in and out, many are simply shown.
@MainActor
private func move(_ table: NSTableView, from old: [String], to new: [String]) {
    guard old != new else { return }
    guard table.window != nil, !old.isEmpty, !new.isEmpty, abs(old.count - new.count) <= 8, new.count < 3000 else { return table.reloadData() }
    let changes = new.difference(from: old)
    guard changes.count <= 12 else { return table.reloadData() }
    let effect: NSTableView.AnimationOptions = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? [] : [.effectFade, .slideUp]
    table.beginUpdates()
    for change in changes {   // removals from the end, then insertions from the start – as the table wants it
        switch change {
        case .remove(let i, _, _): table.removeRows(at: IndexSet(integer: i), withAnimation: effect)
        case .insert(let i, _, _): table.insertRows(at: IndexSet(integer: i), withAnimation: effect)
        }
    }
    table.endUpdates()
}

/// Hairline between rows, starting at the text; none next to the selection.
private final class HairlineRow: NSTableRowView {
    var start: CGFloat = 0
    override func drawSeparator(in dirtyRect: NSRect) {
        guard !isSelected, !isNextRowSelected, !isGroupRowStyle else { return }
        NSColor.separatorColor.setFill()
        let cell = subviews.first { $0 is NSTableCellView }?.frame ?? bounds
        NSRect(x: cell.minX + start, y: bounds.maxY - 0.5, width: max(0, cell.width - start), height: 0.5).fill()
    }
}

private final class PlainGridTable: NSTableView {
    override func drawGrid(inClipRect clipRect: NSRect) {}   // no lines where there are no rows
}

// MARK: - Notebooks

struct NotebookTable: NSViewRepresentable {
    let notebooks: [NotebookRecord]
    @Binding var selection: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let c = context.coordinator
        let scroll = makeTable(c.table)
        c.table.rowHeight = NotebookCell.height
        c.table.gridStyleMask = .solidHorizontalGridLineMask
        c.table.dataSource = c
        c.table.delegate = c
        let menu = NSMenu()
        menu.delegate = c
        c.table.menu = menu
        c.startClock()
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.selected = { selection = $0 }
        context.coordinator.show(notebooks, selection: selection)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) { coordinator.stopClock() }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let table: NSTableView = PlainGridTable()
        var selected: (String?) -> Void = { _ in }
        private var notebooks: [NotebookRecord] = []
        private var selection: String?
        private var syncing = false
        private var clock: Timer?

        func show(_ new: [NotebookRecord], selection: String?) {
            syncing = true
            defer { syncing = false }
            let old = notebooks
            if new != old {
                notebooks = new
                move(table, from: old.map(\.id), to: new.map(\.id))
                refresh()
            }
            let row = selection.flatMap { id in new.firstIndex { $0.id == id } } ?? -1
            if table.selectedRow != row {
                if row >= 0 { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) } else { table.deselectAll(nil) }
            }
            // picked elsewhere (search, a task, a link): show it in the list as well
            if selection != self.selection, row >= 0 { table.scrollRowToVisible(row) }
            self.selection = selection
        }

        /// Fills the visible cells again; the others are filled when they come into sight.
        private func refresh() {
            table.enumerateAvailableRowViews { [self] row, i in
                guard notebooks.indices.contains(i) else { return }
                (row.view(atColumn: 0) as? NotebookCell)?.show(notebooks[i])
            }
        }

        /// Keeps "5 minutes ago" current.
        func startClock() {
            let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
            t.tolerance = 15
            RunLoop.main.add(t, forMode: .common)
            clock = t
        }
        func stopClock() { clock?.invalidate(); clock = nil }

        func numberOfRows(in tableView: NSTableView) -> Int { notebooks.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard notebooks.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: NotebookCell.id, owner: nil) as? NotebookCell ?? NotebookCell()
            cell.show(notebooks[row])
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let v = HairlineRow()
            v.start = NotebookCell.textLeft
            return v
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            notebooks.indices.contains(row) ? notebooks[row].title : nil
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing else { return }
            let row = table.selectedRow
            let id = notebooks.indices.contains(row) ? notebooks[row].id : nil
            selection = id
            selected(id)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard notebooks.indices.contains(table.clickedRow) else { return }
            let nb = notebooks[table.clickedRow], model = AppModel.shared
            menu.autoenablesItems = false
            menu.addItem(ActionItem(L("Text kopieren")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(AppModel.markdown(nb), forType: .string)
            })
            menu.addItem(ActionItem(L("Als Markdown exportieren …")) { model.exportMarkdown(nb) })
            menu.addItem(.separator())
            let notes = ActionItem(L("In Notizen öffnen")) { model.openInNotes(nb) }
            notes.isEnabled = nb.noteID != nil
            menu.addItem(notes)
        }
    }
}

/// Thumbnail, title, first lines and when it was synced.
private final class NotebookCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("notebook")
    static let height: CGFloat = 76
    static let textLeft: CGFloat = 54

    private let thumb = ThumbView()
    private let title = label(13, .bold, .labelColor)
    private let snippet = label(12, .regular, .secondaryLabelColor, lines: 2)
    private let meta = label(10, .regular, .tertiaryLabelColor)
    private let status = NSImageView()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.height))
        identifier = Self.id
        [thumb, title, snippet, meta, status].forEach(addSubview)
        textField = title
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let x = Self.textLeft, w = max(0, bounds.width - x)
        thumb.frame = NSRect(x: 0, y: 9, width: 42, height: 58)
        title.frame = NSRect(x: x - 2, y: 6, width: w + 2, height: 17)
        snippet.frame = NSRect(x: x - 2, y: 25, width: w + 2, height: 31)
        meta.frame = NSRect(x: x - 2, y: 57, width: max(0, w - 18), height: 14)
        status.frame = NSRect(x: bounds.width - 14, y: 57, width: 14, height: 14)
    }

    func show(_ nb: NotebookRecord) {
        func set(_ f: NSTextField, _ s: String) { if f.stringValue != s { f.stringValue = s } }
        set(title, nb.title)
        let first = Snippets.of(nb)
        set(snippet, first.isEmpty ? L("Noch kein Text") : first)
        let pages = nb.pages.count == 1 ? L("1 Seite") : L("%ld Seiten", nb.pages.count)
        set(meta, nb.syncedAt.map { $0.formatted(.relative(presentation: .named).locale(Loc.locale)) + " · " + pages } ?? pages)
        let state = Self.state(nb)
        status.isHidden = state == nil
        if let state {
            status.image = NSImage(systemSymbolName: state.symbol, accessibilityDescription: state.help)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
            status.contentTintColor = state.color
        }
        status.toolTip = state?.help
        thumb.show(nb.pages.first.map { (AppModel.shared.store.url(for: $0.imageFile), $0.imageHash) })
    }

    private static func state(_ nb: NotebookRecord) -> (symbol: String, color: NSColor, help: String)? {
        switch nb.status {
        case .downloading, .recognizing: return ("hourglass", NSColor(Theme.warm), L("Wird verarbeitet"))
        case .partial, .error: return ("exclamationmark.triangle.fill", .systemYellow, nb.error ?? L("Nicht alle Seiten erkannt"))
        default: return nb.hasCorrections ? ("pencil.line", .secondaryLabelColor, L("Enthält Korrekturen")) : nil
        }
    }
}

/// First page, decoded in the background and remembered.
private final class ThumbView: NSView {
    private static let ready: NSCache<NSString, CGImage> = { let c = NSCache<NSString, CGImage>(); c.countLimit = 600; return c }()
    private var key = ""

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = 4
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.contentsGravity = .resizeAspectFill
        layer.backgroundColor = NSColor.white.cgColor
        layer.borderWidth = 0.5
        layer.borderColor = NSColor.separatorColor.cgColor
        layer.contents = Self.ready.object(forKey: key as NSString)
    }

    func show(_ source: (url: URL, revision: String)?) {
        let new = source.map { "\($0.url.path)|\($0.revision)" } ?? ""
        guard new != key else { return }
        key = new
        needsDisplay = true
        guard let source, Self.ready.object(forKey: new as NSString) == nil else { return }
        Task { @MainActor [weak self] in
            guard let image = await ImageCache.shared.image(at: source.url, maxPixel: 192) else { return }
            Self.ready.setObject(image, forKey: new as NSString)
            if let self, self.key == new { self.needsDisplay = true }
        }
    }
}

// MARK: - Tasks

struct TaskTable: NSViewRepresentable {
    enum Row: Equatable {
        case notebook(id: String, title: String)
        case task(TaskItem)
        var id: String {
            switch self {
            case .notebook(let id, _): return "nb:" + id
            case .task(let t): return t.id + "|" + t.text   // lines move when a page is edited
            }
        }
    }
    let rows: [Row]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let c = context.coordinator
        let scroll = makeTable(c.table)
        c.table.gridStyleMask = .solidHorizontalGridLineMask
        c.table.dataSource = c
        c.table.delegate = c
        c.table.target = c
        c.table.action = #selector(Coordinator.clicked)
        let menu = NSMenu()
        menu.delegate = c
        c.table.menu = menu
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.show(rows) }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let table: NSTableView = PlainGridTable()
        private var rows: [Row] = []
        private var widths: [String: CGFloat] = [:]
        private var width: CGFloat = 0

        func show(_ new: [Row]) {
            guard new != rows else { return }
            let old = rows
            rows = new
            move(table, from: old.map(\.id), to: new.map(\.id))
            table.enumerateAvailableRowViews { [self] row, i in
                guard rows.indices.contains(i), case .task(let t) = rows[i] else { return }
                (row.view(atColumn: 0) as? TaskCell)?.show(t)
            }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard rows.indices.contains(table.clickedRow), case .task(let t) = rows[table.clickedRow] else { return }
            menu.addItem(ActionItem(L("Im Notizbuch zeigen")) { AppModel.shared.open(notebookID: t.notebookID, page: t.pageIndex) })
        }

        @objc func clicked() {
            guard rows.indices.contains(table.clickedRow), case .task(let t) = rows[table.clickedRow] else { return }
            AppModel.shared.open(notebookID: t.notebookID, page: t.pageIndex)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            if rows.indices.contains(row), case .notebook = rows[row] { return true } else { return false }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            switch rows[row] {
            case .notebook(_, let title):
                let cell = tableView.makeView(withIdentifier: SectionCell.id, owner: nil) as? SectionCell ?? SectionCell()
                cell.title.stringValue = title
                return cell
            case .task(let t):
                let cell = tableView.makeView(withIdentifier: TaskCell.id, owner: nil) as? TaskCell ?? TaskCell()
                cell.show(t)
                return cell
            }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let v = HairlineRow()
            v.start = TaskCell.textLeft
            return v
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard rows.indices.contains(row) else { return 20 }
            guard case .task(let t) = rows[row] else { return 28 }
            return CGFloat(lines(t.text)) * 16 + 28
        }

        /// How many lines a task takes. Nearly all fit on one, which takes no measuring to see.
        private func lines(_ text: String) -> Int {
            let room = max(60, (table.tableColumns.first?.width ?? 280) - TaskCell.textLeft - 4)
            if CGFloat(text.utf16.count) * 13 < room { return 1 }
            let one = widths[text] ?? {
                let w = (text as NSString).size(withAttributes: [.font: TaskCell.font]).width
                widths[text] = w
                return w
            }()
            if one <= room { return 1 }
            let box = (text as NSString).boundingRect(with: NSSize(width: room, height: 1000), options: [.usesLineFragmentOrigin],
                                                      attributes: [.font: TaskCell.font])
            return min(TaskCell.maxLines, max(2, Int((box.height / 16).rounded())))
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard let w = table.tableColumns.first?.width, abs(w - width) > 1 else { return }
            width = w
            guard !rows.isEmpty else { return }
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0
                table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            }
        }
    }
}

private final class SectionCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("section")
    let title = label(11, .semibold, .secondaryLabelColor)
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 28))
        identifier = Self.id
        addSubview(title)
        textField = title
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        title.frame = NSRect(x: 0, y: bounds.height - 20, width: bounds.width, height: 15)
    }
}

private final class TaskCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("task")
    static let textLeft: CGFloat = 28
    static let maxLines = 6
    static let font = NSFont.systemFont(ofSize: 13)
    private static let open = NSImage(systemSymbolName: "circle", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
    private static let done = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))

    private let box = NSButton()
    private let text = label(13, .regular, .labelColor, lines: TaskCell.maxLines)
    private let page = label(10, .regular, .tertiaryLabelColor)
    private var item: TaskItem?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 44))
        identifier = Self.id
        box.isBordered = false
        box.imagePosition = .imageOnly
        box.setButtonType(.momentaryChange)
        box.target = self
        box.action = #selector(toggle)
        [box, text, page].forEach(addSubview)
        textField = text
        toolTip = L("Klicken, um die Aufgabe im Notizbuch zu zeigen")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let x = Self.textLeft, w = max(0, bounds.width - x)
        box.frame = NSRect(x: 0, y: 4, width: 20, height: 20)
        text.frame = NSRect(x: x - 2, y: 5, width: w + 2, height: bounds.height - 27)
        page.frame = NSRect(x: x - 2, y: bounds.height - 20, width: w + 2, height: 14)
    }

    func show(_ t: TaskItem) {
        guard t != item else { return }
        item = t
        box.image = t.done ? Self.done : Self.open
        box.contentTintColor = t.done ? NSColor(Theme.accent) : .secondaryLabelColor
        box.setAccessibilityLabel(t.done ? L("Als offen markieren") : L("Als erledigt markieren"))
        if t.done {
            text.attributedStringValue = NSAttributedString(string: t.text, attributes: [
                .font: Self.font, .foregroundColor: NSColor.secondaryLabelColor, .strikethroughStyle: NSUnderlineStyle.single.rawValue])
        } else {
            text.attributedStringValue = NSAttributedString(string: t.text, attributes: [.font: Self.font, .foregroundColor: NSColor.labelColor])
        }
        page.stringValue = L("Seite %ld", t.pageIndex + 1)
        needsLayout = true
    }

    @objc private func toggle() {
        guard let item else { return }
        AppModel.shared.setTask(item, done: !item.done)
    }
}
