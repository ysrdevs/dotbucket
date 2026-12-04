import AppKit

/// Made-up data for pictures and for trying the window by hand without an account: a fake server inside the
/// app, filled with files that never existed.
///
///     DOTBUCKET_HOME=<scratch> DOTBUCKET_DEMO=browse DOTBUCKET_CAPTURE=<png> Dotbucket
///
/// Without DOTBUCKET_CAPTURE the window is left open (still off screen) until the app is quit.
@MainActor
enum Demo {
    static var server: FakeS3?

    /// Fills a bucket with what a small studio might keep.
    static func seed(_ server: FakeS3) {
        let day: TimeInterval = 86_400
        let now = Date()
        server.makeBucket("aurora-media")
        server.makeBucket("aurora-backups")
        server.makeBucket("aurora-site")
        func put(_ key: String, _ size: Int64, days: Double, type: String = "application/octet-stream", storageClass: String = "STANDARD", metadata: [String: String] = [:]) {
            server.put("aurora-media", key, Data(), type: type, modified: now.addingTimeInterval(-days * day), storageClass: storageClass, metadata: metadata, saidSize: size)
        }
        let spring = "campaigns/spring/"
        put(spring + "hero-banner.png", 4_812_330, days: 0.2, type: "image/png", metadata: ["author": "Mina", "project": "Spring launch"])
        put(spring + "hero-banner@2x.png", 11_930_112, days: 0.2, type: "image/png")
        put(spring + "launch-film.mov", 1_284_505_600, days: 1.1, type: "video/quicktime")
        put(spring + "launch-film-teaser.mp4", 86_442_180, days: 1.4, type: "video/mp4")
        put(spring + "brief.pdf", 742_118, days: 6, type: "application/pdf")
        put(spring + "copy-deck.md", 18_204, days: 3.5, type: "text/markdown")
        put(spring + "budget.csv", 9_660, days: 9, type: "text/csv")
        put(spring + "soundtrack.wav", 48_113_004, days: 2.2, type: "audio/wav")
        put(spring + "press-kit.zip", 212_480_991, days: 0.9, type: "application/zip")
        put(spring + "palette.json", 2_048, days: 12, type: "application/json")
        put(spring + "archive-2025.tar.gz", 3_904_113_220, days: 210, type: "application/gzip", storageClass: "GLACIER_IR")
        for name in ["stills", "social", "print", "raw-footage"] {
            for index in 1...3 { put("\(spring)\(name)/frame-\(index).jpg", 2_400_000 + Int64(index) * 31_000, days: Double(index)) }
        }
        for season in ["summer", "autumn", "winter"] { put("campaigns/\(season)/notes.txt", 1_200, days: 40) }
        for name in ["logos", "fonts", "templates"] { put("brand/\(name)/readme.txt", 800, days: 90) }
        put("readme.txt", 1_024, days: 300, type: "text/plain")
        server.put("aurora-backups", "weekly/2026-11-30.tar.zst", Data(), saidSize: 9_112_004_882)
        server.put("aurora-site", "index.html", text: "<html></html>", type: "text/html")
    }

    /// The connection to the fake server, as a user would have saved it.
    static func connection(_ server: FakeS3, name: String = "Aurora Studio", start: String = "aurora-media") -> Connection {
        var connection = Connection()
        connection.name = name
        connection.service = .other
        connection.accessKey = server.accessKey
        connection.server = server.address
        connection.addressing = .path
        connection.start = start
        return connection
    }

    static func run(_ scene: String, capture: String?) async {
        let server = FakeS3()
        do {
            try server.start()
        } catch {
            print("The demo server did not start.")
            exit(1)
        }
        self.server = server
        seed(server)
        let store = ConnectionStore.shared
        var main = connection(server)
        var browser: BrowserWindowController?
        var view: NSView?

        func saveAll() {
            main.pins = ["aurora-media/campaigns/spring/", "aurora-media/brand/logos/"]
            try? store.save(main, secret: Secret(secretKey: server.secretKey, sessionToken: nil))
            // Two more that are only there to be seen in the sidebar. They are never opened.
            var backups = Connection()
            backups.name = "Backups"
            backups.service = .b2
            backups.accessKey = "0041example"
            backups.region = "us-west-004"
            backups.server = Service.b2.server
            try? store.save(backups, secret: Secret(secretKey: "made-up", sessionToken: nil))
            var site = Connection()
            site.name = "Site assets"
            site.service = .r2
            site.accessKey = "f3example"
            site.region = "auto"
            site.server = "https://aurora.example.r2.cloudflarestorage.com"
            site.start = "aurora-site/static"
            try? store.save(site, secret: Secret(secretKey: "made-up", sessionToken: nil))
        }

        func openSpring(select: String? = "hero-banner.png", details: Bool = true) async -> BrowserWindowController {
            saveAll()
            Preferences.shared.showsDetails = details
            let made = BrowserWindowController()
            made.show()
            made.open(store.connection(main.id)!)
            made.model.go(to: Location(bucket: "aurora-media", prefix: "campaigns/spring/"))
            await made.model.settled()
            if let select {
                made.files.select(["campaigns/spring/" + select])
                await made.details.loaded()
            }
            return made
        }

        switch scene {
        case "welcome":
            let made = BrowserWindowController()
            made.show()
            made.addConnection()
            if let editor = made.overlay.card as? ConnectionEditor {
                editor.choose(.amazon)
                editor.nameInput.stringValue = "Aurora Studio"
                editor.accessInput.stringValue = "AKIAEXAMPLEAURORA001"
                editor.secretInput.stringValue = "not-a-real-secret-key-at-all"
                editor.regionInput.stringValue = "eu-west-1"
                editor.startInput.stringValue = "aurora-media/campaigns"
            }
            browser = made
        case "empty":
            let made = BrowserWindowController()
            made.show()
            browser = made
        case "browse":
            browser = await openSpring()
        case "list":
            browser = await openSpring(select: nil, details: false)
        case "share":
            let made = await openSpring()
            made.share()
            browser = made
        case "delete":
            let made = await openSpring(select: nil, details: false)
            made.files.select(["campaigns/spring/raw-footage/", "campaigns/spring/budget.csv"])
            made.deleteSelected()
            try? await Task.sleep(nanoseconds: 400_000_000)
            browser = made
        case "rename":
            let made = await openSpring(select: "copy-deck.md", details: false)
            made.renameSelected()
            browser = made
        case "settings":
            let made = await openSpring(select: nil, details: false)
            made.showSettings()
            browser = made
        case "scoped":
            // Keys that may only list one folder: the list of buckets is refused, the folder opens.
            server.with { $0.denyListBuckets = true }
            main.start = ""
            saveAll()
            let made = BrowserWindowController()
            made.show()
            made.open(store.connection(main.id)!)
            await made.model.settled()
            browser = made
        case "transfers":
            let made = await openSpring(select: nil, details: false)
            let folder = App.home.appendingPathComponent("demo-files", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let film = folder.appendingPathComponent("behind-the-scenes.mov")
            let shots = folder.appendingPathComponent("product-shots.zip")
            try? SelfTest.bytes(30 << 20).write(to: film)
            try? SelfTest.bytes(9 << 20, seed: 3).write(to: shots)
            server.put("aurora-media", "campaigns/spring/storyboard.pdf", SelfTest.bytes(6 << 20, seed: 5), type: "application/pdf")
            server.put("aurora-media", "campaigns/spring/interview.wav", SelfTest.bytes(14 << 20, seed: 7), type: "audio/wav")
            made.model.reload(quiet: true)
            await made.model.settled()
            // One download ends before the line is slowed, so the panel shows a finished one too.
            let downloads = App.home.appendingPathComponent("demo-downloads", isDirectory: true)
            try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            if let entry = made.model.entries.first(where: { $0.name == "storyboard.pdf" }), let done = made.download([entry], to: downloads) {
                await done.settle()
            }
            server.with { $0.bytesPerSecond = 700_000 }
            _ = await made.model.upload([film], into: made.model.location.path)
            _ = await made.model.upload([shots], into: made.model.location.path)
            if let entry = made.model.entries.first(where: { $0.name == "interview.wav" }) { made.download([entry], to: downloads) }
            if !made.showsTransfers { made.toggleTransfers() }
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            browser = made
        default:
            print("no such demo: \(scene)")
            exit(1)
        }

        guard let browser, let window = browser.window else { exit(1) }
        window.contentView?.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 350_000_000)
        view = window.contentView?.superview ?? window.contentView
        guard let capture else { return }
        let ok = view.map { Capture.write($0, to: capture, backdrop: App.environment["DOTBUCKET_BACKDROP"] != "none") } ?? false
        print(ok ? "CAPTURE \(capture)" : "capture failed")
        await TransferManager.shared.stopAll()
        server.stop()
        exit(ok ? 0 : 1)
    }
}

/// Pictures of the app's own windows, taken by the app. Nothing has to be on screen.
@MainActor
enum Capture {
    /// The view as a bitmap at the capture scale.
    static func image(of view: NSView) -> CGImage? {
        let scale = Look.fixedScale ?? 2
        let size = view.bounds.size
        guard size.width > 0, size.height > 0, let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.cgImage
    }

    /// Writes the view as a PNG: on its own, or set on a backdrop with the corners and shadow a window has.
    static func write(_ view: NSView, to path: String, backdrop: Bool, margin: CGFloat = 56) -> Bool {
        guard let image = image(of: view) else { return false }
        let scale = Look.fixedScale ?? 2
        let bounds = view.bounds
        let radius: CGFloat = 11
        let pad = backdrop ? margin : 0
        let size = CGSize(width: bounds.width + pad * 2, height: bounds.height + pad * 2)
        guard let composed = Dots.bitmap(size: size, scale: scale, { context in
            let rect = CGRect(x: pad, y: pad, width: bounds.width, height: bounds.height)
            let shape = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            if backdrop {
                let colors = [RGB(0x232A45), RGB(0x3A335E), RGB(0x5E3C63)].map { $0.cg() } as CFArray
                let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: nil)!
                context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                context.saveGState()
                context.setShadow(offset: CGSize(width: 0, height: -16 * scale), blur: 36 * scale, color: NSColor.black.withAlphaComponent(0.55).cgColor)
                context.setFillColor(Look.window.cg())
                context.addPath(shape)
                context.fillPath()
                context.restoreGState()
            }
            context.saveGState()
            context.addPath(shape)
            context.clip()
            // The bitmap's first row is the top of the view; this context counts downwards too.
            context.translateBy(x: rect.minX, y: rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: rect.size))
            context.restoreGState()
            // A window that is not in front has grey buttons; a picture shows them as they look in use.
            if backdrop, let window = view.window {
                for (kind, color) in [(NSWindow.ButtonType.closeButton, RGB(0xFF5F57)), (.miniaturizeButton, RGB(0xFEBC2E)), (.zoomButton, RGB(0x28C840))] {
                    guard let button = window.standardWindowButton(kind), !button.isHidden else { continue }
                    let frame = button.convert(button.bounds, to: view)
                    // The view counts from its bottom edge, the picture from its top.
                    let y = view.isFlipped ? frame.minY : bounds.height - frame.maxY
                    context.setFillColor(color.cg())
                    context.fillEllipse(in: CGRect(x: pad + frame.midX - 6, y: pad + y + frame.height / 2 - 6, width: 12, height: 12))
                }
            }
            context.addPath(shape)
            context.setStrokeColor(RGB.white.cg(0.12))
            context.setLineWidth(1)
            context.strokePath()
        }) else { return false }
        let rep = NSBitmapImageRep(cgImage: composed)
        rep.size = CGSize(width: CGFloat(composed.width) / scale, height: CGFloat(composed.height) / scale)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil
    }
}
