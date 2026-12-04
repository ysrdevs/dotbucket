import Foundation

/// Checks of FTP against the fake server: real sockets, a made-up tree. Signing in, listing in every style a
/// server writes, folders, copying and renaming, files up and down, stopping and going on, several connections
/// at once, dead connections, servers that lack things or refuse, and a window opened on a saved connection.
/// Everything on this Mac's side happens in the scratch folder.
@MainActor
enum FTPSelfTest {
    private static let check = SelfTest.check
    private static var root: URL { App.home.appendingPathComponent("FTP", isDirectory: true) }
    private static let home = "home/mina/"
    private static var clients: [FTPClient] = []

    private static func file(_ path: String, _ data: Data) -> URL {
        let url = root.appendingPathComponent(path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        return url
    }

    @discardableResult
    private static func wait(_ seconds: Double = 15, until done: () -> Bool) async -> Bool {
        await TransferSelfTest.wait(seconds, until: done)
    }

    /// What a person would be told, or "ok".
    private static func words(_ body: () async throws -> Void) async -> String {
        do {
            try await body()
            return "ok"
        } catch {
            return error.plainWords
        }
    }

    private static func client(_ server: FakeFTP, user: String? = nil, password: String? = nil) -> FTPClient {
        var login = ServerLogin()
        login.host = "127.0.0.1"
        login.port = server.port
        login.user = user ?? server.user
        login.password = password ?? server.password
        let client = FTPClient(login)
        clients.append(client)
        return client
    }

    /// Lets go of every connection the checks hold, and waits until the server has none.
    @discardableResult
    private static func quiet(_ server: FakeFTP) async -> Bool {
        for client in clients { client.shutDown() }
        clients = []
        return await wait { server.connections == 0 }
    }

    private static func path(_ key: String) -> S3Path { S3Path(bucket: "", key: key) }

    private static func names(_ page: ListPage?) -> [String] {
        ((page?.prefixes ?? []) + (page?.objects.map(\.key) ?? [])).map { $0.hasSuffix("/") ? $0.keyName + "/" : $0.keyName }.sorted()
    }

    private static func spares(_ server: FakeFTP) -> [String] {
        server.paths(under: "/").filter { $0.hasSuffix(FileServerNames.part) }
    }

    static func run() async {
        try? FileManager.default.removeItem(at: root)
        text()
        let server = FakeFTP()
        do { try server.start() } catch {
            check(false, "the fake server starts")
            return
        }
        defer { server.stop() }
        check(server.port > 0, "the fake server listens on 127.0.0.1:\(server.port)")
        await signIn(server)
        await listing(server)
        await folders(server)
        await copies(server)
        await files(server)
        await stopping(server)
        await connections(server)
        await refusals(server)
        await window(server)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Reading what servers write

    private static func text() {
        let now = FTPText.date(2026, 12, 4, 9, 0) ?? Date()
        var item = FTPText.unix("drwxr-xr-x   2 mina     staff          4096 Jan  5 12:30 summer photos", now: now)
        check(item?.name == "summer photos" && item?.isFolder == true && item?.mode == "rwxr-xr-x" && item?.owner == "mina" && item?.modified == FTPText.date(2026, 1, 5, 12, 30), "text: a Unix line with a time is a folder with its name, spaces and all, dated this year")
        item = FTPText.unix("-rw-r--r--   1 1000     1000        1234567 Mar  9  2019 report.pdf", now: now)
        check(item?.name == "report.pdf" && item?.isFolder == false && item?.size == 1_234_567 && item?.owner == "1000" && item?.modified == FTPText.date(2019, 3, 9), "text: a Unix line with a year is dated that day, its size and numbered owner read right")
        item = FTPText.unix("-rw-r--r-- 1 mina staff 5 Dec 30 10:00 late.txt", now: FTPText.date(2027, 1, 2) ?? now)
        check(item?.modified == FTPText.date(2026, 12, 30, 10, 0), "text: a date without a year that would lie ahead belongs to last year")
        item = FTPText.unix("lrwxrwxrwx 1 root root 11 Jan 5 2025 current -> releases/42", now: now)
        check(item?.name == "current" && item?.link == "releases/42" && item?.isFolder == false, "text: a link has its name and where it leads")
        item = FTPText.unix("-rw-r--r-- 1 mina staff 9 Jan 5 2025  two  spaces.txt", now: now)
        check(item?.name == " two  spaces.txt", "text: a name keeps the spaces it starts with and holds")
        item = FTPText.unix("-rw-r--r-- 1 mina staff 0 2026-01-05 12:30 iso.txt", now: now)
        check(item?.name == "iso.txt" && item?.modified == FTPText.date(2026, 1, 5, 12, 30), "text: a date written 2026-01-05 12:30 is read too")
        item = FTPText.unix("-rw-r--r--   1 mina  0 5 Jan 2025 -dash.txt", now: now)
        check(item?.name == "-dash.txt" && item?.size == 0 && item?.modified == FTPText.date(2025, 1, 5), "text: no group, the day before the month, a name that starts with a dash")
        check(FTPText.unix("total 12", now: now) == nil && FTPText.listing(["total 3", "nothing a server would write"], now: now).isEmpty, "text: lines that are not items are left out")
        item = FTPText.dos("01-05-26  12:30PM       <DIR>          My Documents")
        check(item?.name == "My Documents" && item?.isFolder == true && item?.modified == FTPText.date(2026, 1, 5, 12, 30), "text: a Windows line for a folder")
        item = FTPText.dos("11-20-2025  09:05AM              1048576 big file.bin")
        check(item?.name == "big file.bin" && item?.size == 1_048_576 && item?.isFolder == false && item?.modified == FTPText.date(2025, 11, 20, 9, 5) && FTPText.dos("01-05-26  12:15AM  1 a")?.modified == FTPText.date(2026, 1, 5, 0, 15), "text: a Windows line for a file, with a four-digit year, and midnight written 12 AM")
        let fact = FTPText.facts("Type=file;Size=42;Modify=20260105123007.500;UNIX.mode=0640;UNIX.owner=501;UNIX.ownername=mina; a b.txt")
        check(fact?.kind == "file" && fact?.item.name == "a b.txt" && fact?.item.size == 42 && fact?.item.modified == FTPText.date(2026, 1, 5, 12, 30, 7) && fact?.item.mode == "rw-r-----" && fact?.item.owner == "mina", "text: a line of facts, whatever the capitals: size, date, permissions, owner")
        let linked = FTPText.facts("type=OS.unix=slink:/srv/data;modify=20260105123000; data")
        check(linked?.item.link == "/srv/data" && linked?.item.name == "data" && FTPText.facts("type=cdir;modify=20260105123000; .")?.kind == "cdir" && FTPText.facts("type=dir; d")?.item.isFolder == true, "text: facts tell a link, a folder, and the folder itself")
        check(FTPText.quoted("\"/home/mina \"\"quoted\"\"\" is the current directory") == "/home/mina \"quoted\"" && FTPText.quoted("no folder here") == nil, "text: the folder in the answer to PWD, with a doubled quote read as one")
        check(FTPText.epsv("Entering Extended Passive Mode (|||6446|)") == 6446 && FTPText.epsv("Entering Extended Passive Mode") == nil, "text: the port in the answer to EPSV")
        let passive = FTPText.pasv("Entering Passive Mode (192,168,1,2,19,137).")
        check(passive?.host == "192.168.1.2" && passive?.port == 5001 && FTPText.pasv("Entering Passive Mode 10,0,0,1,4,1")?.port == 1025 && FTPText.pasv("Entering Passive Mode") == nil, "text: the address and port in the answer to PASV, with or without brackets")
        check(FTPText.isPrivate("10.1.2.3") && FTPText.isPrivate("192.168.0.9") && FTPText.isPrivate("172.20.1.1") && FTPText.isPrivate("127.0.0.1") && !FTPText.isPrivate("172.32.0.1") && !FTPText.isPrivate("8.8.8.8"), "text: addresses that mean nothing outside their own network are known")
        func said(_ code: Int, _ text: String) -> String { FTPRefusal(reply: FTPReply(code: code, lines: [text])).plain.plain }
        check(said(550, "/x: No such file or directory.") == "Not found." && said(550, "Permission denied.") == "Access denied." && said(553, "Could not create file: Permission denied") == "Access denied.", "words: not found and not allowed are said plainly")
        check(said(552, "Requested file action aborted.") == "The server is full." && said(530, "Login incorrect.") == "The user name or password is wrong." && said(426, "Transfer aborted.") == "The connection dropped. Try again.", "words: a full server, a wrong password, a broken transfer")
        check(said(451, "Requested action aborted: local error in processing") == "Requested action aborted: local error in processing." && said(550, "") == "The server refused (550).", "words: anything else is said in the server's own words")
    }

    // MARK: Signing in

    private static func signIn(_ server: FakeFTP) async {
        let ftp = client(server)
        check(ftp.traits.scheme == "ftp" && ftp.traits.host == "127.0.0.1:\(server.port)" && !ftp.traits.hasBuckets && !ftp.traits.canShare && !ftp.traits.hasClasses && !ftp.traits.hasAddresses, "sign-in: an FTP server has one tree, no links to share, no classes, no web addresses")
        check(ftp.text(bucket: "", key: "a/b.txt") == "ftp://127.0.0.1:\(server.port)/a/b.txt" && ftp.resumesUploads, "sign-in: a path is written ftp://host:port/folder/file")
        var plain = ServerLogin()
        plain.host = "files.example.com"
        var secure = plain
        secure.secure = true
        secure.port = 21
        check(FTPClient(plain).traits.host == "files.example.com" && FTPClient(secure).traits.scheme == "ftps" && FTPClient(secure).traits.host == "files.example.com", "sign-in: the usual port is not written out, and with TLS the path starts ftps")

        check((try? await ftp.start()) == home, "sign-in: the right name and password get in, and the home folder is the one the server names")
        check(server.log == ["USER mina", "PASS ****", "FEAT", "OPTS UTF8 ON", "OPTS MLST type;size;modify;perm;unix.mode;unix.owner;", "TYPE I", "PWD"], "sign-in: name, password, what the server can do, UTF-8, the facts wanted, binary, the home folder (\(server.log))")
        check((try? await ftp.start()) == home && server.log.count == 7, "sign-in: the home folder is asked for once")
        let wrong = client(server, password: "not the password")
        check(await words { _ = try await wrong.start() } == "The user name or password is wrong.", "sign-in: a wrong password is refused, and said plainly")
        let nobody = client(server, user: "", password: "")
        server.clearLog()
        check(await words { _ = try await nobody.start() } == "The user name or password is wrong." && server.log.first == "USER anonymous", "sign-in: with no name it signs in as anonymous, which this server refuses")
        server.allowsAnonymous = true
        check((try? await nobody.start()) == "" && server.signIns == 2, "sign-in: a server that lets anyone in puts them at the top")
        server.allowsAnonymous = false

        // TLS asked of a server that has none.
        var careful = ServerLogin()
        careful.host = "127.0.0.1"
        careful.port = server.port
        careful.user = server.user
        careful.password = server.password
        careful.secure = true
        server.clearLog()
        check(await words { _ = try await FTPClient(careful).start() } == "No secure connection to 127.0.0.1." && server.log == ["AUTH TLS"], "sign-in: with TLS asked for, a server that has none is never sent the name and password (\(server.log))")

        // A port nobody listens on, and one that picks up and says nothing.
        var login = ServerLogin()
        login.host = "127.0.0.1"
        login.port = 1
        check(await words { _ = try await FTPClient(login).start() } == "Can't reach 127.0.0.1.", "sign-in: no server there is said plainly")
        if let silent = FakeFTP.listen(backlog: 4) {
            login.port = silent.port
            let patient = FTPClient(login)
            patient.commandTimeout = 0.3
            check(await words { _ = try await patient.start() } == "127.0.0.1 did not answer.", "sign-in: a server that picks up and says nothing is given up on")
            close(silent.fd)
        }
    }

    // MARK: Listing

    private static let recent = Date(timeIntervalSince1970: ((Date().timeIntervalSince1970 - 3 * 86_400) / 60).rounded(.down) * 60)
    private static let old = FTPText.date(2019, 3, 9) ?? Date()

    private static func listing(_ server: FakeFTP) async {
        let top = "/" + home
        server.makeFolder(top + "photos", modified: recent, mode: 0o750)
        server.put(top + "photos/one.jpg", SelfTest.bytes(70_000, seed: 2), modified: recent)
        server.put(top + "notes.txt", Data("some notes\n".utf8), modified: recent.addingTimeInterval(7), mode: 0o640)
        server.put(top + "old report.pdf", SelfTest.bytes(1234, seed: 3), modified: old)
        server.put(top + "-dash.txt", Data("dash".utf8), modified: recent)
        server.put(top + "caf\u{e9} \u{1F4F7}.txt", Data("accent".utf8), modified: recent)
        server.makeFolder(top + "empty folder", modified: old)
        server.link(top + "latest", to: top + "photos", modified: recent)
        server.link(top + "notes-link", to: top + "notes.txt", modified: recent)
        let all = ["-dash.txt", "caf\u{e9} \u{1F4F7}.txt", "empty folder/", "latest/", "notes-link", "notes.txt", "old report.pdf", "photos/"]
        func sizes(_ page: ListPage?) -> [String: Int64] {
            Dictionary((page?.objects ?? []).map { ($0.key.keyName, $0.size) }, uniquingKeysWith: { a, _ in a })
        }
        func date(_ page: ListPage?, _ name: String) -> Date? { page?.objects.first { $0.key.keyName == name }?.modified }

        // With MLSD.
        let ftp = client(server)
        server.clearLog()
        var page = try? await ftp.page(bucket: "", prefix: home)
        check(names(page) == all, "list: folders and files of the home folder, names with spaces, an accent, a picture and a dash among them (\(names(page)))")
        check(sizes(page)["notes.txt"] == 11 && sizes(page)["old report.pdf"] == 1234 && sizes(page)["-dash.txt"] == 4, "list: sizes are right")
        check(date(page, "notes.txt") == recent.addingTimeInterval(7) && date(page, "old report.pdf") == old && page?.folderDates[home + "photos/"] == recent, "list: dates are right to the second, folders have theirs")
        check(server.heard("MLSD /home/mina") == 1 && server.heard("LIST") == 0 && server.heard("EPSV") == 1 && server.heard("PASV") == 0, "list: asked with MLSD over a connection opened with EPSV")
        check(page?.prefixes.contains(home + "latest/") == true && page?.objects.contains { $0.key == home + "notes-link" } == true && server.heard("CWD /home/mina/latest") == 1, "list: a link to a folder is a folder, a link to a file is a file")
        var info = try? await ftp.head(bucket: "", key: home + "notes.txt")
        var extras = Dictionary(info?.extras ?? [], uniquingKeysWith: { a, _ in a })
        check(info?.size == 11 && info?.modified == recent.addingTimeInterval(7) && extras["Permissions"] == "rw-r-----" && extras["Owner"] == "mina" && info?.contentType == "", "head: a file's size, date, permissions and owner")
        info = try? await ftp.head(bucket: "", key: home + "notes-link")
        check(info?.extras.contains { $0.0 == "Link to" && $0.1 == "/home/mina/notes.txt" } == true, "head: a link says where it leads")
        check(await S3SelfTest.code { _ = try await ftp.head(bucket: "", key: home + "nothing.txt") } == "NotFound", "head: nothing there is not found")
        let known = [try? await ftp.exists(bucket: "", key: home + "notes.txt"), try? await ftp.exists(bucket: "", key: home + "photos"), try? await ftp.exists(bucket: "", key: home + "nothing.txt")]
        let kinds = [try? await ftp.isFolder(bucket: "", key: home + "photos"), try? await ftp.isFolder(bucket: "", key: home + "latest"), try? await ftp.isFolder(bucket: "", key: home + "notes.txt"), try? await ftp.isFolder(bucket: "", key: home + "nothing")]
        check(known == [true, true, false] && kinds == [true, true, false, false], "exists: files and folders are told apart, and from nothing")
        server.clearLog()
        let tops = [try? await ftp.isFolder(bucket: "", key: ""), try? await ftp.exists(bucket: "", key: "")]
        check(tops == [true, true] && server.log.isEmpty, "exists: the top is always a folder, without asking")
        let measured = try? await ftp.measure(bucket: "", prefix: home, progress: nil)
        // The link to notes.txt counts as the eleven bytes it leads to.
        let expected: Int64 = 70_000 + 11 + 11 + 1234 + 4 + 6
        check(measured?.count == 6 && measured?.bytes == expected, "walk: every file under a folder is counted once; a link to a folder is not walked into (\(measured?.count ?? -1))")
        check(await words { _ = try await ftp.page(bucket: "", prefix: home + "no such folder/") } == "Not found.", "list: a folder that is not there says so")
        page = try? await ftp.page(bucket: "", prefix: home + "empty folder/")
        check(page?.objects.isEmpty == true && page?.prefixes.isEmpty == true, "list: an empty folder is empty, without the dots a server adds for the folder itself and the one above")

        // With LIST, as Unix servers write it.
        server.noMLSD = true
        let unix = client(server)
        server.clearLog()
        page = try? await unix.page(bucket: "", prefix: home)
        check(names(page) == all, "unix list: the same names through LIST (\(names(page)))")
        check(sizes(page)["notes.txt"] == 11 && sizes(page)["old report.pdf"] == 1234 && date(page, "notes.txt") == recent && date(page, "old report.pdf") == old && page?.folderDates[home + "photos/"] == recent, "unix list: sizes right, dates right to the minute, and to the day for what is old")
        check(server.heard("LIST -a") == 1 && server.heard("MLSD") == 0 && server.heard("CWD /home/mina") >= 1, "unix list: the folder is stepped into and listed with LIST -a, MLSD is never tried")
        server.clearLog()
        info = try? await unix.head(bucket: "", key: home + "notes.txt")
        check(info?.size == 11 && info?.modified == recent.addingTimeInterval(7) && server.heard("SIZE") == 1 && server.heard("MDTM") == 1, "unix head: size and date come from SIZE and MDTM")
        let unixKinds = [try? await unix.isFolder(bucket: "", key: home + "photos"), try? await unix.isFolder(bucket: "", key: home + "notes.txt"), try? await unix.exists(bucket: "", key: home + "nothing")]
        check(unixKinds == [true, false, false], "unix exists: a folder is one that can be stepped into; nothing is nothing")
        let unixMeasured = try? await unix.measure(bucket: "", prefix: home, progress: nil)
        check(unixMeasured?.count == 6, "unix walk: links are told from folders here too")
        server.noSize = true
        let bare = client(server)
        info = try? await bare.head(bucket: "", key: home + "notes.txt")
        extras = Dictionary(info?.extras ?? [], uniquingKeysWith: { a, _ in a })
        let nothing = try? await bare.exists(bucket: "", key: home + "nothing")
        check(info?.size == 11 && info?.modified == recent && extras["Permissions"] == "rw-r-----" && extras["Owner"] == "mina" && nothing == false, "unix head: a server without SIZE is asked for the folder's listing instead")
        server.noSize = false
        server.noListOptions = true
        let plain = client(server)
        server.clearLog()
        page = try? await plain.page(bucket: "", prefix: home)
        let again = try? await plain.page(bucket: "", prefix: home)
        check(names(page) == all && names(again) == all && server.heard("LIST -a") == 1 && server.log.filter { $0 == "LIST" }.count == 2, "unix list: a server that does not know -a is asked without it, from then on")
        server.noListOptions = false

        // With LIST, as Windows servers write it.
        server.dosListing = true
        let windows = client(server)
        page = try? await windows.page(bucket: "", prefix: home)
        check(names(page) == all.map { $0 == "latest/" ? "latest" : $0 }.sorted(), "windows list: the same names; a link looks like any file there (\(names(page)))")
        check(sizes(page)["old report.pdf"] == 1234 && date(page, "notes.txt") == recent && date(page, "old report.pdf") == old && page?.folderDates[home + "photos/"] == recent, "windows list: sizes and dates right")
        server.dosListing = false
        server.noMLSD = false
    }

    // MARK: Folders

    private static func folders(_ server: FakeFTP) async {
        let ftp = client(server)
        server.clearLog()
        var said = await words { try await ftp.makeFolder(bucket: "", key: home + "a/b/c/") }
        check(said == "ok" && server.item("/home/mina/a/b/c")?.isFolder == true && server.heard("MKD") == 3, "folders: a folder is made with every folder on the way")
        server.clearLog()
        said = await words { try await ftp.makeFolder(bucket: "", key: home + "a/b/c/") }
        check(said == "ok" && server.heard("MKD") == 0, "folders: making one that is there does nothing")
        said = await words { try await ftp.makeFolder(bucket: "", key: home + "notes.txt/inside/") }
        check(said == "notes.txt is a file.", "folders: a file in the way is said plainly")
        check(await S3SelfTest.code { try await ftp.removeDirectory("/home/mina/a") } == "NotEmpty", "folders: a folder with things in it is not removed, and the reason is known")
        server.vagueWords = true
        check(await words { try await ftp.removeDirectory("/home/mina/a") } == "The folder is not empty.", "folders: a server that only says it failed is looked into for the reason")
        server.vagueWords = false
        server.put("/home/mina/a/one.txt", text: "1")
        server.put("/home/mina/a/b/two.txt", text: "22")
        server.put("/home/mina/a/b/c/three.txt", text: "333")
        var counted = 0
        let result = try? await ftp.deleteTree(bucket: "", key: home + "a/") { counted = $0 }
        check(result?.deleted == 3 && result?.failed.isEmpty == true && counted == 3 && server.paths(under: "/home/mina/a").isEmpty, "delete: a folder goes with everything in it, counted as it goes")
        server.put("/home/mina/gone.txt", text: "x")
        let single = try? await ftp.deleteTree(bucket: "", key: home + "gone.txt", progress: nil)
        check(single?.deleted == 1 && server.item("/home/mina/gone.txt") == nil, "delete: one file")
        check(await words { _ = try await ftp.deleteTree(bucket: "", key: "/", progress: nil) } == "The top folder can't be deleted." && server.item("/home/mina") != nil, "delete: the top folder is never deleted")
        server.put("/home/mina/x1.txt", text: "x")
        server.put("/home/mina/dir1/inside.txt", text: "y")
        let failed = try? await ftp.deleteMany(bucket: "", keys: [home + "x1.txt", home + "nope.txt", home + "dir1/"])
        check(failed?.count == 1 && failed?.first?.key == home + "nope.txt" && failed?.first?.error.plain == "Not found." && server.item("/home/mina/x1.txt") == nil && server.item("/home/mina/dir1") == nil, "delete: several at once; the one that is not there is reported, the rest go")
        server.clearLog()
        said = await words { try await ftp.makeFolder(bucket: "", key: home + "two\r\nDELE notes.txt/") }
        check(said == "That name can't be used." && !server.log.contains { $0.contains("two") || $0.contains("DELE") } && server.item("/home/mina/notes.txt") != nil, "folders: a name with a line break in it never reaches the server")
    }

    // MARK: Copying and renaming

    private static func copies(_ server: FakeFTP) async {
        let ftp = client(server)
        let notes = server.data("/home/mina/notes.txt")
        server.makeFolder("/home/mina/copies")
        var copied = try? await ftp.copyTree(from: path(home + "notes.txt"), to: path(home + "copies/notes copy.txt"), progress: nil)
        check(copied == [home + "notes.txt"] && server.data("/home/mina/copies/notes copy.txt") == notes && server.data("/home/mina/notes.txt") == notes && spares(server).isEmpty, "copy: a file is copied through this Mac; the original stays, nothing half-made is left")
        server.makeFolder("/home/mina/photos/hollow")
        server.put("/home/mina/photos/deep/two.jpg", SelfTest.bytes(90_000, seed: 4))
        copied = try? await ftp.copyTree(from: path(home + "photos/"), to: path(home + "photos copy/"), progress: nil)
        check(copied?.count == 3 && server.data("/home/mina/photos copy/one.jpg") == server.data("/home/mina/photos/one.jpg") && server.data("/home/mina/photos copy/deep/two.jpg")?.count == 90_000 && server.item("/home/mina/photos copy/hollow")?.isFolder == true, "copy: a folder is copied with its levels and its empty folder")
        check(await words { _ = try await ftp.copyTree(from: path(home + "photos/"), to: path(home + "photos/inside/"), progress: nil) } == "A folder can't go inside itself.", "copy: a folder can't be copied into itself")

        server.clearLog()
        var said = await words { try await ftp.moveTree(from: path(home + "copies/notes copy.txt"), to: path(home + "copies/renamed.txt"), progress: nil) }
        check(said == "ok" && server.data("/home/mina/copies/renamed.txt") == notes && server.item("/home/mina/copies/notes copy.txt") == nil && server.log == ["RNFR /home/mina/copies/notes copy.txt", "RNTO /home/mina/copies/renamed.txt"], "rename: a file gets its new name")
        server.put("/home/mina/copies/in the way.txt", text: "old words")
        said = await words { try await ftp.moveTree(from: path(home + "copies/renamed.txt"), to: path(home + "copies/in the way.txt"), progress: nil) }
        check(said == "ok" && server.data("/home/mina/copies/in the way.txt") == notes && server.item("/home/mina/copies/renamed.txt") == nil, "rename: onto a file that is there, on a server that replaces")
        server.refusesReplace = true
        server.put("/home/mina/copies/fresh.txt", text: "new words")
        server.clearLog()
        said = await words { try await ftp.moveTree(from: path(home + "copies/fresh.txt"), to: path(home + "copies/in the way.txt"), progress: nil) }
        check(said == "ok" && server.data("/home/mina/copies/in the way.txt") == Data("new words".utf8) && server.item("/home/mina/copies/fresh.txt") == nil, "rename: onto a file that is there, on a server that will not replace")
        check(server.heard("RNTO") == 2 && server.heard("DELE /home/mina/copies/in the way.txt") == 1, "rename: the file in the way was removed first, then the rename made again")
        said = await words { try await ftp.moveTree(from: path(home + "copies/in the way.txt"), to: path(home + "photos"), progress: nil) }
        check(said.contains("File exists") && server.item("/home/mina/photos")?.isFolder == true && server.data("/home/mina/copies/in the way.txt") != nil, "rename: a folder in the way is never removed; the server's refusal is passed on (\(said))")
        server.refusesReplace = false
        said = await words { try await ftp.moveTree(from: path(home + "photos copy/"), to: path(home + "copies/moved photos/"), progress: nil) }
        check(said == "ok" && server.data("/home/mina/copies/moved photos/deep/two.jpg")?.count == 90_000 && server.paths(under: "/home/mina/photos copy").isEmpty, "rename: a folder moves with everything in it")
        check(await words { try await ftp.moveTree(from: path(home + "photos/"), to: path(home + "photos/deeper/"), progress: nil) } == "A folder can't go inside itself.", "rename: a folder can't be moved into itself")
        check(await words { try await ftp.moveTree(from: path(home + "nothing.txt"), to: path(home + "something.txt"), progress: nil) } == "Not found.", "rename: what is not there is not found")
    }

    // MARK: Files up and down

    private static func send(_ ftp: FTPClient, _ data: Data, named name: String, to key: String) async -> (said: String, job: FileJob, meter: ByteMeter) {
        let job = FileJob(local: file("up/" + name, data), bucket: "", key: key, size: Int64(data.count))
        let meter = ByteMeter()
        let said = await words { try await ftp.upload(job, meter: meter) }
        return (said, job, meter)
    }

    private static func files(_ server: FakeFTP) async {
        let ftp = client(server)
        let small = SelfTest.bytes(40_000, seed: 5)
        server.clearLog()
        var sent = await send(ftp, small, named: "small.bin", to: home + "up/small.bin")
        check(sent.said == "ok" && server.data("/home/mina/up/small.bin") == small && sent.job.finished && sent.meter.value == 40_000, "upload: a small file arrives whole, every byte counted")
        check(server.heard("STOR /home/mina/up/small.bin.dotbucket-part") == 2 && server.heard("MKD /home/mina/up") == 1 && server.heard("RNTO /home/mina/up/small.bin") == 1 && spares(server).isEmpty, "upload: it goes up under a spare name and takes its own at the end; a folder that was missing is made on the way")
        let other = SelfTest.bytes(30_000, seed: 6)
        sent = await send(ftp, other, named: "small.bin", to: home + "up/small.bin")
        check(sent.said == "ok" && server.data("/home/mina/up/small.bin") == other, "upload: sending again replaces the file")
        sent = await send(ftp, Data(), named: "empty.txt", to: home + "up/empty.txt")
        check(sent.said == "ok" && server.data("/home/mina/up/empty.txt")?.isEmpty == true, "upload: an empty file arrives as an empty file")
        let odd = "-odd name caf\u{e9} \u{1F4F7}.bin"
        sent = await send(ftp, small, named: "odd.bin", to: home + "up/" + odd)
        check(sent.said == "ok" && server.data("/home/mina/up/" + odd) == small, "upload: a name with a dash in front, spaces, an accent and a picture")
        let folderJob = FileJob(local: root, bucket: "", key: home + "up/made/empty/", size: 0, isFolder: true)
        var said = await words { try await ftp.upload(folderJob, meter: ByteMeter()) }
        check(said == "ok" && server.item("/home/mina/up/made/empty")?.isFolder == true && folderJob.finished, "upload: an empty folder is made")
        let large = SelfTest.bytes(5 << 20, seed: 7)
        sent = await send(ftp, large, named: "large.bin", to: home + "up/large.bin")
        check(sent.said == "ok" && server.data("/home/mina/up/large.bin") == large && sent.meter.value == Int64(large.count), "upload: five megabytes arrive whole")

        let down = root.appendingPathComponent("down", isDirectory: true)
        let notes = down.appendingPathComponent("notes.txt")
        var job = FileJob(local: notes, bucket: "", key: home + "notes.txt", size: 11, modified: recent)
        var meter = ByteMeter()
        said = await words { try await ftp.download(job, meter: meter) }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: notes.path)[.modificationDate]) as? Date
        check(said == "ok" && (try? Data(contentsOf: notes)) == Data("some notes\n".utf8) && stamp == recent && meter.value == 11 && job.landed == notes, "download: a small file comes down whole, dated as on the server")
        check(!FileManager.default.fileExists(atPath: job.partial.path), "download: no half-written file is left")
        job = FileJob(local: notes, bucket: "", key: home + "notes.txt", size: 11)
        said = await words { try await ftp.download(job, meter: ByteMeter()) }
        check(said == "ok" && job.landed?.lastPathComponent == "notes 2.txt" && (try? Data(contentsOf: notes)) == Data("some notes\n".utf8), "download: never over a file that is there")
        job = FileJob(local: down.appendingPathComponent("large.bin"), bucket: "", key: home + "up/large.bin", size: Int64(large.count))
        meter = ByteMeter()
        said = await words { try await ftp.download(job, meter: meter) }
        check(said == "ok" && (try? Data(contentsOf: down.appendingPathComponent("large.bin"))) == large && meter.value == Int64(large.count), "download: five megabytes come down whole")
        job = FileJob(local: down.appendingPathComponent("odd.bin"), bucket: "", key: home + "up/" + odd, size: 40_000)
        said = await words { try await ftp.download(job, meter: ByteMeter()) }
        check(said == "ok" && (try? Data(contentsOf: down.appendingPathComponent("odd.bin"))) == small, "download: the file with the odd name")
        let link = (try? await ftp.page(bucket: "", prefix: home))?.objects.first { $0.key == home + "notes-link" }
        job = FileJob(local: down.appendingPathComponent("linked.txt"), bucket: "", key: home + "notes-link", size: link?.size ?? 0)
        meter = ByteMeter()
        said = await words { try await ftp.download(job, meter: meter) }
        check(said == "ok" && link?.size == 11 && meter.value == 11 && (try? Data(contentsOf: down.appendingPathComponent("linked.txt"))) == Data("some notes\n".utf8), "download: a link to a file is listed with the size of the file it leads to, and brings that file")
        job = FileJob(local: down.appendingPathComponent("nothing.txt"), bucket: "", key: home + "nothing.txt", size: 5)
        said = await words { try await ftp.download(job, meter: ByteMeter()) }
        check(said == "Not found." && !FileManager.default.fileExists(atPath: down.appendingPathComponent("nothing.txt").path), "download: a file that is not there is not found")
    }

    // MARK: Stopping and going on

    private static func stopping(_ server: FakeFTP) async {
        let big = SelfTest.bytes(8 << 20, seed: 8)
        let size = Int64(big.count)
        let local = file("up/big.bin", big)

        // An upload stopped in the middle, then run again: by REST and STOR, and by APPE.
        for way in ["REST", "APPE"] {
            server.noRestStream = way == "APPE"
            let ftp = client(server)
            let spare = "/home/mina/stop/\(way).bin" + FileServerNames.part
            server.makeFolder("/home/mina/stop")
            server.bytesPerSecond = 4 << 20
            let job = FileJob(local: local, bucket: "", key: home + "stop/\(way).bin", size: size)
            let meter = ByteMeter()
            let task = Task { try await ftp.upload(job, meter: meter) }
            let reached = await wait { (server.data(spare)?.count ?? 0) > 1 << 20 }
            let stopped = ProcessInfo.processInfo.systemUptime
            task.cancel()
            let ended = await S3SelfTest.code { try await task.value }
            let took = ProcessInfo.processInfo.systemUptime - stopped
            let kept = server.data(spare) ?? Data()
            check(reached && ended == "cancelled" && took < 2, "stop (\(way)): an upload stopped in the middle ends at once (\(String(format: "%.2f", took)) s)")
            check(kept.count > 1 << 20 && kept.count < big.count && kept == big.prefix(kept.count) && server.item("/home/mina/stop/\(way).bin") == nil && !job.finished, "stop (\(way)): what was sent stays on the server under the spare name (\(kept.count) bytes)")
            server.bytesPerSecond = nil
            server.clearLog()
            let said = await words { try await ftp.upload(job, meter: meter) }
            check(said == "ok" && server.data("/home/mina/stop/\(way).bin") == big && spares(server).isEmpty && meter.value == size && job.finished, "stop (\(way)): run again, it arrives whole and every byte is counted once")
            if way == "REST" {
                check(server.log.contains("REST \(kept.count)") && server.heard("STOR " + spare) == 1 && server.heard("APPE") == 0, "stop (REST): it went on from where the server had got to, with REST and STOR")
            } else {
                check(server.heard("APPE " + spare) == 1 && server.heard("REST") == 0 && server.heard("STOR") == 0, "stop (APPE): a server that cannot start in the middle is sent the rest with APPE")
            }
        }
        server.noRestStream = false

        // An upload given up for good.
        let ftp = client(server)
        server.bytesPerSecond = 4 << 20
        var job = FileJob(local: local, bucket: "", key: home + "stop/given up.bin", size: size)
        var meter = ByteMeter()
        var task = Task { try await ftp.upload(job, meter: meter) }
        var reached = await wait { (server.data("/home/mina/stop/given up.bin" + FileServerNames.part)?.count ?? 0) > 500_000 }
        task.cancel()
        _ = await S3SelfTest.code { try await task.value }
        let left = spares(server)
        await ftp.abandon(job)
        check(reached && left == ["/home/mina/stop/given up.bin" + FileServerNames.part] && spares(server).isEmpty && server.item("/home/mina/stop/given up.bin") == nil, "stop: an upload given up for good leaves nothing on the server")

        // A download stopped in the middle, then run again.
        for way in ["REST", "whole"] {
            server.noRestStream = way == "whole"
            let ftp = client(server)
            server.put("/home/mina/stop/down.bin", big)
            server.bytesPerSecond = 4 << 20
            let target = root.appendingPathComponent("down/\(way) big.bin")
            job = FileJob(local: target, bucket: "", key: home + "stop/down.bin", size: size)
            meter = ByteMeter()
            task = Task { [job, meter] in try await ftp.download(job, meter: meter) }
            reached = await wait { job.moved > 1 << 20 }
            let stopped = ProcessInfo.processInfo.systemUptime
            task.cancel()
            let ended = await S3SelfTest.code { try await task.value }
            let took = ProcessInfo.processInfo.systemUptime - stopped
            let kept = (try? Data(contentsOf: job.partial)) ?? Data()
            check(reached && ended == "cancelled" && took < 2 && Int64(kept.count) == job.moved && kept.count < big.count && kept == big.prefix(kept.count) && !FileManager.default.fileExists(atPath: target.path), "stop (\(way)): a download stopped in the middle keeps what it has in a half-written file (\(kept.count) bytes)")
            server.bytesPerSecond = nil
            server.clearLog()
            let said = await words { [job, meter] in try await ftp.download(job, meter: meter) }
            check(said == "ok" && (try? Data(contentsOf: target)) == big && meter.value == size && !FileManager.default.fileExists(atPath: job.partial.path), "stop (\(way)): run again, the file is whole and the count ends exactly at its size (\(meter.value))")
            if way == "REST" {
                check(server.log.contains("REST \(kept.count)") && server.heard("RETR") == 1, "stop (REST): only the rest was fetched")
            } else {
                check(server.heard("REST") == 1 && server.heard("RETR") == 1, "stop (whole): a server that cannot start in the middle sends it all, and what was already here is let by")
            }
        }
        server.noRestStream = false
    }

    // MARK: Connections

    private static func six(_ ftp: FTPClient, _ server: FakeFTP, into folder: String) async -> (state: Transfer.State, whole: Bool, listed: Bool) {
        var items: [(url: URL, name: String)] = []
        var datas: [Data] = []
        for index in 0..<6 {
            datas.append(SelfTest.bytes(400_000, seed: UInt64(20 + index)))
            items.append((file("six/file-\(index).bin", datas[index]), "file-\(index).bin"))
        }
        server.bytesPerSecond = 1 << 20
        let transfer = Transfer.upload(items, to: path(home + folder + "/"), client: ftp)
        TransferManager.shared.add(transfer)
        // A listing asked for while all six are on their way waits its turn and comes back.
        let listed = await words { _ = try await ftp.page(bucket: "", prefix: home) } == "ok"
        await wait(40) { transfer.state.isOver }
        await transfer.settle()
        server.bytesPerSecond = nil
        let whole = (0..<6).allSatisfy { server.data("/home/mina/\(folder)/file-\($0).bin") == datas[$0] }
        return (transfer.state, whole, listed)
    }

    private static func connections(_ server: FakeFTP) async {
        check(await quiet(server) && server.heard("QUIT") >= 1, "connections: letting go says goodbye on every connection and closes it")

        // Six files at once.
        server.resetCounts()
        var ftp = client(server)
        var result = await six(ftp, server, into: "six")
        check(result.state == .done && result.whole && result.listed, "six at once: all six files arrive whole, and a listing gets its turn meanwhile (\(result.state) \(result.whole) \(result.listed))")
        check(server.mostConnections == FTPClient.most && server.signIns == FTPClient.most, "six at once: over four connections and never more (\(server.mostConnections))")
        await quiet(server)

        // A server that lets two in.
        server.resetCounts()
        server.maxConnections = 2
        ftp = client(server)
        result = await six(ftp, server, into: "six capped")
        check(result.state == .done && result.whole && result.listed, "capped: against a server that takes two connections, all six files still arrive whole")
        check(server.mostConnections == 2 && server.turnedAway >= 1 && server.turnedAway <= 2, "capped: after being turned away it settles for the two it has (\(server.turnedAway) turned away)")
        server.clearLog()
        server.resetCounts()
        result = await six(ftp, server, into: "six capped again")
        check(result.state == .done && result.whole && server.turnedAway == 0 && server.heard("USER") == 0, "capped: the next six go over the same two connections without asking for more")
        await quiet(server)
        server.resetCounts()
        server.fullSays530 = true
        ftp = client(server)
        result = await six(ftp, server, into: "six capped 530")
        check(result.state == .done && result.whole && server.turnedAway >= 1, "capped: a server that turns the extra ones away after their password is not taken for a wrong password")
        server.maxConnections = nil
        server.fullSays530 = false
        await quiet(server)

        // Connections that died while nobody was using them.
        ftp = client(server)
        var page = try? await ftp.page(bucket: "", prefix: home)
        server.resetCounts()
        server.hangUp()
        await wait { server.connections == 0 }
        page = try? await ftp.page(bucket: "", prefix: home)
        check(page?.objects.isEmpty == false && server.signIns == 1, "dead line: a connection the server closed while idle is replaced without a word")
        server.hangUp(saying421: true)
        await wait { server.connections == 0 }
        page = try? await ftp.page(bucket: "", prefix: home)
        check(page?.objects.isEmpty == false && server.signIns == 2, "dead line: the same when the server says 421 before it hangs up")
        server.clearLog()
        server.faults = [FakeFTP.Fault(command: "EPSV", code: 0)]
        page = try? await ftp.page(bucket: "", prefix: home)
        check(page?.objects.isEmpty == false && server.heard("EPSV") == 2 && server.heard("MLSD") == 1 && server.signIns == 3, "dead line: one that dies at the very moment it is used is replaced and the command made once more")
        server.clearLog()
        server.faults = [FakeFTP.Fault(command: "EPSV", code: 421, message: "Timeout.")]
        page = try? await ftp.page(bucket: "", prefix: home)
        check(page?.objects.isEmpty == false && server.heard("EPSV") == 2 && server.heard("MLSD") == 1 && server.signIns == 4, "dead line: the same for a 421 in answer to the first command")
        server.faults = [FakeFTP.Fault(command: "EPSV", code: 0, times: 2)]
        check(await words { _ = try await ftp.page(bucket: "", prefix: home) } == "The connection dropped. Try again.", "dead line: when the new connection dies too, it is said plainly")
        check(await words { _ = try await ftp.page(bucket: "", prefix: home) } == "ok", "dead line: and the next try works")
        await quiet(server)

        // Connections nobody uses are closed.
        let brief = client(server)
        brief.idleSeconds = 0.2
        server.clearLog()
        _ = try? await brief.page(bucket: "", prefix: home)
        let closed = await wait(5) { server.connections == 0 }
        check(closed && server.heard("QUIT") == 1, "idle: a connection nobody uses is closed with a goodbye")
        check(await words { _ = try await brief.page(bucket: "", prefix: home) } == "ok" && server.heard("USER") == 2, "idle: the next call opens a new one")

        // A server without EPSV.
        server.noEPSV = true
        let passive = client(server)
        server.clearLog()
        _ = try? await passive.page(bucket: "", prefix: home)
        page = try? await passive.page(bucket: "", prefix: home)
        check(page?.objects.isEmpty == false && server.heard("EPSV") == 1 && server.heard("PASV") == 2, "passive: EPSV refused, PASV is used, and EPSV is not tried again")
        server.passiveAddress = "10.9.8.7"
        let inside = client(server)
        page = try? await inside.page(bucket: "", prefix: home)
        check(page?.objects.isEmpty == false, "passive: an address from inside the server's own network is not followed; the server's known address is used")
        server.passiveAddress = nil
        server.noEPSV = false
        await quiet(server)
    }

    // MARK: Refusals

    private static func refusals(_ server: FakeFTP) async {
        let ftp = client(server)
        let data = SelfTest.bytes(600_000, seed: 9)
        server.faults = [FakeFTP.Fault(command: "STOR", code: 550, message: "Permission denied.")]
        var sent = await send(ftp, data, named: "refused.bin", to: home + "up/refused.bin")
        check(sent.said == "Access denied." && server.item("/home/mina/up/refused.bin") == nil, "refused: an upload that is not allowed says so")
        sent = await send(ftp, data, named: "refused.bin", to: home + "up/refused.bin")
        check(sent.said == "ok" && server.data("/home/mina/up/refused.bin") == data, "refused: and can be tried again")
        server.faults = [FakeFTP.Fault(command: "STOR", code: 552, message: "Requested file action aborted. Exceeded storage allocation.")]
        sent = await send(ftp, data, named: "full.bin", to: home + "up/full.bin")
        check(sent.said == "The server is full.", "refused: a full server is said plainly")
        server.cut = FakeFTP.Cut(after: 100_000, code: 552, message: "Disk full.")
        sent = await send(ftp, data, named: "full.bin", to: home + "up/full.bin")
        check(sent.said == "The server is full." && server.item("/home/mina/up/full.bin") == nil, "refused: a server that fills up in the middle of a file says the same")
        server.faults = [FakeFTP.Fault(command: "MKD", code: 451, message: "Requested action aborted: local error in processing")]
        check(await words { try await ftp.makeFolder(bucket: "", key: home + "never/") } == "Requested action aborted: local error in processing.", "refused: anything else is passed on in the server's own words")
        server.put("/home/mina/up/a.txt", text: "a")
        server.faults = [FakeFTP.Fault(command: "RNTO", code: 421, message: "Service not available.")]
        check(await words { try await ftp.moveTree(from: path(home + "up/a.txt"), to: path(home + "up/b.txt"), progress: nil) } == "The connection dropped. Try again.", "refused: a server that hangs up in the middle of something is not asked twice")
        check(await words { try await ftp.moveTree(from: path(home + "up/a.txt"), to: path(home + "up/b.txt"), progress: nil) } == "ok" && server.item("/home/mina/up/b.txt") != nil, "refused: the next call gets a new connection")

        // A download cut short, then picked up.
        let target = root.appendingPathComponent("down/cut.bin")
        let job = FileJob(local: target, bucket: "", key: home + "up/refused.bin", size: Int64(data.count))
        let meter = ByteMeter()
        server.cut = FakeFTP.Cut(after: 200_000)
        var said = await words { try await ftp.download(job, meter: meter) }
        let kept = (try? Data(contentsOf: job.partial))?.count ?? 0
        check(said == "The connection dropped. Try again." && kept == 200_000 && meter.value == 200_000, "cut short: a download the server breaks off fails, and keeps what came")
        server.clearLog()
        said = await words { try await ftp.download(job, meter: meter) }
        check(said == "ok" && (try? Data(contentsOf: target)) == data && meter.value == Int64(data.count) && server.log.contains("REST 200000"), "cut short: tried again, it goes on from there")

        // Answers that never come.
        let brief = client(server)
        brief.commandTimeout = 0.4
        brief.dataTimeout = 0.4
        _ = try? await brief.start()
        server.faults = [FakeFTP.Fault(command: "MLST", code: -1)]
        var began = ProcessInfo.processInfo.systemUptime
        said = await words { _ = try await brief.head(bucket: "", key: home + "notes.txt") }
        var took = ProcessInfo.processInfo.systemUptime - began
        check(said == "The connection dropped. Try again." && took > 0.3 && took < 3, "stalled: an answer that never comes is given up on in time (\(String(format: "%.2f", took)) s)")
        server.cut = FakeFTP.Cut(after: 50_000, stalls: true)
        let stuck = FileJob(local: root.appendingPathComponent("down/stuck.bin"), bucket: "", key: home + "up/refused.bin", size: Int64(data.count))
        began = ProcessInfo.processInfo.systemUptime
        said = await words { try await brief.download(stuck, meter: ByteMeter()) }
        took = ProcessInfo.processInfo.systemUptime - began
        check(said == "The connection dropped. Try again." && took > 0.3 && took < 4 && stuck.moved == 50_000, "stalled: bytes that stop coming are given up on in time (\(String(format: "%.2f", took)) s)")
        check((try? await brief.exists(bucket: "", key: home + "notes.txt")) == true, "stalled: the client is fine afterwards")
        await quiet(server)
    }

    // MARK: A window on a saved connection

    private static func window(_ server: FakeFTP) async {
        let store = ConnectionStore.shared
        var connection = Connection()
        connection.name = "Made-up FTP"
        connection.service = .ftp
        connection.accessKey = server.user
        connection.server = "127.0.0.1:\(server.port)"
        check(connection.problem(secret: server.password) == nil && connection.hostWords == "mina@127.0.0.1:\(server.port)", "window: an FTP connection needs a server, a name and a password")
        try? store.save(connection, secret: Secret(secretKey: server.password, sessionToken: nil))
        let made = store.client(for: connection.id)
        check(made is FTPClient && made?.traits.scheme == "ftp" && (made as? FTPClient)?.login.user == server.user, "window: a saved FTP connection gets an FTP client, signed in with its own name")
        var secure = connection
        secure.id = UUID().uuidString
        secure.service = .ftps
        check((Stores.make(secure, secret: Secret(secretKey: "x", sessionToken: nil)) as? FTPClient)?.login.secure == true, "window: FTP with TLS gets a client that asks for TLS")

        let model = BrowserModel()
        model.ask = { _ in 0 }
        model.open(store.connection(connection.id) ?? connection)
        await wait { model.phase == .loaded && model.location.prefix == home }
        await model.settled()
        let listed = model.shown.map(\.name)
        check(model.location == Location(bucket: "", prefix: home) && model.isFlat, "window: it opens in the home folder the server names")
        check(listed.contains("photos") && listed.contains("notes.txt") && model.shown.first { $0.name == "photos" }?.kind == .folder && model.shown.first { $0.name == "notes.txt" }?.size == 11, "window: the folder is listed, folders and files told apart (\(listed.count) items)")
        check(model.locationText == "ftp://127.0.0.1:\(server.port)/home/mina/", "window: the path is written as an ftp address")
        // The editor's Save: sent over the file itself, which keeps its permissions and owner.
        server.put("/home/mina/run.sh", Data("echo one\n".utf8), mode: 0o755)
        model.reload(quiet: true)
        await wait { model.shown.contains { $0.name == "run.sh" } }
        if let entry = model.shown.first(where: { $0.name == "run.sh" }), let was = try? await model.details(entry) {
            let edited = Data("echo one\necho two\n".utf8)
            let saved = try? await model.save(edited, to: entry, since: was)
            check(server.data("/home/mina/run.sh") == edited && server.item("/home/mina/run.sh")?.mode == 0o755 && saved?.entry.size == Int64(edited.count) && server.item("/home/mina/run.sh.dotbucket-part") == nil, "window: Save writes the edited text over the file, which keeps its permissions")
            server.put("/home/mina/run.sh", Data("changed by someone else\n".utf8), mode: 0o755)
            var refused = false
            do { _ = try await model.save(Data("mine".utf8), to: saved?.entry ?? entry, since: saved?.info) } catch { refused = error is ChangedOnServer }
            check(refused && server.data("/home/mina/run.sh") == Data("changed by someone else\n".utf8), "window: Save leaves alone a file that changed on the server meanwhile")
        } else {
            check(false, "window: the script is listed")
        }
        let done = await model.makeFolder(named: "from the window")
        await wait { model.shown.contains { $0.name == "from the window" } }
        check(done && server.item("/home/mina/from the window")?.isFolder == true && model.shown.contains { $0.name == "from the window" && $0.kind == .folder }, "window: New Folder makes the folder and lists it")
        let taken = await model.makeFolder(named: "photos")
        check(!taken && model.notice?.text == "That name is taken.", "window: a name that is taken is not made twice")
        if let entry = model.shown.first(where: { $0.name == "from the window" }) {
            let renamed = await model.rename(entry, to: "renamed in the window")
            await wait { model.shown.contains { $0.name == "renamed in the window" } }
            check(renamed && server.item("/home/mina/renamed in the window")?.isFolder == true && server.item("/home/mina/from the window") == nil, "window: Rename gives it the new name on the server")
        }
        server.put("/home/mina/renamed in the window/inside.txt", text: "inside")
        if let entry = model.shown.first(where: { $0.name == "renamed in the window" }) {
            let deleted = await model.delete([entry])
            await wait { !model.shown.contains { $0.name == "renamed in the window" } }
            check(deleted && server.paths(under: "/home/mina/renamed in the window").isEmpty && model.notice?.bad == false, "window: Delete removes the folder and what is in it")
        }
        await model.goTo("/home/mina/photos/one.jpg")
        await wait { model.phase == .loaded && model.location.prefix == home + "photos/" }
        check(model.location.prefix == home + "photos/" && model.selectWhenListed == [home + "photos/one.jpg"] || model.shown.contains { $0.name == "one.jpg" }, "window: Go to a file opens its folder")
        // The whole window on a file server: nothing in it speaks of classes, types or links to share.
        let browser = BrowserWindowController()
        browser.show()
        browser.open(store.connection(connection.id) ?? connection)
        await wait { browser.model.phase == .loaded && browser.model.shown.contains { $0.name == "run.sh" } }
        await browser.model.settled()
        if !browser.showsDetails { browser.toggleDetails() }
        browser.files.select([home + "run.sh"])
        try? await Task.sleep(nanoseconds: 30_000_000)
        await browser.details.loaded()
        let names = browser.details.lines.map(\.name)
        let offered = browser.contextMenu()?.items.map(\.title) ?? []
        check(names.contains("Permissions") && !names.contains("Class") && !names.contains("Type") && !names.contains("ETag"), "window: the details of a file say its permissions, and nothing of classes or types")
        check(offered.contains("Download") && !offered.contains("Share Link…") && !offered.contains("Copy URL"), "window: the menu of a file offers no link to share and no web address")
        browser.model.close()
        browser.window?.close()
        server.clearLog()
        model.close()
        store.remove(connection.id)
        let closed = await wait { server.connections == 0 }
        check(closed && server.heard("QUIT") >= 1 && store.connections.isEmpty, "window: removing the connection says goodbye to the server")
    }
}
