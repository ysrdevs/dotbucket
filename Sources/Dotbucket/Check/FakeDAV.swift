import Foundation

/// A small WebDAV server that runs inside the app and listens on this Mac only, for the checks. It keeps a
/// tree of folders and files in memory under a path of its own, asks for a Basic or Digest sign-in and checks
/// the answer itself, and can be told to misbehave: refuse, drop the line before or after doing the work, cut
/// an answer short, ignore the run of bytes asked for, or write its listings in the ways real servers differ.
final class FakeDAV: @unchecked Sendable {
    enum SignIn { case open, basic, digest }

    /// How a listing writes where a thing is.
    enum Hrefs {
        /// /dav/a%20b, as most servers do.
        case path
        /// http://host/dav/a%20b
        case address
        /// /dav/a b, with nothing encoded.
        case plain
    }

    struct Node {
        var isFolder = false
        var data = Data()
        var modified = Date()
    }

    /// A way to misbehave: the next `times` requests that match are answered with `status`. Status 0 closes
    /// the line without an answer. With `after` the work is done first and then the line is closed. With `cut`
    /// the answer is the right one but stops after that many bytes of its body. `location` sends the caller
    /// on to another address, with a status such as 301.
    struct Fault {
        var method: String?
        var contains: String?
        var status = 0
        var times = 1
        var after = false
        var cut: Int?
        var location: String?
    }

    /// One request as it arrived, and the status it was answered with (0 when the line was closed instead).
    struct Seen {
        var method: String
        /// The path exactly as the request wrote it, still encoded.
        var target: String
        /// The path below the server's own folder, decoded: "/a/b". Empty when it was outside.
        var path: String
        var headers: [String: String]
        var length: Int
        var status: Int
    }

    private struct Request {
        var method: String
        var target: String
        var headers: [String: String]
        var body: Data
    }

    private struct Response {
        var status: Int
        var headers: [(String, String)] = []
        var body = Data()
        /// A HEAD says how long the body would be without sending one.
        var saidLength: Int?
        var cut: Int?
    }

    let user = "me"
    let password = "made-up password: 1"
    let realm = "Fake DAV"

    private let lock = NSRecursiveLock()
    private var nodes: [String: Node] = ["/": Node(isFolder: true)]
    private var listener: Int32 = -1
    private(set) var port = 0
    private var log: [Seen] = []
    /// Requests for something outside the server's own folder, counted for as long as it runs.
    private(set) var strays = 0
    /// The Digest questions asked and still good to answer, and the ones grown too old.
    private var nonces = Set<String>()
    private var oldNonces = Set<String>()
    private var counts = Set<String>()
    private let opaque = "0000fake0000"
    private let mountParts: [String]

    // Settings; change them inside `with`.
    var signIn = SignIn.basic
    /// A Digest server that names Basic as well in its refusal, though it takes only Digest.
    var namesBasicToo = false
    /// MD5 or SHA-256.
    var digestAlgorithm = "MD5"
    var faults: [Fault] = []
    /// A GET answers with the whole file whatever run of bytes was asked for.
    var ignoresRange = false
    /// Bodies move at this many bytes a second, both ways.
    var bytesPerSecond: Int?
    /// When the line closes in the middle of a PUT, what arrived is kept as the file.
    var keepsPartial = false
    var hrefs = Hrefs.path
    /// Folders are written with a closing slash in listings.
    var folderSlash = true
    /// The prefix of every name in a listing: D:href, d:href, or with "" plain href in a default namespace.
    var prefix = "D"
    /// Listings say no dates.
    var noDates = false
    /// A folder asked for without its closing slash is answered with a redirect to the address with one.
    var strictSlashes = false
    /// The most bytes all files together may hold.
    var quota: Int?

    /// `mount` is the folder on the server that the tree lives under.
    init(mount: String = "/remote.php/dav/files/me") {
        mountParts = mount.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    func with<T>(_ body: (FakeDAV) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(self)
    }

    /// http://127.0.0.1:port
    var address: String { "http://127.0.0.1:\(port)" }
    /// The address of the top folder, closing slash included.
    var top: String { address + mountParts.map { "/" + $0 }.joined() + "/" }

    // MARK: What is stored, for the checks to fill and look at

    private static func parent(_ path: String) -> String {
        guard let cut = path.lastIndex(of: "/"), cut != path.startIndex else { return "/" }
        return String(path[..<cut])
    }

    private func tree(_ path: String) -> [String] {
        nodes.keys.filter { $0 == path || $0.hasPrefix(path == "/" ? "/" : path + "/") }
    }

    /// Makes a folder and every folder above it.
    func makeFolder(_ path: String, modified: Date = Date()) {
        with {
            var above = Self.parent(path)
            var missing: [String] = []
            while $0.nodes[above] == nil { missing.append(above); above = Self.parent(above) }
            for folder in missing { $0.nodes[folder] = Node(isFolder: true, modified: modified) }
            $0.nodes[path] = Node(isFolder: true, modified: modified)
        }
    }

    func put(_ path: String, _ data: Data = Data(), modified: Date = Date()) {
        with {
            if $0.nodes[Self.parent(path)] == nil { $0.makeFolder(Self.parent(path)) }
            $0.nodes[path] = Node(data: data, modified: modified)
        }
    }

    /// Takes a file or a whole folder away, as someone else using the server might.
    func remove(_ path: String) {
        with { server in server.tree(path).forEach { server.nodes[$0] = nil } }
    }

    func node(_ path: String) -> Node? { with { $0.nodes[path] } }
    func data(_ path: String) -> Data? { with { $0.nodes[path].flatMap { $0.isFolder ? nil : $0.data } } }
    func has(_ path: String) -> Bool { node(path) != nil }

    /// Everything at or under a folder, sorted, folders with a closing slash.
    func paths(under path: String = "/") -> [String] {
        with { server in server.tree(path).filter { $0 != path }.map { server.nodes[$0]!.isFolder ? $0 + "/" : $0 }.sorted() }
    }

    var seen: [Seen] { with { $0.log } }
    func clearLog() { with { $0.log = [] } }
    /// The requests of one method, and with a path containing some text, that were seen.
    func seen(_ method: String?, _ contains: String? = nil) -> [Seen] {
        seen.filter { (method == nil || $0.method == method) && (contains == nil || $0.path.contains(contains!)) }
    }

    /// Makes every Digest question asked so far too old to answer, as a server does after a while.
    func expireNonce() {
        with {
            $0.oldNonces.formUnion($0.nonces)
            $0.nonces = []
        }
    }

    // MARK: The listener

    /// Starts listening on a free port of 127.0.0.1. Nothing outside this Mac can reach it.
    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalError("no socket") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 128) == 0 else { close(fd); throw LocalError("no port") }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        port = Int(UInt16(bigEndian: actual.sin_port))
        listener = fd
        let thread = Thread { [weak self] in
            while true {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 { break }
                var yes: Int32 = 1
                // A caller that hangs up mid-answer must not take the app down with a signal.
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                let worker = Thread { self?.serve(client) }
                worker.stackSize = 1 << 20
                worker.start()
            }
        }
        thread.name = "fake-dav"
        thread.start()
    }

    func stop() {
        if listener >= 0 { close(listener); listener = -1 }
    }

    /// A port of this Mac that nothing listens on.
    static func deadPort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 1 }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return Int(UInt16(bigEndian: actual.sin_port))
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 256 * 1024)
        let end = Data("\r\n\r\n".utf8)
        while true {
            var headEnd = buffer.range(of: end)
            while headEnd == nil {
                let n = recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { return }
                buffer.append(contentsOf: chunk[0..<n])
                headEnd = buffer.range(of: end)
            }
            guard let headEnd, let head = String(data: buffer.subdata(in: buffer.startIndex..<headEnd.lowerBound), encoding: .utf8) else { return }
            buffer = buffer.subdata(in: headEnd.upperBound..<buffer.endIndex)
            let lines = head.components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            guard first.count >= 2 else { return }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            var request = Request(method: String(first[0]), target: String(first[1]), headers: headers, body: Data())
            let length = Int(headers["content-length"] ?? "") ?? 0
            let rate = with { $0.bytesPerSecond }
            var began = false
            while buffer.count < length {
                let n = recv(fd, &chunk, min(chunk.count, rate.map { max($0 / 20, 1024) } ?? chunk.count), 0)
                if n <= 0 {
                    request.body = buffer
                    hungUp(request)
                    return
                }
                buffer.append(contentsOf: chunk[0..<n])
                if request.method == "PUT" {
                    request.body = buffer
                    arriving(request, first: !began)
                    began = true
                }
                if let rate { usleep(useconds_t(Double(n) / Double(rate) * 1_000_000)) }
            }
            request.body = buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + length))
            buffer = buffer.subdata(in: (buffer.startIndex + length)..<buffer.endIndex)

            guard let response = answer(request) else { return }
            var text = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
            var all = response.headers
            all.append(("Content-Length", String(response.saidLength ?? response.body.count)))
            all.append(("Date", S3Date.httpString(Date())))
            all.append(("Server", "FakeDAV"))
            for (name, value) in all { text += "\(name): \(value)\r\n" }
            text += "\r\n"
            var out = Data(text.utf8)
            if request.method != "HEAD" { out.append(response.cut.map { response.body.prefix($0) } ?? response.body) }
            guard write(fd, out, rate: request.method == "GET" ? rate : nil), response.cut == nil else { return }
            if headers["connection"]?.lowercased() == "close" { return }
        }
    }

    private func write(_ fd: Int32, _ data: Data, rate: Int?) -> Bool {
        var offset = 0
        let slice = rate.map { max($0 / 20, 1024) } ?? 1 << 20
        return data.withUnsafeBytes { raw -> Bool in
            while offset < data.count {
                let n = send(fd, raw.baseAddress! + offset, min(slice, data.count - offset), 0)
                if n <= 0 { return false }
                offset += n
                if let rate { usleep(useconds_t(Double(n) / Double(rate) * 1_000_000)) }
            }
            return true
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 207: return "Multi-Status"
        case 301: return "Moved Permanently"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 412: return "Precondition Failed"
        case 415: return "Unsupported Media Type"
        case 416: return "Range Not Satisfiable"
        case 423: return "Locked"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 507: return "Insufficient Storage"
        default: return "Status"
        }
    }

    // MARK: Answers

    /// Where a request points: the path under this server's folder, and whether it was written with a
    /// closing slash. Nil when it points outside.
    private func place(_ target: String) -> (path: String, slash: Bool)? {
        var text = target
        if let scheme = text.range(of: "://") {
            let rest = text[scheme.upperBound...]
            text = rest.firstIndex(of: "/").map { String(rest[$0...]) } ?? "/"
        }
        if let mark = text.firstIndex(of: "?") { text = String(text[..<mark]) }
        let parts = text.split(separator: "/", omittingEmptySubsequences: true).map { $0.removingPercentEncoding ?? String($0) }
        guard parts.count >= mountParts.count, Array(parts.prefix(mountParts.count)) == mountParts else { return nil }
        return ("/" + parts.dropFirst(mountParts.count).joined(separator: "/"), text.hasSuffix("/"))
    }

    private func answer(_ request: Request) -> Response? {
        lock.lock(); defer { lock.unlock() }
        let response = respond(request)
        if place(request.target) == nil { strays += 1 }
        log.append(Seen(method: request.method, target: request.target, path: place(request.target)?.path ?? "", headers: request.headers, length: request.body.count, status: response?.status ?? 0))
        return response
    }

    private func respond(_ request: Request) -> Response? {
        if let refusal = authorize(request) { return refusal }
        let path = place(request.target)?.path ?? ""
        if let index = faults.firstIndex(where: { $0.times > 0 && ($0.method == nil || $0.method == request.method) && ($0.contains == nil || path.contains($0.contains!)) }) {
            faults[index].times -= 1
            let fault = faults[index]
            if fault.after {
                _ = handle(request)
                return nil
            }
            if let cut = fault.cut {
                var response = handle(request)
                response.cut = cut
                return response
            }
            return fault.status == 0 ? nil : Response(status: fault.status, headers: fault.location.map { [("Location", $0)] } ?? [])
        }
        return handle(request)
    }

    /// The line closed before the whole body came.
    private func hungUp(_ request: Request) {
        lock.lock(); defer { lock.unlock() }
        log.append(Seen(method: request.method, target: request.target, path: place(request.target)?.path ?? "", headers: request.headers, length: request.body.count, status: 0))
    }

    /// More of a PUT's body came. A server that writes as it reads has a file from the first bytes on, and
    /// is left with half of one when the line closes.
    private func arriving(_ request: Request, first: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard keepsPartial, let path = place(request.target)?.path else { return }
        if first {
            guard authorize(request, use: false) == nil, nodes[Self.parent(path)]?.isFolder == true, nodes[path]?.isFolder != true else { return }
            nodes[path] = Node(data: request.body)
        } else if nodes[path]?.isFolder == false {
            // Deleted meanwhile, it stays deleted.
            nodes[path]!.data = request.body
        }
    }

    private func handle(_ request: Request) -> Response {
        guard let (path, slash) = place(request.target) else { return Response(status: 404) }
        let node = nodes[path]
        if strictSlashes, !slash, path != "/", node?.isFolder == true {
            return Response(status: 301, headers: [("Location", address + request.target + "/")])
        }
        switch request.method {
        case "OPTIONS":
            return Response(status: 200, headers: [("DAV", "1, 2"), ("Allow", "OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, MKCOL, MOVE, COPY")])
        case "PROPFIND":
            guard let node else { return Response(status: 404) }
            let depth = request.headers["depth"] ?? "infinity"
            guard depth == "0" || depth == "1" else { return Response(status: 403) }
            var listed = [(path, node)]
            if depth == "1", node.isFolder {
                for key in nodes.keys.sorted() where key != "/" && Self.parent(key) == path { listed.append((key, nodes[key]!)) }
            }
            return Response(status: 207, headers: [("Content-Type", "application/xml; charset=utf-8")], body: Data(multistatus(listed).utf8))
        case "GET", "HEAD":
            return get(node, request)
        case "PUT":
            if node?.isFolder == true { return Response(status: 405) }
            guard nodes[Self.parent(path)]?.isFolder == true else { return Response(status: 409) }
            if let quota {
                let held = nodes.values.reduce(0) { $0 + $1.data.count } - (node?.data.count ?? 0)
                if held + request.body.count > quota { return Response(status: 507) }
            }
            nodes[path] = Node(data: request.body)
            return Response(status: node == nil ? 201 : 204)
        case "MKCOL":
            if !request.body.isEmpty { return Response(status: 415) }
            if node != nil { return Response(status: 405) }
            guard nodes[Self.parent(path)]?.isFolder == true else { return Response(status: 409) }
            nodes[path] = Node(isFolder: true)
            return Response(status: 201)
        case "DELETE":
            guard node != nil else { return Response(status: 404) }
            guard path != "/" else { return Response(status: 403) }
            for key in tree(path) { nodes[key] = nil }
            return Response(status: 204)
        case "MOVE", "COPY":
            guard let header = request.headers["destination"] else { return Response(status: 400) }
            // Somewhere this server does not keep.
            guard let to = place(header)?.path else { return Response(status: 502) }
            guard node != nil else { return Response(status: 404) }
            guard to != path, path != "/", !to.hasPrefix(path + "/") else { return Response(status: 403) }
            guard nodes[Self.parent(to)]?.isFolder == true else { return Response(status: 409) }
            let existed = nodes[to] != nil
            if existed {
                if request.headers["overwrite"]?.uppercased() == "F" { return Response(status: 412) }
                for key in tree(to) { nodes[key] = nil }
            }
            for key in tree(path) {
                nodes[to + key.dropFirst(path.count)] = nodes[key]
                if request.method == "MOVE" { nodes[key] = nil }
            }
            return Response(status: existed ? 204 : 201)
        default:
            return Response(status: 405)
        }
    }

    private func get(_ node: Node?, _ request: Request) -> Response {
        guard let node else { return Response(status: 404) }
        guard !node.isFolder else { return Response(status: 405) }
        var headers: [(String, String)] = [
            ("Last-Modified", S3Date.httpString(node.modified)), ("Content-Type", "application/octet-stream"), ("ETag", "\"\(Hash.md5Hex(node.data))\""),
        ]
        if !ignoresRange { headers.append(("Accept-Ranges", "bytes")) }
        if request.method == "HEAD" { return Response(status: 200, headers: headers, saidLength: node.data.count) }
        let total = node.data.count
        if !ignoresRange, let range = request.headers["range"], range.hasPrefix("bytes=") {
            let ends = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard ends.count == 2, let first = Int(ends[0]), first < total else {
                return Response(status: 416, headers: [("Content-Range", "bytes */\(total)")])
            }
            let last = min(Int(ends[1]) ?? total - 1, total - 1)
            guard first <= last else { return Response(status: 416, headers: [("Content-Range", "bytes */\(total)")]) }
            headers.append(("Content-Range", "bytes \(first)-\(last)/\(total)"))
            return Response(status: 206, headers: headers, body: node.data.subdata(in: (node.data.startIndex + first)..<(node.data.startIndex + last + 1)))
        }
        return Response(status: 200, headers: headers, body: node.data)
    }

    // MARK: Listings

    private func href(_ path: String, isFolder: Bool) -> String {
        let parts = mountParts + path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var text: String
        switch hrefs {
        case .path, .address: text = "/" + parts.map { AWSEncode.encode($0, keepSlash: false) }.joined(separator: "/")
        case .plain: text = "/" + parts.joined(separator: "/")
        }
        if isFolder, folderSlash, !text.hasSuffix("/") { text += "/" }
        if hrefs == .address { text = address + text }
        return XMLNode.escape(text)
    }

    private func multistatus(_ listed: [(String, Node)]) -> String {
        func tag(_ name: String) -> String { prefix.isEmpty ? name : "\(prefix):\(name)" }
        let space = prefix.isEmpty ? "xmlns=\"DAV:\"" : "xmlns:\(prefix)=\"DAV:\""
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<\(tag("multistatus")) \(space)>\n"
        for (path, node) in listed {
            xml += "<\(tag("response"))>\n  <\(tag("href"))>\(href(path, isFolder: node.isFolder))</\(tag("href"))>\n  <\(tag("propstat"))><\(tag("prop"))>"
            xml += node.isFolder ? "<\(tag("resourcetype"))><\(tag("collection"))/></\(tag("resourcetype"))>" : "<\(tag("resourcetype"))/>"
            if !node.isFolder { xml += "<\(tag("getcontentlength"))>\(node.data.count)</\(tag("getcontentlength"))>" }
            if !noDates { xml += "<\(tag("getlastmodified"))>\(S3Date.httpString(node.modified))</\(tag("getlastmodified"))>" }
            xml += "</\(tag("prop"))><\(tag("status"))>HTTP/1.1 200 OK</\(tag("status"))></\(tag("propstat"))>\n"
            // What a folder has no answer for comes in a block of its own, marked as not found.
            if node.isFolder || noDates {
                xml += "  <\(tag("propstat"))><\(tag("prop"))>"
                if node.isFolder { xml += "<\(tag("getcontentlength"))/>" }
                if noDates { xml += "<\(tag("getlastmodified"))/>" }
                xml += "</\(tag("prop"))><\(tag("status"))>HTTP/1.1 404 Not Found</\(tag("status"))></\(tag("propstat"))>\n"
            }
            xml += "</\(tag("response"))>\n"
        }
        return xml + "</\(tag("multistatus"))>\n"
    }

    // MARK: Sign-in

    /// Nil when the request is signed in; else the refusal. `use` marks a Digest answer as spent.
    private func authorize(_ request: Request, use: Bool = true) -> Response? {
        let given = request.headers["authorization"] ?? ""
        switch signIn {
        case .open:
            return nil
        case .basic:
            if given == "Basic " + Data("\(user):\(password)".utf8).base64EncodedString() { return nil }
            return Response(status: 401, headers: [("WWW-Authenticate", "Basic realm=\"\(realm)\", charset=\"UTF-8\"")])
        case .digest:
            let proof = proof(request, given, use: use)
            if proof == .good { return nil }
            // Every refusal asks a question of its own.
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            if use { nonces.insert(nonce) }
            var question = "Digest realm=\"\(realm)\", qop=\"auth\", nonce=\"\(nonce)\", opaque=\"\(opaque)\", algorithm=\(digestAlgorithm)"
            if proof == .stale { question += ", stale=true" }
            var headers = [("WWW-Authenticate", question)]
            if namesBasicToo { headers.append(("WWW-Authenticate", "Basic realm=\"\(realm)\"")) }
            return Response(status: 401, headers: headers)
        }
    }

    private enum Proof { case good, stale, bad }

    /// Works a Digest answer out again from the password and compares.
    private func proof(_ request: Request, _ given: String, use: Bool) -> Proof {
        guard given.hasPrefix("Digest ") else { return .bad }
        var fields: [String: String] = [:]
        var name = "", value = "", inName = true, quoted = false, escaped = false
        func keep() {
            if !name.isEmpty { fields[name.trimmingCharacters(in: .whitespaces).lowercased()] = value }
            name = ""; value = ""; inName = true
        }
        for character in given.dropFirst(7) {
            if escaped { value.append(character); escaped = false; continue }
            if quoted {
                if character == "\\" { escaped = true } else if character == "\"" { quoted = false } else { value.append(character) }
                continue
            }
            switch character {
            case ",": keep()
            case "=" where inName: inName = false
            case "\"" where !inName: quoted = true
            case " " where !inName && value.isEmpty: break
            default: if inName { name.append(character) } else { value.append(character) }
            }
        }
        keep()
        guard fields["username"] == user, fields["realm"] == realm, fields["uri"] == request.target, fields["opaque"] == opaque, fields["algorithm"] == digestAlgorithm else { return .bad }
        guard fields["qop"] == "auth", let count = fields["nc"], count.count == 8, UInt32(count, radix: 16) != nil, let salt = fields["cnonce"], !salt.isEmpty else { return .bad }
        guard let said = fields["nonce"], let response = fields["response"] else { return .bad }
        func hash(_ text: String) -> String {
            digestAlgorithm == "SHA-256" ? Hash.sha256Hex(Data(text.utf8)) : Hash.md5Hex(Data(text.utf8))
        }
        let one = hash("\(user):\(realm):\(password)")
        let two = hash("\(request.method):\(request.target)")
        guard hash("\(one):\(said):\(count):\(salt):auth:\(two)") == response else { return .bad }
        guard nonces.contains(said) else { return oldNonces.contains(said) ? .stale : .bad }
        // An answer may be used once.
        if use {
            guard counts.insert("\(said):\(count)").inserted else { return .bad }
        } else if counts.contains("\(said):\(count)") {
            return .bad
        }
        return .good
    }
}
