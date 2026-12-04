import Foundation
import Security

/// An FTP server: plain, or with TLS asked for right after connecting. Written on plain sockets, with nothing
/// borrowed. The waiting on sockets happens on a queue of this client's own, never on the main thread and
/// never on the threads Swift runs tasks on.
///
/// A few control connections are kept: opened when needed, used again, closed after sitting idle, replaced
/// when dead. A call borrows one for its whole length, so listings and transfers run side by side and the
/// rest wait their turn.
final class FTPClient: FileServer, @unchecked Sendable {
    let login: ServerLogin
    let traits: StoreTraits

    /// How long to wait for the server to pick up, for the answer to a command, and for bytes that stopped
    /// moving; and how long a connection may sit unused before it is closed. The checks make these short.
    var connectTimeout: TimeInterval = 15
    var commandTimeout: TimeInterval = 30
    var dataTimeout: TimeInterval = 60
    var idleSeconds: TimeInterval = 30

    /// For the checks: certificates trusted on top of the ones this Mac trusts. Empty in real use.
    nonisolated(unsafe) static var extraRoots: [SecCertificate] = []
    /// For the pictures: the name a made-up server goes by in paths. Nil in real use.
    nonisolated(unsafe) static var shownHost: String?

    /// What the server turned out to be like. Learned once, used by every connection after.
    struct Ways {
        var home: String?
        var noEPSV = false
        var noMLSD = false
        var noMLST = false
        var noSize = false
        var noRest = false
        var noRestUp = false
        var plainList = false
    }

    /// The most connections held at once.
    static let most = 4

    private let lock = NSLock()
    private var known = Ways()
    private var idle: [FTPLine] = []
    /// Connections open or being opened.
    private var open = 0
    private var limit = FTPClient.most
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<FTPLine?, Error>)] = []
    private var lastWaiter: UInt64 = 0
    private let work = DispatchQueue(label: "dotbucket.ftp", attributes: .concurrent)

    init(_ login: ServerLogin) {
        self.login = login
        var traits = StoreTraits()
        traits.scheme = login.secure ? "ftps" : "ftp"
        let host = login.host.contains(":") ? "[\(login.host)]" : login.host
        traits.host = FTPClient.shownHost ?? ((login.port ?? 21) == 21 ? host : "\(host):\(login.port ?? 21)")
        traits.hasBuckets = false
        traits.canShare = false
        traits.hasClasses = false
        traits.hasAddresses = false
        self.traits = traits
    }

    deinit {
        for line in idle { line.close() }
    }

    var ways: Ways {
        lock.lock(); defer { lock.unlock() }
        return known
    }

    fileprivate func learn(_ change: (inout Ways) -> Void) {
        lock.lock(); defer { lock.unlock() }
        change(&known)
    }

    // MARK: What a file server gives

    var resumesUploads: Bool { true }

    func homePath() async throws -> String {
        if let home = ways.home { return home }
        return try await run { $0.home }
    }

    func items(in path: String) async throws -> [RemoteItem] {
        try await run { try $0.list(path) }
    }

    func item(at path: String) async throws -> RemoteItem? {
        // The top is always there, and always a folder.
        if FilePath.tidy(path) == "/" { return RemoteItem(name: "/", isFolder: true) }
        return try await run { try $0.stat(path) }
    }

    func makeDirectory(_ path: String) async throws {
        try await run { _ = try $0.expect("MKD \(path)") }
    }

    func removeFile(_ path: String) async throws {
        try await run { _ = try $0.expect("DELE \(path)") }
    }

    func removeDirectory(_ path: String) async throws {
        try await run { try $0.removeFolder(path) }
    }

    func rename(_ from: String, to: String) async throws {
        try await run { try $0.rename(from, to: to) }
    }

    func fetch(_ path: String, offset: Int64, size: Int64, into handle: FileHandle, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        try await run { try $0.fetch(path, offset: offset, into: handle, onBytes: onBytes) }
    }

    func send(_ file: URL, offset: Int64, size: Int64, to path: String, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        try await run { try $0.store(file, offset: offset, to: path, onBytes: onBytes) }
    }

    /// Says goodbye on every connection nobody is using. One in use is closed when it has sat idle.
    func shutDown() {
        work.async { self.reap(all: true) }
    }

    // MARK: Connections

    private enum Outcome<T> {
        case done(T, FTPLine)
        case failed(Error, FTPLine?)
    }

    /// Runs one call on a connection of its own, off the caller's thread. A connection that had died while
    /// idle is replaced and the call made once more.
    private func run<T>(_ body: @escaping (FTPLine) throws -> T) async throws -> T {
        var again = true
        while true {
            let borrowed = try await borrow()
            let stopper = Stopper()
            let outcome: Outcome<T> = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    work.async { continuation.resume(returning: self.attempt(borrowed, stopper, body)) }
                }
            } onCancel: {
                stopper.stop()
            }
            switch outcome {
            case .done(let value, let line):
                settle(line)
                return value
            case .failed(let error, let line):
                if let line { settle(line) }
                switch error {
                case FTPFault.stale where again:
                    again = false
                    continue
                case FTPFault.full(let real):
                    // Turned away while signing in. If other connections are open or being opened, they are
                    // enough: no more are asked for, and this call waits for one of them. If they are all
                    // turned away too, the last one says why.
                    let others = lowerLimit()
                    release(nil)
                    if others { continue }
                    throw real
                default:
                    if line == nil { release(nil) }
                    throw Self.plain(error)
                }
            }
        }
    }

    /// The blocking part of a call.
    private func attempt<T>(_ borrowed: FTPLine?, _ stopper: Stopper, _ body: (FTPLine) throws -> T) -> Outcome<T> {
        var line = borrowed
        do {
            if let old = line, old.hasNews {
                // Anything a server says unasked is goodbye. The place is kept for a new connection.
                old.close()
                line = nil
            }
            let reused = line != nil
            let using = try line ?? connect(stopper)
            line = using
            using.begin(stopper, reused: reused)
            return .done(try body(using), using)
        } catch {
            return .failed(error, line)
        }
    }

    /// Opens a connection and signs in.
    private func connect(_ stopper: Stopper) throws -> FTPLine {
        let wire = try Wire.connect(host: login.host, port: login.port ?? 21, timeout: connectTimeout, stopper: stopper)
        wire.quick()
        let line = FTPLine(wire, client: self)
        do {
            try line.signIn()
        } catch let error as S3Error where error.code == "BadLogin" || error.code == "Dropped" {
            line.close()
            // Turned away. With other connections of this client open or on their way in, that is most
            // likely a server with all of this user it will take, whichever way it words it.
            throw FTPFault.full(error)
        } catch {
            line.close()
            throw error
        }
        learn { if $0.home == nil { $0.home = line.home } }
        return line
    }

    private static func plain(_ error: Error) -> Error {
        switch error {
        case let refusal as FTPRefusal: return refusal.plain
        case is FTPFault, is WireError: return S3Error.server("Dropped")
        default: return error
        }
    }

    /// A connection to use: an idle one, or nil for leave to open a new one. Waits while all are busy.
    private func borrow() async throws -> FTPLine? {
        let id = ticket()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FTPLine?, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if let line = idle.popLast() {
                    lock.unlock()
                    continuation.resume(returning: line)
                } else if open < limit {
                    open += 1
                    lock.unlock()
                    continuation.resume(returning: nil)
                } else {
                    waiters.append((id, continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let index = waiters.firstIndex { $0.id == id }
            let waiter = index.map { waiters.remove(at: $0) }
            lock.unlock()
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func ticket() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        lastWaiter += 1
        return lastWaiter
    }

    /// Takes a connection back after a call: kept when it is still good, closed when not.
    private func settle(_ line: FTPLine) {
        line.end()
        guard !line.broken else {
            release(line)
            return
        }
        line.idleSince = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.continuation.resume(returning: line)
            return
        }
        idle.append(line)
        lock.unlock()
        let wait = idleSeconds
        work.asyncAfter(deadline: .now() + wait + 0.02) { [weak self] in self?.reap(all: false) }
    }

    /// Gives up a connection, or the leave to open one, and lets the next in line open one instead.
    private func release(_ line: FTPLine?) {
        line?.close()
        lock.lock()
        open -= 1
        // With nothing open, what was learned about how many the server takes may be out of date.
        if open == 0 { limit = Self.most }
        var waiter: CheckedContinuation<FTPLine?, Error>?
        if !waiters.isEmpty, open < limit {
            open += 1
            waiter = waiters.removeFirst().continuation
        }
        lock.unlock()
        waiter?.resume(returning: nil)
    }

    /// Settles for the connections already open. False when there are none.
    private func lowerLimit() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard open > 1 else { return false }
        limit = max(1, open - 1)
        return true
    }

    /// Closes connections that have sat idle long enough.
    private func reap(all: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let old = idle.filter { all || now - $0.idleSince >= idleSeconds }
        idle.removeAll { line in old.contains { $0 === line } }
        open -= old.count
        if open == 0 { limit = Self.most }
        lock.unlock()
        for line in old { line.quit() }
    }
}

// MARK: - One control connection

/// An answer from the server: its number and its words.
struct FTPReply {
    var code: Int
    var lines: [String]

    var text: String { lines.joined(separator: " ").trimmingCharacters(in: .whitespaces) }
    var isGood: Bool { (200..<300).contains(code) }
    /// The server does not know the command, or not that way of using it.
    var isUnknown: Bool { [500, 501, 502, 504].contains(code) }
}

/// The server said no.
struct FTPRefusal: Error {
    var reply: FTPReply

    /// The refusal in the few codes the app has plain words for; anything else in the server's own words.
    var plain: S3Error {
        let text = reply.text
        let lower = text.lowercased()
        switch reply.code {
        case 530, 331, 332: return .server("BadLogin")
        case 421, 425, 426: return .server("Dropped")
        case 552, 452: return .server("Server", "The server is full.")
        case 550, 553:
            if reply.code == 550, ["no such", "not found", "does not exist", "doesn't exist", "cannot find", "can't find"].contains(where: lower.contains) { return .server("NotFound") }
            if ["permission denied", "access denied", "access is denied", "not permitted"].contains(where: lower.contains) { return .server("AccessDenied") }
        default: break
        }
        return .server("Server", text.isEmpty ? "The server refused (\(reply.code))." : text)
    }
}

private enum FTPFault: Error {
    /// The connection had died while it sat idle: worth one more go on a new one.
    case stale
    /// The server takes no more connections from this user.
    case full(S3Error)
    /// The server cannot start a file in the middle.
    case noRest
}

/// One control connection: a command goes out, an answer comes back, one at a time. Everything here waits on
/// the socket, so it is only ever called from the client's own queue.
final class FTPLine: @unchecked Sendable {
    private unowned let client: FTPClient
    private let wire: Wire
    /// What FEAT listed, in capitals.
    private var features: [String] = []
    private(set) var home = "/"
    /// Out of step with the server, or gone: not to be used again.
    private(set) var broken = false
    var idleSince: TimeInterval = 0
    /// This call found the connection already open, and how many answers it has heard on it.
    private var reused = false
    private var heard = 0
    private var unread = Data()
    /// What ties the TLS of a data connection to this control connection's.
    private let session = Data("dotbucket-\(UUID().uuidString)".utf8)

    fileprivate init(_ wire: Wire, client: FTPClient) {
        self.wire = wire
        self.client = client
    }

    fileprivate func begin(_ stopper: Stopper, reused: Bool) {
        wire.stopper = stopper
        self.reused = reused
        heard = 0
    }

    fileprivate func end() {
        wire.stopper = nil
    }

    /// Something to read on a connection nobody asked anything: a goodbye, or the line gone dead.
    fileprivate var hasNews: Bool { wire.hasNews }

    fileprivate func close() {
        wire.close()
    }

    /// Says goodbye without waiting for the answer.
    fileprivate func quit() {
        wire.stopper = nil
        try? wire.write(Data("QUIT\r\n".utf8), timeout: 2)
        wire.close()
    }

    // MARK: Commands and answers

    /// Trouble on the control connection ends its use. On the first command after sitting idle it means the
    /// server had hung up meanwhile, which is nobody's fault.
    private func guarded<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch is CancellationError {
            broken = true
            throw CancellationError()
        } catch WireError.closed {
            broken = true
            throw reused && heard == 0 ? FTPFault.stale : S3Error.server("Dropped")
        } catch is WireError {
            broken = true
            throw S3Error.server("Dropped")
        }
    }

    private func send(_ command: String) throws {
        // A line break in a name would be read by the server as the start of another command.
        guard !command.utf8.contains(where: { $0 == 13 || $0 == 10 || $0 == 0 }) else { throw LocalError("That name can't be used.") }
        try guarded { try wire.write(Data((command + "\r\n").utf8), timeout: client.commandTimeout) }
    }

    private func readLine(_ timeout: TimeInterval) throws -> String {
        while true {
            if let end = unread.firstIndex(of: 10) {
                var bytes = Data(unread[unread.startIndex..<end])
                unread = Data(unread[(end + 1)...])
                if bytes.last == 13 { bytes.removeLast() }
                return FTPText.words(bytes)
            }
            guard unread.count < 1 << 20 else { throw WireError.closed }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = try buffer.withUnsafeMutableBytes { try wire.read($0.baseAddress!, $0.count, timeout: timeout) }
            guard count > 0 else { throw WireError.closed }
            unread.append(buffer, count: count)
        }
    }

    /// One whole answer. A long one starts "211-" and runs until a line that starts "211 ".
    private func rawReply(_ timeout: TimeInterval) throws -> FTPReply {
        let first = try readLine(timeout)
        let digits = first.prefix(3)
        guard digits.count == 3, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let code = Int(digits) else { throw WireError.closed }
        var lines = [String(first.dropFirst(4))]
        if first.dropFirst(3).first == "-" {
            while true {
                let next = try readLine(timeout)
                if next.hasPrefix("\(code) ") || next == "\(code)" {
                    lines.append(String(next.dropFirst(4)))
                    break
                }
                lines.append(next)
            }
        }
        heard += 1
        return FTPReply(code: code, lines: lines)
    }

    private func reply(_ timeout: TimeInterval? = nil) throws -> FTPReply {
        let answer = try guarded { try rawReply(timeout ?? client.commandTimeout) }
        if answer.code == 421 {
            // The server is hanging up.
            broken = true
            throw reused && heard == 1 ? FTPFault.stale : S3Error.server("Dropped")
        }
        return answer
    }

    private func ask(_ command: String) throws -> FTPReply {
        try send(command)
        return try reply()
    }

    /// Asks, and takes anything but a yes as a refusal.
    @discardableResult
    fileprivate func expect(_ command: String, _ wanted: Int? = nil) throws -> FTPReply {
        let answer = try ask(command)
        guard wanted.map({ $0 == answer.code }) ?? answer.isGood else { throw FTPRefusal(reply: answer) }
        return answer
    }

    // MARK: Signing in

    fileprivate func signIn() throws {
        let host = client.login.host
        var hello: FTPReply
        do {
            hello = try rawReply(client.commandTimeout)
            // 120: not ready yet, the real greeting follows.
            while hello.code == 120 { hello = try rawReply(client.commandTimeout) }
        } catch WireError.timeout {
            throw S3Error.server("Unreachable", "\(host) did not answer.")
        } catch is WireError {
            // Hung up before saying a word, as a server does that has all the connections it will take.
            throw FTPFault.full(.server("Dropped"))
        }
        if hello.code == 421 { throw FTPFault.full(.server("Dropped")) }
        guard hello.code == 220 else { throw FTPRefusal(reply: hello) }

        if client.login.secure {
            // TLS is asked for before the name and password go out. A server that will not is not signed
            // in to in the clear instead.
            let secure = S3Error.server("Unreachable", "No secure connection to \(host).")
            guard try ask("AUTH TLS").code == 234, unread.isEmpty else { throw secure }
            try guarded { try wire.secure(host: host, session: session, resumes: false) }
        }

        let user = client.login.user.isEmpty ? "anonymous" : client.login.user
        let password = client.login.user.isEmpty && client.login.password.isEmpty ? "anonymous@example.com" : client.login.password
        var answer = try ask("USER \(user)")
        if answer.code == 331 { answer = try ask("PASS \(password)") }
        guard answer.isGood else { throw FTPRefusal(reply: answer).plain }

        if client.login.secure {
            // Files and listings travel under TLS too.
            try expect("PBSZ 0")
            try expect("PROT P")
        }

        let feat = try ask("FEAT")
        if feat.code == 211 {
            features = feat.lines.dropFirst().dropLast().map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        }
        if has("UTF8") { _ = try ask("OPTS UTF8 ON") }
        if let offered = features.first(where: { $0.hasPrefix("MLST ") }) {
            // Facts the server gives only when asked: the permissions and the owner.
            let facts = offered.dropFirst(5).split(separator: ";").map(String.init)
            let wanted = ["TYPE", "SIZE", "MODIFY", "PERM", "UNIX.MODE", "UNIX.OWNER", "UNIX.OWNERNAME"]
            let asked = facts.filter { wanted.contains($0.replacingOccurrences(of: "*", with: "")) }
            if asked.contains(where: { !$0.hasSuffix("*") }) {
                _ = try ask("OPTS MLST " + asked.map { $0.replacingOccurrences(of: "*", with: "").lowercased() + ";" }.joined())
            }
        }
        try expect("TYPE I")
        let pwd = try ask("PWD")
        if pwd.code == 257, let folder = FTPText.quoted(pwd.text) { home = FilePath.tidy(folder) }
    }

    private func has(_ feature: String) -> Bool {
        features.contains { $0 == feature || $0.hasPrefix(feature + " ") }
    }

    // MARK: Data connections

    /// Opens the second connection, the one bytes travel on: EPSV first, PASV when the server has no EPSV.
    private func dataWire() throws -> Wire {
        var port: Int?
        var host: String?
        if !client.ways.noEPSV {
            let answer = try ask("EPSV")
            if answer.code == 229, let said = FTPText.epsv(answer.text) {
                port = said
            } else if answer.code >= 500 || answer.code == 229 {
                client.learn { $0.noEPSV = true }
            } else {
                throw FTPRefusal(reply: answer)
            }
        }
        if port == nil {
            let answer = try expect("PASV", 227)
            guard let said = FTPText.pasv(answer.text) else { throw S3Error.server("Server", "The server's answer could not be read.") }
            port = said.port
            // A server behind a router often names its address on the inside, which leads nowhere from here.
            if said.host != wire.peerName, !FTPText.isPrivate(said.host) { host = said.host }
        }
        do {
            if let host { return try Wire.connect(host: host, port: port ?? 0, timeout: client.connectTimeout, stopper: wire.stopper) }
            return try Wire.connect(to: [wire.peer(port: port ?? 0)], name: client.login.host, timeout: client.connectTimeout, stopper: wire.stopper)
        } catch is CancellationError {
            broken = true
            throw CancellationError()
        }
    }

    /// One command that moves bytes on a connection of their own: a listing, a file down, a file up. `rest`
    /// is where in the file to start.
    private func transfer(_ command: String, rest: Int64 = 0, sending: Bool = false, _ body: (Wire) throws -> Void) throws {
        let data = try dataWire()
        do {
            if rest > 0 {
                let answer = try ask("REST \(rest)")
                guard answer.code == 350 else { throw answer.code >= 500 ? FTPFault.noRest : FTPRefusal(reply: answer) }
            }
            let first = try ask(command)
            guard (100..<200).contains(first.code) else {
                data.close()
                // Done without a byte moved, as some servers say of an empty folder.
                if first.isGood { return }
                throw FTPRefusal(reply: first)
            }
        } catch {
            data.close()
            throw error
        }
        do {
            if client.login.secure { try data.secure(host: client.login.host, session: session, resumes: true) }
            if sending { data.keepUnsentLow() }
            try body(data)
        } catch {
            // Stopped, or broken off in the middle. The data connection is closed first; the server then says
            // how the transfer ended, and with that heard this connection is in step and can be kept. What
            // the server has of an upload is all on its disk by then.
            data.shielded = true
            data.close()
            wire.shielded = true
            let last = try? rawReply(min(3, client.commandTimeout))
            wire.shielded = false
            if last == nil || last?.code == 421 { broken = true }
            // Under TLS a server may drop the session when a data connection breaks off, and one that insists
            // on that session then refuses every later one. The next call gets a new connection instead.
            if client.login.secure { broken = true }
            if error is WireError {
                if let last, !last.isGood { throw FTPRefusal(reply: last) }
                throw S3Error.server("Dropped")
            }
            throw error
        }
        data.close()
        // Not done until the server says so.
        let last = try reply(client.dataTimeout)
        guard last.isGood else { throw FTPRefusal(reply: last) }
    }

    private func collect(_ command: String) throws -> [String] {
        var all = Data()
        try transfer(command) { data in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = try buffer.withUnsafeMutableBytes { try data.read($0.baseAddress!, $0.count, timeout: client.dataTimeout) }
                if count == 0 { break }
                all.append(buffer, count: count)
            }
        }
        return all.split(separator: 10, omittingEmptySubsequences: true).map { line in
            FTPText.words(line.last == 13 ? Data(line.dropLast()) : Data(line))
        }
    }

    // MARK: Folders

    private func isFolder(_ path: String) throws -> Bool {
        try ask("CWD \(path)").isGood
    }

    /// A link says neither whether it leads to a folder nor how large the file it leads to is. Stepping
    /// into it tells the first, SIZE the second.
    private func follow(_ item: inout RemoteItem, at path: String) throws {
        item.isFolder = try isFolder(path)
        item.size = 0
        if !item.isFolder, !client.ways.noSize {
            let size = try ask("SIZE \(path)")
            if size.code == 213, let bytes = Int64(size.text) { item.size = bytes }
        }
    }

    fileprivate func list(_ path: String) throws -> [RemoteItem] {
        var found: [RemoteItem]?
        if has("MLSD") || has("MLST"), !client.ways.noMLSD {
            do {
                found = try collect("MLSD \(path)").compactMap { line -> RemoteItem? in
                    guard let fact = FTPText.facts(line), fact.kind != "cdir", fact.kind != "pdir" else { return nil }
                    return fact.item
                }
            } catch let refusal as FTPRefusal where refusal.reply.isUnknown {
                client.learn { $0.noMLSD = true }
            }
        }
        if found == nil {
            // The folder is stepped into and listed from there: a path after LIST is read differently from
            // server to server once it has a space or a dash in it.
            try expect("CWD \(path)")
            var lines: [String]?
            if !client.ways.plainList {
                do {
                    lines = try collect("LIST -a")
                } catch let refusal as FTPRefusal where refusal.reply.code >= 500 {
                    // Not every server knows -a, the way to ask for hidden files too.
                    lines = try collect("LIST")
                    client.learn { $0.plainList = true }
                }
            }
            found = FTPText.listing(try lines ?? collect("LIST"), now: Date())
        }
        var items = (found ?? []).filter { $0.name != "." && $0.name != ".." && !$0.name.isEmpty }
        var asked = 0
        for index in items.indices where !items[index].link.isEmpty && asked < 50 {
            try follow(&items[index], at: FilePath.join(path, items[index].name))
            asked += 1
        }
        return items
    }

    fileprivate func stat(_ path: String) throws -> RemoteItem? {
        let name = path.keyName
        if has("MLST"), !client.ways.noMLST {
            let answer = try ask("MLST \(path)")
            if answer.code == 250 {
                // The facts are on the line in the middle.
                guard let line = answer.lines.dropFirst().first(where: { $0.contains("=") }), let fact = FTPText.facts(String(line.drop(while: { $0 == " " }))) else { return nil }
                var item = fact.item
                item.name = name
                if fact.kind == "cdir" || fact.kind == "pdir" { item.isFolder = true }
                if !item.link.isEmpty { try follow(&item, at: path) }
                return item
            }
            guard answer.isUnknown else { return nil }
            client.learn { $0.noMLST = true }
        }
        if try isFolder(path) { return RemoteItem(name: name, isFolder: true) }
        if !client.ways.noSize {
            let size = try ask("SIZE \(path)")
            if size.code == 213, let bytes = Int64(size.text) {
                var item = RemoteItem(name: name, size: bytes)
                let time = try ask("MDTM \(path)")
                if time.code == 213 { item.modified = FTPText.stamp(time.text) }
                return item
            }
            guard size.isUnknown else { return nil }
            client.learn { $0.noSize = true }
        }
        // A server with neither: the folder above knows.
        do {
            return try list(FilePath.tidy(path + "/..")).first { $0.name == name }
        } catch is FTPRefusal {
            return nil
        }
    }

    fileprivate func removeFolder(_ path: String) throws {
        let answer = try ask("RMD \(path)")
        if answer.isGood { return }
        let refusal = FTPRefusal(reply: answer)
        if answer.code == 550 {
            if answer.text.lowercased().contains("not empty") { throw S3Error.server("NotEmpty") }
            // Many servers only say that it failed. A look inside tells why.
            if refusal.plain.code == "Server", let inside = try? list(path), !inside.isEmpty { throw S3Error.server("NotEmpty") }
        }
        throw refusal
    }

    fileprivate func rename(_ from: String, to: String) throws {
        func move() throws -> FTPReply {
            try expect("RNFR \(from)", 350)
            return try ask("RNTO \(to)")
        }
        var answer = try move()
        // Two spellings of one name may be one file to the server: never cleared out of its own way.
        let same = from.precomposedStringWithCanonicalMapping.lowercased() == to.precomposedStringWithCanonicalMapping.lowercased()
        if answer.code >= 500, !same, let there = try stat(to), !there.isFolder {
            // Some servers will not put one file over another. The one in the way goes first.
            try expect("DELE \(to)")
            answer = try move()
        }
        guard answer.isGood else { throw FTPRefusal(reply: answer) }
    }

    // MARK: Files

    fileprivate func fetch(_ path: String, offset: Int64, into handle: FileHandle, onBytes: (Int64) -> Void) throws {
        var skip: Int64 = client.ways.noRest ? offset : 0
        func pump(_ data: Wire) throws {
            var left = skip
            var buffer = [UInt8](repeating: 0, count: 128 * 1024)
            while true {
                let count = try buffer.withUnsafeMutableBytes { try data.read($0.baseAddress!, $0.count, timeout: client.dataTimeout) }
                if count == 0 { return }
                let passed = Int(min(Int64(count), left))
                left -= Int64(passed)
                if passed < count {
                    try handle.write(contentsOf: Data(buffer[passed..<count]))
                    onBytes(Int64(count - passed))
                }
            }
        }
        do {
            try transfer("RETR \(path)", rest: skip > 0 ? 0 : offset, pump)
        } catch FTPFault.noRest {
            // A server that cannot start in the middle sends the file whole; what is already here is let by.
            client.learn { $0.noRest = true }
            skip = offset
            try transfer("RETR \(path)", pump)
        }
    }

    fileprivate func store(_ file: URL, offset: Int64, to path: String, onBytes: (Int64) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        func pump(_ data: Wire) throws {
            try handle.seek(toOffset: UInt64(offset))
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try data.write(chunk, timeout: client.dataTimeout)
                onBytes(Int64(chunk.count))
            }
        }
        if offset > 0 {
            // Going on with a file the server has the start of.
            if has("REST STREAM"), !client.ways.noRestUp {
                do {
                    try transfer("STOR \(path)", rest: offset, sending: true, pump)
                    return
                } catch FTPFault.noRest {
                    client.learn { $0.noRestUp = true }
                }
            }
            try transfer("APPE \(path)", sending: true, pump)
            return
        }
        do {
            try transfer("STOR \(path)", sending: true, pump)
        } catch let refusal as FTPRefusal where refusal.reply.code == 550 || refusal.reply.code == 553 {
            // The folder it goes in may not be there yet, as when a whole folder is sent. Made, then once more.
            // Once more even when the folder is found there: another file of the same folder, sent beside
            // this one, may have made it a moment ago.
            if refusal.plain.code == "AccessDenied" { throw refusal }
            var folder = ""
            for part in FilePath.tidy(path + "/..").split(separator: "/") {
                folder += "/" + part
                if try stat(folder) == nil { _ = try ask("MKD \(folder)") }
            }
            try transfer("STOR \(path)", sending: true, pump)
        }
    }
}

// MARK: - What servers write

/// Reading the text of answers and listings.
enum FTPText {
    /// Bytes as text: UTF-8, or Latin-1 from a server that knows no better.
    static func words(_ bytes: Data) -> String {
        String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .isoLatin1) ?? ""
    }

    /// The folder in `257 "/home/mina" is the current directory`. A quote in a name is written twice.
    static func quoted(_ text: String) -> String? {
        guard let open = text.firstIndex(of: "\"") else { return nil }
        var out = ""
        var index = text.index(after: open)
        while index < text.endIndex {
            if text[index] == "\"" {
                let next = text.index(after: index)
                guard next < text.endIndex, text[next] == "\"" else { return out }
                out.append("\"")
                index = text.index(after: next)
            } else {
                out.append(text[index])
                index = text.index(after: index)
            }
        }
        return nil
    }

    /// The port in `229 Entering Extended Passive Mode (|||6446|)`.
    static func epsv(_ text: String) -> Int? {
        guard let open = text.lastIndex(of: "("), let close = text.lastIndex(of: ")"), open < close else { return nil }
        let inside = text[text.index(after: open)..<close]
        guard let mark = inside.first else { return nil }
        let parts = inside.split(separator: mark, omittingEmptySubsequences: false)
        guard parts.count == 5, let port = Int(parts[3]), (1...65535).contains(port) else { return nil }
        return port
    }

    /// The address and port in `227 Entering Passive Mode (192,168,1,2,19,137)`.
    static func pasv(_ text: String) -> (host: String, port: Int)? {
        var inside = Substring(text)
        if let open = text.firstIndex(of: "("), let close = text[open...].firstIndex(of: ")") { inside = text[text.index(after: open)..<close] }
        let numbers = inside.split(whereSeparator: { !$0.isASCII || !$0.isNumber }).compactMap { Int($0) }
        guard numbers.count >= 6 else { return nil }
        let six = numbers.suffix(6).map { $0 }
        guard six.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return (six[0..<4].map(String.init).joined(separator: "."), six[4] * 256 + six[5])
    }

    /// An address that only means something inside the network it is in.
    static func isPrivate(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (0, _), (192, 168), (169, 254): return true
        case (172, 16...31), (100, 64...127): return true
        default: return parts[0] >= 224
        }
    }

    /// 20260105123000 or 20260105123000.123, in UTC.
    static func stamp(_ text: String) -> Date? {
        let digits = Array(text.trimmingCharacters(in: .whitespaces).utf8.prefix(14))
        guard digits.count == 14, digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        func number(_ from: Int, _ count: Int) -> Int { digits[from..<(from + count)].reduce(0) { $0 * 10 + Int($1 - 0x30) } }
        return date(number(0, 4), number(4, 2), number(6, 2), number(8, 2), number(10, 2), number(12, 2))
    }

    static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Date? {
        guard (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else { return nil }
        return S3Date.parse(String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", year, month, day, hour, minute, second))
    }

    /// One line of MLSD or MLST: `type=file;size=3;modify=20260105123000; name`. `kind` is the type, in
    /// small letters.
    static func facts(_ line: String) -> (item: RemoteItem, kind: String)? {
        guard let space = line.firstIndex(of: " ") else { return nil }
        var item = RemoteItem(name: String(line[line.index(after: space)...]))
        var kind = "file"
        for fact in line[..<space].split(separator: ";") {
            guard let equals = fact.firstIndex(of: "=") else { continue }
            let value = String(fact[fact.index(after: equals)...])
            switch fact[..<equals].lowercased() {
            case "type":
                kind = value.lowercased()
                if kind.hasPrefix("os.unix=slink") || kind.hasPrefix("os.unix=symlink") {
                    // OS.unix=slink:/where/it/leads
                    let target = value.firstIndex(of: ":").map { String(value[value.index(after: $0)...]) } ?? ""
                    item.link = target.isEmpty ? "?" : target
                    kind = "link"
                }
            case "size": item.size = Int64(value) ?? 0
            case "modify": item.modified = stamp(value)
            case "unix.mode": if let bits = UInt32(value, radix: 8) { item.mode = FilePath.modeWords(bits) }
            case "unix.owner": if item.owner.isEmpty { item.owner = value }
            case "unix.ownername": item.owner = value
            default: break
            }
        }
        item.isFolder = kind == "dir"
        return (item, kind)
    }

    /// The lines of LIST, in whichever of the two usual styles the server writes.
    static func listing(_ lines: [String], now: Date) -> [RemoteItem] {
        lines.compactMap { unix($0, now: now) ?? dos($0) }
    }

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// Words with the place each ends at, so that a name can be cut out with its own spaces in it.
    private static func split(_ text: [Character], most: Int) -> [(text: String, end: Int)] {
        var words: [(String, Int)] = []
        var index = 0
        while index < text.count, words.count < most {
            while index < text.count, text[index] == " " || text[index] == "\t" { index += 1 }
            let start = index
            while index < text.count, text[index] != " ", text[index] != "\t" { index += 1 }
            if index > start { words.append((String(text[start..<index]), index)) }
        }
        return words
    }

    private static func clock(_ text: String) -> (hour: Int, minute: Int)? {
        let parts = text.split(separator: ":")
        guard parts.count >= 2, let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return (hour, minute)
    }

    /// `drwxr-xr-x 2 owner group 4096 Jan 5 12:30 name`, `… Jan 5 2025 name`, `… 2026-01-05 12:30 name`, and
    /// for a link `name -> where it leads`. The date is found first: what stands before it is the size, what
    /// follows it is the name. Times are taken as UTC.
    static func unix(_ line: String, now: Date) -> RemoteItem? {
        let text = Array(line)
        let words = split(text, most: 12)
        guard words.count >= 6, words[0].text.count >= 10, let kind = words[0].text.first, "-dlbcps".contains(kind) else { return nil }
        for at in 3..<(words.count - 1) {
            guard let size = Int64(words[at - 1].text) else { continue }
            var modified: Date?
            var last = at + 2
            let iso = words[at].text.split(separator: "-").compactMap { Int($0) }
            if iso.count == 3, words[at].text.count == 10, let time = clock(words[at + 1].text) {
                modified = date(iso[0], iso[1], iso[2], time.hour, time.minute)
                last = at + 1
            } else if at + 2 < words.count {
                // "Jan 5", or "5 Jan" as some write it.
                var month = months.firstIndex(of: words[at].text.lowercased().prefix(3).description)
                var day = Int(words[at + 1].text)
                if month == nil || day == nil {
                    month = months.firstIndex(of: words[at + 1].text.lowercased().prefix(3).description)
                    day = Int(words[at].text)
                }
                guard let month, let day, (1...31).contains(day) else { continue }
                if let time = clock(words[at + 2].text) {
                    // No year means the last twelve months.
                    let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: now).year ?? 1970
                    modified = date(year, month + 1, day, time.hour, time.minute)
                    if let guess = modified, guess.timeIntervalSince(now) > 2 * 86_400 { modified = date(year - 1, month + 1, day, time.hour, time.minute) }
                } else if let year = Int(words[at + 2].text), year > 1900 {
                    modified = date(year, month + 1, day)
                } else {
                    continue
                }
            } else {
                continue
            }
            guard modified != nil, words[last].end + 1 < text.count else { continue }
            var item = RemoteItem(name: String(text[(words[last].end + 1)...]), isFolder: kind == "d", size: size, modified: modified)
            item.mode = String(words[0].text.dropFirst().prefix(9))
            if at >= 4 { item.owner = words[2].text }
            if kind == "l" {
                if let arrow = item.name.range(of: " -> ") {
                    item.link = String(item.name[arrow.upperBound...])
                    item.name = String(item.name[..<arrow.lowerBound])
                } else {
                    item.link = "?"
                }
            }
            return item
        }
        return nil
    }

    /// `01-05-26  12:30PM       <DIR>          name` and `01-05-26  12:30PM              1234 name`, as IIS
    /// and other Windows servers write.
    static func dos(_ line: String) -> RemoteItem? {
        let text = Array(line)
        let words = split(text, most: 3)
        guard words.count == 3 else { return nil }
        let day = words[0].text.split(separator: "-").compactMap { Int($0) }
        guard day.count == 3, words[0].text.count >= 8 else { return nil }
        var hours = words[1].text.uppercased()
        let half = hours.hasSuffix("AM") || hours.hasSuffix("PM") ? String(hours.suffix(2)) : ""
        if !half.isEmpty { hours.removeLast(2) }
        guard var time = clock(hours) else { return nil }
        if half == "PM", time.hour < 12 { time.hour += 12 }
        if half == "AM", time.hour == 12 { time.hour = 0 }
        let year = day[2] < 70 ? 2000 + day[2] : (day[2] < 100 ? 1900 + day[2] : day[2])
        var start = words[2].end
        while start < text.count, text[start] == " " || text[start] == "\t" { start += 1 }
        guard start < text.count else { return nil }
        var item = RemoteItem(name: String(text[start...]), modified: date(year, day[0], day[1], time.hour, time.minute))
        if words[2].text.uppercased() == "<DIR>" {
            item.isFolder = true
        } else if let size = Int64(words[2].text) {
            item.size = size
        } else {
            return nil
        }
        return item
    }
}

// MARK: - Sockets

enum WireError: Error {
    /// Nothing moved for too long.
    case timeout
    /// The other end hung up, or the connection broke.
    case closed
}

/// The way a waiting call is told to stop: a flag, and a pipe that wakes whoever waits on a socket.
final class Stopper: @unchecked Sendable {
    private var ends: [Int32] = [-1, -1]
    private let lock = NSLock()
    private var flag = false

    init() {
        if pipe(&ends) != 0 { ends = [-1, -1] }
        for end in ends where end >= 0 { _ = fcntl(end, F_SETFL, fcntl(end, F_GETFL) | O_NONBLOCK) }
    }

    deinit {
        for end in ends where end >= 0 { close(end) }
    }

    var stopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }

    /// Readable once stopped.
    var signal: Int32 { ends[0] }

    func stop() {
        lock.lock()
        let first = !flag
        flag = true
        lock.unlock()
        if first, ends[1] >= 0 {
            var one: UInt8 = 1
            _ = write(ends[1], &one, 1)
        }
    }
}

/// One TCP connection. Reads and writes wait, but never longer than they are given and never past a stop.
final class Wire {
    private var fd: Int32
    private let address: [UInt8]
    private let name: String
    var stopper: Stopper?
    /// Goes on in spite of a stop: for the last words of a transfer that was stopped.
    var shielded = false
    private var layer: SecureWire?
    /// How long the socket may keep TLS waiting, and what the socket said when TLS only saw a failure.
    fileprivate var patience: TimeInterval = 30
    fileprivate var failure: Error?

    private init(fd: Int32, address: [UInt8], name: String) {
        self.fd = fd
        self.address = address
        self.name = name
    }

    deinit {
        // No goodbye from here: only the socket is let go.
        if fd >= 0 { Darwin.close(fd) }
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Connects to a host by name, trying each of its addresses.
    static func connect(host: String, port: Int, timeout: TimeInterval, stopper: Stopper?) throws -> Wire {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &found) == 0, found != nil else {
            throw S3Error.server("Unreachable", "No server called \(host).")
        }
        defer { freeaddrinfo(found) }
        var addresses: [[UInt8]] = []
        var next = found
        while let info = next {
            if let address = info.pointee.ai_addr {
                addresses.append(Array(UnsafeRawBufferPointer(start: address, count: Int(info.pointee.ai_addrlen))))
            }
            next = info.pointee.ai_next
        }
        return try connect(to: addresses, name: host, timeout: timeout, stopper: stopper)
    }

    /// Connects to the first address that answers. `name` is what the server is called when it does not.
    static func connect(to addresses: [[UInt8]], name: String, timeout: TimeInterval, stopper: Stopper?) throws -> Wire {
        let deadline = now + timeout
        var silent = false
        for address in addresses where address.count >= 2 {
            let fd = socket(Int32(address[1]), SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var yes: Int32 = 1
            // A server that hangs up mid-write must not take the app down with a signal.
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let wire = Wire(fd: fd, address: address, name: name)
            wire.stopper = stopper
            let result = address.withUnsafeBytes { Darwin.connect(fd, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count)) }
            if result != 0 {
                guard errno == EINPROGRESS else { continue }
                do {
                    try wire.wait(Int16(POLLOUT), until: deadline)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    silent = true
                    continue
                }
                var problem: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &problem, &length)
                if problem != 0 {
                    if problem == ETIMEDOUT { silent = true }
                    continue
                }
            }
            return wire
        }
        throw S3Error.server("Unreachable", silent ? "\(name) did not answer." : "Can't reach \(name).")
    }

    /// Short commands go out at once instead of waiting to be bundled.
    func quick() {
        var yes: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Keeps what is written and not yet sent small, so that bytes counted as sent are close to bytes that
    /// left, and a stop does not leave much still to go out.
    func keepUnsentLow() {
        var low: Int32 = 128 * 1024
        setsockopt(fd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &low, socklen_t(MemoryLayout<Int32>.size))
    }

    /// The other end's address with another port: where a data connection goes.
    func peer(port: Int) -> [UInt8] {
        var copy = address
        if copy.count >= 4 {
            copy[2] = UInt8(port >> 8 & 0xFF)
            copy[3] = UInt8(port & 0xFF)
        }
        return copy
    }

    /// The other end's address in numbers.
    var peerName: String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = address.withUnsafeBytes {
            getnameinfo($0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        }
        return result == 0 ? String(cString: host) : ""
    }

    /// Something is waiting to be read, or the connection is gone.
    var hasNews: Bool {
        guard fd >= 0 else { return true }
        var one = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&one, 1, 0) != 0
    }

    func close() {
        if let layer {
            patience = 2
            layer.close()
            self.layer = nil
        }
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    /// Waits until the socket can be read or written, the time is up, or the call is stopped.
    private func wait(_ events: Int16, until deadline: TimeInterval) throws {
        while true {
            if !shielded, stopper?.stopped == true { throw CancellationError() }
            let left = deadline - Self.now
            guard left > 0 else { throw WireError.timeout }
            guard fd >= 0 else { throw WireError.closed }
            var both = [pollfd(fd: fd, events: events, revents: 0), pollfd(fd: shielded ? -1 : (stopper?.signal ?? -1), events: Int16(POLLIN), revents: 0)]
            let count = poll(&both, 2, Int32(min(left, 1) * 1000) + 1)
            if count < 0, errno != EINTR { throw WireError.closed }
            if count > 0, both[0].revents != 0 { return }
        }
    }

    fileprivate func readRaw(_ buffer: UnsafeMutableRawPointer, _ count: Int, timeout: TimeInterval) throws -> Int {
        let deadline = Self.now + timeout
        while true {
            try wait(Int16(POLLIN), until: deadline)
            let got = recv(fd, buffer, count, 0)
            if got >= 0 { return got }
            if errno == EAGAIN || errno == EINTR { continue }
            throw WireError.closed
        }
    }

    fileprivate func writeRaw(_ buffer: UnsafeRawPointer, _ count: Int, timeout: TimeInterval) throws {
        var sent = 0
        while sent < count {
            // The time allowed is for standing still, not for the whole of it.
            try wait(Int16(POLLOUT), until: Self.now + timeout)
            let wrote = Darwin.send(fd, buffer + sent, count - sent, 0)
            if wrote > 0 {
                sent += wrote
            } else if errno != EAGAIN, errno != EINTR {
                throw WireError.closed
            }
        }
    }

    /// Reads what there is, up to `count` bytes. Zero means the other end is done.
    func read(_ buffer: UnsafeMutableRawPointer, _ count: Int, timeout: TimeInterval) throws -> Int {
        guard let layer else { return try readRaw(buffer, count, timeout: timeout) }
        patience = timeout
        return try layer.read(buffer, count)
    }

    func write(_ data: Data, timeout: TimeInterval) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            if let layer {
                patience = timeout
                try layer.write(base, raw.count)
            } else {
                try writeRaw(base, raw.count, timeout: timeout)
            }
        }
    }

    /// Starts TLS on the connection as it stands. From here on everything read and written goes through it.
    func secure(host: String, session: Data, resumes: Bool) throws {
        let layer: SecureWire = SecureTransportWire()
        patience = 30
        try layer.start(self, host: host, session: session, resumes: resumes)
        self.layer = layer
    }
}

// MARK: - TLS
//
// NEVER RUN AGAINST A REAL SERVER. Nothing below is reached unless a connection asks for TLS (login.secure);
// plain FTP does not touch it. The fake server of the checks speaks no TLS, so the checks do not cover it.
// It was tried by hand once, against a made-up TLS 1.2 server on this Mac with a certificate of its own
// making, and against nothing else.

/// What a connection needs of TLS, whoever provides it.
private protocol SecureWire: AnyObject {
    func start(_ wire: Wire, host: String, session: Data, resumes: Bool) throws
    func read(_ buffer: UnsafeMutableRawPointer, _ count: Int) throws -> Int
    func write(_ buffer: UnsafeRawPointer, _ count: Int) throws
    func close()
}

/// TLS by Secure Transport, the one thing in macOS that can start TLS on a socket already open and in use,
/// which is what FTP asks for. Apple marks it as old and points to Network.framework, which cannot do that;
/// it is reached through the protocol above, so the build stays quiet about it. It speaks TLS 1.2.
///
/// The server's certificate is checked against its name the way a browser would. A data connection carries
/// on the session of its control connection, as many servers insist, and is checked like the first if the
/// server starts a new session instead.
private final class SecureTransportWire: SecureWire {
    private var context: SSLContext?

    @available(macOS, deprecated: 10.15)
    func start(_ wire: Wire, host: String, session: Data, resumes: Bool) throws {
        let refused = S3Error.server("Unreachable", "No secure connection to \(host).")
        wire.failure = nil
        guard let context = SSLCreateContext(nil, .clientSide, .streamType) else { throw refused }
        SSLSetIOFuncs(context, { connection, data, length in
            Unmanaged<Wire>.fromOpaque(connection).takeUnretainedValue().secureRead(data, length)
        }, { connection, data, length in
            Unmanaged<Wire>.fromOpaque(connection).takeUnretainedValue().secureWrite(data, length)
        })
        SSLSetConnection(context, Unmanaged.passUnretained(wire).toOpaque())
        SSLSetProtocolVersionMin(context, .tlsProtocol12)
        SSLSetPeerDomainName(context, host, host.utf8.count)
        _ = session.withUnsafeBytes { SSLSetPeerID(context, $0.baseAddress, $0.count) }
        // The handshake stops when the server has shown its certificate, for the check below.
        SSLSetSessionOption(context, .breakOnServerAuth, true)
        var checked = false
        while true {
            let status = SSLHandshake(context)
            if status == errSecSuccess { break }
            if status == errSSLWouldBlock { continue }
            if status == errSSLPeerAuthCompleted {
                var trust: SecTrust?
                guard SSLCopyPeerTrust(context, &trust) == errSecSuccess, let trust else { throw refused }
                SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
                if !FTPClient.extraRoots.isEmpty {
                    SecTrustSetAnchorCertificates(trust, FTPClient.extraRoots as CFArray)
                    SecTrustSetAnchorCertificatesOnly(trust, false)
                }
                guard SecTrustEvaluateWithError(trust, nil) else { throw refused }
                checked = true
                continue
            }
            if let failure = wire.failure, failure is CancellationError { throw failure }
            throw refused
        }
        // No certificate was shown only when a session already checked was carried on.
        guard checked || resumes else { throw refused }
        self.context = context
    }

    @available(macOS, deprecated: 10.15)
    func read(_ buffer: UnsafeMutableRawPointer, _ count: Int) throws -> Int {
        guard let context else { throw WireError.closed }
        while true {
            var done = 0
            let status = SSLRead(context, buffer, count, &done)
            if done > 0 { return done }
            switch status {
            case errSecSuccess, errSSLWouldBlock: continue
            case errSSLClosedGraceful, errSSLClosedNoNotify: return 0
            default: throw failure(of: context)
            }
        }
    }

    @available(macOS, deprecated: 10.15)
    func write(_ buffer: UnsafeRawPointer, _ count: Int) throws {
        guard let context else { throw WireError.closed }
        var sent = 0
        while sent < count {
            var done = 0
            let status = SSLWrite(context, buffer + sent, count - sent, &done)
            sent += done
            guard status == errSecSuccess || status == errSSLWouldBlock else { throw failure(of: context) }
        }
    }

    /// Tells the other end that this is the end, so that it does not take a file for cut short.
    @available(macOS, deprecated: 10.15)
    func close() {
        if let context { SSLClose(context) }
        context = nil
    }

    @available(macOS, deprecated: 10.15)
    private func failure(of context: SSLContext) -> Error {
        var connection: SSLConnectionRef?
        guard SSLGetConnection(context, &connection) == errSecSuccess, let connection else { return WireError.closed }
        let wire = Unmanaged<Wire>.fromOpaque(connection).takeUnretainedValue()
        defer { wire.failure = nil }
        return wire.failure ?? WireError.closed
    }
}

extension Wire {
    /// Secure Transport asks for exactly so many bytes and is given them, or told why not.
    fileprivate func secureRead(_ data: UnsafeMutableRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
        let wanted = length.pointee
        var got = 0
        do {
            while got < wanted {
                let count = try readRaw(data + got, wanted - got, timeout: patience)
                if count == 0 {
                    length.pointee = got
                    return errSSLClosedGraceful
                }
                got += count
            }
            length.pointee = got
            return errSecSuccess
        } catch {
            failure = error
            length.pointee = got
            return errSSLClosedAbort
        }
    }

    fileprivate func secureWrite(_ data: UnsafeRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
        do {
            try writeRaw(data, length.pointee, timeout: patience)
            return errSecSuccess
        } catch {
            failure = error
            length.pointee = 0
            return errSSLClosedAbort
        }
    }
}
