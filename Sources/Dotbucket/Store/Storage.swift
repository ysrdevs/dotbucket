import Foundation

/// What a kind of store can do, so a window offers only that.
struct StoreTraits: Equatable {
    /// How a path starts when written out: s3, sftp, ftp, https.
    var scheme = "s3"
    /// What follows the scheme in a path: nothing for S3, the server's name for a file server.
    var host = ""
    /// The top is a list of buckets. A file server has one tree and no buckets.
    var hasBuckets = true
    /// Links that let anyone read an object for a while.
    var canShare = true
    /// Objects have a storage class.
    var hasClasses = true
    /// An object has a web address of its own.
    var hasAddresses = true

    static let s3 = StoreTraits()
}

/// Anywhere files are kept: an S3 service or a file server. The window, the transfers and the checks talk
/// to this and nothing narrower. A place is a bucket and a key; a store without buckets uses the bucket ""
/// and keys counted from the top of the server, folders ending in a slash.
protocol Storage: AnyObject, Sendable {
    var traits: StoreTraits { get }

    /// Reads typed or pasted text as a place in this store.
    func parse(_ text: String, home: String?) -> S3Path?
    /// The folder a store without buckets opens at when the connection names none.
    func start() async throws -> String

    func listBuckets() async throws -> [BucketInfo]
    /// One page of what is directly in a folder.
    func page(bucket: String, prefix: String, token: String?, limit: Int) async throws -> ListPage
    /// Every object under a prefix, however deep. An empty folder comes as a key ending in a slash.
    func walk(bucket: String, prefix: String, each: ([S3Object]) async throws -> Void) async throws
    func measure(bucket: String, prefix: String, progress: ((Int, Int64) -> Void)?) async throws -> (count: Int, bytes: Int64)
    func head(bucket: String, key: String) async throws -> ObjectInfo
    func exists(bucket: String, key: String) async throws -> Bool
    /// Whether a key written without a closing slash is a folder.
    func isFolder(bucket: String, key: String) async throws -> Bool

    func makeFolder(bucket: String, key: String) async throws
    func deleteMany(bucket: String, keys: [String]) async throws -> [(key: String, error: S3Error)]
    func deleteTree(bucket: String, key: String, progress: ((Int) -> Void)?) async throws -> (deleted: Int, failed: [(key: String, error: S3Error)])
    func copyTree(from: S3Path, to: S3Path, progress: ((Int) -> Void)?) async throws -> [String]
    func moveTree(from: S3Path, to: S3Path, progress: ((Int) -> Void)?) async throws

    func address(bucket: String, key: String) -> URL?
    func link(bucket: String, key: String, seconds: Int) -> URL?

    /// Moves one file of a transfer. A second call after a stop picks up where the first one got to.
    func upload(_ job: FileJob, meter: ByteMeter) async throws
    func download(_ job: FileJob, meter: ByteMeter) async throws
    /// Puts a small file in place of the one at a key, as an editor's Save does. `keeping` is what the
    /// server said of the file before, so that what can be carried over to the new one is.
    func write(_ file: URL, bucket: String, key: String, keeping: ObjectInfo?) async throws
    /// Clears away what an upload that will not be finished left on the server.
    func abandon(_ job: FileJob) async
    /// Lets go of any connection held open.
    func shutDown()
}

extension Storage {
    func page(bucket: String, prefix: String) async throws -> ListPage {
        try await page(bucket: bucket, prefix: prefix, token: nil, limit: 1000)
    }

    /// A path as text: s3://bucket/key, sftp://host/folder/file.
    func text(bucket: String?, key: String) -> String {
        if traits.hasBuckets { return bucket.map { "\(traits.scheme)://\($0)/\(key)" } ?? "\(traits.scheme)://" }
        return "\(traits.scheme)://\(traits.host)/\(key)"
    }
}

// MARK: S3

extension S3Client: Storage {
    var traits: StoreTraits { .s3 }

    func parse(_ text: String, home: String?) -> S3Path? {
        S3Path.parse(text, endpoint: config.endpoint, home: home)
    }

    func start() async throws -> String { "" }

    func page(bucket: String, prefix: String, token: String?, limit: Int) async throws -> ListPage {
        try await list(bucket: bucket, prefix: prefix, delimiter: "/", token: token, maxKeys: limit)
    }

    func isFolder(bucket: String, key: String) async throws -> Bool {
        let page = try await list(bucket: bucket, prefix: key.hasSuffix("/") ? key : key + "/", maxKeys: 1)
        return !page.objects.isEmpty || !page.prefixes.isEmpty
    }

    func link(bucket: String, key: String, seconds: Int) -> URL? {
        shareLink(bucket: bucket, key: key, seconds: seconds)
    }

    func upload(_ job: FileJob, meter: ByteMeter) async throws {
        try await TransferEngine.s3Upload(job, client: self, meter: meter)
    }

    func download(_ job: FileJob, meter: ByteMeter) async throws {
        try await TransferEngine.s3Download(job, client: self, meter: meter)
    }

    /// An object can't be changed, only replaced: the new one is given the old one's type, labels, class and
    /// what it told browsers about caching. An access list set on the object alone is not carried over.
    func write(_ file: URL, bucket: String, key: String, keeping: ObjectInfo?) async throws {
        let data = try Data(contentsOf: file)
        var type = keeping?.contentType ?? ""
        if type.isEmpty { type = LocalNames.contentType(key.keyName) }
        let kept = keeping?.storageClass ?? ""
        try await put(bucket: bucket, key: key, data: data, contentType: type, metadata: keeping?.metadata ?? [:], storageClass: kept.isEmpty || kept == "STANDARD" ? nil : kept, headers: keeping?.headers ?? [:])
    }

    func abandon(_ job: FileJob) async {
        if let id = job.uploadID { try? await abortMultipart(bucket: job.bucket, key: job.key, uploadID: id) }
    }

    func shutDown() {}
}

// MARK: File servers

/// One thing in a folder of a file server.
struct RemoteItem: Hashable {
    var name: String
    var isFolder = false
    var size: Int64 = 0
    var modified: Date?
    /// rwxr-xr-x, when the server says.
    var mode = ""
    var owner = ""
    /// Where a link points, when the item is one.
    var link = ""
}

/// A server with real folders: SFTP, FTP, WebDAV. Each kind gives these few plain calls, with paths written
/// from the top ("/a/b", the top itself "/"); everything a window needs is built on them once, below.
protocol FileServer: Storage {
    /// What is directly in a folder.
    func items(in path: String) async throws -> [RemoteItem]
    /// One item, or nil when nothing is there.
    func item(at path: String) async throws -> RemoteItem?
    /// Makes one folder. The folder above is there.
    func makeDirectory(_ path: String) async throws
    func removeFile(_ path: String) async throws
    /// Removes a folder with nothing in it, unless `removesWholeFolders`.
    func removeDirectory(_ path: String) async throws
    /// Renames or moves, replacing a file already at the new name.
    func rename(_ from: String, to: String) async throws
    /// Adds the remote file's bytes from `offset` on to the end of `handle`.
    func fetch(_ path: String, offset: Int64, size: Int64, into handle: FileHandle, onBytes: @escaping @Sendable (Int64) -> Void) async throws
    /// Writes the local file's bytes from `offset` on to the remote file, which already holds the bytes
    /// before it. At offset 0 the remote file is made new.
    func send(_ file: URL, offset: Int64, size: Int64, to path: String, onBytes: @escaping @Sendable (Int64) -> Void) async throws
    /// The folder the server puts a new session in.
    func homePath() async throws -> String

    /// Removing a folder takes everything in it along, in one request.
    var removesWholeFolders: Bool { get }
    /// An upload that stopped can go on from where it was.
    var resumesUploads: Bool { get }
    /// A copy the server makes itself. False when it cannot: the bytes then go through this Mac.
    func copyOnServer(_ from: String, to: String) async throws -> Bool
}

/// Keys and server paths. A key has no slash in front; a folder's key has one behind.
enum FilePath {
    static func path(_ key: String) -> String {
        var body = key
        while body.hasSuffix("/") { body.removeLast() }
        return "/" + body
    }

    static func folderKey(_ path: String) -> String {
        let body = path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
        return body.isEmpty ? "" : body + "/"
    }

    static func join(_ folder: String, _ name: String) -> String {
        folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    /// Takes "." and ".." out of a path.
    static func tidy(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { _ = parts.popLast(); continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Reads what was typed into Go to on a file server: /a/b, a/b, or scheme://host/a/b.
    static func parse(_ typed: String) -> S3Path? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2, let first = text.first, first == "\"" || first == "'", text.last == first {
            text = String(text.dropFirst().dropLast())
        }
        guard !text.isEmpty else { return nil }
        if let scheme = text.range(of: "://") {
            let rest = text[scheme.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else { return S3Path(bucket: "", key: "") }
            text = String(rest[slash...]).removingPercentEncoding ?? String(rest[slash...])
        }
        let folder = text.hasSuffix("/")
        let tidy = FilePath.tidy(text)
        let key = String(tidy.dropFirst())
        return S3Path(bucket: "", key: key.isEmpty ? "" : (folder ? key + "/" : key))
    }

    static func modeWords(_ bits: UInt32) -> String {
        var words = ""
        for shift in stride(from: 6, through: 0, by: -3) {
            let part = (bits >> UInt32(shift)) & 7
            words += part & 4 != 0 ? "r" : "-"
            words += part & 2 != 0 ? "w" : "-"
            words += part & 1 != 0 ? "x" : "-"
        }
        return words
    }
}

extension S3Error {
    /// A refusal from a file server, in the same shape as S3's, so the window treats both alike.
    static func server(_ code: String, _ message: String = "") -> S3Error {
        S3Error(status: 0, code: code, message: message, region: nil)
    }
}

extension FileServer {
    var removesWholeFolders: Bool { false }
    var resumesUploads: Bool { true }
    func copyOnServer(_ from: String, to: String) async throws -> Bool { false }

    func parse(_ text: String, home: String?) -> S3Path? { FilePath.parse(text) }

    func start() async throws -> String { FilePath.folderKey(try await homePath()) }

    func listBuckets() async throws -> [BucketInfo] { [] }

    func page(bucket: String, prefix: String, token: String?, limit: Int) async throws -> ListPage {
        var page = ListPage()
        for item in try await items(in: FilePath.path(prefix)) {
            if item.isFolder {
                page.prefixes.append(prefix + item.name + "/")
                if let modified = item.modified { page.folderDates[prefix + item.name + "/"] = modified }
            } else {
                page.objects.append(S3Object(key: prefix + item.name, size: item.size, modified: item.modified, etag: "", storageClass: ""))
            }
        }
        return page
    }

    func walk(bucket: String, prefix: String, each: ([S3Object]) async throws -> Void) async throws {
        var waiting = [prefix]
        while let folder = waiting.popLast() {
            try Task.checkCancellation()
            let found = try await items(in: FilePath.path(folder))
            var batch: [S3Object] = []
            for item in found {
                if item.isFolder {
                    // A link to a folder is not followed: it may lead back up and never end.
                    if item.link.isEmpty { waiting.append(folder + item.name + "/") }
                } else {
                    batch.append(S3Object(key: folder + item.name, size: item.size, modified: item.modified, etag: "", storageClass: ""))
                }
            }
            if found.isEmpty, folder != prefix || !prefix.isEmpty {
                batch.append(S3Object(key: folder, size: 0, modified: nil, etag: "", storageClass: ""))
            }
            if !batch.isEmpty { try await each(batch) }
        }
    }

    func measure(bucket: String, prefix: String, progress: ((Int, Int64) -> Void)?) async throws -> (count: Int, bytes: Int64) {
        var count = 0
        var bytes: Int64 = 0
        try await walk(bucket: bucket, prefix: prefix) { objects in
            let files = objects.filter { !$0.key.hasSuffix("/") }
            count += files.count
            bytes += files.reduce(0) { $0 + $1.size }
            progress?(count, bytes)
        }
        return (count, bytes)
    }

    func head(bucket: String, key: String) async throws -> ObjectInfo {
        guard let item = try await item(at: FilePath.path(key)) else { throw S3Error.server("NotFound") }
        var extras: [(String, String)] = []
        if !item.mode.isEmpty { extras.append(("Permissions", item.mode)) }
        if !item.owner.isEmpty { extras.append(("Owner", item.owner)) }
        if !item.link.isEmpty { extras.append(("Link to", item.link)) }
        return ObjectInfo(key: key, size: item.size, modified: item.modified, etag: "", contentType: LocalNames.contentType(key.keyName), storageClass: "", metadata: [:], extras: extras)
    }

    func exists(bucket: String, key: String) async throws -> Bool {
        try await item(at: FilePath.path(key)) != nil
    }

    func isFolder(bucket: String, key: String) async throws -> Bool {
        try await item(at: FilePath.path(key))?.isFolder == true
    }

    func makeFolder(bucket: String, key: String) async throws {
        // Upwards to the first folder that is there, then down again making each one that is not.
        var missing: [String] = []
        var path = FilePath.path(key)
        while path != "/" {
            if let item = try await item(at: path) {
                guard item.isFolder else { throw LocalError("\((path as NSString).lastPathComponent) is a file.") }
                break
            }
            missing.append(path)
            path = (path as NSString).deletingLastPathComponent
        }
        for path in missing.reversed() { try await makeDirectory(path) }
    }

    private func removeAll(_ path: String, count: inout Int, progress: ((Int) -> Void)?) async throws {
        if !removesWholeFolders {
            for item in try await items(in: path) {
                try Task.checkCancellation()
                let inner = FilePath.join(path, item.name)
                if item.isFolder, item.link.isEmpty {
                    try await removeAll(inner, count: &count, progress: progress)
                } else {
                    try await removeFile(inner)
                    count += 1
                    progress?(count)
                }
            }
        }
        try await removeDirectory(path)
    }

    func deleteTree(bucket: String, key: String, progress: ((Int) -> Void)?) async throws -> (deleted: Int, failed: [(key: String, error: S3Error)]) {
        let path = FilePath.path(key)
        guard path != "/" else { throw LocalError("The top folder can't be deleted.") }
        guard key.hasSuffix("/") else {
            try await removeFile(path)
            progress?(1)
            return (1, [])
        }
        var count = 0
        do {
            try await removeAll(path, count: &count, progress: progress)
            if count == 0 { count = 1; progress?(1) }
            return (count, [])
        } catch let error as S3Error {
            return (count, [(key, error)])
        }
    }

    func deleteMany(bucket: String, keys: [String]) async throws -> [(key: String, error: S3Error)] {
        var failed: [(key: String, error: S3Error)] = []
        for key in keys {
            try Task.checkCancellation()
            do {
                if key.hasSuffix("/") {
                    failed.append(contentsOf: try await deleteTree(bucket: bucket, key: key, progress: nil).failed)
                } else {
                    try await removeFile(FilePath.path(key))
                }
            } catch let error as S3Error {
                failed.append((key, error))
            }
        }
        return failed
    }

    /// One file from one place on the server to another, by way of this Mac when the server cannot copy.
    private func copyFile(_ from: String, to: String, size: Int64) async throws {
        if try await copyOnServer(from, to: to) { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dotbucket-copy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("copy")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        do {
            try await fetch(from, offset: 0, size: size, into: handle) { _ in }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        let part = to + FileServerNames.part
        do {
            try await send(file, offset: 0, size: size, to: part) { _ in }
            try await rename(part, to: to)
        } catch {
            try? await removeFile(part)
            throw error
        }
    }

    func copyTree(from: S3Path, to: S3Path, progress: ((Int) -> Void)?) async throws -> [String] {
        guard from.key.hasSuffix("/") else {
            let size = try await item(at: FilePath.path(from.key))?.size ?? 0
            try await copyFile(FilePath.path(from.key), to: FilePath.path(to.key), size: size)
            progress?(1)
            return [from.key]
        }
        guard !to.key.hasPrefix(from.key) else { throw LocalError("A folder can't go inside itself.") }
        var objects: [S3Object] = []
        try await walk(bucket: "", prefix: from.key) { objects.append(contentsOf: $0) }
        try await makeFolder(bucket: "", key: to.key)
        var made = Set<String>([to.key])
        var copied: [String] = []
        for object in objects {
            try Task.checkCancellation()
            let target = to.key + object.key.dropFirst(from.key.count)
            let folder = target.hasSuffix("/") ? target : target.parentPrefix
            if !folder.isEmpty, made.insert(folder).inserted { try await makeFolder(bucket: "", key: folder) }
            if !target.hasSuffix("/") {
                try await copyFile(FilePath.path(object.key), to: FilePath.path(target), size: object.size)
            }
            copied.append(object.key)
            progress?(copied.count)
        }
        return copied
    }

    func moveTree(from: S3Path, to: S3Path, progress: ((Int) -> Void)?) async throws {
        guard from != to else { return }
        if from.key.hasSuffix("/"), to.key.hasPrefix(from.key) { throw LocalError("A folder can't go inside itself.") }
        try await rename(FilePath.path(from.key), to: FilePath.path(to.key))
        progress?(1)
    }

    func address(bucket: String, key: String) -> URL? { nil }
    func link(bucket: String, key: String, seconds: Int) -> URL? { nil }

    // MARK: Transfers

    /// A file goes up under a spare name and takes its real one when it is whole, so a stop never leaves half
    /// a file where a whole one was.
    func upload(_ job: FileJob, meter: ByteMeter) async throws {
        if job.finished { return }
        if job.isFolder {
            try await makeFolder(bucket: "", key: job.key)
            job.finished = true
            return
        }
        let path = FilePath.path(job.key)
        let part = path + FileServerNames.part
        var have: Int64 = 0
        if job.moved > 0, resumesUploads, let there = try? await item(at: part), !there.isFolder, there.size <= job.size {
            have = there.size
        }
        // Bytes counted and not on the server are taken back; progress never runs ahead.
        if have != job.moved { meter.add(have - job.moved); job.moved = have }
        job.started = true
        try await send(job.local, offset: have, size: job.size, to: part) { count in
            meter.add(count)
            job.addMoved(count)
        }
        guard let landed = try await item(at: part), landed.size == job.size else {
            throw LocalError("The file changed while it was being sent.")
        }
        try await rename(part, to: path)
        job.finished = true
    }

    func download(_ job: FileJob, meter: ByteMeter) async throws {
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
        var have: Int64 = 0
        if job.moved > 0, let size = (try? manager.attributesOfItem(atPath: partial.path))?[.size] as? Int64, size <= job.size {
            have = size
        } else {
            try? manager.removeItem(at: partial)
            guard manager.createFile(atPath: partial.path, contents: nil) else { throw LocalError("Can't write to \(job.local.deletingLastPathComponent().lastPathComponent).") }
        }
        if have != job.moved { meter.add(have - job.moved); job.moved = have }
        if have < job.size {
            let handle = try FileHandle(forWritingTo: partial)
            do {
                try handle.seekToEnd()
                try await fetch(FilePath.path(job.key), offset: have, size: job.size, into: handle) { count in
                    meter.add(count)
                    job.addMoved(count)
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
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

    /// Written over the file itself, not beside it and renamed: the file keeps its owner and permissions.
    func write(_ file: URL, bucket: String, key: String, keeping: ObjectInfo?) async throws {
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64) ?? 0
        try await send(file, offset: 0, size: size, to: FilePath.path(key)) { _ in }
    }

    func abandon(_ job: FileJob) async {
        guard job.started, !job.isFolder else { return }
        try? await removeFile(FilePath.path(job.key) + FileServerNames.part)
    }
}

enum FileServerNames {
    /// What an unfinished upload is called on the server.
    static let part = ".dotbucket-part"
}
