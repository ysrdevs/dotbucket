import AppKit

/// The path on show as steps to click, and a field to type or paste a path into.
final class CrumbBar: FlippedView {
    var onGo: ((Location) -> Void)?
    var onText: ((String) -> Void)?
    var onPin: (() -> Void)?

    let input = TextInput(placeholder: "s3://bucket/folder", mono: true)
    private let back = CALayer()
    private var steps: [(name: String, place: Location)] = []
    private var buttons: [DotButton] = []
    private var marks: [NSTextField] = []
    private let ellipsis = makeLabel("…", size: 12.5, color: Look.tertiary)
    private let pinButton = DotButton("", symbol: "pin", style: .plain, help: "Pin this folder")
    private var text = "s3://"
    private(set) var isEditing = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        back.backgroundColor = Look.field.cg()
        back.cornerRadius = 7
        back.cornerCurve = .continuous
        layer?.addSublayer(back)
        addSubview(ellipsis)
        addSubview(pinButton)
        addSubview(input)
        input.isHidden = true
        input.onCommit = { [weak self] in
            guard let self else { return }
            let typed = self.input.stringValue
            self.endEditing()
            self.onText?(typed)
        }
        input.onCancel = { [weak self] in self?.endEditing() }
        input.onFocus = { [weak self] focused in if !focused { self?.endEditing(refocus: false) } }
        pinButton.action = { [weak self] in self?.onPin?() }
        setAccessibilityLabel("Path")
    }

    required init?(coder: NSCoder) { fatalError() }

    var names: [String] { steps.map(\.name) }

    func set(_ steps: [(name: String, place: Location)], text: String, pinned: Bool, canPin: Bool) {
        self.steps = steps
        self.text = text
        buttons.forEach { $0.removeFromSuperview() }
        marks.forEach { $0.removeFromSuperview() }
        buttons = []
        marks = []
        for (index, step) in steps.enumerated() {
            let button = DotButton(step.name, style: .plain) { [weak self] in self?.onGo?(step.place) }
            button.pointSize = 12.5
            button.isOn = index == steps.count - 1
            buttons.append(button)
            addSubview(button, positioned: .below, relativeTo: input)
            if index < steps.count - 1 {
                let mark = makeLabel("›", size: 12.5, color: Look.tertiary)
                marks.append(mark)
                addSubview(mark, positioned: .below, relativeTo: input)
            }
        }
        pinButton.symbol = pinned ? "pin.fill" : "pin"
        pinButton.toolTip = pinned ? "Unpin this folder" : "Pin this folder"
        pinButton.isOn = pinned
        pinButton.isHidden = !canPin
        needsLayout = true
    }

    func edit() {
        guard !isEditing else { return }
        isEditing = true
        input.stringValue = text
        input.isHidden = false
        for view in buttons as [NSView] + marks + [ellipsis, pinButton] { view.alphaValue = 0 }
        input.focus()
        input.field.currentEditor()?.selectAll(nil)
    }

    func endEditing(refocus: Bool = true) {
        guard isEditing else { return }
        isEditing = false
        input.isHidden = true
        for view in buttons as [NSView] + marks + [ellipsis, pinButton] { view.alphaValue = 1 }
        needsLayout = true
        if refocus, window?.firstResponder === input.field.currentEditor() || window?.firstResponder === input.field {
            window?.makeFirstResponder(nil)
        }
    }

    override func layout() {
        super.layout()
        withoutAnimation { back.frame = bounds }
        input.frame = bounds
        let pinWidth: CGFloat = pinButton.isHidden ? 0 : 28
        pinButton.frame = CGRect(x: bounds.width - 30, y: (bounds.height - 26) / 2, width: 28, height: 26)
        // The steps nearest the folder on show matter most: fit from the right, drop from the left.
        let room = bounds.width - 12 - pinWidth
        var widths = buttons.map { min($0.fittingWidth, 220) }
        var first = 0
        func total() -> CGFloat {
            widths[first...].reduce(0, +) + CGFloat(max(widths.count - first - 1, 0)) * 12 + (first > 0 ? 22 : 0)
        }
        while first < widths.count - 1 && total() > room { first += 1 }
        if total() > room, let last = widths.indices.last { widths[last] = max(room - (first > 0 ? 22 : 0), 40) }
        var x: CGFloat = 4
        ellipsis.isHidden = first == 0
        if first > 0 {
            ellipsis.frame = CGRect(x: x + 6, y: (bounds.height - 17) / 2, width: 16, height: 17)
            x += 22
        }
        for (index, button) in buttons.enumerated() {
            let hidden = index < first
            button.isHidden = hidden
            if index < marks.count { marks[index].isHidden = hidden }
            if hidden { continue }
            button.frame = CGRect(x: x, y: (bounds.height - 26) / 2, width: widths[index], height: 26)
            x += widths[index]
            if index < marks.count {
                marks[index].frame = CGRect(x: x + 2, y: (bounds.height - 17) / 2 - 1, width: 10, height: 17)
                x += 12
            }
        }
    }

    // A click on the empty part of the bar turns it into a field.
    override func mouseDown(with event: NSEvent) { edit() }
    override var mouseDownCanMoveWindow: Bool { false }
}

/// The bar over the list: where you are and the things done most.
final class Toolbar: Surface {
    let backButton = DotButton("", symbol: "chevron.left", style: .plain, help: "Back")
    let forwardButton = DotButton("", symbol: "chevron.right", style: .plain, help: "Forward")
    let upButton = DotButton("", symbol: "arrow.up", style: .plain, help: "Up one folder")
    let reloadButton = DotButton("", symbol: "arrow.clockwise", style: .plain, help: "Reload")
    let crumbs = CrumbBar()
    let filter = TextInput(placeholder: "Filter", symbol: "magnifyingglass")
    let goButton = DotButton("Go To", symbol: "signpost.right", help: "Go straight to a folder by its path (⌘L)")
    let uploadButton = DotButton("Upload", symbol: "arrow.up.circle")
    let folderButton = DotButton("New Folder", symbol: "folder.badge.plus", help: "New Folder")
    let detailsButton = DotButton("", symbol: "sidebar.right", style: .plain, help: "Details")
    private let line = LineView()

    init() {
        super.init(Look.bar)
        movesWindow = true
        for view in [backButton, forwardButton, upButton, reloadButton, crumbs, goButton, filter, uploadButton, folderButton, detailsButton, line] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Room kept clear at the left for the window's own buttons when there is no sidebar beside the bar.
    var leading: CGFloat = 12 { didSet { needsLayout = true } }

    override func layout() {
        super.layout()
        let y = (bounds.height - 28) / 2
        var x = leading
        for button in [backButton, forwardButton, upButton, reloadButton] {
            button.frame = CGRect(x: x, y: y, width: 28, height: 28)
            x += 30
        }
        x += 6
        var right = bounds.width - 10
        detailsButton.frame = CGRect(x: right - 30, y: y, width: 30, height: 28)
        right -= 36
        // The words on the buttons go first when the window is narrow; the pictures stay.
        // New Folder gives up its words first, the others when there is less room still.
        let narrow = bounds.width < 700
        for button in [folderButton, uploadButton] {
            let width = narrow || (button === folderButton && bounds.width < 960) ? 34 : button.fittingWidth
            button.frame = CGRect(x: right - width, y: y, width: width, height: 28)
            right -= width + 8
        }
        let filterWidth: CGFloat = bounds.width < 640 ? 110 : 160
        filter.frame = CGRect(x: right - filterWidth, y: y, width: filterWidth, height: 28)
        right -= filterWidth + 8
        let goWidth = narrow ? 34 : goButton.fittingWidth
        goButton.frame = CGRect(x: right - goWidth, y: y, width: goWidth, height: 28)
        right -= goWidth + 8
        crumbs.frame = CGRect(x: x, y: y, width: max(right - x, 60), height: 28)
        line.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
    }
}

/// What the list's place shows when there is nothing to list: no connection yet, an empty folder, a refusal.
final class StateView: FlippedView {
    private let sign = DotSignView()
    private let titleLabel = makeLabel(size: 16, weight: .semibold, color: Look.text)
    private let messageLabel = makeLabel(size: 13, color: Look.secondary)
    let button = DotButton("", style: .primary)

    override init(frame: NSRect) {
        super.init(frame: frame)
        titleLabel.alignment = .center
        messageLabel.alignment = .center
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.maximumNumberOfLines = 3
        for view in [sign, titleLabel, messageLabel, button] as [NSView] { addSubview(view) }
        wantsLayer = true
        layer?.backgroundColor = Look.window.cg()
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    var title: String { titleLabel.stringValue }
    var message: String { messageLabel.stringValue }

    // An empty folder takes dropped files like a full one.
    var canDrop: (() -> Bool)?
    var onDropFiles: (([URL]) -> Void)?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        canDrop?() == true && sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard canDrop?() == true, let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        onDropFiles?(urls)
        return true
    }

    func show(glyph: [String], title: String, message: String, bad: Bool = false, button words: String? = nil, action: (() -> Void)? = nil) {
        sign.glyph = glyph
        sign.color = bad ? Look.red : Look.accent
        titleLabel.stringValue = title
        messageLabel.stringValue = message
        button.isHidden = words == nil
        button.title = words ?? ""
        button.action = action
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = min(bounds.width - 40, 420)
        let x = ((bounds.width - width) / 2).rounded()
        let signSize = CGSize(width: 168, height: 96)
        let messageHeight = ceil(messageLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 100)).height ?? 18)
        let total = signSize.height + 22 + 22 + 8 + messageHeight + (button.isHidden ? 0 : 48)
        var y = max(((bounds.height - total) / 2 - 10).rounded(), 12)
        sign.frame = CGRect(x: ((bounds.width - signSize.width) / 2).rounded(), y: y, width: signSize.width, height: signSize.height)
        y += signSize.height + 22
        titleLabel.frame = CGRect(x: x, y: y, width: width, height: 22)
        y += 30
        messageLabel.frame = CGRect(x: x, y: y, width: width, height: messageHeight)
        y += messageHeight + 20
        let buttonWidth = max(button.fittingWidth, 120)
        button.frame = CGRect(x: ((bounds.width - buttonWidth) / 2).rounded(), y: y, width: buttonWidth, height: 28)
    }
}

/// The line under the list: how much is listed, what just happened, and the way to the transfers.
final class StatusBar: Surface {
    private let summaryLabel = makeLabel(size: 12, color: Look.secondary, digits: true)
    private let noticeLabel = makeLabel(size: 12, color: Look.label)
    let moreButton = DotButton("Load More", style: .plain, help: "List the next thousand")
    let allButton = DotButton("Load All", style: .plain, help: "List the whole folder, however long it is")
    let stopButton = DotButton("Stop", style: .plain, help: "Stop listing; what is listed stays")
    let transfersButton = DotButton("Transfers", symbol: "arrow.up.arrow.down", style: .plain)
    private let bar = DotBar()
    private let progressLabel = makeLabel(size: 11.5, color: Look.secondary, digits: true)
    private let line = LineView()

    init() {
        super.init(Look.bar)
        noticeLabel.lineBreakMode = .byTruncatingTail
        noticeLabel.alignment = .right
        progressLabel.alignment = .right
        bar.pitch = 3
        for view in [summaryLabel, noticeLabel, moreButton, allButton, stopButton, transfersButton, bar, progressLabel, line] as [NSView] { addSubview(view) }
        for button in [moreButton, allButton, stopButton] { button.isHidden = true }
        bar.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    var summary: String { summaryLabel.stringValue }
    var notice: String { noticeLabel.stringValue }

    /// `more`: the folder goes on past what is listed. `loading`: more of it is being listed right now.
    func set(summary: String, notice: String, bad: Bool, more: Bool, loading: Bool = false) {
        summaryLabel.stringValue = summary
        noticeLabel.stringValue = notice
        noticeLabel.textColor = bad ? Look.red.ns() : Look.label.ns()
        moreButton.isHidden = !more
        allButton.isHidden = !more
        stopButton.isHidden = !loading
        needsLayout = true
    }

    /// How far along the transfers are together; nothing when none is moving.
    func set(progress: Double?, count: Int, words: String = "") {
        bar.isHidden = progress == nil
        if let progress { bar.set(progress) }
        progressLabel.stringValue = progress == nil ? "" : words
        transfersButton.title = count > 0 ? "Transfers  \(count)" : "Transfers"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        line.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
        let y = (bounds.height - 16) / 2
        let summaryWidth = min(ceil(summaryLabel.intrinsicContentSize.width) + 4, bounds.width * 0.5)
        summaryLabel.frame = CGRect(x: 14, y: y, width: summaryWidth, height: 16)
        var x = 14 + summaryWidth + 6
        for button in [moreButton, allButton, stopButton] where !button.isHidden {
            button.frame = CGRect(x: x, y: 2, width: button.fittingWidth, height: bounds.height - 4)
            x += button.fittingWidth + 2
        }
        x += 4
        var right = bounds.width - 8
        let width = transfersButton.fittingWidth
        transfersButton.frame = CGRect(x: right - width, y: 2, width: width, height: bounds.height - 4)
        right -= width + 8
        if !bar.isHidden {
            bar.frame = CGRect(x: right - 60, y: (bounds.height - 3) / 2, width: 60, height: 3)
            right -= 70
            // The words give way to a notice when the window is too narrow for both.
            let words = ceil((progressLabel.stringValue as NSString).size(withAttributes: [.font: progressLabel.font ?? Look.digits(11.5)]).width) + 6
            progressLabel.isHidden = progressLabel.stringValue.isEmpty || right - x - words < 160
            if !progressLabel.isHidden {
                progressLabel.frame = CGRect(x: right - words, y: y, width: words, height: 16)
                right -= words + 10
            }
        } else {
            progressLabel.isHidden = true
        }
        noticeLabel.frame = CGRect(x: x, y: y, width: max(right - x, 0), height: 16)
    }
}
