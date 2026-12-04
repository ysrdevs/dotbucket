import Foundation
import zlib

/// Checks of every S3 call the app makes, against the fake server: real sockets, real signatures, made-up data.
@MainActor
enum S3SelfTest {
    /// A gzip file holding `text`.
    static func gzip(_ text: String) -> Data {
        let plain = Data(text.utf8)
        let deflated = (try? (plain as NSData).compressed(using: .zlib) as Data) ?? Data()
        var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3])
        out.append(deflated)
        var crc = UInt32(plain.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(plain.count)) }).littleEndian
        var size = UInt32(plain.count).littleEndian
        out.append(Data(bytes: &crc, count: 4))
        out.append(Data(bytes: &size, count: 4))
        return out
    }

    static func code(_ body: () async throws -> Void) async -> String {
        do {
            try await body()
            return "ok"
        } catch let error as S3Error {
            return error.code
        } catch is CancellationError {
            return "cancelled"
        } catch let error as LocalError {
            return error.words
        } catch {
            return "\(error)"
        }
    }

    static func run() async {
        let check = SelfTest.check
        let server = FakeS3()
        do { try server.start() } catch {
            check(false, "the fake server starts")
            return
        }
        check(server.port > 0, "the fake server listens on 127.0.0.1:\(server.port)")
        server.makeBucket("photos")
        server.makeBucket("docs")
        let s3 = SelfTest.client(server)

        do {
            // MARK: Who may ask
            let buckets = try await s3.listBuckets()
            check(buckets.map(\.name) == ["docs", "photos"] && buckets[0].created != nil, "buckets are listed, with their dates")
            check(server.requests.last?.hasPrefix("GET 127.0.0.1:\(server.port)/") == true, "the request went to the server by its address")
            let wrongSecret = SelfTest.client(server, secret: "not the secret")
            var said = ""
            do { _ = try await wrongSecret.listBuckets() } catch { said = error.plainWords }
            check(said == "The secret key is wrong.", "a wrong secret is refused, and said plainly (\(said))")
            let stranger = S3Client(S3Config(endpoint: Endpoint(server.address), region: "us-east-1", addressing: .path, credentials: Credentials(accessKey: "AKIDNOBODY", secretKey: "x", sessionToken: nil)))
            do { _ = try await stranger.listBuckets() } catch { said = error.plainWords }
            check(said == "The access key is not known.", "an unknown access key is refused (\(said))")
            server.with { $0.sessionToken = "temporary/token+1" }
            check(await code { _ = try await s3.listBuckets() } == "InvalidToken", "a server that wants a session token refuses a request without one")
            let temporary = SelfTest.client(server, token: "temporary/token+1")
            check(await code { _ = try await temporary.listBuckets() } == "ok", "with the token, signed in, the request is taken")
            server.with { $0.sessionToken = nil }
            server.with { $0.denyListBuckets = true }
            var denied = false
            do { _ = try await s3.listBuckets() } catch let error as S3Error { denied = error.isDenied && error.plain == "Access denied." }
            check(denied, "a key that may not list buckets is told so")
            server.with { $0.denyListBuckets = false }

            // MARK: Names of every kind, there and back
            let names = [
                "plain.txt", "with space.txt", "a+b plus.txt", "50%25 off%.txt", "amp&ersand <tag> 'q' \"dq\".txt", "日本語/ファイル.txt", "emoji 😀.png",
                "marks =;,@:$!*()[]{}.txt", "deep/er/and deeper/file.txt", "question?mark#hash.txt", "back\\slash.txt", "~tilde^caret`tick|bar.txt",
                "trailing space ", "double//slash.txt", "café.txt",
            ]
            for (index, name) in names.enumerated() {
                try await s3.put(bucket: "photos", key: name, data: Data("body \(index)".utf8), contentType: "text/plain")
            }
            check(names.allSatisfy { server.object("photos", $0) != nil }, "fifteen awkward names are stored under exactly those names")
            var same = true
            for (index, name) in names.enumerated() {
                let got = try await s3.get(bucket: "photos", key: name)
                if got.data != Data("body \(index)".utf8) { same = false; print("  differs: \(name)") }
            }
            check(same, "and each is read back with its own bytes")
            var listed = Set<String>()
            try await s3.walk(bucket: "photos", prefix: "") { listed.formUnion($0.map(\.key)) }
            check(listed == Set(names), "a listing gives the same names back, letter for letter (\(listed.count) of \(names.count))")
            server.with { $0.plainNames = true }
            listed = []
            try await s3.walk(bucket: "photos", prefix: "") { listed.formUnion($0.map(\.key)) }
            // XML itself folds a carriage return and cannot hold some characters; none of these names has them.
            check(listed == Set(names), "a service that sends names as they are is read as well (\(listed.count) of \(names.count))")
            server.with { $0.plainNames = false }

            // MARK: One object
            let etag = try await s3.put(bucket: "docs", key: "notes/readme.md", data: Data("# Hello".utf8), contentType: "text/markdown", metadata: ["Author": "Robin", "project": "Aurora  one"], storageClass: "STANDARD_IA")
            check(etag == Hash.md5Hex(Data("# Hello".utf8)), "an upload gives back the object's tag")
            var info = try await s3.head(bucket: "docs", key: "notes/readme.md")
            check(info.size == 7 && info.contentType == "text/markdown" && info.etag == etag && info.storageClass == "STANDARD_IA" && info.modified != nil, "details: size, type, tag, class and date")
            check(info.metadata == ["author": "Robin", "project": "Aurora  one"], "details: the object's own labels (\(info.metadata))")
            server.put("docs", "site/app.js", Data("js".utf8), type: "text/javascript", headers: ["cache-control": "max-age=3600", "content-disposition": "inline"])
            info = try await s3.head(bucket: "docs", key: "site/app.js")
            check(info.extras.contains { $0.0 == "Cache" && $0.1 == "max-age=3600" } && info.extras.contains { $0.0 == "Disposition" } && info.storageClass == "STANDARD", "details: caching and other headers, and STANDARD when no class is named")
            let big = SelfTest.bytes(300_000)
            try await s3.put(bucket: "docs", key: "blob.bin", data: big)
            let middle = try await s3.get(bucket: "docs", key: "blob.bin", range: 1000...1999)
            check(middle.data == big.subdata(in: 1000..<2000) && middle.response.statusCode == 206, "a run of bytes from the middle of an object")
            let tail = try await s3.get(bucket: "docs", key: "blob.bin", range: 299_000...299_999)
            check(tail.data == big.subdata(in: 299_000..<300_000), "the last run of bytes")
            check(await code { _ = try await s3.get(bucket: "docs", key: "blob.bin", range: 0...9, ifMatch: "0000") } == "PreconditionFailed", "an object that changed since it was listed is refused")
            check(await code { _ = try await s3.get(bucket: "docs", key: "blob.bin", range: 0...9, ifMatch: Hash.md5Hex(big)) } == "ok", "and taken when its tag still matches")
            var missing = false
            do { _ = try await s3.head(bucket: "docs", key: "nothing here") } catch let error as S3Error { missing = error.isMissing && error.plain == "Not found." }
            check(missing, "details of a missing object: not found")
            check(await code { _ = try await s3.get(bucket: "docs", key: "nothing here") } == "NoSuchKey", "reading a missing object: no such key")
            var noBucket = ""
            do { _ = try await s3.list(bucket: "no-such-bucket") } catch { noBucket = error.plainWords }
            check(noBucket == "No such bucket.", "a missing bucket is said plainly")
            let receivedBox = Box()
            let counted = try await s3.get(bucket: "docs", key: "blob.bin") { receivedBox.add($0) }
            check(counted.data.count == 300_000 && receivedBox.value == 300_000, "bytes are counted as they arrive (\(receivedBox.value))")
            let sentBox = Box()
            try await s3.put(bucket: "docs", key: "blob2.bin", data: big) { sentBox.add($0) }
            check(sentBox.value == 300_000, "and as they go out (\(sentBox.value))")
            let zipped = gzip("squeezed words squeezed words squeezed words")
            server.put("docs", "site/squeezed.txt", zipped, type: "text/plain", headers: ["content-encoding": "gzip"])
            let raw = try await s3.get(bucket: "docs", key: "site/squeezed.txt")
            check(raw.data == zipped || raw.data == Data("squeezed words squeezed words squeezed words".utf8), "an object stored compressed arrives \(raw.data == zipped ? "as stored" : "unpacked by macOS") (\(raw.data.count) of \(zipped.count) bytes)")

            // MARK: Folders and pages
            server.makeBucket("big")
            for i in 0..<2500 { server.put("big", String(format: "logs/2026/day-%04d.log", i), Data("x".utf8)) }
            for i in 0..<30 { server.put("big", String(format: "logs/archive-%02d/part.gz", i), Data("yy".utf8)) }
            server.put("big", "logs/", Data())
            server.put("big", "readme.txt", Data("r".utf8))
            let top = try await s3.list(bucket: "big")
            check(top.prefixes == ["logs/"] && top.objects.map(\.key) == ["readme.txt"] && top.nextToken == nil, "a bucket's top: one folder, one file")
            let logs = try await s3.list(bucket: "big", prefix: "logs/")
            check(logs.prefixes.count == 31 && logs.prefixes.first == "logs/2026/" && logs.prefixes.last == "logs/archive-29/" && logs.objects.map(\.key) == ["logs/"], "inside a folder: its folders, and its own marker as the only object")
            var pages = 0
            var keys: [String] = []
            var token: String?
            repeat {
                let page = try await s3.list(bucket: "big", prefix: "logs/2026/", token: token)
                pages += 1
                keys.append(contentsOf: page.objects.map(\.key))
                token = page.nextToken
            } while token != nil
            check(pages == 3 && keys.count == 2500 && Set(keys).count == 2500 && keys == keys.sorted(), "2,500 objects come in three pages, each once, in order")
            var first = try await s3.list(bucket: "big", prefix: "logs/", maxKeys: 10)
            var folders = first.prefixes
            while let next = first.nextToken {
                first = try await s3.list(bucket: "big", prefix: "logs/", token: next, maxKeys: 10)
                folders.append(contentsOf: first.prefixes)
            }
            check(folders.count == 31 && Set(folders).count == 31, "folders are paged too, none twice, with thousands of keys inside one of them")
            let after = try await s3.list(bucket: "big", prefix: "logs/2026/", startAfter: "logs/2026/day-2497.log")
            check(after.objects.map(\.key) == ["logs/2026/day-2498.log", "logs/2026/day-2499.log"], "a listing can start after a name")
            let totals = try await s3.measure(bucket: "big", prefix: "logs/")
            check(totals.count == 2531 && totals.bytes == 2560, "a folder is measured through all its levels (\(totals.count) objects, \(totals.bytes) bytes)")
            let small = try await s3.list(bucket: "big", prefix: "logs/2026/day-000", delimiter: "/")
            check(small.objects.count == 10, "a prefix need not end at a slash: names that start alike are found")
            for i in 0..<25_000 { server.put("big", String(format: "many/file-%05d.dat", i), Data(), saidSize: Int64(i)) }
            let began = Date()
            var many = 0
            try await s3.walk(bucket: "big", prefix: "many/") { many += $0.count }
            let took = Date().timeIntervalSince(began)
            check(many == 25_000, "25,000 objects are listed in \(String(format: "%.2f", took)) s")

            // MARK: Deleting
            try await s3.delete(bucket: "docs", key: "blob2.bin")
            check(server.object("docs", "blob2.bin") == nil, "one object is deleted")
            check(await code { try await s3.delete(bucket: "docs", key: "was never here") } == "ok", "deleting what is not there is no error, as on S3")
            var refused = try await s3.deleteMany(bucket: "photos", keys: names)
            check(refused.isEmpty && server.keys("photos").isEmpty, "fifteen awkward names are deleted in one request")
            server.with { $0.noBatchDelete = true }
            server.put("photos", "one.txt", text: "1")
            server.put("photos", "two.txt", text: "2")
            server.clearLog()
            refused = try await s3.deleteMany(bucket: "photos", keys: ["one.txt", "two.txt"])
            check(refused.isEmpty && server.keys("photos").isEmpty && server.requests(with: "DELETE ") == 2, "a service without batch delete gets them one by one")
            server.with { $0.noBatchDelete = false }
            let gone = try await s3.deleteTree(bucket: "big", key: "logs/")
            check(gone.deleted == 2531 && gone.failed.isEmpty && server.keys("big").count == 25_001, "a folder of 2,531 objects is deleted in batches, and nothing beside it")

            // MARK: Copying
            try await s3.copy(from: S3Path(bucket: "docs", key: "notes/readme.md"), to: S3Path(bucket: "photos", key: "copy of readme.md"))
            var copy = server.object("photos", "copy of readme.md")
            check(copy?.data == Data("# Hello".utf8) && copy?.metadata["author"] == "Robin" && copy?.contentType == "text/markdown", "a copy to another bucket keeps bytes, type and labels")
            try await s3.copy(from: S3Path(bucket: "docs", key: "notes/readme.md"), to: S3Path(bucket: "docs", key: "notes/readme.md"), replacing: ("text/plain", ["Reviewed": "yes"]))
            copy = server.object("docs", "notes/readme.md")
            check(copy?.contentType == "text/plain" && copy?.metadata == ["reviewed": "yes"] && copy?.data == Data("# Hello".utf8), "a copy onto itself changes type and labels and leaves the bytes")
            check(await code { try await s3.copy(from: S3Path(bucket: "docs", key: "no such"), to: S3Path(bucket: "docs", key: "x")) } == "NoSuchKey", "copying what is not there is refused")
            let large = SelfTest.bytes(12 << 20, seed: 7)
            server.put("docs", "video/long film.mov", large, type: "video/quicktime", metadata: ["camera": "A7"])
            server.with { $0.maxSingleCopy = 6 << 20 }
            check(await code { try await s3.copy(from: S3Path(bucket: "docs", key: "video/long film.mov"), to: S3Path(bucket: "docs", key: "x.mov")) } == "InvalidRequest", "the server refuses to copy a large object in one request")
            s3.singleCopyLimit = 6 << 20
            s3.copyPartSize = 5 << 20
            server.clearLog()
            try await s3.copyObject(from: S3Path(bucket: "docs", key: "video/long film.mov"), to: S3Path(bucket: "photos", key: "films/long film.mov"), size: Int64(large.count))
            copy = server.object("photos", "films/long film.mov")
            check(copy?.data == large && copy?.contentType == "video/quicktime" && copy?.metadata["camera"] == "A7", "so a large object is copied in parts, and arrives whole with its type and labels")
            check(server.requests(with: "partNumber=") == 3 && server.pendingUploads == 0 && copy?.etag.hasSuffix("-3") == true, "three parts were copied and nothing was left unfinished")
            server.with { $0.maxSingleCopy = 5 << 30 }
            s3.singleCopyLimit = 5 << 30

            // MARK: Uploads in parts
            let id = try await s3.createMultipart(bucket: "docs", key: "parts/whole.bin", contentType: "application/x-test", metadata: ["made": "in parts"])
            let pending = try await s3.listUploads(bucket: "docs")
            check(pending.map(\.key) == ["parts/whole.bin"] && pending.first?.uploadID == id, "an upload that was started shows as unfinished")
            let slices = [large.subdata(in: 0..<(5 << 20)), large.subdata(in: (5 << 20)..<(10 << 20)), large.subdata(in: (10 << 20)..<(12 << 20))]
            var records: [PartRecord] = []
            // Out of order, as parts sent side by side arrive.
            for number in [3, 1, 2] {
                let tag = try await s3.uploadPart(bucket: "docs", key: "parts/whole.bin", uploadID: id, number: number, data: slices[number - 1])
                records.append(PartRecord(number: number, etag: tag))
            }
            let whole = try await s3.completeMultipart(bucket: "docs", key: "parts/whole.bin", uploadID: id, parts: records)
            let stored = server.object("docs", "parts/whole.bin")
            check(stored?.data == large && whole.hasSuffix("-3") && stored?.contentType == "application/x-test" && stored?.metadata["made"] == "in parts", "three parts sent out of order become one object, whole, with its type and labels")
            check(server.pendingUploads == 0, "and the upload is no longer unfinished")
            let second = try await s3.createMultipart(bucket: "docs", key: "parts/small.bin")
            let a = try await s3.uploadPart(bucket: "docs", key: "parts/small.bin", uploadID: second, number: 1, data: Data("tiny".utf8))
            let b = try await s3.uploadPart(bucket: "docs", key: "parts/small.bin", uploadID: second, number: 2, data: Data("tiny too".utf8))
            check(await code { try await s3.completeMultipart(bucket: "docs", key: "parts/small.bin", uploadID: second, parts: [PartRecord(number: 1, etag: a), PartRecord(number: 2, etag: b)]) } == "EntityTooSmall", "parts that are too small are refused by the server, and the refusal comes through")
            check(await code { try await s3.completeMultipart(bucket: "docs", key: "parts/small.bin", uploadID: second, parts: [PartRecord(number: 1, etag: "wrong")]) } == "InvalidPart", "a part with the wrong tag is refused")
            try await s3.abortMultipart(bucket: "docs", key: "parts/small.bin", uploadID: second)
            check(server.pendingUploads == 0 && server.object("docs", "parts/small.bin") == nil, "an upload that is stopped leaves nothing behind")
            check(await code { _ = try await s3.uploadPart(bucket: "docs", key: "parts/small.bin", uploadID: second, number: 1, data: Data()) } == "NoSuchUpload", "and takes no more parts")

            // MARK: Whole folders
            for path in ["trip/a.jpg", "trip/b.jpg", "trip/day 2/c.jpg", "trip/day 2/raw/d.dng", "trip-notes.txt", "trip.txt"] {
                server.put("photos", path, text: path)
            }
            try await s3.makeFolder(bucket: "photos", key: "trip/empty")
            check(server.object("photos", "trip/empty/")?.data.isEmpty == true, "a new folder is an empty object whose name ends in a slash")
            var copied = try await s3.copyTree(from: S3Path(bucket: "photos", key: "trip/"), to: S3Path(bucket: "docs", key: "backup/trip/"))
            check(copied.count == 5 && server.object("docs", "backup/trip/day 2/raw/d.dng")?.data == Data("trip/day 2/raw/d.dng".utf8) && server.object("docs", "backup/trip/empty/") != nil, "a folder is copied to another bucket with everything under it, its empty folder too")
            check(server.object("docs", "backup/trip-notes.txt") == nil && server.object("docs", "backup/trip.txt") == nil, "and nothing that merely starts with the same letters")
            check(await code { _ = try await s3.copyTree(from: S3Path(bucket: "photos", key: "trip/"), to: S3Path(bucket: "photos", key: "trip/inside/")) } == "A folder can't go inside itself.", "a folder cannot be copied into itself")
            try await s3.moveTree(from: S3Path(bucket: "photos", key: "trip/"), to: S3Path(bucket: "photos", key: "journey/"))
            let afterMove = server.keys("photos").filter { $0.hasPrefix("trip") || $0.hasPrefix("journey") }
            check(afterMove == ["journey/a.jpg", "journey/b.jpg", "journey/day 2/c.jpg", "journey/day 2/raw/d.dng", "journey/empty/", "trip-notes.txt", "trip.txt"], "a folder is renamed: everything arrives, the old names are gone, neighbours stay")
            try await s3.moveTree(from: S3Path(bucket: "photos", key: "trip.txt"), to: S3Path(bucket: "photos", key: "journey/trip.txt"))
            check(server.object("photos", "trip.txt") == nil && server.object("photos", "journey/trip.txt")?.data == Data("trip.txt".utf8), "one object is moved")
            copied = try await s3.copyTree(from: S3Path(bucket: "photos", key: "journey/empty/"), to: S3Path(bucket: "photos", key: "journey/empty copy/"))
            check(server.object("photos", "journey/empty copy/") != nil, "an empty folder is copied")
            let existsFile = try await s3.exists(bucket: "photos", key: "journey/a.jpg")
            let existsFolder = try await s3.exists(bucket: "photos", key: "journey")
            let existsFolderSlash = try await s3.exists(bucket: "photos", key: "journey/day 2/")
            let existsNot = try await s3.exists(bucket: "photos", key: "journey/a")
            server.put("photos", "report-old.txt", text: "x")
            server.put("photos", "report/q1.txt", text: "x")
            let trap = try await s3.exists(bucket: "photos", key: "report")
            let trapNot = try await s3.exists(bucket: "photos", key: "repor")
            check(existsFile && existsFolder && existsFolderSlash && !existsNot && trap && !trapNot, "what exists: an object by its exact name, a folder by anything under it, and not a name that only starts alike")

            // MARK: When things go wrong
            server.clearLog()
            server.with { $0.faults = [FakeS3.Fault(method: "GET", contains: "list-type", status: 503, code: "SlowDown", times: 2)] }
            let patient = try await s3.list(bucket: "docs", prefix: "notes/")
            check(patient.objects.count == 1 && server.requests(with: "list-type") == 3, "a busy server is asked again, and the third try is taken")
            server.clearLog()
            server.with { $0.faults = [FakeS3.Fault(method: "GET", contains: "list-type", status: 500, code: "InternalError", times: 50)] }
            var gaveUp = ""
            do { _ = try await s3.list(bucket: "docs") } catch { gaveUp = error.plainWords }
            check(gaveUp == "The server is busy. Try again." && server.requests(with: "list-type") == 4, "after four tries it gives up and says so (\(gaveUp))")
            server.clearLog()
            server.with { $0.faults = [FakeS3.Fault(method: "GET", contains: "list-type", status: 403, code: "AccessDenied", times: 1)] }
            check(await code { _ = try await s3.list(bucket: "docs") } == "AccessDenied" && server.requests(with: "list-type") == 1, "a refusal is not asked again")
            server.clearLog()
            server.with { $0.faults = [FakeS3.Fault(method: "PUT", contains: nil, status: 0, code: "", times: 1)] }
            let net = Box()
            try await s3.put(bucket: "docs", key: "dropped.bin", data: big) { net.add($0) }
            check(server.object("docs", "dropped.bin")?.data == big && server.requests(with: "PUT ") == 2, "a line that drops mid-upload is tried again, and the object arrives whole")
            check(net.value == 300_000, "bytes counted in the failed try are taken back (\(net.value))")
            server.with { $0.faults = [] }
            let nowhere = S3Client(S3Config(endpoint: Endpoint("http://127.0.0.1:1"), region: "us-east-1", addressing: .path, credentials: Credentials(accessKey: "a", secretKey: "b", sessionToken: nil)))
            nowhere.backoff = 0.01
            var unreachable = ""
            do { _ = try await nowhere.listBuckets() } catch { unreachable = error.plainWords }
            check(unreachable == "Can't reach 127.0.0.1.", "a server that is not there is said plainly (\(unreachable))")
            server.with { $0.delay = 3 }
            let slow = Task { try await s3.list(bucket: "docs") }
            try? await Task.sleep(nanoseconds: 150_000_000)
            let cancelledAt = Date()
            slow.cancel()
            var stopped = false
            do { _ = try await slow.value } catch is CancellationError { stopped = true } catch {}
            check(stopped && Date().timeIntervalSince(cancelledAt) < 1, "a request that is cancelled stops at once, not when the server answers")
            server.with { $0.delay = 0 }

            // MARK: Regions and clocks
            server.makeBucket("eu-data", region: "eu-west-1")
            server.put("eu-data", "hello.txt", text: "hallo")
            server.clearLog()
            let abroad = try await s3.list(bucket: "eu-data")
            check(abroad.objects.map(\.key) == ["hello.txt"] && server.requests(with: "eu-data") == 2 && s3.region(for: "eu-data") == "eu-west-1", "a bucket in another region: the server names the region and the request is signed again for it")
            server.clearLog()
            _ = try await s3.get(bucket: "eu-data", key: "hello.txt")
            check(server.requests(with: "eu-data") == 1 && s3.region(for: "docs") == "us-east-1", "after that the bucket's region is remembered, and other buckets keep theirs")
            let skewed = SelfTest.client(server)
            server.with { $0.clockSkew = 3 * 3600 }
            server.clearLog()
            let late = try await skewed.list(bucket: "docs", prefix: "notes/")
            check(late.objects.count == 1 && server.requests(with: "list-type") == 2, "a clock three hours off: the server's own time is used for a second try")
            server.clearLog()
            _ = try await skewed.list(bucket: "docs", prefix: "notes/")
            check(server.requests(with: "list-type") == 1, "and for every request after it")
            let skewedLink = skewed.shareLink(bucket: "docs", key: "notes/readme.md", seconds: 60)!
            let viaSkew = try await URLSession.shared.data(from: skewedLink)
            check((viaSkew.1 as? HTTPURLResponse)?.statusCode == 200, "a share link made then is dated by the server's clock, so it works")
            server.with { $0.clockSkew = 0 }

            // MARK: A key that may only see one folder
            server.makeBucket("team")
            for path in ["reports/2026/q1.pdf", "reports/2026/q2.pdf", "reports/2026/drafts/q3.pdf", "reports/2025/q4.pdf", "private/salaries.xlsx"] {
                server.put("team", path, text: path)
            }
            server.with { $0.scope = ("team", "reports/2026/") }
            let scoped = try await s3.list(bucket: "team", prefix: "reports/2026/")
            check(scoped.objects.map(\.key) == ["reports/2026/q1.pdf", "reports/2026/q2.pdf"] && scoped.prefixes == ["reports/2026/drafts/"], "a key tied to one folder lists that folder")
            let c1 = await code { _ = try await s3.listBuckets() }
            let c2 = await code { _ = try await s3.list(bucket: "team") }
            let c3 = await code { _ = try await s3.list(bucket: "team", prefix: "reports/") }
            let c4 = await code { _ = try await s3.get(bucket: "team", key: "private/salaries.xlsx") }
            let c5 = await code { _ = try await s3.list(bucket: "docs") }
            check([c1, c2, c3, c4, c5].allSatisfy { $0 == "AccessDenied" }, "and is refused the bucket list, the bucket's top, the folder above, other folders and other buckets")
            try await s3.put(bucket: "team", key: "reports/2026/q3.pdf", data: Data("new".utf8))
            _ = try await s3.get(bucket: "team", key: "reports/2026/q3.pdf")
            try await s3.moveTree(from: S3Path(bucket: "team", key: "reports/2026/q3.pdf"), to: S3Path(bucket: "team", key: "reports/2026/drafts/q3 final.pdf"))
            let scopedGone = try await s3.deleteTree(bucket: "team", key: "reports/2026/drafts/")
            check(scopedGone.deleted == 2 && server.object("team", "reports/2026/q1.pdf") != nil, "inside its folder it uploads, reads, moves and deletes")
            let refusedOutside = try await s3.deleteMany(bucket: "team", keys: ["reports/2026/q1.pdf", "private/salaries.xlsx"])
            check(refusedOutside.map(\.key) == ["private/salaries.xlsx"] && refusedOutside.first?.error.isDenied == true && server.object("team", "private/salaries.xlsx") != nil, "a batch delete says which keys were refused, and those stay")
            server.with { $0.scope = nil }

            // MARK: The bucket in the host name
            let named = SelfTest.client(server, named: true)
            server.clearLog()
            try await named.put(bucket: "photos", key: "by name/hello world.txt", data: Data("hi".utf8), contentType: "text/plain")
            let byName = try await named.get(bucket: "photos", key: "by name/hello world.txt")
            let listedByName = try await named.list(bucket: "photos", prefix: "by name/")
            check(byName.data == Data("hi".utf8) && listedByName.objects.count == 1, "with the bucket in the host name, upload, read and list work")
            check(server.requests.allSatisfy { $0.contains(" photos.localhost:\(server.port)/") } && server.requests.contains { $0.hasSuffix("/by%20name/hello%20world.txt") }, "and the requests really went to photos.localhost, with the key alone as the path")

            // MARK: Links
            let link = s3.shareLink(bucket: "docs", key: "notes/readme.md", seconds: 3600)!
            let fetched = try await URLSession.shared.data(from: link)
            check(fetched.0 == Data("# Hello".utf8) && (fetched.1 as? HTTPURLResponse)?.statusCode == 200, "a share link opens with no credentials at all")
            check(link.absoluteString.contains("X-Amz-Expires=3600") && !link.absoluteString.contains(server.secretKey) && link.absoluteString.hasPrefix("\(server.address)/docs/notes/readme.md?"), "it says how long it lasts and does not contain the secret")
            let tampered = URL(string: link.absoluteString.replacingOccurrences(of: "readme.md", with: "other.md"))!
            let tamperedAnswer = try await URLSession.shared.data(from: tampered)
            check((tamperedAnswer.1 as? HTTPURLResponse)?.statusCode == 403, "a link changed to point at another object is refused")
            let old = s3.shareLink(bucket: "docs", key: "notes/readme.md", seconds: 60, now: Date().addingTimeInterval(-120))!
            let oldAnswer = try await URLSession.shared.data(from: old)
            check((oldAnswer.1 as? HTTPURLResponse)?.statusCode == 403 && String(data: oldAnswer.0, encoding: .utf8)?.contains("expired") == true, "a link that has run out is refused")
            let week = s3.shareLink(bucket: "docs", key: "notes/readme.md", seconds: 99_999_999)!
            check(week.absoluteString.contains("X-Amz-Expires=604800"), "a link lasts a week at most")
            let oddLink = named.shareLink(bucket: "photos", key: "by name/hello world.txt", seconds: 60)!
            let oddAnswer = try await URLSession.shared.data(from: oddLink)
            check(oddAnswer.0 == Data("hi".utf8) && oddLink.host == "photos.localhost", "a link with the bucket in the host name and a space in the key opens too")
            let euLink = s3.shareLink(bucket: "eu-data", key: "hello.txt", seconds: 60)!
            let euAnswer = try await URLSession.shared.data(from: euLink)
            check(euAnswer.0 == Data("hallo".utf8) && euLink.absoluteString.contains("eu-west-1"), "a link to a bucket in another region is signed for that region")
            check(s3.address(bucket: "docs", key: "notes/a b.md")?.absoluteString == "\(server.address)/docs/notes/a%20b.md", "an object's plain address")
            let plain = try await URLSession.shared.data(from: s3.address(bucket: "docs", key: "notes/readme.md")!)
            check((plain.1 as? HTTPURLResponse)?.statusCode == 403, "which, on a private bucket, opens for nobody")
        } catch {
            check(false, "no call threw unexpectedly: \(error)")
        }
        server.stop()
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var total: Int64 = 0
        func add(_ n: Int64) { lock.lock(); total += n; lock.unlock() }
        var value: Int64 { lock.lock(); defer { lock.unlock() }; return total }
    }
}
