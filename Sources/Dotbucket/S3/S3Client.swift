import Foundation

/// What a client needs to talk to one service.
struct S3Config: Equatable {
    /// A server of the user's choosing. Without one, requests go to Amazon's endpoint for the region.
    var endpoint: Endpoint?
    var region: String
    var addressing: Addressing = .auto
    var credentials: Credentials

    func endpoint(for region: String) -> Endpoint {
        if var endpoint {
            endpoint.addressing = addressing
            return endpoint
        }
        return .amazon(region: region, addressing: addressing)
    }
}

/// The S3 API, one call per method. Requests are signed here; nothing else in the app knows how.
final class S3Client: @unchecked Sendable {
    let config: S3Config
    private let http: HTTP
    private let lock = NSLock()
    private var regions: [String: String] = [:]
    private var clockOffset: TimeInterval = 0

    /// How often a request is tried when the server is busy or the line drops, and the first wait between tries.
    var maxAttempts = 4
    var backoff: TimeInterval = 0.4
    /// The largest object one copy request may move; above it a copy goes part by part.
    var singleCopyLimit: Int64 = 5 << 30
    var copyPartSize: Int64 = 256 << 20

    init(_ config: S3Config, http: HTTP = .shared) {
        self.config = config
        self.http = http
    }

    struct Answer {
        var data: Data
        var response: HTTPURLResponse
        func header(_ name: String) -> String? { response.value(forHTTPHeaderField: name) }
    }

    /// The region a bucket's requests are signed for: the one the server named last time, else the connection's.
    func region(for bucket: String?) -> String {
        lock.lock(); defer { lock.unlock() }
        return bucket.flatMap { regions[$0] } ?? config.region
    }

    private func remember(region: String, for bucket: String) {
        lock.lock(); regions[bucket] = region; lock.unlock()
    }

    private var offset: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return clockOffset }
        set { lock.lock(); clockOffset = newValue; lock.unlock() }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        func add(_ n: Int64) { lock.lock(); value += n; lock.unlock() }
        func take() -> Int64 { lock.lock(); defer { value = 0; lock.unlock() }; return value }
    }

    // MARK: One request

    /// Signs and sends a request, and tries again when that is the right thing: after the server names the
    /// bucket's real region, after it shows this Mac's clock is off, and when it is busy or the line dropped.
    func perform(_ method: String, bucket: String?, key: String? = nil, query: [(String, String)] = [], headers: [String: String] = [:], body: Data? = nil, onSent: ((Int64) -> Void)? = nil, onReceived: ((Int64) -> Void)? = nil) async throws -> Answer {
        var attempt = 0
        var fixedRegion = false
        var fixedClock = false
        let body = body ?? (method == "PUT" || method == "POST" ? Data() : nil)
        let payloadHash = Hash.sha256Hex(body ?? Data())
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
            let region = region(for: bucket)
            let endpoint = config.endpoint(for: region)
            let target = endpoint.target(bucket: bucket, key: key)
            guard let url = endpoint.url(host: target.host, path: target.path, query: AWSEncode.query(query)) else {
                throw LocalError("That address cannot be used.")
            }
            var request = URLRequest(url: url)
            request.httpMethod = method
            let stamp = SigV4.timestamp(Date().addingTimeInterval(offset))
            var signed: [String: String] = [:]
            for (name, value) in headers { signed[name.lowercased()] = value }
            signed["host"] = target.host
            signed["x-amz-date"] = stamp
            signed["x-amz-content-sha256"] = payloadHash
            if let token = config.credentials.sessionToken, !token.isEmpty { signed["x-amz-security-token"] = token }
            let signature = SigV4.sign(method: method, path: target.path, query: query, headers: signed, payloadHash: payloadHash, stamp: stamp, credentials: config.credentials, region: region)
            for (name, value) in signed where name != "host" { request.setValue(value, forHTTPHeaderField: name) }
            request.setValue(signature.authorization, forHTTPHeaderField: "Authorization")
            // Bytes exactly as stored: a compressed object is not unpacked on the way.
            if method == "GET" { request.setValue("identity", forHTTPHeaderField: "Accept-Encoding") }

            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await http.send(request, body: body,
                    onSent: onSent.map { tell in { n in sent.add(n); tell(n) } },
                    onReceived: onReceived.map { tell in { n in received.add(n); tell(n) } })
            } catch let error as URLError {
                rollBack()
                let retry: Bool
                switch error.code {
                case .timedOut, .networkConnectionLost, .cannotConnectToHost: retry = true
                default: retry = false
                }
                if retry, attempt < maxAttempts {
                    try await pause(attempt)
                    continue
                }
                throw Self.unreachable(error, host: target.host)
            } catch {
                rollBack()
                throw error
            }

            let status = response.statusCode
            if (200..<300).contains(status) {
                _ = sent.take(); _ = received.take()
                return Answer(data: data, response: response)
            }
            rollBack()
            let error = Self.error(from: data, status: status)
            if let bucket, !fixedRegion, let named = response.value(forHTTPHeaderField: "x-amz-bucket-region") ?? error.region, !named.isEmpty, named != region {
                fixedRegion = true
                remember(region: named, for: bucket)
                continue
            }
            if error.code == "RequestTimeTooSkewed", !fixedClock, let date = response.value(forHTTPHeaderField: "Date").flatMap(S3Date.parseHTTP) {
                fixedClock = true
                offset = date.timeIntervalSinceNow
                continue
            }
            let busy = [500, 502, 503, 504].contains(status) || ["SlowDown", "RequestTimeout", "InternalError", "ServiceUnavailable"].contains(error.code)
            if busy, attempt < maxAttempts {
                try await pause(attempt)
                continue
            }
            throw error
        }
    }

    private func pause(_ attempt: Int) async throws {
        let wait = backoff * pow(3, Double(attempt - 1)) * Double.random(in: 0.8...1.2)
        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
    }

    static func error(from data: Data, status: Int) -> S3Error {
        if let root = XMLNode.parse(data), root.name == "Error" {
            return S3Error(status: status, code: root.string("Code") ?? "Error", message: root.string("Message") ?? "", region: root.string("Region"))
        }
        // A HEAD has no body to explain itself with.
        let code: String
        switch status {
        case 301, 307: code = "PermanentRedirect"
        case 403: code = "AccessDenied"
        case 404: code = "NotFound"
        case 412: code = "PreconditionFailed"
        case 416: code = "InvalidRange"
        case 503: code = "SlowDown"
        default: code = "Error"
        }
        return S3Error(status: status, code: code, message: "", region: nil)
    }

    static func unreachable(_ error: URLError, host: String) -> S3Error {
        let name = host.split(separator: ":").first.map(String.init) ?? host
        switch error.code {
        case .notConnectedToInternet, .dataNotAllowed:
            return S3Error(status: 0, code: "Offline", message: "No connection.", region: nil)
        case .cannotFindHost, .dnsLookupFailed:
            return S3Error(status: 0, code: "Unreachable", message: "No server called \(name).", region: nil)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
            return S3Error(status: 0, code: "Unreachable", message: "No secure connection to \(name).", region: nil)
        case .timedOut:
            return S3Error(status: 0, code: "Unreachable", message: "\(name) did not answer.", region: nil)
        default:
            return S3Error(status: 0, code: "Unreachable", message: "Can't reach \(name).", region: nil)
        }
    }

    /// Some calls answer 200 and put the refusal in the body.
    private func checked(_ answer: Answer) throws -> XMLNode? {
        guard let root = XMLNode.parse(answer.data) else { return nil }
        if root.name == "Error" {
            throw S3Error(status: answer.response.statusCode, code: root.string("Code") ?? "Error", message: root.string("Message") ?? "", region: nil)
        }
        return root
    }

    private static func unquoted(_ etag: String?) -> String {
        (etag ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    // MARK: Buckets and listings

    func listBuckets() async throws -> [BucketInfo] {
        let answer = try await perform("GET", bucket: nil)
        guard let root = XMLNode.parse(answer.data), let buckets = root.first("Buckets") else { return [] }
        return buckets.all("Bucket").compactMap { node in
            guard let name = node.string("Name"), !name.isEmpty else { return nil }
            return BucketInfo(name: name, created: node.string("CreationDate").flatMap(S3Date.parse))
        }
    }

    /// One page of what is under a prefix. With a delimiter, deeper keys come back as folders.
    func list(bucket: String, prefix: String = "", delimiter: String? = "/", token: String? = nil, startAfter: String? = nil, maxKeys: Int = 1000) async throws -> ListPage {
        var query: [(String, String)] = [("list-type", "2"), ("encoding-type", "url"), ("max-keys", String(maxKeys))]
        if !prefix.isEmpty { query.append(("prefix", prefix)) }
        if let delimiter { query.append(("delimiter", delimiter)) }
        if let token { query.append(("continuation-token", token)) }
        if let startAfter { query.append(("start-after", startAfter)) }
        let answer = try await perform("GET", bucket: bucket, query: query)
        guard let root = XMLNode.parse(answer.data), root.name == "ListBucketResult" else {
            throw S3Error(status: answer.response.statusCode, code: "BadAnswer", message: "The server's answer could not be read", region: nil)
        }
        // A service that does not know encoding-type sends names as they are and does not say "url".
        let encoded = root.string("EncodingType") == "url"
        func name(_ text: String) -> String {
            guard encoded, text.contains("%") || text.contains("+") else { return text }
            return text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? text
        }
        var page = ListPage()
        page.objects.reserveCapacity(root.children.count)
        for node in root.children {
            switch node.name {
            case "Contents":
                guard let key = node.string("Key") else { continue }
                page.objects.append(S3Object(
                    key: name(key),
                    size: Int64(node.string("Size") ?? "") ?? 0,
                    modified: node.string("LastModified").flatMap(S3Date.parse),
                    etag: Self.unquoted(node.string("ETag")),
                    storageClass: node.string("StorageClass") ?? "STANDARD"))
            case "CommonPrefixes":
                if let prefix = node.string("Prefix") { page.prefixes.append(name(prefix)) }
            default: break
            }
        }
        if root.string("IsTruncated") == "true" {
            page.nextToken = root.string("NextContinuationToken")
        }
        return page
    }

    // MARK: Objects

    func head(bucket: String, key: String) async throws -> ObjectInfo {
        let answer = try await perform("HEAD", bucket: bucket, key: key)
        var metadata: [String: String] = [:]
        var extras: [(String, String)] = []
        var fields: [String: String] = [:]
        for (name, value) in answer.response.allHeaderFields {
            guard let name = (name as? String)?.lowercased(), let value = value as? String else { continue }
            if name.hasPrefix("x-amz-meta-") { metadata[String(name.dropFirst(11))] = value } else { fields[name] = value }
        }
        let shown: [(String, String)] = [
            ("cache-control", "Cache"), ("content-disposition", "Disposition"), ("content-encoding", "Encoding"),
            ("content-language", "Language"), ("expires", "Expires"), ("x-amz-version-id", "Version"),
            ("x-amz-server-side-encryption", "Encryption"), ("x-amz-restore", "Restore"),
            ("x-amz-website-redirect-location", "Redirect"), ("x-amz-object-lock-mode", "Lock"),
            ("x-amz-expiration", "Expiry rule"), ("x-amz-replication-status", "Replication"),
        ]
        for (name, title) in shown {
            if let value = fields[name], !value.isEmpty { extras.append((title, value)) }
        }
        var carried: [String: String] = [:]
        for name in ["cache-control", "content-disposition", "content-encoding", "content-language", "x-amz-website-redirect-location"] {
            if let value = fields[name], !value.isEmpty { carried[name] = value }
        }
        return ObjectInfo(
            key: key,
            size: Int64(fields["content-length"] ?? "") ?? 0,
            modified: fields["last-modified"].flatMap(S3Date.parseHTTP),
            etag: Self.unquoted(fields["etag"]),
            contentType: fields["content-type"] ?? "",
            storageClass: fields["x-amz-storage-class"] ?? "STANDARD",
            metadata: metadata,
            extras: extras,
            headers: carried)
    }

    /// The object's bytes, or the given run of them. `ifMatch` refuses an object that changed meanwhile.
    func get(bucket: String, key: String, range: ClosedRange<Int64>? = nil, ifMatch: String? = nil, onReceived: ((Int64) -> Void)? = nil) async throws -> Answer {
        var headers: [String: String] = [:]
        if let range { headers["range"] = "bytes=\(range.lowerBound)-\(range.upperBound)" }
        if let ifMatch, !ifMatch.isEmpty { headers["if-match"] = "\"\(ifMatch)\"" }
        return try await perform("GET", bucket: bucket, key: key, headers: headers, onReceived: onReceived)
    }

    @discardableResult
    func put(bucket: String, key: String, data: Data, contentType: String = "application/octet-stream", metadata: [String: String] = [:], storageClass: String? = nil, headers extra: [String: String] = [:], onSent: ((Int64) -> Void)? = nil) async throws -> String {
        var headers = extra
        headers["content-type"] = contentType
        for (name, value) in metadata { headers["x-amz-meta-\(name.lowercased())"] = value }
        if let storageClass { headers["x-amz-storage-class"] = storageClass }
        let answer = try await perform("PUT", bucket: bucket, key: key, headers: headers, body: data, onSent: onSent)
        return Self.unquoted(answer.header("ETag"))
    }

    func delete(bucket: String, key: String) async throws {
        _ = try await perform("DELETE", bucket: bucket, key: key)
    }

    /// Deletes up to a thousand keys in one request. Gives back the ones the server would not delete.
    func deleteMany(bucket: String, keys: [String]) async throws -> [(key: String, error: S3Error)] {
        guard !keys.isEmpty else { return [] }
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Delete xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Quiet>true</Quiet>"
        for key in keys { xml += "<Object><Key>\(XMLNode.escape(key))</Key></Object>" }
        xml += "</Delete>"
        let body = Data(xml.utf8)
        let headers = ["content-md5": Hash.md5(body).base64EncodedString(), "content-type": "application/xml"]
        do {
            let answer = try await perform("POST", bucket: bucket, query: [("delete", "")], headers: headers, body: body)
            guard let root = try checked(answer) else { return [] }
            return root.all("Error").map { node in
                (node.string("Key") ?? "", S3Error(status: 200, code: node.string("Code") ?? "Error", message: node.string("Message") ?? "", region: nil))
            }
        } catch let error as S3Error where error.status == 501 || error.code == "NotImplemented" {
            // A service without the batch call: one at a time.
            var failed: [(String, S3Error)] = []
            for key in keys {
                do { try await delete(bucket: bucket, key: key) } catch let error as S3Error { failed.append((key, error)) }
            }
            return failed
        }
    }

    private func copySource(_ path: S3Path) -> String {
        "/" + AWSEncode.encode(path.bucket, keepSlash: false) + "/" + AWSEncode.encode(path.key, keepSlash: true)
    }

    /// A copy made by the server in one request. `replacing` gives the copy a new type and labels instead of
    /// the original's.
    @discardableResult
    func copy(from: S3Path, to: S3Path, replacing: (contentType: String, metadata: [String: String])? = nil) async throws -> String {
        var headers = ["x-amz-copy-source": copySource(from)]
        if let replacing {
            headers["x-amz-metadata-directive"] = "REPLACE"
            headers["content-type"] = replacing.contentType
            for (name, value) in replacing.metadata { headers["x-amz-meta-\(name.lowercased())"] = value }
        }
        let answer = try await perform("PUT", bucket: to.bucket, key: to.key, headers: headers)
        return Self.unquoted(try checked(answer)?.string("ETag"))
    }

    // MARK: Uploads in parts

    func createMultipart(bucket: String, key: String, contentType: String = "application/octet-stream", metadata: [String: String] = [:]) async throws -> String {
        var headers = ["content-type": contentType]
        for (name, value) in metadata { headers["x-amz-meta-\(name.lowercased())"] = value }
        let answer = try await perform("POST", bucket: bucket, key: key, query: [("uploads", "")], headers: headers)
        guard let id = try checked(answer)?.string("UploadId"), !id.isEmpty else {
            throw S3Error(status: 200, code: "BadAnswer", message: "The server did not start the upload", region: nil)
        }
        return id
    }

    func uploadPart(bucket: String, key: String, uploadID: String, number: Int, data: Data, onSent: ((Int64) -> Void)? = nil) async throws -> String {
        let answer = try await perform("PUT", bucket: bucket, key: key, query: [("partNumber", String(number)), ("uploadId", uploadID)], body: data, onSent: onSent)
        return Self.unquoted(answer.header("ETag"))
    }

    func uploadPartCopy(from: S3Path, range: ClosedRange<Int64>, bucket: String, key: String, uploadID: String, number: Int) async throws -> String {
        let headers = ["x-amz-copy-source": copySource(from), "x-amz-copy-source-range": "bytes=\(range.lowerBound)-\(range.upperBound)"]
        let answer = try await perform("PUT", bucket: bucket, key: key, query: [("partNumber", String(number)), ("uploadId", uploadID)], headers: headers)
        return Self.unquoted(try checked(answer)?.string("ETag"))
    }

    @discardableResult
    func completeMultipart(bucket: String, key: String, uploadID: String, parts: [PartRecord]) async throws -> String {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
        for part in parts.sorted(by: { $0.number < $1.number }) {
            xml += "<Part><PartNumber>\(part.number)</PartNumber><ETag>\"\(part.etag)\"</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"
        let answer = try await perform("POST", bucket: bucket, key: key, query: [("uploadId", uploadID)], headers: ["content-type": "application/xml"], body: Data(xml.utf8))
        return Self.unquoted(try checked(answer)?.string("ETag"))
    }

    func abortMultipart(bucket: String, key: String, uploadID: String) async throws {
        _ = try await perform("DELETE", bucket: bucket, key: key, query: [("uploadId", uploadID)])
    }

    /// Uploads that were started and never finished. Their parts take space until they are stopped.
    func listUploads(bucket: String, prefix: String = "") async throws -> [PendingUpload] {
        var found: [PendingUpload] = []
        var keyMarker: String?
        var idMarker: String?
        repeat {
            var query: [(String, String)] = [("uploads", ""), ("max-uploads", "1000")]
            if !prefix.isEmpty { query.append(("prefix", prefix)) }
            if let keyMarker { query.append(("key-marker", keyMarker)) }
            if let idMarker { query.append(("upload-id-marker", idMarker)) }
            let answer = try await perform("GET", bucket: bucket, query: query)
            guard let root = XMLNode.parse(answer.data) else { break }
            for node in root.all("Upload") {
                guard let key = node.string("Key"), let id = node.string("UploadId") else { continue }
                found.append(PendingUpload(key: key, uploadID: id, started: node.string("Initiated").flatMap(S3Date.parse)))
            }
            if root.string("IsTruncated") == "true" {
                keyMarker = root.string("NextKeyMarker")
                idMarker = root.string("NextUploadIdMarker")
            } else {
                keyMarker = nil
            }
        } while keyMarker != nil
        return found
    }

    // MARK: Addresses

    /// The object's plain address. It opens for anyone only if the bucket lets the public read.
    func address(bucket: String, key: String) -> URL? {
        let endpoint = config.endpoint(for: region(for: bucket))
        let target = endpoint.target(bucket: bucket, key: key)
        return endpoint.url(host: target.host, path: target.path, query: "")
    }

    /// A link that lets anyone holding it read the object until it runs out. Nothing is asked of the server:
    /// the link carries a signature made here. A week is the longest any service allows.
    func shareLink(bucket: String, key: String, seconds: Int, now: Date = Date()) -> URL? {
        let region = region(for: bucket)
        let endpoint = config.endpoint(for: region)
        let target = endpoint.target(bucket: bucket, key: key)
        let stamp = SigV4.timestamp(now.addingTimeInterval(offset))
        let query = SigV4.presignedQuery(method: "GET", host: target.host, path: target.path, query: [], expires: min(max(seconds, 1), 604_800), stamp: stamp, credentials: config.credentials, region: region)
        return endpoint.url(host: target.host, path: target.path, query: query)
    }
}
