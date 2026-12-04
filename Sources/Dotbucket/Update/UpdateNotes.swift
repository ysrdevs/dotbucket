import AppKit

/// Release notes as they are written on GitHub, made readable: the simple Markdown of headings, lists, bold,
/// code and links, set in the app's own type. Anything else is shown as the plain text it is.
enum UpdateNotes {
    enum Block: Equatable {
        case heading(Int, String)
        case paragraph(String)
        /// `marker` is nil for a bullet, "1." for a numbered entry, "✓" or "○" for a task.
        case entry(level: Int, marker: String?, text: String)
        case code(String)
        case quote(String)
        case rule
    }

    // MARK: Reading

    static func blocks(_ markdown: String) -> [Block] {
        var text = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // Comments are for whoever edits the release, not for whoever reads it.
        while let open = text.range(of: "<!--") {
            let close = text.range(of: "-->", range: open.upperBound..<text.endIndex)
            text.removeSubrange(open.lowerBound..<(close?.upperBound ?? text.endIndex))
        }
        var blocks: [Block] = []
        var paragraph: [String] = []
        // True while lines can still belong to the block before them: no empty line has come between.
        var open = false
        // How far in the entries of the list being read start, outermost first: an entry further in than the
        // one before it is one level deeper, however many spaces the writer used for that.
        var indents: [Int] = []

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
        }

        let lines = text.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            index += 1

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                var code: [String] = []
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                let indent = code.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
                blocks.append(.code(code.map { String($0.dropFirst(min(indent, $0.count))) }.joined(separator: "\n")))
                open = false
                indents = []
                continue
            }
            if trimmed.isEmpty {
                flush()
                open = false
                continue
            }
            if let (level, title) = heading(trimmed) {
                flush()
                blocks.append(.heading(level, title))
                open = false
                indents = []
                continue
            }
            let bare = trimmed.replacingOccurrences(of: " ", with: "")
            if bare.count >= 3, let first = bare.first, "-*_".contains(first), bare.allSatisfy({ $0 == first }) {
                flush()
                blocks.append(.rule)
                open = false
                indents = []
                continue
            }
            if let (marker, rest) = entry(trimmed) {
                flush()
                let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                while let last = indents.last, last >= indent { indents.removeLast() }
                blocks.append(.entry(level: min(indents.count, 3), marker: marker, text: rest))
                indents.append(indent)
                open = true
                continue
            }
            if trimmed.hasPrefix(">") {
                flush()
                let words = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if open, case .quote(let before)? = blocks.last {
                    blocks[blocks.count - 1] = .quote(before + " " + words)
                } else {
                    blocks.append(.quote(words))
                }
                open = true
                indents = []
                continue
            }
            // A line of words: more of the entry above it, or of a paragraph.
            if open, paragraph.isEmpty, case .entry(let level, let marker, let before)? = blocks.last {
                blocks[blocks.count - 1] = .entry(level: level, marker: marker, text: before + " " + trimmed)
            } else {
                paragraph.append(trimmed)
                open = true
                indents = []
            }
        }
        flush()
        return blocks
    }

    private static func heading(_ line: String) -> (Int, String)? {
        let marks = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(marks) else { return nil }
        let rest = line.dropFirst(marks)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var title = rest.trimmingCharacters(in: .whitespaces)
        while title.hasSuffix("#") { title.removeLast() }
        return (marks, title.trimmingCharacters(in: .whitespaces))
    }

    private static func entry(_ line: String) -> (String?, String)? {
        if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " {
            let rest = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            for (box, marker) in [("[ ]", "○"), ("[x]", "✓"), ("[X]", "✓")] where rest.hasPrefix(box + " ") {
                return (marker, rest.dropFirst(4).trimmingCharacters(in: .whitespaces))
            }
            return (nil, rest)
        }
        let digits = line.prefix(while: { $0.isASCII && $0.isNumber })
        let after = line.dropFirst(digits.count)
        if (1...3).contains(digits.count), let mark = after.first, mark == "." || mark == ")", after.dropFirst().first == " " {
            return ("\(digits).", after.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    // MARK: Setting in type

    static let codeBlock = NSAttributedString.Key("dotbucket.codeBlock")
    static let quoteBar = NSAttributedString.Key("dotbucket.quoteBar")
    static let ruleLine = NSAttributedString.Key("dotbucket.ruleLine")

    static let size: CGFloat = 13
    static var body: RGB { Look.label.mixed(with: Look.secondary, 0.28) }

    private struct Run {
        var bold = false
        var italic = false
        var struck = false
    }

    static func render(_ markdown: String, accent: RGB = Look.accent) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let all = blocks(markdown)
        var previous: Block?
        for (index, block) in all.enumerated() {
            let piece = NSMutableAttributedString()
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 2.5
            style.lineBreakMode = .byWordWrapping
            let before: CGFloat
            switch block {
            case .heading(let level, let title):
                let font: NSFont = level <= 1 ? Look.font(15.5, .semibold) : level == 2 ? Look.font(13.5, .semibold) : Look.font(11, .semibold)
                let words = level >= 3 ? title.uppercased() : title
                piece.append(inline(words, font: font, color: level >= 3 ? Look.secondary : Look.text, accent: accent))
                if level >= 3 { piece.addAttribute(.kern, value: 0.7, range: NSRange(location: 0, length: piece.length)) }
                before = level >= 3 ? 16 : 18
            case .paragraph(let text):
                piece.append(inline(text, font: Look.font(size), color: body, accent: accent))
                if case .heading? = previous { before = 7 } else { before = 10 }
            case .entry(let level, let marker, let text):
                let left = CGFloat(level) * 16 + 2
                let hang: CGFloat = marker.map { $0.count > 1 ? 22 : 16 } ?? 14
                style.firstLineHeadIndent = left
                style.headIndent = left + hang
                style.tabStops = [NSTextTab(textAlignment: .left, location: left + hang)]
                style.defaultTabInterval = hang
                let bullet = marker ?? "•"
                let ink = marker.map { $0.count > 1 ? Look.secondary : accent } ?? accent
                var attributes: [NSAttributedString.Key: Any] = [.font: marker == nil ? Look.font(size, .heavy) : NSFont.monospacedDigitSystemFont(ofSize: size - 0.5, weight: .medium), .foregroundColor: ink.ns()]
                if marker == nil { attributes[.baselineOffset] = -0.5 }
                piece.append(NSAttributedString(string: bullet + "\t", attributes: attributes))
                piece.append(inline(text, font: Look.font(size), color: body, accent: accent))
                switch previous {
                case .entry?: before = 5
                case .heading?: before = 8
                default: before = 9
                }
            case .code(let text):
                style.firstLineHeadIndent = 11
                style.headIndent = 11
                style.tailIndent = -11
                style.lineSpacing = 3
                style.lineBreakMode = .byCharWrapping
                // One paragraph however many lines, so the box behind it is one box.
                piece.append(NSAttributedString(string: text.replacingOccurrences(of: "\n", with: "\u{2028}"), attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular), .foregroundColor: Look.label.ns(), codeBlock: true,
                ]))
                before = 17
            case .quote(let text):
                style.firstLineHeadIndent = 13
                style.headIndent = 13
                piece.append(inline(text, font: Look.font(size), color: Look.secondary, accent: accent))
                piece.addAttribute(quoteBar, value: true, range: NSRange(location: 0, length: piece.length))
                before = 10
            case .rule:
                piece.append(NSAttributedString(string: "\u{00A0}", attributes: [.font: Look.font(4), ruleLine: true]))
                before = 12
            }
            var gap = index == 0 ? 0 : before
            // The box of a code block reaches past its lines, so what follows keeps clear of it.
            if case .code? = previous { gap += 8 }
            style.paragraphSpacingBefore = gap
            piece.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: piece.length))
            if index < all.count - 1 { piece.append(NSAttributedString(string: "\n", attributes: [.font: Look.font(size), .paragraphStyle: style])) }
            result.append(piece)
            previous = block
        }
        return result
    }

    /// The words of one block with their bold, italic, code and links.
    static func inline(_ text: String, font: NSFont, color: RGB, accent: RGB) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let characters = Array(text)
        let count = characters.count
        var run = Run()
        var buffer = ""

        func attributes(_ run: Run) -> [NSAttributedString.Key: Any] {
            var used = font
            if run.bold { used = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold) }
            if run.italic { used = NSFontManager.shared.convert(used, toHaveTrait: .italicFontMask) }
            var result: [NSAttributedString.Key: Any] = [.font: used, .foregroundColor: (run.bold ? Look.text : color).ns()]
            if run.struck {
                result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                result[.foregroundColor] = Look.secondary.ns()
            }
            return result
        }
        func flush() {
            if !buffer.isEmpty { out.append(NSAttributedString(string: buffer, attributes: attributes(run))) }
            buffer = ""
        }
        func find(_ needle: [Character], from start: Int) -> Int? {
            guard !needle.isEmpty, start <= count - needle.count else { return nil }
            var at = start
            while at <= count - needle.count {
                if Array(characters[at..<(at + needle.count)]) == needle { return at }
                at += 1
            }
            return nil
        }
        func link(_ words: String, to address: String) {
            flush()
            var used = attributes(run)
            if let url = URL(string: address), url.scheme == "https" {
                used[.link] = url
                used[.foregroundColor] = accent.ns()
            }
            out.append(NSAttributedString(string: words, attributes: used))
        }

        var index = 0
        while index < count {
            let character = characters[index]
            let next: Character? = index + 1 < count ? characters[index + 1] : nil
            let before: Character? = index > 0 ? characters[index - 1] : nil

            if character == "\\", let next, next.isPunctuation || next.isSymbol {
                buffer.append(next)
                index += 2
                continue
            }
            if character == "`" {
                let ticks = characters[index...].prefix(while: { $0 == "`" }).count
                if let close = find(Array(repeating: "`", count: ticks), from: index + ticks) {
                    flush()
                    let code = String(characters[(index + ticks)..<close]).trimmingCharacters(in: .whitespaces)
                    // Thin spaces either side keep the rounded back of the code off its neighbours.
                    out.append(NSAttributedString(string: "\u{200A}", attributes: attributes(run)))
                    out.append(NSAttributedString(string: code, attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: font.pointSize - 1.5, weight: .medium), .foregroundColor: Look.text.ns(), .backgroundColor: Look.buttonHover.ns(),
                    ]))
                    out.append(NSAttributedString(string: "\u{200A}", attributes: attributes(run)))
                    index = close + ticks
                    continue
                }
            }
            if character == "*" || character == "_" {
                let length = characters[index...].prefix(while: { $0 == character }).count
                let after: Character? = index + length < count ? characters[index + length] : nil
                var opens = after.map { !$0.isWhitespace } ?? false
                var closes = before.map { !$0.isWhitespace } ?? false
                // An underscore inside a word is part of the word: snake_case stays as it is.
                if character == "_" {
                    if let before, before.isLetter || before.isNumber { opens = false }
                    if let after, after.isLetter || after.isNumber { closes = false }
                }
                let wantsBold = length >= 2, wantsItalic = length == 1 || length == 3
                let marks = Array(repeating: character, count: min(length, 3))
                let closing = (!wantsBold || run.bold) && (!wantsItalic || run.italic)
                if closing, closes {
                    flush()
                    if wantsBold { run.bold = false }
                    if wantsItalic { run.italic = false }
                    index += marks.count
                    continue
                }
                if !closing, opens, find(marks, from: index + marks.count) != nil {
                    flush()
                    if wantsBold { run.bold = true }
                    if wantsItalic { run.italic = true }
                    index += marks.count
                    continue
                }
                buffer.append(contentsOf: marks)
                index += marks.count
                continue
            }
            if character == "~", next == "~", run.struck || find(["~", "~"], from: index + 2) != nil {
                flush()
                run.struck.toggle()
                index += 2
                continue
            }
            // A picture has no place here: its description stands in for it.
            let picture = character == "!" && next == "["
            if character == "[" || picture {
                let start = index + (picture ? 2 : 1)
                if let close = find(["]", "("], from: start), let end = find([")"], from: close + 2) {
                    let words = String(characters[start..<close])
                    guard !words.contains("[") else {
                        buffer.append(character)
                        index += 1
                        continue
                    }
                    let address = String(characters[(close + 2)..<end]).split(separator: " ").first.map(String.init) ?? ""
                    if picture {
                        buffer.append(words)
                    } else {
                        link(words.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: ""), to: address)
                    }
                    index = end + 1
                    continue
                }
            }
            if character == "h", before.map({ !$0.isLetter && !$0.isNumber }) ?? true, String(characters[index..<min(index + 8, count)]) == "https://" {
                var end = index
                while end < count, !characters[end].isWhitespace, characters[end] != "<", characters[end] != ">" { end += 1 }
                while end > index + 8, ".,;:!?)]'\"".contains(characters[end - 1]) { end -= 1 }
                let address = String(characters[index..<end])
                link(address, to: address)
                index = end
                continue
            }
            if character == "<", let close = find([">"], from: index + 1), close - index <= 80 {
                let tag = String(characters[(index + 1)..<close]).lowercased()
                let name = tag.drop(while: { $0 == "/" }).prefix(while: { $0.isLetter || $0.isNumber })
                if tag.hasPrefix("https://") {
                    let address = String(characters[(index + 1)..<close])
                    link(address, to: address)
                    index = close + 1
                    continue
                }
                if !name.isEmpty, name.first?.isLetter == true {
                    // A tag of a web page: a line break is kept, the rest is dropped.
                    if name == "br" { buffer.append("\u{2028}") }
                    index = close + 1
                    continue
                }
            }
            buffer.append(character)
            index += 1
        }
        flush()
        return out
    }
}

/// Lays out release notes and draws what plain attributes cannot: the rounded back of a piece of code, the box
/// of a code block, the bar beside a quotation and the line of a rule.
final class UpdateNotesLayout: NSLayoutManager {
    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>, count rectCount: Int, forCharacterRange charRange: NSRange, color: NSColor) {
        // The only backgrounds in release notes are pieces of code.
        color.setFill()
        for index in 0..<rectCount {
            let rect = rectArray[index].insetBy(dx: -3, dy: 0.5)
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, let container = textContainers.first {
            let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            let width = container.size.width
            for (key, draw) in [(UpdateNotes.codeBlock, drawCodeBox), (UpdateNotes.quoteBar, drawQuoteBar), (UpdateNotes.ruleLine, drawRule)] {
                storage.enumerateAttribute(key, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    guard value != nil, NSIntersectionRange(range, shown).length > 0 else { return }
                    // The lines themselves, without the space kept clear above the paragraph.
                    var rect = CGRect.null
                    self.enumerateLineFragments(forGlyphRange: self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { _, used, _, _, _ in
                        rect = rect.union(used)
                    }
                    guard !rect.isNull else { return }
                    rect.origin.x = origin.x
                    rect.origin.y += origin.y
                    rect.size.width = width
                    draw(rect)
                }
            }
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    private var drawCodeBox: (CGRect) -> Void {
        { rect in
            Look.card.mixed(with: .white, 0.03).ns().setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 0, dy: -8), xRadius: 7, yRadius: 7).fill()
        }
    }

    private var drawQuoteBar: (CGRect) -> Void {
        { rect in
            RGB.white.ns(0.16).setFill()
            NSBezierPath(roundedRect: CGRect(x: rect.minX + 1, y: rect.minY + 1, width: 2.5, height: rect.height - 2), xRadius: 1.25, yRadius: 1.25).fill()
        }
    }

    private var drawRule: (CGRect) -> Void {
        { rect in
            RGB.white.ns(0.09).setFill()
            CGRect(x: rect.minX, y: rect.midY.rounded() - 0.5, width: rect.width, height: 1).fill()
        }
    }
}
