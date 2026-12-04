import AppKit

/// The card that offers a new version: what is new in it, and the buttons that install it or put it off.
/// It shows whatever the model holds and is drawn again each time that changes.
final class UpdateCard: Card {
    private let model: UpdateModel
    private let titleLabel = makeLabel(size: 15, weight: .semibold, color: Look.text)
    private let subLabel = makeLabel(size: 12.5, color: Look.secondary)
    private let messageLabel = makeLabel(size: 12.5, color: Look.secondary)
    private let percentLabel = makeLabel(size: 12, color: Look.secondary, digits: true)
    private let bar = DotBar()
    private let notesBack = Surface(Look.field)
    private let scroll = NSScrollView()
    private let notesView: NSTextView
    private var buttons: [DotButton] = []
    private var leftButton: DotButton?
    private var showsNotes = false
    private var showsBar = false
    private var notesKey = ""
    private var notesHeight: CGFloat = 0
    private var primary: (() -> Void)?

    private static let width: CGFloat = 520
    private static let notesInset: CGFloat = 14
    private static let tallestNotes: CGFloat = 250

    init(model: UpdateModel) {
        self.model = model
        // Text laid out by hand, so the layout can draw the boxes behind code and the bars beside quotations.
        let storage = NSTextStorage()
        let layout = UpdateNotesLayout()
        let container = NSTextContainer(size: CGSize(width: Self.width - 44 - Self.notesInset * 2, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        notesView = NSTextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)

        notesView.isEditable = false
        notesView.isSelectable = true
        notesView.drawsBackground = false
        notesView.textContainerInset = .zero
        notesView.isVerticallyResizable = true
        notesView.isHorizontallyResizable = false
        notesView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = notesView
        notesBack.layer?.cornerRadius = Look.radius
        notesBack.layer?.cornerCurve = .continuous
        notesBack.addSubview(scroll)
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.maximumNumberOfLines = 5
        percentLabel.alignment = .right
        for view in [titleLabel, subLabel, notesBack, messageLabel, bar, percentLabel] as [NSView] { addSubview(view) }
        render()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: What it says

    /// Takes up what the model holds now.
    func render() {
        let version = model.release?.version ?? ""
        let named = "\(App.name) \(version)"
        var title = "", sub = "", message = ""
        var made: [DotButton] = []
        var left: DotButton?
        showsNotes = false
        showsBar = false
        primary = nil

        func button(_ words: String, _ style: DotButton.Style = .normal, _ action: @escaping () -> Void) -> DotButton {
            DotButton(words, style: style, action: action)
        }
        let model = model
        let close = { [weak self] in self?.close() ?? () }
        var size = ""
        if let bytes = model.release?.size { size = " · " + Words.size(bytes) }

        switch model.phase {
        case .idle, .checking:
            title = "Looking for a new version…"
            sub = "This copy is \(App.name) \(AppVersion.running)."
            made = [button("Close", .normal, close)]
        case .current:
            title = "\(App.name) is up to date"
            sub = "Version \(AppVersion.running) is the newest."
            made = [button("Done", .primary, close)]
            primary = close
        case .available:
            title = "\(named) is out"
            sub = "You have \(AppVersion.running)\(size)"
            showsNotes = true
            let install = { model.install() }
            made = [button("Install", .primary, install), button("Later", .normal, close)]
            primary = install
            left = button("Skip This Version", .plain) { model.skip(); close() }
        case .downloading(let fraction):
            title = "Downloading \(named)"
            sub = "You have \(AppVersion.running)\(size)"
            showsNotes = true
            showsBar = true
            bar.set(fraction, animated: bar.fraction > 0 && fraction > bar.fraction)
            percentLabel.stringValue = "\(Int((fraction * 100).rounded(.down)))%"
            made = [button("Cancel", .normal) { model.cancel() }]
        case .verifying:
            title = "Checking \(named)"
            sub = "Making sure it is \(App.name), signed by its developer and checked by Apple."
            showsNotes = true
            showsBar = true
            bar.set(1)
            percentLabel.stringValue = "100%"
            made = [button("Cancel", .normal) { model.cancel() }]
        case .ready(let why):
            title = "\(named) is ready"
            sub = why
            message = "It goes in when \(App.name) restarts, or the next time you quit."
            let restart = { model.restartNow() }
            made = [button("Restart Now", .primary, restart), button("Later", .normal, close)]
            primary = restart
        case .restarting:
            title = "Restarting"
            sub = "\(named) is in place."
        case .byHand(let why):
            title = "\(named) is downloaded"
            sub = "This copy cannot replace itself: \(why)."
            message = "Open the disk image and drag \(App.name) to Applications."
            let open = { model.openImage() }
            made = [button("Open Disk Image", .primary, open), button("Close", .normal, close)]
            primary = open
        case .failed(let why):
            if model.release != nil {
                title = "\(named) was not installed"
                sub = "You have \(AppVersion.running)\(size)"
                let again = { model.install() }
                made = [button("Try Again", .primary, again), button("Close", .normal, close)]
                primary = again
                left = button("Release Page", .plain) { model.openPage() }
            } else {
                title = "Could not look for a new version"
                sub = "This copy is \(App.name) \(AppVersion.running)."
                let again = { model.check() }
                made = [button("Try Again", .primary, again), button("Close", .normal, close)]
                primary = again
            }
            message = why
        }

        titleLabel.stringValue = title
        subLabel.stringValue = sub
        subLabel.lineBreakMode = .byTruncatingTail
        messageLabel.stringValue = message
        messageLabel.isHidden = message.isEmpty
        if case .failed = model.phase { messageLabel.textColor = Look.red.mixed(with: Look.text, 0.25).ns() } else { messageLabel.textColor = Look.secondary.ns() }
        bar.isHidden = !showsBar
        percentLabel.isHidden = !showsBar
        if !showsBar { bar.set(0, animated: false) }

        let notes = showsNotes ? (model.release?.notes ?? "") : ""
        showsNotes = !notes.isEmpty
        notesBack.isHidden = !showsNotes
        let key = "\(notes.hashValue)|\(Look.accent)"
        if showsNotes, key != notesKey {
            notesKey = key
            notesView.textStorage?.setAttributedString(UpdateNotes.render(notes))
            if let layout = notesView.layoutManager, let container = notesView.textContainer {
                layout.ensureLayout(for: container)
                notesHeight = ceil(layout.usedRect(for: container).height)
            }
            notesView.scroll(.zero)
        }

        buttons.forEach { $0.removeFromSuperview() }
        leftButton?.removeFromSuperview()
        buttons = made
        leftButton = left
        buttons.forEach(addSubview)
        if let left { addSubview(left) }
        needsLayout = true
        host?.needsLayout = true
    }

    // MARK: Where it all goes

    private var shownNotesHeight: CGFloat { min(notesHeight, Self.tallestNotes) + Self.notesInset * 2 }

    private var messageHeight: CGFloat {
        guard !messageLabel.stringValue.isEmpty else { return 0 }
        return ceil(messageLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: Self.width - 44, height: 200)).height ?? 17)
    }

    override var cardSize: CGSize {
        var height: CGFloat = 22 + 20 + 6 + 17
        if showsNotes { height += 16 + shownNotesHeight }
        if showsBar { height += 16 + 12 }
        if messageHeight > 0 { height += 12 + messageHeight }
        height += buttons.isEmpty ? 24 : 22 + 28 + 20
        return CGSize(width: Self.width, height: height)
    }

    override func layout() {
        super.layout()
        let wide = bounds.width - 44
        titleLabel.frame = CGRect(x: 22, y: 22, width: wide, height: 20)
        subLabel.frame = CGRect(x: 22, y: 48, width: wide, height: 17)
        var y: CGFloat = 65
        if showsNotes {
            y += 16
            notesBack.frame = CGRect(x: 22, y: y, width: wide, height: shownNotesHeight)
            scroll.frame = notesBack.bounds.insetBy(dx: Self.notesInset, dy: Self.notesInset)
            notesView.frame = CGRect(x: 0, y: 0, width: scroll.bounds.width, height: max(notesHeight, scroll.bounds.height))
            y += shownNotesHeight
        }
        if showsBar {
            y += 16
            bar.frame = CGRect(x: 22, y: y, width: wide - 52, height: 12)
            percentLabel.frame = CGRect(x: bounds.width - 22 - 46, y: y - 2, width: 46, height: 16)
            y += 12
        }
        if messageHeight > 0 {
            y += 12
            messageLabel.frame = CGRect(x: 22, y: y, width: wide, height: messageHeight)
        }
        place(buttons: buttons, y: bounds.height - 48)
        if let leftButton {
            leftButton.frame = CGRect(x: 14, y: bounds.height - 48, width: leftButton.fittingWidth, height: 28)
        }
    }

    override func confirm() { primary?() }

    // MARK: For the checks

    var titleWords: String { titleLabel.stringValue }
    var subWords: String { subLabel.stringValue }
    var messageWords: String { messageLabel.stringValue }
    var notesWords: String { showsNotes ? notesView.string : "" }
    var buttonTitles: [String] { buttons.map(\.title) + (leftButton.map { [$0.title] } ?? []) }
    var barIsShown: Bool { showsBar }

    /// Presses the button with this title.
    func press(_ title: String) {
        (buttons + (leftButton.map { [$0] } ?? [])).first { $0.title == title }?.press()
    }
}
