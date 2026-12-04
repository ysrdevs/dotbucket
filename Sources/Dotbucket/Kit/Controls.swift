import AppKit

/// A view whose origin is its top left.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A line of text that is only read.
func makeLabel(_ text: String = "", size: CGFloat = 13, weight: NSFont.Weight = .regular, color: RGB = Look.label, digits: Bool = false) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = digits ? Look.digits(size, weight) : Look.font(size, weight)
    label.textColor = color.ns()
    label.lineBreakMode = .byTruncatingTail
    label.allowsDefaultTighteningForTruncation = true
    return label
}

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, symbol: String? = nil, key: String = "", modifiers: NSEvent.ModifierFlags = .command, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
        keyEquivalentModifierMask = modifiers
        isEnabled = enabled
        if !enabled { action = nil }
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { run() }
}

/// A button drawn from layers: a symbol, a title, or both.
final class DotButton: NSView {
    enum Style { case plain, normal, primary, danger }

    var action: (() -> Void)?
    var style: Style { didSet { redraw() } }
    var title: String { didSet { label.stringValue = title; needsLayout = true; invalidateIntrinsicContentSize() } }
    var symbol: String? { didSet { redraw(); needsLayout = true } }
    var isEnabled = true { didSet { if isEnabled != oldValue { redraw() } } }
    /// Lit in the accent: a switch that is on.
    var isOn = false { didSet { if isOn != oldValue { redraw() } } }
    var pointSize: CGFloat = 12

    private let back = CALayer()
    private let glyph = CALayer()
    private let label = makeLabel(size: 12.5, weight: .medium)
    private var hovering = false { didSet { if hovering != oldValue { redraw() } } }
    private var pressed = false { didSet { if pressed != oldValue { redraw() } } }
    private var tracking: NSTrackingArea?

    init(_ title: String = "", symbol: String? = nil, style: Style = .normal, help: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.style = style
        self.action = action
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(back)
        layer?.addSublayer(glyph)
        glyph.contentsGravity = .center
        back.cornerRadius = 6
        back.cornerCurve = .continuous
        label.stringValue = title
        label.alignment = .center
        addSubview(label)
        toolTip = help ?? (title.isEmpty ? nil : nil)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title.isEmpty ? (help ?? "") : title)
        redraw()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    /// The width the button wants at its height.
    var fittingWidth: CGFloat {
        let text = title.isEmpty ? 0 : ceil(label.intrinsicContentSize.width)
        if title.isEmpty { return 28 }
        return text + (symbol == nil ? 24 : 44)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: fittingWidth, height: 28) }

    override func layout() {
        super.layout()
        withoutAnimation {
            back.frame = bounds
            if title.isEmpty {
                glyph.frame = bounds
                label.isHidden = true
            } else if symbol != nil, bounds.width < 44 {
                // No room for the words: the picture alone, in the middle.
                glyph.frame = bounds
                label.isHidden = true
            } else if symbol != nil {
                glyph.frame = CGRect(x: 10, y: 0, width: 16, height: bounds.height)
                label.isHidden = false
                let height = ceil(label.intrinsicContentSize.height)
                label.frame = CGRect(x: 30, y: (bounds.height - height) / 2 - 0.5, width: bounds.width - 40, height: height)
                label.alignment = .left
            } else {
                label.isHidden = false
                let height = ceil(label.intrinsicContentSize.height)
                label.frame = CGRect(x: 6, y: (bounds.height - height) / 2 - 0.5, width: bounds.width - 12, height: height)
                label.alignment = .center
            }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redraw()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false }
    override func mouseDown(with event: NSEvent) { if isEnabled { pressed = true } }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let was = pressed
        pressed = false
        if inside, was, isEnabled { action?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        action?()
        return true
    }

    /// For the checks: what a click does.
    func press() { if isEnabled { action?() } }

    func redraw() {
        let scale = dotScale
        var fill: CGColor
        var ink: RGB
        switch style {
        case .plain:
            fill = (pressed ? Look.buttonHover : hovering && isEnabled ? Look.button : RGB.black).cg(pressed || (hovering && isEnabled) ? 1 : 0)
            ink = isOn ? Look.accent : (hovering && isEnabled ? Look.text : Look.secondary)
        case .normal:
            fill = (pressed ? Look.buttonHover.mixed(with: .white, 0.06) : hovering && isEnabled ? Look.buttonHover : Look.button).cg()
            ink = Look.text
        case .primary:
            fill = Look.accent.mixed(with: pressed ? .black : .white, pressed ? 0.12 : hovering ? 0.1 : 0).cg()
            ink = RGB(0x0B0C0E)
        case .danger:
            fill = Look.red.mixed(with: pressed ? .black : .white, pressed ? 0.12 : hovering ? 0.1 : 0).cg()
            ink = .white
        }
        if !isEnabled {
            ink = style == .plain ? Look.tertiary.mixed(with: Look.bar, 0.45) : ink.mixed(with: Look.button, 0.55)
            if style == .primary || style == .danger { fill = Look.button.cg() ; ink = Look.tertiary }
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.1)
        back.backgroundColor = fill
        CATransaction.commit()
        label.textColor = ink.ns()
        withoutAnimation {
            glyph.contentsScale = scale
            glyph.contents = symbol.flatMap { NSImage.symbol($0, pointSize: pointSize, weight: .semibold, color: ink.ns(), scale: scale) }
        }
    }
}

/// A text field in the app's look: dark, rounded, with a line that lights when it has the keyboard.
final class TextInput: NSView, NSTextFieldDelegate {
    let field: NSTextField
    var onChange: ((String) -> Void)?
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onFocus: ((Bool) -> Void)?

    private let back = CALayer()
    private let glyph = CALayer()
    private let symbol: String?
    private var focused = false { didSet { if focused != oldValue { redraw(); onFocus?(focused) } } }

    private final class Plain: NSTextField {
        var onFirst: (() -> Void)?
        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok { onFirst?() }
            return ok
        }
    }

    private final class Secret: NSSecureTextField {
        var onFirst: (() -> Void)?
        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok { onFirst?() }
            return ok
        }
    }

    init(placeholder: String = "", secure: Bool = false, symbol: String? = nil, mono: Bool = false) {
        self.symbol = symbol
        if secure {
            let secret = Secret()
            field = secret
            super.init(frame: .zero)
            secret.onFirst = { [weak self] in self?.focused = true }
        } else {
            let plain = Plain()
            field = plain
            super.init(frame: .zero)
            plain.onFirst = { [weak self] in self?.focused = true }
        }
        wantsLayer = true
        layer?.addSublayer(back)
        layer?.addSublayer(glyph)
        glyph.contentsGravity = .center
        back.cornerRadius = 6
        back.cornerCurve = .continuous
        back.borderWidth = 1
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = mono ? Look.mono(12) : Look.font(13)
        field.textColor = Look.text.ns()
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        self.placeholder = placeholder
        showPlaceholder()
        addSubview(field)
        redraw()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 28) }

    var stringValue: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    var placeholder: String = "" { didSet { showPlaceholder() } }

    // Called by hand from init, where setting the words does not run what follows a change.
    private func showPlaceholder() {
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [.foregroundColor: Look.tertiary.ns(), .font: field.font ?? Look.font(13)])
    }

    func focus() { window?.makeFirstResponder(field) }

    override func layout() {
        super.layout()
        withoutAnimation {
            back.frame = bounds
            let left: CGFloat = symbol == nil ? 8 : 26
            glyph.frame = CGRect(x: 6, y: 0, width: 18, height: bounds.height)
            let height = ceil(field.intrinsicContentSize.height)
            field.frame = CGRect(x: left, y: (bounds.height - height) / 2, width: bounds.width - left - 8, height: height)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redraw()
    }

    private func redraw() {
        let scale = dotScale
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        back.backgroundColor = Look.field.cg()
        back.borderColor = focused ? Look.accent.cg(0.9) : Look.line.cg()
        CATransaction.commit()
        withoutAnimation {
            glyph.contentsScale = scale
            glyph.contents = symbol.flatMap { NSImage.symbol($0, pointSize: 11, weight: .medium, color: (focused ? Look.label : Look.tertiary).ns(), scale: scale) }
        }
    }

    func controlTextDidChange(_ notification: Notification) { onChange?(field.stringValue) }
    func controlTextDidEndEditing(_ notification: Notification) { focused = false }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)), let onCommit {
            onCommit()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)), let onCancel {
            onCancel()
            return true
        }
        return false
    }
}

/// A bar that fills with lit dots.
final class DotBar: NSView {
    private let track = CALayer()
    private let lit = CALayer()
    private let cover = CALayer()
    private var key = ""
    var pitch: CGFloat = 4
    var color: RGB = Look.accent { didSet { if color != oldValue { key = ""; needsLayout = true } } }
    private(set) var fraction: Double = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for layer in [track, lit] {
            layer.contentsGravity = .left
            layer.magnificationFilter = .nearest
            self.layer?.addSublayer(layer)
        }
        cover.backgroundColor = NSColor.white.cgColor
        cover.anchorPoint = .zero
        lit.mask = cover
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// How full the bar is. The lit part grows over a quarter second, moved by the render server.
    func set(_ value: Double, animated: Bool = true) {
        fraction = min(max(value, 0), 1)
        let columns = max(Int(bounds.width / pitch), 1)
        let width = (Double(columns) * fraction).rounded(.down) * pitch
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.25)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        cover.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let scale = dotScale
        let next = "\(bounds.size)|\(scale)|\(color)"
        guard next != key, bounds.width > 0 else { return }
        key = next
        let size = CGSize(width: floor(bounds.width / pitch) * pitch, height: pitch)
        withoutAnimation {
            for layer in [track, lit] {
                layer.frame = CGRect(x: 0, y: (bounds.height - pitch) / 2, width: size.width, height: pitch)
                layer.contentsScale = scale
            }
            track.contents = Dots.field(size: size, pitch: pitch, scale: scale, color: RGB.white.cg(0.13))
            lit.contents = Dots.field(size: size, pitch: pitch, scale: scale, color: color.cg())
            cover.position = .zero
        }
        set(fraction, animated: false)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        key = ""
        needsLayout = true
    }
}

/// A small dot display as a view.
final class DotDisplayView: NSView {
    let display = DotDisplayLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(display)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func set(_ text: String) {
        display.lit = Look.accent
        display.set(text)
    }

    override func layout() {
        super.layout()
        withoutAnimation {
            display.columns = max(Int(bounds.width / display.pitch), 1)
            display.contentsScale = dotScale
            display.frame = CGRect(origin: .zero, size: display.size)
            display.redraw()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
}

/// A field of dots with a picture lit in its middle: what an empty place shows.
final class DotSignView: NSView {
    private let field = CALayer()
    private let picture = CALayer()
    private var key = ""
    var glyph: [String] = Glyphs.bucket { didSet { key = ""; needsLayout = true } }
    var color: RGB = Look.accent { didSet { key = ""; needsLayout = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(field)
        layer?.addSublayer(picture)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let scale = dotScale
        let next = "\(bounds.size)|\(scale)|\(color)|\(glyph.count)|\(glyph.first ?? "")|\(glyph.last ?? "")"
        guard next != key, bounds.width > 0 else { return }
        key = next
        withoutAnimation {
            for layer in [field, picture] {
                layer.frame = bounds
                layer.contentsScale = scale
            }
            field.contents = Dots.field(size: bounds.size, pitch: Look.fieldPitch, scale: scale, color: RGB.white.cg(0.055))
            picture.contents = Dots.glyph(glyph, size: bounds.size, pitch: Look.fieldPitch, scale: scale, color: color.cg())
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        key = ""
        needsLayout = true
    }
}

/// Pictures for the dot signs.
enum Glyphs {
    static let bucket = [
        ".##########.",
        "#..........#",
        "#..........#",
        ".##########.",
        ".#........#.",
        ".#........#.",
        "..#......#..",
        "..#......#..",
        "..#......#..",
        "...######...",
    ]
    static let upload = [
        "....##....",
        "...####...",
        "..######..",
        ".########.",
        "....##....",
        "....##....",
        "....##....",
        "....##....",
        "..........",
        "#........#",
        "#........#",
        "##########",
    ]
    static let lock = [
        "...####...",
        "..#....#..",
        "..#....#..",
        "..#....#..",
        ".########.",
        ".########.",
        ".###..###.",
        ".###..###.",
        ".########.",
        ".########.",
    ]
    static let warning = [
        "....##....",
        "....##....",
        "....##....",
        "....##....",
        "....##....",
        "....##....",
        "..........",
        "....##....",
        "....##....",
    ]
    static let search = [
        "..####....",
        ".#....#...",
        "#......#..",
        "#......#..",
        "#......#..",
        ".#....#...",
        "..#####...",
        ".......##.",
        "........##",
    ]
    static let plug = [
        "..#....#..",
        "..#....#..",
        "..#....#..",
        ".########.",
        ".########.",
        ".########.",
        "..######..",
        "...####...",
        "....##....",
        "....##....",
    ]
}

/// A thin line between parts of a window.
final class LineView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Look.line.cg()
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// A plain coloured surface.
class Surface: FlippedView {
    var color: RGB { didSet { layer?.backgroundColor = color.cg() } }
    /// Dragging on the surface moves the window, and a double click zooms it, as on a title bar.
    var movesWindow = false

    init(_ color: RGB) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.cg()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        guard movesWindow else { return super.mouseDown(with: event) }
        if event.clickCount == 2 {
            window?.performZoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }
}
