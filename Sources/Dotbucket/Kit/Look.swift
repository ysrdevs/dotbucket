import AppKit

/// A plain colour triple, cheap to mix.
struct RGB: Equatable, Hashable {
    var r: Double
    var g: Double
    var b: Double

    init(r: Double, g: Double, b: Double) {
        self.r = r; self.g = g; self.b = b
    }

    init(_ hex: UInt32) {
        r = Double((hex >> 16) & 0xff) / 255
        g = Double((hex >> 8) & 0xff) / 255
        b = Double(hex & 0xff) / 255
    }

    func mixed(with other: RGB, _ t: Double) -> RGB {
        let k = min(max(t, 0), 1)
        return RGB(r: r + (other.r - r) * k, g: g + (other.g - g) * k, b: b + (other.b - b) * k)
    }

    func cg(_ alpha: Double = 1) -> CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    func ns(_ alpha: Double = 1) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    static let white = RGB(0xFFFFFF)
    static let black = RGB(0x000000)
}

/// The colour the dots are lit in.
enum Accent: String, CaseIterable, Identifiable {
    case blue, amber, green, pink, white

    var id: String { rawValue }

    var title: String {
        switch self {
        case .amber: return "Amber"
        case .blue: return "Blue"
        case .green: return "Green"
        case .pink: return "Pink"
        case .white: return "White"
        }
    }

    var rgb: RGB {
        switch self {
        case .amber: return RGB(0xFFB02E)
        case .blue: return RGB(0x4C9BFF)
        case .green: return RGB(0x45D97A)
        case .pink: return RGB(0xF4609F)
        case .white: return RGB(0xD8DCE2)
        }
    }
}

/// The look every part of the app is drawn from. All lengths are in points.
enum Look {
    // Surfaces, darkest first
    static let side = RGB(0x121315)
    static let window = RGB(0x17181A)
    static let bar = RGB(0x1B1C1F)
    static let card = RGB(0x1E1F22)
    static let field = RGB(0x101113)
    static let button = RGB(0x28292C)
    static let buttonHover = RGB(0x35363A)
    static let line = RGB(0x2A2B2F)
    static let rowHover = RGB(0x1E1F23)

    // Text
    static let text = RGB(0xF2F3F5)
    static let label = RGB(0xD9DADD)
    static let secondary = RGB(0x8E9093)
    static let tertiary = RGB(0x6B6D70)
    static let red = RGB(0xE5484D)
    static let green = RGB(0x45D97A)

    // Geometry
    static let radius: CGFloat = 8
    static let cardRadius: CGFloat = 14
    static let rowHeight: CGFloat = 26
    /// Dots of a small display: two points apart, so a dot is a whole pixel on any screen.
    static let displayPitch: CGFloat = 2
    /// Dots of a field behind an empty folder.
    static let fieldPitch: CGFloat = 6

    /// The colour in use. Debug: DOTBUCKET_ACCENT=amber chooses one for a run without saving it.
    static var accent: RGB { Preferences.shared.accent.rgb }

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: size, weight: weight)
    }

    static func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedDigitSystemFont(ofSize: size, weight: weight)
    }

    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// Runs `body` with implicit layer animations off, for changes that should simply be there.
func withoutAnimation(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
}

/// Sizes, counts and times in plain words.
enum Words {
    private static let sizes: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return formatter
    }()

    private static let numbers: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter
    }()

    private static let dates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        return formatter
    }()

    static func size(_ bytes: Int64) -> String {
        if bytes < 1000 { return bytes == 1 ? "1 byte" : "\(bytes) bytes" }
        return sizes.string(fromByteCount: bytes)
    }

    static func number(_ value: Int) -> String {
        numbers.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(number(count)) items"
    }

    static func date(_ date: Date?) -> String {
        guard let date else { return "" }
        return dates.string(from: date)
    }

    /// "12 s", "4 min", "2 h 10 min".
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        let whole = Int(seconds.rounded(.up))
        if whole < 60 { return "\(max(whole, 1)) s" }
        if whole < 3600 { return "\(whole / 60) min" }
        let minutes = (whole % 3600) / 60
        return minutes == 0 ? "\(whole / 3600) h" : "\(whole / 3600) h \(minutes) min"
    }
}

extension NSView {
    /// How many pixels a point is where this view is shown.
    /// Debug: DOTBUCKET_SCALE=2 fixes it, so a capture comes out the same on any screen.
    var dotScale: CGFloat {
        if let fixed = Look.fixedScale { return fixed }
        return window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }
}

extension Look {
    static let fixedScale: CGFloat? = App.environment["DOTBUCKET_SCALE"].flatMap(Double.init).map { CGFloat($0) }
}
