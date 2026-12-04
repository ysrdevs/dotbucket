import Foundation

/// Runs `body` on every item, at most `limit` at a time. Stops at the first error.
func forEachConcurrent<Item: Sendable>(_ items: [Item], limit: Int, _ body: @escaping @Sendable (Item) async throws -> Void) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        var next = 0
        while next < items.count, next < limit {
            let item = items[next]
            group.addTask { try await body(item) }
            next += 1
        }
        while try await group.next() != nil {
            if next < items.count {
                let item = items[next]
                group.addTask { try await body(item) }
                next += 1
            }
        }
    }
}

/// Work on whole folders. S3 has no folders, only keys that share a beginning, so each of these walks the
/// keys under a prefix.
extension S3Client {
    /// Every object under a prefix, page by page, however deep.
    func walk(bucket: String, prefix: String, each: ([S3Object]) async throws -> Void) async throws {
        var token: String?
        repeat {
            try Task.checkCancellation()
            let page = try await list(bucket: bucket, prefix: prefix, delimiter: nil, token: token)
            if !page.objects.isEmpty { try await each(page.objects) }
            token = page.nextToken
        } while token != nil
    }

    /// How many objects are under a prefix and how much they hold. `progress` hears the running totals.
    func measure(bucket: String, prefix: String, progress: ((Int, Int64) -> Void)? = nil) async throws -> (count: Int, bytes: Int64) {
        var count = 0
        var bytes: Int64 = 0
        try await walk(bucket: bucket, prefix: prefix) { objects in
            count += objects.count
            bytes += objects.reduce(0) { $0 + $1.size }
            progress?(count, bytes)
        }
        return (count, bytes)
    }

    /// Deletes an object, or everything under a folder's prefix. Gives back how many went and what would not.
    func deleteTree(bucket: String, key: String, progress: ((Int) -> Void)? = nil) async throws -> (deleted: Int, failed: [(key: String, error: S3Error)]) {
        guard key.hasSuffix("/") else {
            try await delete(bucket: bucket, key: key)
            progress?(1)
            return (1, [])
        }
        var deleted = 0
        var failed: [(key: String, error: S3Error)] = []
        // Deleting changes what later pages hold, so the keys are gathered first.
        var keys: [String] = []
        try await walk(bucket: bucket, prefix: key) { keys.append(contentsOf: $0.map(\.key)) }
        var start = 0
        while start < keys.count {
            try Task.checkCancellation()
            let batch = Array(keys[start..<min(start + 1000, keys.count)])
            let refused = try await deleteMany(bucket: bucket, keys: batch)
            failed.append(contentsOf: refused)
            deleted += batch.count - refused.count
            progress?(deleted)
            start += batch.count
        }
        return (deleted, failed)
    }

    /// Copies one object, in parts when it is too big for a single request.
    func copyObject(from: S3Path, to: S3Path, size: Int64) async throws {
        guard size > singleCopyLimit else {
            try await copy(from: from, to: to)
            return
        }
        let info = try await head(bucket: from.bucket, key: from.key)
        let id = try await createMultipart(bucket: to.bucket, key: to.key, contentType: info.contentType.isEmpty ? "application/octet-stream" : info.contentType, metadata: info.metadata)
        do {
            var ranges: [(Int, ClosedRange<Int64>)] = []
            var offset: Int64 = 0
            while offset < size {
                let end = min(offset + copyPartSize, size) - 1
                ranges.append((ranges.count + 1, offset...end))
                offset = end + 1
            }
            let parts = Parts()
            try await forEachConcurrent(ranges, limit: 4) { [self] entry in
                let etag = try await uploadPartCopy(from: from, range: entry.1, bucket: to.bucket, key: to.key, uploadID: id, number: entry.0)
                await parts.add(PartRecord(number: entry.0, etag: etag))
            }
            try await completeMultipart(bucket: to.bucket, key: to.key, uploadID: id, parts: await parts.all)
        } catch {
            try? await abortMultipart(bucket: to.bucket, key: to.key, uploadID: id)
            throw error
        }
    }

    /// Copies an object, or a folder with everything under it, to a new key. Gives back the keys that were
    /// copied, so a move deletes exactly those and nothing that arrived meanwhile.
    func copyTree(from: S3Path, to: S3Path, progress: ((Int) -> Void)? = nil) async throws -> [String] {
        guard from.key.hasSuffix("/") else {
            let size = try await list(bucket: from.bucket, prefix: from.key, delimiter: nil, maxKeys: 1).objects.first { $0.key == from.key }?.size ?? 0
            try await copyObject(from: from, to: to, size: size)
            progress?(1)
            return [from.key]
        }
        guard !(from.bucket == to.bucket && to.key.hasPrefix(from.key)) else {
            throw LocalError("A folder can't go inside itself.")
        }
        var objects: [S3Object] = []
        try await walk(bucket: from.bucket, prefix: from.key) { objects.append(contentsOf: $0) }
        let done = Tally()
        try await forEachConcurrent(objects, limit: 8) { [self] object in
            let target = S3Path(bucket: to.bucket, key: to.key + object.key.dropFirst(from.key.count))
            try await copyObject(from: S3Path(bucket: from.bucket, key: object.key), to: target, size: object.size)
            let count = await done.add(object.key)
            progress?(count)
        }
        // An empty folder is only its marker; a folder with no marker and no objects still arrives.
        if objects.isEmpty { try await put(bucket: to.bucket, key: to.key, data: Data()) }
        return await done.keys
    }

    /// Moves an object or a folder: a copy, then the originals are deleted. S3 has no rename.
    func moveTree(from: S3Path, to: S3Path, progress: ((Int) -> Void)? = nil) async throws {
        guard from != to else { return }
        let copied = try await copyTree(from: from, to: to, progress: progress)
        var start = 0
        while start < copied.count {
            let batch = Array(copied[start..<min(start + 1000, copied.count)])
            let refused = try await deleteMany(bucket: from.bucket, keys: batch)
            if let first = refused.first { throw first.error }
            start += batch.count
        }
    }

    /// Makes an empty folder: an object with no bytes whose key ends in a slash.
    func makeFolder(bucket: String, key: String) async throws {
        try await put(bucket: bucket, key: key.hasSuffix("/") ? key : key + "/", data: Data(), contentType: "application/x-directory")
    }

    /// Whether anything is at a key: an object by that exact name, or anything under it as a folder.
    func exists(bucket: String, key: String) async throws -> Bool {
        if !key.hasSuffix("/") {
            // Among the keys that start the same way, the exact one sorts first.
            let page = try await list(bucket: bucket, prefix: key, delimiter: nil, maxKeys: 1)
            if page.objects.first?.key == key { return true }
        }
        let folder = key.hasSuffix("/") ? key : key + "/"
        return try await !list(bucket: bucket, prefix: folder, delimiter: nil, maxKeys: 1).objects.isEmpty
    }
}

private actor Parts {
    private(set) var all: [PartRecord] = []
    func add(_ part: PartRecord) { all.append(part) }
}

private actor Tally {
    private(set) var keys: [String] = []
    func add(_ key: String) -> Int {
        keys.append(key)
        return keys.count
    }
}
