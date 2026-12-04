import AppKit

/// Holds a card over the window's contents, with everything behind it dimmed. Questions, the connection form
/// and share links are cards, not separate windows, so they move with the window they belong to.
final class OverlayHost: FlippedView {
    private(set) var card: Card?
    /// Where the keyboard goes back to when a card closes.
    weak var returnFocus: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func present(_ card: Card) {
        self.card?.removeFromSuperview()
        self.card = card
        card.host = self
        addSubview(card)
        isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        card.didAppear()
        window?.makeFirstResponder(card.firstField ?? card)
    }

    func dismiss() {
        guard let card else { return }
        card.removeFromSuperview()
        self.card = nil
        isHidden = true
        if let returnFocus { window?.makeFirstResponder(returnFocus) }
    }

    override func layout() {
        super.layout()
        guard let card else { return }
        if card.fills {
            // Clear of the window's own buttons at the top, and of its edges all round.
            card.frame = CGRect(x: 28, y: 40, width: max(bounds.width - 56, 200), height: max(bounds.height - 40 - 26, 160))
            return
        }
        let size = card.cardSize
        card.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: max(((bounds.height - size.height) / 2 - 16).rounded(), 16), width: size.width, height: size.height)
    }

    // Clicks on the dimmed part go nowhere.
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// A card shown over the window.
class Card: FlippedView {
    weak var host: OverlayHost?
    var cardSize: CGSize { CGSize(width: 420, height: 200) }
    /// The card takes nearly the whole window, whatever size that is.
    var fills: Bool { false }
    var firstField: NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Look.card.cg()
        layer?.cornerRadius = Look.cardRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = RGB.white.cg(0.08)
        shadow = NSShadow()
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.45
        layer?.shadowRadius = 30
        layer?.shadowOffset = CGSize(width: 0, height: -12)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    func didAppear() {}
    func confirm() {}
    func cancel() { close() }
    func close() { host?.dismiss() }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: confirm()
        case 53: cancel()
        default: super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) { cancel() }

    /// Lays buttons out from the right edge, the first given being the rightmost.
    func place(buttons: [DotButton], y: CGFloat, right: CGFloat? = nil) {
        var x = right ?? (cardSize.width - 20)
        for button in buttons where !button.isHidden {
            let width = max(button.fittingWidth, 76)
            x -= width
            button.frame = CGRect(x: x, y: y, width: width, height: 28)
            x -= 8
        }
    }
}

/// A question with buttons.
final class PromptCard: Card {
    private let titleLabel = makeLabel(size: 15, weight: .semibold, color: Look.text)
    private let messageLabel = makeLabel(size: 12.5, color: Look.secondary)
    private var buttons: [DotButton] = []
    private let answer: (Int?) -> Void
    private var answered = false
    private let count: Int

    init(_ prompt: Prompt, answer: @escaping (Int?) -> Void) {
        self.answer = answer
        count = prompt.buttons.count
        super.init(frame: .zero)
        titleLabel.stringValue = prompt.title
        titleLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.stringValue = prompt.message
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.maximumNumberOfLines = 4
        addSubview(titleLabel)
        addSubview(messageLabel)
        for (index, title) in prompt.buttons.enumerated() {
            let isLast = index == prompt.buttons.count - 1 && prompt.buttons.count > 1
            let style: DotButton.Style = index == 0 ? (prompt.destructive ? .danger : .primary) : .normal
            let button = DotButton(title, style: style) { [weak self] in self?.finish(isLast ? nil : index) }
            buttons.append(button)
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var messageHeight: CGFloat {
        ceil(messageLabel.sizeThatFits(NSSize(width: cardSize.width - 44, height: 200)).height)
    }

    override var cardSize: CGSize { CGSize(width: 420, height: 22 + 20 + 8 + messageHeightCached + 22 + 28 + 20) }
    private var messageHeightCached: CGFloat {
        ceil(messageLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 420 - 44, height: 200)).height ?? 18)
    }

    override func layout() {
        super.layout()
        titleLabel.frame = CGRect(x: 22, y: 22, width: bounds.width - 44, height: 20)
        messageLabel.frame = CGRect(x: 22, y: 50, width: bounds.width - 44, height: messageHeightCached)
        place(buttons: buttons, y: bounds.height - 48)
    }

    private func finish(_ index: Int?) {
        guard !answered else { return }
        answered = true
        close()
        answer(index)
    }

    override func confirm() { finish(0) }
    override func cancel() { finish(nil) }

    var titleWords: String { titleLabel.stringValue }
    var messageWords: String { messageLabel.stringValue }
    var buttonTitles: [String] { buttons.map(\.title) }

    /// For the checks: presses the button with this title.
    func press(_ title: String) {
        buttons.first { $0.title == title }?.press()
    }
}

/// A card that asks for one line of text: a new folder's name, a path to go to.
final class TextCard: Card {
    private let titleLabel = makeLabel(size: 15, weight: .semibold, color: Look.text)
    private let noteLabel = makeLabel(size: 12, color: Look.secondary)
    private let errorLabel = makeLabel(size: 12, color: Look.red)
    let input: TextInput
    private let confirmButton: DotButton
    private let cancelButton = DotButton("Cancel")
    private let check: (String) -> String?
    private let done: (String) -> Void

    /// `check` gives back what is wrong with the text, or nothing when it will do.
    init(title: String, note: String = "", value: String = "", placeholder: String = "", confirm: String, mono: Bool = false, check: @escaping (String) -> String? = { _ in nil }, done: @escaping (String) -> Void) {
        input = TextInput(placeholder: placeholder, mono: mono)
        confirmButton = DotButton(confirm, style: .primary)
        self.check = check
        self.done = done
        super.init(frame: .zero)
        titleLabel.stringValue = title
        noteLabel.stringValue = note
        input.stringValue = value
        for view in [titleLabel, noteLabel, errorLabel, input, confirmButton, cancelButton] as [NSView] { addSubview(view) }
        input.onCommit = { [weak self] in self?.confirm() }
        input.onCancel = { [weak self] in self?.cancel() }
        input.onChange = { [weak self] _ in self?.errorLabel.stringValue = "" }
        confirmButton.action = { [weak self] in self?.confirm() }
        cancelButton.action = { [weak self] in self?.cancel() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var cardSize: CGSize { CGSize(width: 440, height: noteLabel.stringValue.isEmpty ? 168 : 190) }
    override var firstField: NSView? { input.field }

    override func layout() {
        super.layout()
        titleLabel.frame = CGRect(x: 22, y: 22, width: bounds.width - 44, height: 20)
        var y: CGFloat = 52
        if !noteLabel.stringValue.isEmpty {
            noteLabel.frame = CGRect(x: 22, y: y - 2, width: bounds.width - 44, height: 16)
            y += 22
        }
        input.frame = CGRect(x: 22, y: y, width: bounds.width - 44, height: 30)
        errorLabel.frame = CGRect(x: 22, y: bounds.height - 43, width: bounds.width - 230, height: 16)
        place(buttons: [confirmButton, cancelButton], y: bounds.height - 48)
    }

    override func didAppear() {
        // A file's name is selected up to its ending, so typing replaces the name and keeps the ending.
        DispatchQueue.main.async { [weak self] in
            guard let self, let editor = self.input.field.currentEditor() else { return }
            let name = self.input.stringValue
            let stem = LocalNames.split(name).stem
            editor.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
        }
    }

    override func confirm() {
        if let problem = check(input.stringValue) {
            errorLabel.stringValue = problem
            return
        }
        let value = input.stringValue
        close()
        done(value)
    }

    var errorWords: String { errorLabel.stringValue }
}

/// A link to one object that works without credentials for a while.
final class ShareCard: Card {
    private let titleLabel = makeLabel("Share Link", size: 15, weight: .semibold, color: Look.text)
    private let nameLabel = makeLabel(size: 12.5, color: Look.secondary)
    private let lastsLabel = makeLabel("Lasts", size: 12, color: Look.secondary)
    private let untilLabel = makeLabel(size: 12, color: Look.secondary)
    private let noteLabel = makeLabel("Anyone with the link can read the file until then.", size: 12, color: Look.tertiary)
    private let input = TextInput(mono: true)
    private var choices: [DotButton] = []
    private let copyButton = DotButton("Copy Link", style: .primary)
    private let doneButton = DotButton("Done")
    private let make: (Int) -> URL?
    private let copy: (URL) -> Void
    private(set) var seconds: Int
    private(set) var link: URL?

    static let spans: [(title: String, seconds: Int)] = [("1 hour", 3600), ("1 day", 86_400), ("7 days", 604_800)]

    init(name: String, make: @escaping (Int) -> URL?, copy: @escaping (URL) -> Void) {
        self.make = make
        self.copy = copy
        seconds = Preferences.shared.shareSeconds
        super.init(frame: .zero)
        nameLabel.stringValue = name
        nameLabel.lineBreakMode = .byTruncatingMiddle
        input.field.isEditable = false
        input.field.isSelectable = true
        for view in [titleLabel, nameLabel, lastsLabel, untilLabel, noteLabel, input, copyButton, doneButton] as [NSView] { addSubview(view) }
        for span in Self.spans {
            let button = DotButton(span.title) { [weak self] in self?.choose(span.seconds) }
            choices.append(button)
            addSubview(button)
        }
        copyButton.action = { [weak self] in self?.confirm() }
        doneButton.action = { [weak self] in self?.cancel() }
        choose(Self.spans.contains { $0.seconds == seconds } ? seconds : 86_400)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var cardSize: CGSize { CGSize(width: 480, height: 252) }

    func choose(_ seconds: Int) {
        self.seconds = seconds
        Preferences.shared.shareSeconds = seconds
        for (index, button) in choices.enumerated() {
            button.style = Self.spans[index].seconds == seconds ? .primary : .normal
        }
        link = make(seconds)
        input.stringValue = link?.absoluteString ?? ""
        untilLabel.stringValue = "Until " + Words.date(Date().addingTimeInterval(Double(seconds)))
        copyButton.title = "Copy Link"
    }

    override func layout() {
        super.layout()
        titleLabel.frame = CGRect(x: 22, y: 22, width: 200, height: 20)
        nameLabel.frame = CGRect(x: 22, y: 46, width: bounds.width - 44, height: 17)
        lastsLabel.frame = CGRect(x: 22, y: 86, width: 44, height: 16)
        var x: CGFloat = 70
        for button in choices {
            button.frame = CGRect(x: x, y: 80, width: 72, height: 28)
            x += 78
        }
        untilLabel.frame = CGRect(x: x + 6, y: 86, width: bounds.width - x - 28, height: 16)
        input.frame = CGRect(x: 22, y: 122, width: bounds.width - 44, height: 30)
        noteLabel.frame = CGRect(x: 22, y: 160, width: bounds.width - 44, height: 16)
        place(buttons: [copyButton, doneButton], y: bounds.height - 48)
    }

    override func confirm() {
        guard let link else { return }
        copy(link)
        copyButton.title = "Copied"
    }
}

/// The few things there are to choose.
final class SettingsCard: Card {
    private let titleLabel = makeLabel("Settings", size: 15, weight: .semibold, color: Look.text)
    private let accentLabel = makeLabel("Colour", size: 12.5, color: Look.secondary)
    private let folderLabel = makeLabel("Downloads", size: 12.5, color: Look.secondary)
    private let folderValue = makeLabel(size: 12.5, color: Look.label)
    private let onceLabel = makeLabel("At once", size: 12.5, color: Look.secondary)
    private let onceNote = makeLabel("transfers", size: 12.5, color: Look.tertiary)
    private let updatesLabel = makeLabel("Updates", size: 12.5, color: Look.secondary)
    private let versionLabel = makeLabel("Version \(App.version)", size: 12, color: Look.tertiary)
    private let dailyButton = DotButton("Look Daily")
    private let neverButton = DotButton("Never")
    private let checkButton = DotButton("Check Now")
    /// Looks for a new version now.
    var onCheck: () -> Void = {}
    private var swatches: [SwatchButton] = []
    private var counts: [DotButton] = []
    private let chooseButton = DotButton("Choose…")
    private let askButton = DotButton("Ask Each Time")
    private let doneButton = DotButton("Done", style: .primary)
    /// Asks for a folder; nil when the user backs out.
    var pickFolder: (@escaping (URL?) -> Void) -> Void = { $0(nil) }

    private final class SwatchButton: NSView {
        let accent: Accent
        var chosen = false { didSet { needsDisplay = true } }
        var action: (() -> Void)?

        init(_ accent: Accent) {
            self.accent = accent
            super.init(frame: .zero)
            toolTip = accent.title
            setAccessibilityRole(.button)
            setAccessibilityLabel(accent.title)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func draw(_ dirtyRect: NSRect) {
            accent.rgb.ns().setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 5, dy: 5)).fill()
            if chosen {
                Look.text.ns().setStroke()
                let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
                ring.lineWidth = 1.5
                ring.stroke()
            }
        }

        override func mouseUp(with event: NSEvent) { action?() }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        folderValue.lineBreakMode = .byTruncatingMiddle
        for view in [titleLabel, accentLabel, folderLabel, folderValue, onceLabel, onceNote, updatesLabel, versionLabel, dailyButton, neverButton, checkButton, chooseButton, askButton, doneButton] as [NSView] { addSubview(view) }
        dailyButton.action = { [weak self] in
            Preferences.shared.checksForUpdates = true
            self?.refresh()
        }
        neverButton.action = { [weak self] in
            Preferences.shared.checksForUpdates = false
            self?.refresh()
        }
        checkButton.action = { [weak self] in self?.onCheck() }
        for accent in Accent.allCases {
            let swatch = SwatchButton(accent)
            swatch.action = { [weak self] in
                Preferences.shared.accent = accent
                self?.refresh()
            }
            swatches.append(swatch)
            addSubview(swatch)
        }
        for count in 1...6 {
            let button = DotButton(String(count)) { [weak self] in
                Preferences.shared.transfersAtOnce = count
                TransferManager.shared.pump()
                self?.refresh()
            }
            counts.append(button)
            addSubview(button)
        }
        chooseButton.action = { [weak self] in
            self?.pickFolder { url in
                guard let url else { return }
                Preferences.shared.downloadFolder = url.path
                self?.refresh()
            }
        }
        askButton.action = { [weak self] in
            Preferences.shared.downloadFolder = nil
            self?.refresh()
        }
        doneButton.action = { [weak self] in self?.close() }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var cardSize: CGSize { CGSize(width: 460, height: 332) }

    /// For the checks.
    var looksDaily: Bool { dailyButton.style == .primary }
    func press(_ title: String) {
        [dailyButton, neverButton, checkButton].first { $0.title == title }?.press()
    }

    func refresh() {
        let preferences = Preferences.shared
        dailyButton.style = preferences.checksForUpdates ? .primary : .normal
        neverButton.style = preferences.checksForUpdates ? .normal : .primary
        for swatch in swatches { swatch.chosen = swatch.accent == preferences.accent }
        for (index, button) in counts.enumerated() { button.style = index + 1 == preferences.transfersAtOnce ? .primary : .normal }
        if let folder = preferences.downloadFolder {
            folderValue.stringValue = (folder as NSString).abbreviatingWithTildeInPath
            askButton.isHidden = false
        } else {
            folderValue.stringValue = "Ask each time"
            askButton.isHidden = true
        }
        doneButton.redraw()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        titleLabel.frame = CGRect(x: 22, y: 22, width: 200, height: 20)
        accentLabel.frame = CGRect(x: 22, y: 68, width: 90, height: 17)
        var x: CGFloat = 116
        for swatch in swatches {
            swatch.frame = CGRect(x: x, y: 62, width: 28, height: 28)
            x += 34
        }
        folderLabel.frame = CGRect(x: 22, y: 112, width: 90, height: 17)
        folderValue.frame = CGRect(x: 120, y: 112, width: bounds.width - 142, height: 17)
        chooseButton.frame = CGRect(x: 118, y: 138, width: 86, height: 28)
        askButton.frame = CGRect(x: 212, y: 138, width: 118, height: 28)
        onceLabel.frame = CGRect(x: 22, y: 190, width: 90, height: 17)
        x = 118
        for button in counts {
            button.frame = CGRect(x: x, y: 184, width: 30, height: 28)
            x += 34
        }
        onceNote.frame = CGRect(x: x + 6, y: 190, width: 100, height: 17)
        updatesLabel.frame = CGRect(x: 22, y: 236, width: 90, height: 17)
        dailyButton.frame = CGRect(x: 118, y: 230, width: 92, height: 28)
        neverButton.frame = CGRect(x: 214, y: 230, width: 64, height: 28)
        checkButton.frame = CGRect(x: bounds.width - 22 - 96, y: 230, width: 96, height: 28)
        versionLabel.frame = CGRect(x: 22, y: bounds.height - 42, width: 200, height: 16)
        place(buttons: [doneButton], y: bounds.height - 48)
    }

    override func confirm() { close() }
}
