import Foundation

/// Where the bucket's name goes in a request: in the path (host/bucket/key) or in the host (bucket.host/key).
enum Addressing: String, Codable, CaseIterable {
    case auto, path, virtualHost

    var title: String {
        switch self {
        case .auto: return "Automatic"
        case .path: return "Path"
        case .virtualHost: return "Host name"
        }
    }
}

/// The server requests go to.
struct Endpoint: Equatable {
    var scheme = "https"
    var host: String
    var port: Int?
    var addressing: Addressing = .auto
    var isAmazon = false

    /// Amazon's own endpoint for a region.
    static func amazon(region: String, addressing: Addressing = .auto) -> Endpoint {
        let suffix = region.hasPrefix("cn-") ? "amazonaws.com.cn" : "amazonaws.com"
        return Endpoint(scheme: "https", host: "s3.\(region).\(suffix)", port: nil, addressing: addressing, isAmazon: true)
    }

    init(scheme: String, host: String, port: Int?, addressing: Addressing, isAmazon: Bool) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.addressing = addressing
        self.isAmazon = isAmazon
    }

    /// Reads what someone typed: "https://host:9000", "host", "http://10.0.0.2:9000/". No scheme means https.
    init?(_ text: String, addressing: Addressing = .auto) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased(), !host.isEmpty, !host.contains(" ")
        else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = parts.port
        self.addressing = addressing
        self.isAmazon = host.hasSuffix(".amazonaws.com") || host.hasSuffix(".amazonaws.com.cn")
    }

    /// A name that can be part of a host name under one certificate: no dots, no capitals.
    static func isDNSName(_ bucket: String) -> Bool {
        let bytes = Array(bucket.utf8)
        guard (3...63).contains(bytes.count), bytes.first != 0x2D, bytes.last != 0x2D else { return false }
        return bytes.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }

    func usesVirtualHost(for bucket: String) -> Bool {
        switch addressing {
        case .path: return false
        case .virtualHost: return true
        case .auto: return isAmazon && Self.isDNSName(bucket)
        }
    }

    /// The host as it appears in the Host header: with the port only when it is not the scheme's own.
    var authority: String {
        guard let port, port != (scheme == "https" ? 443 : 80) else { return host }
        return "\(host):\(port)"
    }

    /// The host and the encoded path of a request for a bucket, or for a key in it.
    func target(bucket: String?, key: String?) -> (host: String, path: String) {
        guard let bucket, !bucket.isEmpty else { return (authority, "/") }
        let keyPath = key.map { AWSEncode.encode($0, keepSlash: true) }
        if usesVirtualHost(for: bucket) {
            return ("\(bucket).\(authority)", "/" + (keyPath ?? ""))
        }
        let bucketPath = "/" + AWSEncode.encode(bucket, keepSlash: false)
        return (authority, keyPath.map { bucketPath + "/" + $0 } ?? bucketPath)
    }

    func url(host: String, path: String, query: String) -> URL? {
        URL(string: "\(scheme)://\(host)\(path)" + (query.isEmpty ? "" : "?" + query))
    }
}

/// A place in a bucket: the bucket and the key or folder in it.
struct S3Path: Hashable {
    var bucket: String
    var key: String

    var text: String { "s3://\(bucket)/\(key)" }

    /// Reads what someone typed or pasted into Go to:
    /// s3://bucket/a/b, bucket/a/b, arn:aws:s3:::bucket/a, an Amazon address in either style, or an address
    /// on the connection's own server. `home` is the bucket a connection is tied to: plain text that does not
    /// start with it is a path inside it.
    static func parse(_ typed: String, endpoint: Endpoint? = nil, home: String? = nil) -> S3Path? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2, let first = text.first, first == "\"" || first == "'", text.last == first {
            text = String(text.dropFirst().dropLast())
        }
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        if lower.hasPrefix("s3://") { return split(String(text.dropFirst(5))) }
        if lower.hasPrefix("arn:aws:s3:::") { return split(String(text.dropFirst(13))) }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return fromURL(text, endpoint: endpoint) }
        let trimmed = text.hasPrefix("/") ? String(text.dropFirst()) : text
        if let home, !home.isEmpty {
            let first = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            if first != home { return S3Path(bucket: home, key: trimmed) }
        }
        return split(trimmed)
    }

    private static func split(_ text: String) -> S3Path? {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let bucket = parts.first, !bucket.isEmpty else { return nil }
        return S3Path(bucket: String(bucket), key: parts.count > 1 ? String(parts[1]) : "")
    }

    private static func fromURL(_ text: String, endpoint: Endpoint?) -> S3Path? {
        guard let parts = URLComponents(string: text), let host = parts.host?.lowercased() else { return nil }
        // The path as typed, decoded once.
        let path = (parts.percentEncodedPath.removingPercentEncoding ?? parts.path)
        let rest = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if let endpoint {
            if host == endpoint.host { return split(rest) }
            if host.hasSuffix("." + endpoint.host) {
                return S3Path(bucket: String(host.dropLast(endpoint.host.count + 1)), key: rest)
            }
        }
        // Amazon: bucket.s3.region.amazonaws.com/key, bucket.s3.amazonaws.com/key, s3.region.amazonaws.com/bucket/key
        let labels = host.split(separator: ".").map(String.init)
        if let s3 = labels.firstIndex(where: { $0 == "s3" || $0.hasPrefix("s3-") }), labels.contains("amazonaws") {
            if s3 == 0 { return split(rest) }
            return S3Path(bucket: labels[..<s3].joined(separator: "."), key: rest)
        }
        // Any other address: the first part of the path is taken as the bucket.
        return split(rest)
    }
}

extension String {
    /// The folder a key is in: everything up to and including its last slash. A folder's own key ends in a
    /// slash, and its parent is the folder above.
    var parentPrefix: String {
        let body = hasSuffix("/") ? String(dropLast()) : self
        guard let slash = body.lastIndex(of: "/") else { return "" }
        return String(body[...slash])
    }

    /// The last part of a key, without a folder's closing slash.
    var keyName: String {
        let body = hasSuffix("/") ? String(dropLast()) : self
        guard let slash = body.lastIndex(of: "/") else { return body }
        return String(body[body.index(after: slash)...])
    }
}
