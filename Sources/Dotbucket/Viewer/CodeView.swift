import AppKit

/// The text view of the editor: plain text, no clever substitutions, and a new line starts where the last
/// one was indented.
final class CodeTextView: NSTextView {
    var onEscape: (() -> Void)?

    override func insertNewline(_ sender: Any?) {
        let text = string as NSString
        let line = text.lineRange(for: NSRange(location: min(selectedRange().location, text.length), length: 0))
        var end = line.location
        while end < min(selectedRange().location, NSMaxRange(line)), [0x20, 0x09].contains(text.character(at: end)) { end += 1 }
        let indent = text.substring(with: NSRange(location: line.location, length: end - line.location))
        super.insertNewline(sender)
        if !indent.isEmpty { insertText(indent, replacementRange: selectedRange()) }
    }

    // Escape closes the viewer; the list of word completions it would bring up has no use in a file of code.
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func complete(_ sender: Any?) {}
}

/// Line numbers beside the text.
final class LineRuler: NSRulerView {
    private weak var text: NSTextView?
    /// Where each line begins, counted in UTF-16 units.
    private var starts: [Int] = [0]
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    init(text: NSTextView, scroll: NSScrollView) {
        self.text = text
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = text
        ruleThickness = 44
        clipsToBounds = true
    }

    required init(coder: NSCoder) { fatalError() }

    /// Counts the lines again. Called when the text changes.
    func recount() {
        guard let text else { return }
        let string = text.string as NSString
        var found = [0]
        found.reserveCapacity(string.length / 30 + 1)
        var buffer = [unichar](repeating: 0, count: min(string.length, 1 << 16))
        var at = 0
        while at < string.length {
            let count = min(buffer.count, string.length - at)
            string.getCharacters(&buffer, range: NSRange(location: at, length: count))
            for index in 0..<count where buffer[index] == 0x0A { found.append(at + index + 1) }
            at += count
        }
        starts = found
        let digits = max(String(found.count).count, 3)
        let wanted = CGFloat(digits) * 7 + 20
        if abs(ruleThickness - wanted) > 0.5 { ruleThickness = wanted }
        needsDisplay = true
    }

    var lineCount: Int { starts.count }

    /// The line a character is on, counting from one.
    func line(at index: Int) -> Int {
        var low = 0, high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= index { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }

    func start(ofLine line: Int) -> Int { starts[min(max(line - 1, 0), starts.count - 1)] }

    override func draw(_ dirtyRect: NSRect) {
        Look.field.ns().setFill()
        bounds.fill()
        Look.line.ns().setFill()
        NSRect(x: bounds.maxX - 1, y: bounds.minY, width: 1, height: bounds.height).fill()
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let text, let layout = text.layoutManager, let container = text.textContainer else { return }
        let visible = text.visibleRect
        let inset = text.textContainerInset.height
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Look.tertiary.ns()]
        let current: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Look.label.ns()]
        let caret = line(at: text.selectedRange().location)
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        func draw(_ number: Int, at y: CGFloat, height: CGFloat) {
            let words = NSAttributedString(string: String(number), attributes: number == caret ? current : attributes)
            let size = words.size()
            words.draw(at: NSPoint(x: ruleThickness - 10 - size.width, y: y + inset - visible.minY + (height - size.height) / 2))
        }
        var index = glyphs.location
        while index < NSMaxRange(glyphs) {
            var fragment = NSRange()
            let box = layout.lineFragmentRect(forGlyphAt: index, effectiveRange: &fragment)
            let character = layout.characterIndexForGlyph(at: fragment.location)
            // A long line wrapped over several rows is numbered once, on its first row.
            let number = line(at: character)
            if start(ofLine: number) == character { draw(number, at: box.minY, height: box.height) }
            index = NSMaxRange(fragment)
        }
        // The empty last line after a closing line end has no glyphs of its own.
        let extra = layout.extraLineFragmentRect
        if extra.height > 0, extra.minY < visible.maxY { draw(starts.count, at: extra.minY, height: extra.height) }
    }
}

/// Text with line numbers and colours, to read or to change.
final class CodeView: NSView {
    let scroll = NSScrollView()
    let text: CodeTextView
    private let ruler: LineRuler
    private var colouring: DispatchWorkItem?
    private var watchers: [NSObjectProtocol] = []

    /// The language to colour by; nil leaves the text plain.
    var language: Language? { didSet { colour() } }
    /// The text was changed by hand.
    var onChange: (() -> Void)?
    /// The caret moved.
    var onMove: (() -> Void)?
    /// Above this many characters the text stays plain: colouring it again at every key would be felt.
    static let colourLimit = 600_000

    static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

    override init(frame: NSRect) {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        layout.addTextContainer(container)
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        text = CodeTextView(frame: .zero, textContainer: container)
        ruler = LineRuler(text: text, scroll: scroll)
        super.init(frame: frame)

        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.usesFindBar = true
        text.isIncrementalSearchingEnabled = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.isAutomaticTextCompletionEnabled = false
        text.smartInsertDeleteEnabled = false
        text.font = Self.font
        text.textColor = Look.label.ns()
        text.backgroundColor = Look.field.ns()
        text.insertionPointColor = Look.accent.ns()
        text.selectedTextAttributes = [.backgroundColor: Look.accent.ns(0.32)]
        text.textContainerInset = NSSize(width: 6, height: 10)
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = true
        text.autoresizingMask = []
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: Self.font]).width * 4
        text.defaultParagraphStyle = style
        text.typingAttributes = [.font: Self.font, .foregroundColor: Look.label.ns(), .paragraphStyle: style]

        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = true
        scroll.backgroundColor = Look.field.ns()
        scroll.borderType = .noBorder
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        scroll.contentView.postsBoundsChangedNotifications = true
        addSubview(scroll)
        clipsToBounds = true

        let centre = NotificationCenter.default
        watchers.append(centre.addObserver(forName: NSText.didChangeNotification, object: text, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.ruler.recount()
                self.colourSoon()
                self.onChange?()
            }
        })
        watchers.append(centre.addObserver(forName: NSTextView.didChangeSelectionNotification, object: text, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.ruler.needsDisplay = true
                self?.onMove?()
            }
        })
        watchers.append(centre.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ruler.needsDisplay = true }
        })
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { for watcher in watchers { NotificationCenter.default.removeObserver(watcher) } }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        fitWidth()
    }

    /// Long lines run on to the right, or fold at the edge of the view.
    var wraps = false { didSet { if wraps != oldValue { fitWidth() } } }

    private func fitWidth() {
        guard let container = text.textContainer else { return }
        let width = max(scroll.contentSize.width, 100)
        if wraps {
            container.widthTracksTextView = true
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            text.isHorizontallyResizable = false
            text.frame.size.width = width
        } else {
            container.widthTracksTextView = false
            container.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            text.isHorizontallyResizable = true
            text.minSize = NSSize(width: width, height: scroll.contentSize.height)
        }
        scroll.hasHorizontalScroller = !wraps
        text.sizeToFit()
        ruler.needsDisplay = true
    }

    /// Puts a whole text in, as when a file is opened: nothing to undo, caret at the top.
    func load(_ string: String) {
        text.string = string
        text.undoManager?.removeAllActions()
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.scroll(.zero)
        ruler.recount()
        colour()
    }

    var string: String { text.string }
    var lineCount: Int { ruler.lineCount }

    /// The caret's line and column, counting from one.
    var position: (line: Int, column: Int) {
        let at = text.selectedRange().location
        let line = ruler.line(at: at)
        return (line, at - ruler.start(ofLine: line) + 1)
    }

    private func colourSoon() {
        colouring?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.colour() }
        colouring = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// The colours in force, for the checks.
    private(set) var coloured: [(range: NSRange, token: Token)] = []

    /// Colours the text by its language. The colours are laid over the text, not written into it, so they
    /// are never part of an undo and never saved.
    func colour() {
        colouring?.cancel()
        guard let layout = text.layoutManager else { return }
        let length = (text.string as NSString).length
        let whole = NSRange(location: 0, length: length)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
        coloured = []
        guard let language, length <= Self.colourLimit else { return }
        coloured = Syntax.tokens(text.string, language)
        for (range, token) in coloured where NSMaxRange(range) <= length {
            layout.addTemporaryAttribute(.foregroundColor, value: token.color.ns(), forCharacterRange: range)
        }
    }

    /// Shows the bar that finds words in the text.
    func find() {
        let item = NSMenuItem()
        item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        text.performFindPanelAction(item)
    }
}
