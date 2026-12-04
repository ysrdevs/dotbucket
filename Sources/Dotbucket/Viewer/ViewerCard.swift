import AppKit
import AVKit
import PDFKit
import UniformTypeIdentifiers

/// What a file is shown as.
enum ViewKind: Equatable { case text, image, pdf, media, other }

enum Viewing {
    /// The largest text that opens in the editor.
    static let textLimit: Int64 = 4 << 20
    /// The largest file fetched only to be looked at.
    static let fetchLimit: Int64 = 512 << 20

    static func kind(of name: String) -> ViewKind {
        let ext = (name as NSString).pathExtension.lowercased()
        // A drawing written as text: shown as the drawing, with its text one button away.
        if ext == "svg" { return .image }
        if Syntax.isKnownText(name) { return .text }
        guard let type = UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .audiovisualContent) || type.conforms(to: .audio) { return .media }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) || type.conforms(to: .propertyList) { return .text }
        return .other
    }
}

/// A text as it was on the server: how its letters were written down and how its lines ended, so that a
/// save writes it back the same way.
struct TextFile: Equatable {
    /// The text, its lines ending in a plain line feed whatever the file used.
    var text: String
    var encoding: String.Encoding = .utf8
    /// The file began with a byte order mark.
    var marked = false
    /// Lines ended in a carriage return and a line feed.
    var crlf = false

    /// Reads a file's bytes as text; nil when they are not text.
    static func read(_ data: Data) -> TextFile? {
        var file = TextFile(text: "")
        var body = data
        var decoded: String?
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            file.marked = true
            body = data.dropFirst(3)
            decoded = String(data: body, encoding: .utf8)
        } else if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            file.marked = true
            file.encoding = data.first == 0xFF ? .utf16LittleEndian : .utf16BigEndian
            decoded = String(data: data.dropFirst(2), encoding: file.encoding)
        } else {
            // A zero byte is the surest sign of a file that is not text.
            if data.prefix(1 << 16).contains(0) { return nil }
            decoded = String(data: data, encoding: .utf8)
            if decoded == nil {
                // Old text in a one-byte alphabet: every byte is a letter, so look for what letters never are.
                let sample = data.prefix(1 << 16)
                let odd = sample.reduce(0) { $0 + (($1 < 0x20 && ![0x09, 0x0A, 0x0C, 0x0D, 0x1B].contains($1)) || $1 == 0x7F ? 1 : 0) }
                if odd * 50 > sample.count { return nil }
                file.encoding = .windowsCP1252
                decoded = String(data: data, encoding: .windowsCP1252)
                if decoded == nil {
                    file.encoding = .isoLatin1
                    decoded = String(data: data, encoding: .isoLatin1)
                }
            }
        }
        guard var text = decoded else { return nil }
        if text.contains("\r\n") {
            file.crlf = true
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
        }
        file.text = text
        return file
    }

    /// The bytes to save for an edited text; nil when the file's alphabet can't hold what was typed.
    func data(for edited: String) -> Data? {
        let text = crlf ? edited.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n") : edited
        guard var data = text.data(using: encoding, allowLossyConversion: false) else { return nil }
        if marked {
            switch encoding {
            case .utf16LittleEndian: data.insert(contentsOf: [0xFF, 0xFE], at: 0)
            case .utf16BigEndian: data.insert(contentsOf: [0xFE, 0xFF], at: 0)
            default: data.insert(contentsOf: [0xEF, 0xBB, 0xBF], at: 0)
            }
        }
        return data
    }

    var encodingWords: String {
        switch encoding {
        case .utf8: return marked ? "UTF-8 with BOM" : "UTF-8"
        case .utf16LittleEndian, .utf16BigEndian: return "UTF-16"
        case .windowsCP1252: return "Windows-1252"
        default: return "Latin-1"
        }
    }
}

/// A question asked along the bottom of the viewer: save before closing, replace what changed.
private final class QuestionBar: Surface {
    private let label = makeLabel(size: 12.5, weight: .medium, color: Look.text)
    private let line = LineView()
    private(set) var buttons: [DotButton] = []

    init() {
        super.init(Look.bar)
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
        addSubview(line)
        layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        layer?.cornerRadius = Look.cardRadius
        layer?.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { fatalError() }

    var words: String { label.stringValue }

    func ask(_ words: String, _ choices: [(title: String, style: DotButton.Style, run: () -> Void)]) {
        label.stringValue = words
        buttons.forEach { $0.removeFromSuperview() }
        buttons = choices.map { choice in DotButton(choice.title, style: choice.style, action: choice.run) }
        buttons.forEach(addSubview)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        line.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
        var x = bounds.width - 14
        for button in buttons {
            let width = max(button.fittingWidth, 76)
            x -= width
            button.frame = CGRect(x: x, y: (bounds.height - 28) / 2, width: width, height: 28)
            x -= 8
        }
        label.frame = CGRect(x: 18, y: (bounds.height - 17) / 2, width: max(x - 22, 40), height: 17)
    }
}

/// A file opened inside the window: text to read and change, a picture, a PDF, sound or film.
@MainActor
final class ViewerCard: Card {
    enum Showing: Equatable { case loading, text, image, pdf, media, message }

    private weak var model: BrowserModel?
    private(set) var entry: Entry
    private var siblings: [Entry]
    private(set) var showing = Showing.loading
    /// What the server said of the file when it was opened.
    private var opened: ObjectInfo?
    private var textFile = TextFile(text: "")
    private(set) var isDirty = false
    private(set) var isSaving = false
    /// A drawing shown as its text.
    private var asText = false
    private var loading: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    private var generation = 0
    private var meter = ByteMeter()
    private var ticker: Timer?
    private var afterSave: (() -> Void)?
    private var noticeTimer: Timer?

    var onDownload: ((Entry) -> Void)?
    var onQuickLook: ((Entry) -> Void)?
    /// Another file is shown: the list behind follows.
    var onShow: ((Entry) -> Void)?

    // Header
    private let nameLabel = makeLabel(size: 14, weight: .semibold, color: Look.text)
    private let editedLabel = makeLabel("Edited", size: 11.5, weight: .medium, color: Look.accent)
    private let subLabel = makeLabel(size: 11.5, color: Look.secondary)
    private let previousButton = DotButton("", symbol: "chevron.left", style: .plain, help: "Previous file")
    private let nextButton = DotButton("", symbol: "chevron.right", style: .plain, help: "Next file")
    private let findButton = DotButton("", symbol: "magnifyingglass", style: .plain, help: "Find")
    private let wrapButton = DotButton("", symbol: "arrow.turn.down.left", style: .plain, help: "Wrap long lines")
    private let sourceButton = DotButton("Edit Text")
    private let downloadButton = DotButton("Download", symbol: "arrow.down.circle")
    private let saveButton = DotButton("Save", style: .primary)
    private let closeButton = DotButton("", symbol: "xmark", style: .plain, help: "Close")
    private let headLine = LineView()
    private let footLine = LineView()

    // Body
    private let body = Surface(Look.field)
    let code = CodeView()
    private let picture = NSImageView()
    private let pages = PDFView()
    private let film = AVPlayerView()
    private let loadBar = DotBar()
    private let loadLabel = makeLabel(size: 12.5, color: Look.secondary, digits: true)
    private let sign = DotSignView()
    private let messageTitle = makeLabel(size: 16, weight: .semibold, color: Look.text)
    private let messageText = makeLabel(size: 13, color: Look.secondary)
    private var messageButtons: [DotButton] = []

    // Footer
    private let statusLabel = makeLabel(size: 11.5, color: Look.secondary)
    private let factsLabel = makeLabel(size: 11.5, color: Look.tertiary, digits: true)
    private let question = QuestionBar()

    init(_ entry: Entry, among siblings: [Entry], model: BrowserModel) {
        self.entry = entry
        self.siblings = siblings.filter { $0.kind == .object }
        self.model = model
        super.init(frame: .zero)

        nameLabel.lineBreakMode = .byTruncatingMiddle
        factsLabel.alignment = .right
        messageTitle.alignment = .center
        messageText.alignment = .center
        messageText.lineBreakMode = .byWordWrapping
        messageText.maximumNumberOfLines = 3
        loadLabel.alignment = .center
        picture.imageScaling = .scaleProportionallyDown
        picture.imageAlignment = .alignCenter
        picture.animates = true
        picture.isEditable = false
        pages.autoScales = true
        pages.displayMode = .singlePageContinuous
        pages.backgroundColor = Look.field.ns()
        film.controlsStyle = .inline
        film.showsFullScreenToggleButton = true
        question.isHidden = true
        body.clipsToBounds = true

        for view in [body, nameLabel, editedLabel, subLabel, previousButton, nextButton, findButton, wrapButton, sourceButton, downloadButton, saveButton, closeButton, headLine, footLine, statusLabel, factsLabel, question] as [NSView] { addSubview(view) }
        for view in [code, picture, pages, film, loadBar, loadLabel, sign, messageTitle, messageText] as [NSView] {
            view.isHidden = true
            body.addSubview(view)
        }

        previousButton.action = { [weak self] in self?.step(-1) }
        nextButton.action = { [weak self] in self?.step(1) }
        findButton.action = { [weak self] in self?.find() }
        wrapButton.action = { [weak self] in self?.toggleWrap() }
        sourceButton.action = { [weak self] in self?.toggleSource() }
        downloadButton.action = { [weak self] in
            guard let self else { return }
            self.onDownload?(self.entry)
        }
        saveButton.action = { [weak self] in self?.save() }
        closeButton.action = { [weak self] in self?.cancel() }

        code.wraps = Preferences.shared.wrapsLines
        wrapButton.isOn = code.wraps
        code.onChange = { [weak self] in self?.edited() }
        code.onMove = { [weak self] in self?.refreshFacts() }
        code.text.onEscape = { [weak self] in self?.cancel() }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Size and layout

    override var fills: Bool { true }
    override var firstField: NSView? { showing == .text ? code.text : nil }

    override func didAppear() { load() }

    private var footHeight: CGFloat { question.isHidden ? 28 : 48 }

    override func layout() {
        super.layout()
        let width = bounds.width
        var right = width - 12
        closeButton.frame = CGRect(x: right - 28, y: 13, width: 28, height: 28)
        right -= 36
        for button in [saveButton, downloadButton, sourceButton] where !button.isHidden {
            let size = button.fittingWidth
            button.frame = CGRect(x: right - size, y: 13, width: size, height: 28)
            right -= size + 8
        }
        for button in [wrapButton, findButton] where !button.isHidden {
            button.frame = CGRect(x: right - 28, y: 13, width: 28, height: 28)
            right -= 30
        }
        right -= 6
        nextButton.frame = CGRect(x: right - 28, y: 13, width: 28, height: 28)
        previousButton.frame = CGRect(x: right - 58, y: 13, width: 28, height: 28)
        right -= 70

        let room = max(right - 20, 60)
        let edited: CGFloat = editedLabel.isHidden ? 0 : Self.width(of: editedLabel) + 10
        let name = min(Self.width(of: nameLabel), room - edited)
        nameLabel.frame = CGRect(x: 20, y: 10, width: name, height: 18)
        editedLabel.frame = CGRect(x: 20 + name + 10, y: 12.5, width: max(edited - 10, 0), height: 15)
        subLabel.frame = CGRect(x: 20, y: 30, width: room, height: 15)
        headLine.frame = CGRect(x: 0, y: 54, width: width, height: 1)

        let foot = footHeight
        body.frame = CGRect(x: 0, y: 55, width: width, height: max(bounds.height - 55 - foot - 1, 0))
        footLine.frame = CGRect(x: 0, y: body.frame.maxY, width: width, height: 1)
        question.frame = CGRect(x: 0, y: bounds.height - 48, width: width, height: 48)
        let y = bounds.height - 28 + 6
        factsLabel.frame = CGRect(x: width / 2, y: y, width: width / 2 - 16, height: 15)
        statusLabel.frame = CGRect(x: 16, y: y, width: width / 2 - 24, height: 15)

        let area = body.bounds
        code.frame = area
        pages.frame = area
        film.frame = area
        picture.frame = area.insetBy(dx: 20, dy: 20)
        let middle = (area.height / 2).rounded()
        loadBar.frame = CGRect(x: ((area.width - 260) / 2).rounded(), y: middle - 6, width: 260, height: 8)
        loadLabel.frame = CGRect(x: 20, y: middle + 14, width: area.width - 40, height: 17)
        sign.frame = CGRect(x: ((area.width - 216) / 2).rounded(), y: max(middle - 150, 8), width: 216, height: 120)
        messageTitle.frame = CGRect(x: 20, y: sign.frame.maxY + 14, width: area.width - 40, height: 20)
        let words = min(area.width - 80, 440)
        let height = ceil(messageText.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: words, height: 80)).height ?? 17)
        messageText.frame = CGRect(x: ((area.width - words) / 2).rounded(), y: messageTitle.frame.maxY + 6, width: words, height: height)
        let total = messageButtons.reduce(CGFloat(-8)) { $0 + max($1.fittingWidth, 86) + 8 }
        var x = ((area.width - total) / 2).rounded()
        for button in messageButtons {
            let size = max(button.fittingWidth, 86)
            button.frame = CGRect(x: x, y: messageText.frame.maxY + 18, width: size, height: 28)
            x += size + 8
        }
    }

    /// The room a label's words take, with a little to spare so none are cut short.
    private static func width(of label: NSTextField) -> CGFloat {
        ceil((label.stringValue as NSString).size(withAttributes: [.font: label.font ?? Look.font(13)]).width) + 6
    }

    // MARK: Opening a file

    private var position: Int? { siblings.firstIndex { $0.key == entry.key } }

    private func refreshHeader() {
        nameLabel.stringValue = entry.name
        var parts = [entry.kindWords, Words.size(entry.size)]
        let date = Words.date(entry.modified)
        if !date.isEmpty { parts.append(date) }
        if let position, siblings.count > 1 { parts.append("\(position + 1) of \(siblings.count)") }
        subLabel.stringValue = parts.joined(separator: " · ")
        previousButton.isEnabled = (position ?? 0) > 0
        nextButton.isEnabled = position.map { $0 < siblings.count - 1 } ?? false
        previousButton.isHidden = siblings.count < 2
        nextButton.isHidden = siblings.count < 2
        let isText = showing == .text
        editedLabel.isHidden = !(isText && isDirty)
        saveButton.isHidden = !isText
        saveButton.isEnabled = isDirty && !isSaving
        saveButton.title = isSaving ? "Saving…" : "Save"
        findButton.isHidden = !isText
        wrapButton.isHidden = !isText
        let drawing = (entry.name as NSString).pathExtension.lowercased() == "svg"
        sourceButton.isHidden = !(drawing && (showing == .image || showing == .text))
        sourceButton.title = asText ? "Show Drawing" : "Edit Text"
        needsLayout = true
    }

    private func show(_ next: Showing) {
        showing = next
        code.isHidden = next != .text
        picture.isHidden = next != .image
        pages.isHidden = next != .pdf
        film.isHidden = next != .media
        loadBar.isHidden = next != .loading
        loadLabel.isHidden = next != .loading
        for view in [sign, messageTitle, messageText] as [NSView] { view.isHidden = next != .message }
        if next != .message {
            messageButtons.forEach { $0.removeFromSuperview() }
            messageButtons = []
        }
        if next != .media, film.player != nil {
            film.player?.pause()
            film.player = nil
        }
        if next != .image { picture.image = nil }
        if next != .pdf { pages.document = nil }
        refreshHeader()
        refreshFacts()
    }

    private func message(_ glyph: [String], _ title: String, _ words: String, bad: Bool = false, _ choices: [(String, () -> Void)] = []) {
        show(.message)
        sign.glyph = glyph
        sign.color = bad ? Look.red : Look.accent
        messageTitle.stringValue = title
        messageText.stringValue = words
        messageButtons = choices.enumerated().map { index, choice in DotButton(choice.0, style: index == 0 ? .primary : .normal, action: choice.1) }
        messageButtons.forEach(body.addSubview)
        needsLayout = true
        window?.makeFirstResponder(self)
    }

    private var otherWays: [(String, () -> Void)] {
        [("Download", { [weak self] in
            guard let self else { return }
            self.onDownload?(self.entry)
        }), ("Quick Look", { [weak self] in
            guard let self else { return }
            self.onQuickLook?(self.entry)
        })]
    }

    /// Fetches the file and shows it.
    func load() {
        loading?.cancel()
        ticker?.invalidate()
        generation += 1
        let generation = generation
        let entry = entry
        isDirty = false
        opened = nil
        say("")
        let kind: ViewKind = asText ? .text : Viewing.kind(of: entry.name)
        guard let model else { return }

        if kind == .text, entry.size > Viewing.textLimit {
            return message(Glyphs.warning, "Too big to edit here", "Text up to \(Words.size(Viewing.textLimit)) opens in the editor. Download this one to open it on your Mac.", otherWays)
        }
        if kind == .other, entry.size > Viewing.textLimit {
            return message(Glyphs.search, "No preview", "Dotbucket can't show this kind of file. Quick Look might.", otherWays)
        }
        // Sound and film play straight from the server where it can hand out a link: nothing is fetched first.
        if kind == .media, !App.isHeadless, let link = model.shareLink(entry, seconds: 3600) {
            show(.media)
            film.player = AVPlayer(url: link)
            film.player?.play()
            window?.makeFirstResponder(self)
            return
        }
        if entry.size > Viewing.fetchLimit {
            return message(Glyphs.warning, "Too big to preview", "Download it to open it on your Mac.", [otherWays[0]])
        }

        show(.loading)
        let meter = ByteMeter()
        self.meter = meter
        loadBar.set(0, animated: false)
        loadLabel.stringValue = "Fetching…"
        ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.showing == .loading, entry.size > 0 else { return }
                let got = min(meter.value, entry.size)
                self.loadBar.set(Double(got) / Double(entry.size))
                self.loadLabel.stringValue = "\(Words.size(got)) of \(Words.size(entry.size))"
            }
        }
        loading = Task { [weak self] in
            do {
                let info = try await model.details(entry)
                let file = try await model.fetchForPreview(entry, meter: meter)
                try Task.checkCancellation()
                guard let self, self.generation == generation else { return }
                self.ticker?.invalidate()
                self.opened = info
                self.present(file, as: kind)
            } catch {
                guard let self, self.generation == generation, !(error is CancellationError) else { return }
                self.ticker?.invalidate()
                self.message(Glyphs.warning, "Couldn't open", error.plainWords, bad: true, [("Try Again", { [weak self] in self?.load() })])
            }
        }
    }

    private func present(_ file: URL, as kind: ViewKind) {
        switch kind {
        case .text, .other:
            guard let data = try? Data(contentsOf: file), let text = TextFile.read(data) else {
                if kind == .text {
                    return message(Glyphs.search, "Not text", "This file isn't text Dotbucket can read.", otherWays)
                }
                return message(Glyphs.search, "No preview", "Dotbucket can't show this kind of file. Quick Look might.", otherWays)
            }
            textFile = text
            code.language = Syntax.language(for: entry.name)
            code.load(text.text)
            isDirty = false
            show(.text)
            window?.makeFirstResponder(code.text)
        case .image:
            guard let image = NSImage(contentsOf: file), image.isValid, image.size.width > 0 else {
                return message(Glyphs.search, "No preview", "This picture can't be shown here. Quick Look might.", otherWays)
            }
            show(.image)
            picture.image = image
            window?.makeFirstResponder(self)
            refreshFacts()
        case .pdf:
            guard let document = PDFDocument(url: file) else {
                return message(Glyphs.search, "No preview", "This PDF can't be opened here.", otherWays)
            }
            show(.pdf)
            pages.document = document
            pages.autoScales = true
            window?.makeFirstResponder(pages)
            refreshFacts()
        case .media:
            show(.media)
            film.player = AVPlayer(url: file)
            if !App.isHeadless { film.player?.play() }
            window?.makeFirstResponder(self)
        }
    }

    /// For the checks: waits until the file is shown and any save is over.
    func settled() async {
        await loading?.value
        await saving?.value
    }

    // MARK: The line along the bottom

    private func refreshFacts() {
        switch showing {
        case .text:
            let place = code.position
            var parts = ["Line \(Words.number(place.line)), Column \(place.column)", "\(Words.number(code.lineCount)) \(code.lineCount == 1 ? "line" : "lines")"]
            parts.append(code.language?.name ?? "Plain text")
            parts.append(textFile.encodingWords)
            if textFile.crlf { parts.append("CRLF") }
            factsLabel.stringValue = parts.joined(separator: " · ")
        case .image:
            if let image = picture.image, let rep = image.representations.first, rep.pixelsWide > 0 {
                factsLabel.stringValue = "\(Words.number(rep.pixelsWide)) × \(Words.number(rep.pixelsHigh))"
            } else if let image = picture.image {
                factsLabel.stringValue = "\(Int(image.size.width)) × \(Int(image.size.height))"
            } else {
                factsLabel.stringValue = ""
            }
        case .pdf:
            let count = pages.document?.pageCount ?? 0
            factsLabel.stringValue = count == 1 ? "1 page" : "\(Words.number(count)) pages"
        default:
            factsLabel.stringValue = ""
        }
    }

    var facts: String { factsLabel.stringValue }
    var status: String { statusLabel.stringValue }
    var messageWords: (title: String, text: String) { (messageTitle.stringValue, messageText.stringValue) }
    var questionWords: String? { question.isHidden ? nil : question.words }

    /// A word on what happened, left of the facts. A good word goes away by itself.
    func say(_ words: String, bad: Bool = false) {
        noticeTimer?.invalidate()
        statusLabel.stringValue = words
        statusLabel.textColor = (bad ? Look.red : Look.secondary).ns()
        guard !bad, !words.isEmpty, !words.hasSuffix("…") else { return }
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.statusLabel.stringValue = "" }
        }
    }

    // MARK: Editing and saving

    var isText: Bool { showing == .text }
    var canSave: Bool { isText && isDirty && !isSaving }

    private func edited() {
        guard showing == .text else { return }
        if !isDirty {
            isDirty = true
            refreshHeader()
        }
        refreshFacts()
    }

    func find() { if isText { code.find() } }

    func findNext(back: Bool = false) {
        guard isText else { return }
        let item = NSMenuItem()
        item.tag = Int((back ? NSFindPanelAction.previous : NSFindPanelAction.next).rawValue)
        code.text.performFindPanelAction(item)
    }

    private func toggleWrap() {
        code.wraps.toggle()
        wrapButton.isOn = code.wraps
        Preferences.shared.wrapsLines = code.wraps
    }

    private func toggleSource() {
        ifSettled { [weak self] in
            guard let self else { return }
            self.asText.toggle()
            self.load()
        }
    }

    /// Writes the text back to the server. A file that changed there since it was opened is asked about first.
    func save(force: Bool = false) {
        guard isText, !isSaving, let model else { return }
        guard isDirty || force else {
            runAfterSave()
            return
        }
        let text = code.string
        guard let data = textFile.data(for: text) else {
            afterSave = nil
            return say("This file is \(textFile.encodingWords) and can't hold some of what was typed.", bad: true)
        }
        hideQuestion()
        isSaving = true
        refreshHeader()
        say("Saving…")
        let entry = entry
        let since = opened
        saving = Task { [weak self] in
            do {
                let saved = try await model.save(data, to: entry, since: since, force: force)
                guard let self else { return }
                self.isSaving = false
                if self.entry.key == entry.key {
                    self.entry = saved.entry
                    self.opened = saved.info
                    if let index = self.siblings.firstIndex(where: { $0.key == entry.key }) { self.siblings[index] = saved.entry }
                    // What was typed while the save was on its way is still to be saved.
                    self.isDirty = self.code.string != text
                }
                self.refreshHeader()
                self.say("Saved.")
                self.runAfterSave()
            } catch {
                guard let self else { return }
                self.isSaving = false
                self.refreshHeader()
                if error is ChangedOnServer {
                    self.say("")
                    self.ask("This file changed on the server after you opened it.", [
                        ("Replace", .danger, { [weak self] in self?.save(force: true) }),
                        ("Cancel", .normal, { [weak self] in
                            self?.afterSave = nil
                            self?.hideQuestion()
                        }),
                    ])
                } else {
                    self.afterSave = nil
                    self.say(error.plainWords, bad: true)
                }
            }
        }
    }

    private func runAfterSave() {
        let next = afterSave
        afterSave = nil
        next?()
    }

    private func ask(_ words: String, _ choices: [(title: String, style: DotButton.Style, run: () -> Void)]) {
        question.ask(words, choices)
        question.isHidden = false
        footLine.isHidden = true
        statusLabel.isHidden = true
        factsLabel.isHidden = true
        needsLayout = true
    }

    private func hideQuestion() {
        guard !question.isHidden else { return }
        question.isHidden = true
        footLine.isHidden = false
        statusLabel.isHidden = false
        factsLabel.isHidden = false
        needsLayout = true
    }

    /// Runs `action` once nothing typed would be lost by it: at once when there is nothing unsaved, else
    /// after asking.
    func ifSettled(_ action: @escaping () -> Void) {
        guard isText, isDirty else { return action() }
        ask("“\(entry.name)” has changes that aren't saved.", [
            ("Save", .primary, { [weak self] in
                self?.afterSave = action
                self?.save()
            }),
            ("Don't Save", .normal, { [weak self] in
                self?.hideQuestion()
                self?.isDirty = false
                action()
            }),
            ("Cancel", .normal, { [weak self] in self?.hideQuestion() }),
        ])
    }

    /// For the checks: presses a button of the question along the bottom.
    func answer(_ title: String) {
        guard !question.isHidden else { return }
        question.buttons.first { $0.title == title }?.press()
    }

    // MARK: Moving and closing

    private func step(_ by: Int) {
        guard let position, siblings.indices.contains(position + by) else { return }
        let next = siblings[position + by]
        ifSettled { [weak self] in
            guard let self else { return }
            self.asText = false
            self.entry = next
            self.onShow?(next)
            self.load()
        }
    }

    func showNext() { step(1) }
    func showPrevious() { step(-1) }

    override func confirm() {
        if !question.isHidden { question.buttons.first?.press() }
    }

    override func cancel() {
        if !question.isHidden { return hideQuestion() }
        ifSettled { [weak self] in self?.close() }
    }

    override func close() {
        loading?.cancel()
        ticker?.invalidate()
        noticeTimer?.invalidate()
        film.player?.pause()
        film.player = nil
        super.close()
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (event.keyCode, flags) {
        case (123, []): step(-1)
        case (124, []): step(1)
        case (49, []) where showing != .media: cancel()
        default: super.keyDown(with: event)
        }
    }
}
