import CryptoKit
import Foundation

/// What a request is signed with.
struct Credentials: Equatable {
    var accessKey: String
    var secretKey: String
    /// Only for temporary keys.
    var sessionToken: String?
}

enum Hash {
    static let emptySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func sha256Hex(_ data: Data) -> String {
        data.isEmpty ? emptySHA256 : hex(SHA256.hash(data: data))
    }

    static func md5(_ data: Data) -> Data {
        Data(Insecure.MD5.hash(data: data))
    }

    static func md5Hex(_ data: Data) -> String {
        hex(Insecure.MD5.hash(data: data))
    }

    static func hmac(_ key: Data, _ message: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key)))
    }
}

/// Percent-encoding the way AWS signing wants it: letters, digits and - _ . ~ stay, everything else becomes
/// %XX in capitals. A path keeps its slashes; a query value does not.
enum AWSEncode {
    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    static func encode(_ string: String, keepSlash: Bool) -> String {
        var out = [UInt8]()
        out.reserveCapacity(string.utf8.count + 8)
        for byte in string.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x5F, 0x2E, 0x7E:
                out.append(byte)
            case 0x2F where keepSlash:
                out.append(byte)
            default:
                out.append(0x25)
                out.append(hexDigits[Int(byte >> 4)])
                out.append(hexDigits[Int(byte & 15)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// A query in the order and spelling the signature is made from.
    static func query(_ items: [(String, String)]) -> String {
        items.map { (encode($0.0, keepSlash: false), encode($0.1, keepSlash: false)) }
            .sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")
    }
}

/// AWS Signature Version 4, the scheme every S3-compatible service checks requests with.
enum SigV4 {
    static let algorithm = "AWS4-HMAC-SHA256"
    static let unsignedPayload = "UNSIGNED-PAYLOAD"

    /// 20130524T000000Z
    static func timestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
    }

    struct Result {
        var authorization: String
        var signature: String
        var signedHeaders: String
        var canonicalRequest: String
    }

    static func scope(_ stamp: String, region: String, service: String) -> String {
        "\(stamp.prefix(8))/\(region)/\(service)/aws4_request"
    }

    /// The signature of a canonical request.
    static func signature(of canonicalRequest: String, stamp: String, secretKey: String, region: String, service: String) -> String {
        let toSign = [algorithm, stamp, scope(stamp, region: region, service: service), Hash.sha256Hex(Data(canonicalRequest.utf8))].joined(separator: "\n")
        var key = Hash.hmac(Data("AWS4\(secretKey)".utf8), String(stamp.prefix(8)))
        key = Hash.hmac(key, region)
        key = Hash.hmac(key, service)
        key = Hash.hmac(key, "aws4_request")
        return Hash.hex(Hash.hmac(key, toSign))
    }

    /// The canonical form of a request. `path` is already percent-encoded, exactly as it goes on the wire;
    /// `headers` are the ones to sign, by lower-case name.
    static func canonicalRequest(method: String, path: String, query: [(String, String)], headers: [String: String], payloadHash: String) -> (text: String, signedHeaders: String) {
        let names = headers.keys.sorted()
        let lines = names.map { name -> String in
            let value = headers[name]!.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            return "\(name):\(value)\n"
        }
        let signed = names.joined(separator: ";")
        let text = [method, path.isEmpty ? "/" : path, AWSEncode.query(query), lines.joined(), signed, payloadHash].joined(separator: "\n")
        return (text, signed)
    }

    /// The Authorization header for a request.
    static func sign(method: String, path: String, query: [(String, String)], headers: [String: String], payloadHash: String, stamp: String, credentials: Credentials, region: String, service: String = "s3") -> Result {
        let canonical = canonicalRequest(method: method, path: path, query: query, headers: headers, payloadHash: payloadHash)
        let signature = signature(of: canonical.text, stamp: stamp, secretKey: credentials.secretKey, region: region, service: service)
        let authorization = "\(algorithm) Credential=\(credentials.accessKey)/\(scope(stamp, region: region, service: service)), SignedHeaders=\(canonical.signedHeaders), Signature=\(signature)"
        return Result(authorization: authorization, signature: signature, signedHeaders: canonical.signedHeaders, canonicalRequest: canonical.text)
    }

    /// The query of a link that works without credentials until it expires: the given items plus the
    /// signature's own.
    static func presignedQuery(method: String, host: String, path: String, query: [(String, String)], expires: Int, stamp: String, credentials: Credentials, region: String, service: String = "s3") -> String {
        var items = query
        items.append(("X-Amz-Algorithm", algorithm))
        items.append(("X-Amz-Credential", "\(credentials.accessKey)/\(scope(stamp, region: region, service: service))"))
        items.append(("X-Amz-Date", stamp))
        items.append(("X-Amz-Expires", String(expires)))
        items.append(("X-Amz-SignedHeaders", "host"))
        if let token = credentials.sessionToken, !token.isEmpty { items.append(("X-Amz-Security-Token", token)) }
        let canonical = canonicalRequest(method: method, path: path, query: items, headers: ["host": host], payloadHash: unsignedPayload)
        let signature = signature(of: canonical.text, stamp: stamp, secretKey: credentials.secretKey, region: region, service: service)
        return AWSEncode.query(items) + "&X-Amz-Signature=" + signature
    }
}
