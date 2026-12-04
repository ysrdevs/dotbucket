import AppKit

/// One upload or download in the panel.
final class TransferRow: FlippedView {
    let transfer: Transfer
    private let icon = NSImageView()
    private let nameLabel = makeLabel(size: 12.5, weight: .medium, color: Look.text)
    private let wordsLabel = makeLabel(size: 11.5, color: Look.secondary, digits: true)
    private let bar = DotBar()
    private let pauseButton = DotButton("", symbol: "pause.fill", style: .plain)
    private let stopButton = DotButton("", symbol: "xmark", style: .plain)
    private let showButton = DotButton("", symbol: "magnifyingglass", style: .plain, help: "Show in Finder")
    var onShow: ((Transfer) -> Void)?

    init(_ transfer: Transfer) {
        self.transfer = transfer
        super.init(frame: .zero)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        wordsLabel.lineBreakMode = .byTruncatingTail
        icon.imageScaling = .scaleNone
        icon.image = Icons.symbol(transfer.kind == .upload ? "arrow.up" : "arrow.down", color: Look.secondary, size: 12, weight: .semibold)
        nameLabel.stringValue = transfer.name
        bar.pitch = 3
        for view in [icon, nameLabel, wordsLabel, bar, pauseButton, stopButton, showButton] as [NSView] { addSubview(view) }
        pauseButton.action = { [weak self] in
            guard let self else { return }
            switch self.transfer.state {
            case .running, .waiting: TransferManager.shared.pause(self.transfer)
            case .paused, .failed: TransferManager.shared.resume(self.transfer)
            default: break
            }
        }
        stopButton.action = { [weak self] in
            guard let self else { return }
            if self.transfer.state.isOver {
                TransferManager.shared.remove(self.transfer)
            } else {
                TransferManager.shared.cancel(self.transfer)
            }
        }
        showButton.action = { [weak self] in
            guard let self else { return }
            self.onShow?(self.transfer)
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    var words: String { wordsLabel.stringValue }

    func refresh() {
        let state = transfer.state
        let side = transfer.kind == .upload ? "to" : "from"
        let place = transfer.remote.key.isEmpty ? transfer.remote.bucket : "\(transfer.remote.bucket)/\(transfer.remote.key)"
        var words: String
        var bad = false
        switch state {
        case .waiting: words = "Waiting"
        case .running:
            if transfer.counting {
                words = "Getting ready…"
            } else {
                words = "\(Words.size(transfer.bytesDone)) of \(Words.size(transfer.totalBytes))"
                if transfer.speed > 1 { words += " · \(Words.size(Int64(transfer.speed)))/s" }
                if let left = transfer.secondsLeft { words += " · \(Words.duration(left)) left" }
            }
        case .paused: words = "Paused · \(Words.size(transfer.bytesDone)) of \(Words.size(transfer.totalBytes))"
        case .done:
            words = transfer.totalFiles > 1 ? "\(Words.items(transfer.totalFiles)) · \(Words.size(transfer.totalBytes)) · \(side) \(place)" : "\(Words.size(transfer.totalBytes)) · \(side) \(place)"
        case .cancelled: words = "Stopped"
        case .failed(let why):
            words = why
            bad = true
        }
        wordsLabel.stringValue = words
        wordsLabel.textColor = bad ? Look.red.ns() : Look.secondary.ns()
        bar.color = bad ? Look.red : (state == .done ? Look.green : Look.accent)
        bar.set(transfer.fraction, animated: state == .running)
        bar.isHidden = state == .cancelled
        switch state {
        case .running, .waiting:
            pauseButton.isHidden = false
            pauseButton.symbol = "pause.fill"
            pauseButton.toolTip = "Pause"
        case .paused:
            pauseButton.isHidden = false
            pauseButton.symbol = "play.fill"
            pauseButton.toolTip = "Resume"
        case .failed:
            pauseButton.isHidden = false
            pauseButton.symbol = "arrow.clockwise"
            pauseButton.toolTip = "Try Again"
        default:
            pauseButton.isHidden = true
        }
        stopButton.toolTip = state.isOver ? "Remove" : "Stop"
        showButton.isHidden = !(transfer.kind == .download && state == .done)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        icon.frame = CGRect(x: 12, y: 12, width: 18, height: 18)
        var right = bounds.width - 10
        for button in [stopButton, pauseButton, showButton] where !button.isHidden {
            button.frame = CGRect(x: right - 26, y: 8, width: 26, height: 26)
            right -= 28
        }
        let barWidth = min(max((bounds.width - 60) * 0.3, 60), 240)
        bar.frame = CGRect(x: right - barWidth - 8, y: 19, width: barWidth, height: 3)
        right -= barWidth + 20
        nameLabel.frame = CGRect(x: 38, y: 5, width: max(right - 38, 40), height: 16)
        wordsLabel.frame = CGRect(x: 38, y: 22, width: max(right - 38, 40), height: 15)
    }
}

/// The uploads and downloads, newest first, under the list.
final class TransfersPanel: Surface {
    static let rowHeight: CGFloat = 42
    private let line = LineView()
    private let heading = makeLabel("TRANSFERS", size: 10.5, weight: .semibold, color: Look.tertiary)
    private let clearButton = DotButton("Clear", style: .plain)
    private let closeButton = DotButton("", symbol: "chevron.down", style: .plain, help: "Hide")
    private let emptyLabel = makeLabel("Nothing is moving.", size: 12.5, color: Look.tertiary)
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private(set) var rows: [TransferRow] = []
    private var watchers: [NSObjectProtocol] = []
    var onClose: (() -> Void)?
    var onShow: ((Transfer) -> Void)?

    init() {
        super.init(Look.bar)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        for view in [line, heading, clearButton, closeButton, emptyLabel, scroll] as [NSView] { addSubview(view) }
        clearButton.action = { TransferManager.shared.clearFinished() }
        closeButton.action = { [weak self] in self?.onClose?() }
        let center = NotificationCenter.default
        watchers.append(center.addObserver(forName: .transferListChanged, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        })
        watchers.append(center.addObserver(forName: .transfersTicked, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.rows.forEach { $0.refresh() } }
        })
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { watchers.forEach(NotificationCenter.default.removeObserver) }

    /// The height the panel would like: its rows, up to a few.
    var wantedHeight: CGFloat {
        30 + min(max(CGFloat(TransferManager.shared.transfers.count), 1), 4.5) * Self.rowHeight
    }

    func reload() {
        let transfers = TransferManager.shared.transfers
        if transfers.map(\.id) == rows.map(\.transfer.id) {
            rows.forEach { $0.refresh() }
        } else {
            var kept: [UUID: TransferRow] = [:]
            for row in rows { kept[row.transfer.id] = row }
            rows.forEach { $0.removeFromSuperview() }
            rows = transfers.map { transfer in
                let row = kept[transfer.id] ?? TransferRow(transfer)
                row.onShow = { [weak self] in self?.onShow?($0) }
                row.refresh()
                list.addSubview(row)
                return row
            }
        }
        emptyLabel.isHidden = !rows.isEmpty
        clearButton.isHidden = !TransferManager.shared.transfers.contains { $0.state.isOver }
        needsLayout = true
        superview?.needsLayout = true
    }

    override func layout() {
        super.layout()
        line.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
        heading.frame = CGRect(x: 14, y: 9, width: 120, height: 14)
        closeButton.frame = CGRect(x: bounds.width - 34, y: 3, width: 26, height: 24)
        clearButton.frame = CGRect(x: bounds.width - 40 - clearButton.fittingWidth, y: 3, width: clearButton.fittingWidth, height: 24)
        emptyLabel.frame = CGRect(x: 14, y: 40, width: bounds.width - 28, height: 17)
        scroll.frame = CGRect(x: 0, y: 30, width: bounds.width, height: max(bounds.height - 30, 0))
        var y: CGFloat = 0
        for row in rows {
            row.frame = CGRect(x: 0, y: y, width: bounds.width, height: Self.rowHeight)
            y += Self.rowHeight
        }
        list.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(y, scroll.bounds.height))
    }
}
