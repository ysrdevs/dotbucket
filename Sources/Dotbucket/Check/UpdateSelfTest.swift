import AppKit

/// `Dotbucket --self-test update`: versions, GitHub's answer, the notes, the card, and the signature rule.
///
/// It also runs whole installs, on copies of this app made in the scratch folder: fetch (from a file), check,
/// put in place. The disk image is made on the spot from this copy, or given with
/// DOTBUCKET_UPDATE_TEST_IMAGE=<a Dotbucket disk image>. An image Apple has notarized goes through under the
/// real rule. One that Apple has never seen has to be refused under it; the steps after the check are then
/// tried under a stand-in rule that only asks for the app's identifier. The app this runs from is never
/// touched, nothing is started, and nothing is asked of the network.
@MainActor
enum UpdateSelfTest {
    /// A rule for the checks alone: Dotbucket by its identifier, whoever signed it.
    private static let standIn = "identifier \"\(App.bundleID)\""

    private static func check(_ ok: Bool, _ what: String) { SelfTest.check(ok, "update: " + what) }

    static func run() async {
        versions()
        feed()
        notes()
        await model()
        let fm = FileManager.default
        let scratch = App.home.appendingPathComponent("UpdateTest-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        await dailyLook(scratch)
        await card(scratch)
        settings()
        await windows()
        signatures(scratch)
        if let image = App.environment["DOTBUCKET_UPDATE_TEST_IMAGE"] {
            await install(from: image, scratch: scratch)
        } else if let image = makeImage(scratch) {
            await install(from: image, scratch: scratch)
        } else {
            check(false, "a disk image of this copy could be made")
        }
    }

    /// What GitHub says the newest version is, and whether this copy would offer it, in one line. Asks;
    /// installs nothing and remembers nothing.
    static func answer() async -> String {
        let mine = "this copy \(AppVersion.running)"
        do {
            guard let release = try await UpdateFeed.latest() else {
                return "newest none · \(mine) · nothing has been published yet"
            }
            let newer = AppVersion(release.version).map { $0 > AppVersion.running } ?? false
            let size = release.size.map { " · \(Words.size($0))" } ?? ""
            return "newest \(release.version) · \(mine) · \(newer ? "would be offered" : "nothing to offer")\(size) · \(release.image.absoluteString)"
        } catch {
            return "newest unknown · \(mine) · \(error.localizedDescription)"
        }
    }

    private static func version(_ text: String) -> AppVersion { AppVersion(text)! }

    private static func versions() {
        check(version("2.10") > version("2.9"), "2.10 comes after 2.9")
        check(version("1.0.1") > version("1.0"), "1.0.1 comes after 1.0")
        check(version("2.0.10") > version("2.0.9"), "2.0.10 comes after 2.0.9")
        check(version("v2.1") == version("2.1.0"), "v2.1 is 2.1.0")
        check(!(version("1.0") > version("1.0")) && !(version("1.0") > version("1.0.0")), "1.0 is not newer than itself")
        check(version("10.0") > version("9.9.9"), "10.0 comes after 9.9.9")
        check(AppVersion("latest") == nil && AppVersion("2.0-beta") == nil && AppVersion("") == nil && AppVersion("1..2") == nil && AppVersion("1.2.3.4.5") == nil, "a tag that is not a version is refused")
        check(AppVersion.running.description == App.version, "this copy knows its own version (\(AppVersion.running))")
    }

    private static func canned(tag: String = "v1.1", asset: String = "https://github.com/ysrdevs/dotbucket/releases/download/v1.1/Dotbucket-1.1.dmg", name: String = "Dotbucket-1.1.dmg", size: Int64 = 5_806_230) -> Data {
        Data("""
        {"tag_name":"\(tag)","name":"Dotbucket 1.1","draft":false,"prerelease":false,"html_url":"https://github.com/ysrdevs/dotbucket/releases/tag/v1.1",
         "body":"Lighter.\\r\\n\\r\\n## Fixed\\r\\n\\r\\n- One thing.\\r\\n\\r\\n## Install\\r\\n\\r\\nDownload the image below.\\r\\n\\r\\n## Checksum\\r\\n\\r\\nabc",
         "assets":[{"name":"notes.txt","browser_download_url":"https://example.com/notes.txt","size":3},{"name":"\(name)","browser_download_url":"\(asset)","size":\(size)}]}
        """.utf8)
    }

    private static func feed() {
        let parsed = UpdateFeed.parse(canned(), localFiles: false)
        check(parsed?.version == "1.1" && parsed?.image.lastPathComponent == "Dotbucket-1.1.dmg" && parsed?.size == 5_806_230, "GitHub's answer gives the version, the image and its size")
        check(parsed?.notes == "Lighter.\n\n## Fixed\n\n- One thing.", "the notes stop before Install")
        check(parsed?.page.absoluteString == "https://github.com/ysrdevs/dotbucket/releases/tag/v1.1", "and the release's page")
        check(UpdateFeed.parse(canned(asset: "http://example.com/Dotbucket-1.1.dmg"), localFiles: false) == nil, "an image that does not come over HTTPS is refused")
        check(UpdateFeed.parse(canned(asset: "file:///tmp/Dotbucket-1.1.dmg"), localFiles: false) == nil && UpdateFeed.parse(canned(asset: "file:///tmp/Dotbucket-1.1.dmg"), localFiles: true) != nil, "a local image is refused unless the feed is a local one")
        check(UpdateFeed.parse(canned(name: "Dotbucket-1.1.zip"), localFiles: false) == nil, "a release with no disk image is refused")
        check(UpdateFeed.parse(canned(tag: "nightly"), localFiles: false) == nil, "a release whose tag is not a version is refused")
        let text = String(decoding: canned(), as: UTF8.self)
        let draft = Data(text.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true").utf8)
        let early = Data(text.replacingOccurrences(of: "\"prerelease\":false", with: "\"prerelease\":true").utf8)
        check(UpdateFeed.parse(draft, localFiles: false) == nil && UpdateFeed.parse(early, localFiles: false) == nil, "a draft or a pre-release is refused")
        check(UpdateFeed.parse(Data("{\"message\":\"Not Found\"}".utf8), localFiles: false) == nil && UpdateFeed.parse(Data("<html>".utf8), localFiles: false) == nil, "an answer that is not a release is refused")
        check(UpdateFeed.source.absoluteString == "https://api.github.com/repos/ysrdevs/dotbucket/releases/latest" || UpdateFeed.override != nil, "the question goes to GitHub's latest release of \(App.repository)")
    }

    private static func notes() {
        typealias Block = UpdateNotes.Block
        let blocks = UpdateNotes.blocks("Lighter.\n\n## New\n\n- **One** thing\n  that runs on.\n- Another, with `code`.\n  - Inside it.\n\n1. First\n2. Second\n\n```\nopen -a Dotbucket\n```\n<!-- a note to self -->\n---\n> Said")
        let wanted: [Block] = [
            .paragraph("Lighter."), .heading(2, "New"),
            .entry(level: 0, marker: nil, text: "**One** thing that runs on."), .entry(level: 0, marker: nil, text: "Another, with `code`."), .entry(level: 1, marker: nil, text: "Inside it."),
            .entry(level: 0, marker: "1.", text: "First"), .entry(level: 0, marker: "2.", text: "Second"),
            .code("open -a Dotbucket"), .rule, .quote("Said"),
        ]
        check(blocks == wanted, "release notes are read as headings, lists, code, rules and quotations")
        if blocks != wanted { print("     got \(blocks)") }

        let plain = UpdateNotes.inline("**Bold**, *slanted*, `code_here`, snake_case, 2 * 3, a [link](https://example.com/a) and ~~gone~~.", font: Look.font(13), color: Look.label, accent: Look.accent)
        check(plain.string == "Bold, slanted, \u{200A}code_here\u{200A}, snake_case, 2 * 3, a link and gone.", "the marks of Markdown are taken out of the words")
        if !plain.string.hasPrefix("Bold, slanted") { print("     got \(plain.string)") }
        let bold = plain.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let regular = plain.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
        check(bold != nil && bold != regular, "bold words are set bold")
        let linked = (plain.string as NSString).range(of: "link")
        check((plain.attribute(.link, at: linked.location, effectiveRange: nil) as? URL)?.absoluteString == "https://example.com/a", "a link keeps where it leads")
        let unsafe = UpdateNotes.inline("[here](javascript:alert(1)) and [there](file:///etc/hosts)", font: Look.font(13), color: Look.label, accent: Look.accent)
        var links = 0
        unsafe.enumerateAttribute(.link, in: NSRange(location: 0, length: unsafe.length)) { value, _, _ in if value != nil { links += 1 } }
        check(links == 0, "only links to https pages can be clicked")
        let whole = UpdateNotes.render(UpdateModel.demoLongNotes)
        check(whole.length > 400 && !whole.string.contains("**") && !whole.string.contains("##") && !whole.string.contains("```"), "a long release is set without a mark left in it")
    }

    private static func model() async {
        // This run has a scratch home and no made-up feed, so nothing here may ask GitHub.
        guard UpdateFeed.override == nil, UpdateModel.demo == nil else {
            print("     the model's checks are left out with a made-up feed or state")
            return
        }
        check(UpdateModel.offline, "a test run does not ask GitHub by itself")
        let model = UpdateModel()
        var shown: [Bool] = []
        model.present = { shown.append($0) }
        model.start()
        model.check()
        for _ in 0..<50 where model.phase == .idle || model.phase == .checking { try? await Task.sleep(for: .milliseconds(20)) }
        var said = ""
        if case .failed(let why) = model.phase { said = why }
        check(shown == [false] && said.contains("test run"), "asked by hand in a test run, the card comes up and says so")
        check(!model.waiting && !model.busy && model.release == nil, "and nothing is offered")

        let preferences = Preferences.shared
        let moment = Date(timeIntervalSince1970: 1_800_000_000)
        preferences.setNote(moment, for: "updateCheckedAt")
        preferences.setNote("9.9", for: "updateSkipped")
        let again = UpdateModel()
        check(again.checkedAt == moment, "when the last look was is remembered")
        preferences.setNote(nil, for: "updateCheckedAt")
        preferences.setNote(nil, for: "updateSkipped")
    }

    private static func settle(_ seconds: Double, until done: () -> Bool) async {
        for _ in 0..<Int(seconds * 50) where !done() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The look nobody asks for, against feeds written into the scratch folder.
    private static func dailyLook(_ scratch: URL) async {
        guard UpdateFeed.override == nil, UpdateModel.demo == nil else { return }
        let newer = scratch.appendingPathComponent("newer.json")
        let same = scratch.appendingPathComponent("same.json")
        try? canned(tag: "v99.0").write(to: newer)
        try? canned(tag: "v\(App.version)").write(to: same)
        let preferences = Preferences.shared
        let wanted = preferences.checksForUpdates
        defer { if preferences.checksForUpdates != wanted { preferences.checksForUpdates = wanted } }

        check(preferences.checksForUpdates, "looking once a day is on until somebody switches it off")
        if !preferences.checksForUpdates { preferences.checksForUpdates = true }
        let model = UpdateModel()
        model.source = newer
        var shown: [Bool] = []
        model.present = { shown.append($0) }
        model.start()
        await settle(4) { model.phase == .available }
        check(model.phase == .available && model.release?.version == "99.0" && shown == [true], "the daily look finds a newer release by itself and brings the card up quietly")
        check(model.checkedAt.map { Date().timeIntervalSince($0) < 10 } ?? false && preferences.note("updateCheckedAt") == nil, "it notes when it looked, and a made-up feed leaves no trace in the settings")
        check(Updates.words(for: model) == "Update to 99.0", "the sidebar says there is one")
        model.skip()
        model.lookQuietly()
        try? await Task.sleep(for: .milliseconds(300))
        check(shown == [true] && model.phase == .available, "a skipped version is not brought up again by a look nobody asked for")
        model.check()
        await settle(2) { shown.count >= 3 }
        check(shown == [true, false, false] && model.phase == .available, "asking by hand still finds it")
        model.stop()

        let level = UpdateModel()
        level.source = same
        var levelShown: [Bool] = []
        level.present = { levelShown.append($0) }
        level.lookQuietly()
        await settle(2) { level.phase == .current }
        check(level.phase == .current && levelShown.isEmpty && !level.waiting && Updates.words(for: level) == nil, "a release of the version that is running is nothing to offer")

        let broken = UpdateModel()
        broken.source = scratch.appendingPathComponent("missing.json")
        var brokenShown: [Bool] = []
        broken.present = { brokenShown.append($0) }
        broken.lookQuietly()
        try? await Task.sleep(for: .milliseconds(300))
        check(broken.phase == .idle && brokenShown.isEmpty && broken.checkedAt == nil, "a look nobody asked for that fails says nothing, and is not counted as a look")
        broken.check()
        await settle(2) { if case .failed = broken.phase { return true } else { return false } }
        check(broken.phase == .failed(UpdateError.unreachable.localizedDescription) && brokenShown == [false], "the same failure by hand is said plainly")

        preferences.checksForUpdates = false
        let off = UpdateModel()
        off.source = newer
        var offShown: [Bool] = []
        off.present = { offShown.append($0) }
        off.start()
        try? await Task.sleep(for: .milliseconds(1800))
        check(off.phase == .idle && offShown.isEmpty, "with the setting off, nothing is looked for")
        off.stop()
    }

    /// What the card says and offers as the model goes from one state to the next.
    private static func card(_ scratch: URL) async {
        guard UpdateFeed.override == nil, UpdateModel.demo == nil else { return }
        let newer = scratch.appendingPathComponent("card-newer.json")
        let same = scratch.appendingPathComponent("card-same.json")
        try? canned(tag: "v99.0").write(to: newer)
        try? canned(tag: "v\(App.version)").write(to: same)

        let model = UpdateModel()
        model.source = newer
        let card = UpdateCard(model: model)
        model.changed = { card.render() }
        check(card.titleWords == "Looking for a new version…" && card.buttonTitles == ["Close"] && card.notesWords.isEmpty, "before an answer the card says it is looking")
        let small = card.cardSize.height
        model.check()
        await settle(3) { model.phase == .available }
        check(card.titleWords == "\(App.name) 99.0 is out" && card.subWords.contains(App.version) && card.subWords.contains("5.8 MB"), "a newer release is named, with the version that is running and the size of the download (\(card.subWords))")
        check(card.buttonTitles == ["Install", "Later", "Skip This Version"], "it offers Install, Later and Skip This Version")
        check(card.notesWords.contains("One thing.") && card.notesWords.contains("Fixed") && !card.notesWords.contains("##") && !card.notesWords.contains("Download the image"), "and shows what is new, set in type, without the Install part")
        check(card.cardSize.height > small + 60, "the card is taller with notes to show")

        let level = UpdateModel()
        level.source = same
        let levelCard = UpdateCard(model: level)
        level.changed = { levelCard.render() }
        level.check()
        await settle(3) { level.phase == .current }
        check(levelCard.titleWords == "\(App.name) is up to date" && levelCard.subWords.contains(App.version) && levelCard.buttonTitles == ["Done"], "with nothing newer it says the app is up to date")

        let broken = UpdateModel()
        broken.source = scratch.appendingPathComponent("card-missing.json")
        let brokenCard = UpdateCard(model: broken)
        broken.changed = { brokenCard.render() }
        broken.check()
        await settle(3) { if case .failed = broken.phase { return true } else { return false } }
        check(brokenCard.titleWords == "Could not look for a new version" && brokenCard.messageWords == UpdateError.unreachable.localizedDescription && brokenCard.buttonTitles == ["Try Again", "Close"], "when GitHub cannot be reached it says so and offers to try again")
    }

    private static func settings() {
        let preferences = Preferences.shared
        let wanted = preferences.checksForUpdates
        defer { preferences.checksForUpdates = wanted }
        preferences.checksForUpdates = true
        let card = SettingsCard()
        var asked = 0
        card.onCheck = { asked += 1 }
        check(card.looksDaily, "Settings shows that it looks daily")
        card.press("Never")
        check(!preferences.checksForUpdates && !card.looksDaily, "Never switches the daily look off")
        card.press("Look Daily")
        check(preferences.checksForUpdates && card.looksDaily, "Look Daily switches it on again")
        card.press("Check Now")
        check(asked == 1, "Check Now asks at once")
    }

    /// The card in a window: it comes up when asked for, and keeps out of the way when nobody asked.
    private static func windows() async {
        guard UpdateFeed.override == nil, UpdateModel.demo == nil, let delegate = AppDelegate.shared else { return }
        let menu = MainMenu.make()
        let item = menu.items.first?.submenu?.items.first { $0.title == "Check for Updates…" }
        check(item?.action == #selector(AppDelegate.checkForUpdates), "the app's menu has Check for Updates…")

        let browser = delegate.newWindow()
        browser.overlay.dismiss()
        check(browser.updateCard == nil && browser.sidebar.updateWords == nil && browser.sidebar.updateButton.isHidden, "a window starts with no word of an update")
        Updates.show(quietly: true)
        check(browser.updateCard != nil, "nobody having asked, the card comes up in a window that shows nothing else")
        browser.updateCard?.close()
        check(browser.updateCard == nil && browser.overlay.card == nil, "Close puts it away")
        browser.showSettings()
        Updates.show(quietly: true)
        check(browser.overlay.card is SettingsCard, "but it does not push another card aside")
        delegate.checkForUpdates()
        await settle(2) { browser.updateCard?.titleWords == "Could not look for a new version" }
        check(browser.updateCard?.messageWords.contains("test run") == true, "asked for from the menu, it takes the window and gives the answer")
        check(browser.validateMenuItem(NSMenuItem(title: "Reload", action: #selector(BrowserWindowController.reload), keyEquivalent: "")) == false, "while it is up, the list's commands are off")
        browser.updateCard?.press("Close")
        check(delegate.whyNotRestart() == nil, "with no transfer going and nothing unsaved, nothing stands in the way of a restart")
        var went = false
        delegate.settleForRestart { went = true }
        check(went, "and a restart goes ahead without a question")
        browser.window?.close()
    }

    private static func program(_ app: URL) -> Data {
        (try? Data(contentsOf: app.appendingPathComponent("Contents/MacOS/\(App.name)"))) ?? Data()
    }

    private static func shortVersion(_ app: URL) -> String {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String) ?? "?"
    }

    private static func refusal(_ body: () throws -> Void) -> UpdateError? {
        do { try body() } catch { return error as? UpdateError }
        return nil
    }

    /// Changes one bit in the middle of a file. False when it could not.
    private static func flipBit(in file: URL) -> Bool {
        guard var data = try? Data(contentsOf: file), !data.isEmpty else { return false }
        data[data.count / 2] ^= 0x01
        return (try? data.write(to: file)) != nil
    }

    /// The signature rule, on this copy and on copies of it made in the scratch folder.
    private static func signatures(_ scratch: URL) {
        let fm = FileManager.default
        let own = Bundle.main.bundleURL
        check(UpdateInstaller.whyNotInPlace(URL(fileURLWithPath: "/System/Applications/Calculator.app")) != nil, "a folder that cannot be changed is noticed")
        check(UpdateInstaller.whyNotInPlace(URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/1234/d/Dotbucket.app")) != nil, "so is a copy macOS runs from a temporary place")
        check(UpdateInstaller.requirement.contains("identifier \"\(App.bundleID)\"") && UpdateInstaller.requirement.contains("subject.OU] = \"\(UpdateInstaller.team)\"") && UpdateInstaller.requirement.hasSuffix("and notarized"), "the rule names the app, the developer's team and Apple's notarization")

        // Whatever this copy is, another developer's app must not pass for Dotbucket.
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        check(refusal { try UpdateInstaller.verify(calculator, newerThan: version("0")) } == .signature, "another app is refused")
        check(refusal { try UpdateInstaller.verify(calculator, newerThan: version("0"), rule: standIn) } == .signature, "and refused by its identifier alone")

        guard own.pathExtension == "app" else {
            check(false, "the signature checks need the app bundle, not the bare program")
            return
        }
        let released = UpdateInstaller.satisfies(own, UpdateInstaller.requirement)
        let developerID = UpdateInstaller.satisfies(own, "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(UpdateInstaller.team)\"")
        let notarized = UpdateInstaller.satisfies(own, "notarized")
        print("     this copy: \(released ? "a release" : "not a release") (Developer ID \(developerID ? "yes" : "no"), notarized \(notarized ? "yes" : "no"))")
        let asUpdate = refusal { try UpdateInstaller.verify(own, newerThan: version("0")) }
        check(released ? asUpdate == nil : asUpdate == .signature, released ? "this copy, a release, would be accepted as an update" : "this copy, not signed for release and not notarized, is refused as an update")

        guard UpdateInstaller.satisfies(own, standIn) else {
            check(false, "this copy is signed at all")
            return
        }
        let copy = scratch.appendingPathComponent("Copy/\(own.lastPathComponent)")
        func fresh() -> Bool {
            try? fm.removeItem(at: copy)
            try? fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            return (try? fm.copyItem(at: own, to: copy)) != nil
        }
        // The rule the real one is built on, with the developer and Apple left out: the same check of every
        // file in the copy, which is what the changes below have to trip.
        check(fresh() && refusal { try UpdateInstaller.verify(copy, newerThan: version("0"), rule: standIn) } == nil, "a whole copy passes the check of its files")
        check(refusal { try UpdateInstaller.verify(copy, newerThan: version("99")) } == (released ? .notNewer(shortVersion(own)) : .signature), "the signature is judged before the version")
        check(refusal { try UpdateInstaller.verify(copy, newerThan: version(shortVersion(own)), rule: standIn) } == .notNewer(shortVersion(own)), "a copy of the same version is not newer")
        check(fresh() && flipBit(in: copy.appendingPathComponent("Contents/MacOS/\(App.name)")) && refusal { try UpdateInstaller.verify(copy, newerThan: version("0"), rule: standIn) } == .signature, "a copy with one bit of its program changed is refused")
        check(fresh() && flipBit(in: copy.appendingPathComponent("Contents/Info.plist")) && refusal { try UpdateInstaller.verify(copy, newerThan: version("0"), rule: standIn) } == .signature, "a copy with one bit of its Info.plist changed is refused")
        let stowaway = copy.appendingPathComponent("Contents/MacOS/extra")
        check(fresh() && (try? Data("#!/bin/sh\n".utf8).write(to: stowaway)) != nil && refusal { try UpdateInstaller.verify(copy, newerThan: version("0"), rule: standIn) } == .signature, "a copy with a file added to it is refused")
        try? fm.removeItem(at: copy.deletingLastPathComponent())
    }

    /// A disk image holding a copy of this app, made in the scratch folder. Nil when it could not be made.
    private static func makeImage(_ scratch: URL) -> String? {
        let fm = FileManager.default
        let own = Bundle.main.bundleURL
        guard own.pathExtension == "app" else { return nil }
        let folder = scratch.appendingPathComponent("ImageSource", isDirectory: true)
        let image = scratch.appendingPathComponent("\(App.name)-made.dmg")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.copyItem(at: own, to: folder.appendingPathComponent(own.lastPathComponent))
        } catch {
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["create", "-quiet", "-volname", App.name, "-srcfolder", folder.path, "-format", "UDZO", "-ov", image.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        process.waitUntilExit()
        try? fm.removeItem(at: folder)
        guard process.terminationStatus == 0, fm.fileExists(atPath: image.path) else { return nil }
        print("     the disk image for the installs below was made from this copy")
        return image.path
    }

    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func add(_ step: String) { lock.lock(); seen.append(step); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return seen }
    }

    /// What is in the folder downloads are checked in: nothing, when every one was cleared away.
    private static func leftBehind() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: UpdateInstaller.workRoot.path)) ?? []).filter { $0.hasPrefix("\(App.name)-update-") || $0.hasPrefix("\(App.name)-staged-") }
    }

    private static func word(_ phase: UpdateModel.Phase) -> String {
        switch phase {
        case .idle: return "idle"
        case .checking: return "checking"
        case .current: return "current"
        case .available: return "available"
        case .downloading: return "downloading"
        case .verifying: return "verifying"
        case .ready: return "ready"
        case .restarting: return "restarting"
        case .byHand: return "by hand"
        case .failed: return "failed"
        }
    }

    /// A copy of this app in a folder of its own in the scratch folder, marked so that it is plain afterwards
    /// whether it is still the one there.
    private static func scratchCopy(_ scratch: URL, _ name: String) -> (app: URL, mark: URL)? {
        let fm = FileManager.default
        let own = Bundle.main.bundleURL
        let installed = scratch.appendingPathComponent("\(name)/\(own.lastPathComponent)")
        try? fm.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? fm.copyItem(at: own, to: installed)) != nil else { return nil }
        let mark = installed.appendingPathComponent("Contents/Resources/old-copy")
        try? fm.createDirectory(at: mark.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("old".utf8).write(to: mark)
        return (installed, mark)
    }

    /// The same install as a person would start it: a look by hand, the card following along, Install pressed.
    /// The model is pointed at the scratch feed and a scratch copy, and told not to start anything when it is
    /// done. It runs under the real rule, so an image Apple has not seen ends in a refusal.
    private static func throughTheModel(_ feedFile: URL, scratch: URL) async {
        let fm = FileManager.default
        let own = Bundle.main.bundleURL
        guard let (installed, mark) = scratchCopy(scratch, "Applications 2") else {
            check(false, "a second scratch copy could be made")
            return
        }
        let model = UpdateModel()
        model.source = feedFile
        model.destination = installed
        model.running = version("0.1")
        var restarted: URL?
        model.restart = { restarted = $0 }
        var shown: [Bool] = []
        model.present = { shown.append($0) }
        let card = UpdateCard(model: model)
        var phases: [String] = []
        var titles: [String: String] = [:]
        var barShown = false
        model.changed = {
            let now = word(model.phase)
            if phases.last != now { phases.append(now) }
            card.render()
            titles[now] = card.titleWords
            if now == "downloading" || now == "verifying" { barShown = barShown || card.barIsShown }
        }
        model.check()
        await settle(5) { model.phase == .available }
        check(model.phase == .available && model.release?.version == "99.0" && shown == [false, false], "asked by hand, the model finds the release in the feed and shows it")
        check(Preferences.shared.note("updateCheckedAt") == nil, "a look at a made-up feed is not remembered")
        card.press("Install")
        await settle(90) { !model.busy || restarted != nil }
        if restarted != nil {
            check(phases == ["checking", "available", "downloading", "verifying", "restarting"], "pressing Install goes through download, check and restart (\(phases.joined(separator: ", ")))")
            check(restarted == installed && !fm.fileExists(atPath: mark.path), "and the new copy is where the old one was, with nothing started")
            check(titles["restarting"] == "Restarting" && barShown, "the card shows the bar while it fetches and says when it restarts")
        } else {
            var why = ""
            if case .failed(let said) = model.phase { why = said }
            check(phases == ["checking", "available", "downloading", "verifying", "failed"], "pressing Install goes through download and check, and stops there (\(phases.joined(separator: ", ")))")
            check(why == UpdateError.signature.localizedDescription, "the card says why: \(why)")
            check(card.titleWords == "\(App.name) 99.0 was not installed" && card.messageWords == why && card.buttonTitles == ["Try Again", "Close", "Release Page"], "and offers to try again or to open the release's page")
            check(model.waiting && fm.fileExists(atPath: mark.path) && program(installed) == program(own), "the copy is left as it was and the release is still on offer")
        }
        model.changed = {}
    }

    /// With something in the way of a restart, the checked copy waits: for Restart Now, or for the next quit.
    private static func waitingForRestart(_ feedFile: URL, scratch: URL, rule: String) async {
        let fm = FileManager.default
        for ending in ["restart", "quit"] {
            guard let (installed, mark) = scratchCopy(scratch, "Applications \(ending)") else {
                check(false, "a scratch copy could be made")
                continue
            }
            let model = UpdateModel()
            model.source = feedFile
            model.destination = installed
            model.running = version("0.1")
            model.rule = rule
            var restarted: URL?
            model.restart = { restarted = $0 }
            var asked = 0
            var proceed: (() -> Void)?
            model.blocker = { "2 transfers are still going." }
            model.settle = { asked += 1; proceed = $0 }
            let card = UpdateCard(model: model)
            model.changed = { card.render() }
            model.check()
            await settle(5) { model.phase == .available }
            card.press("Install")
            await settle(90) { !model.busy && model.phase != .available }
            guard model.phase == .ready("2 transfers are still going.") else {
                check(false, "with transfers going, the checked copy waits (\(word(model.phase)))")
                continue
            }
            if ending == "restart" {
                check(restarted == nil && fm.fileExists(atPath: mark.path), "with transfers going, the checked copy waits and the old one stays where it is")
                check(card.titleWords == "\(App.name) 99.0 is ready" && card.subWords == "2 transfers are still going." && card.buttonTitles == ["Restart Now", "Later"], "the card says it is ready, what is in the way, and offers Restart Now")
                check(Updates.words(for: model) == "Restart to update", "and the sidebar says a restart is all it takes")
                model.lookQuietly()
                model.install()
                try? await Task.sleep(for: .milliseconds(200))
                check(model.phase == .ready("2 transfers are still going."), "nothing is fetched a second time while it waits")
                card.press("Restart Now")
                check(asked == 1 && restarted == nil && fm.fileExists(atPath: mark.path), "Restart Now asks about the transfers first")
                proceed?()
                await settle(5) { restarted != nil }
                check(restarted == installed && !fm.fileExists(atPath: mark.path) && model.phase == .restarting, "and after a yes the new copy goes in and the app is started again")
            } else {
                model.finishOnQuit()
                check(restarted == nil && !fm.fileExists(atPath: mark.path) && UpdateInstaller.satisfies(installed, rule), "quitting with a checked copy waiting puts it in place, with nothing started")
                model.finishOnQuit()
                check(UpdateInstaller.satisfies(installed, rule), "and a second quit changes nothing")
            }
        }
    }

    private static func install(from imagePath: String, scratch: URL) async {
        let fm = FileManager.default
        let own = Bundle.main.bundleURL
        guard own.pathExtension == "app" else {
            check(false, "the install test needs the app bundle, not the bare program")
            return
        }
        let ownProgram = program(own)
        let ownChanged = (try? fm.attributesOfItem(atPath: own.path))?[.modificationDate] as? Date
        let folder = scratch.appendingPathComponent("Applications", isDirectory: true)
        let installed = folder.appendingPathComponent(own.lastPathComponent)
        defer { chmod(folder.path, 0o755) }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.copyItem(at: own, to: installed)
        } catch {
            check(false, "the scratch copy could be made (\(error.localizedDescription))")
            return
        }
        // Something only the old copy has, so that it is plain which one is there afterwards.
        let mark = installed.appendingPathComponent("Contents/Resources/old-copy")
        try? fm.createDirectory(at: mark.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("old".utf8).write(to: mark)

        let size = ((try? fm.attributesOfItem(atPath: imagePath))?[.size] as? NSNumber)?.int64Value ?? 0
        let feedFile = scratch.appendingPathComponent("latest.json")
        try? canned(tag: "v99.0", asset: URL(fileURLWithPath: imagePath).absoluteString, name: "Dotbucket-99.0.dmg", size: size).write(to: feedFile)
        let read = try? await UpdateFeed.latest(from: feedFile)
        check(read?.version == "99.0" && read?.image.isFileURL == true && read?.size == size && size > 0, "a local feed is read")
        guard let release = read, size > 0 else { return }

        // A file that is not a disk image.
        let junk = scratch.appendingPathComponent("junk.dmg")
        try? Data((0..<4096).map { _ in UInt8.random(in: 0...255) }).write(to: junk)
        var junkError: UpdateError?
        do { _ = try await UpdateInstaller.prepare(UpdateRelease(version: "99.0", notes: "", page: release.page, image: junk, size: 4096), destination: installed, running: version("0.1"), report: { _ in }) } catch { junkError = error as? UpdateError }
        check(junkError == .image, "a file that is not a disk image is refused")
        var wrongSize = release
        wrongSize.size = size + 1
        var sizeError: UpdateError?
        do { _ = try await UpdateInstaller.prepare(wrongSize, destination: installed, running: version("0.1"), report: { _ in }) } catch { sizeError = error as? UpdateError }
        check(sizeError == .tooBig, "an image that is not the size the feed gave is refused")

        // The real rule first. An image Apple has notarized goes on from here under it.
        var rule = UpdateInstaller.requirement
        var first: UpdateInstaller.Prepared?
        var firstError: UpdateError?
        do { first = try await UpdateInstaller.prepare(release, destination: installed, running: version("0.1"), report: { _ in }) } catch { firstError = error as? UpdateError }
        if case .staged(_, let work)? = first {
            print("     the image is a release: the installs below run under the real rule")
            try? fm.removeItem(at: work)
        } else {
            check(firstError == .signature, "an image Apple has not notarized is refused (\(firstError.map { "\($0)" } ?? "no error"))")
            check(fm.fileExists(atPath: mark.path) && program(installed) == program(own), "and the installed copy is left as it was")
            check(leftBehind().isEmpty, "and nothing of the download is left behind")
            print("     the steps after the check are tried under the stand-in rule")
            rule = standIn
        }

        // An old release must not be put back over a newer copy.
        var notNewer = false
        do { _ = try await UpdateInstaller.prepare(release, destination: installed, running: version("98.0"), rule: rule, report: { _ in }) } catch { if case .notNewer = error as? UpdateError { notNewer = true } }
        check(notNewer, "a version that is not newer is refused")
        check(fm.fileExists(atPath: mark.path), "and the copy is left as it was")

        // A folder the app may not change: the checked image is kept for the person to open.
        chmod(folder.path, 0o555)
        if case .byHand(let image, let why)? = try? await UpdateInstaller.prepare(release, destination: installed, running: version("0.1"), rule: rule, report: { _ in }) {
            check(fm.fileExists(atPath: image.path), "where it cannot replace itself, the checked image is kept (\(why))")
            try? fm.removeItem(at: image.deletingLastPathComponent())
        } else {
            check(false, "where it cannot replace itself, the checked image is kept")
        }
        chmod(folder.path, 0o755)

        // The whole way.
        let steps = Steps()
        do {
            let prepared = try await UpdateInstaller.prepare(release, destination: installed, running: version("0.1"), rule: rule) { step in
                if case .checking = step { steps.add("checking") }
            }
            guard case .staged(let staged, let work) = prepared else {
                check(false, "the image is checked and a copy made ready")
                return
            }
            check(fm.fileExists(atPath: staged.path) && steps.all == ["checking"], "the image is checked and a copy made ready")
            let newVersion = shortVersion(staged)
            let newProgram = program(staged)
            try UpdateInstaller.swap(staged: staged, work: work, destination: installed)
            check(!fm.fileExists(atPath: mark.path) && program(installed) == newProgram && !newProgram.isEmpty && shortVersion(installed) == newVersion, "the new copy takes the old one's place (version \(newVersion))")
            check(!fm.fileExists(atPath: work.path), "the old copy and the working folder are gone")
            check(UpdateInstaller.satisfies(installed, rule), "what was installed still passes the rule it was checked by")
        } catch {
            check(false, "the install goes through (\(error))")
        }

        // The installed copy came out of the image: change one bit of it two ways.
        for (what, path) in [("its program", "Contents/MacOS/\(App.name)"), ("its Info.plist", "Contents/Info.plist")] {
            let copy = scratch.appendingPathComponent("changed.app")
            try? fm.removeItem(at: copy)
            try? fm.copyItem(at: installed, to: copy)
            let changed = flipBit(in: copy.appendingPathComponent(path))
            check(changed && refusal { try UpdateInstaller.verify(copy, newerThan: version("0.1"), rule: rule) } == .signature, "an installed copy with one bit of \(what) changed is refused")
        }

        await throughTheModel(feedFile, scratch: scratch)
        await waitingForRestart(feedFile, scratch: scratch, rule: rule)
        check(leftBehind().isEmpty, "no download or opened image is left behind")
        check(program(own) == ownProgram && ((try? fm.attributesOfItem(atPath: own.path))?[.modificationDate] as? Date) == ownChanged && !fm.fileExists(atPath: own.appendingPathComponent("Contents/Resources/old-copy").path), "the copy this ran from is untouched (\(shortVersion(own)) at \(own.lastPathComponent))")
    }
}
