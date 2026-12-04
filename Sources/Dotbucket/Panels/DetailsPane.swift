import AppKit

/// The right side of the window: everything known about what is selected.
final class DetailsPane: Surface {
    var fetch: ((Entry) async throws -> ObjectInfo)?
    var measure: ((Entry) async throws -> (count: Int, bytes: Int64))?
    var pathText: ((Entry) -> String)?
    var locationText: (() -> String)?
    /// What the store on show can do: a file server has no classes and no links to share.
    var traits: (() -> StoreTraits)?
    var onDownload: (() -> Void)?
    var onShare: (() -> Void)?
    var onCopyPath: (() -> Void)?

    private let line = LineView()
    private let icon = NSImageView()
    private let nameLabel = makeLabel(size: 14, weight: .semibold, color: Look.text)
    private let subLabel = makeLabel(size: 12, color: Look.secondary, digits: true)
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private let downloadButton = DotButton("Download", symbol: "arrow.down.circle")
    private let shareButton = DotButton("Share Link", symbol: "link")
    private let pathButton = DotButton("Copy Path", style: .plain)
    private let sizeButton = DotButton("Calculate Size")
    private var rowViews: [NSView] = []
    /// What the pane says, as pairs: for reading by the checks as much as for laying out.
    private(set) var lines: [(name: String, value: String)] = []
    private var shown: [Entry] = []
    private var generation = 0
    private var work: Task<Void, Never>?

    init() {
        super.init(Look.bar)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 2
        nameLabel.cell?.wraps = true
        icon.imageScaling = .scaleNone
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        for view in [line, icon, nameLabel, subLabel, scroll, downloadButton, shareButton, pathButton, sizeButton] as [NSView] { addSubview(view) }
        downloadButton.action = { [weak self] in self?.onDownload?() }
        shareButton.action = { [weak self] in self?.onShare?() }
        pathButton.action = { [weak self] in self?.onCopyPath?() }
        sizeButton.action = { [weak self] in self?.calculate() }
    }

    required init?(coder: NSCoder) { fatalError() }

    var title: String { nameLabel.stringValue }
    var subtitle: String { subLabel.stringValue }

    /// Shows the selection; with nothing selected, the folder on show.
    func show(_ entries: [Entry], location: Location, listed: Int) {
        guard entries != shown || entries.isEmpty else { return }
        shown = entries
        generation += 1
        work?.cancel()
        sizeButton.isHidden = true
        sizeButton.isEnabled = true
        sizeButton.title = "Calculate Size"
        let store = traits?() ?? .s3
        if entries.count == 1, let entry = entries.first {
            nameLabel.stringValue = entry.name
            icon.image = Icons.symbol(Icons.name(for: entry), color: entry.isContainer ? Look.accent : Look.secondary, size: 22)
            subLabel.stringValue = entry.isContainer ? entry.kindWords : "\(entry.kindWords) · \(Words.size(entry.size))"
            var rows = [("Path", pathText?(entry) ?? "")]
            if entry.kind == .object {
                rows.append(("Modified", Words.date(entry.modified)))
                // A small file's size is already its count of bytes.
                rows.append(("Size", entry.size < 1000 ? Words.size(entry.size) : "\(Words.size(entry.size)) (\(Words.number(Int(entry.size))) bytes)"))
                if store.hasClasses { rows.append(("Class", ClassWords.plain(entry.storageClass))) }
                set(rows)
                load(entry)
            } else {
                set(rows)
                sizeButton.isHidden = false
            }
            downloadButton.isHidden = entry.kind == .bucket
            shareButton.isHidden = entry.kind != .object || !store.canShare
            pathButton.isHidden = false
        } else if entries.count > 1 {
            nameLabel.stringValue = Words.items(entries.count)
            icon.image = Icons.symbol("square.stack", color: Look.secondary, size: 22)
            let objects = entries.filter { $0.kind == .object }
            let folders = entries.count - objects.count
            subLabel.stringValue = Words.size(objects.reduce(0) { $0 + $1.size }) + (folders > 0 ? " and \(folders == 1 ? "1 folder" : "\(folders) folders")" : "")
            set([])
            downloadButton.isHidden = entries.contains { $0.kind == .bucket }
            shareButton.isHidden = true
            pathButton.isHidden = true
        } else {
            nameLabel.stringValue = location.name
            icon.image = Icons.symbol(location.bucket == nil ? "tray.2.fill" : (location.prefix.isEmpty ? "tray.full.fill" : "folder.fill"), color: Look.accent, size: 22)
            subLabel.stringValue = location.bucket == nil ? "Buckets" : (location.prefix.isEmpty && store.hasBuckets ? "Bucket" : "Folder")
            set(location.bucket == nil ? [] : [("Path", locationText?() ?? ""), ("Listed", Words.items(listed))])
            downloadButton.isHidden = true
            shareButton.isHidden = true
            pathButton.isHidden = location.bucket == nil
        }
        needsLayout = true
    }

    /// Forgets what is shown, so the next `show` fills the pane afresh.
    func reset() { shown = [Entry(kind: .object, key: "\u{0}")] }

    private func load(_ entry: Entry) {
        guard let fetch else { return }
        let generation = generation
        work = Task { [weak self] in
            // Moving through a list with the arrow keys should not ask the server about every row passed.
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            do {
                let info = try await fetch(entry)
                guard let self, self.generation == generation else { return }
                var rows = self.lines.map { ($0.name, $0.value) }.filter { $0.0 != "Class" }
                if self.traits?().hasClasses ?? true {
                    rows.append(("Class", ClassWords.plain(info.storageClass.isEmpty ? entry.storageClass : info.storageClass)))
                }
                if !info.contentType.isEmpty { rows.append(("Type", info.contentType)) }
                if !info.etag.isEmpty { rows.append(("ETag", info.etag)) }
                rows.append(contentsOf: info.extras)
                for key in info.metadata.keys.sorted() { rows.append((key, info.metadata[key] ?? "")) }
                self.set(rows, labelsFrom: rows.count - info.metadata.count)
            } catch {
                guard let self, self.generation == generation, !(error is CancellationError) else { return }
                self.set(self.lines.map { ($0.name, $0.value) } + [("Details", error.plainWords)])
            }
        }
    }

    /// For the checks: waits for what is being fetched.
    func loaded() async { await work?.value }

    private func calculate() {
        guard let measure, let entry = shown.first, shown.count == 1 else { return }
        let generation = generation
        sizeButton.isEnabled = false
        sizeButton.title = "Counting…"
        work = Task { [weak self] in
            do {
                let result = try await measure(entry)
                guard let self, self.generation == generation else { return }
                self.sizeButton.isHidden = true
                self.set(self.lines.map { ($0.name, $0.value) } + [("Holds", self.holds(result.count)), ("Size", Words.size(result.bytes))])
            } catch {
                guard let self, self.generation == generation else { return }
                self.sizeButton.isEnabled = true
                self.sizeButton.title = "Calculate Size"
                self.set(self.lines.map { ($0.name, $0.value) } + [("Size", error.plainWords)])
            }
        }
    }

    func pressCalculate() { calculate() }

    /// S3 keeps objects; a file server keeps files.
    private func holds(_ count: Int) -> String {
        let word = traits?().hasBuckets ?? true ? "object" : "file"
        return count == 1 ? "1 \(word)" : "\(Words.number(count)) \(word)s"
    }

    private func set(_ rows: [(String, String)], labelsFrom: Int? = nil) {
        lines = rows.map { (name: $0.0, value: $0.1) }
        rowViews.forEach { $0.removeFromSuperview() }
        rowViews = []
        for (index, row) in rows.enumerated() {
            if index == labelsFrom {
                let heading = makeLabel("LABELS", size: 10.5, weight: .semibold, color: Look.tertiary)
                heading.identifier = NSUserInterfaceItemIdentifier("heading")
                list.addSubview(heading)
                rowViews.append(heading)
            }
            let name = makeLabel(row.0, size: 11.5, color: Look.tertiary)
            name.identifier = NSUserInterfaceItemIdentifier("name")
            let mono = row.0 == "Path" || row.0 == "ETag"
            let value = makeLabel(row.1, size: 12.5, color: Look.label)
            if mono { value.font = Look.mono(11.5) }
            value.isSelectable = true
            value.lineBreakMode = .byCharWrapping
            value.maximumNumberOfLines = 4
            value.cell?.wraps = true
            list.addSubview(name)
            list.addSubview(value)
            rowViews.append(name)
            rowViews.append(value)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        line.frame = CGRect(x: 0, y: 0, width: 1, height: bounds.height)
        let width = bounds.width - 32
        icon.frame = CGRect(x: 14, y: 16, width: 30, height: 28)
        let nameHeight = min(ceil(nameLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 36, height: 60)).height ?? 18), 36)
        nameLabel.frame = CGRect(x: 50, y: 14, width: width - 36, height: nameHeight)
        subLabel.frame = CGRect(x: 50, y: 14 + nameHeight + 2, width: width - 36, height: 16)
        let top = 14 + nameHeight + 30
        var buttons: [DotButton] = []
        for button in [downloadButton, shareButton, sizeButton, pathButton] where !button.isHidden { buttons.append(button) }
        let bottom = buttons.isEmpty ? 0 : CGFloat(buttons.count) * 34 + 10
        scroll.frame = CGRect(x: 1, y: top, width: bounds.width - 1, height: max(bounds.height - top - bottom, 0))
        var y: CGFloat = 4
        for view in rowViews {
            guard let label = view as? NSTextField else { continue }
            switch label.identifier?.rawValue {
            case "heading":
                y += 10
                label.frame = CGRect(x: 15, y: y, width: width, height: 14)
                y += 20
            case "name":
                label.frame = CGRect(x: 15, y: y, width: width, height: 15)
                y += 16
            default:
                let height = ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 80)).height ?? 17)
                label.frame = CGRect(x: 15, y: y, width: width, height: height)
                y += height + 10
            }
        }
        list.frame = CGRect(x: 0, y: 0, width: scroll.bounds.width, height: max(y, scroll.bounds.height))
        var by = bounds.height - bottom + 4
        for button in buttons {
            button.frame = CGRect(x: 14, y: by, width: bounds.width - 28, height: 28)
            by += 34
        }
    }
}
