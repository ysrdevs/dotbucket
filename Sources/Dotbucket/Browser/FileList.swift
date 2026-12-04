import AppKit
import UniformTypeIdentifiers

/// The promise of a file handed to the Finder when rows are dragged out. It also carries a mark of its own, so
/// a drop inside the app is told apart from files coming in.
final class EntryPromise: NSFilePromiseProvider {
    static let mark = NSPasteboard.PasteboardType("com.ysr.dotbucket.entry")
    var entry: Entry?

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [Self.mark]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == Self.mark ? (entry?.key ?? "") : super.pasteboardPropertyList(forType: type)
    }
}

final class FileTableView: NSTableView {
    var onKey: ((NSEvent) -> Bool)?
    var menuProvider: (() -> NSMenu?)?

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 {
            if !selectedRowIndexes.contains(row) { selectRowIndexes([row], byExtendingSelection: false) }
        } else {
            deselectAll(nil)
        }
        return menuProvider?()
    }

    // The list keeps its colours whether or not the window is in front.
    override var mouseDownCanMoveWindow: Bool { false }
}

/// A column heading in the app's own colours, with a small mark on the column the list is ordered by.
final class HeaderCell: NSTableHeaderCell {
    var inset: CGFloat = 6
    /// Ascending, descending, or nothing when the list is not ordered by this column.
    var sorted: Bool?

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        Look.window.ns().setFill()
        cellFrame.fill()
        Look.line.ns().setFill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()
        let mark = sorted.map { $0 ? "  ↑" : "  ↓" } ?? ""
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: stringValue + mark, attributes: [
            .font: Look.font(11.5, .medium), .foregroundColor: (sorted == nil ? Look.secondary : Look.label).ns(), .paragraphStyle: style,
        ])
        let height = ceil(text.size().height)
        text.draw(in: NSRect(x: cellFrame.minX + inset, y: cellFrame.midY - height / 2, width: cellFrame.width - inset * 2, height: height))
    }

    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        draw(withFrame: cellFrame, in: controlView)
    }
}

final class FileRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        Look.accent.ns(window?.isKeyWindow == true ? 0.30 : 0.18).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0.5), xRadius: 6, yRadius: 6).fill()
    }

    override func drawDraggingDestinationFeedback(in dirtyRect: NSRect) {
        Look.accent.ns().setStroke()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 7, dy: 1.5), xRadius: 6, yRadius: 6)
        path.lineWidth = 2
        path.stroke()
    }

    override func drawBackground(in dirtyRect: NSRect) {}
}

final class FileCell: NSTableCellView {
    let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    var hasIcon = false
    var inset: CGFloat = 6

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.lineBreakMode = .byTruncatingMiddle
        label.font = Look.font(13)
        icon.imageScaling = .scaleNone
        addSubview(icon)
        addSubview(label)
        textField = label
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let height = ceil(label.intrinsicContentSize.height)
        let y = ((bounds.height - height) / 2).rounded()
        if hasIcon {
            icon.frame = CGRect(x: 14, y: (bounds.height - 18) / 2, width: 20, height: 18)
            label.frame = CGRect(x: 40, y: y, width: max(bounds.width - 46, 0), height: height)
        } else {
            label.frame = CGRect(x: inset, y: y, width: max(bounds.width - inset * 2, 0), height: height)
        }
    }

    // The colours are the app's own; a selected row does not change them.
    override var backgroundStyle: NSView.BackgroundStyle {
        get { .normal }
        set {}
    }
}

/// Small pictures for the kinds of thing a list holds, made once each.
@MainActor
enum Icons {
    private static var made: [String: NSImage] = [:]

    static func symbol(_ name: String, color: RGB, size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)|\(color)|\(size)"
        if let image = made[key] { return image }
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [color.ns()]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        made[key] = image
        return image
    }

    private static let pictures: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif", "bmp", "svg", "avif", "raw", "psd"]
    private static let films: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm"]
    private static let sounds: Set<String> = ["mp3", "wav", "aac", "m4a", "flac", "ogg", "aiff"]
    private static let archives: Set<String> = ["zip", "gz", "tgz", "tar", "bz2", "xz", "7z", "rar", "zst", "dmg"]
    private static let texts: Set<String> = ["txt", "md", "json", "xml", "yaml", "yml", "csv", "tsv", "log", "html", "css", "js", "ts", "swift", "py", "rb", "go", "rs", "sh", "sql", "toml", "ini", "conf"]

    static func name(for entry: Entry) -> String {
        switch entry.kind {
        case .bucket: return "tray.full.fill"
        case .folder: return "folder.fill"
        case .object:
            let ext = (entry.name as NSString).pathExtension.lowercased()
            if pictures.contains(ext) { return "photo" }
            if films.contains(ext) { return "film" }
            if sounds.contains(ext) { return "waveform" }
            if archives.contains(ext) { return "doc.zipper" }
            if texts.contains(ext) { return "doc.text" }
            if ext == "pdf" { return "doc.richtext" }
            return "doc"
        }
    }

    static func image(for entry: Entry) -> NSImage? {
        symbol(name(for: entry), color: entry.isContainer ? Look.accent : Look.secondary)
    }
}

/// The list of what a folder holds.
@MainActor
final class FileList: NSView, NSTableViewDataSource, NSTableViewDelegate, NSFilePromiseProviderDelegate {
    /// What is being dragged out of a list at this moment.
    static var dragging: (source: FileList, entries: [Entry])?

    let table = FileTableView()
    let scroll = NSScrollView()
    private(set) var entries: [Entry] = []

    var onOpen: ((Entry) -> Void)?
    var onSelection: (() -> Void)?
    var onSort: ((SortKey, Bool) -> Void)?
    /// The last rows came into sight: the moment to fetch more of a folder that goes on.
    var onNearEnd: (() -> Void)?
    private var scrollWatcher: NSObjectProtocol?
    /// Whether things may be dropped into a folder of the list, or (nil) into the folder on show.
    var canDrop: ((Entry?) -> Bool)?
    var onDropFiles: (([URL], Entry?) -> Void)?
    /// Rows dropped from a list of the app: what, from which list, into what, and whether to copy.
    var onDropEntries: (([Entry], FileList, Entry?, Bool) -> Void)?
    /// Fetches a dragged-out entry to the place the Finder chose.
    var onPromise: ((Entry, URL, @escaping (Error?) -> Void) -> Void)?

    private var settingSort = false
    private var showing = false

    private static let columns: [(key: SortKey, title: String, width: CGFloat, min: CGFloat)] = [
        (.name, "Name", 360, 160), (.size, "Size", 90, 60), (.modified, "Modified", 150, 90), (.kind, "Kind", 130, 70), (.storageClass, "Class", 110, 60),
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        table.style = .fullWidth
        table.backgroundColor = Look.window.ns()
        table.rowHeight = Look.rowHeight
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.allowsEmptySelection = true
        table.allowsTypeSelect = true
        table.usesAlternatingRowBackgroundColors = false
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.focusRingType = .none
        for column in Self.columns {
            let made = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.key.rawValue))
            made.title = column.title
            made.width = column.width
            made.minWidth = column.min
            made.sortDescriptorPrototype = NSSortDescriptor(key: column.key.rawValue, ascending: true)
            let header = HeaderCell(textCell: column.title)
            header.alignment = column.key == .size ? .right : .left
            header.inset = column.key == .name ? 14 : 6
            made.headerCell = header
            made.resizingMask = column.key == .name ? .autoresizingMask : .userResizingMask
            table.addTableColumn(made)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(opened)
        table.registerForDraggedTypes([.fileURL, EntryPromise.mark])
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask([.copy], forLocal: false)
        table.setAccessibilityLabel("Files")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = true
        scroll.backgroundColor = Look.window.ns()
        scroll.scrollerStyle = .overlay
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollWatcher = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrolled() }
        }
    }

    deinit {
        if let scrollWatcher { NotificationCenter.default.removeObserver(scrollWatcher) }
    }

    /// Whether the end of the list is in sight, or nearly: within a screenful of rows.
    var isNearEnd: Bool {
        guard !entries.isEmpty else { return false }
        let visible = table.rows(in: table.visibleRect)
        return NSMaxRange(visible) >= entries.count - max(visible.length, 20)
    }

    private func scrolled() {
        // Rows being put in move the view too; only scrolling counts.
        if !showing, isNearEnd { onNearEnd?() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        fitColumns()
    }

    /// The name takes whatever room the other columns leave; when the list is narrow the last ones go.
    private func fitColumns() {
        let width = bounds.width
        guard width > 0 else { return }
        let columns = table.tableColumns
        guard columns.count == Self.columns.count else { return }
        columns[4].isHidden = width < 760
        columns[3].isHidden = width < 620
        columns[2].isHidden = width < 420
        let others = columns.dropFirst().filter { !$0.isHidden }.reduce(CGFloat(0)) { $0 + $1.width }
        let name = max(width - others, Self.columns[0].min)
        if abs(columns[0].width - name) > 0.5 { columns[0].width = name }
    }

    // MARK: What is shown

    /// Shows new rows, keeping what was selected selected and the place scrolled to where it was.
    func show(_ fresh: [Entry], alsoSelect extra: Set<String> = []) {
        // Something asked to be selected takes the place of what was; otherwise the selection is kept.
        let keep = extra.isEmpty ? Set(selected.map(\.key)) : extra
        showing = true
        entries = fresh
        table.reloadData()
        if !keep.isEmpty {
            var rows = IndexSet()
            for (index, entry) in fresh.enumerated() where keep.contains(entry.key) { rows.insert(index) }
            table.selectRowIndexes(rows, byExtendingSelection: false)
            if !extra.isEmpty, let first = rows.first { table.scrollRowToVisible(first) }
        }
        showing = false
        onSelection?()
    }

    var selected: [Entry] {
        table.selectedRowIndexes.compactMap { entries.indices.contains($0) ? entries[$0] : nil }
    }

    func select(_ keys: Set<String>) {
        var rows = IndexSet()
        for (index, entry) in entries.enumerated() where keys.contains(entry.key) { rows.insert(index) }
        table.selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first { table.scrollRowToVisible(first) }
    }

    func showSort(_ key: SortKey, ascending: Bool) {
        settingSort = true
        table.sortDescriptors = [NSSortDescriptor(key: key.rawValue, ascending: ascending)]
        settingSort = false
        for column in table.tableColumns {
            (column.headerCell as? HeaderCell)?.sorted = column.identifier.rawValue == key.rawValue ? ascending : nil
        }
        table.headerView?.needsDisplay = true
    }

    func scrollToTop() {
        if !entries.isEmpty { table.scrollRowToVisible(0) }
    }

    @objc private func opened() {
        let row = table.clickedRow
        if entries.indices.contains(row) { onOpen?(entries[row]) }
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("row")
        if let view = tableView.makeView(withIdentifier: id, owner: nil) as? FileRowView { return view }
        let view = FileRowView()
        view.identifier = id
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, entries.indices.contains(row), let key = SortKey(rawValue: tableColumn.identifier.rawValue) else { return nil }
        let entry = entries[row]
        let id = tableColumn.identifier
        let cell: FileCell
        if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? FileCell {
            cell = reused
        } else {
            cell = FileCell()
            cell.identifier = id
        }
        cell.hasIcon = key == .name
        cell.label.alignment = key == .size ? .right : .left
        cell.label.font = key == .size || key == .modified ? Look.digits(12.5) : Look.font(key == .name ? 13 : 12.5)
        cell.label.textColor = key == .name ? Look.text.ns() : Look.secondary.ns()
        switch key {
        case .name:
            cell.label.stringValue = entry.name
            cell.icon.image = Icons.image(for: entry)
        case .size: cell.label.stringValue = entry.isContainer ? "—" : Words.size(entry.size)
        case .modified: cell.label.stringValue = entry.modified == nil ? "—" : Words.date(entry.modified)
        case .kind: cell.label.stringValue = entry.kindWords
        case .storageClass: cell.label.stringValue = entry.isContainer ? "" : ClassWords.plain(entry.storageClass)
        }
        cell.needsLayout = true
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !showing { onSelection?() }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !settingSort, let first = tableView.sortDescriptors.first, let key = first.key.flatMap(SortKey.init(rawValue:)) else { return }
        onSort?(key, first.ascending)
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        entries.indices.contains(row) ? entries[row].name : nil
    }

    // MARK: Dragging out

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard entries.indices.contains(row), entries[row].kind != .bucket else { return nil }
        let entry = entries[row]
        let type = entry.kind == .folder ? UTType.folder : (UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data)
        let promise = EntryPromise(fileType: type.identifier, delegate: self)
        promise.entry = entry
        return promise
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        Self.dragging = (self, rowIndexes.compactMap { entries.indices.contains($0) ? entries[$0] : nil })
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        Self.dragging = nil
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        MainActor.assumeIsolated {
            LocalNames.safe((filePromiseProvider as? EntryPromise)?.entry?.name ?? "file")
        }
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { .main }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        MainActor.assumeIsolated {
            guard let entry = (filePromiseProvider as? EntryPromise)?.entry, let onPromise else {
                completionHandler(LocalError("Nothing to fetch."))
                return
            }
            onPromise(entry, url, completionHandler)
        }
    }

    // MARK: Dropping in

    /// What a drop would do, worked out apart from the table so it can be checked without a real drag.
    func dropTarget(row: Int, on: Bool) -> Entry? {
        on && entries.indices.contains(row) && entries[row].isContainer ? entries[row] : nil
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let target = dropTarget(row: row, on: dropOperation == .on)
        if target == nil { tableView.setDropRow(-1, dropOperation: .on) }
        let inApp = info.draggingPasteboard.types?.contains(EntryPromise.mark) == true
        if inApp {
            guard let drag = Self.dragging, allows(drag.entries, from: drag.source, into: target) else { return [] }
            return NSEvent.modifierFlags.contains(.option) ? .copy : .move
        }
        guard info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
        return canDrop?(target) == true ? .copy : []
    }

    /// Rows can't be dropped on themselves, into the folder they are already in, or where nothing can be put.
    func allows(_ dragged: [Entry], from source: FileList, into target: Entry?) -> Bool {
        guard canDrop?(target) == true, !dragged.isEmpty else { return false }
        if let target {
            if source === self && dragged.contains(where: { $0.key == target.key }) { return false }
            return true
        }
        return source !== self
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let target = dropTarget(row: row, on: dropOperation == .on)
        if info.draggingPasteboard.types?.contains(EntryPromise.mark) == true {
            guard let drag = Self.dragging, allows(drag.entries, from: drag.source, into: target) else { return false }
            onDropEntries?(drag.entries, drag.source, target, NSEvent.modifierFlags.contains(.option))
            return true
        }
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        onDropFiles?(urls, target)
        return true
    }
}

/// Storage classes in plainer words.
enum ClassWords {
    static func plain(_ name: String) -> String {
        switch name {
        case "", "STANDARD": return "Standard"
        case "STANDARD_IA": return "Infrequent"
        case "ONEZONE_IA": return "One zone"
        case "INTELLIGENT_TIERING": return "Intelligent"
        case "GLACIER": return "Glacier"
        case "GLACIER_IR": return "Glacier instant"
        case "DEEP_ARCHIVE": return "Deep archive"
        case "REDUCED_REDUNDANCY": return "Reduced"
        default: return name.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
