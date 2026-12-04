import Foundation

/// What to run to get an SFTP conversation: ssh to a server, or for the checks the SFTP server program itself.
struct SFTPLaunch {
    var executable: String
    var arguments: [String]
    /// Changes to this app's own environment: a value to set, or nil to take a name out.
    var environment: [String: String?] = [:]
    /// The password, or a key's passphrase. Handed to ssh only when it asks.
    var secret = ""
    /// The server's name, for the words of an error.
    var host = ""
}

/// Bytes as SFTP writes them: numbers big end first, text with its length in front.
struct SFTPWire {
    var data = Data()
    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ value: UInt64) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
    mutating func text(_ value: String) { bytes(Data(value.utf8)) }
    mutating func bytes(_ value: Data) { u32(UInt32(value.count)); data.append(value) }
}

/// What a file's attributes say.
struct SFTPAttributes {
    var size: Int64?
    var owner: UInt32?
    var mode: UInt32?
    var modified: Date?

    var isFolder: Bool { mode.map { $0 & 0o170000 == 0o040000 } ?? false }
    var isLink: Bool { mode.map { $0 & 0o170000 == 0o120000 } ?? false }
}

struct SFTPReader {
    private let raw: [UInt8]
    private var at = 0

    init(_ data: Data) { raw = Array(data) }

    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, at + count <= raw.count else { throw S3Error.server("Server", "The server's answer could not be read.") }
        defer { at += count }
        return raw[at..<(at + count)]
    }

    mutating func u32() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() throws -> UInt64 { try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func bytes() throws -> Data { Data(try take(Int(try u32()))) }
    mutating func text() throws -> String { String(decoding: try take(Int(try u32())), as: UTF8.self) }

    mutating func attributes() throws -> SFTPAttributes {
        var found = SFTPAttributes()
        let flags = try u32()
        if flags & 0x1 != 0 { found.size = Int64(clamping: try u64()) }
        if flags & 0x2 != 0 { found.owner = try u32(); _ = try u32() }
        if flags & 0x4 != 0 { found.mode = try u32() }
        if flags & 0x8 != 0 { _ = try u32(); found.modified = Date(timeIntervalSince1970: TimeInterval(try u32())) }
        if flags & 0x8000_0000 != 0 {
            for _ in 0..<(try u32()) { _ = try bytes(); _ = try bytes() }
        }
        return found
    }
}

struct SFTPReply {
    var type: UInt8
    var body: Data
}

/// One SFTP conversation over a running program's pipes. Requests carry a number and answers come back by
/// that number, so many can be on their way at once: a listing does not wait for a transfer.
final class SFTPSession: @unchecked Sendable {
    private let launch: SFTPLaunch
    private let process = Process()
    private let toChild = Pipe()
    private let fromChild = Pipe()
    private let errors = Pipe()
    private let lock = NSLock()
    private var waiting: [UInt32: CheckedContinuation<SFTPReply, Error>] = [:]
    private var greeting: CheckedContinuation<Void, Error>?
    private var nextID: UInt32 = 0
    private var failure: Error?
    private var complaint = ""
    private var greeted = false
    private let writer = DispatchQueue(label: "dotbucket.sftp.write")
    private var door: AskPassDoor?
    /// The pipes' numbers, read once: asking a closed pipe for its number is an error of its own.
    private lazy var writeFD = toChild.fileHandleForWriting.fileDescriptor
    private lazy var readFD = fromChild.fileHandleForReading.fileDescriptor
    private lazy var errorFD = errors.fileHandleForReading.fileDescriptor
    /// What the server offers beyond the plain protocol.
    private(set) var extensions = Set<String>()

    init(_ launch: SFTPLaunch) {
        self.launch = launch
    }

    var isDead: Bool {
        lock.lock(); defer { lock.unlock() }
        return failure != nil
    }

    /// Starts the program and waits for the server's greeting. Signing in happens here.
    func start() async throws {
        // Writing to a program that has gone must be an error to handle, not the end of the app.
        signal(SIGPIPE, SIG_IGN)
        var environment = ProcessInfo.processInfo.environment
        for (name, value) in launch.environment { environment[name] = value }
        if launch.executable.hasSuffix("/ssh") {
            let secret = launch.secret
            let asked = Asked()
            door = AskPassDoor { question in
                let lower = question.lowercased()
                // Only a password or a passphrase is answered, and only a few times: a wrong one must fail.
                guard !secret.isEmpty, lower.contains("password") || lower.contains("passphrase"), asked.again() <= 3 else { return nil }
                return secret
            }
            if let door {
                environment["SSH_ASKPASS"] = Bundle.main.executablePath ?? CommandLine.arguments[0]
                environment["SSH_ASKPASS_REQUIRE"] = "force"
                environment["DISPLAY"] = environment["DISPLAY"] ?? ":0"
                environment[AskPass.socketKey] = door.path
                environment[AskPass.tokenKey] = door.token
            }
        }
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.environment = environment
        process.standardInput = toChild
        process.standardOutput = fromChild
        process.standardError = errors
        do {
            try process.run()
        } catch {
            door?.close()
            throw LocalError("This Mac's ssh could not be started.")
        }
        _ = (writeFD, readFD, errorFD)
        let reader = Thread { [self] in read() }
        reader.name = "dotbucket.sftp.read"
        reader.start()
        let listener = Thread { [self] in listen() }
        listener.name = "dotbucket.sftp.errors"
        listener.start()

        var hello = SFTPWire()
        hello.u32(5)
        hello.u8(1)
        hello.u32(3)
        let packet = hello.data
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if let failure {
                    lock.unlock()
                    continuation.resume(throwing: failure)
                    return
                }
                greeting = continuation
                lock.unlock()
                writer.async { self.write(packet) }
            }
        } onCancel: {
            self.close()
        }
        // Signed in: nothing more will be asked.
        door?.close()
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func again() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    }

    private func write(_ packet: Data) {
        let fd = writeFD
        packet.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                if count <= 0 {
                    if count < 0, errno == EINTR { continue }
                    return
                }
                sent += count
            }
        }
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count)
        var got = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            while got < count {
                let n = Darwin.read(fd, raw.baseAddress! + got, count - got)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                got += n
            }
            return true
        }
        return ok ? data : nil
    }

    private func read() {
        let fd = readFD
        while true {
            guard let head = readExactly(fd, 4) else { break }
            let length = head.reduce(0) { $0 << 8 | Int($1) }
            // A packet is a few hundred kilobytes at most; anything else is not SFTP talking.
            guard length >= 1, length <= 4 << 20, let body = readExactly(fd, length) else { break }
            let type = body[body.startIndex]
            if type == 2 {
                var reader = SFTPReader(body.dropFirst())
                _ = try? reader.u32()
                var offered = Set<String>()
                while let name = try? reader.text() {
                    offered.insert(name)
                    _ = try? reader.bytes()
                }
                lock.lock()
                extensions = offered
                greeted = true
                let waiter = greeting
                greeting = nil
                lock.unlock()
                waiter?.resume()
                continue
            }
            guard body.count >= 5 else { break }
            let id = body.dropFirst().prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            lock.lock()
            let waiter = waiting.removeValue(forKey: id)
            lock.unlock()
            waiter?.resume(returning: SFTPReply(type: type, body: Data(body.dropFirst(5))))
        }
        // The program has gone, or is talking nonsense: everyone waiting hears why.
        if process.isRunning { process.terminate() }
        // Not waitUntilExit, which has been seen to wait for ever on a program that had already gone.
        for _ in 0..<200 where process.isRunning { usleep(5_000) }
        // What it said on the way out arrives a moment after the pipe closes.
        var words = ""
        for _ in 0..<40 {
            lock.lock()
            words = complaint
            lock.unlock()
            if !words.isEmpty { break }
            usleep(5_000)
        }
        lock.lock()
        let error: Error = greeted ? S3Error.server("Dropped") : Self.diagnose(words, host: launch.host)
        failure = error
        let all = Array(waiting.values)
        waiting = [:]
        let waiter = greeting
        greeting = nil
        lock.unlock()
        waiter?.resume(throwing: error)
        for one in all { one.resume(throwing: error) }
        door?.close()
    }

    private func listen() {
        let fd = errorFD
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
            lock.lock()
            if complaint.utf8.count < 16_384 { complaint += String(decoding: buffer[0..<count], as: UTF8.self) }
            lock.unlock()
        }
    }

    /// Why ssh gave up, in a few plain words.
    static func diagnose(_ words: String, host: String) -> Error {
        let lower = words.lowercased()
        let name = host.isEmpty ? "the server" : host
        if lower.contains("host key verification failed") || lower.contains("identification has changed") { return S3Error.server("HostKeyChanged") }
        if lower.contains("permission denied") || lower.contains("too many authentication failures") || lower.contains("no more authentication methods") {
            return S3Error.server("BadLogin")
        }
        if lower.contains("could not resolve hostname") { return S3Error.server("Unreachable", "No server called \(name).") }
        if lower.contains("connection refused") { return S3Error.server("Unreachable", "\(name) refused the connection.") }
        if lower.contains("timed out") { return S3Error.server("Unreachable", "\(name) did not answer.") }
        if lower.contains("network is unreachable") || lower.contains("no route to host") { return S3Error.server("Unreachable", "Can't reach \(name).") }
        if lower.contains("subsystem request failed") { return S3Error.server("Server", "The server does not offer SFTP.") }
        if lower.contains("no such file or directory") && lower.contains("identity file") { return S3Error.server("Server", "The key file is not there.") }
        if lower.contains("bad permissions") { return S3Error.server("Server", "The key file must be readable by you alone.") }
        if lower.contains("connection closed") || lower.contains("connection reset") { return S3Error.server("Unreachable", "\(name) closed the connection.") }
        return S3Error.server("Unreachable", "Can't reach \(name).")
    }

    /// Sends one request and waits for its answer.
    func call(_ type: UInt8, _ body: Data) async throws -> SFTPReply {
        lock.lock()
        nextID &+= 1
        let id = nextID
        lock.unlock()
        var wire = SFTPWire()
        wire.u32(UInt32(body.count + 5))
        wire.u8(type)
        wire.u32(id)
        wire.data.append(body)
        let packet = wire.data
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let failure {
                    lock.unlock()
                    continuation.resume(throwing: failure)
                    return
                }
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiting[id] = continuation
                lock.unlock()
                writer.async { self.write(packet) }
            }
        } onCancel: {
            // The answer, when it comes, finds nobody waiting and is dropped.
            lock.lock()
            let waiter = waiting.removeValue(forKey: id)
            lock.unlock()
            waiter?.resume(throwing: CancellationError())
        }
    }

    func close() {
        door?.close()
        if process.isRunning { process.terminate() }
    }
}

/// A server reached over SSH. The talking to the server is done by this Mac's own ssh, so its keys, its
/// agent and the user's ssh settings all work as they do in Terminal; this class speaks SFTP through it.
final class SFTPClient: FileServer, @unchecked Sendable {
    let traits: StoreTraits
    private let launch: SFTPLaunch
    private let gate = Gate()
    /// For the checks: a folder nothing may be asked for outside of.
    var confine: String?

    /// How much one read or write carries, and how many may be on their way at once.
    nonisolated(unsafe) static var chunk = 32 * 1024
    nonisolated(unsafe) static var window = 48

    init(_ login: ServerLogin, knownHosts: String? = nil) {
        var traits = StoreTraits()
        traits.scheme = "sftp"
        traits.host = login.host + (login.port.map { $0 == 22 ? "" : ":\($0)" } ?? "")
        traits.hasBuckets = false
        traits.canShare = false
        traits.hasClasses = false
        traits.hasAddresses = false
        self.traits = traits
        launch = Self.launch(login, knownHosts: knownHosts)
    }

    /// For the checks: any program that speaks SFTP on its pipes.
    init(launch: SFTPLaunch, host: String) {
        var traits = StoreTraits()
        traits.scheme = "sftp"
        traits.host = host
        traits.hasBuckets = false
        traits.canShare = false
        traits.hasClasses = false
        traits.hasAddresses = false
        self.traits = traits
        self.launch = launch
    }

    /// The ssh command for a sign-in.
    static func launch(_ login: ServerLogin, knownHosts: String? = nil) -> SFTPLaunch {
        func quoted(_ path: String) -> String { "\"" + path.replacingOccurrences(of: "\"", with: "") + "\"" }
        let known = knownHosts ?? App.home.appendingPathComponent("known_hosts").path
        var arguments = [
            "-T", "-x",
            "-oBatchMode=no",
            // A server seen for the first time is remembered; one whose key has changed is refused.
            "-oStrictHostKeyChecking=accept-new",
            "-oNumberOfPasswordPrompts=1",
            "-oConnectTimeout=15",
            "-oServerAliveInterval=15",
            "-oServerAliveCountMax=3",
            "-oLogLevel=ERROR",
        ]
        var environment: [String: String?] = [:]
        if App.scratchHome != nil {
            // A check never reads the user's ssh settings, keys or agent, and never writes to their files.
            arguments += ["-F", "/dev/null", "-oIdentityAgent=none", "-oIdentitiesOnly=yes", "-oIdentityFile=none", "-oGlobalKnownHostsFile=/dev/null", "-oUserKnownHostsFile=\(quoted(known))"]
            environment["SSH_AUTH_SOCK"] = String?.none
        } else {
            // New servers are remembered in the app's own file; ones Terminal already trusts are trusted too.
            arguments.append("-oUserKnownHostsFile=\(quoted(known)) ~/.ssh/known_hosts ~/.ssh/known_hosts2")
        }
        if !login.keyFile.isEmpty {
            arguments += ["-i", (login.keyFile as NSString).expandingTildeInPath, "-oIdentitiesOnly=yes"]
        } else if !login.password.isEmpty {
            // A password was given: try it before every key the agent holds, or the server stops listening.
            arguments.append("-oPreferredAuthentications=password,keyboard-interactive,publickey")
        }
        if let port = login.port { arguments += ["-p", String(port)] }
        if !login.user.isEmpty { arguments += ["-l", login.user] }
        arguments += ["-s", "--", login.host, "sftp"]
        return SFTPLaunch(executable: "/usr/bin/ssh", arguments: arguments, environment: environment, secret: login.password, host: login.host)
    }

    private actor Gate {
        private var current: SFTPSession?
        private var connecting: Task<SFTPSession, Error>?

        func session(_ launch: SFTPLaunch) async throws -> SFTPSession {
            if let current, !current.isDead { return current }
            if let connecting { return try await connecting.value }
            let task = Task { () throws -> SFTPSession in
                let session = SFTPSession(launch)
                try await session.start()
                return session
            }
            connecting = task
            do {
                let session = try await task.value
                current = session
                connecting = nil
                return session
            } catch {
                connecting = nil
                throw error
            }
        }

        func close() {
            current?.close()
            current = nil
            connecting?.cancel()
            connecting = nil
        }

        /// For the checks: the line drops, as when a server goes away.
        func cut() { current?.close() }
    }

    func cut() async { await gate.cut() }

    private func session() async throws -> SFTPSession {
        if launch.host.hasPrefix("-") { throw LocalError("That server address can't be used.") }
        return try await gate.session(launch)
    }

    func shutDown() {
        Task { await gate.close() }
    }

    /// Closes the connection and waits until it is closed. For the checks.
    func closed() async { await gate.close() }

    private func checked(_ path: String) throws -> String {
        if let confine, !(path == confine || path.hasPrefix(confine + "/")) {
            throw LocalError("Outside the folder for this check: \(path)")
        }
        return path
    }

    /// One request by path. A connection that dropped while nothing was happening is made again, once.
    private func ask(_ type: UInt8, _ build: (inout SFTPWire) -> Void) async throws -> SFTPReply {
        var wire = SFTPWire()
        build(&wire)
        do {
            return try await session().call(type, wire.data)
        } catch let error as S3Error where error.code == "Dropped" {
            return try await session().call(type, wire.data)
        }
    }

    /// Turns a refusal into an error; lets everything else through.
    private func accepted(_ reply: SFTPReply, emptyFolder: Bool = false) throws -> SFTPReply {
        guard reply.type == 101 else { return reply }
        var reader = SFTPReader(reply.body)
        let code = try reader.u32()
        let message = (try? reader.text()) ?? ""
        switch code {
        case 0, 1: return reply
        case 2: throw S3Error.server("NotFound")
        case 3: throw S3Error.server("AccessDenied")
        case 4:
            if emptyFolder { throw S3Error.server("NotEmpty") }
            throw S3Error.server("Server", message.isEmpty || message == "Failure" ? "The server refused." : message)
        case 8: throw S3Error.server("Server", "The server can't do that.")
        default: throw S3Error.server("Server", message.isEmpty ? "The server refused." : message)
        }
    }

    private func isEnd(_ reply: SFTPReply) -> Bool {
        guard reply.type == 101 else { return false }
        var reader = SFTPReader(reply.body)
        return (try? reader.u32()) == 1
    }

    private func attributes(_ type: UInt8, _ path: String) async throws -> SFTPAttributes? {
        let reply = try await ask(type) { $0.text(path) }
        do {
            let reply = try accepted(reply)
            guard reply.type == 105 else { return nil }
            var reader = SFTPReader(reply.body)
            return try reader.attributes()
        } catch let error as S3Error where error.isMissing {
            return nil
        }
    }

    private func link(_ path: String) async -> String {
        guard let reply = try? await ask(19, { $0.text(path) }), reply.type == 104 else { return "" }
        var reader = SFTPReader(reply.body)
        guard (try? reader.u32()) ?? 0 >= 1 else { return "" }
        return (try? reader.text()) ?? ""
    }

    private func item(_ name: String, _ found: SFTPAttributes, owner: String) -> RemoteItem {
        RemoteItem(name: name, isFolder: found.isFolder, size: found.isFolder ? 0 : (found.size ?? 0), modified: found.modified,
                   mode: found.mode.map { FilePath.modeWords($0) } ?? "", owner: owner.isEmpty ? (found.owner.map(String.init) ?? "") : owner)
    }

    // MARK: The plain calls

    func homePath() async throws -> String {
        let reply = try accepted(try await ask(16) { $0.text(".") })
        var reader = SFTPReader(reply.body)
        guard reply.type == 104, try reader.u32() >= 1 else { return "/" }
        return try reader.text()
    }

    func items(in path: String) async throws -> [RemoteItem] {
        let path = try checked(path)
        let session = try await session()
        var open = SFTPWire()
        open.text(path)
        let opened: SFTPReply
        do {
            opened = try accepted(try await session.call(11, open.data))
        } catch let error as S3Error where error.code == "Dropped" {
            return try await items(in: path)
        }
        guard opened.type == 102 else { throw S3Error.server("Server", "The server refused.") }
        var handle = SFTPWire()
        handle.data = opened.body
        var found: [RemoteItem] = []
        var links: [Int] = []
        do {
            while true {
                try Task.checkCancellation()
                let reply = try accepted(try await session.call(12, handle.data))
                if isEnd(reply) { break }
                guard reply.type == 104 else { break }
                var reader = SFTPReader(reply.body)
                for _ in 0..<(try reader.u32()) {
                    let name = try reader.text()
                    let long = try reader.text()
                    let attributes = try reader.attributes()
                    if name == "." || name == ".." || name.isEmpty { continue }
                    // The long form is a line of ls -l: the third word is the owner's name.
                    let words = long.split(separator: " ", omittingEmptySubsequences: true)
                    let owner = words.count > 3 ? String(words[2]) : ""
                    if attributes.isLink { links.append(found.count) }
                    found.append(item(name, attributes, owner: owner))
                }
            }
        } catch {
            _ = try? await session.call(4, handle.data)
            throw error
        }
        _ = try? await session.call(4, handle.data)
        // A link is shown as what it points to: a folder to open, or a file with that file's size.
        for index in links {
            let full = FilePath.join(path, found[index].name)
            found[index].link = await link(full)
            if found[index].link.isEmpty { found[index].link = "?" }
            if let target = try? await attributes(17, full) {
                found[index].isFolder = target.isFolder
                found[index].size = target.isFolder ? 0 : (target.size ?? 0)
                found[index].modified = target.modified ?? found[index].modified
            }
        }
        return found
    }

    func item(at path: String) async throws -> RemoteItem? {
        let path = try checked(path)
        let name = path == "/" ? "/" : (path as NSString).lastPathComponent
        if let found = try await attributes(17, path) { return item(name, found, owner: "") }
        // Nothing where it points: a link that leads nowhere is still a thing with a name.
        if let own = try await attributes(7, path), own.isLink {
            var item = item(name, own, owner: "")
            item.link = await link(path)
            return item
        }
        return nil
    }

    func makeDirectory(_ path: String) async throws {
        let path = try checked(path)
        _ = try accepted(try await ask(14) { $0.text(path); $0.u32(0) })
    }

    func removeFile(_ path: String) async throws {
        let path = try checked(path)
        _ = try accepted(try await ask(13) { $0.text(path) })
    }

    func removeDirectory(_ path: String) async throws {
        let path = try checked(path)
        _ = try accepted(try await ask(15) { $0.text(path) }, emptyFolder: true)
    }

    func rename(_ from: String, to: String) async throws {
        let from = try checked(from), to = try checked(to)
        if try await session().extensions.contains("posix-rename@openssh.com") {
            _ = try accepted(try await ask(200) { $0.text("posix-rename@openssh.com"); $0.text(from); $0.text(to) })
            return
        }
        do {
            _ = try accepted(try await ask(18) { $0.text(from); $0.text(to) })
        } catch let error as S3Error where error.code == "Server" {
            // The plain rename will not replace. A file in the way is removed first; a folder is left alone.
            guard let there = try await item(at: to), !there.isFolder else { throw error }
            try await removeFile(to)
            _ = try accepted(try await ask(18) { $0.text(from); $0.text(to) })
        }
    }

    // MARK: Bytes

    private func open(_ session: SFTPSession, _ path: String, flags: UInt32) async throws -> Data {
        var wire = SFTPWire()
        wire.text(path)
        wire.u32(flags)
        wire.u32(0)
        let reply = try accepted(try await session.call(3, wire.data))
        guard reply.type == 102 else { throw S3Error.server("Server", "The server refused.") }
        return reply.body
    }

    private func read(_ session: SFTPSession, _ handle: Data, at offset: Int64, count: Int) async throws -> Data {
        var wire = SFTPWire()
        wire.data = handle
        wire.u64(UInt64(offset))
        wire.u32(UInt32(count))
        let reply = try accepted(try await session.call(5, wire.data))
        if isEnd(reply) { return Data() }
        guard reply.type == 103 else { throw S3Error.server("Server", "The server refused.") }
        var reader = SFTPReader(reply.body)
        return try reader.bytes()
    }

    func fetch(_ path: String, offset: Int64, size: Int64, into file: FileHandle, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        let path = try checked(path)
        let session = try await session()
        let handle = try await open(session, path, flags: 0x1)
        var flying: [(offset: Int64, count: Int, task: Task<Data, Error>)] = []
        do {
            var next = offset
            // Reads are asked for ahead and written in order, so the wait for one answer is not wasted.
            while next < size || !flying.isEmpty {
                try Task.checkCancellation()
                while flying.count < Self.window, next < size {
                    let count = Int(min(Int64(Self.chunk), size - next))
                    let at = next
                    flying.append((at, count, Task { try await self.read(session, handle, at: at, count: count) }))
                    next += Int64(count)
                }
                let first = flying.removeFirst()
                var data = try await first.task.value
                // A server may give less than was asked; the rest is asked for again.
                while data.count < first.count {
                    let more = try await read(session, handle, at: first.offset + Int64(data.count), count: first.count - data.count)
                    if more.isEmpty { throw LocalError("The file changed on the server.") }
                    data.append(more)
                }
                try file.write(contentsOf: data)
                onBytes(Int64(data.count))
            }
        } catch {
            for one in flying { one.task.cancel() }
            _ = try? await session.call(4, handle)
            throw error
        }
        _ = try? await session.call(4, handle)
    }

    func send(_ file: URL, offset: Int64, size: Int64, to path: String, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        let path = try checked(path)
        let session = try await session()
        let local = try FileHandle(forReadingFrom: file)
        defer { try? local.close() }
        try local.seek(toOffset: UInt64(offset))
        // Write and make; from the start, also empty what is there.
        let handle = try await open(session, path, flags: offset == 0 ? 0x2 | 0x8 | 0x10 : 0x2 | 0x8)
        var flying: [(count: Int, task: Task<SFTPReply, Error>)] = []
        do {
            var next = offset
            while next < size || !flying.isEmpty {
                try Task.checkCancellation()
                while flying.count < Self.window, next < size {
                    let want = Int(min(Int64(Self.chunk), size - next))
                    var data = Data()
                    while data.count < want, let more = try local.read(upToCount: want - data.count), !more.isEmpty { data.append(more) }
                    guard data.count == want else { throw LocalError("The file changed while it was being sent.") }
                    var wire = SFTPWire()
                    wire.data = handle
                    wire.u64(UInt64(next))
                    wire.bytes(data)
                    let body = wire.data
                    flying.append((want, Task { try await session.call(6, body) }))
                    next += Int64(want)
                }
                let first = flying.removeFirst()
                _ = try accepted(try await first.task.value)
                onBytes(Int64(first.count))
            }
        } catch {
            for one in flying { one.task.cancel() }
            _ = try? await session.call(4, handle)
            throw error
        }
        _ = try accepted(try await session.call(4, handle))
    }
}
