import AppKit

/// Checks of the window itself, driven the way a person would drive it but with nothing on screen: the first
/// run, the connection form, listing and moving about, every file action, drops, downloads, previews, keys that
/// may only see one folder, and very large folders. The server is the fake one; files are in the scratch folder.
@MainActor
enum BrowserSelfTest {
    private static let check = SelfTest.check
    private static var root: URL { App.home.appendingPathComponent("Browser", isDirectory: true) }

    @discardableResult
    private static func wait(_ seconds: Double = 15, until done: () -> Bool) async -> Bool {
        await TransferSelfTest.wait(seconds, until: done)
    }

    private static func settle(_ browser: BrowserWindowController) async {
        await browser.model.settled()
        // Let the listing reach the views.
        try? await Task.sleep(nanoseconds: 20_000_000)
        await browser.model.settled()
    }

    private static func names(_ browser: BrowserWindowController) -> [String] { browser.model.shown.map(\.name) }

    private static func select(_ browser: BrowserWindowController, _ names: String...) {
        let keys = Set(browser.model.shown.filter { names.contains($0.name) }.map(\.key))
        browser.files.select(keys)
    }

    private static func go(_ browser: BrowserWindowController, _ bucket: String, _ prefix: String) async {
        browser.model.go(to: Location(bucket: bucket, prefix: prefix))
        await settle(browser)
    }

    private static func prompt(_ browser: BrowserWindowController) async -> PromptCard? {
        await wait(5) { browser.overlay.card is PromptCard }
        return browser.overlay.card as? PromptCard
    }

    private static func file(_ path: String, _ data: Data) -> URL {
        let url = root.appendingPathComponent(path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        return url
    }

    private static func idle() async {
        await wait(30) { TransferManager.shared.active.isEmpty }
        for transfer in TransferManager.shared.transfers { await transfer.settle() }
    }

    static func run() async {
        let server = FakeS3()
        do { try server.start() } catch {
            check(false, "the fake server starts")
            return
        }
        defer { server.stop() }
        Demo.seed(server)
        let media = "aurora-media"
        let spring = "campaigns/spring/"
        server.put(media, "notes/readme.txt", text: "Made up for the checks.\n")
        server.put(media, "notes/huge.bin", Data(), saidSize: 2 << 30)
        let store = ConnectionStore.shared

        // MARK: First run and the connection form

        guard let browser = AppDelegate.shared?.newWindow(), let window = browser.window else {
            check(false, "a window opens")
            return
        }
        check(window.frame.origin.x < -10_000, "first run: the window of a check stays off screen")
        check(browser.state.title == "Add a connection", "first run: the window says to add a connection")
        guard let form = browser.overlay.card as? ConnectionEditor else {
            check(false, "first run: the connection form is up")
            return
        }
        check(true, "first run: the connection form is up")
        form.confirm()
        check(form.statusWords == "Enter the access key." && store.connections.isEmpty, "form: nothing is saved without an access key")
        form.accessInput.stringValue = server.accessKey
        form.confirm()
        check(form.statusWords == "Enter the secret key.", "form: nothing is saved without a secret key")
        form.choose(.r2)
        form.layoutSubtreeIfNeeded()
        check(form.regionInput.stringValue == "auto" && !form.serverInput.isHidden, "form: Cloudflare R2 fills in its region and asks for a server")
        form.secretInput.stringValue = "wrong-secret"
        form.confirm()
        check(form.statusWords == "Enter the server's address.", "form: a service with its own server needs the address")
        form.choose(.b2)
        check(form.serverInput.stringValue == "https://s3.{region}.backblazeb2.com" && form.regionInput.stringValue == "us-west-004", "form: Backblaze B2 fills in its server and region")
        form.choose(.amazon)
        form.layoutSubtreeIfNeeded()
        check(form.serverInput.isHidden && form.regionInput.stringValue == "us-east-1", "form: Amazon S3 needs no server")
        form.choose(.other)
        form.serverInput.stringValue = "not a server"
        form.confirm()
        check(form.statusWords == "That server address can't be used.", "form: a server address that is no address is refused")
        form.serverInput.stringValue = server.address
        form.choose(.path)
        form.test()
        await form.tested()
        check(form.statusWords == "The secret key is wrong.", "form: Test says when the secret key is wrong")
        form.secretInput.stringValue = server.secretKey
        form.test()
        await form.tested()
        check(form.statusWords == "Connected. 3 buckets.", "form: Test connects and counts the buckets")
        server.with { $0.denyListBuckets = true }
        form.test()
        await form.tested()
        check(form.statusWords == "The keys work but can't list buckets. Fill in Bucket.", "form: keys that can't list buckets are told to fill in Bucket")
        check(!form.bucketInput.isHidden && !form.startInput.isHidden, "form: S3 has a field for the bucket and one for a folder of it")
        form.bucketInput.stringValue = "aurora-media"
        form.test()
        await form.tested()
        check(form.statusWords == "Connected." && form.connection.start == "aurora-media", "form: with only the bucket named, Test opens it without listing buckets")
        form.startInput.stringValue = "campaigns"
        form.test()
        await form.tested()
        check(form.statusWords == "Connected." && form.connection.start == "aurora-media/campaigns", "form: Test opens the folder of the bucket too")
        form.bucketInput.stringValue = ""
        form.confirm()
        check(form.statusWords == "Enter the bucket the folder is in." && store.connections.isEmpty, "form: a folder without its bucket is refused")
        form.startInput.stringValue = ""
        // A whole path pasted into Bucket is split into its two halves.
        form.bucketInput.stringValue = "s3://aurora-media/campaigns/"
        form.nameInput.stringValue = "Aurora Studio"
        server.clearLog()
        form.confirm()
        await settle(browser)
        check(store.connections.count == 1 && browser.overlay.card == nil, "form: Save keeps the connection and closes the form")
        guard let saved = store.connections.first else { return }
        check(saved.start == "aurora-media/campaigns", "form: a path pasted into Bucket is kept as bucket and folder")
        let onDisk = (try? String(contentsOf: App.home.appendingPathComponent("connections.json"), encoding: .utf8)) ?? ""
        check(onDisk.contains("Aurora Studio") && !onDisk.contains(server.secretKey), "form: the saved file holds the connection but not the secret key")
        check(store.secrets.secret(for: saved.id)?.secretKey == server.secretKey, "form: the secret key is kept apart, under the connection's id")
        check(browser.model.location == Location(bucket: media, prefix: "campaigns/"), "open: a saved connection opens at its folder")
        check(names(browser) == ["autumn", "spring", "summer", "winter"], "open: the folder's folders are listed")
        check(server.requests(with: "GET 127.0.0.1:") > 0 && !server.requests.contains { $0.hasSuffix("/") && !$0.contains(media) }, "open: a connection with a folder never asks for the list of buckets")
        check(browser.toolbar.crumbs.names == [media, "campaigns"], "open: the path shows the bucket and the folder")
        check(window.title == "Aurora Studio — campaigns", "open: the window is named after the connection and folder")
        check(browser.sidebar.rows.map(\.title) == ["Aurora Studio"] && browser.sidebar.rows.first?.isCurrent == true, "open: the sidebar shows the connection as the one in use")
        server.with { $0.denyListBuckets = false }

        // MARK: Listing, order, filter

        if let entry = browser.model.shown.first(where: { $0.name == "spring" }) { browser.open(entry) }
        await settle(browser)
        check(browser.model.location.prefix == spring && browser.model.shown.count == 15, "list: opening a folder lists what it holds")
        check(Array(names(browser).prefix(5)) == ["print", "raw-footage", "social", "stills", "archive-2025.tar.gz"], "list: folders come first, then files by name")
        check(browser.status.summary == "15 items", "list: the status line counts the items")
        check(browser.files.table.numberOfRows == 15, "list: the table has a row for each")
        browser.files.onSort?(.size, false)
        await settle(browser)
        check(Array(names(browser).prefix(6)) == ["print", "raw-footage", "social", "stills", "archive-2025.tar.gz", "launch-film.mov"], "list: ordering by size puts the largest file first and keeps folders on top, by name")
        check(Preferences.shared.sortColumn == "size" && !Preferences.shared.sortAscending, "list: the order is remembered")
        browser.files.onSort?(.modified, true)
        await settle(browser)
        check(names(browser).last == "hero-banner@2x.png" || names(browser).last == "hero-banner.png", "list: ordering by date puts the newest last")
        browser.files.onSort?(.name, true)
        await settle(browser)
        browser.toolbar.filter.onChange?("HERO")
        await settle(browser)
        check(names(browser) == ["hero-banner.png", "hero-banner@2x.png"] && browser.status.summary == "2 of 15 items", "filter: only matching names stay, whatever the case")
        browser.toolbar.filter.onChange?("zzz")
        await settle(browser)
        check(!browser.state.isHidden && browser.state.title == "No matches", "filter: nothing matching says so")
        browser.toolbar.filter.onCancel?()
        await settle(browser)
        check(browser.model.shown.count == 15 && browser.state.isHidden, "filter: Esc brings everything back")

        // MARK: Moving about

        browser.goBack()
        await settle(browser)
        check(browser.model.location.prefix == "campaigns/" && browser.model.canGoForward, "go: Back returns to the folder before")
        check(browser.files.selected.map(\.name) == ["spring"], "go: Back leaves the folder you came out of selected")
        browser.goForward()
        await settle(browser)
        check(browser.model.location.prefix == spring, "go: Forward goes on again")
        browser.goUp()
        await settle(browser)
        check(browser.model.location.prefix == "campaigns/", "go: Up opens the folder above")
        browser.goUp()
        await settle(browser)
        check(browser.model.location == Location(bucket: media) && browser.model.parent == nil, "go: Up stops at the bucket of a connection that opens in one")
        browser.goHome()
        await settle(browser)
        check(browser.model.location.prefix == "campaigns/", "go: Home is where the connection opens")
        browser.goTo()
        check(browser.toolbar.crumbs.isEditing && browser.toolbar.crumbs.input.stringValue == "s3://aurora-media/campaigns/", "go to: the path bar turns into a field holding the path")
        browser.toolbar.crumbs.input.stringValue = "s3://aurora-media/brand/logos/"
        browser.toolbar.crumbs.input.onCommit?()
        await wait { browser.model.location.prefix == "brand/logos/" }
        await settle(browser)
        check(names(browser) == ["readme.txt"] && !browser.toolbar.crumbs.isEditing, "go to: an s3:// path opens that folder")
        let askedBefore = server.requests.count
        browser.toolbar.goButton.press()
        check(browser.toolbar.crumbs.isEditing && !browser.toolbar.goButton.isHidden, "go to: the Go To button opens the path field too")
        browser.toolbar.crumbs.input.stringValue = "s3://aurora-media/campaigns/spring/stills/"
        browser.toolbar.crumbs.input.onCommit?()
        await wait { browser.model.location.prefix == spring + "stills/" }
        await settle(browser)
        let since = Array(server.requests.dropFirst(askedBefore))
        check(names(browser).count == 3 && since.count == 1 && since[0].contains("stills"), "go to: a folder deep down is opened with one request, and nothing on the way is listed (\(since))")
        await browser.model.goTo("campaigns/spring/brief.pdf")
        await settle(browser)
        check(browser.model.location.prefix == spring && browser.files.selected.map(\.name) == ["brief.pdf"], "go to: a path to a file opens its folder with the file selected")
        await browser.model.goTo("campaigns/spring/stills")
        await settle(browser)
        check(browser.model.location.prefix == spring + "stills/", "go to: a folder typed without its slash still opens")
        await browser.model.goTo("https://aurora-media.s3.eu-west-1.amazonaws.com/campaigns/summer/notes.txt")
        await settle(browser)
        check(browser.model.location.prefix == "campaigns/summer/", "go to: a pasted Amazon address is understood")
        await browser.model.goTo("s3://no-such-bucket/")
        await settle(browser)
        check(!browser.state.isHidden && browser.state.title == "Couldn't open" && browser.state.message == "No such bucket.", "go to: a bucket that isn't there says so plainly")

        // MARK: Pins

        await go(browser, media, "campaigns/summer/")
        browser.togglePin()
        check(store.connection(saved.id)?.pins == ["aurora-media/campaigns/summer/"], "pin: the folder is kept with the connection")
        check(browser.sidebar.rows.map(\.title) == ["Aurora Studio", "summer"] && browser.sidebar.rows.last?.isCurrent == true, "pin: it appears under the connection, marked as where you are")
        await go(browser, media, spring)
        check(browser.sidebar.rows.first?.isCurrent == true, "pin: elsewhere, the connection is the one marked")
        browser.sidebar.rows.last?.action?()
        await settle(browser)
        check(browser.model.location.prefix == "campaigns/summer/", "pin: clicking it opens the folder")
        browser.togglePin()
        check(store.connection(saved.id)?.pins.isEmpty == true && browser.sidebar.rows.count == 1, "pin: unpinning removes it")

        // MARK: Details

        await go(browser, media, spring)
        if !browser.showsDetails { browser.toggleDetails() }
        check(Preferences.shared.showsDetails, "details: showing the pane is remembered")
        check(browser.details.title == "spring" && browser.details.subtitle == "Folder", "details: with nothing selected the pane shows the folder itself")
        select(browser, "hero-banner.png")
        await browser.details.loaded()
        let lines = Dictionary(browser.details.lines.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        check(browser.details.title == "hero-banner.png" && browser.details.subtitle == "PNG image · 4.8 MB", "details: a file shows its name, kind and size")
        check(lines["Path"] == "s3://aurora-media/campaigns/spring/hero-banner.png" && lines["Type"] == "image/png" && lines["Class"] == "Standard", "details: path, type and class are shown")
        check(lines["author"] == "Mina" && lines["project"] == "Spring launch", "details: the object's own labels are shown")
        check(browser.status.summary == "15 items · 1 selected", "details: the status line counts what is selected")
        select(browser, "stills")
        browser.details.pressCalculate()
        await browser.details.loaded()
        let folderLines = Dictionary(browser.details.lines.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        check(folderLines["Holds"] == "3 objects" && folderLines["Size"] == Words.size(2_431_000 + 2_462_000 + 2_493_000), "details: a folder's size is counted when asked")
        select(browser, "hero-banner.png", "brief.pdf", "stills")
        check(browser.details.title == "3 items" && browser.details.subtitle == "\(Words.size(4_812_330 + 742_118)) and 1 folder", "details: several things show their sum")

        // MARK: New folder and rename

        browser.newFolder()
        guard let folderCard = browser.overlay.card as? TextCard else {
            check(false, "new folder: the card is up")
            return
        }
        folderCard.input.stringValue = "a/b"
        folderCard.confirm()
        check(folderCard.errorWords == "A name can't have a slash." && browser.overlay.card === folderCard, "new folder: a name with a slash is refused and the card stays")
        folderCard.input.stringValue = "drafts"
        folderCard.confirm()
        await wait { server.object(media, spring + "drafts/") != nil && names(browser).contains("drafts") }
        check(server.object(media, spring + "drafts/") != nil, "new folder: the folder is made on the server")
        check(names(browser).contains("drafts") && browser.files.selected.map(\.name) == ["drafts"], "new folder: it is listed and selected")
        browser.newFolder()
        (browser.overlay.card as? TextCard)?.input.stringValue = "drafts"
        (browser.overlay.card as? TextCard)?.confirm()
        await wait(3) { browser.model.notice != nil }
        check(browser.model.notice?.bad == true && browser.status.notice == "That name is taken.", "new folder: a name that is taken is not made twice")

        select(browser, "copy-deck.md")
        browser.renameSelected()
        let renameCard = browser.overlay.card as? TextCard
        check(renameCard?.input.stringValue == "copy-deck.md", "rename: the card starts with the present name")
        renameCard?.input.stringValue = "copy-final.md"
        renameCard?.confirm()
        await wait { server.object(media, spring + "copy-final.md") != nil && server.object(media, spring + "copy-deck.md") == nil && names(browser).contains("copy-final.md") }
        check(server.object(media, spring + "copy-final.md") != nil && server.object(media, spring + "copy-deck.md") == nil, "rename: a file gets its new name on the server")
        check(browser.files.selected.map(\.name) == ["copy-final.md"], "rename: the renamed file stays selected")
        select(browser, "print")
        browser.renameSelected()
        (browser.overlay.card as? TextCard)?.input.stringValue = "printed"
        (browser.overlay.card as? TextCard)?.confirm()
        await wait { server.keys(media).filter { $0.hasPrefix(spring + "printed/") }.count == 3 && !server.keys(media).contains { $0.hasPrefix(spring + "print/") } }
        check(server.keys(media).filter { $0.hasPrefix(spring + "printed/") }.count == 3 && !server.keys(media).contains { $0.hasPrefix(spring + "print/") }, "rename: a folder takes everything in it along")
        select(browser, "budget.csv")
        browser.renameSelected()
        (browser.overlay.card as? TextCard)?.input.stringValue = "brief.pdf"
        (browser.overlay.card as? TextCard)?.confirm()
        await wait(3) { browser.model.notice?.bad == true }
        check(browser.model.notice?.bad == true && server.object(media, spring + "budget.csv") != nil && server.object(media, spring + "brief.pdf")?.size == 742_118, "rename: a name that is taken changes nothing")

        // MARK: Copy, paste, move

        await settle(browser)
        select(browser, "budget.csv")
        browser.copy(nil)
        check(Pasteboard.text == "s3://aurora-media/campaigns/spring/budget.csv", "copy: the path goes to the clipboard as text")
        check(browser.canPaste, "copy: what was copied can be pasted in this connection")
        await go(browser, media, "campaigns/summer/")
        browser.paste(nil)
        await wait { server.object(media, "campaigns/summer/budget.csv") != nil && names(browser).contains("budget.csv") }
        check(server.object(media, "campaigns/summer/budget.csv") != nil && server.object(media, spring + "budget.csv") != nil, "paste: the copy is made and the original stays")
        browser.paste(nil)
        var card = await prompt(browser)
        check(card?.titleWords == "“budget.csv” is already there." && card?.buttonTitles == ["Replace", "Keep Both", "Skip", "Cancel"], "paste: a name that is taken asks what to do")
        card?.press("Keep Both")
        await wait { server.object(media, "campaigns/summer/budget 2.csv") != nil }
        check(server.object(media, "campaigns/summer/budget 2.csv") != nil, "paste: Keep Both makes a second one beside the first")
        let before = server.keys(media).count
        browser.paste(nil)
        card = await prompt(browser)
        card?.press("Skip")
        try? await Task.sleep(nanoseconds: 200_000_000)
        check(server.keys(media).count == before, "paste: Skip leaves things as they were")
        browser.paste(nil)
        card = await prompt(browser)
        card?.press("Cancel")
        try? await Task.sleep(nanoseconds: 100_000_000)
        check(server.keys(media).count == before && browser.overlay.card == nil, "paste: Cancel does nothing")

        await settle(browser)
        select(browser, "budget 2.csv")
        browser.moveSelected()
        let moveCard = browser.overlay.card as? TextCard
        check(moveCard?.input.stringValue == "s3://aurora-media/campaigns/summer/", "move: the card starts at the folder on show")
        moveCard?.input.stringValue = "s3://aurora-media/campaigns/winter"
        moveCard?.confirm()
        await wait { server.object(media, "campaigns/winter/budget 2.csv") != nil && server.object(media, "campaigns/summer/budget 2.csv") == nil }
        check(server.object(media, "campaigns/winter/budget 2.csv") != nil && server.object(media, "campaigns/summer/budget 2.csv") == nil, "move: the file is in the new folder and gone from the old")
        await wait { !names(browser).contains("budget 2.csv") }
        check(!names(browser).contains("budget 2.csv"), "move: the list drops what moved away")

        // Dragging rows onto a folder of the same list moves them; onto the list itself does nothing.
        await go(browser, media, spring)
        let dragged = browser.model.shown.filter { $0.name == "palette.json" }
        let target = browser.model.shown.firstIndex { $0.name == "social" } ?? -1
        check(browser.files.dropTarget(row: target, on: true)?.name == "social" && browser.files.dropTarget(row: target, on: false) == nil, "drag: a folder row is a place to drop; between rows means the folder on show")
        check(!browser.files.allows(dragged, from: browser.files, into: nil), "drag: rows can't be dropped into the folder they are already in")
        check(browser.files.allows(dragged, from: browser.files, into: browser.files.dropTarget(row: target, on: true)), "drag: rows can be dropped on a folder beside them")
        let stills = browser.model.shown.filter { $0.name == "stills" }
        check(!browser.files.allows(stills, from: browser.files, into: stills.first), "drag: a folder can't be dropped on itself")
        browser.files.onDropEntries?(dragged, browser.files, browser.files.dropTarget(row: target, on: true), false)
        await wait { server.object(media, spring + "social/palette.json") != nil && server.object(media, spring + "palette.json") == nil }
        check(server.object(media, spring + "social/palette.json") != nil && server.object(media, spring + "palette.json") == nil, "drag: dropping rows on a folder moves them into it")

        // MARK: Delete

        await wait { !names(browser).contains("palette.json") }
        select(browser, "budget.csv")
        browser.deleteSelected()
        card = await prompt(browser)
        check(card?.titleWords == "Delete “budget.csv”?" && card?.messageWords == "This can't be undone." && card?.buttonTitles == ["Delete", "Cancel"], "delete: one file asks first, by name")
        card?.press("Cancel")
        try? await Task.sleep(nanoseconds: 100_000_000)
        check(server.object(media, spring + "budget.csv") != nil, "delete: Cancel deletes nothing")
        browser.deleteSelected()
        card = await prompt(browser)
        card?.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check(server.object(media, spring + "budget.csv") != nil, "delete: Esc deletes nothing")
        browser.deleteSelected()
        card = await prompt(browser)
        card?.press("Delete")
        await wait { server.object(media, spring + "budget.csv") == nil && !names(browser).contains("budget.csv") }
        check(server.object(media, spring + "budget.csv") == nil && !names(browser).contains("budget.csv"), "delete: Delete removes the file from the server and the list")
        select(browser, "social", "soundtrack.wav")
        browser.deleteSelected()
        card = await prompt(browser)
        check(card?.titleWords == "Delete 2 items?" && card?.messageWords.contains("4 objects") == true, "delete: a folder says how much it holds before it goes")
        card?.press("Delete")
        await wait { !server.keys(media).contains { $0.hasPrefix(spring + "social/") } && server.object(media, spring + "soundtrack.wav") == nil }
        check(!server.keys(media).contains { $0.hasPrefix(spring + "social/") } && server.object(media, spring + "soundtrack.wav") == nil, "delete: a folder goes with everything in it")
        check(server.object(media, spring + "stills/frame-1.jpg") != nil && server.object(media, spring + "brief.pdf") != nil, "delete: nothing else was touched")

        // MARK: Share and copy

        await settle(browser)
        select(browser, "hero-banner.png")
        browser.share()
        let shareCard = browser.overlay.card as? ShareCard
        check(shareCard?.link?.absoluteString.contains("X-Amz-Expires=86400") == true && shareCard?.link?.absoluteString.contains("X-Amz-Signature=") == true, "share: the link is signed and lasts a day to begin with")
        shareCard?.choose(3600)
        check(shareCard?.link?.absoluteString.contains("X-Amz-Expires=3600") == true && Preferences.shared.shareSeconds == 3600, "share: choosing an hour makes an hour's link and is remembered")
        if let link = shareCard?.link {
            var request = URLRequest(url: link)
            request.httpMethod = "GET"
            let answer = try? await URLSession.shared.data(for: request)
            check((answer?.1 as? HTTPURLResponse)?.statusCode == 200, "share: the link opens without any keys")
        }
        shareCard?.confirm()
        check(Pasteboard.text == shareCard?.link?.absoluteString && Pasteboard.text?.isEmpty == false, "share: Copy Link puts it on the clipboard")
        shareCard?.cancel()
        check(!server.secretKey.isEmpty && Pasteboard.text?.contains(server.secretKey) == false, "share: the link does not carry the secret key")
        browser.copyPath()
        check(Pasteboard.text == "s3://aurora-media/campaigns/spring/hero-banner.png", "copy path: the s3:// path of the selection")
        browser.copyAddress()
        check(Pasteboard.text == "\(server.address)/aurora-media/campaigns/spring/hero-banner.png", "copy URL: the object's plain address")
        browser.files.select([])
        browser.copyPath()
        check(Pasteboard.text == "s3://aurora-media/campaigns/spring/", "copy path: with nothing selected, the folder on show")

        // MARK: Menus

        func allowed(_ action: Selector) -> Bool { browser.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")) }
        check(!allowed(#selector(BrowserWindowController.share)) && !allowed(#selector(BrowserWindowController.deleteSelected)) && allowed(#selector(BrowserWindowController.newFolder)), "menus: with nothing selected there is nothing to share or delete")
        check(browser.contextMenu()?.items.map(\.title).prefix(3) == ["New Folder", "Upload…", "Paste"], "menus: a right click on the empty list offers what can be made there")
        select(browser, "hero-banner.png")
        check(allowed(#selector(BrowserWindowController.share)) && allowed(#selector(BrowserWindowController.renameSelected)) && allowed(#selector(BrowserWindowController.preview)), "menus: one file can be shared, renamed and previewed")
        select(browser, "stills")
        check(!allowed(#selector(BrowserWindowController.share)) && allowed(#selector(BrowserWindowController.downloadSelected)), "menus: a folder can be downloaded but not shared")
        let titles = browser.contextMenu()?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
        check(titles == ["Open", "Download", "Share Link…", "Copy", "Copy Path", "Copy URL", "Rename…", "Move to…", "Delete…"], "menus: a right click on a row offers its actions")
        browser.newFolder()
        check(!allowed(#selector(BrowserWindowController.deleteSelected)) && !allowed(#selector(BrowserWindowController.goUp)), "menus: while a card is up, the list's actions are out of reach")
        (browser.overlay.card as? TextCard)?.cancel()
        // Every item of the menu bar must lead somewhere.
        var orphans: [String] = []
        var shortcuts: [String: String] = [:]
        var doubled: [String] = []
        func walk(_ menu: NSMenu) {
            for item in menu.items where !item.isSeparatorItem {
                if let submenu = item.submenu {
                    walk(submenu)
                    continue
                }
                guard let action = item.action else {
                    orphans.append(item.title)
                    continue
                }
                let answers = browser.responds(to: action) || AppDelegate.shared?.responds(to: action) == true || NSApp.responds(to: action) || window.responds(to: action) || NSTextView.instancesRespond(to: action)
                if !answers { orphans.append(item.title) }
                if !item.keyEquivalent.isEmpty {
                    let combination = "\(item.keyEquivalentModifierMask.rawValue)+\(item.keyEquivalent)"
                    if let other = shortcuts[combination] { doubled.append("\(other)/\(item.title)") }
                    shortcuts[combination] = item.title
                }
            }
        }
        let bar = MainMenu.make()
        walk(bar)
        check(bar.items.map(\.title) == ["Dotbucket", "File", "Edit", "View", "Go", "Window"] && orphans.isEmpty, "menu bar: every item has something that answers it\(orphans.isEmpty ? "" : " — not \(orphans)")")
        check(doubled.isEmpty, "menu bar: no two items share a shortcut\(doubled.isEmpty ? "" : " — \(doubled)")")

        // Keys in the list.
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) else { return false }
            return browser.files.table.onKey?(event) ?? false
        }
        select(browser, "hero-banner.png")
        check(press(36) && (browser.overlay.card as? TextCard)?.input.stringValue == "hero-banner.png", "keys: Return renames what is selected")
        (browser.overlay.card as? TextCard)?.cancel()
        check(press(51, .command), "keys: Command-Delete asks to delete")
        card = await prompt(browser)
        check(card?.titleWords == "Delete “hero-banner.png”?", "keys: and names what it would delete")
        card?.cancel()
        try? await Task.sleep(nanoseconds: 50_000_000)
        check(!press(0) && !press(51), "keys: other keys, and Delete alone, are left to the list")
        select(browser, "stills")
        check(press(125, .command), "keys: Command-Down opens a folder")
        await settle(browser)
        check(browser.model.location.prefix == spring + "stills/" && press(126, .command), "keys: Command-Up goes back out")
        await settle(browser)
        check(browser.model.location.prefix == spring, "keys: and lands in the folder above")

        // MARK: Uploads

        try? FileManager.default.removeItem(at: root)
        let note = file("up/note.txt", Data("a note\n".utf8))
        let big = file("up/big.bin", SelfTest.bytes(11 << 20, seed: 9))
        _ = file("up/album/one.jpg", SelfTest.bytes(70_000, seed: 2))
        _ = file("up/album/deep/two.jpg", SelfTest.bytes(90_000, seed: 3))
        let album = root.appendingPathComponent("up/album", isDirectory: true)
        check(browser.canDrop(into: nil), "upload: files can be dropped on a folder of a bucket")
        browser.files.select([])
        browser.upload([note, big, album], into: nil)
        await wait { !TransferManager.shared.transfers.isEmpty }
        await idle()
        check(server.object(media, spring + "note.txt")?.data == Data("a note\n".utf8), "upload: a dropped file arrives whole")
        check(server.object(media, spring + "big.bin")?.data == (try? Data(contentsOf: big)) && server.requests(with: "uploadId=") > 2, "upload: a large file arrives whole, sent in parts")
        check(server.object(media, spring + "album/one.jpg") != nil && server.object(media, spring + "album/deep/two.jpg") != nil, "upload: a dropped folder arrives with its folders")
        await wait { names(browser).contains("note.txt") && names(browser).contains("album") }
        check(names(browser).contains("note.txt") && names(browser).contains("album"), "upload: the list shows what arrived without being asked")
        check(browser.showsTransfers && browser.transfers.rows.count == 1, "upload: the transfers panel opens with the upload in it")
        check(browser.transfers.rows.first?.words.hasSuffix("to aurora-media/campaigns/spring/") == true, "upload: a finished upload says where it went")
        let stillsRow = browser.model.shown.firstIndex { $0.name == "stills" } ?? -1
        browser.upload([note], into: browser.files.dropTarget(row: stillsRow, on: true))
        await wait { server.object(media, spring + "stills/note.txt") != nil }
        check(server.object(media, spring + "stills/note.txt") != nil, "upload: a file dropped on a folder row goes into that folder")
        await idle()
        browser.upload([note], into: nil)
        card = await prompt(browser)
        check(card?.titleWords == "“note.txt” is already there.", "upload: a name that is taken asks what to do")
        card?.press("Keep Both")
        await wait { server.object(media, spring + "note 2.txt") != nil }
        check(server.object(media, spring + "note 2.txt") != nil && server.object(media, spring + "note.txt")?.data == Data("a note\n".utf8), "upload: Keep Both sends it under a second name")
        await idle()
        try? Data("changed\n".utf8).write(to: note)
        browser.upload([note], into: nil)
        card = await prompt(browser)
        card?.press("Replace")
        await wait { server.object(media, spring + "note.txt")?.data == Data("changed\n".utf8) }
        check(server.object(media, spring + "note.txt")?.data == Data("changed\n".utf8), "upload: Replace overwrites the one on the server")
        await idle()
        await go(browser, media, spring + "drafts/")
        check(!browser.state.isHidden && browser.state.title == "Empty folder" && browser.state.canDrop?() == true, "upload: an empty folder says so and still takes drops")
        browser.state.onDropFiles?([note])
        await wait { server.object(media, spring + "drafts/note.txt") != nil && names(browser) == ["note.txt"] }
        check(names(browser) == ["note.txt"] && browser.state.isHidden, "upload: a file dropped on an empty folder arrives and is listed")
        await idle()

        // MARK: Downloads

        let downloads = root.appendingPathComponent("down", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        await go(browser, media, spring)
        select(browser, "big.bin", "album", "note.txt")
        var asked = 0
        browser.chooseFolder = { done in
            asked += 1
            done(downloads)
        }
        Preferences.shared.downloadFolder = nil
        browser.downloadSelected()
        await wait { TransferManager.shared.transfers.contains { $0.kind == .download } }
        await idle()
        check(asked == 1, "download: with no folder chosen in Settings, it asks where to")
        check((try? Data(contentsOf: downloads.appendingPathComponent("big.bin"))) == (try? Data(contentsOf: big)), "download: a large file arrives whole")
        check((try? Data(contentsOf: downloads.appendingPathComponent("album/deep/two.jpg")))?.count == 90_000 && (try? Data(contentsOf: downloads.appendingPathComponent("note.txt"))) == Data("changed\n".utf8), "download: a folder and a file arrive beside it")
        Preferences.shared.downloadFolder = downloads.path
        select(browser, "note.txt")
        browser.downloadSelected()
        await wait { FileManager.default.fileExists(atPath: downloads.appendingPathComponent("note 2.txt").path) }
        check(asked == 1 && (try? Data(contentsOf: downloads.appendingPathComponent("note.txt"))) == Data("changed\n".utf8) && FileManager.default.fileExists(atPath: downloads.appendingPathComponent("note 2.txt").path), "download: with a folder chosen it goes there, and never over a file that is there")
        await idle()
        check(browser.transfers.rows.first?.words.contains("from aurora-media/campaigns/spring/") == true, "download: a finished download says where it came from")
        // A row dragged to the Finder: the Finder names the place, the app fills it.
        let promised = downloads.appendingPathComponent("dragged-out.txt")
        var promiseAnswer: Error?? = nil
        if let entry = browser.model.shown.first(where: { $0.name == "note.txt" }) {
            browser.files.onPromise?(entry, promised) { promiseAnswer = .some($0) }
        }
        await wait { promiseAnswer != nil }
        check(promiseAnswer.map { $0 == nil } == true && (try? Data(contentsOf: promised)) == Data("changed\n".utf8), "drag out: a row dragged to the Finder is fetched to the place the Finder chose")
        let elsewhere = downloads.appendingPathComponent("elsewhere", isDirectory: true)
        try? FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let promisedFolder = elsewhere.appendingPathComponent("album", isDirectory: true)
        promiseAnswer = nil
        if let entry = browser.model.shown.first(where: { $0.name == "album" }) {
            browser.files.onPromise?(entry, promisedFolder) { promiseAnswer = .some($0) }
        }
        await wait { promiseAnswer != nil }
        check(promiseAnswer.map { $0 == nil } == true && (try? Data(contentsOf: promisedFolder.appendingPathComponent("deep/two.jpg")))?.count == 90_000, "drag out: a folder dragged to the Finder arrives with what it holds")
        await idle()
        TransferManager.shared.clearFinished()
        check(browser.transfers.rows.isEmpty, "transfers: Clear empties the panel of what is over")
        browser.toggleTransfers()
        check(!browser.showsTransfers, "transfers: the panel can be put away")

        // MARK: Preview

        await go(browser, media, "notes/")
        select(browser, "readme.txt")
        browser.preview()
        await browser.previewed()
        check(browser.previewItems.count == 1 && (try? String(contentsOf: browser.previewItems[0], encoding: .utf8)) == "Made up for the checks.\n", "preview: the file is fetched to be looked at")
        check(browser.previewItems.first?.path.hasPrefix(App.previews.path) == true && browser.previewItems.first?.lastPathComponent == "readme.txt", "preview: it is kept in the previews folder under its own name")
        let fetches = server.requests(with: "notes/readme.txt")
        browser.preview()
        await browser.previewed()
        check(server.requests(with: "notes/readme.txt") == fetches, "preview: looking again does not fetch again")
        select(browser, "huge.bin")
        browser.preview()
        await browser.previewed()
        check(browser.model.notice?.bad == true && browser.status.notice.contains("too big to preview"), "preview: a very large file is not fetched just to be looked at")

        // MARK: Very large folders

        server.makeBucket("aurora-logs")
        for index in 0..<2_500 { server.put("aurora-logs", String(format: "2026/line-%05d.log", index), Data(), saidSize: Int64(index)) }
        server.clearLog()
        await go(browser, "aurora-logs", "2026/")
        try? await Task.sleep(nanoseconds: 150_000_000)
        check(browser.model.entries.count == 1_000 && browser.model.hasMore && !browser.model.isLoadingMore, "paging: a long folder shows its first thousand and waits")
        check(server.requests(with: "list-type=2") == 1, "paging: one request was made, and no more until asked")
        check(browser.status.summary == "First 1,000 items" && !browser.status.moreButton.isHidden && !browser.status.allButton.isHidden && browser.status.stopButton.isHidden, "paging: the count says it is only the first, and Load More and Load All are offered")
        browser.status.moreButton.press()
        await settle(browser)
        check(browser.model.entries.count == 2_000 && browser.model.hasMore && server.requests(with: "continuation-token=") == 1, "paging: Load More fetches the next thousand, carrying on where the last stopped")
        // A filter narrows what is listed; reaching the end of what matches fetches nothing.
        browser.model.filter = "line-0199"
        await settle(browser)
        browser.files.table.scrollRowToVisible(browser.files.table.numberOfRows - 1)
        try? await Task.sleep(nanoseconds: 150_000_000)
        check(browser.model.entries.count == 2_000 && browser.status.summary == "10 of the first 2,000 items", "paging: with a filter on, the end of the matches fetches nothing more")
        browser.model.filter = ""
        await settle(browser)
        // Scrolling to the end of the list fetches the rest.
        browser.files.table.scrollRowToVisible(1_999)
        await wait(5) { browser.model.entries.count == 2_500 && !browser.model.isLoadingMore }
        await settle(browser)
        check(browser.model.entries.count == 2_500 && !browser.model.hasMore && browser.status.moreButton.isHidden && browser.status.allButton.isHidden, "paging: scrolling to the end fetches the next page, after which there is no more to load")
        check(browser.status.summary == "2,500 items" && browser.files.table.numberOfRows == 2_500, "paging: the count and the rows agree")
        check(names(browser).first == "line-00000.log" && names(browser).last == "line-02499.log", "paging: the order holds across pages")
        // Load All goes to the end by itself, and Stop holds it where it is.
        server.with { $0.delay = 0.25 }
        browser.reload()
        await settle(browser)
        browser.status.allButton.press()
        check(browser.model.isLoadingMore && !browser.status.stopButton.isHidden && browser.status.moreButton.isHidden && browser.status.summary == "1,000 items so far", "paging: while Load All runs, Stop is offered and the count says so far")
        try? await Task.sleep(nanoseconds: 80_000_000)
        browser.status.stopButton.press()
        check(!browser.model.isLoadingMore && browser.model.hasMore && browser.status.stopButton.isHidden && !browser.status.moreButton.isHidden, "paging: Stop ends the listing at once and offers the rest again")
        // The request that was on its way when Stop was pressed still reaches the server; none follows it.
        try? await Task.sleep(nanoseconds: 400_000_000)
        let askedAtStop = server.requests(with: "list-type=2")
        try? await Task.sleep(nanoseconds: 700_000_000)
        check(browser.model.entries.count == 1_000 && server.requests(with: "list-type=2") == askedAtStop && browser.status.summary == "First 1,000 items", "paging: after Stop nothing more is asked of the server and what was listed stays")
        server.with { $0.delay = 0 }
        browser.loadAll()
        await wait(5) { !browser.model.hasMore && !browser.model.isLoadingMore }
        await settle(browser)
        check(browser.model.entries.count == 2_500 && browser.status.summary == "2,500 items" && names(browser).last == "line-02499.log", "paging: Load All after a stop carries on to the end, with nothing listed twice")

        // MARK: Keys that may only see one folder

        server.with {
            $0.denyListBuckets = true
            $0.scope = (media, spring)
        }
        var narrow = Demo.connection(server, name: "Spring only", start: "")
        try? store.save(narrow, secret: Secret(secretKey: server.secretKey, sessionToken: nil))
        browser.open(store.connection(narrow.id) ?? narrow)
        await settle(browser)
        check(!browser.state.isHidden && browser.state.title == "Can't list buckets", "scoped keys: with no folder given, the refusal to list buckets is explained")
        check(browser.state.button.title == "Open Bucket…", "scoped keys: and the way on is offered")
        browser.state.button.press()
        let asking = browser.overlay.card as? TextCard
        check(asking != nil && asking?.input.placeholder == "bucket or bucket/folder", "scoped keys: Open Bucket… asks for the bucket's name")
        asking?.input.stringValue = "aurora-media/campaigns/spring/"
        asking?.confirm()
        await wait { browser.model.location.prefix == spring }
        await settle(browser)
        check(browser.model.phase == .loaded && names(browser).contains("hero-banner.png"), "scoped keys: the folder they may see opens from the typed name")
        check(store.connection(narrow.id)?.buckets == [media], "scoped keys: the bucket opened by name is kept with the connection")
        browser.goUp()
        await settle(browser)
        check(!browser.state.isHidden && browser.state.title == "Access denied", "scoped keys: the folder above is refused, and says so")
        browser.model.go(to: Location())
        await settle(browser)
        check(browser.model.phase == .loaded && names(browser) == [media] && browser.status.notice.contains("can't list buckets"), "scoped keys: where the list of buckets would be, the ones opened by name stand in")
        select(browser, media)
        check(browser.contextMenu()?.items.contains { $0.title == "Forget Bucket" } == true, "scoped keys: a bucket kept by name can be forgotten")
        browser.model.forget(bucket: media)
        await settle(browser)
        check(store.connection(narrow.id)?.buckets.isEmpty == true && browser.state.title == "Can't list buckets", "scoped keys: forgetting it leaves the plain refusal again")
        narrow.start = "aurora-media/campaigns/spring"
        try? store.save(narrow, secret: nil)
        server.clearLog()
        browser.open(store.connection(narrow.id) ?? narrow)
        await settle(browser)
        check(browser.model.phase == .loaded && browser.model.location.prefix == spring && browser.model.shown.count > 5, "scoped keys: a connection saved with the folder opens straight into it")
        check(!server.requests.isEmpty && server.requests.allSatisfy { $0.contains("prefix=campaigns%2Fspring%2F") }, "scoped keys: nothing outside the folder was asked for")
        check(store.secrets.secret(for: narrow.id)?.secretKey == server.secretKey, "scoped keys: saving without retyping the secret keeps the one there")
        select(browser, "brief.pdf")
        browser.renameSelected()
        (browser.overlay.card as? TextCard)?.input.stringValue = "brief-v2.pdf"
        (browser.overlay.card as? TextCard)?.confirm()
        await wait { server.object(media, spring + "brief-v2.pdf") != nil }
        check(server.object(media, spring + "brief-v2.pdf") != nil && server.object(media, spring + "brief.pdf") == nil, "scoped keys: renaming works inside the folder")
        server.with {
            $0.denyListBuckets = false
            $0.scope = nil
        }

        // MARK: Looking after connections

        check(browser.sidebar.rows.map(\.title) == ["Aurora Studio", "Spring only"], "connections: the sidebar lists them in order")
        browser.edit(store.connection(saved.id) ?? saved)
        let editor = browser.overlay.card as? ConnectionEditor
        check(editor?.secretInput.stringValue == "" && editor?.secretInput.placeholder == "Unchanged" && editor?.accessInput.stringValue == server.accessKey, "connections: editing shows everything but the secret key")
        check(editor?.bucketInput.stringValue == "aurora-media" && editor?.startInput.stringValue == "campaigns", "connections: editing shows the bucket and the folder each in its field")
        editor?.nameInput.stringValue = "Aurora"
        editor?.confirm()
        check(store.connection(saved.id)?.name == "Aurora" && store.secrets.secret(for: saved.id)?.secretKey == server.secretKey, "connections: a new name is saved and the secret key kept")
        browser.duplicate(store.connection(saved.id) ?? saved)
        let copy = store.connections.last
        check(store.connections.count == 3 && copy?.name == "Aurora copy" && copy?.id != saved.id && store.secrets.secret(for: copy?.id ?? "")?.secretKey == server.secretKey, "connections: Duplicate makes a second one with its own copy of the secret")
        if let copy {
            browser.remove(copy)
            card = await prompt(browser)
            check(card?.titleWords == "Delete “Aurora copy”?" && card?.messageWords.contains("Nothing on the server changes.") == true, "connections: deleting one asks first and says what it does not touch")
            card?.press("Delete")
            await wait { store.connections.count == 2 }
            check(store.connections.count == 2 && store.secrets.secret(for: copy.id) == nil, "connections: Delete removes it and its secret key")
        }
        let keysBefore = server.keys(media).count
        browser.remove(store.connection(narrow.id) ?? narrow)
        card = await prompt(browser)
        card?.press("Delete")
        await wait { store.connections.count == 1 }
        check(browser.model.connection == nil && browser.state.title == "Pick a connection" && server.keys(media).count == keysBefore, "connections: deleting the one in use empties the window, not the server")
        browser.sidebar.rows.first?.action?()
        await settle(browser)
        check(browser.model.connection?.id == saved.id && browser.model.phase == .loaded, "connections: clicking one in the sidebar opens it")

        // MARK: Disconnecting

        var openRow = browser.sidebar.rows.first { $0.kind == .connection && $0.connection.id == saved.id }
        check(openRow?.isOpen == true && openRow?.ejectButton.isHidden == false, "disconnect: the open connection has a Disconnect button in the sidebar")
        check(browser.sidebar.rows.filter { $0.kind == .connection && !$0.ejectButton.isHidden }.count == 1, "disconnect: and only that one")
        await go(browser, "aurora-logs", "2026/")
        server.with { $0.delay = 0.25 }
        browser.model.loadMore(all: true)
        try? await Task.sleep(nanoseconds: 60_000_000)
        openRow?.ejectButton.press()
        check(browser.model.connection == nil && browser.model.client == nil && !browser.model.isLoadingMore, "disconnect: the connection is closed at once, in the middle of a listing")
        try? await Task.sleep(nanoseconds: 400_000_000)
        let askedAtLeave = server.requests(with: "list-type=2")
        try? await Task.sleep(nanoseconds: 700_000_000)
        server.with { $0.delay = 0 }
        check(server.requests(with: "list-type=2") == askedAtLeave, "disconnect: nothing more is asked of the server")
        check(browser.state.title == "Pick a connection" && browser.files.table.numberOfRows == 0 && browser.status.summary == "" && browser.status.stopButton.isHidden && browser.status.moreButton.isHidden, "disconnect: the window is empty and says to pick a connection")
        check(store.connections.contains { $0.id == saved.id } && store.secrets.secret(for: saved.id)?.secretKey == server.secretKey, "disconnect: the saved connection and its secret key stay")
        openRow = browser.sidebar.rows.first { $0.kind == .connection && $0.connection.id == saved.id }
        check(openRow?.isOpen == false && openRow?.ejectButton.isHidden == true, "disconnect: the sidebar no longer marks it as open")
        if let waiting = AppDelegate.shared?.newWindow() {
            await settle(waiting)
            check(waiting.model.connection == nil && waiting.overlay.card == nil, "disconnect: a new window does not connect by itself afterwards")
            check(server.requests(with: "list-type=2") == askedAtLeave, "disconnect: and asks nothing of the server")
            waiting.window?.close()
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        browser.sidebar.rows.first?.action?()
        await settle(browser)
        check(browser.model.connection?.id == saved.id && browser.model.phase == .loaded, "disconnect: clicking the connection opens it again")
        browser.disconnect()
        check(browser.model.connection == nil, "disconnect: the menu's Disconnect does the same")
        browser.sidebar.rows.first?.action?()
        await settle(browser)

        // MARK: A second window, settings

        if let second = AppDelegate.shared?.newWindow() {
            let asked = server.requests.count
            await settle(second)
            try? await Task.sleep(nanoseconds: 300_000_000)
            check(second.model.connection == nil && second.model.client == nil && second.overlay.card == nil, "windows: a new window opens no connection by itself, with one open in another window")
            check(second.state.title == "Pick a connection" && second.files.table.numberOfRows == 0, "windows: it says to pick a connection")
            check(server.requests.count == asked, "windows: and asks nothing of the server")
            check(second.sidebar.rows.contains { $0.kind == .connection && $0.connection.id == saved.id }, "windows: the saved connections are listed in it")
            second.showSettings()
            check(second.overlay.card is SettingsCard, "settings: the card opens")
            Preferences.shared.accent = .amber
            check(Look.accent == Accent.amber.rgb, "settings: the colour changes at once")
            Preferences.shared.accent = .blue
            (second.overlay.card as? SettingsCard)?.close()
            second.window?.close()
            try? await Task.sleep(nanoseconds: 50_000_000)
            check(AppDelegate.shared?.browsers.count == 1, "windows: a closed window is let go")
        }
        let written = (try? String(contentsOf: App.home.appendingPathComponent("connections.json"), encoding: .utf8)) ?? ""
        let settings = (try? Data(contentsOf: App.home.appendingPathComponent("settings.plist"))).map { String(decoding: $0, as: UTF8.self) } ?? ""
        check(!written.contains(server.secretKey) && !settings.contains(server.secretKey), "secrets: after all of this, no file of settings holds the secret key")
        await idle()
        window.close()
    }
}
