import Foundation

/// Checks of uploads and downloads: whole files, parts, folders, pausing, stopping, failing, and where files
/// land. Everything on this Mac's side happens in the scratch folder.
@MainActor
enum TransferSelfTest {
    private static var root: URL { App.home.appendingPathComponent("Transfers", isDirectory: true) }

    private static func file(_ path: String, _ data: Data) -> URL {
        let url = root.appendingPathComponent(path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        return url
    }

    /// Waits until `done` is true, for at most `seconds`.
    @discardableResult
    static func wait(_ seconds: Double = 20, until done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    private static func finish(_ transfer: Transfer, _ seconds: Double = 30) async {
        await wait(seconds) { transfer.state.isOver }
        await transfer.settle()
    }

    private static func entry(_ server: FakeS3, _ bucket: String, _ key: String) -> (key: String, size: Int64, etag: String, modified: Date?) {
        let stored = server.object(bucket, key)
        return (key, stored?.size ?? 0, stored?.etag ?? "", stored?.modified)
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

    static func run() async {
        let check = SelfTest.check
        let manager = TransferManager.shared
        try? FileManager.default.removeItem(at: root)
        let server = FakeS3()
        do { try server.start() } catch {
            check(false, "the fake server starts")
            return
        }
        server.makeBucket("drop")
        let s3 = SelfTest.client(server)
        TransferTuning.partSize = 5 << 20
        TransferTuning.chunkSize = 1 << 20
        let to = S3Path(bucket: "drop", key: "in/")
        var finished = 0
        let watcher = NotificationCenter.default.addObserver(forName: .transferFinished, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { finished += 1 }
        }
        defer { NotificationCenter.default.removeObserver(watcher) }

        // MARK: Names
        check(LocalNames.split("photo.final.jpg") == ("photo.final", "jpg") && LocalNames.split("README") == ("README", "") && LocalNames.split(".hidden") == (".hidden", "") && LocalNames.split("v1. final") == ("v1. final", ""), "a name is split at its last dot, when what follows is an ending")
        check(LocalNames.unique("a.txt", among: ["a.txt", "a 2.txt"]) == "a 3.txt" && LocalNames.unique("b", among: ["b"]) == "b 2" && LocalNames.unique("c.txt", among: []) == "c.txt", "keeping both: the next free name")
        check(LocalNames.safe("..") == "_" && LocalNames.safe("") == "_" && LocalNames.safe(".") == "_" && LocalNames.safe("a\u{0}b\nc") == "a_b_c" && LocalNames.safe("ok name.txt") == "ok name.txt", "a key's parts are made safe to be file names")
        check(LocalNames.contentType("a.png") == "image/png" && LocalNames.contentType("a.pdf") == "application/pdf" && LocalNames.contentType("a.unknownthing") == "application/octet-stream" && LocalNames.contentType("noext") == "application/octet-stream", "the type sent with an upload comes from the file's ending")
        TransferTuning.partSize = 8 << 20
        check(TransferTuning.partSize(for: 100 << 20) == 8 << 20 && TransferTuning.partSize(for: 200 << 30) == 21 << 20 && (5 << 40) / TransferTuning.partSize(for: 5 << 40) <= 10_000, "parts grow so that the largest object still fits in ten thousand of them")
        TransferTuning.partSize = 5 << 20

        // MARK: Uploads
        let small = SelfTest.bytes(40_000, seed: 2)
        var transfer = Transfer.upload([(file("up/small.png", small), "small.png")], to: to, client: s3)
        manager.add(transfer)
        await finish(transfer)
        check(transfer.state == .done && server.object("drop", "in/small.png")?.data == small && server.object("drop", "in/small.png")?.contentType == "image/png", "a small file goes up in one request, with its type")
        check(transfer.fraction == 1 && transfer.totalBytes == 40_000 && transfer.bytesDone == 40_000 && transfer.totalFiles == 1 && transfer.filesDone == 1 && finished == 1, "and the transfer says it is done: every byte and file counted, and its end announced")

        let large = SelfTest.bytes(12 << 20, seed: 3)
        let largeFile = file("up/large film.mov", large)
        server.clearLog()
        transfer = Transfer.upload([(largeFile, "large film.mov")], to: to, client: s3)
        manager.add(transfer)
        await finish(transfer)
        var stored = server.object("drop", "in/large film.mov")
        check(transfer.state == .done && stored?.data == large && stored?.etag.hasSuffix("-3") == true && stored?.contentType == "video/quicktime", "a 12 MB file goes up in three parts and arrives whole")
        check(server.requests(with: "partNumber=") == 3 && server.pendingUploads == 0 && transfer.bytesDone == Int64(large.count), "three part requests, nothing left unfinished, every byte counted once")

        _ = file("up/album/one.txt", Data("1".utf8))
        _ = file("up/album/sub/two.txt", Data("22".utf8))
        _ = file("up/album/sub/deeper/three.txt", Data("333".utf8))
        _ = file("up/album/.DS_Store", Data("finder".utf8))
        _ = file("up/album/cafe\u{301}.txt", Data("accent".utf8))
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("up/album/empty"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("up/album/only ds"), withIntermediateDirectories: true)
        _ = file("up/album/only ds/.DS_Store", Data("finder".utf8))
        try? FileManager.default.createSymbolicLink(at: root.appendingPathComponent("up/album/link.txt"), withDestinationURL: root.appendingPathComponent("up/small.png"))
        transfer = Transfer.upload([(root.appendingPathComponent("up/album"), "album")], to: to, client: s3)
        manager.add(transfer)
        await finish(transfer)
        let album = server.keys("drop").filter { $0.hasPrefix("in/album") }
        check(album == ["in/album/caf\u{e9}.txt", "in/album/empty/", "in/album/one.txt", "in/album/only ds/", "in/album/sub/deeper/three.txt", "in/album/sub/two.txt"], "a folder goes up with its levels; empty folders get a marker; .DS_Store and links stay behind; names are composed (\(album))")
        check(transfer.state == .done && transfer.totalFiles == 6 && transfer.filesDone == 6 && transfer.totalBytes == 12, "six things, twelve bytes")

        transfer = Transfer.upload([(root.appendingPathComponent("up/album/one.txt"), "one 2.txt"), (root.appendingPathComponent("up/album"), "album 2")], to: S3Path(bucket: "drop", key: ""), client: s3)
        manager.add(transfer)
        await finish(transfer)
        check(server.object("drop", "one 2.txt") != nil && server.object("drop", "album 2/sub/two.txt") != nil && transfer.name == "2 items", "items can go up under other names, at the top of a bucket")

        // Pausing: the server takes four megabytes a second, so there is time to stop in the middle.
        server.with { $0.bytesPerSecond = 4 << 20 }
        server.clearLog()
        transfer = Transfer.upload([(largeFile, "paused.mov")], to: to, client: s3)
        manager.add(transfer)
        var reached = await wait { transfer.meter.value > 3 << 20 }
        manager.pause(transfer)
        await transfer.settle()
        let atPause = transfer.meter.value
        check(reached && transfer.state == .paused && server.pendingUploads == 1 && server.object("drop", "in/paused.mov") == nil, "an upload is paused in the middle: nothing is finished, the upload waits on the server")
        try? await Task.sleep(nanoseconds: 400_000_000)
        check(transfer.meter.value == atPause && atPause < Int64(large.count), "while paused nothing moves (\(atPause) bytes so far)")
        server.with { $0.bytesPerSecond = nil }
        manager.resume(transfer)
        await finish(transfer)
        stored = server.object("drop", "in/paused.mov")
        let partRequests = server.requests(with: "partNumber=")
        check(transfer.state == .done && stored?.data == large && server.pendingUploads == 0 && transfer.bytesDone == Int64(large.count), "resumed, it finishes and the object is whole")
        check(server.requests(with: "?uploads") == 1 && (3...5).contains(partRequests), "it went on with the same upload instead of starting a new one (\(partRequests) part requests)")

        server.with { $0.bytesPerSecond = 4 << 20 }
        transfer = Transfer.upload([(largeFile, "stopped.mov")], to: to, client: s3)
        manager.add(transfer)
        reached = await wait { transfer.meter.value > 2 << 20 }
        manager.cancel(transfer)
        await transfer.settle()
        check(reached && transfer.state == .cancelled && server.pendingUploads == 0 && server.object("drop", "in/stopped.mov") == nil, "an upload stopped in the middle is stopped on the server too: no parts are left to pay for")

        transfer = Transfer.upload([(largeFile, "thrown away.mov")], to: to, client: s3)
        manager.add(transfer)
        reached = await wait { transfer.meter.value > 6 << 20 }
        manager.pause(transfer)
        await transfer.settle()
        server.dropUploads()
        server.with { $0.bytesPerSecond = nil }
        manager.resume(transfer)
        await finish(transfer)
        check(reached && transfer.state == .done && server.object("drop", "in/thrown away.mov")?.data == large && transfer.meter.value == Int64(large.count), "if the server forgot a paused upload, it starts again and still counts every byte once")

        server.with { $0.faults = [FakeS3.Fault(method: "PUT", contains: nil, status: 403, code: "AccessDenied", times: 1)] }
        transfer = Transfer.upload([(file("up/refused.txt", Data("no".utf8)), "refused.txt")], to: to, client: s3)
        var ended: Transfer.State?
        transfer.whenOver = { ended = $0 }
        manager.add(transfer)
        await finish(transfer)
        check(transfer.state == .failed("Access denied.") && ended == .failed("Access denied.") && server.object("drop", "in/refused.txt") == nil, "a refused upload fails and says why")
        manager.resume(transfer)
        await finish(transfer)
        check(transfer.state == .done && server.object("drop", "in/refused.txt")?.data == Data("no".utf8), "and can be tried again")
        let vanishing = file("up/vanishing.txt", Data("soon gone".utf8))
        transfer = Transfer.upload([(vanishing, "vanishing.txt")], to: to, client: s3)
        try? FileManager.default.removeItem(at: vanishing)
        manager.add(transfer)
        await finish(transfer)
        var failedWell = false
        if case .failed(let words) = transfer.state { failedWell = !words.isEmpty }
        check(failedWell && server.object("drop", "in/vanishing.txt") == nil, "a file that is gone before its turn fails the transfer cleanly")

        // MARK: Downloads
        let down = root.appendingPathComponent("down", isDirectory: true)
        try? FileManager.default.createDirectory(at: down, withIntermediateDirectories: true)
        let when = Date(timeIntervalSince1970: 1_750_000_000)
        server.put("drop", "out/notes.txt", Data("some notes".utf8), type: "text/plain", modified: when)
        transfer = Transfer.download([entry(server, "drop", "out/notes.txt")], bucket: "drop", parent: "out/", to: down, client: s3)
        manager.add(transfer)
        await finish(transfer)
        let notes = down.appendingPathComponent("notes.txt")
        let stamp = (try? FileManager.default.attributesOfItem(atPath: notes.path)[.modificationDate]) as? Date
        check(transfer.state == .done && (try? Data(contentsOf: notes)) == Data("some notes".utf8) && stamp == when, "a small object comes down, dated as on the server")
        check(transfer.landed.map(\.lastPathComponent) == ["notes.txt"] && !FileManager.default.fileExists(atPath: notes.path + ".dotbucket-part"), "it says where the file landed, and leaves no half-written file")

        let medium = SelfTest.bytes(5_500_000, seed: 5)
        server.put("drop", "out/medium.bin", medium)
        server.clearLog()
        transfer = Transfer.download([entry(server, "drop", "out/medium.bin")], bucket: "drop", parent: "out/", to: down, client: s3)
        manager.add(transfer)
        await finish(transfer)
        check(transfer.state == .done && (try? Data(contentsOf: down.appendingPathComponent("medium.bin"))) == medium && server.requests(with: "GET ") == 6, "a 5.5 MB object comes down in six runs of bytes and is whole")

        transfer = Transfer.download([entry(server, "drop", "out/notes.txt")], bucket: "drop", parent: "out/", to: down, client: s3)
        manager.add(transfer)
        await finish(transfer)
        check((try? Data(contentsOf: down.appendingPathComponent("notes 2.txt"))) == Data("some notes".utf8) && (try? Data(contentsOf: notes)) == Data("some notes".utf8) && transfer.landed.map(\.lastPathComponent) == ["notes 2.txt"], "a download never writes over a file that is there: it takes the next free name")

        for (key, text) in [("tree/a.txt", "a"), ("tree/sub/b.txt", "bb"), ("tree/sub/deep/c.txt", "ccc"), ("tree/same", "file"), ("tree/same/inside.txt", "inside"), ("tree/../../escape.txt", "escape"), ("tree/evil/../../../up.txt", "up"), ("tree//double.txt", "double"), ("tree/ctl\u{7}name.txt", "bell")] {
            server.put("drop", "out/" + key, Data(text.utf8))
        }
        server.put("drop", "out/tree/hollow/", Data())
        server.put("drop", "out/tree-neighbour.txt", Data("not mine".utf8))
        transfer = Transfer.download([("out/tree/", 0, "", nil)], bucket: "drop", parent: "out/", to: down, client: s3)
        manager.add(transfer)
        await finish(transfer)
        let tree = everything(under: down.appendingPathComponent("tree"))
        check(transfer.state == .done && tree == ["_/", "_/_/", "_/_/escape.txt", "_/double.txt", "a.txt", "ctl_name.txt", "evil/", "evil/_/", "evil/_/_/", "evil/_/_/_/", "evil/_/_/_/up.txt", "hollow/", "same (file)", "same/", "same/inside.txt", "sub/", "sub/b.txt", "sub/deep/", "sub/deep/c.txt"], "a folder comes down with its levels, its empty folder, a file and folder of one name side by side (\(tree))")
        let outside = everything(under: root).filter { $0.contains("escape") || $0.contains("up.txt") || $0.contains("neighbour") }
        check(outside == ["down/tree/_/_/escape.txt", "down/tree/evil/_/_/_/up.txt"], "keys with .. in them stay inside the folder they were downloaded to, and a neighbour that only starts alike stays on the server")
        check(transfer.totalFiles == 11 && transfer.landed.map(\.lastPathComponent) == ["tree"], "the transfer counts its files and folders and names the folder it made")
        transfer = Transfer.download([("out/tree/", 0, "", nil)], bucket: "drop", parent: "out/", to: down, client: s3)
        manager.add(transfer)
        await finish(transfer)
        check(FileManager.default.fileExists(atPath: down.appendingPathComponent("tree 2/sub/deep/c.txt").path) && tree == everything(under: down.appendingPathComponent("tree")), "downloading the folder again makes a second folder and leaves the first alone")

        server.with { $0.bytesPerSecond = 2 << 20 }
        server.clearLog()
        transfer = Transfer.download([entry(server, "drop", "in/large film.mov")], bucket: "drop", parent: "in/", to: down, client: s3)
        manager.add(transfer)
        reached = await wait { transfer.jobs.first.map { $0.chunks.count >= 2 } ?? false }
        manager.pause(transfer)
        await transfer.settle()
        let film = down.appendingPathComponent("large film.mov")
        let chunksAtPause = transfer.jobs.first?.chunks.count ?? 0
        check(reached && transfer.state == .paused && FileManager.default.fileExists(atPath: film.path + ".dotbucket-part") && !FileManager.default.fileExists(atPath: film.path), "a download paused in the middle keeps what it has in a half-written file (\(chunksAtPause) of 12 runs)")
        server.with { $0.bytesPerSecond = nil }
        manager.resume(transfer)
        await finish(transfer)
        let gets = server.requests(with: "GET ")
        check(transfer.state == .done && (try? Data(contentsOf: film)) == large && !FileManager.default.fileExists(atPath: film.path + ".dotbucket-part") && transfer.bytesDone == Int64(large.count), "resumed, it fetches the rest and the file is whole")
        check((12...16).contains(gets), "without fetching again what it had (\(gets) requests for 12 runs)")

        server.with { $0.bytesPerSecond = 2 << 20 }
        transfer = Transfer.download([entry(server, "drop", "in/paused.mov")], bucket: "drop", parent: "in/", to: down, client: s3)
        manager.add(transfer)
        reached = await wait { transfer.meter.value > 1 << 20 }
        manager.cancel(transfer)
        await transfer.settle()
        check(reached && transfer.state == .cancelled && !FileManager.default.fileExists(atPath: down.appendingPathComponent("paused.mov").path) && !FileManager.default.fileExists(atPath: down.appendingPathComponent("paused.mov.dotbucket-part").path), "a download stopped in the middle leaves nothing behind")
        server.with { $0.bytesPerSecond = nil }

        transfer = Transfer.download([("out/medium.bin", Int64(medium.count), "an-old-tag", nil)], bucket: "drop", parent: "out/", to: down, client: s3)
        manager.add(transfer)
        await finish(transfer)
        check(transfer.state == .failed("The object changed on the server.") && !FileManager.default.fileExists(atPath: down.appendingPathComponent("medium 2.bin").path), "an object that changed since it was listed is not stitched together from old and new")

        let words = String(repeating: "squeezed words ", count: 400)
        let zipped = S3SelfTest.gzip(words)
        server.put("drop", "out/page.html", zipped, type: "text/html", headers: ["content-encoding": "gzip"])
        transfer = Transfer.download([entry(server, "drop", "out/page.html")], bucket: "drop", parent: "out/", to: down, client: s3)
        manager.add(transfer)
        await finish(transfer)
        check(transfer.state == .done && (try? Data(contentsOf: down.appendingPathComponent("page.html"))) == Data(words.utf8) && transfer.fraction == 1, "an object stored compressed comes down unpacked, as a browser would save it")

        server.put("drop", "out/empty.txt", Data())
        let exact = down.appendingPathComponent("chosen by finder.txt")
        transfer = Transfer.download([entry(server, "drop", "out/empty.txt")], bucket: "drop", parent: "out/", to: down, client: s3)
        let promised = Transfer.download([entry(server, "drop", "out/notes.txt")], bucket: "drop", parent: "out/", to: down, exact: exact, client: s3)
        manager.add(transfer)
        manager.add(promised)
        await finish(transfer)
        await finish(promised)
        check((try? Data(contentsOf: down.appendingPathComponent("empty.txt")))?.isEmpty == true && transfer.fraction == 1, "an empty object becomes an empty file")
        check((try? Data(contentsOf: exact)) == Data("some notes".utf8) && promised.landed == [exact], "a file dragged to the Finder is written exactly where the Finder said")

        // MARK: Several at once
        manager.clearFinished()
        check(manager.transfers.isEmpty, "finished transfers can be cleared from the list")
        server.with { $0.bytesPerSecond = 3 << 20 }
        var five: [Transfer] = []
        for index in 0..<5 {
            let one = Transfer.upload([(file("up/queue-\(index).bin", SelfTest.bytes(1_500_000, seed: UInt64(index + 10))), "queue-\(index).bin")], to: S3Path(bucket: "drop", key: "queue/"), client: s3)
            five.append(one)
            manager.add(one)
        }
        var most = 0
        var sawWaiting = false
        await wait(40) {
            most = max(most, five.filter { $0.state == .running }.count)
            if five.contains(where: { $0.state == .waiting }) { sawWaiting = true }
            return five.allSatisfy { $0.state.isOver }
        }
        check(most == 3 && sawWaiting && five.allSatisfy { $0.state == .done } && server.keys("drop").filter { $0.hasPrefix("queue/") }.count == 5, "five transfers: three run at once, the others wait their turn, all arrive")
        check(manager.overall == nil && !manager.isBusy, "with nothing left to move, the manager is idle")
        let waiting = Transfer.upload([(file("up/never.bin", SelfTest.bytes(3_000_000)), "never.bin")], to: to, client: s3)
        let blockers = (0..<3).map { index in Transfer.upload([(file("up/block-\(index).bin", SelfTest.bytes(3_000_000)), "block-\(index).bin")], to: to, client: s3) }
        blockers.forEach(manager.add)
        manager.add(waiting)
        await wait { blockers.allSatisfy { $0.state == .running } }
        check(waiting.state == .waiting && manager.isBusy && manager.overall != nil, "a fourth waits while three run")
        await manager.stopAll()
        check(manager.active.isEmpty && server.pendingUploads == 0 && server.object("drop", "in/never.bin") == nil, "stopping everything, as on quitting, leaves no transfer running and nothing unfinished on the server")
        server.with { $0.bytesPerSecond = nil }
        server.stop()
        TransferTuning.partSize = 8 << 20
        TransferTuning.chunkSize = 8 << 20
    }
}
