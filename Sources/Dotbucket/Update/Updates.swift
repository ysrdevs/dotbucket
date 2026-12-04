import AppKit

/// New versions: the daily look for one, and the card that offers it.
@MainActor
enum Updates {
    static let model = UpdateModel()

    /// Called once at launch: looks for a new version once a day while the setting is on.
    static func start() {
        wire()
        // A made-up state asked for by hand is there to be looked at.
        if UpdateModel.demo != nil { show(quietly: false) }
        model.start()
    }

    private static var wired = false

    private static func wire() {
        guard !wired else { return }
        wired = true
        model.present = { show(quietly: $0) }
        model.changed = { refresh() }
        model.blocker = { AppDelegate.shared?.whyNotRestart() }
        model.settle = { proceed in
            guard let delegate = AppDelegate.shared else { return proceed() }
            delegate.settleForRestart(proceed)
        }
        model.restart = { app in
            UpdateInstaller.relaunch(app)
            // Long enough for the card to say what is happening.
            try? await Task.sleep(for: .seconds(0.8))
            await TransferManager.shared.stopAll()
            AppDelegate.shared?.quitForUpdate()
        }
    }

    /// Looks now, because somebody asked, and shows the answer whatever it is. A version already known and
    /// waiting is shown as it stands.
    static func check() {
        wire()
        if model.waiting || model.busy {
            show(quietly: false)
        } else {
            model.check()
        }
    }

    /// The card in whichever window is in front. Nobody having asked, it only comes up where it is in nobody's
    /// way: a window with a form, a question or a file open keeps what it shows, and the sidebar says the rest.
    static func show(quietly: Bool) {
        refresh()
        guard let delegate = AppDelegate.shared else { return }
        if let showing = delegate.browsers.first(where: { $0.updateCard != nil }) {
            showing.updateCard?.render()
            return
        }
        if quietly {
            guard let browser = delegate.frontBrowser, browser.overlay.card == nil else { return }
            browser.showUpdate()
        } else {
            (delegate.frontBrowser ?? delegate.newWindow()).showUpdate()
        }
    }

    /// Every window takes up what the model now says: the open card, and the line in the sidebar.
    static func refresh() {
        for browser in AppDelegate.shared?.browsers ?? [] { browser.refreshUpdate() }
    }

    /// What the sidebar says while a newer version is known and not yet installed.
    static var sidebarWords: String? { words(for: model) }

    static func words(for model: UpdateModel) -> String? {
        guard model.waiting, let version = model.release?.version else { return nil }
        switch model.phase {
        case .downloading, .verifying: return "Updating to \(version)…"
        case .ready: return "Restart to update"
        case .restarting: return "Restarting…"
        default: return "Update to \(version)"
        }
    }
}

/// Whether a newer version is out, and installing it when the person says so.
///
/// Once a day, unless that is switched off in Settings, the app asks GitHub for the newest release. A newer one
/// brings up a card that says what is new; nothing is downloaded until Install is pressed there.
@MainActor
final class UpdateModel {
    enum Phase: Equatable {
        /// Nothing has been asked yet.
        case idle
        case checking
        case current
        /// `release` is newer than this copy.
        case available
        case downloading(Double)
        case verifying
        /// The new copy is checked and waiting beside the app; something stands in the way of restarting now.
        case ready(String)
        /// The new copy is in place and the app is about to start again.
        case restarting
        /// The new version is checked and waiting as a disk image: this copy cannot replace itself.
        case byHand(String)
        case failed(String)
    }

    private(set) var phase: Phase = .idle { didSet { if phase != oldValue { changed() } } }
    private(set) var release: UpdateRelease?
    private(set) var checkedAt: Date?
    /// Shows the update card. `quietly` when nobody asked.
    var present: (_ quietly: Bool) -> Void = { _ in }
    /// Called whenever there is something new to show.
    var changed: () -> Void = {}
    /// Why the app should not restart this moment (a transfer is going, text is unsaved), or nil.
    var blocker: () -> String? = { nil }
    /// Asks about whatever stands in the way of a restart and calls `proceed` once nothing does.
    var settle: (_ proceed: @escaping () -> Void) -> Void = { $0() }

    private var work: Task<Void, Never>?
    private var clock: Task<Void, Never>?
    private var image: URL?
    private var skipped: String?
    private var staged: (app: URL, folder: URL)?

    /// For the checks, which point a model at a feed, an app and an ending of their own, all in a scratch
    /// folder: where the newest release is read from (nil is the usual place), which app is replaced, what the
    /// app inside the image has to satisfy, and what happens once the new copy is in its place.
    var source: URL?
    var destination = Bundle.main.bundleURL
    var rule = UpdateInstaller.requirement
    var running = AppVersion.running
    var restart: @MainActor (URL) async -> Void = { _ in }

    /// A run against a made-up feed saves nothing: not when it last asked, not what was skipped.
    private var temporary: Bool { source != nil || UpdateFeed.override != nil || UpdateModel.demo != nil }

    /// Debug: DOTBUCKET_UPDATE_DEMO=available|long|downloading|verifying|ready|restarting|failed|byhand|current|checking|unreachable
    /// shows that state with a made-up release, for pictures. Nothing is asked and nothing can be installed.
    static let demo = App.environment["DOTBUCKET_UPDATE_DEMO"] ?? (App.environment["DOTBUCKET_DEMO"] == "update" ? "available" : nil)
    /// A test run asks GitHub nothing by itself: it reads a made-up feed or none at all.
    static let offline = App.scratchHome != nil && UpdateFeed.override == nil
    private static let every: TimeInterval = 86_400

    init() {
        let preferences = Preferences.shared
        checkedAt = temporary ? nil : preferences.note("updateCheckedAt") as? Date
        skipped = temporary ? nil : preferences.note("updateSkipped") as? String
        if let demo = Self.demo { showDemo(demo) }
    }

    /// A newer version is known and has not been installed.
    var waiting: Bool {
        guard release != nil else { return false }
        switch phase {
        case .idle, .checking, .current: return false
        default: return true
        }
    }

    /// Downloading, checking or restarting: not the moment to ask again.
    var busy: Bool {
        switch phase {
        case .downloading, .verifying, .restarting: return true
        default: return false
        }
    }

    /// Starts the daily look. The first is a little after launch, so that a Mac that has just woken has its
    /// connection back; one that fails is tried again within the hour. In between there is one sleeping task
    /// and nothing else.
    func start() {
        guard clock == nil, Self.demo == nil, !Self.offline || source?.isFileURL == true else { return }
        let madeUp = source != nil || UpdateFeed.override != nil
        clock = Task { [weak self] in
            try? await Task.sleep(for: .seconds(madeUp ? 1 : 20))
            while !Task.isCancelled {
                guard let self else { return }
                if Preferences.shared.checksForUpdates, self.due, !self.busy, !self.holding, self.phase != .checking { await self.look(asked: false) }
                let wait = self.checkedAt.map { Self.every - Date().timeIntervalSince($0) } ?? 0
                try? await Task.sleep(for: .seconds(min(max(wait, 3600), Self.every)))
            }
        }
    }

    /// Ends the daily look.
    func stop() {
        clock?.cancel()
        clock = nil
    }

    private var due: Bool {
        checkedAt.map { Date().timeIntervalSince($0) >= Self.every } ?? true
    }

    /// A checked copy is waiting for a restart.
    private var holding: Bool {
        if case .ready = phase { return true }
        return false
    }

    /// Asks now, because somebody pressed the button, and shows the answer whatever it is.
    func check() {
        guard !busy, !holding, phase != .checking, Self.demo == nil else { present(false); return }
        present(false)
        Task { await look(asked: true) }
    }

    /// Asks now without anybody having asked: a newer version brings up the card, anything else is silent.
    func lookQuietly() {
        guard !busy, !holding, phase != .checking, Self.demo == nil else { return }
        Task { await look(asked: false) }
    }

    private func look(asked: Bool) async {
        let source = self.source ?? UpdateFeed.source
        if Self.offline, !source.isFileURL {
            if asked { phase = .failed("This is a test run, which does not ask GitHub.") }
            return
        }
        let before = phase
        if asked || !waiting { phase = .checking }
        do {
            let found = try await UpdateFeed.latest(from: source)
            checkedAt = Date()
            if !temporary { Preferences.shared.setNote(checkedAt, for: "updateCheckedAt") }
            if let found, let version = AppVersion(found.version), version > running {
                release = found
                phase = .available
                changed()
                if asked || found.version != skipped { present(!asked) }
                // Debug: with a made-up feed, DOTBUCKET_UPDATE_AUTO=1 presses Install as well, for a test of the whole way.
                if UpdateFeed.override != nil, App.environment["DOTBUCKET_UPDATE_AUTO"] == "1" { install() }
            } else {
                release = nil
                phase = .current
            }
        } catch {
            // A look nobody asked for fails quietly and is tried again later.
            phase = asked ? .failed(error.localizedDescription) : (waiting ? before : .idle)
        }
    }

    /// Downloads the waiting version and checks it. Where the app can replace itself and nothing is in the
    /// way, it then does so and starts again; with a transfer going or text unsaved, the checked copy waits.
    func install() {
        guard let release, work == nil, !holding, Self.demo == nil else { return }
        phase = .downloading(0)
        let destination = destination, rule = rule, running = running
        work = Task { [weak self] in
            do {
                let prepared = try await UpdateInstaller.prepare(release, destination: destination, running: running, rule: rule) { step in
                    Task { @MainActor in self?.report(step) }
                }
                guard let self else { return }
                self.work = nil
                switch prepared {
                case .byHand(let image, let why):
                    self.image = image
                    self.phase = .byHand(why)
                case .staged(let app, let folder):
                    guard !Task.isCancelled else {
                        try? FileManager.default.removeItem(at: folder)
                        self.phase = .available
                        return
                    }
                    self.staged = (app, folder)
                    if let why = self.blocker() {
                        self.phase = .ready(why)
                    } else {
                        await self.finish()
                    }
                }
            } catch {
                guard let self else { return }
                self.work = nil
                self.phase = error is CancellationError ? .available : .failed(error.localizedDescription)
            }
        }
    }

    /// Restart Now on a copy that waits: asks about what is in the way, then goes on.
    func restartNow() {
        guard holding, staged != nil else { return }
        settle { [weak self] in
            Task { await self?.finish() }
        }
    }

    /// Puts the checked copy in place and starts the app again.
    private func finish() async {
        guard let staged else { return }
        self.staged = nil
        phase = .restarting
        do {
            try UpdateInstaller.swap(staged: staged.app, work: staged.folder, destination: destination)
        } catch {
            try? FileManager.default.removeItem(at: staged.folder)
            phase = .failed("The new copy could not be put in place: \(error.localizedDescription)")
            return
        }
        await restart(destination)
    }

    /// The app is quitting with a checked copy waiting: it goes in now, and the next start is the new version.
    func finishOnQuit() {
        guard holding, let staged else { return }
        self.staged = nil
        try? UpdateInstaller.swap(staged: staged.app, work: staged.folder, destination: destination)
    }

    private func report(_ step: UpdateInstaller.Step) {
        guard work != nil else { return }
        switch step {
        case .downloading(let fraction):
            if case .downloading(let shown) = phase, fraction - shown < 0.01, fraction < 1 { return }
            if case .downloading = phase { phase = .downloading(fraction) }
        case .checking:
            if case .downloading = phase { phase = .verifying }
        }
    }

    /// Stops a download or a check of one.
    func cancel() {
        work?.cancel()
    }

    /// Not this version: the daily look stops bringing it up. Asking by hand still finds it.
    func skip() {
        guard let release, !busy, !holding else { return }
        skipped = release.version
        if !temporary { Preferences.shared.setNote(release.version, for: "updateSkipped") }
    }

    /// Opens the checked disk image, for a copy that cannot replace itself.
    func openImage() {
        if let image, !App.isHeadless { NSWorkspace.shared.open(image) }
    }

    func openPage() {
        if !App.isHeadless { NSWorkspace.shared.open(release?.page ?? UpdateFeed.releasesPage) }
    }

    // MARK: Made-up states

    static let demoNotes = """
    Long folders, and a way out of them.

    ## New

    - **Disconnect** with ⌘E, or the eject button beside the open connection.
    - A folder shows its first thousand items. Scroll on, or press `Load All`.
    - **Open Bucket…** for keys that may not list buckets.

    ## Fixed

    - A listing no longer goes on without end in a folder of a million files.
    """

    static let demoLongNotes = """
    The biggest update yet: more kinds of server, a better editor, and a good deal of polish.

    ## New

    - **Disconnect** with ⌘E, or the eject button beside the open connection.
    - A folder shows its first thousand items. Scroll on, or press `Load All`; `Stop` ends a long listing.
    - **Open Bucket…** for keys that may not list buckets. A bucket opened that way is remembered.
    - The S3 form asks for a bucket and a folder in it.
    - Share links can last a month.

    ## Better

    - Listings of very large folders arrive about twice as fast.
    - The editor remembers where you were in a file you open again.
    - Dragging several folders out keeps them in the order they were chosen in.
        - This holds for the Finder and for the desktop.
    - Quick Look opens from the keyboard with the space bar.

    ## Fixed

    1. A listing no longer goes on without end in a folder of a million files.
    2. Files renamed on the server are followed to their new names.
    3. A download that was paused goes on from where it stopped.

    ### For the command line

    ```
    open -a Dotbucket
    DOTBUCKET_HOME=$(mktemp -d) Dotbucket --self-test update
    ```

    Thanks to everybody who wrote in. More at [the release page](https://example.com/releases).
    """

    private func showDemo(_ state: String) {
        release = UpdateRelease(version: "9.9", notes: state == "long" ? Self.demoLongNotes : Self.demoNotes, page: UpdateFeed.releasesPage, image: UpdateFeed.releasesPage, size: 5_806_230)
        switch state {
        case "downloading": phase = .downloading(0.43)
        case "verifying": phase = .verifying
        case "ready": phase = .ready("2 transfers are still going.")
        case "restarting": phase = .restarting
        case "failed": phase = .failed(UpdateError.signature.localizedDescription)
        case "byhand": phase = .byHand("it may not change the folder it is in")
        case "current": release = nil; phase = .current
        case "checking": release = nil; phase = .checking
        case "unreachable": release = nil; phase = .failed(UpdateError.unreachable.localizedDescription)
        default: phase = .available
        }
    }
}
