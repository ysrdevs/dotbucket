import Foundation

/// Checks of WebDAV, through the same calls the window and the transfers make: listings as servers of
/// different makes write them, odd names, folders, deleting, copying and moving, files up and down, stopping
/// and going on, both kinds of sign-in, a server that misbehaves, and a window on a saved connection. The
/// server is the fake one; files on this Mac's side are in the scratch folder.
@MainActor
enum DAVSelfTest {
    private static let check = SelfTest.check
    private static var root: URL { App.home.appendingPathComponent("WebDAV", isDirectory: true) }

    private static func file(_ path: String, _ data: Data) -> URL {
        let url = root.appendingPathComponent(path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        return url
    }

    @discardableResult
    private static func wait(_ seconds: Double = 20, until done: () -> Bool) async -> Bool {
        await TransferSelfTest.wait(seconds, until: done)
    }

    private static func finish(_ transfer: Transfer, _ seconds: Double = 30) async {
        await wait(seconds) { transfer.state.isOver }
        await transfer.settle()
    }

    /// What went wrong, in the words a person would be shown; nothing when all went well.
    private static func words(_ work: () async throws -> Void) async -> String {
        do {
            try await work()
            return ""
        } catch {
            return error.plainWords
        }
    }

    /// A client for the fake server. `under` is a folder below the server's top, encoded, with its closing slash.
    private static func client(_ server: FakeDAV, under: String = "", user: String? = nil, password: String? = nil) -> WebDAVClient {
        var login = ServerLogin()
        login.url = URL(string: server.top + under)
        login.user = user ?? server.user
        login.password = password ?? server.password
        let client = WebDAVClient(login)
        client.backoff = 0.02
        return client
    }

    /// Everything directly in a folder, sorted, folders with their closing slash.
    private static func listing(_ store: any Storage, _ prefix: String) async -> [String] {
        guard let page = try? await store.page(bucket: "", prefix: prefix) else { return ["(could not be listed)"] }
        return (page.prefixes + page.objects.map(\.key)).sorted()
    }

    private static func everything(under folder: URL) -> [String] {
        let base = folder.standardizedFileURL.path
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var found: [String] = []
        for case let url as URL in walker {
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            found.append(String(url.standardizedFileURL.path.dropFirst(base.count + 1)) + (isFolder ? "/" : ""))
        }
        return found.sorted()
    }

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? -1
    }

    private static func place(_ key: String) -> S3Path { S3Path(bucket: "", key: key) }

    static func run() async {
        let files = FileManager.default
        try? files.removeItem(at: root)
        try? files.createDirectory(at: root, withIntermediateDirectories: true)
        let server = FakeDAV()
        do { try server.start() } catch {
            check(false, "the fake server starts")
            return
        }
        let run = Int64(1 << 20)
        TransferTuning.chunkSize = run

        let base = "/remote.php/dav/files/me"
        let when = Date(timeIntervalSince1970: 1_750_000_000)
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let notes = Data("some notes".utf8)
        let report = SelfTest.bytes(3000, seed: 1)
        server.makeFolder("/docs", modified: older)
        server.put("/docs/report.pdf", report, modified: when)
        server.put("/docs/notes.txt", notes, modified: when)
        server.makeFolder("/docs/empty", modified: older)
        server.makeFolder("/photos", modified: older)
        server.put("/photos/2026/trip/a.jpg", SelfTest.bytes(500, seed: 2), modified: when)
        server.put("/photos/2026/b.jpg", SelfTest.bytes(700, seed: 3), modified: when)
        server.put("/readme.txt", Data("read me".utf8), modified: when)
        let dav = client(server)
        let store: any Storage = dav

        // MARK: Addresses

        check(store.traits == StoreTraits(scheme: "http", host: "127.0.0.1" + base, hasBuckets: false, canShare: false, hasClasses: false, hasAddresses: true), "traits: one tree, no buckets, no share links, no classes; the host is followed by the top folder's path")
        check(store.address(bucket: "", key: "a b/c#d?e%f+g/\u{fc}.txt")?.absoluteString == server.top + "a%20b/c%23d%3Fe%25f%2Bg/%C3%BC.txt", "address: a file's address has every odd character of its path encoded")
        check(store.address(bucket: "", key: "docs/")?.absoluteString == server.top + "docs/" && store.address(bucket: "", key: "")?.absoluteString == server.top && store.link(bucket: "", key: "readme.txt", seconds: 60) == nil, "address: a folder's address ends in a slash; there are no share links")
        check(store.text(bucket: "", key: "docs/notes.txt") == "http://127.0.0.1\(base)/docs/notes.txt", "path text: scheme, host, the top folder, then the path")
        check(store.parse("http://127.0.0.1\(base)/docs/notes.txt", home: nil) == place("docs/notes.txt") && store.parse(server.top + "a%20b/", home: nil) == place("a b/") && store.parse(server.top, home: nil) == place(""), "go to: a pasted address under the top folder is read from the top folder down")
        check(store.parse("/docs/empty/", home: nil) == place("docs/empty/") && store.parse("docs/../photos", home: nil) == place("photos"), "go to: a typed path is read as it is")
        let home = try? await store.start()
        check(home == "", "a connection with no folder named opens at the top")

        // MARK: Listings

        server.clearLog()
        var page = try? await store.page(bucket: "", prefix: "")
        check(page?.prefixes.sorted() == ["docs/", "photos/"] && page?.objects.map(\.key) == ["readme.txt"], "list: the top folder's folders and files, without the folder itself")
        check(page?.objects.first?.size == 7 && page?.objects.first?.modified == when && page?.folderDates == ["docs/": older, "photos/": older], "list: sizes and dates are read, folders' dates too")
        var asked = server.seen("PROPFIND")
        check(server.seen.count == 1 && asked.first?.headers["depth"] == "1" && asked.first?.target == base + "/" && asked.first?.status == 207, "list: one PROPFIND one level deep, at the folder's address with its closing slash")
        check(asked.first?.headers["authorization"]?.hasPrefix("Basic ") == true, "sign-in: Basic goes with the first request, without waiting to be asked")
        page = try? await store.page(bucket: "", prefix: "docs/")
        check(page?.prefixes == ["docs/empty/"] && page?.objects.map(\.key).sorted() == ["docs/notes.txt", "docs/report.pdf"] && page?.objects.map(\.size).sorted() == [10, 3000], "list: a folder inside lists with whole keys")
        let hollow = await listing(store, "docs/empty/")
        check(hollow.isEmpty, "list: an empty folder lists nothing, not even itself")
        var said = await words { _ = try await store.page(bucket: "", prefix: "nope/") }
        check(said == "Not found.", "list: a folder that is not there says so")

        let odd = ["sp ace.txt", "caf\u{e9} \u{2713}.txt", "hash#tag.txt", "quest?ion.txt", "per%cent.txt", "100%25.txt", "plus+sign.txt", "amp&<x>'\".txt", "semi;colon=,@.txt"]
        let oddFolder = "odd names #1?/"
        for (index, name) in odd.enumerated() { server.put("/odd names #1?/" + name, Data("odd \(index)".utf8), modified: when) }
        server.put("/odd names #1?/in%side +/x y.txt", Data("deep".utf8))
        let oddAll = (odd.map { oddFolder + $0 } + [oddFolder + "in%side +/"]).sorted()
        var listed = await listing(store, oddFolder)
        check(listed == oddAll, "odd names: spaces, accents, #, ?, %, +, & and quotes come back as they are (\(listed.count) of \(oddAll.count))")
        check(server.seen("PROPFIND").last?.target == base + "/odd%20names%20%231%3F/", "odd names: the request has them encoded, so # and ? are not taken for anything else")
        var right = 0
        for (index, name) in odd.enumerated() {
            let info = try? await store.head(bucket: "", key: oddFolder + name)
            if info?.size == Int64("odd \(index)".utf8.count) { right += 1 }
        }
        check(right == odd.count, "odd names: each can be asked about by name (\(right) of \(odd.count))")
        listed = await listing(store, oddFolder + "in%side +/")
        check(listed == [oddFolder + "in%side +/x y.txt"], "odd names: a folder with an odd name opens")

        let docs = ["docs/empty/", "docs/notes.txt", "docs/report.pdf"]
        server.with { $0.hrefs = .address }
        listed = await listing(store, "docs/")
        var listedOdd = await listing(store, oddFolder)
        check(listed == docs && listedOdd == oddAll, "servers differ: one that writes whole addresses in its listing is read the same")
        server.with { $0.hrefs = .plain }
        for name in ["a b.txt", "caf\u{e9}.txt", "50% off.txt", "q?x#y.txt"] { server.put("/plain #?/" + name) }
        listed = await listing(store, "docs/")
        listedOdd = await listing(store, "plain #?/")
        check(listed == docs && listedOdd == ["plain #?/50% off.txt", "plain #?/a b.txt", "plain #?/caf\u{e9}.txt", "plain #?/q?x#y.txt"], "servers differ: one that encodes nothing in its listing is read the same")
        server.with { $0.hrefs = .path; $0.folderSlash = false }
        listed = await listing(store, "docs/")
        var isFolder = try? await store.isFolder(bucket: "", key: "docs/empty")
        check(listed == docs && isFolder == true, "servers differ: folders written without a closing slash are still folders")
        server.with { $0.folderSlash = true; $0.prefix = "d" }
        listed = await listing(store, "docs/")
        server.with { $0.prefix = "" }
        listedOdd = await listing(store, oddFolder)
        check(listed == docs && listedOdd == oddAll, "servers differ: another prefix on the names, or none at all, reads the same")
        server.with { $0.prefix = "D"; $0.noDates = true }
        page = try? await store.page(bucket: "", prefix: "docs/")
        check(page?.objects.count == 2 && page?.objects.allSatisfy { $0.modified == nil } == true && page?.objects.map(\.size).sorted() == [10, 3000] && page?.folderDates.isEmpty == true, "servers differ: a listing with no dates still lists, with the sizes it has")
        server.with { $0.noDates = false }

        var walked: [String] = []
        try? await store.walk(bucket: "", prefix: "photos/") { walked.append(contentsOf: $0.map(\.key)) }
        check(walked.sorted() == ["photos/2026/b.jpg", "photos/2026/trip/a.jpg"], "walk: every file under a folder, however deep")
        walked = []
        try? await store.walk(bucket: "", prefix: "docs/") { walked.append(contentsOf: $0.map(\.key)) }
        let measured = try? await store.measure(bucket: "", prefix: "docs/", progress: nil)
        check(walked.sorted() == docs && measured?.count == 2 && measured?.bytes == 3010, "walk: an empty folder comes as itself; measuring counts files and bytes")

        // MARK: One thing

        server.clearLog()
        let isFile = try? await store.exists(bucket: "", key: "docs/notes.txt")
        let isThere = try? await store.exists(bucket: "", key: "docs")
        let isMissing = try? await store.exists(bucket: "", key: "docs/none.txt")
        asked = server.seen("PROPFIND")
        check(isFile == true && isThere == true && isMissing == false, "exists: a file, a folder, and nothing")
        check(asked.count == 3 && asked.allSatisfy { $0.headers["depth"] == "0" } && asked.map(\.status) == [207, 207, 404], "exists: each asks about the one thing only")
        isFolder = try? await store.isFolder(bucket: "", key: "docs")
        let fileIsFolder = try? await store.isFolder(bucket: "", key: "docs/notes.txt")
        let nothingIsFolder = try? await store.isFolder(bucket: "", key: "nope")
        check(isFolder == true && fileIsFolder == false && nothingIsFolder == false, "is it a folder: yes for a folder, no for a file or for nothing")
        let info = try? await store.head(bucket: "", key: "docs/report.pdf")
        said = await words { _ = try await store.head(bucket: "", key: "docs/none.txt") }
        check(info?.size == 3000 && info?.modified == when && info?.contentType == "" && said == "Not found.", "details: size and date of a file, with no guessed type; a missing one says Not found")

        // MARK: Folders

        server.clearLog()
        said = await words { try await store.makeFolder(bucket: "", key: "new/deep er/deepest #1/") }
        let made = server.seen("MKCOL")
        check(said == "" && server.node("/new/deep er/deepest #1")?.isFolder == true && made.map(\.path) == ["/new", "/new/deep er", "/new/deep er/deepest #1"] && made.allSatisfy { $0.target.hasSuffix("/") }, "new folder: every folder on the way is made, from the top down")
        server.clearLog()
        said = await words { try await store.makeFolder(bucket: "", key: "new/deep er/") }
        check(said == "" && server.seen("MKCOL").isEmpty, "new folder: one that is there already is left alone")
        said = await words { try await store.makeFolder(bucket: "", key: "readme.txt/inside/") }
        check(said == "readme.txt is a file.", "new folder: not inside a file")
        said = await words { try await dav.makeDirectory("/nowhere/child") }
        let taken = await words { try await dav.makeDirectory("/docs") }
        check(said == "The folder above is not there." && taken == "That name is taken.", "new folder: the server's refusals come in plain words")

        // MARK: Deleting

        for name in ["one.txt", "two.txt", "keep.txt", "sub/three.txt"] { server.put("/trash/" + name, Data(name.utf8)) }
        server.makeFolder("/trash/sub/hollow")
        var result = try? await store.deleteTree(bucket: "", key: "trash/one.txt", progress: nil)
        check(result?.deleted == 1 && result?.failed.isEmpty == true && !server.has("/trash/one.txt") && server.has("/trash/two.txt"), "delete: one file")
        server.clearLog()
        var counted = 0
        result = try? await store.deleteTree(bucket: "", key: "trash/sub/") { counted = $0 }
        check(result?.deleted == 1 && result?.failed.isEmpty == true && counted == 1 && server.paths(under: "/trash") == ["/trash/keep.txt", "/trash/two.txt"], "delete: a folder goes with everything in it")
        check(server.seen.count == 1 && server.seen("DELETE").first?.target == base + "/trash/sub/", "delete: in one request, without listing the folder first")
        said = await words { _ = try await store.deleteTree(bucket: "", key: "", progress: nil) }
        check(said == "The top folder can't be deleted." && server.has("/readme.txt"), "delete: never the top folder")
        server.put("/trash/a.txt")
        server.put("/trash/b #2.txt")
        server.put("/trash/dir/c.txt")
        var failed = try? await store.deleteMany(bucket: "", keys: ["trash/a.txt", "trash/b #2.txt", "trash/dir/", "trash/ghost.txt"])
        check(failed?.map(\.key) == ["trash/ghost.txt"] && failed?.first?.error.plain == "Not found." && server.paths(under: "/trash") == ["/trash/keep.txt", "/trash/two.txt"], "delete many: files and a folder go; the one that was not there is named")
        server.with { $0.faults = [FakeDAV.Fault(method: "DELETE", status: 403, times: 2)] }
        failed = try? await store.deleteMany(bucket: "", keys: ["trash/keep.txt"])
        result = try? await store.deleteTree(bucket: "", key: "trash/", progress: nil)
        check(failed?.first?.error.isDenied == true && failed?.first?.error.plain == "Access denied." && result?.failed.first?.key == "trash/" && result?.failed.first?.error.plain == "Access denied." && server.has("/trash/keep.txt"), "delete: a refusal is told, for a file and for a folder, and nothing is lost")

        // MARK: Copying and moving

        server.clearLog()
        var copied = try? await store.copyTree(from: place("docs/report.pdf"), to: place("new/report copy #2.pdf"), progress: nil)
        check(copied == ["docs/report.pdf"] && server.data("/new/report copy #2.pdf") == report && server.data("/docs/report.pdf") == report, "copy: a file is copied and the original stays")
        var order = server.seen("COPY").first
        check(server.seen("COPY").count == 1 && server.seen("GET").isEmpty && server.seen("PUT").isEmpty, "copy: the server does it; no bytes come through this Mac")
        check(order?.headers["destination"] == server.top + "new/report%20copy%20%232.pdf" && order?.headers["overwrite"] == "T", "copy: the new place is given as a whole address, encoded")
        copied = try? await store.copyTree(from: place("docs/notes.txt"), to: place("new/report copy #2.pdf"), progress: nil)
        check(copied == ["docs/notes.txt"] && server.data("/new/report copy #2.pdf") == notes, "copy: onto a file that is there replaces it")
        server.clearLog()
        counted = 0
        copied = try? await store.copyTree(from: place("docs/"), to: place("new/docs copy/")) { counted = $0 }
        check(copied?.sorted() == docs && counted == 3 && server.paths(under: "/new/docs copy") == ["/new/docs copy/empty/", "/new/docs copy/notes.txt", "/new/docs copy/report.pdf"] && server.data("/new/docs copy/report.pdf") == report, "copy: a folder is copied with its files and its empty folder")
        check(server.seen("COPY").count == 2 && server.paths(under: "/docs").count == 3, "copy: one request for each file, and the original folder is whole")
        said = await words { _ = try await store.copyTree(from: place("docs/"), to: place("docs/inner/"), progress: nil) }
        let ghost = await words { _ = try await store.copyTree(from: place("docs/none.txt"), to: place("new/none.txt"), progress: nil) }
        check(said == "A folder can't go inside itself." && ghost == "Not found.", "copy: not a folder into itself, not a file that is not there")
        server.with { $0.faults = [FakeDAV.Fault(method: "COPY", status: 501)] }
        let byServer = try? await dav.copyOnServer("/docs/report.pdf", to: "/new/x.pdf")
        check(byServer == false && !server.has("/new/x.pdf"), "copy: a server that cannot copy says so, and the bytes are then sent by way of this Mac")

        server.clearLog()
        said = await words { try await store.moveTree(from: place("new/report copy #2.pdf"), to: place("new/moved \u{fc}.pdf"), progress: nil) }
        check(said == "" && !server.has("/new/report copy #2.pdf") && server.data("/new/moved \u{fc}.pdf") == notes && server.seen.count == 1 && server.seen("MOVE").count == 1, "move: a file is renamed in one request")
        server.put("/new/old.txt", Data("old".utf8))
        server.put("/new/fresh.txt", Data("fresh".utf8))
        said = await words { try await store.moveTree(from: place("new/fresh.txt"), to: place("new/old.txt"), progress: nil) }
        check(said == "" && server.data("/new/old.txt") == Data("fresh".utf8) && !server.has("/new/fresh.txt"), "move: a rename onto a file that is there replaces it")
        server.clearLog()
        said = await words { try await store.moveTree(from: place("new/docs copy/"), to: place("new/deep er/docs moved/"), progress: nil) }
        check(said == "" && server.paths(under: "/new/deep er/docs moved").count == 3 && server.data("/new/deep er/docs moved/report.pdf") == report && !server.has("/new/docs copy") && server.seen("MOVE").count == 1, "move: a folder moves with everything in it, in one request")
        said = await words { try await store.moveTree(from: place("new/"), to: place("new/deep er/x/"), progress: nil) }
        let lost = await words { try await store.moveTree(from: place("new/ghost.txt"), to: place("new/g.txt"), progress: nil) }
        check(said == "A folder can't go inside itself." && lost == "Not found.", "move: not a folder into itself, not a file that is not there")

        server.with { $0.strictSlashes = true }
        server.clearLog()
        isFolder = try? await store.isFolder(bucket: "", key: "docs")
        check(isFolder == true && server.seen("PROPFIND").map(\.status) == [301, 207], "servers differ: one that sends a folder's address on to the same address with a slash is followed there")
        said = await words { try await store.moveTree(from: place("new/deep er/docs moved/"), to: place("new/docs back/"), progress: nil) }
        order = server.seen("MOVE").last
        check(said == "" && server.paths(under: "/new/docs back").count == 3 && order?.target.hasSuffix("/docs%20moved/") == true && order?.headers["destination"]?.hasSuffix("/docs%20back/") == true, "servers differ: and a folder is then moved slash to slash")
        server.with { $0.strictSlashes = false }

        // MARK: Files up

        let meter = ByteMeter()
        let small = SelfTest.bytes(40_000, seed: 7)
        let smallFile = file("up/small.bin", small)
        server.clearLog()
        var job = FileJob(local: smallFile, bucket: "", key: "in/box/small.bin", size: 40_000)
        said = await words { try await store.upload(job, meter: meter) }
        check(said == "" && server.data("/in/box/small.bin") == small && job.finished && meter.value == 40_000, "upload: a small file arrives whole, into folders made on the way, every byte counted")
        var puts = server.seen("PUT")
        check(puts.count == 1 && puts.first?.path == "/in/box/small.bin.dotbucket-part" && puts.first?.headers["content-length"] == "40000" && server.seen("MOVE").count == 1 && !server.has("/in/box/small.bin.dotbucket-part"), "upload: it goes up under a spare name and takes its own when whole")
        server.clearLog()
        let other = SelfTest.bytes(8_000, seed: 8)
        job = FileJob(local: file("up/other.bin", other), bucket: "", key: "in/box/small.bin", size: 8_000)
        said = await words { try await store.upload(job, meter: ByteMeter()) }
        check(said == "" && server.data("/in/box/small.bin") == other && server.seen("MKCOL").isEmpty && server.seen("PROPFIND").count == 1, "upload: onto a file that is there replaces it; a folder known to be there is not asked about again")
        server.remove("/in/box")
        server.clearLog()
        let againMeter = ByteMeter()
        job = FileJob(local: smallFile, bucket: "", key: "in/box/again.bin", size: 40_000)
        said = await words { try await store.upload(job, meter: againMeter) }
        check(said == "" && server.data("/in/box/again.bin") == small && server.seen("PUT").map(\.status) == [409, 201] && server.seen("MKCOL").count == 1 && againMeter.value == 40_000, "upload: a folder that went missing behind the app's back is made again and the file sent once more")
        job = FileJob(local: file("up/empty.txt", Data()), bucket: "", key: "in/empty.txt", size: 0)
        said = await words { try await store.upload(job, meter: ByteMeter()) }
        check(said == "" && server.data("/in/empty.txt") == Data() && job.finished, "upload: an empty file becomes an empty file")
        let oddKey = oddFolder + "up \u{fc} #?%+.bin"
        job = FileJob(local: smallFile, bucket: "", key: oddKey, size: 40_000)
        said = await words { try await store.upload(job, meter: ByteMeter()) }
        check(said == "" && server.data("/" + oddKey) == small, "upload: to a name full of odd characters")
        let large = SelfTest.bytes(6_400_000, seed: 9)
        let largeFile = file("up/large.bin", large)
        let before = meter.value
        server.clearLog()
        job = FileJob(local: largeFile, bucket: "", key: "in/large.bin", size: Int64(large.count))
        said = await words { try await store.upload(job, meter: meter) }
        puts = server.seen("PUT")
        check(said == "" && server.data("/in/large.bin") == large && meter.value - before == Int64(large.count) && puts.count == 1 && puts.first?.length == large.count, "upload: 6.4 MB goes up in one request, read from disk, and arrives whole")
        job = FileJob(local: root, bucket: "", key: "in/hollow/", size: 0, isFolder: true)
        said = await words { try await store.upload(job, meter: ByteMeter()) }
        check(said == "" && server.node("/in/hollow")?.isFolder == true && job.finished, "upload: an empty folder is made as a folder")
        job = FileJob(local: root.appendingPathComponent("up/gone.bin"), bucket: "", key: "in/gone.bin", size: 10)
        said = await words { try await store.upload(job, meter: ByteMeter()) }
        check(said == "gone.bin can't be read." && !server.has("/in/gone.bin") && !server.has("/in/gone.bin.dotbucket-part"), "upload: a file that is gone from this Mac fails cleanly")
        server.with { $0.quota = 1 }
        job = FileJob(local: smallFile, bucket: "", key: "in/too much.bin", size: 40_000)
        let fullMeter = ByteMeter()
        said = await words { try await store.upload(job, meter: fullMeter) }
        check(said == "The server is full." && !server.has("/in/too much.bin") && fullMeter.value == 0, "upload: a full server says so, and the bytes it refused are not counted")
        server.with { $0.quota = nil }

        server.with { $0.faults = [FakeDAV.Fault(method: "MOVE", status: 403)] }
        server.clearLog()
        job = FileJob(local: smallFile, bucket: "", key: "in/held.bin", size: 40_000)
        said = await words { try await store.upload(job, meter: ByteMeter()) }
        check(said == "Access denied." && server.data("/in/held.bin.dotbucket-part") == small && !server.has("/in/held.bin") && !job.finished, "upload: when the last step is refused, no half-made file stands under the real name")
        await store.abandon(job)
        check(!server.has("/in/held.bin.dotbucket-part") && server.seen("DELETE").count == 1, "abandon: the spare file is cleared off the server")
        server.clearLog()
        await store.abandon(FileJob(local: smallFile, bucket: "", key: "in/never.bin", size: 40_000))
        check(server.seen.isEmpty, "abandon: an upload that never began asks nothing of the server")

        // MARK: Files down

        let down = root.appendingPathComponent("down", isDirectory: true)
        try? files.createDirectory(at: down, withIntermediateDirectories: true)
        let downMeter = ByteMeter()
        job = FileJob(local: down.appendingPathComponent("notes.txt"), bucket: "", key: "docs/notes.txt", size: 10, modified: when)
        said = await words { try await store.download(job, meter: downMeter) }
        var landed = down.appendingPathComponent("notes.txt")
        let stamp = (try? files.attributesOfItem(atPath: landed.path)[.modificationDate]) as? Date
        check(said == "" && (try? Data(contentsOf: landed)) == notes && job.landed == landed && stamp == when && downMeter.value == 10 && !files.fileExists(atPath: landed.path + ".dotbucket-part"), "download: a small file comes down, dated as on the server, with no half-written file left")
        let medium = SelfTest.bytes(5_500_000, seed: 5)
        server.put("/out/medium.bin", medium, modified: when)
        server.clearLog()
        let mediumMeter = ByteMeter()
        job = FileJob(local: down.appendingPathComponent("medium.bin"), bucket: "", key: "out/medium.bin", size: Int64(medium.count))
        said = await words { try await store.download(job, meter: mediumMeter) }
        var gets = server.seen("GET")
        check(said == "" && (try? Data(contentsOf: down.appendingPathComponent("medium.bin"))) == medium && mediumMeter.value == Int64(medium.count), "download: 5.5 MB comes down whole, every byte counted once")
        check(gets.map { $0.headers["range"] ?? "" } == ["bytes=0-1048575", "bytes=1048576-2097151", "bytes=2097152-3145727", "bytes=3145728-4194303", "bytes=4194304-5242879", "bytes=5242880-5499999"] && gets.allSatisfy { $0.headers["accept-encoding"] == "identity" }, "download: in six runs of bytes, one after the other, asked for as stored")
        server.put("/out/empty.txt")
        job = FileJob(local: down.appendingPathComponent("empty.txt"), bucket: "", key: "out/empty.txt", size: 0)
        said = await words { try await store.download(job, meter: ByteMeter()) }
        check(said == "" && (try? Data(contentsOf: down.appendingPathComponent("empty.txt")))?.isEmpty == true, "download: an empty file becomes an empty file")
        job = FileJob(local: down.appendingPathComponent("odd.bin"), bucket: "", key: oddKey, size: 40_000)
        said = await words { try await store.download(job, meter: ByteMeter()) }
        check(said == "" && (try? Data(contentsOf: down.appendingPathComponent("odd.bin"))) == small, "download: from a name full of odd characters")
        job = FileJob(local: down.appendingPathComponent("made"), bucket: "", key: "docs/empty/", size: 0, isFolder: true)
        said = await words { try await store.download(job, meter: ByteMeter()) }
        check(said == "" && everything(under: down).contains("made/"), "download: an empty folder becomes a folder")
        let longMeter = ByteMeter()
        job = FileJob(local: down.appendingPathComponent("longer.bin"), bucket: "", key: "out/medium.bin", size: Int64(medium.count) + 1000)
        said = await words { try await store.download(job, meter: longMeter) }
        check(said == "The file changed on the server." && !files.fileExists(atPath: down.appendingPathComponent("longer.bin").path) && longMeter.value == 5 * run, "download: a file that is shorter than it was listed is not passed off as whole")

        // MARK: Transfers

        let manager = TransferManager.shared
        _ = file("up/album/one.txt", Data("1".utf8))
        _ = file("up/album/sub/two.txt", Data("22".utf8))
        _ = file("up/album/sub/deeper/three.txt", Data("333".utf8))
        try? files.createDirectory(at: root.appendingPathComponent("up/album/empty"), withIntermediateDirectories: true)
        var transfer = Transfer.upload([(root.appendingPathComponent("up/album"), "album")], to: place("in/"), client: store)
        manager.add(transfer)
        await finish(transfer)
        let album = server.paths(under: "/in/album")
        check(transfer.state == .done && album == ["/in/album/empty/", "/in/album/one.txt", "/in/album/sub/", "/in/album/sub/deeper/", "/in/album/sub/deeper/three.txt", "/in/album/sub/two.txt"] && transfer.bytesDone == 6 && transfer.filesDone == 7, "transfer: a folder goes up with its levels and its empty folder (\(album.count) things)")
        transfer = Transfer.download([("in/album/", 0, "", nil)], bucket: "", parent: "in/", to: down, client: store)
        manager.add(transfer)
        await finish(transfer)
        let albumDown = everything(under: down.appendingPathComponent("album"))
        check(transfer.state == .done && albumDown == ["empty/", "one.txt", "sub/", "sub/deeper/", "sub/deeper/three.txt", "sub/two.txt"] && (try? Data(contentsOf: down.appendingPathComponent("album/sub/deeper/three.txt"))) == Data("333".utf8), "transfer: and comes down the same")

        // The server takes four megabytes a second, so there is time to stop in the middle.
        let big = SelfTest.bytes(12 << 20, seed: 11)
        let bigFile = file("up/big.mov", big)
        server.with { $0.bytesPerSecond = 4 << 20 }
        server.clearLog()
        transfer = Transfer.upload([(bigFile, "paused.mov")], to: place("in/"), client: store)
        manager.add(transfer)
        var reached = await wait { transfer.meter.value > 3 << 20 }
        manager.pause(transfer)
        await transfer.settle()
        check(reached && transfer.state == .paused && !server.has("/in/paused.mov") && transfer.meter.value == 0, "upload stopped midway: nothing stands under the file's name, and the bytes that did not count are taken back")
        server.with { $0.bytesPerSecond = nil }
        manager.resume(transfer)
        await finish(transfer)
        check(transfer.state == .done && server.data("/in/paused.mov") == big && transfer.meter.value == Int64(big.count) && !server.has("/in/paused.mov.dotbucket-part"), "upload run again: it goes up from the start, arrives whole, and every byte is counted once")
        await wait(5) { server.seen("PUT").count == 2 }
        check(server.seen("PUT").map(\.status).sorted() == [0, 201], "upload run again: two requests, the one that was cut and the one that finished")

        server.with { $0.bytesPerSecond = 4 << 20; $0.keepsPartial = true }
        server.clearLog()
        transfer = Transfer.upload([(bigFile, "stopped.mov")], to: place("in/"), client: store)
        manager.add(transfer)
        reached = await wait { transfer.meter.value > 2 << 20 }
        let halfThere = server.has("/in/stopped.mov.dotbucket-part")
        manager.cancel(transfer)
        await transfer.settle()
        check(reached && halfThere && transfer.state == .cancelled && !server.has("/in/stopped.mov") && !server.has("/in/stopped.mov.dotbucket-part"), "upload cancelled midway: the half-sent file a server keeps is cleared off it")
        server.with { $0.bytesPerSecond = nil; $0.keepsPartial = false }

        server.put("/out/film.mov", big, modified: when)
        server.with { $0.bytesPerSecond = 3 << 20 }
        server.clearLog()
        transfer = Transfer.download([("out/film.mov", Int64(big.count), "", when)], bucket: "", parent: "out/", to: down, client: store)
        manager.add(transfer)
        reached = await wait { transfer.meter.value > 2_500_000 }
        manager.pause(transfer)
        await transfer.settle()
        landed = down.appendingPathComponent("film.mov")
        let partial = URL(fileURLWithPath: landed.path + ".dotbucket-part")
        let held = size(partial)
        check(reached && transfer.state == .paused && held >= 2 * run && held < Int64(big.count) && held % run == 0 && transfer.meter.value == held && !files.fileExists(atPath: landed.path), "download stopped midway: the runs that came whole are kept in a half-written file, and counted exactly (\(held) bytes)")
        server.with { $0.bytesPerSecond = nil }
        let getsBefore = server.seen("GET").count
        manager.resume(transfer)
        await finish(transfer)
        gets = Array(server.seen("GET").dropFirst(getsBefore))
        check(transfer.state == .done && (try? Data(contentsOf: landed)) == big && transfer.meter.value == Int64(big.count) && !files.fileExists(atPath: partial.path), "download resumed: the file is whole and the count ends exactly at its size")
        check(gets.first?.headers["range"] == "bytes=\(held)-\(held + run - 1)" && gets.count == Int((Int64(big.count) - held) / run), "download resumed: only what was missing is asked for (\(gets.count) more runs)")

        server.with { $0.bytesPerSecond = 1 << 20 }
        let stopMeter = ByteMeter()
        let stopJob = FileJob(local: down.appendingPathComponent("stopped.bin"), bucket: "", key: "out/medium.bin", size: Int64(medium.count))
        let running = Task { try await store.download(stopJob, meter: stopMeter) }
        reached = await wait { stopMeter.value > 300_000 }
        let stoppedAt = Date()
        running.cancel()
        var stopped = false
        do { try await running.value } catch { stopped = error is CancellationError }
        check(reached && stopped && Date().timeIntervalSince(stoppedAt) < 1 && stopMeter.value == 0 && !stopJob.finished, "stopping: a request under way ends at once, and what it had counted is taken back")
        server.with { $0.bytesPerSecond = nil }

        // MARK: A server that ignores runs of bytes

        server.with { $0.ignoresRange = true }
        let whole = client(server)
        server.clearLog()
        job = FileJob(local: down.appendingPathComponent("whole notes.txt"), bucket: "", key: "docs/notes.txt", size: 10)
        said = await words { try await whole.download(job, meter: ByteMeter()) }
        check(said == "" && (try? Data(contentsOf: down.appendingPathComponent("whole notes.txt"))) == notes, "whole files only: a small file is the same either way")
        let wholeMeter = ByteMeter()
        job = FileJob(local: down.appendingPathComponent("whole medium.bin"), bucket: "", key: "out/medium.bin", size: Int64(medium.count))
        said = await words { try await whole.download(job, meter: wholeMeter) }
        check(said == "" && (try? Data(contentsOf: down.appendingPathComponent("whole medium.bin"))) == medium && wholeMeter.value == Int64(medium.count) && server.seen("GET", "medium").count == 1, "whole files only: a large file is taken in the one answer the server gives, and counted once")
        // Half of a file is here already; the server sends all of it again.
        let skipMeter = ByteMeter()
        job = FileJob(local: down.appendingPathComponent("skip.bin"), bucket: "", key: "out/medium.bin", size: Int64(medium.count))
        try? medium.prefix(1_500_000).write(to: job.partial)
        job.moved = 1_500_000
        skipMeter.add(1_500_000)
        server.clearLog()
        said = await words { try await whole.download(job, meter: skipMeter) }
        check(said == "" && (try? Data(contentsOf: down.appendingPathComponent("skip.bin"))) == medium && skipMeter.value == Int64(medium.count) && server.seen("GET").first?.headers["range"] == nil, "whole files only: going on with half a file keeps the half, adds the rest, and counts only the rest")
        // A server that honoured runs when the download began and no longer does.
        server.with { $0.ignoresRange = false; $0.bytesPerSecond = 3 << 20 }
        let turning = client(server)
        let turned = down.appendingPathComponent("turned", isDirectory: true)
        transfer = Transfer.download([("out/film.mov", Int64(big.count), "", when)], bucket: "", parent: "out/", to: turned, client: turning)
        manager.add(transfer)
        reached = await wait { transfer.meter.value > 2_500_000 }
        manager.pause(transfer)
        await transfer.settle()
        let heldThen = size(turned.appendingPathComponent("film.mov.dotbucket-part"))
        server.with { $0.ignoresRange = true; $0.bytesPerSecond = nil }
        manager.resume(transfer)
        await finish(transfer)
        check(reached && heldThen >= 2 * run && transfer.state == .done && (try? Data(contentsOf: turned.appendingPathComponent("film.mov"))) == big && transfer.meter.value == Int64(big.count), "whole files only: a download resumed against such a server still ends whole, counted exactly")
        server.with { $0.ignoresRange = false }

        // MARK: Sign-in

        let wrong = client(server, password: "not the password")
        server.clearLog()
        said = await words { _ = try await wrong.page(bucket: "", prefix: "") }
        check(said == "The user name or password is wrong." && server.seen.map(\.status) == [401], "sign-in: a wrong password is said plainly, after one try")
        let nobody = client(server, user: "", password: "")
        server.clearLog()
        said = await words { _ = try await nobody.page(bucket: "", prefix: "") }
        check(said == "The user name or password is wrong." && server.seen.count == 1 && server.seen.first?.headers["authorization"] == nil, "sign-in: with no user name nothing is sent, and a server that wants one says so")
        server.with { $0.signIn = .open }
        server.clearLog()
        listed = await listing(nobody, "docs/")
        check(listed == docs && server.seen.first?.headers["authorization"] == nil, "sign-in: a server open to anyone is used without a name")

        server.with { $0.signIn = .digest }
        let digest = client(server)
        server.clearLog()
        listed = await listing(digest, "docs/")
        listedOdd = await listing(digest, oddFolder)
        var seen = server.seen
        check(listed == docs && listedOdd == (oddAll + [oddKey]).sorted() && seen.map(\.status) == [401, 207, 207], "Digest: asked for it once, the client answers and goes on answering without being asked again")
        let answers = seen.map { $0.headers["authorization"] ?? "" }
        check(answers.count == 3 && answers[0].hasPrefix("Basic ") && answers[1].hasPrefix("Digest username=\"me\"") && answers[1].contains("qop=auth") && answers[1].contains("nc=00000001") && answers[1].contains("cnonce=\"") && answers[2].contains("nc=00000002") && answers[2].contains("uri=\"\(base)/odd%20names%20%231%3F/\""), "Digest: each answer is numbered and salted, and signs the path as it is sent")
        server.clearLog()
        job = FileJob(local: smallFile, bucket: "", key: "in/digest \u{fc}.bin", size: 40_000)
        said = await words { try await digest.upload(job, meter: ByteMeter()) }
        job = FileJob(local: down.appendingPathComponent("digest.bin"), bucket: "", key: "in/digest \u{fc}.bin", size: 40_000)
        let back = await words { try await digest.download(job, meter: ByteMeter()) }
        check(said == "" && back == "" && (try? Data(contentsOf: down.appendingPathComponent("digest.bin"))) == small && !server.seen.contains { $0.status == 401 }, "Digest: a file goes up and comes down under it, with no request refused")
        server.expireNonce()
        server.clearLog()
        listed = await listing(digest, "docs/")
        check(listed == docs && server.seen.map(\.status) == [401, 207], "Digest: when the server's question has grown old, the new one is answered without a word")
        let wrongDigest = client(server, password: "not the password")
        server.clearLog()
        said = await words { _ = try await wrongDigest.page(bucket: "", prefix: "") }
        check(said == "The user name or password is wrong." && server.seen.map(\.status) == [401, 401], "Digest: a wrong password is said plainly, after the one answer")
        let fresh = client(server)
        server.clearLog()
        job = FileJob(local: largeFile, bucket: "", key: "in/digest large.bin", size: Int64(large.count))
        said = await words { try await fresh.upload(job, meter: ByteMeter()) }
        seen = server.seen
        check(said == "" && server.data("/in/digest large.bin") == large && server.seen("PUT").count == 1 && seen.first?.method == "PROPFIND" && seen.first?.status == 401, "Digest: the sign-in is settled before a file is sent, so the file goes up once")
        let several = client(server)
        for index in 0..<8 { _ = file("up/many/file \(index).txt", Data("file \(index)".utf8)) }
        transfer = Transfer.upload([(root.appendingPathComponent("up/many"), "many")], to: place("in/"), client: several)
        manager.add(transfer)
        await finish(transfer)
        check(transfer.state == .done && server.paths(under: "/in/many").count == 8 && server.data("/in/many/file 7.txt") == Data("file 7".utf8), "Digest: several files at once, each request with a number of its own")
        server.with { $0.digestAlgorithm = "SHA-256" }
        let sha = client(server)
        server.clearLog()
        listed = await listing(sha, "docs/")
        check(listed == docs && server.seen.map(\.status) == [401, 207] && server.seen.last?.headers["authorization"]?.contains("algorithm=SHA-256") == true, "Digest: a server that asks for SHA-256 is answered in it")
        server.with { $0.digestAlgorithm = "MD5"; $0.namesBasicToo = true }
        let both = client(server)
        server.clearLog()
        listed = await listing(both, "docs/")
        check(listed == docs && server.seen.map(\.status) == [401, 207] && server.seen.last?.headers["authorization"]?.hasPrefix("Digest ") == true, "Digest: it is picked out when the server names Basic beside it")
        let offered = WebDAVClient.challenges("Digest realm=\"a, b\", nonce=\"n\\\"q\", qop=\"auth,auth-int\", algorithm=MD5, Basic realm=\"x\", charset=\"UTF-8\"")
        check(offered.count == 2 && offered.first?.scheme == "digest" && offered.first?.fields == ["realm": "a, b", "nonce": "n\"q", "qop": "auth,auth-int", "algorithm": "MD5"] && offered.last?.scheme == "basic" && offered.last?.fields == ["realm": "x", "charset": "UTF-8"], "sign-in: what a server offers is read apart, commas and quotes inside quotes included")
        server.with { $0.signIn = .basic; $0.namesBasicToo = false }

        // MARK: A server that misbehaves

        server.with { $0.faults = [FakeDAV.Fault(method: "PROPFIND", status: 503, times: 2)] }
        server.clearLog()
        listed = await listing(store, "docs/")
        check(listed == docs && server.seen("PROPFIND").map(\.status) == [503, 503, 207], "busy: a request the server was too busy for is tried again until it is answered")
        server.with { $0.faults = [FakeDAV.Fault(method: "PROPFIND", status: 500, times: 10)] }
        server.clearLog()
        said = await words { _ = try await store.page(bucket: "", prefix: "docs/") }
        check(said == "The server is busy. Try again." && server.seen.count == 4, "busy: after four tries it gives up and says so")
        server.with { $0.faults = [FakeDAV.Fault(method: "PROPFIND", status: 403)] }
        server.clearLog()
        said = await words { _ = try await store.page(bucket: "", prefix: "docs/") }
        check(said == "Access denied." && server.seen.count == 1, "refusals: Access denied is not tried again")
        server.with { $0.faults = [FakeDAV.Fault(method: "PROPFIND", status: 418), FakeDAV.Fault(method: "DELETE", status: 423), FakeDAV.Fault(method: "PROPFIND", status: 200)] }
        said = await words { _ = try await store.page(bucket: "", prefix: "docs/") }
        let locked = await words { try await dav.removeFile("/docs/notes.txt") }
        let notDAV = await words { _ = try await store.page(bucket: "", prefix: "docs/") }
        check(said == "The server answered 418." && locked == "The file is locked." && notDAV == "That address is not a WebDAV folder." && server.has("/docs/notes.txt"), "refusals: a locked file, an answer that is no listing, and a status nobody expected each get plain words")

        server.with { $0.faults = [FakeDAV.Fault(method: "GET", status: 0)] }
        let dropMeter = ByteMeter()
        job = FileJob(local: down.appendingPathComponent("dropped.bin"), bucket: "", key: "out/medium.bin", size: Int64(medium.count))
        said = await words { try await store.download(job, meter: dropMeter) }
        check(said == "" && (try? Data(contentsOf: down.appendingPathComponent("dropped.bin"))) == medium && dropMeter.value == Int64(medium.count), "dropped line: a run of bytes the server hung up on is asked for again")
        server.with { $0.faults = [FakeDAV.Fault(method: "GET", times: 2, cut: 300_000)] }
        server.clearLog()
        let cutMeter = ByteMeter()
        job = FileJob(local: down.appendingPathComponent("cut.bin"), bucket: "", key: "out/medium.bin", size: Int64(medium.count))
        said = await words { try await store.download(job, meter: cutMeter) }
        check(said == "" && (try? Data(contentsOf: down.appendingPathComponent("cut.bin"))) == medium && cutMeter.value == Int64(medium.count) && server.seen("GET").count >= 8, "dropped line: an answer cut short is thrown away, taken back from the count, and fetched again (\(server.seen("GET").count) requests for 6 runs)")
        server.with { $0.faults = [FakeDAV.Fault(method: "PUT", status: 0)] }
        server.clearLog()
        let putMeter = ByteMeter()
        job = FileJob(local: largeFile, bucket: "", key: "in/dropped up.bin", size: Int64(large.count))
        said = await words { try await store.upload(job, meter: putMeter) }
        check(said == "" && server.data("/in/dropped up.bin") == large && putMeter.value == Int64(large.count), "dropped line: an upload the server hung up on is sent again, and counted once")
        server.put("/trash/gone.txt")
        server.put("/trash/going.txt", Data("going".utf8))
        server.with { $0.faults = [FakeDAV.Fault(method: "DELETE", contains: "gone", after: true), FakeDAV.Fault(method: "MOVE", contains: "going", after: true)] }
        server.clearLog()
        said = await words { try await dav.removeFile("/trash/gone.txt") }
        let renamed = await words { try await dav.rename("/trash/going.txt", to: "/trash/arrived.txt") }
        check(said == "" && renamed == "" && !server.has("/trash/gone.txt") && server.data("/trash/arrived.txt") == Data("going".utf8), "dropped line: when the server did the work and hung up before saying so, the second try finds it done")
        check(server.seen.map { "\($0.method) \($0.status)" } == ["DELETE 0", "DELETE 404", "MOVE 0", "MOVE 404", "PROPFIND 207"], "dropped line: a file reported missing on the second try of a move is looked for where it was going")
        server.put("/trash/busy.txt")
        server.with { $0.faults = [FakeDAV.Fault(method: "DELETE", status: 503)] }
        _ = await words { try await dav.removeFile("/trash/busy.txt") }
        said = await words { try await dav.removeFile("/trash/busy.txt") }
        let never = await words { try await dav.removeFile("/trash/never there.txt") }
        check(!server.has("/trash/busy.txt") && said == "Not found." && never == "Not found.", "dropped line: but a file that was simply not there is still said to be missing")
        server.with { $0.faults = [FakeDAV.Fault(method: "PROPFIND", status: 301, location: "https://127.0.0.1\(base)/docs/"), FakeDAV.Fault(method: "PROPFIND", status: 302, location: "http://127.0.0.1:1/elsewhere/")] }
        server.clearLog()
        said = await words { _ = try await store.page(bucket: "", prefix: "docs/") }
        let led = await words { _ = try await store.page(bucket: "", prefix: "docs/") }
        check(said == "Use https:// in the address." && led == "The address leads somewhere else." && server.seen.count == 2, "sent elsewhere: a server that points to another address is not followed there, and the window says what to change")
        server.with { $0.faults = [] }

        var nowhere = ServerLogin()
        nowhere.url = URL(string: "http://127.0.0.1:\(FakeDAV.deadPort())/dav/")
        nowhere.user = "me"
        let unreachable = WebDAVClient(nowhere)
        unreachable.backoff = 0.02
        said = await words { _ = try await unreachable.page(bucket: "", prefix: "") }
        check(said == "Can't reach 127.0.0.1.", "unreachable: a server that is not there says so plainly")

        // MARK: A top folder deep in the server

        server.put("/team/shared docs/plan.txt", Data("plan".utf8), modified: when)
        server.makeFolder("/team/shared docs/drafts \u{fc}")
        let deep = client(server, under: "team/shared%20docs/")
        listed = await listing(deep, "")
        let deepHome = try? await deep.start()
        check(listed == ["drafts \u{fc}/", "plan.txt"] && deepHome == "" && deep.traits.host == "127.0.0.1\(base)/team/shared docs", "deep: a connection to a folder far down the server sees that folder as its top")
        check(deep.address(bucket: "", key: "plan.txt")?.absoluteString == server.top + "team/shared%20docs/plan.txt" && deep.parse(server.top + "team/shared%20docs/drafts%20%C3%BC/", home: nil) == place("drafts \u{fc}/"), "deep: addresses are written and read from that folder")
        job = FileJob(local: smallFile, bucket: "", key: "drafts \u{fc}/new/small.bin", size: 40_000)
        said = await words { try await deep.upload(job, meter: ByteMeter()) }
        server.clearLog()
        let deepMove = await words { try await deep.moveTree(from: place("plan.txt"), to: place("drafts \u{fc}/plan #2.txt"), progress: nil) }
        check(said == "" && deepMove == "" && server.data("/team/shared docs/drafts \u{fc}/new/small.bin") == small && server.data("/team/shared docs/drafts \u{fc}/plan #2.txt") == Data("plan".utf8) && server.seen("MOVE").first?.headers["destination"] == server.top + "team/shared%20docs/drafts%20%C3%BC/plan%20%232.txt", "deep: files go up and move inside it, never above it")
        let flat = FakeDAV(mount: "")
        if (try? flat.start()) != nil {
            flat.put("/a.txt", Data("a".utf8))
            let top = client(flat)
            listed = await listing(top, "")
            check(listed == ["a.txt"] && top.traits.host == "127.0.0.1" && top.address(bucket: "", key: "a.txt")?.absoluteString == flat.address + "/a.txt", "deep: and a server whose top folder is its own top works the same")
            flat.stop()
        } else {
            check(false, "a second fake server starts")
        }

        // MARK: A window on a saved connection

        let saved = ConnectionStore.shared
        var connection = Connection()
        connection.name = "Team files"
        connection.service = .webdav
        connection.server = "http://127.0.0.1:\(server.port)\(base)"
        connection.accessKey = server.user
        check(connection.problem(secret: server.password) == nil && connection.hostWords == "127.0.0.1" && connection.login(Secret(secretKey: server.password)).url?.absoluteString == server.top, "connection: a WebDAV address is taken, and gets its closing slash")
        try? saved.save(connection, secret: Secret(secretKey: server.password))
        let made2 = saved.client(for: connection.id)
        check(made2 is WebDAVClient && made2 === saved.client(for: connection.id) && made2?.traits.hasBuckets == false, "connection: a saved WebDAV connection gets a WebDAV client, made once")
        let model = BrowserModel()
        model.ask = { _ in 0 }
        model.open(connection)
        await model.settled()
        let top = ["docs", "in", "new", "odd names #1?", "out", "photos", "plain #?", "team", "trash", "readme.txt"]
        check(model.phase == .loaded && model.isFlat && model.location == Location(bucket: "", prefix: "") && model.shown.map(\.name) == top, "window: the connection opens at the top folder, folders first (\(model.shown.count) of \(top.count))")
        check(model.locationText == "http://127.0.0.1\(base)/" && model.shown.first?.modified == older && model.crumbs.map(\.name) == ["Team files"], "window: it shows where it is, and when a folder last changed")
        var done = await model.makeFolder(named: "Made here")
        await model.settled()
        check(done && server.node("/Made here")?.isFolder == true && model.shown.contains { $0.name == "Made here" && $0.kind == .folder }, "window: New Folder makes a folder and lists it")
        done = await model.makeFolder(named: "docs")
        check(!done && model.notice?.text == "That name is taken.", "window: a name that is taken is refused")
        server.put("/Made here/inside.txt", Data("inside".utf8))
        if let entry = model.shown.first(where: { $0.name == "Made here" }) {
            done = await model.rename(entry, to: "Renamed here")
            await model.settled()
        } else {
            done = false
        }
        check(done && !server.has("/Made here") && server.data("/Renamed here/inside.txt") == Data("inside".utf8) && model.shown.contains { $0.name == "Renamed here" }, "window: Rename moves a folder with what is in it")
        if let entry = model.shown.first(where: { $0.name == "readme.txt" }) {
            done = await model.rename(entry, to: "read me first.txt")
            await model.settled()
        }
        check(done && server.data("/read me first.txt") == Data("read me".utf8) && !server.has("/readme.txt"), "window: Rename renames a file")
        await model.goTo("/docs")
        await model.settled()
        check(model.location.prefix == "docs/" && model.shown.map(\.name) == ["empty", "notes.txt", "report.pdf"] && model.shown.last?.size == 3000, "window: Go to opens a folder typed as a path")
        // The editor's Save: written over the file itself, and not over one somebody else changed.
        if let entry = model.shown.first(where: { $0.name == "notes.txt" }), let was = try? await model.details(entry) {
            let edited = Data("edited in the window\n".utf8)
            let saved = try? await model.save(edited, to: entry, since: was)
            check(server.data("/docs/notes.txt") == edited && saved?.entry.size == Int64(edited.count) && model.shown.first { $0.name == "notes.txt" }?.size == Int64(edited.count) && !server.has("/docs/notes.txt.dotbucket-part"), "window: Save writes the edited text over the file and the list shows its new size")
            server.put("/docs/notes.txt", Data("changed by someone else, and longer".utf8))
            var refused = false
            do { _ = try await model.save(Data("mine".utf8), to: saved?.entry ?? entry, since: saved?.info) } catch { refused = error is ChangedOnServer }
            check(refused && server.data("/docs/notes.txt") == Data("changed by someone else, and longer".utf8), "window: Save leaves alone a file that changed on the server meanwhile")
            _ = try? await model.save(Data("mine".utf8), to: saved?.entry ?? entry, since: saved?.info, force: true)
            check(server.data("/docs/notes.txt") == Data("mine".utf8), "window: unless told to replace it")
            server.put("/docs/notes.txt", Data(repeating: 0x6E, count: 4000))
            model.reload(quiet: true)
            await model.settled()
        }
        model.up()
        await model.settled()
        let chosen = model.shown.filter { $0.name == "Renamed here" || $0.name == "read me first.txt" }
        done = await model.delete(chosen)
        await model.settled()
        check(done && chosen.count == 2 && !server.has("/Renamed here") && !server.has("/read me first.txt") && model.notice?.text == "Deleted 2 items." && !model.shown.contains { $0.name == "Renamed here" }, "window: Delete removes a file and a folder with what is in it")
        var elsewhere = connection
        elsewhere.id = UUID().uuidString
        elsewhere.name = "Docs only"
        elsewhere.start = "/docs"
        try? saved.save(elsewhere, secret: Secret(secretKey: server.password))
        model.open(elsewhere)
        await model.settled()
        check(model.location.prefix == "docs/" && model.shown.map(\.name) == ["empty", "notes.txt", "report.pdf"], "window: a connection with a folder to open at opens there")
        var locked2 = connection
        locked2.id = UUID().uuidString
        locked2.name = "Wrong password"
        try? saved.save(locked2, secret: Secret(secretKey: "not the password"))
        model.open(locked2)
        await model.settled()
        check(model.phase == .failed("The user name or password is wrong.", denied: false) && model.shown.isEmpty, "window: a wrong password is said in the window")
        model.close()
        for id in [connection.id, elsewhere.id, locked2.id] { saved.remove(id) }

        check(server.strays == 0 && server.seen.count > 0, "through all of this nothing was asked for outside the top folder")
        server.stop()
        TransferTuning.chunkSize = 8 << 20
        try? files.removeItem(at: root)
    }
}
