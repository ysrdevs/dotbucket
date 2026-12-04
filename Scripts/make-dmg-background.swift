// Draws the install window's background for the DMG, in the app's dot look.
// Usage: swift Scripts/make-dmg-background.swift <output folder> [--name <app name>] [--version 1.0] [--preview <the .app>]
// Writes background.png and background@2x.png (package.sh joins them into one TIFF).
// With --preview it also writes preview-light.png, preview-dark.png and preview.png (the two, one above the
// other): the background with both icons and their labels roughly where Finder puts them, to check that the
// labels read in either appearance.
//
// What is on it, top to bottom: the name with a small card beside it showing the pail, a dot display as long as
// the window naming the four kinds of place the app opens, the tray the two icons sit in with a run of dots
// lighting up towards Applications as the arrow, and what to do first in three plain steps underneath.
import AppKit

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("usage: make-dmg-background.swift <output folder> [--name <app name>] [--version <version>] [--preview <app>]")
    exit(1)
}
let output = URL(fileURLWithPath: arguments[1])
try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
func option(_ name: String) -> String? {
    arguments.firstIndex(of: name).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
}
let version = option("--version")
/// What the app is called. package.sh passes the name from the Info.plist.
let appName = option("--name") ?? "Dotbucket"

// Keep these in step with the Finder layout in package.sh.
let size = CGSize(width: 640, height: 460)
let appCenter = CGPoint(x: 178, y: 264)
let applicationsCenter = CGPoint(x: 462, y: 264)
let iconSize: CGFloat = 112

/// The app's default dot colour, the deeper blue its glow falls off into, the pale middle of a dot burning hot,
/// the violet at the foot of the icon's pail and the green of the dot dropping into it.
let blue: UInt32 = 0x4C9BFF
let deep: UInt32 = 0x2F6BFF
let hot: UInt32 = 0xDCEBFF
let violet: UInt32 = 0x6B57FA
let green: UInt32 = 0x3DDC84

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func mix(_ a: UInt32, _ b: UInt32, _ t: CGFloat) -> CGColor {
    func part(_ hex: UInt32, _ shift: UInt32) -> CGFloat { CGFloat((hex >> shift) & 0xFF) / 255 }
    func blend(_ shift: UInt32) -> CGFloat { part(a, shift) + (part(b, shift) - part(a, shift)) * t }
    return CGColor(srgbRed: blend(16), green: blend(8), blue: blend(0), alpha: 1)
}

func font(_ points: CGFloat, _ weight: NSFont.Weight) -> NSFont { NSFont.systemFont(ofSize: points, weight: weight) }
func digits(_ points: CGFloat, _ weight: NSFont.Weight) -> NSFont { NSFont.monospacedDigitSystemFont(ofSize: points, weight: weight) }

@discardableResult
func drawText(_ string: String, at point: CGPoint, font: NSFont, color: CGColor, kern: CGFloat = -0.2, centered: Bool = false, trailing: Bool = false, in ctx: CGContext) -> CGFloat {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(cgColor: color) ?? .white, .kern: kern]
    let text = NSAttributedString(string: string, attributes: attributes)
    let bounds = text.size()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    let x = centered ? point.x - bounds.width / 2 : (trailing ? point.x - bounds.width : point.x)
    text.draw(at: CGPoint(x: x, y: point.y))
    NSGraphicsContext.restoreGraphicsState()
    return bounds.width
}

/// Top-left coordinates in points, whatever the pixel scale.
func render(scale: CGFloat, _ draw: (CGContext) -> Void) -> CGImage {
    let w = Int(size.width * scale), h = Int(size.height * scale)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: scale, y: -scale)
    draw(ctx)
    return ctx.makeImage()!
}

func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// One round dot, centred.
func dot(_ ctx: CGContext, x: CGFloat, y: CGFloat, diameter: CGFloat) {
    ctx.fillEllipse(in: CGRect(x: x - diameter / 2, y: y - diameter / 2, width: diameter, height: diameter))
}

/// A field of faint dots over a rect, as every surface in the app has.
func dotField(_ ctx: CGContext, in rect: CGRect, pitch: CGFloat, diameter: CGFloat, color fill: CGColor) {
    ctx.setFillColor(fill)
    let columns = Int(rect.width / pitch), rows = Int(rect.height / pitch)
    let left = rect.minX + (rect.width - CGFloat(columns) * pitch) / 2, top = rect.minY + (rect.height - CGFloat(rows) * pitch) / 2
    for row in 0..<rows {
        for column in 0..<columns {
            dot(ctx, x: left + (CGFloat(column) + 0.5) * pitch, y: top + (CGFloat(row) + 0.5) * pitch, diameter: diameter)
        }
    }
}

// MARK: Dot displays

/// The letters of the app's displays, five dots wide and seven tall: the ones this picture uses.
let glyphs: [Character: [String]] = [
    "3": ["####.", "....#", "....#", ".###.", "....#", "....#", "####."],
    "A": [".###.", "#...#", "#...#", "#####", "#...#", "#...#", "#...#"],
    "B": ["####.", "#...#", "#...#", "####.", "#...#", "#...#", "####."],
    "C": [".###.", "#...#", "#....", "#....", "#....", "#...#", ".###."],
    "D": ["####.", "#...#", "#...#", "#...#", "#...#", "#...#", "####."],
    "E": ["#####", "#....", "#....", "####.", "#....", "#....", "#####"],
    "F": ["#####", "#....", "#....", "####.", "#....", "#....", "#...."],
    "G": [".###.", "#...#", "#....", "#.###", "#...#", "#...#", ".###."],
    "H": ["#...#", "#...#", "#...#", "#####", "#...#", "#...#", "#...#"],
    "K": ["#...#", "#..#.", "#.#..", "##...", "#.#..", "#..#.", "#...#"],
    "N": ["#...#", "##..#", "#.#.#", "#..##", "#...#", "#...#", "#...#"],
    "O": [".###.", "#...#", "#...#", "#...#", "#...#", "#...#", ".###."],
    "P": ["####.", "#...#", "#...#", "####.", "#....", "#....", "#...."],
    "R": ["####.", "#...#", "#...#", "####.", "#.#..", "#..#.", "#...#"],
    "S": [".####", "#....", "#....", ".###.", "....#", "....#", "####."],
    "T": ["#####", "..#..", "..#..", "..#..", "..#..", "..#..", "..#.."],
    "U": ["#...#", "#...#", "#...#", "#...#", "#...#", "#...#", ".###."],
    "V": ["#...#", "#...#", "#...#", "#...#", "#...#", ".#.#.", "..#.."],
    "W": ["#...#", "#...#", "#...#", "#.#.#", "#.#.#", "##.##", "#...#"],
    "Y": ["#...#", "#...#", ".#.#.", "..#..", "..#..", "..#..", "..#.."],
]

/// Which dots of a display `columns` wide and seven tall are lit for `text`, centred.
func litDots(_ text: String, columns: Int) -> Set<Int> {
    let width = max(text.count * 6 - 1, 0)
    let start = max((columns - width) / 2, 0)
    var lit = Set<Int>()
    for (index, character) in text.enumerated() {
        guard let rows = glyphs[character] else { continue }
        for (row, line) in rows.enumerated() {
            for (column, mark) in line.enumerated() where mark == "#" {
                let x = start + index * 6 + column
                if x < columns { lit.insert(row * columns + x) }
            }
        }
    }
    return lit
}

/// A grid of dots with some of them lit: a glow under the lit ones first, then every dot.
func drawDots(_ ctx: CGContext, origin: CGPoint, columns: Int, rows: Int, pitch: CGFloat, diameter: CGFloat, unlit: CGColor?, glow: CGFloat, level: (Int, Int) -> CGFloat) {
    func center(_ column: Int, _ row: Int) -> CGPoint {
        CGPoint(x: origin.x + (CGFloat(column) + 0.5) * pitch, y: origin.y + (CGFloat(row) + 0.5) * pitch)
    }
    ctx.saveGState()
    for row in 0..<rows {
        for column in 0..<columns {
            let value = level(column, row)
            guard value > 0 else { continue }
            ctx.setShadow(offset: .zero, blur: glow, color: color(deep, 0.85 * value))
            ctx.setFillColor(color(blue, 0.6 * value))
            dot(ctx, x: center(column, row).x, y: center(column, row).y, diameter: diameter)
        }
    }
    ctx.restoreGState()
    for row in 0..<rows {
        for column in 0..<columns {
            let value = level(column, row)
            let place = center(column, row)
            if value > 0 {
                // Dim dots are a deep blue, bright ones the app's blue, the brightest pale in the middle.
                ctx.setFillColor(mix(0x1C3A6B, blue, min(value * 1.15, 1)))
                dot(ctx, x: place.x, y: place.y, diameter: diameter)
                if value > 0.9 {
                    ctx.setFillColor(color(hot, 0.85))
                    dot(ctx, x: place.x, y: place.y, diameter: diameter * 0.5)
                }
            } else if let unlit {
                ctx.setFillColor(unlit)
                dot(ctx, x: place.x, y: place.y, diameter: diameter * 0.82)
            }
        }
    }
}

/// The long display under the name: the four kinds of place the app opens.
func drawMarquee(_ ctx: CGContext, in bar: CGRect) {
    let pitch: CGFloat = 3
    let columns = Int(bar.width / pitch) - 2, rows = 9
    let origin = CGPoint(x: bar.minX + (bar.width - CGFloat(columns) * pitch) / 2, y: bar.minY + (bar.height - CGFloat(rows) * pitch) / 2)
    // A glow under the bar, strongest under the words.
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 18, color: color(deep, 0.40))
    ctx.setFillColor(color(deep, 0.25))
    ctx.fill(CGRect(x: bar.minX + 30, y: bar.maxY - 6, width: bar.width - 60, height: 4))
    ctx.restoreGState()
    ctx.addPath(rounded(bar, 9))
    ctx.setFillColor(color(0x0E0F10))
    ctx.fillPath()

    // The words, spread evenly, with one lit dot between each two.
    let words = ["S3", "SFTP", "FTP", "WEBDAV"]
    let widths = words.map { $0.count * 6 - 1 }
    let margin = 9
    let gap = (columns - margin * 2 - widths.reduce(0, +)) / (words.count - 1)
    var lit = Set<Int>(), dim = Set<Int>()
    var x = margin + (columns - margin * 2 - widths.reduce(0, +) - gap * (words.count - 1)) / 2
    for (index, word) in words.enumerated() {
        for place in litDots(word, columns: widths[index]) {
            lit.insert((place / widths[index] + 1) * columns + x + place % widths[index])
        }
        x += widths[index]
        if index < words.count - 1 {
            for step in [-2, 0, 2] { dim.insert(4 * columns + x + gap / 2 + step) }
            x += gap
        }
    }
    drawDots(ctx, origin: origin, columns: columns, rows: rows, pitch: pitch, diameter: 2.2, unlit: color(0xFFFFFF, 0.075), glow: 5) { column, row in
        let place = row * columns + column
        return lit.contains(place) ? 1 : (dim.contains(place) ? 0.42 : 0)
    }
    ctx.addPath(rounded(bar.insetBy(dx: 0.5, dy: 0.5), 8.5))
    ctx.setStrokeColor(color(0xFFFFFF, 0.10))
    ctx.setLineWidth(1)
    ctx.strokePath()
}

/// A small card, as the app's sidebar shows a place that is open: a display saying so, and the pail from the
/// icon with a green dot dropping in.
func drawPail(_ ctx: CGContext, trailing: CGFloat, y: CGFloat) {
    let pitch: CGFloat = 2
    let columns = 53
    let card = CGRect(x: trailing - CGFloat(columns) * pitch - 16, y: y, width: CGFloat(columns) * pitch + 16, height: 66)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 5), blur: 14, color: color(0x000000, 0.55))
    ctx.addPath(rounded(card, 11))
    ctx.setFillColor(color(0x1B1C1F))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(rounded(card.insetBy(dx: 0.5, dy: 0.5), 10.5))
    ctx.setStrokeColor(color(0xFFFFFF, 0.11))
    ctx.setLineWidth(1)
    ctx.strokePath()

    let lit = litDots("CONNECTED", columns: columns)
    drawDots(ctx, origin: CGPoint(x: card.minX + 8, y: card.minY + 8), columns: columns, rows: 7, pitch: pitch, diameter: 1.5, unlit: color(0xFFFFFF, 0.08), glow: 3) { column, row in
        lit.contains(row * columns + column) ? 1 : 0
    }

    let field = CGRect(x: card.minX + 7, y: card.minY + 28, width: card.width - 14, height: 31)
    ctx.addPath(rounded(field, 6))
    ctx.setFillColor(color(0x101113))
    ctx.fillPath()
    // The icon's pail: h is the handle, o the dot on its way in, R the rim, B the body.
    let glyph = [
        "....hhhhh....",
        "..hh.....hh..",
        ".h....o....h.",
        "RRRRRRRRRRRRR",
        ".BBBBBBBBBBB.",
        ".BBBBBBBBBBB.",
        ".BBBBBBBBBBB.",
        "..BBBBBBBBB..",
        "..BBBBBBBBB..",
    ].map { Array($0) }
    let fieldPitch: CGFloat = 3
    let fieldColumns = Int(field.width / fieldPitch), fieldRows = Int(field.height / fieldPitch)
    let left = (fieldColumns - glyph[0].count) / 2, top = (fieldRows - glyph.count + 1) / 2
    let origin = CGPoint(x: field.minX + (field.width - CGFloat(fieldColumns) * fieldPitch) / 2, y: field.minY + (field.height - CGFloat(fieldRows) * fieldPitch) / 2)
    func mark(_ column: Int, _ row: Int) -> Character {
        let x = column - left, y = row - top
        guard y >= 0, y < glyph.count, x >= 0, x < glyph[0].count else { return "." }
        return glyph[y][x]
    }
    drawDots(ctx, origin: origin, columns: fieldColumns, rows: fieldRows, pitch: fieldPitch, diameter: 2.2, unlit: color(0xFFFFFF, 0.06), glow: 3) { column, row in
        switch mark(column, row) {
        case "R": return 1
        case "B": return 0.78 - CGFloat(row - top - 4) * 0.09
        case "h": return 0.42
        default: return 0
        }
    }
    // The dot dropping in is green, as on the icon.
    for row in 0..<fieldRows {
        for column in 0..<fieldColumns where mark(column, row) == "o" {
            let place = CGPoint(x: origin.x + (CGFloat(column) + 0.5) * fieldPitch, y: origin.y + (CGFloat(row) + 0.5) * fieldPitch)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 4, color: color(green, 0.9))
            ctx.setFillColor(color(green))
            dot(ctx, x: place.x, y: place.y, diameter: 2.4)
            ctx.restoreGState()
        }
    }
}

/// The arrow: a dark channel from one well to the other, with chevrons of dots that light up on the way to
/// Applications.
func drawChannel(_ ctx: CGContext, from start: CGFloat, to end: CGFloat, y: CGFloat) {
    let pitch: CGFloat = 4, rows = 7
    let chevrons = 5, stride = 6
    let columns = chevrons * stride
    let width = CGFloat(columns) * pitch + 8
    let channel = CGRect(x: (start + end) / 2 - width / 2, y: y - CGFloat(rows) * pitch / 2 - 5, width: width, height: CGFloat(rows) * pitch + 10)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 7, color: color(0x000000, 0.35))
    ctx.addPath(rounded(channel, 10))
    ctx.setFillColor(color(0x17181A))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(rounded(channel.insetBy(dx: 0.5, dy: 0.5), 9.5))
    ctx.setStrokeColor(color(0xFFFFFF, 0.13))
    ctx.setLineWidth(1)
    ctx.strokePath()
    let levels: [CGFloat] = [0.16, 0.34, 0.56, 0.80, 1]
    drawDots(ctx, origin: CGPoint(x: channel.minX + 4, y: channel.minY + 5), columns: columns, rows: rows, pitch: pitch, diameter: 3, unlit: color(0xFFFFFF, 0.07), glow: 6) { column, row in
        // Each chevron is a ">" four dots deep, its point on the middle row.
        let inside = column % stride - 1
        return inside == 3 - abs(row - 3) ? levels[column / stride] : 0
    }
}

// MARK: The whole picture

func drawBackground(_ ctx: CGContext) {
    // The window's colour, with the faint dot field every surface in the app has, a wash of the app's blue in
    // two corners and of the icon's violet in the third.
    ctx.setFillColor(color(0x141517))
    ctx.fill(CGRect(origin: .zero, size: size))
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    for (hex, alpha, center) in [(blue, CGFloat(0.17), CGPoint(x: 30, y: 0)), (violet, 0.15, CGPoint(x: size.width - 40, y: -20)), (deep, 0.14, CGPoint(x: size.width / 2, y: size.height + 60))] {
        if let gradient = CGGradient(colorsSpace: space, colors: [color(hex, alpha), color(hex, 0)] as CFArray, locations: [0, 1]) {
            ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: 310, options: [])
        }
    }
    dotField(ctx, in: CGRect(origin: .zero, size: size), pitch: 6, diameter: 1.5, color: color(0xFFFFFF, 0.05))

    let margin: CGFloat = 30

    // The name, the version beside it, and what the app is.
    let nameWidth = drawText(appName, at: CGPoint(x: margin, y: 22), font: font(25, .semibold), color: color(0xF2F3F5), kern: -0.6, in: ctx)
    if let version {
        let label = NSAttributedString(string: version, attributes: [.font: digits(11, .semibold)])
        let pill = CGRect(x: margin + nameWidth + 10, y: 31, width: label.size().width + 14, height: 18)
        ctx.addPath(rounded(pill, 9))
        ctx.setFillColor(color(blue, 0.18))
        ctx.fillPath()
        ctx.addPath(rounded(pill.insetBy(dx: 0.5, dy: 0.5), 8.5))
        ctx.setStrokeColor(color(blue, 0.45))
        ctx.setLineWidth(1)
        ctx.strokePath()
        drawText(version, at: CGPoint(x: pill.midX, y: pill.minY + 2.2), font: digits(11, .semibold), color: color(0xA9CCFF), kern: 0, centered: true, in: ctx)
    }
    drawText("A file browser for S3, SFTP, FTP and WebDAV.", at: CGPoint(x: margin + 1, y: 57), font: font(12.5, .regular), color: color(0x9A9CA1), in: ctx)
    drawPail(ctx, trailing: size.width - margin, y: 13)

    drawMarquee(ctx, in: CGRect(x: margin, y: 92, width: size.width - margin * 2, height: 31))

    // The tray. Finder draws icon labels black in Light appearance and white in Dark, whatever is behind them,
    // so the icons sit on a mid grey that both can be read on. Everything decorative stays clear of the labels.
    let tray = CGRect(x: margin - 2, y: 140, width: size.width - (margin - 2) * 2, height: 252)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 6), blur: 18, color: color(0x000000, 0.45))
    ctx.addPath(rounded(tray, 16))
    ctx.setFillColor(color(0x6C6E73))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(rounded(tray, 16))
    ctx.clip()
    // Light from above along the top edge, and the app's dots.
    if let sheen = CGGradient(colorsSpace: space, colors: [color(0xFFFFFF, 0.10), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: tray.minY), end: CGPoint(x: 0, y: tray.minY + 70), options: [])
    }
    dotField(ctx, in: tray, pitch: 6, diameter: 1.6, color: color(0x000000, 0.10))
    ctx.restoreGState()
    ctx.addPath(rounded(tray.insetBy(dx: 0.5, dy: 0.5), 15.5))
    ctx.setStrokeColor(color(0xFFFFFF, 0.14))
    ctx.setLineWidth(1)
    ctx.strokePath()

    // A well under each icon and its name: a plain one for the app, and one outlined in dots for where it
    // goes. The fill is kept light, because Finder's label sits on it in black or in white.
    let wellSide = iconSize + 36
    for (center, target) in [(appCenter, false), (applicationsCenter, true)] {
        let well = CGRect(x: center.x - wellSide / 2, y: center.y - iconSize / 2 - 16, width: wellSide, height: iconSize + 16 + 38)
        ctx.addPath(rounded(well, 30))
        ctx.setFillColor(color(0x000000, target ? 0.085 : 0.06))
        ctx.fillPath()
        if target {
            // Round dots walking round the rounded square.
            ctx.saveGState()
            ctx.addPath(rounded(well.insetBy(dx: 1.5, dy: 1.5), 28.5))
            ctx.setStrokeColor(color(0xFFFFFF, 0.50))
            ctx.setLineWidth(2.6)
            ctx.setLineCap(.round)
            ctx.setLineDash(phase: 0, lengths: [0.01, 5.6])
            ctx.strokePath()
            ctx.restoreGState()
        } else {
            ctx.addPath(rounded(well.insetBy(dx: 0.5, dy: 0.5), 29.5))
            ctx.setStrokeColor(color(0xFFFFFF, 0.10))
            ctx.setLineWidth(1)
            ctx.strokePath()
        }
    }

    drawText("DRAG TO INSTALL", at: CGPoint(x: tray.midX, y: tray.minY + 15), font: font(9.5, .semibold), color: color(0x17181A, 0.62), kern: 1.4, centered: true, in: ctx)
    drawChannel(ctx, from: appCenter.x + wellSide / 2, to: applicationsCenter.x - wellSide / 2, y: appCenter.y)

    // What to do with it once it is installed, in three steps.
    let legendY: CGFloat = 413
    let steps = ["Add a connection", "Open a bucket or a folder", "Look, edit, upload, download"]
    let widths = steps.map { NSAttributedString(string: $0, attributes: [.font: font(11, .medium), .kern: -0.1]).size().width + 13 }
    let gap = (size.width - margin * 2 - widths.reduce(0, +)) / CGFloat(steps.count - 1)
    var x = margin
    for (index, step) in steps.enumerated() {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 5, color: color(deep, 0.8))
        ctx.setFillColor(color(blue))
        dot(ctx, x: x + 3.5, y: legendY + 7, diameter: 7)
        ctx.restoreGState()
        drawText(step, at: CGPoint(x: x + 13, y: legendY), font: font(11, .medium), color: color(0xB4B6BB), kern: -0.1, in: ctx)
        x += widths[index] + gap
    }
    drawText("Keys stay in the Keychain · Free and open source", at: CGPoint(x: margin, y: legendY + 19), font: font(10.5, .regular), color: color(0x74767B), kern: 0, in: ctx)
    drawText("Apple silicon · macOS 14 or later", at: CGPoint(x: size.width - margin, y: legendY + 19), font: font(10.5, .regular), color: color(0x74767B), kern: 0, trailing: true, in: ctx)
}

func write(_ image: CGImage, _ name: String) {
    let rep = NSBitmapImageRep(cgImage: image)
    try? rep.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent(name))
}

write(render(scale: 1, drawBackground), "background.png")
write(render(scale: 2, drawBackground), "background@2x.png")
print("wrote background.png and background@2x.png to \(output.path)")

if let path = option("--preview") {
    let app = NSWorkspace.shared.icon(forFile: path)
    let folder = NSWorkspace.shared.icon(forFile: "/Applications")
    var both: [CGImage] = []
    for (name, label) in [("preview-light.png", NSColor.black), ("preview-dark.png", NSColor.white)] {
        let image = render(scale: 2) { ctx in
            drawBackground(ctx)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            for (icon, center) in [(app, appCenter), (folder, applicationsCenter)] {
                icon.draw(in: CGRect(x: center.x - iconSize / 2, y: center.y - iconSize / 2, width: iconSize, height: iconSize), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            NSGraphicsContext.restoreGraphicsState()
            drawText(appName, at: CGPoint(x: appCenter.x, y: appCenter.y + iconSize / 2 + 6), font: font(13, .regular), color: label.cgColor, centered: true, in: ctx)
            drawText("Applications", at: CGPoint(x: applicationsCenter.x, y: applicationsCenter.y + iconSize / 2 + 6), font: font(13, .regular), color: label.cgColor, centered: true, in: ctx)
        }
        write(image, name)
        both.append(image)
    }
    // The two, one above the other with a strip between, as one picture for the notes.
    let strip = 20
    let width = both[0].width, height = both[0].height * 2 + strip
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(color(0x12233A))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.draw(both[0], in: CGRect(x: 0, y: both[0].height + strip, width: width, height: both[0].height))
    ctx.draw(both[1], in: CGRect(x: 0, y: 0, width: width, height: both[1].height))
    write(ctx.makeImage()!, "preview.png")
    print("wrote preview-light.png, preview-dark.png and preview.png")
}
