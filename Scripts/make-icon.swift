// Draws the Dotbucket app icon: the dark squircle of its family, with a pail filled with lit dots, blue at the
// rim and violet at the foot, its handle up, and one green dot dropping into it.
//
// Usage: swift Scripts/make-icon.swift <out-dir> [--sheet <png>]
//   Writes <out-dir>/AppIcon.icns (16 to 512 points, each with its @2x, through an .iconset and iconutil) and
//   docs/icon.png (512 px) beside the Scripts folder. --sheet also writes the small sizes side by side.
//
// Every size is drawn at that size from the same code. The small ones are not the large one shrunk: below 64
// pixels the dots would blur into a smudge, so the pail is drawn there as one solid shape on whole pixels.
import AppKit

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("usage: make-icon.swift <out-dir>")
    exit(1)
}
let outDir = URL(fileURLWithPath: arguments[1])
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

let blue: UInt32 = 0x4C9BFF
let deep: UInt32 = 0x1E6BFF
let pale: UInt32 = 0xDCEBFF
let green: UInt32 = 0x4DE68C
let space = CGColorSpace(name: CGColorSpace.sRGB)!

/// The pail, a dot to a mark: `h` its handle, `R` its rim, `B` its body, `o` the dot on its way in, `t` the
/// trail it leaves.
let glyph = [
    "....hhhhh....",
    "..hh..t..hh..",
    ".h....o....h.",
    ".h.........h.",
    "RRRRRRRRRRRRR",
    ".BBBBBBBBBBB.",
    ".BBBBBBBBBBB.",
    ".BBBBBBBBBBB.",
    ".BBBBBBBBBBB.",
    "..BBBBBBBBB..",
    "..BBBBBBBBB..",
    "..BBBBBBBBB..",
]

/// The colour of the body on its way down: sky blue under the rim, violet at the foot.
func body(_ t: CGFloat) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
    let stops: [(CGFloat, CGFloat, CGFloat)] = [(0.36, 0.70, 1.0), (0.24, 0.48, 1.0), (0.42, 0.34, 0.98)]
    let x = min(max(t, 0), 1) * 2
    let a = stops[min(Int(x), 1)], b = stops[min(Int(x), 1) + 1]
    let f = x - CGFloat(min(Int(x), 1))
    return (a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f)
}

func color(_ c: (red: CGFloat, green: CGFloat, blue: CGFloat), _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: alpha)
}

func draw(side: CGFloat) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(side), height: Int(side), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // macOS icons leave about a tenth of the canvas free on every side: 824 of 1024.
    let inset = max((side * 0.098).rounded(.down), 1)
    let rect = CGRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)
    let w = rect.width
    let radius = w * 0.225
    let squircle = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // The soft shadow every macOS icon stands on.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -side * 0.012), blur: side * 0.035, color: rgb(0x000000, 0.35))
    ctx.addPath(squircle)
    ctx.setFillColor(rgb(0x171A24))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    // The family's slate, lit from the top left, with a pool of blue where the bucket stands.
    let slate = CGGradient(colorsSpace: space, colors: [rgb(0x303850), rgb(0x131724)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(slate, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
    let sheen = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.10), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    let top = CGPoint(x: rect.midX, y: rect.maxY)
    ctx.drawRadialGradient(sheen, startCenter: top, startRadius: 0, endCenter: top, endRadius: w * 0.9, options: [])
    let pool = CGGradient(colorsSpace: space, colors: [rgb(deep, 0.30), rgb(deep, 0.10), rgb(deep, 0)] as CFArray, locations: [0, 0.5, 1])!
    let middle = CGPoint(x: rect.midX, y: rect.midY - w * 0.04)
    ctx.drawRadialGradient(pool, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: w * 0.55, options: [])

    let columns = CGFloat(glyph[0].count), rows = CGFloat(glyph.count)
    if side >= 64 {
        // Dots: a faint field of them across the squircle, and the pail lit among them.
        let pitch = (w * 0.0585).rounded()
        let dot = pitch * 0.70
        let originX = (rect.midX - columns * pitch / 2).rounded()
        let originY = (rect.midY + rows * pitch / 2 + w * 0.012).rounded()
        func place(_ column: Int, _ row: Int) -> CGRect {
            CGRect(x: originX + CGFloat(column) * pitch + (pitch - dot) / 2, y: originY - CGFloat(row + 1) * pitch + (pitch - dot) / 2, width: dot, height: dot)
        }
        ctx.setFillColor(rgb(0xFFFFFF, 0.045))
        for row in -4..<Int(rows) + 4 {
            for column in -4..<Int(columns) + 4 { ctx.fillEllipse(in: place(column, row)) }
        }
        let first = glyph.firstIndex { $0.contains("B") } ?? 0
        func paint(_ mark: Character, _ row: Int) -> (fill: CGColor, glow: CGColor, core: CGColor, blur: CGFloat) {
            switch mark {
            case "o": return (rgb(green), rgb(green, 0.95), rgb(0xE6FFF0, 0.8), 0.05)
            case "t": return (rgb(green, 0.34), rgb(green, 0.25), rgb(0xE6FFF0, 0.10), 0.02)
            case "h": return (rgb(0x7FA6E8), rgb(deep, 0.55), rgb(0xFFFFFF, 0.25), 0.025)
            case "R": return (rgb(0xBFDcFF), rgb(blue, 0.95), rgb(0xFFFFFF, 0.85), 0.045)
            default:
                let shade = body(CGFloat(row - first) / CGFloat(max(glyph.count - 1 - first, 1)))
                return (color(shade), color(shade, 0.75), rgb(0xFFFFFF, 0.38), 0.03)
            }
        }
        for pass in 0..<2 {
            for (row, line) in glyph.enumerated() {
                for (column, mark) in line.enumerated() where mark != "." {
                    let look = paint(mark, row)
                    let spot = place(column, row)
                    if pass == 0 {
                        ctx.saveGState()
                        ctx.setShadow(offset: .zero, blur: side * look.blur, color: look.glow)
                        ctx.setFillColor(look.fill)
                        ctx.fillEllipse(in: spot)
                        ctx.restoreGState()
                    } else {
                        ctx.setFillColor(look.fill)
                        ctx.fillEllipse(in: spot)
                        // A paler middle, as a lit dot has.
                        ctx.setFillColor(look.core)
                        ctx.fillEllipse(in: spot.insetBy(dx: dot * 0.25, dy: dot * 0.25))
                    }
                }
            }
        }
    } else {
        // Too small for dots: the same pail as one solid shape, on whole pixels.
        let unit = max((w / 12).rounded(), 1)
        let left = (rect.midX - unit * 4).rounded(), right = (rect.midX + unit * 4).rounded()
        let rimY = (rect.midY + unit * 1.2).rounded()
        let baseY = (rect.midY - unit * 3.6).rounded()
        let rim = max((unit * 1.2).rounded(), 1)
        let shape = CGMutablePath()
        shape.move(to: CGPoint(x: left + unit * 0.4, y: rimY))
        shape.addLine(to: CGPoint(x: left + unit * 1.6, y: baseY))
        shape.addLine(to: CGPoint(x: right - unit * 1.6, y: baseY))
        shape.addLine(to: CGPoint(x: right - unit * 0.4, y: rimY))
        shape.closeSubpath()
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: side * 0.06, color: rgb(deep, 0.9))
        ctx.addPath(shape)
        ctx.setFillColor(color(body(0.4)))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        let fill = CGGradient(colorsSpace: space, colors: [color(body(0)), color(body(0.5)), color(body(1))] as CFArray, locations: [0, 0.5, 1])!
        ctx.drawLinearGradient(fill, start: CGPoint(x: rect.midX, y: rimY), end: CGPoint(x: rect.midX, y: baseY), options: [])
        ctx.restoreGState()
        ctx.setFillColor(rgb(0xD6E8FF))
        ctx.fill(CGRect(x: left, y: rimY, width: right - left, height: rim))
        ctx.setFillColor(rgb(green))
        let drop = max((unit * 1.9).rounded(), 2)
        ctx.fillEllipse(in: CGRect(x: (rect.midX - drop / 2).rounded(), y: rimY + rim + unit * 0.9, width: drop, height: drop))
    }
    ctx.restoreGState()

    // A hair of light along the top edge.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.10))
    ctx.setLineWidth(max(side / 512, 1))
    ctx.strokePath()
    ctx.restoreGState()
    return ctx.makeImage()!
}

func write(_ image: CGImage, to url: URL) {
    let rep = NSBitmapImageRep(cgImage: image)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("Dotbucket-\(ProcessInfo.processInfo.processIdentifier).iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    write(draw(side: CGFloat(points)), to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    write(draw(side: CGFloat(points * 2)), to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
try! FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", iconset.path, "-o", outDir.appendingPathComponent("AppIcon.icns").path]
try! tool.run()
tool.waitUntilExit()
let docs = root.appendingPathComponent("docs")
try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
write(draw(side: 512), to: docs.appendingPathComponent("icon.png"))
// Small ones side by side, to look at when the design changes.
if let sheet = arguments.firstIndex(of: "--sheet").flatMap({ $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }) {
    let sizes: [CGFloat] = [256, 128, 64, 32, 16]
    let ctx = CGContext(data: nil, width: 620, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(rgb(0xE8EAEE))
    ctx.fill(CGRect(x: 0, y: 0, width: 310, height: 300))
    ctx.setFillColor(rgb(0x1B1C1F))
    ctx.fill(CGRect(x: 310, y: 0, width: 310, height: 300))
    for half in 0..<2 {
        var x: CGFloat = CGFloat(half) * 310 + 10
        for size in sizes where size <= 128 {
            ctx.draw(draw(side: size), in: CGRect(x: x, y: 150, width: size, height: size))
            x += size + 12
        }
        ctx.draw(draw(side: 64), in: CGRect(x: CGFloat(half) * 310 + 10, y: 10, width: 128, height: 128))
        ctx.interpolationQuality = .none
        ctx.draw(draw(side: 32), in: CGRect(x: CGFloat(half) * 310 + 150, y: 10, width: 128, height: 128))
    }
    write(ctx.makeImage()!, to: URL(fileURLWithPath: sheet))
}
try? FileManager.default.removeItem(at: iconset)
print("✓ \(outDir.appendingPathComponent("AppIcon.icns").path)")
