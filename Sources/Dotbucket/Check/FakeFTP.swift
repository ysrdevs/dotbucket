import Foundation

/// A small FTP server that runs inside the app and listens on this Mac only. The checks talk to it through the
/// same client and sockets as a real server, so nothing needs an account anywhere.
///
/// It keeps a made-up tree of folders and files in memory, serves several connections at once, lists in every
/// style a server might (MLSD, Unix LIST, Windows LIST), takes files whole, from a place in the middle or added
/// on, and can be told to misbehave: lack a command, refuse, stall, hang up, cut a transfer short, or let only
/// so many in. Every command it hears is written down for the checks to read. It speaks no TLS.
@dynamicMemberLookup
final class FakeFTP: @unchecked Sendable {
    /// A file, a folder or a link in the made-up tree.
    struct Item {
        var isFolder = false
        var data = Data()
        var modified = Date()
        var mode: UInt32 = 0o644
        var owner = "mina"
        /// Where a link leads; empty for anything else.
        var link = ""
    }

    /// A way to misbehave: the next `times` commands that match are answered with `code` and `message`.
    /// Code 0 hangs up without an answer; a code below 0 gives no answer at all and stays on the line.
    struct Fault {
        var command: String?
        var contains: String?
        var code: Int
        var message = "The check asked for this."
        var times = 1
    }

    /// The next file moved stops after `after` bytes: the data line is closed and `code` said, or with
    /// `stalls` the line stays open and nothing more moves.
    struct Cut {
        var after: Int
        var stalls = false
        var code = 426
        var message = "Connection closed; transfer aborted."
    }

    /// The switches. Each can be set and read straight on the server: `server.noMLSD = true`.
    struct Settings {
        /// Anyone may sign in as anonymous, with any password.
        var allowsAnonymous = false
        /// No MLSD or MLST: listings are LIST, and one item is asked about with SIZE, MDTM and CWD.
        var noMLSD = false
        /// LIST in the style of a Windows server.
        var dosListing = false
        var noEPSV = false
        /// No starting in the middle of a file: REST is refused, and FEAT does not offer it.
        var noRestStream = false
        /// No SIZE or MDTM.
        var noSize = false
        /// LIST does not know -a.
        var noListOptions = false
        /// This many connections at once and no more: the next is told 421 and hung up on.
        var maxConnections: Int?
        /// The one too many is told so with 530 after its password instead, as ProFTPD does.
        var fullSays530 = false
        /// RNTO will not put a file where one already is.
        var refusesReplace = false
        /// Refusals that do not say why, as vsftpd words them.
        var vagueWords = false
        /// The address PASV gives out. A server behind a router gives one that leads nowhere.
        var passiveAddress: String?
        /// Files move at this many bytes a second, both ways.
        var bytesPerSecond: Int?
        var faults: [Fault] = []
        var cut: Cut?
    }

    let user = "mina"
    let password = "made-up-password-0001"
    let home = "/home/mina"

    private let lock = NSRecursiveLock()
    private var settings = Settings()
    private var tree: [String: Item] = [:]
    private var listener: Int32 = -1
    private(set) var port = 0
    private var seen: [String] = []
    private var lines = Set<Int32>()
    private var peak = 0
    private var entered = 0
    private var refused = 0

    private final class Session {
        let fd: Int32
        var name = ""
        var signedIn = false
        /// One connection more than the server takes.
        var over = false
        var cwd = "/"
        var rest = 0
        var renameFrom: String?
        var passive: Int32 = -1
        var facts: Set<String> = ["type", "size", "modify", "perm"]
        var unread = Data()
        init(_ fd: Int32) { self.fd = fd }
    }

    init() {
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        tree["/"] = Item(isFolder: true, modified: old, mode: 0o755, owner: "root")
        tree["/home"] = Item(isFolder: true, modified: old, mode: 0o755, owner: "root")
        tree[home] = Item(isFolder: true, modified: old, mode: 0o750)
    }

    func with<T>(_ body: (FakeFTP) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(self)
    }

    subscript<T>(dynamicMember path: WritableKeyPath<Settings, T>) -> T {
        get { with { $0.settings[keyPath: path] } }
        set { with { $0.settings[keyPath: path] = newValue } }
    }

    // MARK: What is stored, for the checks to fill and look at

    /// Puts a file at a path, making the folders on the way.
    func put(_ path: String, _ data: Data = Data(), modified: Date = Date(), mode: UInt32 = 0o644, owner: String = "mina") {
        with {
            $0.makeParents(of: path, modified: modified)
            $0.tree[path] = Item(data: data, modified: modified, mode: mode, owner: owner)
        }
    }

    func put(_ path: String, text: String) { put(path, Data(text.utf8)) }

    func makeFolder(_ path: String, modified: Date = Date(), mode: UInt32 = 0o755) {
        with {
            $0.makeParents(of: path, modified: modified)
            $0.tree[path] = Item(isFolder: true, modified: modified, mode: mode)
        }
    }

    func link(_ path: String, to target: String, modified: Date = Date()) {
        with {
            $0.makeParents(of: path, modified: modified)
            $0.tree[path] = Item(modified: modified, mode: 0o777, link: target)
        }
    }

    private func makeParents(of path: String, modified: Date) {
        var folder = ""
        for part in path.split(separator: "/").dropLast() {
            folder += "/" + part
            if tree[folder] == nil { tree[folder] = Item(isFolder: true, modified: modified, mode: 0o755) }
        }
    }

    func item(_ path: String) -> Item? { with { $0.tree[path] } }
    func data(_ path: String) -> Data? { with { $0.tree[path].flatMap { $0.isFolder ? nil : $0.data } } }
    /// Every path at or under a folder, in order.
    func paths(under folder: String) -> [String] {
        with { $0.tree.keys.filter { $0 == folder || $0.hasPrefix(folder == "/" ? "/" : folder + "/") }.sorted() }
    }

    /// Every command heard, in order. A password is not written down.
    var log: [String] { with { $0.seen } }
    func clearLog() { with { $0.seen = [] } }
    /// How many commands heard start with this.
    func heard(_ start: String) -> Int { log.filter { $0.hasPrefix(start) }.count }

    /// Connections open now, the most there ever were at once, how many signed in, how many were turned away.
    var connections: Int { with { $0.lines.filter { FakeFTP.alive($0) }.count } }
    var mostConnections: Int { with { $0.peak } }
    var signIns: Int { with { $0.entered } }
    var turnedAway: Int { with { $0.refused } }
    func resetCounts() { with { $0.peak = 0; $0.entered = 0; $0.refused = 0 } }

    /// Hangs up on everyone, as a server does on connections that sat idle too long. Some say 421 first.
    func hangUp(saying421: Bool = false) {
        with {
            for fd in $0.lines {
                if saying421 { FakeFTP.say(fd, "421 Timeout.") }
                shutdown(fd, SHUT_RDWR)
            }
        }
    }

    // MARK: The listener

    /// Starts listening on a free port of 127.0.0.1. Nothing outside this Mac can reach it.
    func start() throws {
        guard let made = Self.listen(backlog: 128) else { throw LocalError("no port") }
        listener = made.fd
        port = made.port
        let fd = made.fd
        let thread = Thread { [weak self] in
            while true {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 { break }
                var yes: Int32 = 1
                // A caller that hangs up mid-answer must not take the app down with a signal.
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                guard let self else {
                    close(client)
                    break
                }
                let session = Session(client)
                let welcome: Bool = self.with { server in
                    // Connections whose other end has gone are not counted, even if their thread has yet to notice.
                    let open = server.lines.filter { FakeFTP.alive($0) }.count
                    if let most = server.settings.maxConnections, open >= most {
                        server.refused += 1
                        if !server.settings.fullSays530 { return false }
                        session.over = true
                        return true
                    }
                    server.lines.insert(client)
                    server.peak = max(server.peak, open + 1)
                    return true
                }
                guard welcome else {
                    Self.say(client, "421 Too many connections.")
                    close(client)
                    continue
                }
                let worker = Thread { self.serve(session) }
                worker.stackSize = 1 << 20
                worker.start()
            }
        }
        thread.name = "fake-ftp"
        thread.start()
    }

    func stop() {
        if listener >= 0 { close(listener); listener = -1 }
        hangUp()
    }

    /// A socket listening on a free port of 127.0.0.1.
    static func listen(backlog: Int32, small: Bool = false) -> (fd: Int32, port: Int)? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        if small {
            // Little room for bytes on the way in, so that a throttled upload holds the sender back too.
            var room: Int32 = 64 * 1024
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, Darwin.listen(fd, backlog) == 0 else {
            close(fd)
            return nil
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return (fd, Int(UInt16(bigEndian: actual.sin_port)))
    }

    /// False once the other end has hung up.
    private static func alive(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) != 0
    }

    private static func say(_ fd: Int32, _ text: String) {
        _ = write(fd, Data((text + "\r\n").utf8))
    }

    private static func write(_ fd: Int32, _ data: Data) -> Bool {
        var offset = 0
        return data.withUnsafeBytes { raw -> Bool in
            while offset < data.count {
                let n = send(fd, raw.baseAddress! + offset, data.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    private func serve(_ session: Session) {
        let fd = session.fd
        defer {
            if session.passive >= 0 { close(session.passive) }
            with { _ = $0.lines.remove(fd) }
            close(fd)
        }
        Self.say(fd, "220 FakeFTP ready.")
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            while session.unread.firstIndex(of: 10) == nil {
                let n = recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { return }
                session.unread.append(chunk, count: n)
            }
            guard let end = session.unread.firstIndex(of: 10) else { return }
            var bytes = Data(session.unread[session.unread.startIndex..<end])
            session.unread = Data(session.unread[(end + 1)...])
            if bytes.last == 13 { bytes.removeLast() }
            guard let line = String(data: bytes, encoding: .utf8) else {
                Self.say(fd, "501 Not UTF-8.")
                continue
            }
            if !answer(line, session) { return }
        }
    }

    // MARK: Commands

    private func answer(_ line: String, _ s: Session) -> Bool {
        let verb = String(line.prefix { $0 != " " }).uppercased()
        let arg = line.count > verb.count ? String(line.dropFirst(verb.count + 1)) : ""
        func say(_ text: String) { Self.say(s.fd, text) }

        // Written down, and the settings read, in one go.
        let (now, fault): (Settings, Fault?) = with { server in
            server.seen.append(verb == "PASS" ? "PASS ****" : line)
            let index = server.settings.faults.firstIndex { $0.times > 0 && ($0.command == nil || $0.command == verb) && ($0.contains == nil || line.contains($0.contains!)) }
            if let index { server.settings.faults[index].times -= 1 }
            return (server.settings, index.map { server.settings.faults[$0] })
        }
        if let fault {
            if fault.code == 0 { return false }
            if fault.code > 0 { say("\(fault.code) \(fault.message)") }
            return fault.code != 421
        }
        let rest = s.rest
        if verb != "REST" { s.rest = 0 }

        switch verb {
        case "USER":
            s.name = arg
            s.signedIn = false
            say("331 Please specify the password.")
            return true
        case "PASS":
            if s.over {
                say("530 Sorry, the maximum number of clients (\(now.maxConnections ?? 0)) from your host are already connected.")
                return false
            }
            let anonymous = ["anonymous", "ftp"].contains(s.name.lowercased())
            if (anonymous && now.allowsAnonymous) || (s.name == user && arg == password) {
                s.signedIn = true
                s.cwd = anonymous ? "/" : home
                with { $0.entered += 1 }
                say("230 Login successful.")
            } else {
                say("530 Login incorrect.")
            }
            return true
        case "QUIT":
            say("221 Goodbye.")
            return false
        case "FEAT":
            var features = ["EPSV", "MDTM", "MLST type*;size*;modify*;perm*;UNIX.mode;UNIX.owner;", "MLSD", "PASV", "REST STREAM", "SIZE", "TVFS", "UTF8"]
            if now.noEPSV { features.removeAll { $0 == "EPSV" } }
            if now.noMLSD { features.removeAll { $0.hasPrefix("MLS") } }
            if now.noRestStream { features.removeAll { $0 == "REST STREAM" } }
            if now.noSize { features.removeAll { $0 == "SIZE" || $0 == "MDTM" } }
            say("211-Features:\r\n" + features.map { " \($0)\r\n" }.joined() + "211 End")
            return true
        case "SYST":
            say("215 UNIX Type: L8")
            return true
        case "NOOP":
            say("200 NOOP ok.")
            return true
        default: break
        }
        guard s.signedIn else {
            say("530 Please login with USER and PASS.")
            return true
        }

        func absolute(_ text: String) -> String { FilePath.tidy(text.hasPrefix("/") ? text : s.cwd + "/" + text) }
        func missing(_ text: String) -> String { now.vagueWords ? "550 Failed." : "550 \(text): No such file or directory." }

        switch verb {
        case "OPTS":
            let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.first?.uppercased() == "UTF8" {
                say("200 Always in UTF8 mode.")
            } else if parts.first?.uppercased() == "MLST", !now.noMLSD {
                s.facts = Set((parts.count > 1 ? parts[1] : "").split(separator: ";").map { $0.lowercased() })
                say("200 MLST OPTS \(parts.count > 1 ? parts[1] : "")")
            } else {
                say("501 Option not understood.")
            }
        case "TYPE":
            say("200 Switching to \(arg.uppercased() == "A" ? "ASCII" : "Binary") mode.")
        case "PWD":
            say("257 \"\(s.cwd.replacingOccurrences(of: "\"", with: "\"\""))\" is the current directory")
        case "CWD", "CDUP":
            let path = with { $0.resolve(absolute(verb == "CDUP" ? ".." : arg)) }
            if item(path)?.isFolder == true {
                s.cwd = path
                say("250 Directory successfully changed.")
            } else {
                say(item(path) == nil ? missing(arg) : "550 \(arg): Not a directory.")
            }
        case "EPSV", "PASV":
            if verb == "EPSV", now.noEPSV {
                say("500 Unknown command.")
                break
            }
            if s.passive >= 0 { close(s.passive) }
            guard let made = Self.listen(backlog: 1, small: true) else {
                say("425 Can't open a port.")
                break
            }
            s.passive = made.fd
            if verb == "EPSV" {
                say("229 Entering Extended Passive Mode (|||\(made.port)|)")
            } else {
                let address = (now.passiveAddress ?? "127.0.0.1").replacingOccurrences(of: ".", with: ",")
                say("227 Entering Passive Mode (\(address),\(made.port >> 8),\(made.port & 0xFF)).")
            }
        case "MLSD", "MLST", "LIST", "NLST":
            if verb.hasPrefix("MLS"), now.noMLSD {
                say("500 Unknown command.")
                break
            }
            // What comes after LIST may start with switches.
            var words = arg.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            var all = false
            if verb == "LIST" || verb == "NLST" {
                if now.noListOptions, words.first?.hasPrefix("-") == true {
                    say("501 Options are not supported.")
                    break
                }
                while let first = words.first, first.hasPrefix("-") {
                    if first.contains("a") { all = true }
                    words.removeFirst()
                }
            }
            let named = verb.hasPrefix("MLS") ? arg : words.joined(separator: " ")
            let path = absolute(named.isEmpty ? "." : named)
            let folder = with { $0.resolve(path) }
            guard let target = item(path) else {
                say(missing(named))
                break
            }
            if verb == "MLST" {
                say("250-Listing \(path)\r\n \(Self.facts(path, target, s.facts))\r\n250 End")
                break
            }
            guard let here = item(folder), here.isFolder else {
                say("550 \(named): Not a directory.")
                break
            }
            let children = with { server in server.children(of: folder).map { ($0.keyName, server.tree[$0]!) } }
            var text: [String] = []
            switch verb {
            case "MLSD":
                text.append(Self.facts(".", here, s.facts, kind: "cdir"))
                text.append(Self.facts("..", item(FilePath.tidy(folder + "/..")) ?? here, s.facts, kind: "pdir"))
                text += children.map { Self.facts($0.0, $0.1, s.facts) }
            case "NLST":
                text = children.map(\.0)
            default:
                if now.dosListing {
                    text = children.map { Self.dosLine($0.0, $0.1) }
                } else {
                    text.append("total \(children.count)")
                    if all {
                        text.append(Self.unixLine(".", here, now: Date()))
                        text.append(Self.unixLine("..", item(FilePath.tidy(folder + "/..")) ?? here, now: Date()))
                    }
                    text += children.map { Self.unixLine($0.0, $0.1, now: Date()) }
                }
            }
            say("150 Here comes the directory listing.")
            guard let data = accept(s) else {
                say("425 Can't open data connection.")
                break
            }
            _ = Self.write(data, Data(text.map { $0 + "\r\n" }.joined().utf8))
            close(data)
            say("226 Directory send OK.")
        case "SIZE", "MDTM":
            if now.noSize {
                say("500 Unknown command.")
                break
            }
            guard let found = item(with { $0.resolve(absolute(arg)) }) else {
                say(now.vagueWords ? "550 Could not get file \(verb == "SIZE" ? "size" : "modification time")." : missing(arg))
                break
            }
            if found.isFolder {
                say("550 \(arg): not a regular file.")
            } else {
                say("213 \(verb == "SIZE" ? String(found.data.count) : Self.stamp(found.modified))")
            }
        case "MKD":
            let path = absolute(arg)
            if item(path) != nil {
                say(now.vagueWords ? "550 Create directory operation failed." : "550 \(arg): File exists.")
            } else if item(FilePath.tidy(path + "/.."))?.isFolder != true {
                say(now.vagueWords ? "550 Create directory operation failed." : missing(arg))
            } else {
                with { $0.tree[path] = Item(isFolder: true, mode: 0o755) }
                say("257 \"\(path.replacingOccurrences(of: "\"", with: "\"\""))\" created")
            }
        case "RMD":
            let path = absolute(arg)
            guard let found = item(path) else {
                say(missing(arg))
                break
            }
            if !found.isFolder {
                say("550 \(arg): Not a directory.")
            } else if !with({ $0.children(of: path).isEmpty }) {
                say(now.vagueWords ? "550 Remove directory operation failed." : "550 \(arg): Directory not empty.")
            } else {
                with { $0.tree[path] = nil }
                say("250 Remove directory operation successful.")
            }
        case "DELE":
            let path = absolute(arg)
            guard let found = item(path) else {
                say(missing(arg))
                break
            }
            if found.isFolder {
                say("550 \(arg): Is a directory.")
            } else {
                with { $0.tree[path] = nil }
                say("250 Delete operation successful.")
            }
        case "RNFR":
            let path = absolute(arg)
            if item(path) == nil {
                say(missing(arg))
            } else {
                s.renameFrom = path
                say("350 Ready for RNTO.")
            }
            return true
        case "RNTO":
            guard let from = s.renameFrom else {
                say("503 RNFR required first.")
                break
            }
            let to = absolute(arg)
            let there = item(to)
            if item(FilePath.tidy(to + "/.."))?.isFolder != true {
                say(missing(arg))
            } else if let there, there.isFolder || now.refusesReplace, to != from {
                say(now.vagueWords ? "550 Rename failed." : "553 \(arg): File exists.")
            } else {
                with { server in
                    for key in server.tree.keys.filter({ $0 == from || $0.hasPrefix(from + "/") }) {
                        server.tree[to + key.dropFirst(from.count)] = server.tree.removeValue(forKey: key)
                    }
                }
                say("250 Rename successful.")
            }
        case "REST":
            if now.noRestStream {
                say("502 REST is not implemented.")
            } else if let place = Int(arg), place >= 0 {
                s.rest = place
                say("350 Restart position accepted (\(place)).")
            } else {
                say("501 Not a number.")
            }
        case "RETR":
            guard let found = item(with { $0.resolve(absolute(arg)) }) else {
                say(missing(arg))
                break
            }
            if found.isFolder {
                say("550 \(arg): Not a regular file.")
                break
            }
            say("150 Opening BINARY mode data connection for \(arg) (\(found.data.count) bytes).")
            guard let data = accept(s) else {
                say("425 Can't open data connection.")
                break
            }
            let end = sendOut(found.data.dropFirst(min(rest, found.data.count)), to: data, s)
            close(data)
            say(end)
        case "STOR", "APPE":
            let path = absolute(arg)
            if item(FilePath.tidy(path + "/.."))?.isFolder != true {
                say(now.vagueWords ? "553 Could not create file." : missing(arg))
                break
            }
            if item(path)?.isFolder == true {
                say("550 \(arg): Is a directory.")
                break
            }
            say("150 Ok to send data.")
            guard let data = accept(s) else {
                say("425 Can't open data connection.")
                break
            }
            with { server in
                // The file is there from the first moment, and grows as bytes arrive.
                var file = server.tree[path] ?? Item()
                if verb == "STOR" { file.data = Data(file.data.prefix(rest)) }
                file.modified = Date()
                server.tree[path] = file
            }
            let end = takeIn(path, from: data, s)
            close(data)
            say(end)
        case "ABOR":
            say("226 Nothing to stop.")
        default:
            say("500 Unknown command.")
        }
        s.renameFrom = nil
        return true
    }

    // MARK: The tree

    private func children(of folder: String) -> [String] {
        tree.keys.filter { $0 != "/" && FilePath.tidy($0 + "/..") == folder }.sorted()
    }

    /// Where a path leads once a link at its end is followed.
    private func resolve(_ path: String) -> String {
        guard let found = tree[path], !found.link.isEmpty else { return path }
        return FilePath.tidy(found.link.hasPrefix("/") ? found.link : path + "/../" + found.link)
    }

    // MARK: Data connections

    /// Takes the connection the client made to the port it was given.
    private func accept(_ s: Session) -> Int32? {
        guard s.passive >= 0 else { return nil }
        defer {
            close(s.passive)
            s.passive = -1
        }
        var one = pollfd(fd: s.passive, events: Int16(POLLIN), revents: 0)
        guard poll(&one, 1, 5000) > 0 else { return nil }
        let data = Darwin.accept(s.passive, nil, nil)
        guard data >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(data, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        return data
    }

    private func takeCut() -> (rate: Int?, cut: Cut?) {
        with { server in
            let cut = server.settings.cut
            server.settings.cut = nil
            return (server.settings.bytesPerSecond, cut)
        }
    }

    /// Moves nothing more until the client gives up on the data line or on the whole connection.
    private func hold(_ data: Int32, _ s: Session) {
        var both = [pollfd(fd: data, events: Int16(POLLIN), revents: 0), pollfd(fd: s.fd, events: Int16(POLLIN), revents: 0)]
        var byte: UInt8 = 0
        for _ in 0..<600 {
            both[0].revents = 0
            both[1].revents = 0
            if poll(&both, 2, 100) > 0 {
                if both[1].revents != 0 { return }
                if both[0].revents != 0, recv(data, &byte, 1, MSG_PEEK | MSG_DONTWAIT) <= 0 { return }
            }
        }
    }

    /// Sends a file's bytes. Gives back what to say when it is over.
    private func sendOut(_ bytes: Data, to data: Int32, _ s: Session) -> String {
        let (rate, cut) = takeCut()
        let slice = rate.map { max($0 / 50, 1024) } ?? 256 * 1024
        var offset = 0
        return bytes.withUnsafeBytes { raw -> String in
            while offset < bytes.count {
                if let cut, offset >= cut.after {
                    if cut.stalls { hold(data, s) }
                    return "\(cut.code) \(cut.message)"
                }
                let n = send(data, raw.baseAddress! + offset, min(slice, bytes.count - offset, cut.map { $0.after - offset } ?? Int.max), 0)
                if n <= 0 { return "426 Connection closed; transfer aborted." }
                offset += n
                if let rate { usleep(useconds_t(Double(n) / Double(rate) * 1_000_000)) }
            }
            return "226 Transfer complete."
        }
    }

    /// Takes a file's bytes, adding them to what is stored as they come.
    private func takeIn(_ path: String, from data: Int32, _ s: Session) -> String {
        let (rate, cut) = takeCut()
        let slice = rate.map { max($0 / 50, 1024) } ?? 256 * 1024
        var chunk = [UInt8](repeating: 0, count: slice)
        var total = 0
        while true {
            if let cut, total >= cut.after {
                if cut.stalls { hold(data, s) }
                return "\(cut.code) \(cut.message)"
            }
            let n = recv(data, &chunk, min(slice, cut.map { $0.after - total } ?? Int.max), 0)
            if n == 0 { return "226 Transfer complete." }
            if n < 0 { return "426 Connection closed; transfer aborted." }
            total += n
            with { $0.tree[path]?.data.append(chunk, count: n) }
            if let rate { usleep(useconds_t(Double(n) / Double(rate) * 1_000_000)) }
        }
    }

    // MARK: How listings are written

    private static func parts(_ date: Date) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    }

    private static func two(_ number: Int?) -> String { String(format: "%02d", number ?? 0) }

    /// 20260105123000
    static func stamp(_ date: Date) -> String {
        let c = parts(date)
        return String(format: "%04d", c.year ?? 0) + two(c.month) + two(c.day) + two(c.hour) + two(c.minute) + two(c.second)
    }

    /// Type=file;Size=3;Modify=20260105123000; name — with only the facts the session asked for, and the
    /// names of the facts in capitals here and there, as servers write them.
    private static func facts(_ name: String, _ item: Item, _ wanted: Set<String>, kind: String? = nil) -> String {
        var out = ""
        if wanted.contains("type") { out += "Type=\(kind ?? (item.link.isEmpty ? (item.isFolder ? "dir" : "file") : "OS.unix=slink:\(item.link)"));" }
        if wanted.contains("size"), !item.isFolder, item.link.isEmpty { out += "Size=\(item.data.count);" }
        if wanted.contains("modify") { out += "Modify=\(stamp(item.modified));" }
        if wanted.contains("perm") { out += "Perm=\(item.isFolder ? "flcdmpe" : "adfrw");" }
        if wanted.contains("unix.mode") { out += "UNIX.mode=0\(String(item.mode, radix: 8));" }
        if wanted.contains("unix.owner") { out += "UNIX.owner=\(item.owner);" }
        return out + " " + name
    }

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    private static func padded(_ text: String, _ width: Int, left: Bool = false) -> String {
        let space = String(repeating: " ", count: max(width - text.count, 0))
        return left ? text + space : space + text
    }

    /// -rw-r--r--   1 mina     staff        1234 Jan  5 12:30 name — with the year in place of the time for
    /// anything older than half a year, as ls writes.
    static func unixLine(_ name: String, _ item: Item, now: Date) -> String {
        let c = parts(item.modified)
        let kind = item.link.isEmpty ? (item.isFolder ? "d" : "-") : "l"
        let size = item.link.isEmpty ? (item.isFolder ? 4096 : item.data.count) : item.link.utf8.count
        let recent = item.modified <= now && now.timeIntervalSince(item.modified) < 180 * 86_400
        let day = months[(c.month ?? 1) - 1] + " " + padded(String(c.day ?? 1), 2)
        let when = recent ? "\(day) \(two(c.hour)):\(two(c.minute))" : "\(day)  \(c.year ?? 1970)"
        return "\(kind)\(FilePath.modeWords(item.mode)) \(padded(item.isFolder ? "2" : "1", 3)) \(padded(item.owner, 8, left: true)) staff    \(padded(String(size), 10)) \(when) \(name)\(item.link.isEmpty ? "" : " -> " + item.link)"
    }

    /// 01-05-26  12:30PM       <DIR>          name
    static func dosLine(_ name: String, _ item: Item) -> String {
        let c = parts(item.modified)
        let hour = c.hour ?? 0
        let when = "\(two(c.month))-\(two(c.day))-\(two((c.year ?? 2000) % 100))  \(two(hour % 12 == 0 ? 12 : hour % 12)):\(two(c.minute))\(hour < 12 ? "AM" : "PM")"
        return when + (item.isFolder ? "       <DIR>          " : padded(String(item.data.count), 21) + " ") + name
    }
}
