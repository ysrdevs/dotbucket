import Foundation

/// Checks of SFTP. The first part talks to this Mac's own SFTP server program over pipes, kept to a folder in
/// the scratch home. The second starts a throwaway SSH server on this Mac only, with keys made for the run,
/// so signing in, the password helper and the remembering of servers are tried for real.
@MainActor
enum SFTPSelfTest {
    private static let check = SelfTest.check
    private static let manager = FileManager.default

    private static var root: URL { App.home.appendingPathComponent("sftp-root", isDirectory: true) }
    private static var local: URL { App.home.appendingPathComponent("sftp-local", isDirectory: true) }
    /// The scratch folder as a key: the server shows the whole disk, the checks stay in here.
    private static var base: String { FilePath.folderKey(root.path) }

    private static func write(_ name: String, _ data: Data) -> URL {
        let url = local.appendingPathComponent(name)
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        return url
    }

    private static func onDisk(_ key: String) -> Data? {
        try? Data(contentsOf: URL(fileURLWithPath: "/" + key))
    }

    private static func code(_ body: () async throws -> Void) async -> String {
        do {
            try await body()
            return ""
        } catch let error as S3Error {
            return error.code
        } catch is CancellationError {
            return "Cancelled"
        } catch {
            return "other: \(error.plainWords)"
        }
    }

    static func run() async {
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        try? manager.createDirectory(at: local, withIntermediateDirectories: true)
        words()
        guard manager.isExecutableFile(atPath: "/usr/libexec/sftp-server") else {
            print("skip sftp: this Mac has no SFTP server program to check against")
            return
        }
        let client = SFTPClient(launch: SFTPLaunch(executable: "/usr/libexec/sftp-server", arguments: ["-e"], host: "check"), host: "check")
        client.confine = root.path
        await folders(client)
        await files(client)
        await stopping(client)
        await trees(client)
        await oddities(client)
        await many(client)
        await client.closed()
        await signingIn()
    }

    // MARK: Words

    private static func words() {
        check(FilePath.path("a/b/") == "/a/b" && FilePath.path("") == "/" && FilePath.path("a.txt") == "/a.txt", "paths: a key becomes a path from the top")
        check(FilePath.folderKey("/a/b") == "a/b/" && FilePath.folderKey("/") == "", "paths: a folder's path becomes its key")
        check(FilePath.parse("/var/www/")?.key == "var/www/" && FilePath.parse("/var/www/index.html")?.key == "var/www/index.html", "paths: typed paths are read")
        check(FilePath.parse("sftp://host:22/srv/data/")?.key == "srv/data/" && FilePath.parse("sftp://host")?.key == "", "paths: a whole address is read")
        check(FilePath.parse("/a/./b/../c/")?.key == "a/c/" && FilePath.parse("/../..")?.key == "", "paths: dots are taken out and never climb above the top")
        check(FilePath.modeWords(0o100644) == "rw-r--r--" && FilePath.modeWords(0o040755) == "rwxr-xr-x", "permissions are written as letters")
        func said(_ text: String) -> String { (SFTPSession.diagnose(text, host: "box") as? S3Error)?.plain ?? "" }
        check(said("me@box: Permission denied (publickey,password).") == "The user name or password is wrong.", "ssh's words: a wrong password")
        check(said("@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@\nHost key verification failed.").hasPrefix("The server's key has changed"), "ssh's words: a changed server key")
        check(said("ssh: Could not resolve hostname box: nodename nor servname provided") == "No server called box.", "ssh's words: an unknown name")
        check(said("ssh: connect to host box port 22: Connection refused") == "box refused the connection.", "ssh's words: nothing listening")
        check(said("ssh: connect to host box port 22: Operation timed out") == "box did not answer.", "ssh's words: no answer")
        check(said("subsystem request failed on channel 0") == "The server does not offer SFTP.", "ssh's words: no SFTP")
        check(said("") == "Can't reach box.", "ssh's words: nothing said")

        var login = ServerLogin(host: "box.example", port: 2222, user: "me", password: "made-up")
        var launch = SFTPClient.launch(login, knownHosts: "/tmp/known hosts")
        check(launch.arguments.suffix(4) == ["-s", "--", "box.example", "sftp"], "command: the server and the SFTP service come last")
        check(launch.arguments.contains("-oStrictHostKeyChecking=accept-new") && launch.arguments.contains("-oNumberOfPasswordPrompts=1"), "command: new servers are remembered, a password is asked for once")
        check(launch.arguments.contains("-oUserKnownHostsFile=\"/tmp/known hosts\""), "command: the app's own list of servers, quoted")
        check(launch.arguments.contains("-F") && launch.arguments.contains("-oIdentityAgent=none") && launch.environment.keys.contains("SSH_AUTH_SOCK"), "command: a check never reads the user's ssh settings or agent")
        check(!launch.arguments.contains("made-up") && launch.secret == "made-up", "command: the password is not among the arguments")
        check(launch.arguments.contains("-oPreferredAuthentications=password,keyboard-interactive,publickey"), "command: a given password is tried first")
        login.keyFile = "~/.ssh/made_up_key"
        launch = SFTPClient.launch(login)
        check(launch.arguments.contains((("~/.ssh/made_up_key") as NSString).expandingTildeInPath) && !launch.arguments.contains { $0.hasPrefix("-oPreferredAuthentications") }, "command: a key file is named in full")

        var connection = Connection()
        connection.service = .sftp
        connection.server = "box.example:2222"
        connection.accessKey = "me"
        check(connection.kind == .sftp && connection.login(Secret(secretKey: "x")).port == 2222 && connection.login(Secret(secretKey: "x")).host == "box.example", "connection: host and port are read from the server field")
        check(connection.problem(secret: "") == nil, "connection: SFTP needs no password when a key will do")
        connection.server = "sftp://you@box.example/"
        connection.accessKey = ""
        check(connection.login(Secret(secretKey: "")).user == "you" && connection.login(Secret(secretKey: "")).host == "box.example", "connection: a pasted address gives the user and the host")
        connection.accessKey = ""
        connection.server = "box.example"
        check(connection.problem(secret: "") == "Enter the user name.", "connection: SFTP wants a user name")
        connection.accessKey = "me"
        connection.start = "/srv/data"
        check(connection.startPath == S3Path(bucket: "", key: "srv/data/") && connection.hostWords == "me@box.example", "connection: Open at is a folder from the top")
        connection.server = "[::1]:2200"
        check(connection.login(Secret(secretKey: "")).host == "::1" && connection.login(Secret(secretKey: "")).port == 2200, "connection: an address in brackets keeps its port")
    }

    // MARK: Against the server program

    private static func folders(_ client: SFTPClient) async {
        let home = try? await client.start()
        check(home?.hasSuffix("/") == true, "the server says which folder a session starts in")
        check((try? await client.page(bucket: "", prefix: base))?.objects.isEmpty == true, "an empty folder lists as empty")
        check(await code { try await client.makeFolder(bucket: "", key: base + "a/b/c/") } == "", "folders are made, with the ones on the way")
        var isDirectory: ObjCBool = false
        check(manager.fileExists(atPath: root.appendingPathComponent("a/b/c").path, isDirectory: &isDirectory) && isDirectory.boolValue, "the folders are on the disk")
        let found = (try? await client.exists(bucket: "", key: base + "a/b/")) == true
        let isFolder = (try? await client.isFolder(bucket: "", key: base + "a/b")) == true
        check(found && isFolder, "a folder is found, with or without its slash")
        check((try? await client.exists(bucket: "", key: base + "nothing")) == false, "what is not there is not found")
        check(await code { try await client.makeFolder(bucket: "", key: base + "a/b/c/") } == "", "making a folder that is there is no error")
        let page = try? await client.page(bucket: "", prefix: base)
        check(page?.prefixes == [base + "a/"] && page?.folderDates[base + "a/"] != nil, "a folder is listed with its date")
        check(await code { _ = try await client.page(bucket: "", prefix: base + "nothing/") } == "NotFound", "listing a folder that is not there says so")
        check(await code { _ = try await client.page(bucket: "", prefix: "etc/") }.hasPrefix("other: Outside the folder"), "the checks cannot ask for anything outside their folder")
    }

    private static func files(_ client: SFTPClient) async {
        let small = SelfTest.bytes(1_000, seed: 3)
        let large = SelfTest.bytes(3_300_001, seed: 4)
        let meter = ByteMeter()
        let one = FileJob(local: write("small.bin", small), bucket: "", key: base + "a/small.bin", size: Int64(small.count))
        check(await code { try await client.upload(one, meter: meter) } == "" && one.finished, "a small file goes up")
        check(onDisk(base + "a/small.bin") == small && meter.value == 1_000, "its bytes arrive whole and are counted once")
        let two = FileJob(local: write("large.bin", large), bucket: "", key: base + "a/large file ü #1?.bin", size: Int64(large.count))
        check(await code { try await client.upload(two, meter: meter) } == "", "a large file goes up under an odd name")
        check(onDisk(base + "a/large file ü #1?.bin") == large && meter.value == 1_000 + 3_300_001, "its bytes arrive whole")
        check(!manager.fileExists(atPath: root.appendingPathComponent("a/small.bin.dotbucket-part").path), "no spare file is left behind")
        let empty = FileJob(local: write("empty.txt", Data()), bucket: "", key: base + "a/empty.txt", size: 0)
        check(await code { try await client.upload(empty, meter: meter) } == "" && onDisk(base + "a/empty.txt") == Data(), "an empty file goes up")

        let page = try? await client.page(bucket: "", prefix: base + "a/")
        check(page?.objects.map(\.key).sorted() == [base + "a/empty.txt", base + "a/large file ü #1?.bin", base + "a/small.bin"], "the files are listed")
        check(page?.objects.first { $0.key.hasSuffix("small.bin") }?.size == 1_000 && page?.objects.first { $0.key.hasSuffix("small.bin") }?.modified != nil, "with size and date")
        check(page?.prefixes == [base + "a/b/"], "and the folder beside them")
        let info = try? await client.head(bucket: "", key: base + "a/small.bin")
        check(info?.size == 1_000 && info?.extras.first { $0.0 == "Permissions" }?.1.hasPrefix("rw") == true, "details give the size and the permissions")
        check(await code { _ = try await client.head(bucket: "", key: base + "a/none.bin") } == "NotFound", "details of nothing say not found")

        let down = ByteMeter()
        let back = FileJob(local: local.appendingPathComponent("back/large.bin"), bucket: "", key: two.key, size: two.size)
        check(await code { try await client.download(back, meter: down) } == "" && back.finished, "a large file comes down")
        check((try? Data(contentsOf: local.appendingPathComponent("back/large.bin"))) == large && down.value == two.size, "its bytes are the same and counted once")
        check(!manager.fileExists(atPath: back.partial.path), "the half-written file is gone")
        let again = FileJob(local: local.appendingPathComponent("back/large.bin"), bucket: "", key: two.key, size: two.size)
        _ = await code { try await client.download(again, meter: ByteMeter()) }
        check(again.landed?.lastPathComponent == "large 2.bin" && (try? Data(contentsOf: local.appendingPathComponent("back/large.bin"))) == large, "a second download steps aside; nothing is overwritten")
        let folder = FileJob(local: local.appendingPathComponent("back/made"), bucket: "", key: base + "a/b/", size: 0, isFolder: true)
        _ = await code { try await client.download(folder, meter: down) }
        check(manager.fileExists(atPath: local.appendingPathComponent("back/made").path), "an empty folder comes down as a folder")

        // Replacing a file: the new one takes the name only when it is whole.
        let newer = SelfTest.bytes(2_000, seed: 9)
        let replace = FileJob(local: write("newer.bin", newer), bucket: "", key: base + "a/small.bin", size: 2_000)
        check(await code { try await client.upload(replace, meter: ByteMeter()) } == "" && onDisk(base + "a/small.bin") == newer, "an upload replaces a file of the same name")

        // The editor's Save writes over the file itself, so a script stays one that can be run.
        let script = root.appendingPathComponent("a/run.sh")
        try? Data("echo one\n".utf8).write(to: script)
        try? manager.setAttributes([.posixPermissions: 0o750], ofItemAtPath: script.path)
        let longer = Data("echo one\necho two\n".utf8)
        check(await code { try await client.write(write("edited.sh", longer), bucket: "", key: base + "a/run.sh", keeping: nil) } == "" && onDisk(base + "a/run.sh") == longer, "a save writes the edited text over the file")
        check(((try? manager.attributesOfItem(atPath: script.path))?[.posixPermissions] as? Int) == 0o750 && !manager.fileExists(atPath: script.path + ".dotbucket-part"), "which keeps its permissions, and no spare file is made")
        let shorter = Data("echo\n".utf8)
        check(await code { try await client.write(write("edited.sh", shorter), bucket: "", key: base + "a/run.sh", keeping: nil) } == "" && onDisk(base + "a/run.sh") == shorter, "a shorter text leaves nothing of the longer one behind")
        try? manager.removeItem(at: script)
    }

    private static func stopping(_ client: SFTPClient) async {
        // One piece at a time, so a stop surely lands in the middle.
        let window = SFTPClient.window
        SFTPClient.window = 1
        defer { SFTPClient.window = window }
        let size = 48 << 20
        let data = SelfTest.bytes(size, seed: 21)
        let file = write("big.bin", data)
        let key = base + "stop/big.bin"
        _ = await code { try await client.makeFolder(bucket: "", key: base + "stop/") }

        let meter = ByteMeter()
        let job = FileJob(local: file, bucket: "", key: key, size: Int64(size))
        var task = Task { try await client.upload(job, meter: meter) }
        await TransferSelfTest.wait { meter.value > 2 << 20 }
        task.cancel()
        let first = await code { try await task.value }
        let part = root.appendingPathComponent("stop/big.bin.dotbucket-part")
        let there = ((try? manager.attributesOfItem(atPath: part.path))?[.size] as? Int) ?? -1
        check(first == "Cancelled" && there > 0 && there < size && !job.finished, "an upload stopped midway leaves its spare file and no whole one")
        check(!manager.fileExists(atPath: root.appendingPathComponent("stop/big.bin").path), "the real name is not taken yet")
        check(await code { try await client.upload(job, meter: meter) } == "" && job.finished, "run again, it goes on")
        check(onDisk(key) == data && meter.value == Int64(size), "the file is whole and the count ends exactly at its size")
        check(!manager.fileExists(atPath: part.path), "the spare file became the real one")

        let down = ByteMeter()
        let back = FileJob(local: local.appendingPathComponent("stop/big.bin"), bucket: "", key: key, size: Int64(size))
        task = Task { try await client.download(back, meter: down) }
        await TransferSelfTest.wait { down.value > 2 << 20 }
        task.cancel()
        let second = await code { try await task.value }
        let half = ((try? manager.attributesOfItem(atPath: back.partial.path))?[.size] as? Int) ?? -1
        check(second == "Cancelled" && half > 0 && half < size, "a download stopped midway keeps what it has")
        check(await code { try await client.download(back, meter: down) } == "" && (try? Data(contentsOf: local.appendingPathComponent("stop/big.bin"))) == data, "run again, it goes on and the bytes are the same")
        check(down.value == Int64(size), "the count ends exactly at its size")

        // Stopped and given up: nothing stays on the server.
        let other = FileJob(local: file, bucket: "", key: base + "stop/other.bin", size: Int64(size))
        let count = ByteMeter()
        task = Task { try await client.upload(other, meter: count) }
        await TransferSelfTest.wait { count.value > 1 << 20 }
        task.cancel()
        _ = await code { try await task.value }
        await client.abandon(other)
        check(!manager.fileExists(atPath: root.appendingPathComponent("stop/other.bin.dotbucket-part").path) && !manager.fileExists(atPath: root.appendingPathComponent("stop/other.bin").path), "an upload given up leaves nothing behind")

        // The spare file went away while paused: the upload starts over and the count is put right.
        let third = FileJob(local: file, bucket: "", key: base + "stop/third.bin", size: Int64(size))
        let tally = ByteMeter()
        task = Task { try await client.upload(third, meter: tally) }
        await TransferSelfTest.wait { tally.value > 1 << 20 }
        task.cancel()
        _ = await code { try await task.value }
        try? manager.removeItem(at: root.appendingPathComponent("stop/third.bin.dotbucket-part"))
        check(await code { try await client.upload(third, meter: tally) } == "" && tally.value == Int64(size) && onDisk(base + "stop/third.bin") == data, "an upload whose spare file vanished starts over and still counts right")
        _ = try? await client.deleteTree(bucket: "", key: base + "stop/", progress: nil)
        try? manager.removeItem(at: local.appendingPathComponent("stop"))
        try? manager.removeItem(at: file)
    }

    private static func trees(_ client: SFTPClient) async {
        let data = SelfTest.bytes(70_000, seed: 31)
        for name in ["t/one.bin", "t/in/two.bin", "t/in/deep/three.bin"] {
            _ = await code { try await client.makeFolder(bucket: "", key: base + name.parentPrefix) }
            let job = FileJob(local: write("tree.bin", data), bucket: "", key: base + name, size: Int64(data.count))
            _ = await code { try await client.upload(job, meter: ByteMeter()) }
        }
        _ = await code { try await client.makeFolder(bucket: "", key: base + "t/empty/") }
        var seen: [String] = []
        _ = await code { try await client.walk(bucket: "", prefix: base + "t/") { seen.append(contentsOf: $0.map(\.key)) } }
        check(Set(seen) == Set(["t/one.bin", "t/in/two.bin", "t/in/deep/three.bin", "t/empty/"].map { base + $0 }), "a walk finds every file, and an empty folder as a folder")
        let measured = try? await client.measure(bucket: "", prefix: base + "t/", progress: nil)
        check(measured?.count == 3 && measured?.bytes == 210_000, "a folder is measured in files and bytes")

        var told = 0
        let copied = try? await client.copyTree(from: S3Path(bucket: "", key: base + "t/"), to: S3Path(bucket: "", key: base + "copy/")) { told = $0 }
        check(copied?.count == 4 && told == 4, "a folder is copied, with a count along the way")
        check(onDisk(base + "copy/in/deep/three.bin") == data && manager.fileExists(atPath: root.appendingPathComponent("copy/empty").path), "the copy has the files and the empty folder")
        check(onDisk(base + "t/one.bin") == data, "the original stays")
        _ = try? await client.copyTree(from: S3Path(bucket: "", key: base + "t/one.bin"), to: S3Path(bucket: "", key: base + "t/one copy.bin"), progress: nil)
        check(onDisk(base + "t/one copy.bin") == data, "a single file is copied")
        check(await code { _ = try await client.copyTree(from: S3Path(bucket: "", key: base + "t/"), to: S3Path(bucket: "", key: base + "t/in/t/"), progress: nil) }.contains("inside itself"), "a folder can't be copied into itself")

        check(await code { try await client.moveTree(from: S3Path(bucket: "", key: base + "t/one.bin"), to: S3Path(bucket: "", key: base + "t/renamed.bin"), progress: nil) } == "", "a file is renamed")
        check(onDisk(base + "t/renamed.bin") == data && onDisk(base + "t/one.bin") == nil, "under the new name only")
        let other = SelfTest.bytes(500, seed: 33)
        let job = FileJob(local: write("other.bin", other), bucket: "", key: base + "t/other.bin", size: 500)
        _ = await code { try await client.upload(job, meter: ByteMeter()) }
        check(await code { try await client.moveTree(from: S3Path(bucket: "", key: base + "t/other.bin"), to: S3Path(bucket: "", key: base + "t/renamed.bin"), progress: nil) } == "" && onDisk(base + "t/renamed.bin") == other, "a rename replaces a file at the new name")
        check(await code { try await client.moveTree(from: S3Path(bucket: "", key: base + "t/in/"), to: S3Path(bucket: "", key: base + "copy/moved/"), progress: nil) } == "", "a folder is moved in one step")
        check(onDisk(base + "copy/moved/deep/three.bin") == data && !manager.fileExists(atPath: root.appendingPathComponent("t/in").path), "with everything in it")

        let refused = try? await client.deleteMany(bucket: "", keys: [base + "t/renamed.bin", base + "t/one copy.bin", base + "t/gone.bin"])
        check(refused?.count == 1 && refused?.first?.key == base + "t/gone.bin" && refused?.first?.error.isMissing == true, "several files are deleted; the one not there is named")
        var deleted = 0
        let result = try? await client.deleteTree(bucket: "", key: base + "copy/") { deleted = $0 }
        check(result?.deleted == 5 && result?.failed.isEmpty == true && deleted == 5, "a folder is deleted with everything in it, counted")
        check(!manager.fileExists(atPath: root.appendingPathComponent("copy").path), "nothing of it is left")
        check((try? await client.deleteTree(bucket: "", key: base + "t/empty/", progress: nil))?.deleted == 1, "an empty folder is deleted")
        check(await code { _ = try await client.deleteTree(bucket: "", key: base + "t/gone.bin", progress: nil) } == "NotFound", "deleting what is not there says so")
    }

    private static func oddities(_ client: SFTPClient) async {
        // Links: shown as what they point to, never walked into, removed without touching what they point to.
        let kept = root.appendingPathComponent("kept", isDirectory: true)
        try? manager.createDirectory(at: kept, withIntermediateDirectories: true)
        try? Data("keep me".utf8).write(to: kept.appendingPathComponent("keep.txt"))
        let odd = root.appendingPathComponent("odd", isDirectory: true)
        try? manager.createDirectory(at: odd, withIntermediateDirectories: true)
        try? manager.createSymbolicLink(at: odd.appendingPathComponent("to-folder"), withDestinationURL: kept)
        try? manager.createSymbolicLink(at: odd.appendingPathComponent("to-file"), withDestinationURL: kept.appendingPathComponent("keep.txt"))
        try? manager.createSymbolicLink(atPath: odd.appendingPathComponent("to-nothing").path, withDestinationPath: root.appendingPathComponent("no-such-thing").path)
        try? Data("x".utf8).write(to: odd.appendingPathComponent("-dash"))
        let items = (try? await client.items(in: FilePath.path(base + "odd/"))) ?? []
        check(items.first { $0.name == "to-folder" }?.isFolder == true && items.first { $0.name == "to-folder" }?.link.hasSuffix("kept") == true, "a link to a folder is a folder, and says where it points")
        check(items.first { $0.name == "to-file" }?.size == 7 && items.first { $0.name == "to-file" }?.isFolder == false, "a link to a file has that file's size")
        check(items.first { $0.name == "to-nothing" } != nil && items.first { $0.name == "-dash" } != nil, "a link to nothing and a name with a dash are listed")
        var seen: [String] = []
        _ = await code { try await client.walk(bucket: "", prefix: base + "odd/") { seen.append(contentsOf: $0.map(\.key)) } }
        check(!seen.contains { $0.contains("keep.txt") }, "a walk does not follow a link to a folder")
        let result = try? await client.deleteTree(bucket: "", key: base + "odd/", progress: nil)
        check(result?.failed.isEmpty == true && !manager.fileExists(atPath: odd.path), "a folder with links in it is deleted")
        check((try? Data(contentsOf: kept.appendingPathComponent("keep.txt"))) == Data("keep me".utf8), "what the links pointed to is untouched")

        // A folder this user may not open.
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try? manager.createDirectory(at: locked, withIntermediateDirectories: true)
        try? manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let denied = await code { _ = try await client.page(bucket: "", prefix: base + "locked/") }
        try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        check(denied == "AccessDenied", "a folder that may not be opened says access denied")

        // The line drops while nothing is happening: the next request makes a new one by itself.
        await client.cut()
        check((try? await client.exists(bucket: "", key: base + "kept/keep.txt")) == true, "after a dropped line the next request connects again")
        check(await code { try await client.removeDirectory(FilePath.path(base + "kept/")) } == "NotEmpty", "a folder with things in it is not removed as empty")
    }

    private static func many(_ client: SFTPClient) async {
        // A whole folder through the transfer list, six files at once on the one connection.
        let folder = local.appendingPathComponent("many", isDirectory: true)
        var all: [String: Data] = [:]
        for index in 0..<24 {
            let data = SelfTest.bytes(40_000 + index * 3_000, seed: UInt64(100 + index))
            let name = "sub\(index % 3)/file \(index).bin"
            all[name] = data
            _ = write("many/" + name, data)
        }
        let up = Transfer.upload([(folder, "many")], to: S3Path(bucket: "", key: base), client: client)
        TransferManager.shared.add(up)
        await TransferSelfTest.wait(60) { up.state.isOver }
        await up.settle()
        check(up.state == .done && up.filesDone == up.totalFiles, "a folder of files goes up through the transfer list")
        check(all.allSatisfy { onDisk(base + "many/" + $0.key) == $0.value }, "every file arrives whole")
        check(up.bytesDone == all.values.reduce(0) { $0 + Int64($1.count) }, "the count matches the bytes")

        let target = local.appendingPathComponent("many-back", isDirectory: true)
        try? manager.createDirectory(at: target, withIntermediateDirectories: true)
        let down = Transfer.download([(base + "many/", 0, "", nil)], bucket: "", parent: base, to: target, client: client)
        TransferManager.shared.add(down)
        await TransferSelfTest.wait(60) { down.state.isOver }
        await down.settle()
        check(down.state == .done, "and comes down again as a folder")
        check(all.allSatisfy { (try? Data(contentsOf: target.appendingPathComponent("many/" + $0.key))) == $0.value }, "every file is the same")
        TransferManager.shared.clearFinished()
    }

    // MARK: Against a throwaway SSH server

    private final class Server {
        let folder: URL
        let port: Int
        private var process: Process?

        init(folder: URL, port: Int) {
            self.folder = folder
            self.port = port
        }

        static func run(_ tool: String, _ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }

        func makeKey(_ name: String, passphrase: String = "") -> Bool {
            let path = folder.appendingPathComponent(name).path
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".pub")
            return Self.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", passphrase, "-C", "made up for a check", "-f", path])
        }

        func start() async -> Bool {
            let config = """
            Port \(port)
            ListenAddress 127.0.0.1
            HostKey "\(folder.appendingPathComponent("hostkey").path)"
            PidFile none
            UsePAM no
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            PubkeyAuthentication yes
            AuthorizedKeysFile "\(folder.appendingPathComponent("authorized_keys").path)"
            StrictModes no
            PerSourcePenalties no
            MaxStartups 100
            Subsystem sftp /usr/libexec/sftp-server
            LogLevel ERROR

            """
            let file = folder.appendingPathComponent("sshd_config")
            try? config.write(to: file, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
            process.arguments = ["-D", "-e", "-f", file.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            self.process = process
            // Ready when something answers on the port.
            for _ in 0..<300 {
                if Self.answers(port) { return true }
                if !process.isRunning { return false }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return false
        }

        func stop() {
            guard let process else { return }
            if process.isRunning { process.terminate() }
            // Not waitUntilExit: here it has been seen to wait for ever on a server that had already gone.
            for _ in 0..<300 where process.isRunning { usleep(10_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            self.process = nil
        }

        static func answers(_ port: Int) -> Bool {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            return withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
            }
        }

        /// A port nothing is using right now.
        static func freePort() -> Int {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
            }
            _ = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            return Int(in_port_t(bigEndian: address.sin_port))
        }
    }

    private static func signingIn() async {
        let folder = App.home.appendingPathComponent("ssh server", isDirectory: true)
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let server = Server(folder: folder, port: Server.freePort())
        guard manager.isExecutableFile(atPath: "/usr/sbin/sshd"), server.makeKey("hostkey"), server.makeKey("open"), server.makeKey("locked", passphrase: "made-up words"), server.makeKey("stranger") else {
            print("skip sftp: no SSH server could be set up on this Mac, so signing in was not tried")
            return
        }
        let open = (try? String(contentsOf: folder.appendingPathComponent("open.pub"), encoding: .utf8)) ?? ""
        let locked = (try? String(contentsOf: folder.appendingPathComponent("locked.pub"), encoding: .utf8)) ?? ""
        try? (open + locked).write(to: folder.appendingPathComponent("authorized_keys"), atomically: true, encoding: .utf8)
        guard await server.start() else {
            print("skip sftp: the SSH server would not start on this Mac, so signing in was not tried")
            return
        }
        defer { server.stop() }
        let known = folder.appendingPathComponent("known hosts").path
        let user = NSUserName()
        func login(_ key: String, _ secret: String = "", port: Int? = nil) -> ServerLogin {
            ServerLogin(host: "127.0.0.1", port: port ?? server.port, user: user, password: secret, keyFile: key.isEmpty ? "" : folder.appendingPathComponent(key).path)
        }
        func client(_ key: String, _ secret: String = "", port: Int? = nil) -> SFTPClient {
            let client = SFTPClient(login(key, secret, port: port), knownHosts: known)
            client.confine = root.path
            return client
        }

        let first = client("open")
        check(await code { _ = try await first.start() } == "", "signing in with a key works")
        check((try? await first.exists(bucket: "", key: base + "kept/keep.txt")) == true, "and the server's files are reached through ssh")
        let remembered = (try? String(contentsOfFile: known, encoding: .utf8)) ?? ""
        check(remembered.contains("[127.0.0.1]:\(server.port)") && remembered.split(separator: "\n").count == 1, "a new server is remembered in the app's own list, in a folder with a space in its name")
        check(first.traits.scheme == "sftp" && first.traits.host == "127.0.0.1:\(server.port)" && first.text(bucket: "", key: "srv/a.txt") == "sftp://127.0.0.1:\(server.port)/srv/a.txt", "paths are written with the server's name")

        let second = client("locked", "made-up words")
        check(await code { _ = try await second.start() } == "", "a key with a passphrase works: ssh asked this app and got the answer")
        await second.closed()
        let wrong = client("locked", "not the words")
        check(await code { _ = try await wrong.start() } == "BadLogin", "a wrong passphrase is refused in plain words")
        let none = client("locked")
        check(await code { _ = try await none.start() } == "BadLogin", "no passphrase at all is refused, with nothing left waiting")
        let stranger = client("stranger")
        check(await code { _ = try await stranger.start() } == "BadLogin", "a key the server does not know is refused")
        let password = client("", "made-up password")
        let refused = await code { _ = try await password.start() }
        check(refused == "BadLogin", "a password the server will not take is refused")
        let nobody = client("open", port: Server.freePort())
        check((await code { _ = try await nobody.start() }) == "Unreachable", "a port with nothing behind it is said plainly")

        // The window, through a saved connection.
        var connection = Connection()
        connection.name = "Made-up box"
        connection.service = .sftp
        connection.server = "127.0.0.1:\(server.port)"
        connection.accessKey = user
        connection.keyFile = folder.appendingPathComponent("open").path
        connection.start = root.path
        try? ConnectionStore.shared.save(connection, secret: Secret(secretKey: ""))
        // The saved connection keeps its list of servers in the scratch home; the server is new to that list.
        let model = BrowserModel()
        model.open(connection)
        await model.settled()
        check(model.isFlat && model.phase == .loaded && model.shown.contains { $0.key == base + "kept/" }, "a window opens a saved SFTP connection at its folder")
        check(model.crumbs.first?.name == "Made-up box" && model.crumbs.last?.name == "sftp-root" && model.parent != nil, "the path shows the server and every folder down to here")
        check(model.locationText == "sftp://127.0.0.1:\(server.port)/\(base)", "the place is written as an address")
        check(await model.makeFolder(named: "from window"), "a folder is made from the window")
        await model.settled()
        check(model.shown.contains { $0.key == base + "from window/" }, "and listed")
        await model.goTo("kept")
        await model.settled()
        check(model.location.prefix == base + "kept/" && model.shown.map(\.name) == ["keep.txt"], "Go to with a plain name opens that folder of the one on show")
        await model.goTo(root.path + "/kept/keep.txt")
        await model.settled()
        check(model.location.prefix == base + "kept/" && model.selectWhenListed == [base + "kept/keep.txt"] || model.shown.count == 1, "Go to with a file's path opens its folder")
        if let entry = model.shown.first {
            check(await model.rename(entry, to: "kept.txt"), "a file is renamed from the window")
            await model.settled()
            check(model.shown.map(\.name) == ["kept.txt"], "and listed under its new name")
            model.ask = { _ in 0 }
            let gone = await model.delete(model.shown)
            check(gone, "and deleted")
        }
        model.up()
        await model.settled()
        check(model.location.prefix == base, "up goes to the folder above")
        model.close()
        ConnectionStore.shared.remove(connection.id)

        // The server comes back with another key: it may not be the same server, and is refused.
        await first.closed()
        server.stop()
        guard server.makeKey("hostkey"), await server.start() else {
            print("skip sftp: the SSH server would not start a second time")
            return
        }
        let later = client("open")
        check(await code { _ = try await later.start() } == "HostKeyChanged", "a server whose key has changed is refused")
        check(((try? String(contentsOfFile: known, encoding: .utf8)) ?? "") == remembered, "and the remembered key is left as it was")
    }
}
