import CryptoKit
import Foundation

/// A small S3 server that runs inside the app and listens on this Mac only. The checks and the pictures talk
/// to it through the same client, signing and sockets as a real service, so nothing needs an account.
///
/// It checks every signature on its own (it rebuilds the canonical request from the bytes it received), lists
/// with paging and folders, takes uploads in parts, copies, deletes in batches, and can be told to misbehave:
/// refuse, stall, drop the line, answer for another region, or run a clock that is off.
final class FakeS3: @unchecked Sendable {
    struct Stored {
        var data: Data
        var etag: String
        var modified: Date
        var contentType: String
        var storageClass = "STANDARD"
        var metadata: [String: String] = [:]
        var headers: [String: String] = [:]
        /// For pictures: a size to report that the bytes do not have to back.
        var saidSize: Int64?
        var size: Int64 { saidSize ?? Int64(data.count) }
    }

    struct Upload {
        var bucket: String
        var key: String
        var contentType: String
        var metadata: [String: String]
        var parts: [Int: Data] = [:]
        var started = Date()
    }

    /// A way to misbehave: the next `times` requests that match are answered with `status` and `code`.
    /// Status 0 closes the line without an answer.
    struct Fault {
        var method: String?
        var contains: String?
        var status: Int
        var code: String
        var times: Int
    }

    struct Request {
        var method: String
        var path: String
        var query: String
        var headers: [String: String]
        var body: Data
        var items: [(String, String)] {
            query.split(separator: "&", omittingEmptySubsequences: true).map { pair in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return (String(parts[0]).removingPercentEncoding ?? String(parts[0]), parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : "")
            }
        }
    }

    struct Response {
        var status: Int
        var headers: [(String, String)] = []
        var body = Data()
        /// A HEAD says how long the body would be without sending one.
        var saidLength: Int?
    }

    let accessKey = "AKIDDOTBUCKETEXAMPLE0001"
    let secretKey = "made/up+secret/for/the/checks/only/0001"

    private let lock = NSRecursiveLock()
    private var buckets: [String: [String: Stored]] = [:]
    private var sorted: [String: [String]] = [:]
    private var bucketRegions: [String: String] = [:]
    private var uploads: [String: Upload] = [:]
    private var listener: Int32 = -1
    private var listener6: Int32 = -1
    private(set) var port = 0
    private var requestLog: [String] = []

    // Settings; change them inside `with`.
    var region = "us-east-1"
    var sessionToken: String?
    /// The key may not list buckets.
    var denyListBuckets = false
    /// The key may only list and touch this bucket at or under this prefix.
    var scope: (bucket: String, prefix: String)?
    var faults: [Fault] = []
    /// Every answer waits this long.
    var delay: TimeInterval = 0
    /// Bodies move at this many bytes a second, both ways.
    var bytesPerSecond: Int?
    /// How far this server's clock is from the Mac's.
    var clockSkew: TimeInterval = 0
    /// Names in listings as they are, as a service that does not know encoding-type sends them.
    var plainNames = false
    var noBatchDelete = false
    var minPartSize = 5 << 20
    var maxSingleCopy: Int64 = 5 << 30

    func with<T>(_ body: (FakeS3) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(self)
    }

    // MARK: What is stored, for the checks to fill and look at

    func makeBucket(_ name: String, region: String? = nil) {
        with { $0.buckets[name] = $0.buckets[name] ?? [:]; $0.bucketRegions[name] = region ?? $0.region; $0.sorted[name] = nil }
    }

    func put(_ bucket: String, _ key: String, _ data: Data = Data(), type: String = "application/octet-stream", modified: Date = Date(), storageClass: String = "STANDARD", metadata: [String: String] = [:], headers: [String: String] = [:], saidSize: Int64? = nil) {
        with {
            if $0.buckets[bucket] == nil { $0.buckets[bucket] = [:]; $0.bucketRegions[bucket] = $0.region }
            $0.buckets[bucket]![key] = Stored(data: data, etag: Hash.md5Hex(data), modified: modified, contentType: type, storageClass: storageClass, metadata: metadata, headers: headers, saidSize: saidSize)
            $0.sorted[bucket] = nil
        }
    }

    func put(_ bucket: String, _ key: String, text: String, type: String = "text/plain") {
        put(bucket, key, Data(text.utf8), type: type)
    }

    func remove(_ bucket: String, _ key: String) {
        with { $0.buckets[bucket]?[key] = nil; $0.sorted[bucket] = nil }
    }

    func object(_ bucket: String, _ key: String) -> Stored? { with { $0.buckets[bucket]?[key] } }
    func keys(_ bucket: String) -> [String] { with { $0.sortedKeys(bucket) } }
    var pendingUploads: Int { with { $0.uploads.count } }
    /// Forgets every unfinished upload, as a service does after its time limit.
    func dropUploads() { with { $0.uploads = [:] } }
    var requests: [String] { with { $0.requestLog } }
    func clearLog() { with { $0.requestLog = [] } }
    func requests(with text: String) -> Int { requests.filter { $0.contains(text) }.count }

    private func sortedKeys(_ bucket: String) -> [String] {
        if let keys = sorted[bucket] { return keys }
        let keys = (buckets[bucket] ?? [:]).keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        sorted[bucket] = keys
        return keys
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
        accept(on: fd)

        // The same port on ::1, so that names like bucket.localhost connect at the first try.
        let fd6 = socket(AF_INET6, SOCK_STREAM, 0)
        if fd6 >= 0 {
            setsockopt(fd6, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd6, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
            var address6 = sockaddr_in6()
            address6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address6.sin6_family = sa_family_t(AF_INET6)
            address6.sin6_port = UInt16(port).bigEndian
            address6.sin6_addr = in6addr_loopback
            let bound6 = withUnsafePointer(to: &address6) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            if bound6 == 0, listen(fd6, 128) == 0 {
                listener6 = fd6
                accept(on: fd6)
            } else {
                close(fd6)
            }
        }
    }

    func stop() {
        if listener >= 0 { close(listener); listener = -1 }
        if listener6 >= 0 { close(listener6); listener6 = -1 }
    }

    /// http://127.0.0.1:port
    var address: String { "http://127.0.0.1:\(port)" }
    /// http://localhost:port, for addressing a bucket by host name (bucket.localhost).
    var namedAddress: String { "http://localhost:\(port)" }

    private func accept(on fd: Int32) {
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
        thread.name = "fake-s3"
        thread.start()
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
            let length = Int(headers["content-length"] ?? "") ?? 0
            let rate = with { $0.bytesPerSecond }
            while buffer.count < length {
                let n = recv(fd, &chunk, min(chunk.count, rate.map { max($0 / 20, 1024) } ?? chunk.count), 0)
                if n <= 0 { return }
                buffer.append(contentsOf: chunk[0..<n])
                if let rate { usleep(useconds_t(Double(n) / Double(rate) * 1_000_000)) }
            }
            let body = buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + length))
            buffer = buffer.subdata(in: (buffer.startIndex + length)..<buffer.endIndex)
            let target = String(first[1])
            let mark = target.firstIndex(of: "?")
            let request = Request(method: String(first[0]), path: mark.map { String(target[..<$0]) } ?? target, query: mark.map { String(target[target.index(after: $0)...]) } ?? "", headers: headers, body: body)

            let wait = with { $0.delay }
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            guard let response = answer(request) else { return }
            var text = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
            var all = response.headers
            all.append(("Content-Length", String(response.saidLength ?? response.body.count)))
            all.append(("Date", S3Date.httpString(Date().addingTimeInterval(with { $0.clockSkew }))))
            all.append(("Server", "FakeS3"))
            all.append(("x-amz-request-id", "CHECK\(Int.random(in: 100_000...999_999))"))
            for (name, value) in all { text += "\(name): \(value)\r\n" }
            text += "\r\n"
            var out = Data(text.utf8)
            if request.method != "HEAD" { out.append(response.body) }
            guard write(fd, out, rate: request.method == "GET" ? rate : nil) else { return }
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
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 412: return "Precondition Failed"
        case 416: return "Range Not Satisfiable"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    // MARK: Answers

    private func xml(_ status: Int, _ body: String, _ headers: [(String, String)] = []) -> Response {
        Response(status: status, headers: [("Content-Type", "application/xml")] + headers, body: Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" + body).utf8))
    }

    private func refuse(_ status: Int, _ code: String, _ message: String, extra: String = "", headers: [(String, String)] = []) -> Response {
        xml(status, "<Error><Code>\(code)</Code><Message>\(XMLNode.escape(message))</Message>\(extra)<RequestId>CHECK</RequestId></Error>", headers)
    }

    private func answer(_ request: Request) -> Response? {
        lock.lock(); defer { lock.unlock() }
        requestLog.append("\(request.method) \(request.headers["host"] ?? "")\(request.path)\(request.query.isEmpty ? "" : "?" + request.query)")

        if let index = faults.firstIndex(where: { fault in
            fault.times > 0 && (fault.method == nil || fault.method == request.method) && (fault.contains == nil || (request.path + "?" + request.query).contains(fault.contains!))
        }) {
            faults[index].times -= 1
            let fault = faults[index]
            if fault.status == 0 { return nil }
            return refuse(fault.status, fault.code, "The check asked for this")
        }

        // Which bucket and key: from the host name (bucket.localhost) or from the path.
        let host = (request.headers["host"] ?? "").split(separator: ":").first.map(String.init) ?? ""
        var bucket: String?
        var key: String?
        let path = request.path.hasPrefix("/") ? String(request.path.dropFirst()) : request.path
        if host.hasSuffix(".localhost") {
            bucket = String(host.dropLast(".localhost".count))
            key = path.isEmpty ? nil : (path.removingPercentEncoding ?? path)
        } else if !path.isEmpty {
            let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            bucket = String(parts[0]).removingPercentEncoding
            if parts.count > 1, !parts[1].isEmpty { key = String(parts[1]).removingPercentEncoding ?? String(parts[1]) }
        }
        let items = request.items
        func q(_ name: String) -> String? { items.first { $0.0 == name }?.1 }
        func has(_ name: String) -> Bool { items.contains { $0.0 == name } }

        if let refusal = authorize(request, items: items, bucket: bucket) { return refusal }

        // What this key is allowed.
        if let scope {
            let denied = refuse(403, "AccessDenied", "Access Denied")
            guard let bucket else { return denied }
            if bucket != scope.bucket { return denied }
            if let key {
                if !key.hasPrefix(scope.prefix) { return denied }
                if let source = request.headers["x-amz-copy-source"]?.removingPercentEncoding, !source.hasPrefix("/\(scope.bucket)/\(scope.prefix)") { return denied }
            } else if request.method == "GET" || request.method == "HEAD" {
                if request.method == "HEAD" || !(q("prefix") ?? "").hasPrefix(scope.prefix) { return denied }
            }
        }

        guard let bucket else {
            guard request.method == "GET" else { return refuse(400, "InvalidRequest", "No bucket") }
            if denyListBuckets || scope != nil { return refuse(403, "AccessDenied", "Access Denied") }
            let list = buckets.keys.sorted().map { "<Bucket><Name>\(XMLNode.escape($0))</Name><CreationDate>2026-01-05T09:30:00.000Z</CreationDate></Bucket>" }.joined()
            return xml(200, "<ListAllMyBucketsResult><Owner><ID>check</ID></Owner><Buckets>\(list)</Buckets></ListAllMyBucketsResult>")
        }
        guard buckets[bucket] != nil else { return refuse(404, "NoSuchBucket", "The specified bucket does not exist") }

        guard let key else {
            switch request.method {
            case "HEAD": return Response(status: 200, headers: [("x-amz-bucket-region", bucketRegions[bucket] ?? region)])
            case "GET" where has("uploads"): return listUploads(bucket, prefix: q("prefix") ?? "")
            case "GET": return list(bucket, q)
            case "POST" where has("delete"): return deleteMany(bucket, request)
            default: return refuse(400, "InvalidRequest", "Not something this server does")
            }
        }

        switch request.method {
        case "GET", "HEAD":
            return get(bucket, key, request)
        case "PUT":
            if let id = q("uploadId"), let number = q("partNumber").flatMap(Int.init) {
                return putPart(bucket, key, id: id, number: number, request)
            }
            if let source = request.headers["x-amz-copy-source"] { return copy(source, to: bucket, key, request) }
            var stored = Stored(data: request.body, etag: Hash.md5Hex(request.body), modified: Date(), contentType: request.headers["content-type"] ?? "binary/octet-stream")
            apply(request.headers, to: &stored)
            buckets[bucket]![key] = stored
            sorted[bucket] = nil
            return Response(status: 200, headers: [("ETag", "\"\(stored.etag)\"")])
        case "POST":
            if has("uploads") {
                let id = "upload-\(UUID().uuidString)"
                var upload = Upload(bucket: bucket, key: key, contentType: request.headers["content-type"] ?? "binary/octet-stream", metadata: [:])
                for (name, value) in request.headers where name.hasPrefix("x-amz-meta-") { upload.metadata[String(name.dropFirst(11))] = value }
                uploads[id] = upload
                return xml(200, "<InitiateMultipartUploadResult><Bucket>\(bucket)</Bucket><Key>\(XMLNode.escape(key))</Key><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>")
            }
            if let id = q("uploadId") { return complete(bucket, key, id: id, request) }
            return refuse(400, "InvalidRequest", "Not something this server does")
        case "DELETE":
            if let id = q("uploadId") {
                guard uploads.removeValue(forKey: id) != nil else { return refuse(404, "NoSuchUpload", "The specified upload does not exist") }
                return Response(status: 204)
            }
            buckets[bucket]![key] = nil
            sorted[bucket] = nil
            return Response(status: 204)
        default:
            return refuse(400, "InvalidRequest", "Not something this server does")
        }
    }

    private func apply(_ headers: [String: String], to stored: inout Stored) {
        for (name, value) in headers {
            if name.hasPrefix("x-amz-meta-") { stored.metadata[String(name.dropFirst(11))] = value }
            if name == "x-amz-storage-class" { stored.storageClass = value }
            if name == "cache-control" || name == "content-encoding" || name == "content-disposition" { stored.headers[name] = value }
        }
    }

    // MARK: Signatures

    private func authorize(_ request: Request, items: [(String, String)], bucket: String?) -> Response? {
        let now = Date().addingTimeInterval(clockSkew)
        let expectedRegion = bucket.flatMap { bucketRegions[$0] } ?? region
        func wrongRegion(_ got: String) -> Response {
            refuse(400, "AuthorizationHeaderMalformed", "The authorization header is malformed; the region '\(got)' is wrong; expecting '\(expectedRegion)'", extra: "<Region>\(expectedRegion)</Region>", headers: [("x-amz-bucket-region", expectedRegion)])
        }
        func stampDate(_ stamp: String) -> Date? {
            guard stamp.count == 16 else { return nil }
            let s = Array(stamp)
            return S3Date.parse("\(String(s[0..<4]))-\(String(s[4..<6]))-\(String(s[6..<8]))T\(String(s[9..<11])):\(String(s[11..<13])):\(String(s[13..<15]))Z")
        }

        if let given = items.first(where: { $0.0 == "X-Amz-Signature" })?.1 {
            // A link that carries its own signature.
            func q(_ name: String) -> String { items.first { $0.0 == name }?.1 ?? "" }
            let credential = q("X-Amz-Credential").split(separator: "/").map(String.init)
            guard credential.count == 5, credential[0] == accessKey else { return refuse(403, "InvalidAccessKeyId", "The AWS Access Key Id you provided does not exist in our records") }
            guard credential[2] == expectedRegion else { return wrongRegion(credential[2]) }
            guard let date = stampDate(q("X-Amz-Date")), let life = Int(q("X-Amz-Expires")), life <= 604_800 else { return refuse(400, "AuthorizationQueryParametersError", "Bad date or expiry") }
            guard now < date.addingTimeInterval(Double(life)) else { return refuse(403, "AccessDenied", "Request has expired") }
            guard request.method == "GET" || request.method == "HEAD" else { return refuse(403, "SignatureDoesNotMatch", "Signed for GET") }
            let canonical = SigV4.canonicalRequest(method: request.method, path: request.path, query: items.filter { $0.0 != "X-Amz-Signature" }, headers: ["host": request.headers["host"] ?? ""], payloadHash: SigV4.unsignedPayload)
            let expected = SigV4.signature(of: canonical.text, stamp: q("X-Amz-Date"), secretKey: secretKey, region: credential[2], service: "s3")
            return expected == given ? nil : refuse(403, "SignatureDoesNotMatch", "The request signature we calculated does not match the signature you provided")
        }

        guard let authorization = request.headers["authorization"], authorization.hasPrefix("AWS4-HMAC-SHA256 ") else {
            return refuse(403, "AccessDenied", "Anonymous access is forbidden")
        }
        var fields: [String: String] = [:]
        for part in authorization.dropFirst("AWS4-HMAC-SHA256 ".count).split(separator: ",") {
            let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        let credential = (fields["Credential"] ?? "").split(separator: "/").map(String.init)
        guard credential.count == 5, credential[0] == accessKey else {
            return refuse(403, "InvalidAccessKeyId", "The AWS Access Key Id you provided does not exist in our records")
        }
        guard credential[3] == "s3", credential[4] == "aws4_request" else { return refuse(400, "AuthorizationHeaderMalformed", "Bad scope") }
        let stamp = request.headers["x-amz-date"] ?? ""
        guard let date = stampDate(stamp), String(stamp.prefix(8)) == credential[1] else { return refuse(403, "AccessDenied", "Bad date") }
        guard abs(now.timeIntervalSince(date)) <= 900 else {
            return refuse(403, "RequestTimeTooSkewed", "The difference between the request time and the current time is too large")
        }
        guard credential[2] == expectedRegion else { return wrongRegion(credential[2]) }
        let signedNames = (fields["SignedHeaders"] ?? "").split(separator: ";").map(String.init)
        guard signedNames.contains("host") else { return refuse(403, "AccessDenied", "host must be signed") }
        for name in request.headers.keys where name.hasPrefix("x-amz-") && !signedNames.contains(name) {
            return refuse(403, "AccessDenied", "There were headers present in the request which were not signed: \(name)")
        }
        var signed: [String: String] = [:]
        for name in signedNames { signed[name] = request.headers[name] ?? "" }
        let payload = request.headers["x-amz-content-sha256"] ?? ""
        let canonical = SigV4.canonicalRequest(method: request.method, path: request.path, query: items, headers: signed, payloadHash: payload)
        let expected = SigV4.signature(of: canonical.text, stamp: stamp, secretKey: secretKey, region: credential[2], service: "s3")
        guard expected == fields["Signature"] else {
            return refuse(403, "SignatureDoesNotMatch", "The request signature we calculated does not match the signature you provided")
        }
        guard payload == SigV4.unsignedPayload || payload == Hash.sha256Hex(request.body) else {
            return refuse(400, "XAmzContentSHA256Mismatch", "The provided 'x-amz-content-sha256' header does not match what was computed")
        }
        if let sessionToken, request.headers["x-amz-security-token"] != sessionToken {
            return refuse(403, "InvalidToken", "The provided token is malformed or otherwise invalid")
        }
        return nil
    }

    // MARK: Listing

    /// A name the way S3 writes it when asked for encoding-type=url.
    private static func urlName(_ name: String) -> String {
        AWSEncode.encode(name, keepSlash: true).replacingOccurrences(of: "%20", with: "+")
    }

    private func list(_ bucket: String, _ q: (String) -> String?) -> Response {
        guard q("list-type") == "2" else { return refuse(400, "InvalidRequest", "Only list-type=2 here") }
        let prefix = q("prefix") ?? ""
        let delimiter = q("delimiter").flatMap { $0.isEmpty ? nil : $0 }
        let maxKeys = min(max(Int(q("max-keys") ?? "") ?? 1000, 0), 1000)
        let encode = q("encoding-type") == "url" && !plainNames
        func name(_ text: String) -> String { XMLNode.escape(encode ? Self.urlName(text) : text) }
        let keys = sortedKeys(bucket)
        let objects = buckets[bucket] ?? [:]

        // Where to begin: after the token's key or folder, or after start-after.
        var after: String?
        var afterFolder = false
        if let token = q("continuation-token") {
            guard let data = Data(base64Encoded: token), let text = String(data: data, encoding: .utf8), let kind = text.first else {
                return refuse(400, "InvalidArgument", "The continuation token provided is incorrect")
            }
            after = String(text.dropFirst())
            afterFolder = kind == "P"
        } else if let start = q("start-after") {
            after = start
        }
        func firstIndex(notBefore target: String, strictlyAfter: Bool) -> Int {
            var low = 0, high = keys.count
            let wanted = Array(target.utf8)
            while low < high {
                let middle = (low + high) / 2
                let here = Array(keys[middle].utf8)
                let before = strictlyAfter ? !wanted.lexicographicallyPrecedes(here) : here.lexicographicallyPrecedes(wanted)
                if before { low = middle + 1 } else { high = middle }
            }
            return low
        }
        var index = firstIndex(notBefore: prefix, strictlyAfter: false)
        if let after {
            index = max(index, firstIndex(notBefore: after, strictlyAfter: true))
            if afterFolder { while index < keys.count, keys[index].hasPrefix(after) { index += 1 } }
        }

        var body = ""
        var count = 0
        var last: String?
        var truncated = false
        var folders = ""
        while index < keys.count {
            let key = keys[index]
            guard key.hasPrefix(prefix) else { break }
            if count == maxKeys { truncated = true; break }
            if let delimiter, let cut = key.dropFirst(prefix.count).range(of: delimiter) {
                let common = String(key[..<cut.upperBound])
                folders += "<CommonPrefixes><Prefix>\(name(common))</Prefix></CommonPrefixes>"
                count += 1
                last = "P" + common
                index += 1
                while index < keys.count, keys[index].hasPrefix(common) { index += 1 }
                continue
            }
            let stored = objects[key]!
            body += "<Contents><Key>\(name(key))</Key><LastModified>\(S3Date.string(stored.modified))</LastModified><ETag>&quot;\(stored.etag)&quot;</ETag><Size>\(stored.size)</Size><StorageClass>\(stored.storageClass)</StorageClass></Contents>"
            count += 1
            last = "K" + key
            index += 1
        }
        var head = "<Name>\(bucket)</Name><Prefix>\(name(prefix))</Prefix><KeyCount>\(count)</KeyCount><MaxKeys>\(maxKeys)</MaxKeys>"
        if let delimiter { head += "<Delimiter>\(XMLNode.escape(delimiter))</Delimiter>" }
        if encode { head += "<EncodingType>url</EncodingType>" }
        head += "<IsTruncated>\(truncated)</IsTruncated>"
        if truncated, let last { head += "<NextContinuationToken>\(Data(last.utf8).base64EncodedString())</NextContinuationToken>" }
        return xml(200, "<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(head)\(body)\(folders)</ListBucketResult>")
    }

    private func listUploads(_ bucket: String, prefix: String) -> Response {
        let found = uploads.filter { $0.value.bucket == bucket && $0.value.key.hasPrefix(prefix) }.sorted { $0.value.key < $1.value.key }
        let body = found.map { "<Upload><Key>\(XMLNode.escape($0.value.key))</Key><UploadId>\($0.key)</UploadId><Initiated>\(S3Date.string($0.value.started))</Initiated></Upload>" }.joined()
        return xml(200, "<ListMultipartUploadsResult><Bucket>\(bucket)</Bucket><IsTruncated>false</IsTruncated>\(body)</ListMultipartUploadsResult>")
    }

    // MARK: Objects

    private func get(_ bucket: String, _ key: String, _ request: Request) -> Response {
        guard let stored = buckets[bucket]?[key] else {
            return refuse(404, "NoSuchKey", "The specified key does not exist.")
        }
        if let wanted = request.headers["if-match"], wanted.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) != stored.etag {
            return refuse(412, "PreconditionFailed", "At least one of the pre-conditions you specified did not hold")
        }
        var headers: [(String, String)] = [
            ("ETag", "\"\(stored.etag)\""), ("Last-Modified", S3Date.httpString(stored.modified)), ("Content-Type", stored.contentType), ("Accept-Ranges", "bytes"),
        ]
        if stored.storageClass != "STANDARD" { headers.append(("x-amz-storage-class", stored.storageClass)) }
        for (name, value) in stored.metadata { headers.append(("x-amz-meta-\(name)", value)) }
        for (name, value) in stored.headers { headers.append((name, value)) }
        if request.method == "HEAD" {
            return Response(status: 200, headers: headers, saidLength: Int(stored.size))
        }
        let total = stored.data.count
        if let range = request.headers["range"], range.hasPrefix("bytes=") {
            let ends = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard let first = ends.first.flatMap({ Int($0) }), first < total else {
                return refuse(416, "InvalidRange", "The requested range is not satisfiable")
            }
            let last = min(ends.count > 1 ? (Int(ends[1]) ?? total - 1) : total - 1, total - 1)
            headers.append(("Content-Range", "bytes \(first)-\(last)/\(total)"))
            return Response(status: 206, headers: headers, body: stored.data.subdata(in: (stored.data.startIndex + first)..<(stored.data.startIndex + last + 1)))
        }
        return Response(status: 200, headers: headers, body: stored.data)
    }

    private func source(_ header: String) -> (bucket: String, key: String)? {
        let text = (header.removingPercentEncoding ?? header)
        let path = text.hasPrefix("/") ? String(text.dropFirst()) : text
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    private func copy(_ header: String, to bucket: String, _ key: String, _ request: Request) -> Response {
        guard let from = source(header), var stored = buckets[from.bucket]?[from.key] else {
            return refuse(404, "NoSuchKey", "The specified key does not exist.")
        }
        guard stored.size <= maxSingleCopy else {
            return refuse(400, "InvalidRequest", "The specified copy source is larger than the maximum allowable size for a copy source")
        }
        if request.headers["x-amz-metadata-directive"] == "REPLACE" {
            stored.metadata = [:]
            stored.contentType = request.headers["content-type"] ?? "binary/octet-stream"
            apply(request.headers, to: &stored)
        }
        stored.modified = Date()
        buckets[bucket]![key] = stored
        sorted[bucket] = nil
        return xml(200, "<CopyObjectResult><LastModified>\(S3Date.string(stored.modified))</LastModified><ETag>&quot;\(stored.etag)&quot;</ETag></CopyObjectResult>")
    }

    private func putPart(_ bucket: String, _ key: String, id: String, number: Int, _ request: Request) -> Response {
        guard uploads[id] != nil, uploads[id]!.bucket == bucket, uploads[id]!.key == key else {
            return refuse(404, "NoSuchUpload", "The specified upload does not exist")
        }
        guard (1...10_000).contains(number) else { return refuse(400, "InvalidArgument", "Part number must be between 1 and 10000") }
        if let header = request.headers["x-amz-copy-source"] {
            guard let from = source(header), let stored = buckets[from.bucket]?[from.key] else {
                return refuse(404, "NoSuchKey", "The specified key does not exist.")
            }
            var data = stored.data
            if let range = request.headers["x-amz-copy-source-range"], range.hasPrefix("bytes=") {
                let ends = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                guard ends.count == 2, ends[0] <= ends[1], ends[1] < data.count else { return refuse(400, "InvalidArgument", "Bad range") }
                data = data.subdata(in: (data.startIndex + ends[0])..<(data.startIndex + ends[1] + 1))
            }
            uploads[id]!.parts[number] = data
            return xml(200, "<CopyPartResult><ETag>&quot;\(Hash.md5Hex(data))&quot;</ETag></CopyPartResult>")
        }
        uploads[id]!.parts[number] = request.body
        return Response(status: 200, headers: [("ETag", "\"\(Hash.md5Hex(request.body))\"")])
    }

    private func complete(_ bucket: String, _ key: String, id: String, _ request: Request) -> Response {
        guard let upload = uploads[id], upload.bucket == bucket, upload.key == key else {
            return refuse(404, "NoSuchUpload", "The specified upload does not exist")
        }
        guard let root = XMLNode.parse(request.body), root.name == "CompleteMultipartUpload" else {
            return refuse(400, "MalformedXML", "The XML you provided was not well-formed")
        }
        let listed = root.all("Part").compactMap { node -> (Int, String)? in
            guard let number = node.string("PartNumber").flatMap(Int.init), let etag = node.string("ETag") else { return nil }
            return (number, etag.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        }
        guard !listed.isEmpty else { return refuse(400, "MalformedXML", "No parts") }
        var data = Data()
        var digests = Data()
        var previous = 0
        for (index, part) in listed.enumerated() {
            guard part.0 > previous else { return refuse(400, "InvalidPartOrder", "The list of parts was not in ascending order") }
            previous = part.0
            guard let bytes = upload.parts[part.0], Hash.md5Hex(bytes) == part.1 else {
                return refuse(400, "InvalidPart", "One or more of the specified parts could not be found")
            }
            if index < listed.count - 1, bytes.count < minPartSize {
                return refuse(400, "EntityTooSmall", "Your proposed upload is smaller than the minimum allowed size")
            }
            data.append(bytes)
            digests.append(Hash.md5(bytes))
        }
        let etag = "\(Hash.md5Hex(digests))-\(listed.count)"
        buckets[bucket]![key] = Stored(data: data, etag: etag, modified: Date(), contentType: upload.contentType, metadata: upload.metadata)
        sorted[bucket] = nil
        uploads[id] = nil
        return xml(200, "<CompleteMultipartUploadResult><Bucket>\(bucket)</Bucket><Key>\(XMLNode.escape(key))</Key><ETag>&quot;\(etag)&quot;</ETag></CompleteMultipartUploadResult>")
    }

    private func deleteMany(_ bucket: String, _ request: Request) -> Response {
        if noBatchDelete { return refuse(501, "NotImplemented", "A header you provided implies functionality that is not implemented") }
        guard request.headers["content-md5"] == Hash.md5(request.body).base64EncodedString() else {
            return refuse(400, "InvalidDigest", "The Content-MD5 you specified was invalid")
        }
        guard let root = XMLNode.parse(request.body), root.name == "Delete" else {
            return refuse(400, "MalformedXML", "The XML you provided was not well-formed")
        }
        let keys = root.all("Object").compactMap { $0.string("Key") }
        guard keys.count <= 1000 else { return refuse(400, "MalformedXML", "Too many keys") }
        var body = ""
        for key in keys {
            if let scope, !key.hasPrefix(scope.prefix) {
                body += "<Error><Key>\(XMLNode.escape(key))</Key><Code>AccessDenied</Code><Message>Access Denied</Message></Error>"
                continue
            }
            buckets[bucket]![key] = nil
            if root.string("Quiet") != "true" { body += "<Deleted><Key>\(XMLNode.escape(key))</Key></Deleted>" }
        }
        sorted[bucket] = nil
        return xml(200, "<DeleteResult>\(body)</DeleteResult>")
    }
}
