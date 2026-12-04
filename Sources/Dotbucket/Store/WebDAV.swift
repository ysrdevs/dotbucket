import Foundation

/// A WebDAV server: folders and files over HTTP. Paths are counted from the folder the connection's address
/// names, however deep that is on the server; nothing above it is ever asked for.
///
/// The sign-in is Basic, sent with the first request. A server that asks for Digest instead gets a Digest
/// answer from then on.
final class WebDAVClient: FileServer, @unchecked Sendable {
    private let http: HTTP
    private let user: String
    private let password: String
    /// The address without its path: scheme, host and port.
    private let origin: URLComponents?
    /// The names of the folders the top folder lies under, as they are, not encoded.
    private let baseParts: [String]
    private let scheme: String
    private let hostName: String

    /// How often a request is tried when the server is busy or the line drops, and the first wait between tries.
    var maxAttempts = 4
    var backoff: TimeInterval = 0.4

    private let lock = NSLock()
    private var digest: Digest?
    private var signedIn = false
    private var wholeFilesOnly = false
    /// Folders seen to be there, so that a file going into one need not ask first.
    private var knownFolders = Set<String>()

    init(_ login: ServerLogin, http: HTTP = .shared) {
        self.http = http
        var parts = login.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        // https://name:password@host/ is read too, when no name was given beside it.
        if login.user.isEmpty, let named = parts?.user, !named.isEmpty {
            user = named
            password = parts?.password ?? login.password
        } else {
            user = login.user
            password = login.password
        }
        baseParts = (parts?.percentEncodedPath ?? "").split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        parts?.user = nil
        parts?.password = nil
        parts?.query = nil
        parts?.fragment = nil
        if parts?.host == nil { parts = nil }
        origin = parts
        scheme = parts?.scheme?.lowercased() ?? "https"
        hostName = parts?.host ?? login.host
    }

    var traits: StoreTraits {
        StoreTraits(scheme: scheme, host: hostName + baseParts.map { "/" + $0 }.joined(), hasBuckets: false, canShare: false, hasClasses: false, hasAddresses: true)
    }

    var removesWholeFolders: Bool { true }
    /// A file goes up in one request from its first byte: WebDAV has no way to add to a file.
    var resumesUploads: Bool { false }

    func homePath() async throws -> String { "/" }

    func shutDown() {}

    /// A typed path, or a pasted address. An address under the top folder is read from the top folder down.
    func parse(_ text: String, home: String?) -> S3Path? {
        guard var path = FilePath.parse(text) else { return nil }
        guard text.contains("://"), !baseParts.isEmpty else { return path }
        let base = baseParts.joined(separator: "/") + "/"
        if path.key.hasPrefix(base) {
            path.key.removeFirst(base.count)
        } else if path.key + "/" == base {
            path.key = ""
        }
        return path
    }

    func address(bucket: String, key: String) -> URL? {
        target(FilePath.path(key), folder: key.isEmpty || key.hasSuffix("/"))?.url
    }

    // MARK: Addresses

    /// Where a path is on the server: the whole address, and the path as it is written in the request.
    private func target(_ path: String, folder: Bool) -> (url: URL, uri: String)? {
        guard var parts = origin else { return nil }
        let names = baseParts + path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var uri = "/" + names.map { AWSEncode.encode($0, keepSlash: false) }.joined(separator: "/")
        if folder || names.isEmpty, !uri.hasSuffix("/") { uri += "/" }
        parts.percentEncodedPath = uri
        guard let url = parts.url else { return nil }
        return (url, uri)
    }

    /// The path of an address a server wrote: a whole address or a path, with or without a query.
    private static func path(of address: String, query: Bool) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = text.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://"), let scheme = text.range(of: "://") {
            let rest = text[scheme.upperBound...]
            text = rest.firstIndex(of: "/").map { String(rest[$0...]) } ?? "/"
        }
        if query, let mark = text.firstIndex(where: { $0 == "?" || $0 == "#" }) { text = String(text[..<mark]) }
        return text
    }

    /// The names along a path a server wrote, decoded. A name that was never encoded is taken as it is.
    private static func names(of path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map { $0.removingPercentEncoding ?? String($0) }
    }

    /// Names as compared: a server may write an accented letter as one character or as two.
    private static func same(_ a: [String], _ b: [String]) -> Bool {
        a.count == b.count && a.map(\.precomposedStringWithCanonicalMapping) == b.map(\.precomposedStringWithCanonicalMapping)
    }

    // MARK: One request

    struct Answer {
        var data: Data
        var response: HTTPURLResponse
        var status: Int { response.statusCode }
        func header(_ name: String) -> String? { response.value(forHTTPHeaderField: name) }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        func add(_ n: Int64) { lock.lock(); value += n; lock.unlock() }
        func take() -> Int64 { lock.lock(); defer { value = 0; lock.unlock() }; return value }
    }

    /// Sends one request, signed in, and tries again when that is the right thing: after the server asks
    /// for Digest, after it says a folder's address wants a closing slash, and when it is busy or the line
    /// dropped. `to` is where a move or copy goes; `file` is a body read from disk.
    private func perform(_ method: String, _ path: String, folder: Bool = false, to destination: String? = nil, headers: [String: String] = [:], body: Data? = nil, file: URL? = nil, onSent: ((Int64) -> Void)? = nil, onReceived: ((Int64) -> Void)? = nil) async throws -> Answer {
        var attempt = 0
        var folder = folder
        var signIns = 0
        var maybeDone = false
        let sent = Counter()
        let received = Counter()
        // Bytes counted during a try that failed are taken back, so progress never runs ahead.
        func rollBack() {
            let s = sent.take(), r = received.take()
            if s != 0 { onSent?(-s) }
            if r != 0 { onReceived?(-r) }
        }
        while true {
            attempt += 1
            try Task.checkCancellation()
            guard let target = target(path, folder: folder) else { throw LocalError("That address cannot be used.") }
            var request = URLRequest(url: target.url)
            request.httpMethod = method
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            if let destination, let there = self.target(destination, folder: folder) {
                request.setValue(there.url.absoluteString, forHTTPHeaderField: "Destination")
                request.setValue("T", forHTTPHeaderField: "Overwrite")
            }
            let nonce = sign(&request, method: method, uri: target.uri)

            let data: Data
            let response: HTTPURLResponse
            do {
                let countSent: ((Int64) -> Void)? = onSent.map { tell in { n in sent.add(n); tell(n) } }
                let countReceived: ((Int64) -> Void)? = onReceived.map { tell in { n in received.add(n); tell(n) } }
                if let file {
                    (data, response) = try await http.send(request, file: file, onSent: countSent, onReceived: countReceived)
                } else {
                    (data, response) = try await http.send(request, body: body, onSent: countSent, onReceived: countReceived)
                }
            } catch let error as URLError {
                rollBack()
                let retry: Bool
                switch error.code {
                case .timedOut, .networkConnectionLost, .cannotConnectToHost: retry = true
                default: retry = false
                }
                if retry, attempt < maxAttempts {
                    // The request may have arrived and only its answer been lost.
                    maybeDone = true
                    try await pause(attempt)
                    continue
                }
                throw S3Client.unreachable(error, host: hostName)
            } catch {
                rollBack()
                throw error
            }

            let status = response.statusCode
            if status != 401 { noteSignedIn() }
            if (200..<300).contains(status) {
                _ = sent.take(); _ = received.take()
                return Answer(data: data, response: response)
            }
            rollBack()
            if status == 401 {
                signIns += 1
                if signIns <= 3, answerChallenge(response, used: nonce) {
                    attempt -= 1
                    continue
                }
                throw Self.refusal(401, method: method)
            }
            if [301, 302, 307, 308].contains(status) {
                // Some servers want a folder's address to end in a slash and say so this way.
                let location = response.value(forHTTPHeaderField: "Location") ?? ""
                let there = Self.path(of: location, query: true)
                if !folder, there.hasSuffix("/"), Self.same(Self.names(of: there), Self.names(of: target.uri)) {
                    folder = true
                    attempt -= 1
                    continue
                }
                let words = scheme == "http" && location.lowercased().hasPrefix("https://") ? "Use https:// in the address." : "The address leads somewhere else."
                throw Self.refused(status, words)
            }
            // A try before this one got through before the line dropped: the work is done.
            if maybeDone, status == 404 {
                if method == "DELETE" { return Answer(data: Data(), response: response) }
                if method == "MOVE", let destination, (try? await item(at: destination)) != nil { return Answer(data: Data(), response: response) }
            }
            if [429, 500, 502, 503, 504].contains(status), attempt < maxAttempts {
                // A server in between that gave up waiting says nothing of what the one behind it did.
                if status == 502 || status == 504 { maybeDone = true }
                try await pause(attempt)
                continue
            }
            throw Self.refusal(status, method: method)
        }
    }

    private func pause(_ attempt: Int) async throws {
        let wait = backoff * pow(3, Double(attempt - 1)) * Double.random(in: 0.8...1.2)
        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
    }

    private static func refused(_ status: Int, _ words: String, code: String = "Server") -> S3Error {
        var error = S3Error.server(code, words)
        error.status = status
        return error
    }

    /// A refusal in a few plain words.
    private static func refusal(_ status: Int, method: String) -> S3Error {
        switch status {
        case 401: return refused(status, "", code: "BadLogin")
        case 403: return refused(status, "", code: "AccessDenied")
        case 404: return refused(status, "", code: "NotFound")
        case 405 where method == "MKCOL": return refused(status, "That name is taken.")
        case 405 where method == "PUT": return refused(status, "A folder has that name.")
        case 405, 501: return refused(status, "The server can't do that.")
        case 409: return refused(status, "The folder above is not there.")
        case 412: return refused(status, "That name is taken.")
        case 413: return refused(status, "Too large.")
        case 416: return refused(status, changedWords)
        case 423: return refused(status, "The file is locked.")
        case 507: return refused(status, "The server is full.")
        case 429, 500, 502, 503, 504: return refused(status, "", code: "ServiceUnavailable")
        default: return refused(status, "The server answered \(status).")
        }
    }

    private static let changedWords = "The file changed on the server."
    private static let notDAV = S3Error.server("Server", "That address is not a WebDAV folder.")

    // MARK: Sign-in

    private func noteSignedIn() {
        lock.lock(); signedIn = true; lock.unlock()
    }

    private var isSignedIn: Bool {
        lock.lock(); defer { lock.unlock() }
        return signedIn
    }

    /// Adds the sign-in to a request. Gives back the server's nonce when the sign-in was Digest.
    private func sign(_ request: inout URLRequest, method: String, uri: String) -> String? {
        guard !user.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        if digest != nil {
            digest!.count += 1
            request.setValue(digest!.answer(user: user, password: password, method: method, uri: uri), forHTTPHeaderField: "Authorization")
            return digest!.nonce
        }
        request.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        return nil
    }

    /// After a refusal: true when the request should go again, signed the way the server now asks. False
    /// when it has already had the right kind of answer and still refuses, so the name or password is wrong.
    private func answerChallenge(_ response: HTTPURLResponse, used nonce: String?) -> Bool {
        guard !user.isEmpty else { return false }
        let offered = Self.challenges(response.value(forHTTPHeaderField: "WWW-Authenticate") ?? "")
        guard let fields = offered.first(where: { $0.scheme == "digest" && Digest.canAnswer($0.fields) })?.fields else { return false }
        lock.lock(); defer { lock.unlock() }
        if let nonce {
            // Another request has had a newer question meanwhile: go again with that one.
            if let digest, digest.nonce != nonce { return true }
            // The server's question ran out; the password was not at fault.
            guard fields["stale"]?.lowercased() == "true" else { return false }
        }
        if digest?.nonce != fields["nonce"] { digest = Digest(fields) }
        return true
    }

    /// What a server asks for in WWW-Authenticate: each way of signing in it offers, with its fields.
    static func challenges(_ header: String) -> [(scheme: String, fields: [String: String])] {
        var found: [(scheme: String, fields: [String: String])] = []
        let c = Array(header)
        var i = 0
        func token() -> String {
            var out = ""
            while i < c.count, !" ,=\t\"".contains(c[i]) { out.append(c[i]); i += 1 }
            return out
        }
        while i < c.count {
            if c[i] == " " || c[i] == "," || c[i] == "\t" { i += 1; continue }
            let word = token()
            if word.isEmpty { i += 1; continue }
            var next = i
            while next < c.count, c[next] == " " { next += 1 }
            guard next < c.count, c[next] == "=", !found.isEmpty else {
                found.append((word.lowercased(), [:]))
                continue
            }
            i = next + 1
            while i < c.count, c[i] == " " { i += 1 }
            var value = ""
            if i < c.count, c[i] == "\"" {
                i += 1
                while i < c.count, c[i] != "\"" {
                    if c[i] == "\\", i + 1 < c.count { i += 1 }
                    value.append(c[i])
                    i += 1
                }
                i += 1
            } else {
                value = token()
            }
            found[found.count - 1].fields[word.lowercased()] = value
        }
        return found
    }

    /// A Digest question from the server, and the count of answers given to it.
    private struct Digest {
        var realm: String
        var nonce: String
        var opaque: String?
        /// As the server wrote it; nothing when it named none, which means MD5.
        var algorithm: String?
        /// The server wants each answer numbered and salted (qop=auth).
        var numbered: Bool
        var count = 0

        static func canAnswer(_ fields: [String: String]) -> Bool {
            guard fields["nonce"] != nil else { return false }
            guard ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"].contains((fields["algorithm"] ?? "MD5").uppercased()) else { return false }
            guard let ways = fields["qop"] else { return true }
            return ways.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "auth" }
        }

        init(_ fields: [String: String]) {
            realm = fields["realm"] ?? ""
            nonce = fields["nonce"] ?? ""
            opaque = fields["opaque"]
            algorithm = fields["algorithm"]
            numbered = fields["qop"] != nil
        }

        func answer(user: String, password: String, method: String, uri: String) -> String {
            let kind = (algorithm ?? "MD5").uppercased()
            func hash(_ text: String) -> String {
                kind.hasPrefix("SHA-256") ? Hash.sha256Hex(Data(text.utf8)) : Hash.md5Hex(Data(text.utf8))
            }
            func quoted(_ text: String) -> String {
                text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            }
            let salt = Hash.hex((0..<8).map { _ in UInt8.random(in: 0...255) })
            let number = String(format: "%08x", count)
            var one = hash("\(user):\(realm):\(password)")
            if kind.hasSuffix("-SESS") { one = hash("\(one):\(nonce):\(salt)") }
            let two = hash("\(method):\(uri)")
            let response = numbered ? hash("\(one):\(nonce):\(number):\(salt):auth:\(two)") : hash("\(one):\(nonce):\(two)")
            var out = "Digest username=\"\(quoted(user))\", realm=\"\(quoted(realm))\", nonce=\"\(quoted(nonce))\", uri=\"\(uri)\", response=\"\(response)\""
            if let algorithm { out += ", algorithm=\(algorithm)" }
            if numbered { out += ", qop=auth, nc=\(number), cnonce=\"\(salt)\"" }
            if let opaque { out += ", opaque=\"\(quoted(opaque))\"" }
            return out
        }
    }

    // MARK: Listings

    private static let question = Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/></D:prop></D:propfind>".utf8)

    private func ask(_ path: String, folder: Bool, depth: String) async throws -> [Found] {
        let answer = try await perform("PROPFIND", path, folder: folder, headers: ["Depth": depth, "Content-Type": "application/xml; charset=utf-8"], body: Self.question)
        guard let found = Self.read(answer.data) else { throw Self.notDAV }
        return found
    }

    private func names(_ path: String) -> [String] {
        baseParts + path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private func note(folder path: String) {
        lock.lock(); knownFolders.insert(path); lock.unlock()
    }

    private func knows(folder path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return path == "/" || knownFolders.contains(path)
    }

    /// Something was removed or moved away: nothing at or under it is known to be there any more.
    private func forget(_ path: String) {
        lock.lock()
        knownFolders = knownFolders.filter { $0 != path && !$0.hasPrefix(path + "/") }
        lock.unlock()
    }

    private static func parent(_ path: String) -> String {
        guard let cut = path.lastIndex(of: "/"), cut != path.startIndex else { return "/" }
        return String(path[..<cut])
    }

    func items(in path: String) async throws -> [RemoteItem] {
        var found = try await ask(path, folder: true, depth: "1")
        note(folder: path)
        // The folder asked about is in its own listing: the one with this path, or else the one above all others.
        let here = names(path)
        if let own = found.firstIndex(where: { Self.same($0.names, here) }) {
            found.remove(at: own)
        } else if let least = found.map(\.names.count).min(), found.filter({ $0.names.count == least }).count == 1, let own = found.firstIndex(where: { $0.names.count == least }) {
            found.remove(at: own)
        }
        return found.compactMap { $0.item.name.isEmpty ? nil : $0.item }
    }

    func item(at path: String) async throws -> RemoteItem? {
        let found: [Found]
        do {
            found = try await ask(path, folder: path == "/", depth: "0")
        } catch let error as S3Error where error.code == "NotFound" {
            return nil
        }
        let here = names(path)
        guard var item = (found.first { Self.same($0.names, here) } ?? found.first)?.item else { return nil }
        item.name = path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        if item.isFolder { note(folder: path) }
        return item
    }

    private struct Found {
        var names: [String]
        var item: RemoteItem
    }

    /// Reads a multistatus answer. Nil when the answer is something else.
    private static func read(_ data: Data) -> [Found]? {
        guard let root = Reader.parse(data), root.name == "multistatus" else { return nil }
        func good(_ status: String?) -> Bool {
            // "HTTP/1.1 200 OK". No status at all is taken as good.
            guard let words = status?.split(separator: " "), words.count >= 2, let number = Int(words[1]) else { return true }
            return (200..<300).contains(number)
        }
        var found: [Found] = []
        for response in root.all("response") {
            guard let href = response.string("href")?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty, good(response.string("status")) else { continue }
            let path = Self.path(of: href, query: false)
            let names = Self.names(of: path)
            var item = RemoteItem(name: names.last ?? "")
            var kindSaid = false
            // A server sorts what it knows and what it does not into separate blocks; only the first kind counts.
            for block in response.all("propstat") where good(block.string("status")) {
                guard let properties = block.first("prop") else { continue }
                if let kind = properties.first("resourcetype") {
                    kindSaid = true
                    if kind.first("collection") != nil { item.isFolder = true }
                }
                if let size = properties.string("getcontentlength").flatMap({ Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) { item.size = size }
                if let text = properties.string("getlastmodified")?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { item.modified = date(text) }
            }
            if !kindSaid, path.hasSuffix("/") { item.isFolder = true }
            if item.isFolder { item.size = 0 }
            found.append(Found(names: names, item: item))
        }
        return found
    }

    private static let zoned: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter
    }()

    private static let dateLock = NSLock()

    /// Sun, 06 Nov 1994 08:49:37 GMT, as HTTP writes dates; a zone in digits or a date as S3 writes it is read too.
    private static func date(_ text: String) -> Date? {
        if let date = S3Date.parseHTTP(text) ?? S3Date.parse(text) { return date }
        dateLock.lock(); defer { dateLock.unlock() }
        return zoned.date(from: text)
    }

    /// Reads XML into a tree with every name stripped of its prefix: D:href, d:href and href are all "href".
    private final class Reader: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []

        static func parse(_ data: Data) -> XMLNode? {
            let reader = Reader()
            let parser = XMLParser(data: data)
            parser.delegate = reader
            guard parser.parse() else { return nil }
            return reader.root
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let node = XMLNode(elementName.split(separator: ":").last.map(String.init) ?? elementName)
            if let parent = stack.last { parent.children.append(node) } else { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            stack.removeLast()
        }
    }

    // MARK: Folders and files

    func makeDirectory(_ path: String) async throws {
        _ = try await perform("MKCOL", path, folder: true)
        note(folder: path)
    }

    /// Makes a folder and those above it that are missing. One that is there is left as it is.
    private func makeFolders(_ path: String) async throws {
        guard !knows(folder: path) else { return }
        if let item = try await item(at: path) {
            guard item.isFolder else { throw LocalError("\(item.name) is a file.") }
            return
        }
        try await makeFolders(Self.parent(path))
        do {
            try await makeDirectory(path)
        } catch let error as S3Error where error.status == 405 {
            // Another file on its way to the same folder made it first.
            note(folder: path)
        }
    }

    /// The top folder is the connection itself: it is never removed or moved, whatever asks.
    private func notTheTop(_ path: String) throws {
        if path.split(separator: "/", omittingEmptySubsequences: true).isEmpty { throw LocalError("The top folder can't be deleted.") }
    }

    func removeFile(_ path: String) async throws {
        try notTheTop(path)
        _ = try await perform("DELETE", path)
        forget(path)
    }

    func removeDirectory(_ path: String) async throws {
        try notTheTop(path)
        _ = try await perform("DELETE", path, folder: true)
        forget(path)
    }

    func rename(_ from: String, to: String) async throws {
        guard !from.split(separator: "/", omittingEmptySubsequences: true).isEmpty, !to.split(separator: "/", omittingEmptySubsequences: true).isEmpty else { throw LocalError("The top folder can't be moved.") }
        _ = try await perform("MOVE", from, to: to)
        forget(from)
        forget(to)
    }

    func copyOnServer(_ from: String, to: String) async throws -> Bool {
        do {
            _ = try await perform("COPY", from, to: to)
            return true
        } catch let error as S3Error where error.status == 405 || error.status == 501 {
            // A server that cannot copy: the bytes go by way of this Mac.
            return false
        }
    }

    // MARK: Bytes

    /// Counts bytes as they arrive, but not the first ones of a file that are already here.
    private final class Skipper: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: Int64 = 0
        private let skip: Int64
        private let tell: @Sendable (Int64) -> Void

        init(_ skip: Int64, tell: @escaping @Sendable (Int64) -> Void) {
            self.skip = skip
            self.tell = tell
        }

        func add(_ n: Int64) {
            lock.lock()
            let before = max(seen - skip, 0)
            seen += n
            let after = max(seen - skip, 0)
            lock.unlock()
            if after != before { tell(after - before) }
        }

        func undo() {
            lock.lock()
            let all = seen
            lock.unlock()
            add(-all)
        }
    }

    private var sendsWholeFiles: Bool {
        get { lock.lock(); defer { lock.unlock() }; return wholeFilesOnly }
        set { lock.lock(); wholeFilesOnly = newValue; lock.unlock() }
    }

    func fetch(_ path: String, offset: Int64, size: Int64, into handle: FileHandle, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        // Bytes exactly as stored: a compressed file is not unpacked on the way.
        let plain = ["Accept-Encoding": "identity"]
        // An empty file, or one whose size the server never said: there is no run of bytes to ask for.
        guard size > 0 else {
            let answer = try await perform("GET", path, headers: plain, onReceived: onBytes)
            try handle.write(contentsOf: answer.data)
            return
        }
        let run = max(TransferTuning.chunkSize, 1)
        var at = offset
        while at < size {
            try Task.checkCancellation()
            if sendsWholeFiles {
                // This server sends whole files whatever is asked: take one, and keep what is not here yet.
                let skipper = Skipper(at, tell: onBytes)
                let answer = try await perform("GET", path, headers: plain, onReceived: { skipper.add($0) })
                guard Int64(answer.data.count) == size else {
                    skipper.undo()
                    throw LocalError(Self.changedWords)
                }
                try handle.write(contentsOf: answer.data.dropFirst(Int(at)))
                return
            }
            let last = min(at + run, size) - 1
            var headers = plain
            headers["Range"] = "bytes=\(at)-\(last)"
            let answer = try await perform("GET", path, headers: headers, onReceived: onBytes)
            let count = Int64(answer.data.count)
            if answer.status == 206 {
                guard count == last - at + 1, Self.start(ofRange: answer.header("Content-Range")) ?? at == at else {
                    onBytes(-count)
                    throw LocalError(Self.changedWords)
                }
                try handle.write(contentsOf: answer.data)
                at = last + 1
                continue
            }
            // The whole file came instead of the run asked for.
            if at > 0 || last < size - 1 { sendsWholeFiles = true }
            guard count == size else {
                onBytes(-count)
                throw LocalError(Self.changedWords)
            }
            // What was here already has been counted once before.
            if at > 0 { onBytes(-at) }
            try handle.write(contentsOf: answer.data.dropFirst(Int(at)))
            return
        }
    }

    /// The first byte of "bytes 100-199/1000".
    private static func start(ofRange header: String?) -> Int64? {
        guard let header, let space = header.firstIndex(of: " "), let dash = header.firstIndex(of: "-"), space < dash else { return nil }
        return Int64(header[header.index(after: space)..<dash].trimmingCharacters(in: .whitespaces))
    }

    func send(_ file: URL, offset: Int64, size: Int64, to path: String, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        guard offset == 0 else { throw LocalError("This server can't go on with an upload.") }
        guard FileManager.default.isReadableFile(atPath: file.path) else { throw LocalError("\(file.lastPathComponent) can't be read.") }
        var name = path.keyName
        if name.hasSuffix(FileServerNames.part) { name.removeLast(FileServerNames.part.count) }
        let headers = ["Content-Type": LocalNames.contentType(name)]
        // A file dropped with its folder goes where no folder is yet.
        let above = Self.parent(path)
        try await makeFolders(above)
        // The sign-in is settled first, so that a large file is not sent only to be asked who is sending it.
        if !user.isEmpty, !isSignedIn {
            do {
                _ = try await item(at: "/")
            } catch let error as S3Error where error.code == "BadLogin" {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {}
        }
        do {
            _ = try await perform("PUT", path, headers: headers, file: file, onSent: onBytes)
        } catch let error as S3Error where error.status == 409 {
            // The folder was thought to be there and is not.
            forget(above)
            try await makeFolders(above)
            _ = try await perform("PUT", path, headers: headers, file: file, onSent: onBytes)
        }
    }
}
