import Foundation

/// An object as a listing gives it.
struct S3Object: Hashable {
    var key: String
    var size: Int64
    var modified: Date?
    var etag: String
    var storageClass: String
}

/// One page of a listing.
struct ListPage {
    var objects: [S3Object] = []
    /// Folders: the prefixes that keys under the listed one share up to their next slash.
    var prefixes: [String] = []
    /// When each folder last changed, where the server says. S3 has no such thing.
    var folderDates: [String: Date] = [:]
    var nextToken: String?
}

struct BucketInfo: Hashable {
    var name: String
    var created: Date?
}

/// Everything a server says about one object.
struct ObjectInfo {
    var key: String
    var size: Int64
    var modified: Date?
    var etag: String
    var contentType: String
    var storageClass: String
    /// The object's own labels (x-amz-meta-…), without the prefix.
    var metadata: [String: String]
    /// Other things worth showing, in the order to show them.
    var extras: [(String, String)]
    /// What the object tells a browser (caching, encoding, download name), as sent: carried over when the
    /// object is replaced by an edited one.
    var headers: [String: String] = [:]
}

struct PartRecord: Equatable {
    var number: Int
    var etag: String
}

struct PendingUpload: Hashable {
    var key: String
    var uploadID: String
    var started: Date?
}

/// A refusal from the server, or a failure to reach it.
struct S3Error: Error, CustomStringConvertible {
    var status: Int
    var code: String
    var message: String
    var region: String?

    var description: String { "\(status) \(code): \(message)" }

    var isMissing: Bool { status == 404 || code == "NoSuchKey" || code == "NoSuchBucket" || code == "NotFound" }
    /// The keys were accepted but may not do this. A wrong key or signature is refused with 403 too, and is
    /// not this: there the keys themselves are at fault.
    var isDenied: Bool { code == "AccessDenied" || code == "Forbidden" || code == "AllAccessDisabled" }

    /// What to tell a person, in a few plain words.
    var plain: String {
        switch code {
        case "AccessDenied", "Forbidden", "AllAccessDisabled": return "Access denied."
        case "InvalidAccessKeyId": return "The access key is not known."
        case "SignatureDoesNotMatch": return "The secret key is wrong."
        case "NoSuchBucket": return "No such bucket."
        case "NoSuchKey", "NotFound": return "Not found."
        case "ExpiredToken", "TokenRefreshRequired": return "The session token has expired."
        case "InvalidToken": return "The session token is wrong."
        case "RequestTimeTooSkewed": return "This Mac's clock is too far off."
        case "PermanentRedirect", "AuthorizationHeaderMalformed", "IllegalLocationConstraintException": return "The bucket is in another region."
        case "SlowDown", "ServiceUnavailable", "InternalError": return "The server is busy. Try again."
        case "BucketNotEmpty": return "The bucket is not empty."
        case "InvalidBucketName": return "That is not a bucket name."
        case "EntityTooLarge": return "Too large."
        case "InvalidObjectState": return "The object is archived and must be restored first."
        case "PreconditionFailed": return "The object changed on the server."
        case "KeyTooLongError": return "The name is too long."
        case "Offline": return "No connection."
        case "BadLogin": return "The user name or password is wrong."
        case "Dropped": return "The connection dropped. Try again."
        case "HostKeyChanged": return "The server's key has changed. It may not be the server it was."
        case "NotEmpty": return "The folder is not empty."
        case "Unreachable": return message
        default:
            if !message.isEmpty { return message.hasSuffix(".") ? message : message + "." }
            return "Error \(status)."
        }
    }
}

extension Error {
    /// The few plain words for any error the app can meet.
    var plainWords: String {
        if let error = self as? S3Error { return error.plain }
        if self is CancellationError { return "Stopped." }
        if let error = self as? LocalError { return error.words }
        return (self as NSError).localizedDescription
    }
}

/// Something that went wrong on this Mac's side.
struct LocalError: Error {
    var words: String
    init(_ words: String) { self.words = words }
}

/// Dates as S3 writes them.
enum S3Date {
    /// 2026-11-20T10:00:00.000Z, with or without the fraction. Read by hand: a listing has a thousand of them.
    static func parse(_ text: String) -> Date? {
        let b = Array(text.utf8)
        guard b.count >= 20, b[4] == 0x2D, b[7] == 0x2D, b[10] == 0x54 || b[10] == 0x20, b[13] == 0x3A, b[16] == 0x3A else { return nil }
        func number(_ from: Int, _ count: Int) -> Int? {
            var value = 0
            for i in from..<(from + count) {
                guard (0x30...0x39).contains(b[i]) else { return nil }
                value = value * 10 + Int(b[i] - 0x30)
            }
            return value
        }
        guard let year = number(0, 4), let month = number(5, 2), let day = number(8, 2), let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
              (1...12).contains(month), (1...31).contains(day)
        else { return nil }
        var fraction = 0.0
        if b.count > 20, b[19] == 0x2E {
            var scale = 0.1
            var i = 20
            while i < b.count, (0x30...0x39).contains(b[i]) {
                fraction += Double(b[i] - 0x30) * scale
                scale /= 10
                i += 1
            }
        }
        // Days since 1970 from a civil date.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return Date(timeIntervalSince1970: Double(days * 86_400 + hour * 3600 + minute * 60 + second) + fraction)
    }

    private static let http: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    private static let lock = NSLock()

    /// Fri, 24 May 2013 00:00:00 GMT
    static func parseHTTP(_ text: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return http.date(from: text)
    }

    static func httpString(_ date: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return http.string(from: date)
    }

    static func string(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.000Z", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
    }
}

/// A small XML tree: S3 answers are short and flat.
final class XMLNode {
    let name: String
    var text = ""
    var children: [XMLNode] = []

    init(_ name: String) { self.name = name }

    func first(_ name: String) -> XMLNode? { children.first { $0.name == name } }
    func all(_ name: String) -> [XMLNode] { children.filter { $0.name == name } }
    func string(_ name: String) -> String? { first(name)?.text }

    static func parse(_ data: Data) -> XMLNode? {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse() else { return nil }
        return reader.root
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let node = XMLNode(elementName)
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

    /// Text made safe to sit inside an element.
    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            case "\r": out += "&#13;"
            default: out.append(character)
            }
        }
        return out
    }
}
