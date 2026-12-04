import AppKit
import UniformTypeIdentifiers

/// One row of a listing: a bucket, a folder or an object.
struct Entry: Hashable {
    enum Kind { case bucket, folder, object }
    var kind: Kind
    /// A bucket's name, a folder's prefix (ending in a slash) or an object's key.
    var key: String
    var size: Int64 = 0
    var modified: Date?
    var etag = ""
    var storageClass = ""

    var name: String { kind == .bucket ? key : key.keyName }
    var isContainer: Bool { kind != .object }

    /// "Folder", "PNG image", "ZIP archive": what the Finder would call it.
    var kindWords: String {
        switch kind {
        case .bucket: return "Bucket"
        case .folder: return "Folder"
        case .object: return KindWords.of(name)
        }
    }
}

enum KindWords {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: String] = [:]

    static func of(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty { return "Document" }
        lock.lock()
        defer { lock.unlock() }
        if let words = known[ext] { return words }
        let words = UTType(filenameExtension: ext).flatMap { $0.localizedDescription }.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "\(ext.uppercased()) file"
        known[ext] = words
        return words
    }
}

/// A place a window can show: the list of buckets, or a folder of one.
struct Location: Hashable {
    var bucket: String?
    var prefix = ""

    var path: S3Path? { bucket.map { S3Path(bucket: $0, key: prefix) } }
    /// bucket/folder/, as pins are kept. On a file server, where the bucket has no name: /folder/.
    var pin: String { bucket.map { "\($0)/\(prefix)" } ?? "" }
    var name: String { prefix.isEmpty ? (bucket ?? "Buckets") : prefix.keyName }

    /// The place a pin stands for.
    init?(pin: String) {
        guard let slash = pin.firstIndex(of: "/") else { return nil }
        self.init(bucket: String(pin[..<slash]), prefix: String(pin[pin.index(after: slash)...]))
    }

    init(bucket: String? = nil, prefix: String = "") {
        self.bucket = bucket
        self.prefix = prefix
    }
}

enum SortKey: String, CaseIterable {
    case name, size, modified, kind, storageClass
}

/// A question the model needs answered before it goes on.
struct Prompt {
    var title: String
    var message: String
    /// The first is what Return does; the last is the way out.
    var buttons: [String]
    var destructive = false
}

/// Filtering and ordering a listing. Plain functions, so a long listing can be arranged off the main thread.
enum Arranger {
    /// Names compared the way the Finder does it: capitals and small letters alike, and runs of digits by
    /// their value, so file2 comes before file10. Works on bytes prepared once per name.
    static func natural(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        var i = 0, j = 0
        while i < a.count, j < b.count {
            let x = a[i], y = b[j]
            if (0x30...0x39).contains(x), (0x30...0x39).contains(y) {
                var si = i, sj = j
                while si < a.count, a[si] == 0x30 { si += 1 }
                while sj < b.count, b[sj] == 0x30 { sj += 1 }
                var ei = si, ej = sj
                while ei < a.count, (0x30...0x39).contains(a[ei]) { ei += 1 }
                while ej < b.count, (0x30...0x39).contains(b[ej]) { ej += 1 }
                if ei - si != ej - sj { return ei - si < ej - sj }
                while si < ei {
                    if a[si] != b[sj] { return a[si] < b[sj] }
                    si += 1; sj += 1
                }
                i = ei; j = ej
                continue
            }
            if x != y { return x < y }
            i += 1; j += 1
        }
        return a.count - i < b.count - j
    }

    static func arrange(_ entries: [Entry], filter: String, key: SortKey, ascending: Bool) -> [Entry] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        var rows: [(entry: Entry, name: [UInt8], ext: [UInt8])] = []
        rows.reserveCapacity(entries.count)
        for entry in entries {
            let lower = entry.name.lowercased()
            if !needle.isEmpty, !lower.contains(needle) { continue }
            rows.append((entry, Array(lower.utf8), key == .kind ? Array((lower as NSString).pathExtension.utf8) : []))
        }
        rows.sort { a, b in
            // Buckets and folders stay on top whichever way the rest is ordered.
            if a.entry.isContainer != b.entry.isContainer { return a.entry.isContainer }
            var order = 0
            switch key {
            case .name: break
            case .size where !a.entry.isContainer:
                order = a.entry.size == b.entry.size ? 0 : (a.entry.size < b.entry.size ? -1 : 1)
            case .modified:
                let x = a.entry.modified?.timeIntervalSince1970 ?? 0, y = b.entry.modified?.timeIntervalSince1970 ?? 0
                order = x == y ? 0 : (x < y ? -1 : 1)
            case .kind where !a.entry.isContainer:
                order = a.ext == b.ext ? 0 : (a.ext.lexicographicallyPrecedes(b.ext) ? -1 : 1)
            case .storageClass where !a.entry.isContainer:
                order = a.entry.storageClass == b.entry.storageClass ? 0 : (a.entry.storageClass < b.entry.storageClass ? -1 : 1)
            default: break
            }
            if order != 0 { return ascending ? order < 0 : order > 0 }
            if a.name == b.name { return a.entry.key < b.entry.key }
            // Within the same size, date or kind, names always run from A to Z.
            return key == .name && !ascending ? natural(b.name, a.name) : natural(a.name, b.name)
        }
        return rows.map(\.entry)
    }
}

/// What one window shows and does, without any views: where it is, what is listed, and every action on it.
@MainActor
final class BrowserModel {
    enum Phase: Equatable {
        case idle, loading, loaded
        case failed(String, denied: Bool)
    }

    private(set) var connection: Connection?
    private(set) var client: (any Storage)?
    private(set) var location = Location()
    /// Everything loaded so far, in the server's order.
    private(set) var entries: [Entry] = []
    /// What the list shows: filtered and ordered.
    private(set) var shown: [Entry] = []
    private(set) var phase = Phase.idle
    /// More pages are being fetched behind the first.
    private(set) var isLoadingMore = false
    /// The listing stopped at the limit; there is more on the server.
    private(set) var hasMore = false
    /// What a long action is doing, in a word or two.
    private(set) var activity: String? { didSet { if activity != oldValue { onState?() } } }
    /// The outcome of the last action, good or bad.
    private(set) var notice: (text: String, bad: Bool)? { didSet { onState?() } }

    var filter = "" { didSet { if filter != oldValue { arrange() } } }
    private(set) var sortKey = SortKey(rawValue: Preferences.shared.sortColumn) ?? .name
    private(set) var ascending = Preferences.shared.sortAscending

    /// The list changed.
    var onListing: (() -> Void)?
    /// Where the window is, or what it is doing, changed.
    var onState: (() -> Void)?
    /// Asks the user; gives back the index of the button, or nil for the way out.
    var ask: (Prompt) async -> Int? = { _ in nil }
    /// Keys to select once they are listed.
    var selectWhenListed: Set<String> = []

    /// How many pages a folder loads by itself before it waits to be asked for more. One page is a thousand
    /// items: a folder of a million is not listed whole just because it was opened.
    var pageLimit = 1
    /// The buckets could not be listed with these keys; the ones opened before stand in for the list.
    private(set) var bucketsDenied = false

    private var history: [Location] = []
    private var cursor = -1
    private var generation = 0
    private var loader: Task<Void, Never>?
    private var nextToken: String?
    private var arranging = false
    private var arrangeAgain = false
    private var watcher: NSObjectProtocol?

    init() {
        watcher = NotificationCenter.default.addObserver(forName: .transferFinished, object: nil, queue: nil) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let transfer = note.object as? Transfer, transfer.kind == .upload, transfer.client === self.client else { return }
                // Something arrived in the folder on show, or in a folder of it.
                if transfer.remote.bucket == self.location.bucket, transfer.remote.key.hasPrefix(self.location.prefix) {
                    self.reload(quiet: true)
                }
            }
        }
    }

    deinit {
        if let watcher { NotificationCenter.default.removeObserver(watcher) }
    }

    // MARK: Where

    /// What the store on show can do.
    var traits: StoreTraits { client?.traits ?? .s3 }
    /// A file server: one tree of folders and no buckets.
    var isFlat: Bool { client?.traits.hasBuckets == false }
    /// The folder a file server put this user in, once it has said.
    private var serverHome: String?

    /// The place a connection opens at.
    var home: Location {
        if isFlat { return Location(bucket: "", prefix: connection?.startPath?.key ?? serverHome ?? "") }
        guard let start = connection?.startPath else { return Location() }
        return Location(bucket: start.bucket, prefix: start.key)
    }

    /// A connection tied to a bucket does not go above it.
    var floor: String? { isFlat ? nil : connection?.startPath?.bucket }

    /// Where the window is, as text.
    var locationText: String {
        guard let client else { return "" }
        return client.text(bucket: location.bucket, key: location.prefix)
    }

    /// What a path looks like on this store, to show where one is typed.
    var pathHint: String {
        guard let client else { return "s3://bucket/folder" }
        return client.traits.hasBuckets ? "\(client.traits.scheme)://bucket/folder" : "/folder/folder"
    }

    func open(_ connection: Connection) {
        self.connection = connection
        client = ConnectionStore.shared.client(for: connection.id)
        history = []
        cursor = -1
        filter = ""
        notice = nil
        serverHome = nil
        bucketsDenied = false
        Preferences.shared.lastConnection = connection.id
        guard client != nil else {
            generation += 1
            loader?.cancel()
            location = home
            entries = []
            shown = []
            phase = .failed(connection.kind == .s3 ? "The secret key is missing. Edit the connection." : "The password is missing. Edit the connection.", denied: false)
            onListing?()
            onState?()
            return
        }
        if isFlat, connection.startPath == nil, let client {
            // A file server opens in the folder it puts the user in, and only the server knows which.
            generation += 1
            loader?.cancel()
            let generation = generation
            location = Location(bucket: "", prefix: "")
            entries = []
            shown = []
            phase = .loading
            onListing?()
            onState?()
            loader = Task { [weak self] in
                let folder = (try? await client.start()) ?? ""
                guard let self, self.generation == generation else { return }
                self.serverHome = folder
                self.go(to: self.home)
            }
            return
        }
        go(to: home)
    }

    /// Forgets the connection: the window has nothing to show.
    func close() {
        generation += 1
        loader?.cancel()
        connection = nil
        client = nil
        entries = []
        shown = []
        history = []
        cursor = -1
        location = Location()
        phase = .idle
        isLoadingMore = false
        hasMore = false
        nextToken = nil
        bucketsDenied = false
        filter = ""
        notice = nil
        onListing?()
        onState?()
    }

    func go(to place: Location, record: Bool = true) {
        if record {
            if cursor >= 0, history[cursor] == place {
                // Already here: a reload, not a new step.
            } else {
                history = Array(history.prefix(cursor + 1))
                history.append(place)
                cursor = history.count - 1
            }
        }
        location = place
        filter = ""
        notice = nil
        load(quiet: false)
    }

    var canGoBack: Bool { cursor > 0 }
    var canGoForward: Bool { cursor >= 0 && cursor < history.count - 1 }

    func back() {
        guard canGoBack else { return }
        // Coming back out of a folder leaves it selected, as in the Finder.
        let from = location
        cursor -= 1
        go(to: history[cursor], record: false)
        if from.bucket == location.bucket, from.prefix.parentPrefix == location.prefix, !from.prefix.isEmpty { selectWhenListed = [from.prefix] }
    }

    func forward() {
        guard canGoForward else { return }
        cursor += 1
        go(to: history[cursor], record: false)
    }

    /// The folder above, when there is one this connection may show.
    var parent: Location? {
        guard let bucket = location.bucket else { return nil }
        if !location.prefix.isEmpty { return Location(bucket: bucket, prefix: location.prefix.parentPrefix) }
        return floor == nil && !isFlat ? Location() : nil
    }

    func up() {
        guard let parent else { return }
        let from = location
        go(to: parent)
        selectWhenListed = [from.prefix.isEmpty ? (from.bucket ?? "") : from.prefix]
    }

    func open(_ entry: Entry) {
        switch entry.kind {
        case .bucket: go(to: Location(bucket: entry.key))
        case .folder: go(to: Location(bucket: location.bucket, prefix: entry.key))
        case .object: break
        }
    }

    /// The steps of the path on show: each a name and the place it leads to.
    var crumbs: [(name: String, place: Location)] {
        var steps: [(String, Location)] = []
        if isFlat {
            steps.append((connection?.name ?? "/", Location(bucket: "", prefix: "")))
        } else if floor == nil {
            steps.append((connection?.name ?? "Buckets", Location()))
        }
        guard let bucket = location.bucket else { return steps }
        if !isFlat { steps.append((bucket, Location(bucket: bucket))) }
        var prefix = ""
        for part in location.prefix.split(separator: "/", omittingEmptySubsequences: false).dropLast() {
            prefix += part + "/"
            steps.append((String(part), Location(bucket: bucket, prefix: prefix)))
        }
        return steps
    }

    /// Goes to what was typed or pasted: a folder is opened, an object is shown selected in its folder.
    func goTo(_ text: String) async {
        var typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFlat, let client {
            if typed == "~" || typed.hasPrefix("~/") {
                if serverHome == nil { serverHome = try? await client.start() }
                typed = "/" + (serverHome ?? "") + typed.dropFirst(typed.count > 1 ? 2 : 1)
            } else if !typed.isEmpty, !typed.hasPrefix("/"), !typed.contains("://") {
                // A name without a slash in front is looked for in the folder on show.
                typed = "/" + location.prefix + typed
            }
        }
        guard let client, let path = client.parse(typed, home: floor) else {
            notice = ("That is not a path.", true)
            return
        }
        if path.key.isEmpty || path.key.hasSuffix("/") {
            go(to: Location(bucket: path.bucket, prefix: path.key))
            return
        }
        // No closing slash: a folder if anything lies under it, else an object in its folder.
        activity = "Looking"
        defer { activity = nil }
        do {
            if try await client.isFolder(bucket: path.bucket, key: path.key) {
                go(to: Location(bucket: path.bucket, prefix: path.key + "/"))
            } else {
                go(to: Location(bucket: path.bucket, prefix: path.key.parentPrefix))
                selectWhenListed = [path.key]
            }
        } catch {
            // Not allowed to look: take it as a folder and let the listing say what is wrong.
            go(to: Location(bucket: path.bucket, prefix: path.key + "/"))
        }
    }

    // MARK: Listing

    func reload(quiet: Bool = false) {
        load(quiet: quiet)
    }

    /// Fetches more of a folder that stopped at the limit: the next page, or with `all` every page there is,
    /// until it ends or `stopLoading` is called.
    func loadMore(all: Bool = false) {
        guard hasMore, !isLoadingMore, let client, let bucket = location.bucket else { return }
        hasMore = false
        isLoadingMore = true
        onState?()
        let generation = generation
        let prefix = location.prefix
        loader = Task { [weak self] in
            await self?.pages(client: client, bucket: bucket, prefix: prefix, generation: generation, swap: false, limit: all ? nil : 1)
        }
    }

    /// Stops listing further pages. What is listed stays, and the rest can still be asked for.
    func stopLoading() {
        guard isLoadingMore else { return }
        loader?.cancel()
        isLoadingMore = false
        hasMore = nextToken != nil
        onState?()
    }

    private func load(quiet: Bool) {
        generation += 1
        loader?.cancel()
        let generation = generation
        hasMore = false
        nextToken = nil
        if !quiet {
            entries = []
            shown = []
            phase = .loading
            isLoadingMore = false
            onListing?()
        }
        onState?()
        guard let client else { return }
        let place = location
        loader = Task { [weak self] in
            guard let bucket = place.bucket else {
                do {
                    let buckets = try await client.listBuckets()
                    guard let self, self.generation == generation else { return }
                    self.entries = buckets.map { Entry(kind: .bucket, key: $0.name, modified: $0.created) }
                    self.phase = .loaded
                    self.arrange()
                } catch is CancellationError {
                } catch {
                    guard let self, self.generation == generation else { return }
                    let denied = (error as? S3Error)?.isDenied == true
                    self.bucketsDenied = denied
                    let known = denied ? (ConnectionStore.shared.connection(self.connection?.id)?.buckets ?? []) : []
                    if !known.isEmpty {
                        // The keys can't list buckets, but the ones opened before are known by name.
                        self.entries = known.map { Entry(kind: .bucket, key: $0) }
                        self.phase = .loaded
                        self.arrange()
                        self.notice = ("These keys can't list buckets. These are the ones you opened.", false)
                        return
                    }
                    self.entries = []
                    self.shown = []
                    self.phase = .failed(denied ? "This key can't list buckets." : error.plainWords, denied: denied)
                    self.onListing?()
                    self.onState?()
                }
                return
            }
            await self?.pages(client: client, bucket: bucket, prefix: place.prefix, generation: generation, swap: true, limit: self?.pageLimit)
        }
    }

    /// Fetches pages until the folder ends or `limit` pages are in; without a limit, to the end. With `swap`,
    /// the first page replaces what was listed; otherwise pages are added to it.
    private func pages(client: any Storage, bucket: String, prefix: String, generation: Int, swap: Bool, limit: Int?) async {
        func wantsMore(_ count: Int) -> Bool { limit.map { count < $0 } ?? true }
        var first = swap
        var count = 0
        var token = swap ? nil : nextToken
        repeat {
            do {
                let page = try await client.page(bucket: bucket, prefix: prefix, token: token, limit: 1000)
                guard self.generation == generation else { return }
                var fresh: [Entry] = []
                fresh.reserveCapacity(page.prefixes.count + page.objects.count)
                for folder in page.prefixes { fresh.append(Entry(kind: .folder, key: folder, modified: page.folderDates[folder])) }
                // The folder's own marker is not something in it.
                for object in page.objects where object.key != prefix {
                    fresh.append(Entry(kind: .object, key: object.key, size: object.size, modified: object.modified, etag: object.etag, storageClass: object.storageClass))
                }
                if first {
                    entries = fresh
                    first = false
                } else {
                    entries.append(contentsOf: fresh)
                }
                token = page.nextToken
                // Kept after every page, so stopping half-way leaves the place to carry on from.
                nextToken = token
                count += 1
                phase = .loaded
                isLoadingMore = token != nil && wantsMore(count)
                if swap, count == 1 { listed(bucket) }
                // Stopped while this page was on its way: it is kept, and nothing more is asked for.
                if Task.isCancelled { isLoadingMore = false }
                arrange()
                onState?()
                if Task.isCancelled {
                    hasMore = token != nil
                    onState?()
                    return
                }
            } catch is CancellationError {
                if self.generation == generation, isLoadingMore {
                    isLoadingMore = false
                    hasMore = nextToken != nil
                    onState?()
                }
                return
            } catch {
                guard self.generation == generation else { return }
                isLoadingMore = false
                if first {
                    entries = []
                    shown = []
                    phase = .failed(error.plainWords, denied: (error as? S3Error)?.isDenied == true)
                    onListing?()
                } else {
                    notice = ("The rest could not be listed. \(error.plainWords)", true)
                    hasMore = true
                    nextToken = token
                }
                onState?()
                return
            }
        } while token != nil && wantsMore(count)
        isLoadingMore = false
        nextToken = token
        hasMore = token != nil
        onState?()
    }

    /// A bucket opened: with keys that can't list buckets, its name is kept so it is there next time.
    private func listed(_ bucket: String) {
        guard bucketsDenied, !isFlat, let id = connection?.id, connection?.startPath == nil else { return }
        ConnectionStore.shared.setKnown(true, bucket: bucket, in: id)
    }

    /// Takes a bucket out of the ones kept by name.
    func forget(bucket: String) {
        guard let id = connection?.id else { return }
        ConnectionStore.shared.setKnown(false, bucket: bucket, in: id)
        if location.bucket == nil { reload(quiet: true) }
    }

    func sort(by key: SortKey, ascending: Bool) {
        sortKey = key
        self.ascending = ascending
        Preferences.shared.sortColumn = key.rawValue
        Preferences.shared.sortAscending = ascending
        arrange()
    }

    /// Filters and orders what is loaded. A long listing is arranged off the main thread, and if more
    /// arrives meanwhile it is arranged once more at the end.
    private func arrange() {
        let filter = filter, key = sortKey, ascending = ascending
        if entries.count <= 4000 {
            shown = Arranger.arrange(entries, filter: filter, key: key, ascending: ascending)
            onListing?()
            return
        }
        guard !arranging else {
            arrangeAgain = true
            return
        }
        arranging = true
        let entries = entries
        let generation = generation
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Arranger.arrange(entries, filter: filter, key: key, ascending: ascending) }.value
            guard let self else { return }
            self.arranging = false
            if self.generation == generation {
                self.shown = result
                self.onListing?()
            }
            if self.arrangeAgain || self.generation != generation {
                self.arrangeAgain = false
                self.arrange()
            }
        }
    }

    /// For the checks: waits until the listing has settled.
    func settled() async {
        var seen = -1
        while seen != generation {
            seen = generation
            await loader?.value
        }
        while arranging { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// The sum of what the listing knows.
    var summary: String {
        switch phase {
        case .idle: return ""
        case .loading: return "Listing…"
        case .failed(let words, _): return words
        case .loaded:
            let total = entries.count
            let filtered = !filter.trimmingCharacters(in: .whitespaces).isEmpty
            // A folder that is not listed to its end says so: the count is of what has come so far.
            if isLoadingMore { return filtered ? "\(Words.number(shown.count)) of \(Words.items(total)) so far" : "\(Words.items(total)) so far" }
            if hasMore { return filtered ? "\(Words.number(shown.count)) of the first \(Words.items(total))" : "First \(Words.items(total))" }
            if filtered { return "\(Words.number(shown.count)) of \(Words.items(total))" }
            return Words.items(total)
        }
    }

    // MARK: Actions

    private func fail(_ error: Error) {
        if error is CancellationError { return }
        notice = (error.plainWords, true)
    }

    private func path(_ key: String) -> S3Path? {
        location.bucket.map { S3Path(bucket: $0, key: key) }
    }

    /// What is wrong with a name for a folder or a file; nothing when it will do.
    static func problem(withName name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Type a name." }
        if trimmed.contains("/") { return "A name can't have a slash." }
        if trimmed == "." || trimmed == ".." { return "That name can't be used." }
        if trimmed.utf8.count > 900 { return "That name is too long." }
        return nil
    }

    @discardableResult
    func makeFolder(named name: String) async -> Bool {
        guard let client, let bucket = location.bucket else { return false }
        let name = name.trimmingCharacters(in: .whitespaces)
        if let problem = Self.problem(withName: name) {
            notice = (problem, true)
            return false
        }
        let key = location.prefix + name + "/"
        do {
            if try await client.exists(bucket: bucket, key: location.prefix + name) {
                notice = ("That name is taken.", true)
                return false
            }
            try await client.makeFolder(bucket: bucket, key: key)
            selectWhenListed = [key]
            reload(quiet: true)
            return true
        } catch {
            fail(error)
            return false
        }
    }

    @discardableResult
    func rename(_ entry: Entry, to name: String) async -> Bool {
        guard let client, let bucket = location.bucket, entry.kind != .bucket else { return false }
        let name = name.trimmingCharacters(in: .whitespaces)
        guard name != entry.name else { return false }
        if let problem = Self.problem(withName: name) {
            notice = (problem, true)
            return false
        }
        let target = entry.key.parentPrefix + name + (entry.kind == .folder ? "/" : "")
        activity = "Renaming"
        defer { activity = nil }
        do {
            if try await client.exists(bucket: bucket, key: entry.key.parentPrefix + name) {
                notice = ("That name is taken.", true)
                return false
            }
            try await client.moveTree(from: S3Path(bucket: bucket, key: entry.key), to: S3Path(bucket: bucket, key: target)) { [weak self] count in
                Task { @MainActor in self?.activity = "Renaming \(Words.number(count))" }
            }
            selectWhenListed = [target]
            reload(quiet: true)
            return true
        } catch {
            fail(error)
            reload(quiet: true)
            return false
        }
    }

    /// Deletes after asking. Folders are counted first, so the question says how much will go.
    @discardableResult
    func delete(_ chosen: [Entry]) async -> Bool {
        let chosen = chosen.filter { $0.kind != .bucket }
        guard let client, let bucket = location.bucket, !chosen.isEmpty else { return false }
        activity = "Counting"
        var inside = 0
        do {
            for folder in chosen where folder.kind == .folder {
                inside += try await client.measure(bucket: bucket, prefix: folder.key, progress: nil).count
            }
        } catch {
            activity = nil
            fail(error)
            return false
        }
        activity = nil
        let folders = chosen.filter { $0.kind == .folder }.count
        let title = chosen.count == 1 ? "Delete “\(chosen[0].name)”?" : "Delete \(Words.items(chosen.count))?"
        var message = "This can't be undone."
        if folders > 0 {
            let holds = inside == 1 ? "1 object" : "\(Words.number(inside)) objects"
            message = (folders == 1 && chosen.count == 1 ? "The folder holds \(holds)." : "The \(folders == 1 ? "folder holds" : "folders hold") \(holds).") + " " + message
        }
        guard await ask(Prompt(title: title, message: message, buttons: ["Delete", "Cancel"], destructive: true)) == 0 else { return false }
        activity = "Deleting"
        defer { activity = nil }
        var failed: [(key: String, error: S3Error)] = []
        var done = 0
        do {
            let objects = chosen.filter { $0.kind == .object }.map(\.key)
            var start = 0
            while start < objects.count {
                let batch = Array(objects[start..<min(start + 1000, objects.count)])
                let refused = try await client.deleteMany(bucket: bucket, keys: batch)
                failed.append(contentsOf: refused)
                done += batch.count - refused.count
                activity = "Deleting \(Words.number(done))"
                start += batch.count
            }
            for folder in chosen where folder.kind == .folder {
                let before = done
                let result = try await client.deleteTree(bucket: bucket, key: folder.key) { [weak self] count in
                    Task { @MainActor in self?.activity = "Deleting \(Words.number(before + count))" }
                }
                done += result.deleted
                failed.append(contentsOf: result.failed)
            }
        } catch {
            fail(error)
            reload(quiet: true)
            return false
        }
        if let first = failed.first {
            notice = ("\(Words.items(failed.count)) could not be deleted. \(first.error.plain)", true)
        } else {
            notice = ("Deleted \(Words.items(chosen.count)).", false)
        }
        reload(quiet: true)
        return failed.isEmpty
    }

    /// Copies or moves entries of `source` bucket into a folder, on the server. When a name is already there
    /// the user is asked whether to replace it, keep both or skip.
    @discardableResult
    func place(_ chosen: [Entry], from source: String, into target: S3Path, move: Bool) async -> Bool {
        guard let client, !chosen.isEmpty else { return false }
        let chosen = chosen.filter { $0.kind != .bucket }
        activity = move ? "Moving" : "Copying"
        defer { activity = nil }
        do {
            var plan: [(entry: Entry, to: String)] = []
            var clashes: [Int] = []
            for entry in chosen {
                let to = target.key + entry.name + (entry.kind == .folder ? "/" : "")
                if source == target.bucket, to == entry.key {
                    // Onto itself: a move changes nothing, a copy is a duplicate under the next free name.
                    if move { continue }
                    plan.append((entry, try await freeName(entry.name, isFolder: entry.kind == .folder, in: target)))
                    continue
                }
                if entry.kind == .folder, source == target.bucket, target.key.hasPrefix(entry.key) {
                    notice = ("A folder can't go inside itself.", true)
                    return false
                }
                if try await client.exists(bucket: target.bucket, key: target.key + entry.name) { clashes.append(plan.count) }
                plan.append((entry, to))
            }
            if !clashes.isEmpty {
                let title = clashes.count == 1 ? "“\(plan[clashes[0]].entry.name)” is already there." : "\(Words.items(clashes.count)) are already there."
                activity = nil
                let answer = await ask(Prompt(title: title, message: "Replace \(clashes.count == 1 ? "it" : "them"), keep both, or skip?", buttons: ["Replace", "Keep Both", "Skip", "Cancel"]))
                activity = move ? "Moving" : "Copying"
                switch answer {
                case 0: break
                case 1:
                    for index in clashes {
                        plan[index].to = try await freeName(plan[index].entry.name, isFolder: plan[index].entry.kind == .folder, in: target)
                    }
                case 2:
                    for index in clashes.reversed() { plan.remove(at: index) }
                default: return false
                }
            }
            var done = 0
            for step in plan {
                let from = S3Path(bucket: source, key: step.entry.key)
                let to = S3Path(bucket: target.bucket, key: step.to)
                let before = done
                let word = move ? "Moving" : "Copying"
                let tell: (Int) -> Void = { [weak self] count in
                    Task { @MainActor in self?.activity = "\(word) \(Words.number(before + count))" }
                }
                if move {
                    try await client.moveTree(from: from, to: to, progress: tell)
                } else {
                    _ = try await client.copyTree(from: from, to: to, progress: tell)
                }
                done += 1
            }
            if target.bucket == location.bucket, target.key == location.prefix { selectWhenListed = Set(plan.map(\.to)) }
            notice = plan.isEmpty ? nil : ("\(move ? "Moved" : "Copied") \(Words.items(plan.count)).", false)
            reload(quiet: true)
            return true
        } catch {
            fail(error)
            reload(quiet: true)
            return false
        }
    }

    /// The key for `name` in a folder under the next name nothing has: "a 2.txt", "a 3.txt".
    private func freeName(_ name: String, isFolder: Bool, in target: S3Path) async throws -> String {
        guard let client else { return target.key + name }
        let (stem, ext) = isFolder ? (name, "") : LocalNames.split(name)
        var number = 2
        while true {
            let next = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
            if try await !client.exists(bucket: target.bucket, key: target.key + next) {
                return target.key + next + (isFolder ? "/" : "")
            }
            number += 1
        }
    }

    /// Sends files and folders from this Mac into a folder. Names already there are asked about first.
    @discardableResult
    func upload(_ urls: [URL], into target: S3Path? = nil) async -> Transfer? {
        guard let client, let target = target ?? location.path, !urls.isEmpty else { return nil }
        var items = urls.map { (url: $0, name: $0.lastPathComponent.precomposedStringWithCanonicalMapping) }
        do {
            var taken = Set<String>()
            // When the folder on show is fully listed, there is no need to ask the server what is in it.
            let known = target.bucket == location.bucket && target.key == location.prefix && phase == .loaded && !hasMore && !isLoadingMore
            if known {
                taken = Set(entries.map(\.name))
            } else {
                for item in items where try await client.exists(bucket: target.bucket, key: target.key + item.name) {
                    taken.insert(item.name)
                }
            }
            let clashes = items.indices.filter { taken.contains(items[$0].name) }
            if !clashes.isEmpty {
                let title = clashes.count == 1 ? "“\(items[clashes[0]].name)” is already there." : "\(Words.items(clashes.count)) are already there."
                switch await ask(Prompt(title: title, message: "Replace \(clashes.count == 1 ? "it" : "them"), keep both, or skip?", buttons: ["Replace", "Keep Both", "Skip", "Cancel"])) {
                case 0: break
                case 1:
                    for index in clashes {
                        if known {
                            items[index].name = LocalNames.unique(items[index].name, among: taken)
                            taken.insert(items[index].name)
                        } else {
                            let isFolder = (try? items[index].url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                            items[index].name = try await freeName(items[index].name, isFolder: isFolder, in: target).keyName
                        }
                    }
                case 2:
                    for index in clashes.reversed() { items.remove(at: index) }
                default: return nil
                }
            }
        } catch {
            fail(error)
            return nil
        }
        guard !items.isEmpty else { return nil }
        let transfer = Transfer.upload(items, to: target, client: client)
        TransferManager.shared.add(transfer)
        return transfer
    }

    /// Fetches entries into a folder on this Mac.
    @discardableResult
    func download(_ chosen: [Entry], to folder: URL, exact: URL? = nil) -> Transfer? {
        let chosen = chosen.filter { $0.kind != .bucket }
        guard let client, let bucket = location.bucket, !chosen.isEmpty else { return nil }
        let parent = chosen[0].key.parentPrefix
        let transfer = Transfer.download(chosen.map { ($0.key, $0.size, $0.etag, $0.modified) }, bucket: bucket, parent: parent, to: folder, exact: exact, client: client)
        TransferManager.shared.add(transfer)
        return transfer
    }

    func details(_ entry: Entry) async throws -> ObjectInfo {
        guard let client, let bucket = location.bucket else { throw LocalError("No connection.") }
        return try await client.head(bucket: bucket, key: entry.key)
    }

    func measure(_ entry: Entry, progress: ((Int, Int64) -> Void)? = nil) async throws -> (count: Int, bytes: Int64) {
        guard let client else { throw LocalError("No connection.") }
        if entry.kind == .bucket { return try await client.measure(bucket: entry.key, prefix: "", progress: progress) }
        guard let bucket = location.bucket else { throw LocalError("No connection.") }
        return try await client.measure(bucket: bucket, prefix: entry.key, progress: progress)
    }

    /// s3://bucket/key for an entry.
    func pathText(_ entry: Entry) -> String {
        guard let client else { return "" }
        if entry.kind == .bucket { return client.text(bucket: entry.key, key: "") }
        return client.text(bucket: location.bucket ?? "", key: entry.key)
    }

    /// The object's plain address.
    func address(_ entry: Entry) -> URL? {
        guard let client else { return nil }
        if entry.kind == .bucket { return client.address(bucket: entry.key, key: "") }
        return location.bucket.flatMap { client.address(bucket: $0, key: entry.key) }
    }

    func shareLink(_ entry: Entry, seconds: Int) -> URL? {
        guard let client, let bucket = location.bucket, entry.kind == .object else { return nil }
        return client.link(bucket: bucket, key: entry.key, seconds: seconds)
    }

    /// Fetches an object into the preview folder and gives back the file. Used by Quick Look and the viewer.
    func fetchForPreview(_ entry: Entry, meter: ByteMeter = ByteMeter()) async throws -> URL {
        guard let client, let bucket = location.bucket, entry.kind == .object else { throw LocalError("Nothing to show.") }
        // A file that changed is another file to the cache: a server without tags is told apart by size and date.
        let stamp = "\(connection?.id ?? "")/\(bucket)/\(entry.key)/\(entry.etag)/\(entry.size)/\(entry.modified?.timeIntervalSince1970 ?? 0)"
        let folder = App.previews.appendingPathComponent(Hash.md5Hex(Data(stamp.utf8)), isDirectory: true)
        let file = folder.appendingPathComponent(LocalNames.safe(entry.name))
        if FileManager.default.fileExists(atPath: file.path) {
            meter.add(entry.size)
            return file
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let job = FileJob(local: file, bucket: bucket, key: entry.key, size: entry.size, etag: entry.etag, exact: true)
        try await TransferEngine.download(job, client: client, meter: meter)
        return file
    }

    /// Whether two answers about a file speak of the same contents.
    static func same(_ a: ObjectInfo, _ b: ObjectInfo) -> Bool {
        if !a.etag.isEmpty, !b.etag.isEmpty { return a.etag == b.etag }
        guard a.size == b.size else { return false }
        switch (a.modified, b.modified) {
        case (nil, nil): return true
        case (let one?, let other?): return abs(one.timeIntervalSince(other)) < 1
        default: return false
        }
    }

    /// Saves an edited file over the one on the server. `since` is what the server said when the file was
    /// opened: unless `force`, a file that changed or went away meanwhile is left alone and `ChangedOnServer`
    /// is thrown. Gives back the row and the server's word as they are after the save.
    func save(_ data: Data, to entry: Entry, since: ObjectInfo?, force: Bool = false) async throws -> (entry: Entry, info: ObjectInfo) {
        guard let client, let bucket = location.bucket, entry.kind == .object else { throw LocalError("No connection.") }
        var now: ObjectInfo?
        do {
            now = try await client.head(bucket: bucket, key: entry.key)
        } catch let error as S3Error where error.isMissing {
            now = nil
        }
        if !force, let since {
            guard let now, Self.same(since, now) else { throw ChangedOnServer() }
        }
        let folder = App.previews.appendingPathComponent("saving-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file")
        try data.write(to: file)
        try await client.write(file, bucket: bucket, key: entry.key, keeping: now ?? since)
        let after = try await client.head(bucket: bucket, key: entry.key)
        var fresh = entry
        fresh.size = after.size
        fresh.modified = after.modified ?? Date()
        fresh.etag = after.etag
        if location.bucket == bucket, let index = entries.firstIndex(where: { $0.kind == .object && $0.key == entry.key }) {
            entries[index] = fresh
            selectWhenListed = [fresh.key]
            arrange()
        }
        return (fresh, after)
    }

    var isPinned: Bool {
        guard let connection, location.bucket != nil else { return false }
        return ConnectionStore.shared.connection(connection.id)?.pins.contains(location.pin) == true
    }

    func togglePin() {
        guard let connection, location.bucket != nil else { return }
        ConnectionStore.shared.setPinned(!isPinned, location.pin, in: connection.id)
        onState?()
    }

    func say(_ text: String, bad: Bool = false) {
        notice = (text, bad)
    }

    func clearNotice() {
        if notice != nil { notice = nil }
    }
}

/// The file on the server is no longer the one that was opened.
struct ChangedOnServer: Error {}

/// What was copied in a window, to be pasted in a folder of the same connection.
@MainActor
enum Clipboard {
    static var held: (connection: String, bucket: String, entries: [Entry])?
}
