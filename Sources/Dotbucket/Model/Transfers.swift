import AppKit
import UniformTypeIdentifiers

/// A count of bytes that any thread may add to.
final class ByteMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0
    func add(_ n: Int64) { lock.lock(); total += n; lock.unlock() }
    var value: Int64 { lock.lock(); defer { lock.unlock() }; return total }
}

/// One file of a transfer, and how far it has got, so that a pause picks up where it stopped.
final class FileJob: @unchecked Sendable {
    let local: URL
    let bucket: String
    let key: String
    let size: Int64
    let etag: String
    let modified: Date?
    /// A folder with nothing in it: there is no file to move, only a folder to make.
    let isFolder: Bool
    /// The file goes exactly at `local` (the Finder chose the name) instead of beside whatever is there.
    let exact: Bool

    private let lock = NSLock()
    private var _uploadID: String?
    private var _parts: [Int: String] = [:]
    private var _chunks = Set<Int>()
    private var _finished = false
    private var _landed: URL?
    private var _moved: Int64 = 0
    private var _started = false

    init(local: URL, bucket: String, key: String, size: Int64, etag: String = "", modified: Date? = nil, isFolder: Bool = false, exact: Bool = false) {
        self.local = local
        self.bucket = bucket
        self.key = key
        self.size = size
        self.etag = etag
        self.modified = modified
        self.isFolder = isFolder
        self.exact = exact
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var uploadID: String? {
        get { locked { _uploadID } }
        set { locked { _uploadID = newValue } }
    }
    var parts: [PartRecord] { locked { _parts.map { PartRecord(number: $0.key, etag: $0.value) } } }
    func hasPart(_ number: Int) -> Bool { locked { _parts[number] != nil } }
    func setPart(_ number: Int, _ etag: String) { locked { _parts[number] = etag } }
    var chunks: Set<Int> { locked { _chunks } }
    func addChunk(_ index: Int) { locked { _ = _chunks.insert(index) } }
    func forget() { locked { _uploadID = nil; _parts = [:]; _chunks = []; _moved = 0; _started = false } }
    /// Bytes of this file counted so far, on a store that moves a file from one end to the other.
    var moved: Int64 {
        get { locked { _moved } }
        set { locked { _moved = newValue } }
    }
    func addMoved(_ count: Int64) { locked { _moved += count } }
    /// Something of this file may be on the server.
    var started: Bool {
        get { locked { _started } }
        set { locked { _started = newValue } }
    }
    var finished: Bool {
        get { locked { _finished } }
        set { locked { _finished = newValue } }
    }
    /// Where a downloaded file ended up.
    var landed: URL? {
        get { locked { _landed } }
        set { locked { _landed = newValue } }
    }
    var partial: URL { local.deletingLastPathComponent().appendingPathComponent(local.lastPathComponent + ".dotbucket-part") }
}

/// Names on this Mac's side.
enum LocalNames {
    /// A name nothing has yet: "name.ext", then "name 2.ext", "name 3.ext".
    static func unique(_ url: URL) -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return url }
        let folder = url.deletingLastPathComponent()
        let (stem, ext) = split(url.lastPathComponent)
        var number = 2
        while true {
            let next = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            if !manager.fileExists(atPath: next.path) { return next }
            number += 1
        }
    }

    /// The same for a name among others, for keeping both on the server.
    static func unique(_ name: String, among taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        let (stem, ext) = split(name)
        var number = 2
        while true {
            let next = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
            if !taken.contains(next) { return next }
            number += 1
        }
    }

    static func split(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex, !name[name.index(after: dot)...].contains(" ") else { return (name, "") }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }

    /// One part of a key as one part of a path on this Mac. A key is any text at all: it may hold "..", an
    /// empty part or a control character, and none of those may steer where a file is written.
    static func safe(_ component: String) -> String {
        var name = String(component.unicodeScalars.map { $0.value < 32 || $0.value == 127 ? "_" : Character($0) })
        name = name.replacingOccurrences(of: "/", with: "_")
        if name.isEmpty || name == "." || name == ".." { return "_" }
        while name.utf8.count > 240 { name.removeLast() }
        return name
    }

    static func contentType(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext)?.preferredMIMEType else { return "application/octet-stream" }
        return type
    }
}

/// How transfers are cut up. The checks make the pieces small.
enum TransferTuning {
    /// Files larger than this go up in parts of this size. S3 wants parts of five megabytes or more.
    nonisolated(unsafe) static var partSize: Int64 = 8 << 20
    /// Downloads come down in runs of this many bytes.
    nonisolated(unsafe) static var chunkSize: Int64 = 8 << 20
    nonisolated(unsafe) static var partsAtOnce = 4
    nonisolated(unsafe) static var filesAtOnce = 6

    /// S3 takes ten thousand parts at most, so a very large file gets larger parts.
    static func partSize(for size: Int64) -> Int64 {
        let needed = (size + 9_999) / 10_000
        guard needed > partSize else { return partSize }
        return ((needed + (1 << 20) - 1) >> 20) << 20
    }
}

/// Moving one file, off the main thread.
enum TransferEngine {
    private struct NeedsWhole: Error {}

    static func upload(_ job: FileJob, client: any Storage, meter: ByteMeter) async throws {
        try await client.upload(job, meter: meter)
    }

    static func download(_ job: FileJob, client: any Storage, meter: ByteMeter) async throws {
        try await client.download(job, meter: meter)
    }

    static func s3Upload(_ job: FileJob, client: S3Client, meter: ByteMeter) async throws {
        if job.finished { return }
        if job.isFolder {
            try await client.makeFolder(bucket: job.bucket, key: job.key)
            job.finished = true
            return
        }
        let type = LocalNames.contentType(job.local.lastPathComponent)
        let partSize = TransferTuning.partSize(for: job.size)
        if job.size <= partSize {
            let data = try read(job.local, offset: 0, count: Int(job.size))
            guard Int64(data.count) == job.size else { throw LocalError("The file changed while it was being sent.") }
            try await client.put(bucket: job.bucket, key: job.key, data: data, contentType: type) { meter.add($0) }
            job.finished = true
            return
        }
        @Sendable func length(_ number: Int) -> Int64 { min(partSize, job.size - Int64(number - 1) * partSize) }
        let count = Int((job.size + partSize - 1) / partSize)
        for attempt in 0..<2 {
            let id: String
            if let known = job.uploadID {
                id = known
            } else {
                id = try await client.createMultipart(bucket: job.bucket, key: job.key, contentType: type)
                job.uploadID = id
            }
            do {
                let todo = (1...count).filter { !job.hasPart($0) }
                // Parts of a very large file are large themselves: fewer at once, so memory stays modest.
                try await forEachConcurrent(todo, limit: partSize > (64 << 20) ? 2 : TransferTuning.partsAtOnce) { number in
                    let data = try read(job.local, offset: Int64(number - 1) * partSize, count: Int(length(number)))
                    guard Int64(data.count) == length(number) else { throw LocalError("The file changed while it was being sent.") }
                    let etag = try await client.uploadPart(bucket: job.bucket, key: job.key, uploadID: id, number: number, data: data) { meter.add($0) }
                    job.setPart(number, etag)
                }
                try await client.completeMultipart(bucket: job.bucket, key: job.key, uploadID: id, parts: job.parts)
                job.finished = true
                return
            } catch let error as S3Error where error.code == "NoSuchUpload" && attempt == 0 {
                // The server threw the unfinished upload away while this one was paused: start it again.
                meter.add(-job.parts.reduce(0) { $0 + length($1.number) })
                job.forget()
            }
        }
    }

    static func s3Download(_ job: FileJob, client: S3Client, meter: ByteMeter) async throws {
        if job.finished { return }
        let manager = FileManager.default
        try manager.createDirectory(at: job.local.deletingLastPathComponent(), withIntermediateDirectories: true)
        if job.isFolder {
            try manager.createDirectory(at: job.local, withIntermediateDirectories: true)
            job.landed = job.local
            job.finished = true
            return
        }
        let partial = job.partial
        let chunk = TransferTuning.chunkSize
        @Sendable func length(_ index: Int) -> Int64 { min(chunk, job.size - Int64(index) * chunk) }
        if !manager.fileExists(atPath: partial.path) {
            // Nothing to pick up from: whatever was counted for this file is taken back.
            meter.add(-job.chunks.reduce(0) { $0 + length($1) })
            job.forget()
            guard manager.createFile(atPath: partial.path, contents: nil) else { throw LocalError("Can't write to \(job.local.deletingLastPathComponent().lastPathComponent).") }
        }
        if job.size > 0 {
            let count = Int((job.size + chunk - 1) / chunk)
            let todo = (0..<count).filter { !job.chunks.contains($0) }
            do {
                try await forEachConcurrent(todo, limit: TransferTuning.partsAtOnce) { index in
                    let start = Int64(index) * chunk
                    let answer = try await client.get(bucket: job.bucket, key: job.key, range: start...(start + length(index) - 1), ifMatch: job.etag.isEmpty ? nil : job.etag) { meter.add($0) }
                    let packed = answer.header("Content-Encoding").map { !$0.isEmpty && $0.lowercased() != "identity" } ?? false
                    guard Int64(answer.data.count) == length(index), !packed else {
                        meter.add(-Int64(answer.data.count))
                        throw NeedsWhole()
                    }
                    let handle = try FileHandle(forWritingTo: partial)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: UInt64(start))
                    try handle.write(contentsOf: answer.data)
                    job.addChunk(index)
                }
            } catch is NeedsWhole {
                // An object stored compressed: macOS unpacks it on the way in, so runs of bytes cannot be
                // asked for. It comes down in one piece, as a browser would save it.
                meter.add(-job.chunks.reduce(0) { $0 + length($1) })
                job.forget()
                let answer = try await client.get(bucket: job.bucket, key: job.key)
                try answer.data.write(to: partial)
                meter.add(job.size)
            }
        }
        var target = job.local
        if job.exact {
            if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
        } else {
            target = LocalNames.unique(target)
        }
        try manager.moveItem(at: partial, to: target)
        if let modified = job.modified {
            try? manager.setAttributes([.modificationDate: modified], ofItemAtPath: target.path)
        }
        job.landed = target
        job.finished = true
    }

    private static func read(_ file: URL, offset: Int64, count: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        guard count > 0 else { return Data() }
        var data = Data()
        while data.count < count, let more = try handle.read(upToCount: count - data.count), !more.isEmpty {
            data.append(more)
        }
        return data
    }
}

/// Working out which files a transfer is made of.
enum TransferPlan {
    /// The files under each dropped item, with the key each goes to. `items` pairs a file or folder with the
    /// name it gets under `to`.
    static func upload(items: [(url: URL, name: String)], to: S3Path, everyFolder: Bool = false) throws -> [FileJob] {
        let manager = FileManager.default
        var jobs: [FileJob] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        for item in items {
            let top = to.key + item.name.precomposedStringWithCanonicalMapping
            // A URL remembers what it was last told about its file; the file may have changed since.
            var fresh = item.url
            fresh.removeAllCachedResourceValues()
            let values = try fresh.resourceValues(forKeys: Set(keys))
            if values.isDirectory != true {
                jobs.append(FileJob(local: item.url, bucket: to.bucket, key: top, size: Int64(values.fileSize ?? 0)))
                continue
            }
            let root = item.url.standardizedFileURL.pathComponents.count
            var holds: [String: Int] = [top + "/": 0]
            guard let walker = manager.enumerator(at: item.url, includingPropertiesForKeys: keys, options: []) else { continue }
            for case let url as URL in walker {
                let values = try url.resourceValues(forKeys: Set(keys))
                if values.isSymbolicLink == true || url.lastPathComponent == ".DS_Store" { continue }
                let relative = url.standardizedFileURL.pathComponents.dropFirst(root).joined(separator: "/").precomposedStringWithCanonicalMapping
                let key = top + "/" + relative
                holds[key.parentPrefix, default: 0] += 1
                if values.isDirectory == true {
                    holds[key + "/", default: 0] += 0
                } else if values.isRegularFile == true {
                    jobs.append(FileJob(local: url, bucket: to.bucket, key: key, size: Int64(values.fileSize ?? 0)))
                }
            }
            // A folder with nothing in it would vanish on the way: it gets a marker of its own. A file server
            // has real folders, and each must be there before a file can go into it.
            for (folder, count) in holds.sorted(by: { $0.key < $1.key }) where count == 0 || everyFolder {
                jobs.append(FileJob(local: item.url, bucket: to.bucket, key: folder, size: 0, isFolder: true))
            }
        }
        return jobs
    }

    /// The objects under each chosen entry, with the file each becomes in `folder`. `entries` are keys under
    /// `parent`: an object's key, or a folder's prefix ending in a slash.
    static func download(entries: [(key: String, size: Int64, etag: String, modified: Date?)], bucket: String, parent: String, to folder: URL, exact: URL? = nil, client: any Storage) async throws -> [FileJob] {
        var jobs: [FileJob] = []
        for entry in entries {
            try Task.checkCancellation()
            let name = LocalNames.safe(entry.key.keyName)
            guard entry.key.hasSuffix("/") else {
                jobs.append(FileJob(local: exact ?? folder.appendingPathComponent(name), bucket: bucket, key: entry.key, size: entry.size, etag: entry.etag, modified: entry.modified, exact: exact != nil))
                continue
            }
            let top = exact ?? LocalNames.unique(folder.appendingPathComponent(name, isDirectory: true))
            var found: [S3Object] = []
            try await client.walk(bucket: bucket, prefix: entry.key) { found.append(contentsOf: $0) }
            // Every folder that some key lies under: a file may not take one of those names.
            var folders = Set<String>()
            for object in found {
                var prefix = String(object.key.dropFirst(entry.key.count)).parentPrefix
                while !prefix.isEmpty, folders.insert(prefix).inserted { prefix = prefix.parentPrefix }
            }
            jobs.append(FileJob(local: top, bucket: bucket, key: entry.key, size: 0, isFolder: true))
            for object in found {
                let relative = String(object.key.dropFirst(entry.key.count))
                if relative.isEmpty { continue }
                var parts = relative.split(separator: "/", omittingEmptySubsequences: false).map { LocalNames.safe(String($0)) }
                if relative.hasSuffix("/") {
                    parts.removeLast()
                    if object.size == 0 {
                        jobs.append(FileJob(local: parts.reduce(top) { $0.appendingPathComponent($1, isDirectory: true) }, bucket: bucket, key: object.key, size: 0, isFolder: true))
                        continue
                    }
                    // An object with bytes whose name ends in a slash: kept as a file inside that folder.
                    parts.append("_")
                } else if folders.contains(relative + "/") {
                    // A file and a folder by the same name: the file steps aside.
                    parts[parts.count - 1] += " (file)"
                }
                jobs.append(FileJob(local: parts.reduce(top) { $0.appendingPathComponent($1) }, bucket: bucket, key: object.key, size: object.size, etag: object.etag, modified: object.modified))
            }
        }
        return jobs
    }
}

extension Notification.Name {
    /// A transfer was added or removed, or changed what it is doing.
    static let transferListChanged = Notification.Name("dotbucket.transferListChanged")
    /// Numbers moved: bytes, speed.
    static let transfersTicked = Notification.Name("dotbucket.transfersTicked")
    /// A transfer ended well. The object is the Transfer.
    static let transferFinished = Notification.Name("dotbucket.transferFinished")
}

/// One upload or download as the user sees it: a file, or a folder with everything in it.
@MainActor
final class Transfer: Identifiable {
    enum Kind { case upload, download }
    enum State: Equatable {
        case waiting, running, paused, done, cancelled
        case failed(String)

        var isOver: Bool {
            switch self {
            case .done, .cancelled, .failed: return true
            default: return false
            }
        }
    }

    nonisolated let id = UUID()
    let kind: Kind
    let client: any Storage
    let name: String
    /// The bucket and folder on the server side: where an upload goes, where a download comes from.
    let remote: S3Path
    /// The folder on this Mac a download goes to.
    let folder: URL?
    private(set) var state = State.waiting { didSet { if state != oldValue { TransferManager.shared.stateChanged(self) } } }
    let meter = ByteMeter()
    private(set) var totalBytes: Int64 = 0
    private(set) var totalFiles = 0
    private(set) var filesDone = 0
    /// True until the files have been counted.
    private(set) var counting = true
    private(set) var jobs: [FileJob] = []
    /// Bytes a second, smoothed.
    fileprivate(set) var speed: Double = 0
    fileprivate var samples: [(time: TimeInterval, bytes: Int64)] = []
    /// Called once when the transfer is over, however it ended.
    var whenOver: ((State) -> Void)?

    private let plan: () async throws -> [FileJob]
    private var task: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?

    init(kind: Kind, name: String, remote: S3Path, folder: URL?, client: any Storage, plan: @escaping () async throws -> [FileJob]) {
        self.kind = kind
        self.name = name
        self.remote = remote
        self.folder = folder
        self.client = client
        self.plan = plan
    }

    /// Files and folders from this Mac into a folder of a bucket.
    static func upload(_ items: [(url: URL, name: String)], to: S3Path, client: any Storage) -> Transfer {
        let name = items.count == 1 ? items[0].name : "\(items.count) items"
        return Transfer(kind: .upload, name: name, remote: to, folder: nil, client: client) {
            try await Task.detached { try TransferPlan.upload(items: items, to: to, everyFolder: !client.traits.hasBuckets) }.value
        }
    }

    /// Objects and folders from a bucket into a folder on this Mac.
    static func download(_ entries: [(key: String, size: Int64, etag: String, modified: Date?)], bucket: String, parent: String, to folder: URL, exact: URL? = nil, client: any Storage) -> Transfer {
        let name = entries.count == 1 ? entries[0].key.keyName : "\(entries.count) items"
        return Transfer(kind: .download, name: name, remote: S3Path(bucket: bucket, key: parent), folder: exact?.deletingLastPathComponent() ?? folder, client: client) {
            try await TransferPlan.download(entries: entries, bucket: bucket, parent: parent, to: folder, exact: exact, client: client)
        }
    }

    var bytesDone: Int64 { min(max(meter.value, 0), max(totalBytes, 0)) }

    /// How far along, 0 to 1. Counted in files when the files hold no bytes.
    var fraction: Double {
        if state == .done { return 1 }
        if counting { return 0 }
        if totalBytes > 0 { return Double(bytesDone) / Double(totalBytes) }
        return totalFiles > 0 ? Double(filesDone) / Double(totalFiles) : 0
    }

    /// "42% · 12 of 40 files · 3.7 MB of 14.7 MB": how far along, in words.
    var progressWords: String {
        var parts: [String] = []
        if totalBytes > 0 { parts.append("\(Int((fraction * 100).rounded(.down)))%") }
        if totalFiles > 1 { parts.append("\(Words.number(filesDone)) of \(Words.number(totalFiles)) files") }
        parts.append("\(Words.size(bytesDone)) of \(Words.size(totalBytes))")
        return parts.joined(separator: " · ")
    }

    /// Seconds left at the present speed.
    var secondsLeft: Double? {
        guard state == .running, speed > 1, totalBytes > 0 else { return nil }
        return Double(totalBytes - bytesDone) / speed
    }

    /// The files a download wrote at the top of its folder, to show in the Finder.
    var landed: [URL] {
        jobs.compactMap { job in
            guard let url = job.landed, url.deletingLastPathComponent().standardizedFileURL == folder?.standardizedFileURL else { return nil }
            return url
        }
    }

    // MARK: Running

    fileprivate func start() {
        guard state == .waiting else { return }
        state = .running
        let client = client, meter = meter, kind = kind
        let previous = task
        task = Task { [weak self] in
            // A run that was just paused has to have let go before the next one picks its files up.
            await previous?.value
            do {
                guard let self else { return }
                if self.counting {
                    let jobs = try await self.plan()
                    self.jobs = jobs
                    self.totalBytes = jobs.reduce(0) { $0 + $1.size }
                    self.totalFiles = jobs.count
                    self.counting = false
                }
                let jobs = self.jobs.filter { !$0.finished }
                let limit = kind == .upload ? TransferTuning.partSize : TransferTuning.chunkSize
                // Folders first, so files find them; small files side by side; large ones one at a time, each in
                // several pieces at once.
                let folders = jobs.filter(\.isFolder)
                let small = jobs.filter { !$0.isFolder && $0.size <= limit }
                let large = jobs.filter { !$0.isFolder && $0.size > limit }
                let one: @Sendable (FileJob) async throws -> Void = { job in
                    switch kind {
                    case .upload: try await TransferEngine.upload(job, client: client, meter: meter)
                    case .download: try await TransferEngine.download(job, client: client, meter: meter)
                    }
                    await self.fileDone()
                }
                for job in folders { try await one(job) }
                try await forEachConcurrent(small, limit: TransferTuning.filesAtOnce, one)
                for job in large { try await one(job) }
                self.end(.done)
            } catch is CancellationError {
                // Paused or cancelled: whoever did it has already said which.
            } catch {
                self?.end(.failed(error.plainWords))
            }
        }
    }

    private func fileDone() {
        filesDone += 1
    }

    private func end(_ state: State) {
        guard self.state == .running else { return }
        speed = 0
        self.state = state
        if state == .done { NotificationCenter.default.post(name: .transferFinished, object: self) }
        whenOver?(state)
        whenOver = nil
    }

    fileprivate func pause() {
        guard state == .running || state == .waiting else { return }
        state = .paused
        speed = 0
        task?.cancel()
    }

    fileprivate func resume() {
        switch state {
        case .paused, .failed: state = .waiting
        default: break
        }
    }

    /// Stops for good and clears up: unfinished uploads are stopped on the server, so their parts take no
    /// space there, and half-written files are removed here.
    fileprivate func cancel() {
        guard state != .cancelled, state != .done else { return }
        state = .cancelled
        speed = 0
        task?.cancel()
        let running = task
        let jobs = jobs, client = client, kind = kind
        cleanup = Task.detached {
            await running?.value
            for job in jobs where !job.finished {
                switch kind {
                case .upload:
                    await client.abandon(job)
                case .download:
                    try? FileManager.default.removeItem(at: job.partial)
                }
                job.forget()
            }
        }
        whenOver?(.cancelled)
        whenOver = nil
    }

    /// Waits until nothing of this transfer is still moving or clearing up.
    func settle() async {
        await task?.value
        await cleanup?.value
    }
}

/// Every transfer, and how many run at once.
@MainActor
final class TransferManager {
    static let shared = TransferManager()

    private(set) var transfers: [Transfer] = []
    private var ticker: Timer?

    func add(_ transfer: Transfer) {
        transfers.insert(transfer, at: 0)
        listChanged()
        pump()
    }

    func pause(_ transfer: Transfer) { transfer.pause(); pump() }
    func resume(_ transfer: Transfer) { transfer.resume(); pump() }
    func cancel(_ transfer: Transfer) { transfer.cancel(); pump() }

    func remove(_ transfer: Transfer) {
        if !transfer.state.isOver { transfer.cancel() }
        transfers.removeAll { $0 === transfer }
        listChanged()
        pump()
    }

    func clearFinished() {
        transfers.removeAll { $0.state.isOver }
        listChanged()
    }

    var active: [Transfer] { transfers.filter { !$0.state.isOver } }
    var isBusy: Bool { transfers.contains { $0.state == .running || $0.state == .waiting } }

    /// How far the running and waiting transfers are, together.
    var overall: Double? {
        let moving = transfers.filter { $0.state == .running || $0.state == .waiting || $0.state == .paused }
        guard !moving.isEmpty else { return nil }
        let total = moving.reduce(Int64(0)) { $0 + $1.totalBytes }
        guard total > 0 else { return 0 }
        return Double(moving.reduce(Int64(0)) { $0 + $1.bytesDone }) / Double(total)
    }

    /// Bytes a second of everything running, together.
    var speed: Double { transfers.reduce(0) { $0 + ($1.state == .running ? $1.speed : 0) } }

    /// "42% · 3.1 MB/s · 2 min left" for everything moving; empty when nothing is.
    var overallWords: String {
        guard let overall else { return "" }
        let moving = transfers.filter { $0.state == .running || $0.state == .waiting }
        guard !moving.isEmpty else { return "Paused" }
        var parts = ["\(Int((overall * 100).rounded(.down)))%"]
        let speed = speed
        if speed > 1 {
            parts.append("\(Words.size(Int64(speed)))/s")
            let left = moving.reduce(Int64(0)) { $0 + max($1.totalBytes - $1.bytesDone, 0) }
            if !moving.contains(where: { $0.counting }) { parts.append("\(Words.duration(Double(left) / speed)) left") }
        }
        return parts.joined(separator: " · ")
    }

    /// Stops everything and waits for the clearing up. For quitting.
    func stopAll() async {
        let all = active
        for transfer in all { transfer.cancel() }
        for transfer in all { await transfer.settle() }
    }

    fileprivate func stateChanged(_ transfer: Transfer) {
        listChanged()
        DockProgress.refresh()
        // Something that took a while ended while the user was elsewhere: the Dock icon says so, once.
        if transfer.state.isOver, transfer.state != .cancelled, !isBusy, !App.isHeadless, !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
        // Starting the next one from inside a state change would nest changes; wait a turn.
        DispatchQueue.main.async { [weak self] in self?.pump() }
    }

    private func listChanged() {
        NotificationCenter.default.post(name: .transferListChanged, object: nil)
    }

    func pump() {
        var running = transfers.filter { $0.state == .running }.count
        let limit = Preferences.shared.transfersAtOnce
        // Oldest first: the list shows the newest on top.
        for transfer in transfers.reversed() where transfer.state == .waiting {
            guard running < limit else { break }
            transfer.start()
            running += 1
        }
        if running > 0, ticker == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        } else if running == 0, let ticker {
            ticker.invalidate()
            self.ticker = nil
            NotificationCenter.default.post(name: .transfersTicked, object: nil)
        }
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        for transfer in transfers where transfer.state == .running {
            let bytes = transfer.meter.value
            transfer.samples.append((now, bytes))
            transfer.samples.removeAll { now - $0.time > 3 }
            if let first = transfer.samples.first, now - first.time > 0.2 {
                let rate = max(Double(bytes - first.bytes) / (now - first.time), 0)
                transfer.speed = transfer.speed == 0 ? rate : transfer.speed * 0.6 + rate * 0.4
            }
        }
        DockProgress.refresh()
        NotificationCenter.default.post(name: .transfersTicked, object: nil)
    }
}

/// How far the transfers are, drawn on the app's icon in the Dock so it can be read from anywhere.
@MainActor
enum DockProgress {
    private final class Tile: NSView {
        var fraction: Double = 0

        override func draw(_ dirtyRect: NSRect) {
            NSApp.applicationIconImage.draw(in: bounds)
            let track = NSRect(x: bounds.width * 0.14, y: bounds.height * 0.1, width: bounds.width * 0.72, height: bounds.height * 0.085)
            let radius = track.height / 2
            NSColor.black.withAlphaComponent(0.72).setFill()
            NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
            let inner = track.insetBy(dx: track.height * 0.2, dy: track.height * 0.2)
            var lit = inner
            lit.size.width = max(inner.width * fraction, inner.height)
            Look.accent.ns().setFill()
            NSBezierPath(roundedRect: lit, xRadius: lit.height / 2, yRadius: lit.height / 2).fill()
        }
    }

    private static let tile = Tile(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
    private static var shown: Int?

    /// Draws the bar again when what it shows has changed by a whole step; takes it away when nothing moves.
    static func refresh() {
        guard !App.isHeadless else { return }
        let step = TransferManager.shared.overall.map { Int(($0 * 100).rounded(.down)) }
        guard step != shown else { return }
        shown = step
        let dock = NSApp.dockTile
        if let step {
            tile.fraction = Double(step) / 100
            if dock.contentView !== tile { dock.contentView = tile }
        } else {
            dock.contentView = nil
        }
        dock.display()
    }
}
