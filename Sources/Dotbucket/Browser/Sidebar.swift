import AppKit

/// One line of the sidebar: a connection, or a folder pinned under it.
final class SideRow: FlippedView {
    enum Kind { case connection, pin }
    let kind: Kind
    let connection: Connection
    let pin: String?
    var isCurrent = false { didSet { redraw() } }
    /// This connection is the one the window is on: it can be disconnected.
    var isOpen = false { didSet { if isOpen != oldValue { ejectButton.isHidden = !isOpen; needsLayout = true } } }
    var action: (() -> Void)?
    var onDisconnect: (() -> Void)?
    let ejectButton = DotButton("", symbol: "eject.fill", style: .plain, help: "Disconnect")
    var menuItems: (() -> [NSMenuItem])?

    private let dot = CALayer()
    private let titleLabel = makeLabel(size: 13, weight: .medium, color: Look.label)
    private let subLabel = makeLabel(size: 11, color: Look.tertiary)
    private var hovering = false { didSet { redraw() } }
    private var tracking: NSTrackingArea?

    init(connection: Connection, pin: String? = nil) {
        self.connection = connection
        self.pin = pin
        kind = pin == nil ? .connection : .pin
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.addSublayer(dot)
        titleLabel.lineBreakMode = .byTruncatingTail
        subLabel.lineBreakMode = .byTruncatingMiddle
        addSubview(titleLabel)
        addSubview(subLabel)
        addSubview(ejectButton)
        ejectButton.isHidden = true
        ejectButton.pointSize = 10
        ejectButton.action = { [weak self] in self?.onDisconnect?() }
        if let pin {
            let trimmed = pin.hasSuffix("/") ? String(pin.dropLast()) : pin
            titleLabel.stringValue = trimmed.keyName.isEmpty ? trimmed : trimmed.keyName
            titleLabel.font = Look.font(12.5)
            subLabel.isHidden = true
            toolTip = pin
        } else {
            titleLabel.stringValue = connection.name
            subLabel.stringValue = connection.startPath.map { "\($0.bucket)/\($0.key)" } ?? connection.hostWords
        }
        setAccessibilityRole(.button)
        setAccessibilityLabel(titleLabel.stringValue)
    }

    required init?(coder: NSCoder) { fatalError() }

    var title: String { titleLabel.stringValue }
    static func height(_ kind: Kind) -> CGFloat { kind == .connection ? 42 : 26 }

    override func layout() {
        super.layout()
        withoutAnimation {
            if kind == .connection {
                dot.frame = CGRect(x: 10, y: 12, width: 6, height: 6)
                // The open connection gives up a little width to its Disconnect button.
                let room: CGFloat = isOpen ? 30 : 0
                titleLabel.frame = CGRect(x: 24, y: 5, width: bounds.width - 32 - room, height: 17)
                subLabel.frame = CGRect(x: 24, y: 22, width: bounds.width - 32 - room, height: 14)
                ejectButton.frame = CGRect(x: bounds.width - 30, y: 8, width: 26, height: 26)
            } else {
                dot.frame = CGRect(x: 26, y: 10, width: 5, height: 5)
                titleLabel.frame = CGRect(x: 38, y: 4, width: bounds.width - 46, height: 17)
            }
            dot.cornerRadius = dot.bounds.width / 2
        }
        redraw()
    }

    private func redraw() {
        withoutAnimation {
            layer?.backgroundColor = isCurrent ? RGB.white.cg(0.07) : (hovering ? RGB.white.cg(0.04) : nil)
            dot.backgroundColor = isCurrent ? Look.accent.cg() : RGB.white.cg(0.16)
        }
        titleLabel.textColor = isCurrent ? Look.text.ns() : Look.label.ns()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let items = menuItems?(), !items.isEmpty else { return nil }
        let menu = NSMenu()
        // Each item says for itself whether it can be chosen.
        menu.autoenablesItems = false
        items.forEach(menu.addItem)
        return menu
    }

    override func accessibilityPerformPress() -> Bool {
        action?()
        return true
    }
}

/// The left side of the window: the saved connections and the folders pinned under each.
final class Sidebar: Surface {
    var onOpen: ((Connection, String?) -> Void)?
    var onAdd: (() -> Void)?
    var onEdit: ((Connection) -> Void)?
    var onDuplicate: ((Connection) -> Void)?
    var onDelete: ((Connection) -> Void)?
    var onDisconnect: ((Connection) -> Void)?
    var onUnpin: ((Connection, String) -> Void)?
    var onSettings: (() -> Void)?

    /// The connection on show and, when the folder on show is pinned, its pin.
    var current: (connection: String?, pin: String?) = (nil, nil) { didSet { mark() } }

    private let display = DotDisplayView()
    private let heading = makeLabel("CONNECTIONS", size: 10.5, weight: .semibold, color: Look.tertiary)
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private let addButton = DotButton("Add Connection", symbol: "plus", style: .plain)
    private let settingsButton = DotButton("", symbol: "gearshape", style: .plain, help: "Settings")
    /// Shown while a newer version is known and not yet installed.
    let updateButton = DotButton("", symbol: "arrow.down.circle", style: .plain)
    var onUpdate: (() -> Void)?
    /// What the update line says; nil hides it.
    var updateWords: String? {
        didSet {
            guard updateWords != oldValue else { return }
            updateButton.title = updateWords ?? ""
            updateButton.isHidden = updateWords == nil
            needsLayout = true
        }
    }
    private(set) var rows: [SideRow] = []
    private var watcher: NSObjectProtocol?

    init() {
        super.init(Look.side)
        movesWindow = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        for view in [display, heading, scroll, updateButton, addButton, settingsButton] as [NSView] { addSubview(view) }
        display.set(App.name)
        updateButton.isOn = true
        updateButton.isHidden = true
        updateButton.action = { [weak self] in self?.onUpdate?() }
        addButton.action = { [weak self] in self?.onAdd?() }
        settingsButton.action = { [weak self] in self?.onSettings?() }
        watcher = NotificationCenter.default.addObserver(forName: .connectionsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let watcher { NotificationCenter.default.removeObserver(watcher) }
    }

    func reload() {
        rows.forEach { $0.removeFromSuperview() }
        rows = []
        for connection in ConnectionStore.shared.connections {
            let row = SideRow(connection: connection)
            row.action = { [weak self] in self?.onOpen?(connection, nil) }
            row.onDisconnect = { [weak self] in self?.onDisconnect?(connection) }
            row.menuItems = { [weak self] in
                [ActionItem("Open") { self?.onOpen?(connection, nil) },
                 ActionItem("Disconnect", enabled: self?.current.connection == connection.id) { self?.onDisconnect?(connection) },
                 .separator(),
                 ActionItem("Edit…") { self?.onEdit?(connection) },
                 ActionItem("Duplicate") { self?.onDuplicate?(connection) },
                 .separator(),
                 ActionItem("Delete…") { self?.onDelete?(connection) }]
            }
            rows.append(row)
            list.addSubview(row)
            for pin in connection.pins {
                let pinRow = SideRow(connection: connection, pin: pin)
                pinRow.action = { [weak self] in self?.onOpen?(connection, pin) }
                pinRow.menuItems = { [weak self] in [ActionItem("Unpin") { self?.onUnpin?(connection, pin) }] }
                rows.append(pinRow)
                list.addSubview(pinRow)
            }
        }
        heading.isHidden = rows.isEmpty
        mark()
        needsLayout = true
    }

    private func mark() {
        for row in rows {
            switch row.kind {
            case .connection:
                row.isCurrent = row.connection.id == current.connection && current.pin == nil
                row.isOpen = row.connection.id == current.connection
            case .pin: row.isCurrent = row.connection.id == current.connection && row.pin == current.pin
            }
        }
    }

    override func layout() {
        super.layout()
        // The top is left to the window's own three buttons.
        display.display.pitch = 3
        display.display.centred = false
        display.frame = CGRect(x: 18, y: 48, width: bounds.width - 36, height: CGFloat(DotFont.height) * 3)
        heading.frame = CGRect(x: 18, y: 90, width: bounds.width - 36, height: 14)
        let top: CGFloat = 110
        let foot: CGFloat = updateButton.isHidden ? 46 : 78
        scroll.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top - foot, 0))
        updateButton.frame = CGRect(x: 8, y: bounds.height - 70, width: min(updateButton.fittingWidth, bounds.width - 16), height: 28)
        var y: CGFloat = 0
        for row in rows {
            if row.kind == .connection && y > 0 { y += 4 }
            let height = SideRow.height(row.kind)
            row.frame = CGRect(x: 8, y: y, width: bounds.width - 16, height: height)
            y += height + 2
        }
        list.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(y, scroll.bounds.height))
        addButton.frame = CGRect(x: 8, y: bounds.height - 38, width: min(addButton.fittingWidth, bounds.width - 52), height: 28)
        settingsButton.frame = CGRect(x: bounds.width - 38, y: bounds.height - 38, width: 30, height: 28)
    }
}
