import AppKit
import Quartz

/// Text copied by the app. A check or a picture uses a pasteboard of its own, so the user's is never touched.
@MainActor
enum Pasteboard {
    static let board: NSPasteboard = App.isHeadless ? NSPasteboard(name: NSPasteboard.Name("com.ysr.dotbucket.scratch")) : .general

    static func write(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    static var text: String? { board.string(forType: .string) }
}

final class BrowserWindow: NSWindow {
    // A window kept out of sight for a check must stay where it was put.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        App.isHeadless ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

/// Everything in the window, laid out by hand.
final class BrowserView: FlippedView {
    var arrange: (() -> Void)?

    override func layout() {
        super.layout()
        arrange?()
    }
}

/// One window: a connection, a folder of it, and everything that can be done there.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    let model = BrowserModel()
    let sidebar = Sidebar()
    let toolbar = Toolbar()
    let files = FileList()
    let state = StateView()
    let status = StatusBar()
    let details = DetailsPane()
    let transfers = TransfersPanel()
    let overlay = OverlayHost()
    private let root = BrowserView()
    private var watchers: [NSObjectProtocol] = []
    private(set) var showsDetails = Preferences.shared.showsDetails
    private(set) var showsTransfers = false
    private(set) var previewItems: [URL] = []
    private var previewing: Task<Void, Never>?
    var onClose: ((BrowserWindowController) -> Void)?

    /// Asks for a folder to download into. Replaced by the checks, which can't answer a panel.
    lazy var chooseFolder: (@escaping (URL?) -> Void) -> Void = { [weak self] done in
        guard let window = self?.window, !App.isHeadless else { return done(nil) }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Where should downloads go?"
        panel.beginSheetModal(for: window) { done($0 == .OK ? panel.url : nil) }
    }

    /// Asks for files and folders to upload.
    lazy var chooseFiles: (@escaping ([URL]) -> Void) -> Void = { [weak self] done in
        guard let window = self?.window, !App.isHeadless else { return done([]) }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Upload"
        panel.beginSheetModal(for: window) { done($0 == .OK ? panel.urls : []) }
    }

    init() {
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 680), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Look.window.ns()
        window.minSize = NSSize(width: 760, height: 460)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = App.name
        super.init(window: window)
        window.delegate = self
        window.contentView = root
        for view in [files, state, toolbar, status, transfers, details, sidebar, overlay] as [NSView] { root.addSubview(view) }
        root.arrange = { [weak self] in self?.arrange() }
        overlay.returnFocus = files.table
        wire()
        refreshState()
        refreshListing()
        if App.isHeadless {
            window.setFrameOrigin(App.offScreen)
        } else {
            window.center()
            window.setFrameAutosaveName("Browser")
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { watchers.forEach(NotificationCenter.default.removeObserver) }

    // MARK: Layout

    private func arrange() {
        let bounds = root.bounds
        let side: CGFloat = 220
        sidebar.frame = CGRect(x: 0, y: 0, width: side, height: bounds.height)
        let width = bounds.width - side
        toolbar.frame = CGRect(x: side, y: 0, width: width, height: 52)
        status.frame = CGRect(x: side, y: bounds.height - 28, width: width, height: 28)
        let detailsWidth: CGFloat = showsDetails && width > 620 ? 280 : 0
        details.isHidden = detailsWidth == 0
        details.frame = CGRect(x: bounds.width - detailsWidth, y: 52, width: detailsWidth, height: bounds.height - 80)
        let middle = bounds.height - 80
        let panel = showsTransfers ? min(transfers.wantedHeight, max(middle - 120, 72)) : 0
        transfers.isHidden = !showsTransfers
        transfers.frame = CGRect(x: side, y: bounds.height - 28 - panel, width: width - detailsWidth, height: panel)
        let list = CGRect(x: side, y: 52, width: width - detailsWidth, height: middle - panel)
        files.frame = list
        // The column headings stay in sight above it.
        state.frame = CGRect(x: list.minX, y: list.minY + 28, width: list.width, height: max(list.height - 28, 0))
        overlay.frame = bounds
    }

    // MARK: Wiring

    private func wire() {
        model.onListing = { [weak self] in self?.refreshListing() }
        model.onState = { [weak self] in self?.refreshState() }
        model.ask = { [weak self] prompt in await self?.ask(prompt) ?? nil }

        sidebar.onOpen = { [weak self] connection, pin in self?.open(connection, pin: pin) }
        sidebar.onAdd = { [weak self] in self?.addConnection() }
        sidebar.onEdit = { [weak self] in self?.edit($0) }
        sidebar.onDuplicate = { [weak self] in self?.duplicate($0) }
        sidebar.onDelete = { [weak self] in self?.remove($0) }
        sidebar.onDisconnect = { [weak self] connection in
            if self?.model.connection?.id == connection.id { self?.disconnect() }
        }
        sidebar.onUnpin = { connection, pin in ConnectionStore.shared.setPinned(false, pin, in: connection.id) }
        sidebar.onSettings = { [weak self] in self?.showSettings() }
        sidebar.onUpdate = { [weak self] in self?.showUpdate() }
        sidebar.updateWords = Updates.sidebarWords

        toolbar.backButton.action = { [weak self] in self?.model.back() }
        toolbar.forwardButton.action = { [weak self] in self?.model.forward() }
        toolbar.upButton.action = { [weak self] in self?.model.up() }
        toolbar.reloadButton.action = { [weak self] in self?.model.reload() }
        toolbar.goButton.action = { [weak self] in self?.goTo() }
        toolbar.uploadButton.action = { [weak self] in self?.pickUpload() }
        toolbar.folderButton.action = { [weak self] in self?.newFolder() }
        toolbar.detailsButton.action = { [weak self] in self?.toggleDetails() }
        toolbar.filter.onChange = { [weak self] in self?.model.filter = $0 }
        toolbar.filter.onCancel = { [weak self] in
            guard let self else { return }
            self.toolbar.filter.stringValue = ""
            self.model.filter = ""
            self.window?.makeFirstResponder(self.files.table)
        }
        toolbar.filter.onCommit = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.files.table)
        }
        toolbar.crumbs.onGo = { [weak self] in self?.model.go(to: $0) }
        toolbar.crumbs.onText = { [weak self] text in
            guard let self else { return }
            Task { await self.model.goTo(text) }
        }
        toolbar.crumbs.onPin = { [weak self] in self?.model.togglePin() }

        files.onOpen = { [weak self] in self?.open($0) }
        files.onSelection = { [weak self] in self?.selectionChanged() }
        files.onSort = { [weak self] key, ascending in self?.model.sort(by: key, ascending: ascending) }
        files.onNearEnd = { [weak self] in self?.nearEnd() }
        files.canDrop = { [weak self] in self?.canDrop(into: $0) ?? false }
        files.onDropFiles = { [weak self] urls, target in self?.upload(urls, into: target) }
        files.onDropEntries = { [weak self] entries, source, target, copy in self?.dropped(entries, from: source, into: target, copy: copy) }
        files.onPromise = { [weak self] entry, url, done in self?.fetch(entry, to: url, done: done) }
        files.table.menuProvider = { [weak self] in self?.contextMenu() }
        files.table.onKey = { [weak self] in self?.key($0) ?? false }

        state.canDrop = { [weak self] in self?.canDrop(into: nil) ?? false }
        state.onDropFiles = { [weak self] in self?.upload($0, into: nil) }

        status.moreButton.action = { [weak self] in self?.model.loadMore() }
        status.allButton.action = { [weak self] in self?.model.loadMore(all: true) }
        status.stopButton.action = { [weak self] in self?.model.stopLoading() }
        status.transfersButton.action = { [weak self] in self?.toggleTransfers() }

        details.fetch = { [weak self] entry in
            guard let self else { throw LocalError("Closed.") }
            return try await self.model.details(entry)
        }
        details.measure = { [weak self] entry in
            guard let self else { throw LocalError("Closed.") }
            return try await self.model.measure(entry)
        }
        details.pathText = { [weak self] in self?.model.pathText($0) ?? "" }
        details.locationText = { [weak self] in self?.model.locationText ?? "" }
        details.traits = { [weak self] in self?.model.traits ?? .s3 }
        details.onDownload = { [weak self] in self?.downloadSelected() }
        details.onShare = { [weak self] in self?.share() }
        details.onCopyPath = { [weak self] in self?.copyPath() }

        transfers.onClose = { [weak self] in self?.toggleTransfers() }
        transfers.onShow = { [weak self] in self?.reveal($0) }

        let center = NotificationCenter.default
        for name in [Notification.Name.transferListChanged, .transfersTicked] {
            watchers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshTransfers() }
            })
        }
        watchers.append(center.addObserver(forName: .connectionsChanged, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshState() }
        })
        watchers.append(center.addObserver(forName: .settingsChanged, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.recolour() }
        })
        refreshTransfers()
    }

    /// The accent colour changed: everything that carries it is drawn again.
    private func recolour() {
        sidebar.reload()
        refreshState()
        refreshListing()
        details.reset()
        selectionChanged()
        func redraw(_ view: NSView) {
            (view as? DotButton)?.redraw()
            view.needsLayout = true
            view.needsDisplay = true
            view.subviews.forEach(redraw)
        }
        redraw(root)
    }

    // MARK: Showing what the model holds

    private func refreshListing() {
        let select = model.selectWhenListed
        if !select.isEmpty, model.phase == .loaded { model.selectWhenListed = [] }
        files.show(model.shown, alsoSelect: select)
        refreshStateView()
        refreshStatus()
    }

    private func refreshState() {
        toolbar.backButton.isEnabled = model.canGoBack
        toolbar.forwardButton.isEnabled = model.canGoForward
        toolbar.upButton.isEnabled = model.parent != nil
        toolbar.reloadButton.isEnabled = model.connection != nil
        toolbar.goButton.isHidden = model.connection == nil
        toolbar.uploadButton.isEnabled = model.location.bucket != nil
        toolbar.folderButton.isEnabled = model.location.bucket != nil
        toolbar.detailsButton.isOn = showsDetails
        toolbar.filter.isHidden = model.connection == nil
        if toolbar.filter.stringValue != model.filter { toolbar.filter.stringValue = model.filter }
        toolbar.crumbs.isHidden = model.connection == nil
        toolbar.crumbs.set(model.crumbs, text: model.locationText, pinned: model.isPinned, canPin: model.location.bucket != nil)
        files.showSort(model.sortKey, ascending: model.ascending)
        sidebar.current = (model.connection?.id, model.isPinned ? model.location.pin : nil)
        window?.title = model.connection.map { "\($0.name) — \(model.location.name)" } ?? App.name
        refreshStateView()
        refreshStatus()
        if files.selected.isEmpty { selectionChanged() }
    }

    private func refreshStateView() {
        var shown = true
        if ConnectionStore.shared.connections.isEmpty {
            state.show(glyph: Glyphs.plug, title: "Add a connection", message: "Enter your keys to browse a bucket or a folder of one.", button: "Add Connection") { [weak self] in self?.addConnection() }
        } else if model.connection == nil {
            state.show(glyph: Glyphs.bucket, title: "Pick a connection", message: "Choose one on the left.")
        } else {
            switch model.phase {
            case .failed(let words, let denied):
                if denied && model.location.bucket == nil {
                    state.show(glyph: Glyphs.lock, title: "Can't list buckets", message: "These keys aren't allowed to. Open a bucket they can use by its name.", button: "Open Bucket…") { [weak self] in self?.openBucket() }
                } else if denied {
                    state.show(glyph: Glyphs.lock, title: "Access denied", message: "These keys can't open this folder.", bad: true, button: "Go to…") { [weak self] in self?.goTo() }
                } else {
                    state.show(glyph: Glyphs.warning, title: "Couldn't open", message: words, bad: true, button: "Try Again") { [weak self] in self?.model.reload() }
                }
            case .loaded where model.shown.isEmpty:
                if !model.entries.isEmpty {
                    state.show(glyph: Glyphs.search, title: "No matches", message: "Nothing here matches “\(model.filter)”.")
                } else if model.location.bucket == nil {
                    state.show(glyph: Glyphs.bucket, title: "No buckets", message: "This account has none yet.")
                } else {
                    state.show(glyph: Glyphs.upload, title: "Empty folder", message: "Drop files here to upload them.", button: "Upload…") { [weak self] in self?.pickUpload() }
                }
            default:
                shown = false
            }
        }
        state.isHidden = !shown
        // The column headings stay; only the rows give way.
        files.table.isHidden = false
    }

    private func refreshStatus() {
        var summary = model.summary
        if case .failed = model.phase { summary = "" }
        let count = files.selected.count
        if count > 0 { summary += " · \(count) selected" }
        let notice = model.activity.map { $0 + "…" } ?? model.notice?.text ?? ""
        status.set(summary: summary, notice: notice, bad: model.activity == nil && model.notice?.bad == true, more: model.hasMore && !model.isLoadingMore, loading: model.isLoadingMore)
    }

    /// The end of the list came into sight: a folder that goes on gets its next thousand. Not while a filter
    /// is on, when the end of what matches says nothing about the end of what is listed.
    private func nearEnd() {
        guard model.hasMore, !model.isLoadingMore, model.filter.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.loadMore()
    }

    private func refreshTransfers() {
        let manager = TransferManager.shared
        status.set(progress: manager.overall, count: manager.active.count, words: manager.overallWords)
    }

    private func selectionChanged() {
        if !details.isHidden || App.isHeadless {
            details.show(files.selected, location: model.location, listed: model.entries.count)
        }
        refreshStatus()
        if !files.selected.isEmpty { model.clearNotice() }
    }

    // MARK: Connections

    func open(_ connection: Connection, pin: String? = nil) {
        overlay.dismiss()
        toolbar.crumbs.endEditing(refocus: false)
        if model.connection?.id != connection.id || pin == nil {
            model.open(ConnectionStore.shared.connection(connection.id) ?? connection)
        }
        if let pin, let place = Location(pin: pin) { model.go(to: place) }
        window?.makeFirstResponder(files.table)
    }

    @objc func addConnection() {
        overlay.present(ConnectionEditor(nil) { [weak self] saved in
            if let saved { self?.open(saved) }
        })
    }

    /// Closes the connection the window is on: listing stops, the window empties, and the sign-in is let go
    /// unless another window or a transfer still uses it. The saved connection stays in the sidebar.
    @objc func disconnect() {
        guard let connection = model.connection else { return }
        let leave: () -> Void = { [weak self] in
            guard let self else { return }
            self.overlay.dismiss()
            self.toolbar.crumbs.endEditing(refocus: false)
            let client = self.model.client
            self.model.close()
            // Nothing is opened by itself next time, until a connection is picked again.
            Preferences.shared.lastConnection = ""
            self.details.reset()
            let others = AppDelegate.shared?.browsers.contains { $0 !== self && $0.model.connection?.id == connection.id } ?? false
            let busy = TransferManager.shared.active.contains { $0.client === client }
            if !others, !busy { ConnectionStore.shared.disconnect(connection.id) }
            self.window?.makeFirstResponder(self.files.table)
        }
        // Text typed into a file and not saved is asked about first.
        if let viewer, viewer.isDirty { viewer.ifSettled(leave) } else { leave() }
    }

    /// Asks for a bucket's name and opens it: the way in for keys that can't list buckets.
    @objc func openBucket() {
        guard model.connection != nil, model.traits.hasBuckets, model.floor == nil, let client = model.client else { return }
        let note = model.bucketsDenied ? "These keys can't list buckets. Type the name of one they can open." : "Type the name of a bucket, or bucket/folder."
        overlay.present(TextCard(title: "Open Bucket", note: note, placeholder: "bucket or bucket/folder", confirm: "Open", mono: true, check: { client.parse($0, home: nil) == nil ? "That is not a bucket's name." : nil }) { [weak self] text in
            guard let self else { return }
            Task { await self.model.goTo(text) }
        })
    }

    func edit(_ connection: Connection) {
        overlay.present(ConnectionEditor(connection) { [weak self] saved in
            guard let self, let saved, self.model.connection?.id == saved.id else { return }
            self.open(saved)
        })
    }

    func duplicate(_ connection: Connection) {
        var copy = connection
        copy.id = UUID().uuidString
        copy.name = connection.name + " copy"
        try? ConnectionStore.shared.save(copy, secret: ConnectionStore.shared.secrets.secret(for: connection.id))
    }

    func remove(_ connection: Connection) {
        Task {
            let prompt = Prompt(title: "Delete “\(connection.name)”?", message: "The connection and its secret key are removed from this Mac. Nothing on the server changes.", buttons: ["Delete", "Cancel"], destructive: true)
            guard await ask(prompt) == 0 else { return }
            if model.connection?.id == connection.id { model.close() }
            ConnectionStore.shared.remove(connection.id)
        }
    }

    @objc func showSettings() {
        let card = SettingsCard()
        card.pickFolder = chooseFolder
        card.onCheck = { Updates.check() }
        overlay.present(card)
    }

    // MARK: New versions

    /// The update card, when this window shows it.
    var updateCard: UpdateCard? { overlay.card as? UpdateCard }

    /// Shows the update card here. A file with unsaved text is asked about first.
    func showUpdate() {
        guard updateCard == nil else { return }
        let present = { [weak self] in
            guard let self else { return }
            self.overlay.present(UpdateCard(model: Updates.model))
        }
        if let viewer {
            viewer.ifSettled {
                viewer.close()
                present()
            }
        } else {
            present()
        }
    }

    /// The model of new versions changed: the card and the sidebar's line say what it now holds.
    func refreshUpdate() {
        updateCard?.render()
        sidebar.updateWords = Updates.sidebarWords
    }

    // MARK: Questions

    func ask(_ prompt: Prompt) async -> Int? {
        await withCheckedContinuation { continuation in
            overlay.present(PromptCard(prompt) { continuation.resume(returning: $0) })
        }
    }

    // MARK: Opening and going

    func open(_ entry: Entry) {
        if entry.isContainer {
            model.open(entry)
        } else {
            view(entry)
        }
    }

    // MARK: The viewer

    /// The file open in the window, when one is.
    var viewer: ViewerCard? { overlay.card as? ViewerCard }

    /// Opens a file inside the window: text to read and change, a picture, a PDF, sound or film.
    func view(_ entry: Entry) {
        guard entry.kind == .object else { return }
        let card = ViewerCard(entry, among: model.shown, model: model)
        card.onDownload = { [weak self, weak card] entry in
            self?.startDownload([entry]) { folder in card?.say("Downloading to \(folder.lastPathComponent).") }
        }
        card.onQuickLook = { [weak self] in self?.quickLook([$0]) }
        card.onShow = { [weak self] in self?.files.select([$0.key]) }
        overlay.present(card)
    }

    @objc func saveViewer() { viewer?.save() }
    @objc func findNext() { viewer?.findNext() }
    @objc func findPrevious() { viewer?.findNext(back: true) }

    @objc func openSelected() {
        if let entry = files.selected.first, files.selected.count == 1 { open(entry) }
    }

    @objc func goBack() { model.back() }
    @objc func goForward() { model.forward() }
    @objc func goUp() { model.up() }
    @objc func goHome() { model.go(to: model.home) }
    @objc func reload() { model.reload() }
    @objc func goTo() { toolbar.crumbs.edit() }
    @objc func togglePin() { model.togglePin() }
    @objc func focusFilter() {
        if let viewer { return viewer.find() }
        toolbar.filter.focus()
    }
    @objc func loadMore() { model.loadMore() }
    @objc func loadAll() { model.loadMore(all: true) }
    @objc func stopLoading() { model.stopLoading() }

    @objc func toggleDetails() {
        showsDetails.toggle()
        Preferences.shared.showsDetails = showsDetails
        toolbar.detailsButton.isOn = showsDetails
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        details.reset()
        selectionChanged()
    }

    @objc func toggleTransfers() {
        showsTransfers.toggle()
        status.transfersButton.isOn = showsTransfers
        root.needsLayout = true
    }

    private func showTransfers() {
        if !showsTransfers { toggleTransfers() }
    }

    // MARK: Folders and names

    @objc func newFolder() {
        guard model.location.bucket != nil else { return }
        overlay.present(TextCard(title: "New Folder", placeholder: "Name", confirm: "Create", check: { BrowserModel.problem(withName: $0) }) { [weak self] name in
            guard let self else { return }
            Task { _ = await self.model.makeFolder(named: name) }
        })
    }

    @objc func renameSelected() {
        guard files.selected.count == 1, let entry = files.selected.first, entry.kind != .bucket else { return }
        overlay.present(TextCard(title: "Rename", value: entry.name, confirm: "Rename", check: { BrowserModel.problem(withName: $0) }) { [weak self] name in
            guard let self, name.trimmingCharacters(in: .whitespaces) != entry.name else { return }
            Task { _ = await self.model.rename(entry, to: name) }
        })
    }

    @objc func moveSelected() {
        let chosen = files.selected.filter { $0.kind != .bucket }
        guard !chosen.isEmpty, let bucket = model.location.bucket, let client = model.client else { return }
        let floor = model.floor
        let parse: (String) -> S3Path? = { text in
            guard var path = client.parse(text, home: floor) else { return nil }
            if !path.key.isEmpty, !path.key.hasSuffix("/") { path.key += "/" }
            return path
        }
        let title = chosen.count == 1 ? "Move “\(chosen[0].name)” to" : "Move \(Words.items(chosen.count)) to"
        overlay.present(TextCard(title: title, note: "A folder, as \(model.pathHint)/", value: model.locationText, confirm: "Move", mono: true, check: { parse($0) == nil ? "That is not a path." : nil }) { [weak self] text in
            guard let self, let target = parse(text) else { return }
            Task { _ = await self.model.place(chosen, from: bucket, into: target, move: true) }
        })
    }

    @objc func deleteSelected() {
        let chosen = files.selected
        guard !chosen.isEmpty else { return }
        Task { _ = await model.delete(chosen) }
    }

    // MARK: Copy and paste

    @objc func copy(_ sender: Any?) {
        guard let connection = model.connection, let bucket = model.location.bucket, !files.selected.isEmpty else { return }
        Clipboard.held = (connection.id, bucket, files.selected)
        Pasteboard.write(files.selected.map { model.pathText($0) }.joined(separator: "\n"))
        model.say(files.selected.count == 1 ? "Copied. Paste it in another folder." : "Copied \(Words.items(files.selected.count)).")
    }

    @objc func paste(_ sender: Any?) {
        guard let held = Clipboard.held, held.connection == model.connection?.id, let path = model.location.path else { return }
        Task { _ = await model.place(held.entries, from: held.bucket, into: path, move: false) }
    }

    @objc func copyPath() {
        let chosen = files.selected
        Pasteboard.write(chosen.isEmpty ? model.locationText : chosen.map { model.pathText($0) }.joined(separator: "\n"))
        model.say("Path copied.")
    }

    @objc func copyAddress() {
        guard let entry = files.selected.first, let url = model.address(entry) else { return }
        Pasteboard.write(url.absoluteString)
        model.say("URL copied.")
    }

    @objc func share() {
        guard model.traits.canShare, files.selected.count == 1, let entry = files.selected.first, entry.kind == .object else { return }
        overlay.present(ShareCard(name: entry.name, make: { [weak self] in self?.model.shareLink(entry, seconds: $0) }, copy: { [weak self] in
            Pasteboard.write($0.absoluteString)
            self?.model.say("Link copied.")
        }))
    }

    // MARK: Uploading

    func canDrop(into target: Entry?) -> Bool {
        guard model.connection != nil else { return false }
        if let target { return target.isContainer }
        return model.location.bucket != nil
    }

    private func path(of target: Entry?) -> S3Path? {
        guard let target else { return model.location.path }
        switch target.kind {
        case .bucket: return S3Path(bucket: target.key, key: "")
        case .folder: return model.location.bucket.map { S3Path(bucket: $0, key: target.key) }
        case .object: return nil
        }
    }

    @objc func pickUpload() {
        guard model.location.bucket != nil else { return }
        chooseFiles { [weak self] urls in
            if !urls.isEmpty { self?.upload(urls, into: nil) }
        }
    }

    func upload(_ urls: [URL], into target: Entry?) {
        guard let path = path(of: target) else { return }
        Task {
            if await model.upload(urls, into: path) != nil { showTransfers() }
        }
    }

    private func dropped(_ entries: [Entry], from source: FileList, into target: Entry?, copy: Bool) {
        guard let path = path(of: target), let from = (source.window?.windowController as? BrowserWindowController)?.model else { return }
        guard from.connection?.id == model.connection?.id, let bucket = from.location.bucket else {
            model.say("Drag between folders of one connection.", bad: true)
            return
        }
        Task {
            _ = await model.place(entries, from: bucket, into: path, move: !copy)
            if !copy, from !== model { from.reload(quiet: true) }
        }
    }

    // MARK: Downloading

    @objc func downloadSelected() {
        startDownload(files.selected)
    }

    /// Downloads to the folder chosen in Settings, or asks for one. `started` hears where they are going.
    func startDownload(_ entries: [Entry], started: ((URL) -> Void)? = nil) {
        let chosen = entries.filter { $0.kind != .bucket }
        guard !chosen.isEmpty else { return }
        if let folder = Preferences.shared.downloadFolder {
            let url = URL(fileURLWithPath: folder, isDirectory: true)
            if download(chosen, to: url) != nil { started?(url) }
        } else {
            chooseFolder { [weak self] folder in
                if let folder, self?.download(chosen, to: folder) != nil { started?(folder) }
            }
        }
    }

    @discardableResult
    func download(_ chosen: [Entry], to folder: URL) -> Transfer? {
        let transfer = model.download(chosen, to: folder)
        if transfer != nil { showTransfers() }
        return transfer
    }

    /// A row was dragged to the Finder: fetch it to where it was dropped.
    private func fetch(_ entry: Entry, to url: URL, done: @escaping (Error?) -> Void) {
        let transfer = model.download([entry], to: url.deletingLastPathComponent(), exact: entry.kind == .object ? url : nil)
        guard let transfer else { return done(LocalError("Nothing to fetch.")) }
        showTransfers()
        transfer.whenOver = { state in
            if case .failed(let why) = state { done(LocalError(why)) } else { done(state == .done ? nil : CancellationError()) }
        }
    }

    private func reveal(_ transfer: Transfer) {
        guard !App.isHeadless else { return }
        let landed = transfer.landed
        if landed.isEmpty, let folder = transfer.folder {
            NSWorkspace.shared.open(folder)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(landed)
        }
    }

    // MARK: Quick Look

    static let previewLimit: Int64 = 512 << 20

    /// Fetches what is selected and shows it. The files go to a cache that is emptied when the app quits.
    @objc func preview() { quickLook(files.selected) }

    func quickLook(_ entries: [Entry]) {
        let chosen = entries.filter { $0.kind == .object }
        guard !chosen.isEmpty else { return }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
            return
        }
        if let big = chosen.first(where: { $0.size > Self.previewLimit }) {
            model.say("“\(big.name)” is too big to preview. Download it instead.", bad: true)
            return
        }
        previewing?.cancel()
        previewing = Task { [weak self] in
            guard let self else { return }
            self.model.say("Fetching preview…")
            var urls: [URL] = []
            do {
                for entry in chosen.prefix(20) {
                    urls.append(try await self.model.fetchForPreview(entry))
                    try Task.checkCancellation()
                }
            } catch {
                if !(error is CancellationError) { self.model.say(error.plainWords, bad: true) }
                return
            }
            self.model.clearNotice()
            self.previewItems = urls
            guard !App.isHeadless, let panel = QLPreviewPanel.shared() else { return }
            if panel.isVisible { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
        }
    }

    /// For the checks: waits for a preview being fetched.
    func previewed() async { await previewing?.value }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { !previewItems.isEmpty }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewItems.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { previewItems.indices.contains(index) ? previewItems[index] as NSURL : nil }
    }

    // MARK: Keys and menus

    private func key(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (event.keyCode, flags) {
        case (49, []): preview(); return true                       // Space
        case (36, []), (76, []): renameSelected(); return true      // Return
        case (51, [.command]): deleteSelected(); return true        // ⌘⌫
        case (125, [.command]): openSelected(); return true         // ⌘↓
        case (126, [.command]): goUp(); return true                 // ⌘↑
        case (53, []):
            if !model.filter.isEmpty {
                toolbar.filter.stringValue = ""
                model.filter = ""
                return true
            }
            return false
        default: return false
        }
    }

    func contextMenu() -> NSMenu? {
        guard model.connection != nil else { return nil }
        let chosen = files.selected
        let menu = NSMenu()
        menu.autoenablesItems = false
        let one = chosen.count == 1 ? chosen.first : nil
        let inBucket = model.location.bucket != nil
        if chosen.isEmpty {
            menu.addItem(ActionItem("New Folder", enabled: inBucket) { [weak self] in self?.newFolder() })
            menu.addItem(ActionItem("Upload…", enabled: inBucket) { [weak self] in self?.pickUpload() })
            menu.addItem(ActionItem("Paste", enabled: canPaste) { [weak self] in self?.paste(nil) })
            menu.addItem(.separator())
            menu.addItem(ActionItem("Copy Path", enabled: inBucket) { [weak self] in self?.copyPath() })
            menu.addItem(ActionItem("Reload") { [weak self] in self?.model.reload() })
            return menu
        }
        if let one {
            menu.addItem(ActionItem("Open") { [weak self] in self?.open(one) })
        }
        if let one, one.kind == .bucket, model.bucketsDenied {
            // A bucket the list only knows because it was opened by name.
            menu.addItem(ActionItem("Forget Bucket") { [weak self] in self?.model.forget(bucket: one.key) })
        }
        if one?.isContainer != true {
            menu.addItem(ActionItem("Quick Look", enabled: chosen.contains { $0.kind == .object }) { [weak self] in self?.preview() })
        }
        let movable = !chosen.contains { $0.kind == .bucket }
        menu.addItem(ActionItem("Download", enabled: movable) { [weak self] in self?.downloadSelected() })
        if model.traits.canShare {
            menu.addItem(ActionItem("Share Link…", enabled: one?.kind == .object) { [weak self] in self?.share() })
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("Copy", enabled: movable) { [weak self] in self?.copy(nil) })
        menu.addItem(ActionItem("Copy Path") { [weak self] in self?.copyPath() })
        if model.traits.hasAddresses {
            menu.addItem(ActionItem("Copy URL", enabled: one != nil) { [weak self] in self?.copyAddress() })
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("Rename…", enabled: one != nil && movable) { [weak self] in self?.renameSelected() })
        menu.addItem(ActionItem("Move to…", enabled: movable) { [weak self] in self?.moveSelected() })
        menu.addItem(.separator())
        menu.addItem(ActionItem("Delete…", enabled: movable) { [weak self] in self?.deleteSelected() })
        return menu
    }

    var canPaste: Bool {
        guard let held = Clipboard.held else { return false }
        return held.connection == model.connection?.id && model.location.bucket != nil
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(focusFilter) { item.title = viewer == nil ? "Filter" : "Find…" }
        if let viewer {
            // A file is open: its own commands, and nothing of the list behind it.
            switch item.action {
            case #selector(saveViewer): return viewer.canSave
            case #selector(focusFilter), #selector(findNext), #selector(findPrevious): return viewer.isText
            default: return false
            }
        }
        if overlay.card != nil {
            // A card is up: only what belongs to the text in it, and the window, stays in reach.
            return false
        }
        let chosen = files.selected
        let movable = !chosen.isEmpty && !chosen.contains { $0.kind == .bucket }
        let inBucket = model.location.bucket != nil
        // While text is being typed, the keys that mean something in text stay with the text.
        if window?.firstResponder is NSTextView {
            switch item.action {
            case #selector(deleteSelected), #selector(openSelected), #selector(goUp), #selector(copy(_:)), #selector(paste(_:)), #selector(disconnect): return false
            default: break
            }
        }
        switch item.action {
        case #selector(addConnection), #selector(showSettings): return true
        case #selector(saveViewer), #selector(findNext), #selector(findPrevious): return false
        case #selector(goBack): return model.canGoBack
        case #selector(goForward): return model.canGoForward
        case #selector(goUp): return model.parent != nil
        case #selector(goHome), #selector(reload), #selector(goTo), #selector(focusFilter): return model.connection != nil
        case #selector(loadMore), #selector(loadAll): return model.hasMore && !model.isLoadingMore
        case #selector(stopLoading): return model.isLoadingMore
        case #selector(disconnect): return model.connection != nil
        case #selector(openBucket): return model.connection != nil && model.traits.hasBuckets && model.floor == nil
        case #selector(togglePin):
            item.title = model.isPinned ? "Unpin Folder" : "Pin Folder"
            return inBucket
        case #selector(toggleDetails):
            item.title = showsDetails ? "Hide Details" : "Show Details"
            return true
        case #selector(toggleTransfers):
            item.title = showsTransfers ? "Hide Transfers" : "Show Transfers"
            return true
        case #selector(newFolder), #selector(pickUpload): return inBucket
        case #selector(openSelected): return chosen.count == 1
        case #selector(preview): return chosen.contains { $0.kind == .object }
        case #selector(share): return chosen.count == 1 && chosen[0].kind == .object && model.traits.canShare
        case #selector(renameSelected): return chosen.count == 1 && movable
        case #selector(downloadSelected), #selector(moveSelected), #selector(deleteSelected), #selector(copy(_:)): return movable
        case #selector(paste(_:)): return canPaste
        case #selector(copyPath): return inBucket || !chosen.isEmpty
        case #selector(copyAddress): return chosen.count == 1 && model.traits.hasAddresses
        default: return true
        }
    }

    // MARK: Window

    func show() {
        guard let window else { return }
        if App.isHeadless {
            window.orderFrontRegardless()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        window.makeFirstResponder(files.table)
        root.layoutSubtreeIfNeeded()
    }

    func windowDidBecomeKey(_ notification: Notification) { files.table.enumerateAvailableRowViews { view, _ in view.needsDisplay = true } }
    func windowDidResignKey(_ notification: Notification) { files.table.enumerateAvailableRowViews { view, _ in view.needsDisplay = true } }

    /// A window with unsaved text in it asks before it goes.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let viewer, viewer.isDirty else { return true }
        viewer.ifSettled { [weak self] in
            self?.overlay.dismiss()
            self?.window?.close()
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        previewing?.cancel()
        onClose?(self)
    }
}
