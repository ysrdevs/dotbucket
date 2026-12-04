import AppKit

/// Pictures made of dots, drawn once into bitmaps and handed to layers.
///
/// Nothing here is drawn per frame: motion comes from layers the render server moves, with these pictures as
/// their contents or their masks.
enum Dots {
    /// A bitmap of `size` points at `scale`, drawn by `body` with the origin at the top left.
    static func bitmap(size: CGSize, scale: CGFloat, _ body: (CGContext) -> Void) -> CGImage? {
        let width = max(Int((size.width * scale).rounded(.up)), 1)
        let height = max(Int((size.height * scale).rounded(.up)), 1)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        body(context)
        return context.makeImage()
    }

    /// One dot of a grid: a disc where there are pixels enough for one, a square pixel where there are not.
    static func dot(_ context: CGContext, x: CGFloat, y: CGFloat, diameter: CGFloat, scale: CGFloat) {
        let rect = CGRect(x: x, y: y, width: diameter, height: diameter)
        if diameter * scale < 2.5 { context.fill(rect) } else { context.fillEllipse(in: rect) }
    }

    /// How big a dot is for a pitch: three quarters of it, and a whole pixel at least.
    static func diameter(pitch: CGFloat, scale: CGFloat) -> CGFloat {
        max((pitch * 0.75 * scale).rounded(), 1) / scale
    }

    /// Words on a dot display: the lit dots in `lit`, and every other dot of the grid in `unlit` when given.
    /// The picture is `columns` dots wide, the text set from the left or centred.
    static func text(_ text: String, columns: Int, pitch: CGFloat, scale: CGFloat, lit: CGColor, unlit: CGColor?, centred: Bool = true) -> CGImage? {
        let size = CGSize(width: CGFloat(columns) * pitch, height: CGFloat(DotFont.height) * pitch)
        let diameter = diameter(pitch: pitch, scale: scale)
        let offset = (pitch - diameter) / 2
        let width = DotFont.columns(text)
        let start = centred ? max((columns - width) / 2, 0) : 0
        var on = Set<Int>()
        for (index, character) in text.enumerated() {
            let rows = DotFont.rows(character)
            for (row, bits) in rows.enumerated() {
                for column in 0..<DotFont.width where bits & (1 << (DotFont.width - 1 - column)) != 0 {
                    let x = start + index * (DotFont.width + 1) + column
                    if x < columns { on.insert(row * columns + x) }
                }
            }
        }
        return bitmap(size: size, scale: scale) { context in
            for row in 0..<DotFont.height {
                for column in 0..<columns {
                    let isOn = on.contains(row * columns + column)
                    guard isOn || unlit != nil else { continue }
                    context.setFillColor(isOn ? lit : unlit!)
                    dot(context, x: CGFloat(column) * pitch + offset, y: CGFloat(row) * pitch + offset, diameter: diameter, scale: scale)
                }
            }
        }
    }

    /// A field of dots filling `size`, every one in `color`. Used as a picture and as a mask.
    static func field(size: CGSize, pitch: CGFloat, scale: CGFloat, color: CGColor) -> CGImage? {
        let diameter = diameter(pitch: pitch, scale: scale)
        let layout = FieldLayout(size: size, pitch: pitch)
        return bitmap(size: size, scale: scale) { context in
            context.setFillColor(color)
            for row in 0..<layout.rows {
                for column in 0..<layout.columns {
                    let point = layout.origin(column: column, row: row, diameter: diameter)
                    dot(context, x: point.x, y: point.y, diameter: diameter, scale: scale)
                }
            }
        }
    }

    /// A picture set in the middle of a field: the rows of `glyph` ("#" lit) in `color`.
    static func glyph(_ glyph: [String], size: CGSize, pitch: CGFloat, scale: CGFloat, color: CGColor) -> CGImage? {
        let diameter = diameter(pitch: pitch, scale: scale)
        let layout = FieldLayout(size: size, pitch: pitch)
        let height = glyph.count
        let width = glyph.map(\.count).max() ?? 0
        let left = (layout.columns - width) / 2
        let top = (layout.rows - height) / 2
        return bitmap(size: size, scale: scale) { context in
            context.setFillColor(color)
            for (row, line) in glyph.enumerated() {
                for (column, character) in line.enumerated() where character == "#" {
                    let point = layout.origin(column: left + column, row: top + row, diameter: diameter)
                    dot(context, x: point.x, y: point.y, diameter: diameter, scale: scale)
                }
            }
        }
    }

    /// Where the dots of a field fall: as many whole columns and rows as fit, centred.
    struct FieldLayout {
        let columns: Int
        let rows: Int
        let pitch: CGFloat
        private let left: CGFloat
        private let top: CGFloat

        init(size: CGSize, pitch: CGFloat) {
            self.pitch = pitch
            columns = max(Int(size.width / pitch), 1)
            rows = max(Int(size.height / pitch), 1)
            left = ((size.width - CGFloat(columns) * pitch) / 2).rounded()
            top = ((size.height - CGFloat(rows) * pitch) / 2).rounded()
        }

        func origin(column: Int, row: Int, diameter: CGFloat) -> CGPoint {
            let offset = (pitch - diameter) / 2
            return CGPoint(x: left + CGFloat(column) * pitch + offset, y: top + CGFloat(row) * pitch + offset)
        }
    }

    /// The arrow of an empty shelf: down, into a tray.
    static let dropGlyph = [
        "....##....",
        "....##....",
        "....##....",
        "....##....",
        ".########.",
        "..######..",
        "...####...",
        "....##....",
        "..........",
        "#........#",
        "#........#",
        "##########",
    ]
}

/// A small dot display on a layer: a row of dots with words lit in it.
final class DotDisplayLayer: CALayer {
    private(set) var text = ""
    private var key = ""
    var columns = 53 { didSet { redraw() } }
    var pitch = Look.displayPitch { didSet { redraw() } }
    var lit = Look.accent { didSet { redraw() } }
    var unlit: RGB? = RGB(0xFFFFFF) { didSet { redraw() } }
    var unlitAlpha = 0.07
    var centred = true

    override init() {
        super.init()
        contentsGravity = .resize
        magnificationFilter = .nearest
        actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    var size: CGSize { CGSize(width: CGFloat(columns) * pitch, height: CGFloat(DotFont.height) * pitch) }

    func set(_ text: String) {
        self.text = text
        redraw()
    }

    func redraw() {
        let scale = max(contentsScale, 1)
        let next = "\(text)|\(columns)|\(pitch)|\(scale)|\(lit)|\(String(describing: unlit))"
        guard next != key else { return }
        key = next
        contents = Dots.text(text.uppercased(), columns: columns, pitch: pitch, scale: scale, lit: lit.cg(), unlit: unlit?.cg(unlitAlpha), centred: centred)
    }
}

extension NSImage {
    /// The picture as a bitmap at `scale`, drawn at its own size (or at `size` when given).
    func bitmap(scale: CGFloat, size: CGSize? = nil) -> CGImage? {
        let size = size ?? self.size
        guard size.width > 0, size.height > 0 else { return nil }
        return Dots.bitmap(size: size, scale: scale) { context in
            let graphics = NSGraphicsContext(cgContext: context, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            self.draw(in: CGRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// A symbol in one colour, as a picture ready for a layer.
    static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor, scale: CGFloat) -> CGImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight).applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)?.bitmap(scale: scale)
    }
}
