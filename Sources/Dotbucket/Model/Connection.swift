import Foundation
import Security

/// How a store is spoken to.
enum StoreKind: String {
    case s3, sftp, ftp, webdav
}

/// What a file server needs to let someone in.
struct ServerLogin: Equatable {
    var host = ""
    var port: Int?
    var user = ""
    var password = ""
    /// SFTP: a private key file. The password is then the key's passphrase.
    var keyFile = ""
    /// FTP: ask for TLS before signing in.
    var secure = false
    /// WebDAV: the address of the top folder.
    var url: URL?
}

/// The services the app knows how to address. "Other" is any server that speaks S3.
enum Service: String, Codable, CaseIterable {
    case amazon, r2, b2, wasabi, spaces, minio, other, sftp, ftp, ftps, webdav

    var kind: StoreKind {
        switch self {
        case .sftp: return .sftp
        case .ftp, .ftps: return .ftp
        case .webdav: return .webdav
        default: return .s3
        }
    }

    var title: String {
        switch self {
        case .sftp: return "SFTP"
        case .ftp: return "FTP"
        case .ftps: return "FTP with TLS"
        case .webdav: return "WebDAV"
        case .amazon: return "Amazon S3"
        case .r2: return "Cloudflare R2"
        case .b2: return "Backblaze B2"
        case .wasabi: return "Wasabi"
        case .spaces: return "DigitalOcean Spaces"
        case .minio: return "MinIO"
        case .other: return "Other S3"
        }
    }

    /// The server's address as first filled in. {region} stands for whatever the region field holds.
    var server: String {
        switch self {
        case .amazon, .r2, .other, .sftp, .ftp, .ftps, .webdav: return ""
        case .b2: return "https://s3.{region}.backblazeb2.com"
        case .wasabi: return "https://s3.{region}.wasabisys.com"
        case .spaces: return "https://{region}.digitaloceanspaces.com"
        case .minio: return "http://localhost:9000"
        }
    }

    /// What the empty server field shows.
    var serverHint: String {
        switch self {
        case .amazon: return ""
        case .r2: return "https://ACCOUNT-ID.r2.cloudflarestorage.com"
        case .sftp: return "example.com or example.com:2222"
        case .ftp, .ftps: return "ftp.example.com"
        case .webdav: return "https://example.com/dav/"
        default: return "https://s3.example.com"
        }
    }

    var region: String {
        switch self {
        case .r2: return "auto"
        case .b2: return "us-west-004"
        case .spaces: return "nyc3"
        default: return "us-east-1"
        }
    }

    var needsServer: Bool { self != .amazon }

    /// Spaces names its data centres in the address and signs every request for us-east-1.
    func signingRegion(_ region: String) -> String {
        self == .spaces ? "us-east-1" : region
    }
}

/// A saved connection. Everything here is in connections.json except the secret, which is in the Keychain.
struct Connection: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name = ""
    var service = Service.amazon
    var accessKey = ""
    var region = "us-east-1"
    var server = ""
    var addressing = Addressing.auto
    /// Where the connection opens: "bucket" or "bucket/folder". Empty means the list of buckets.
    var start = ""
    /// Folders kept in the sidebar, as bucket/folder/.
    var pins: [String] = []
    /// SFTP: the private key file to sign in with, when not one of the usual ones.
    var keyFile = ""
    /// S3: buckets opened by name with keys that can't list buckets, kept so they are there next time.
    var buckets: [String] = []

    init() {}

    var kind: StoreKind { service.kind }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        // A service or addressing this version doesn't know is read as the plainest one, not as a broken file.
        service = (try? c.decodeIfPresent(String.self, forKey: .service)).flatMap { $0 }.flatMap(Service.init(rawValue:)) ?? .other
        accessKey = try c.decodeIfPresent(String.self, forKey: .accessKey) ?? ""
        region = try c.decodeIfPresent(String.self, forKey: .region) ?? "us-east-1"
        server = try c.decodeIfPresent(String.self, forKey: .server) ?? ""
        addressing = (try? c.decodeIfPresent(String.self, forKey: .addressing)).flatMap { $0 }.flatMap(Addressing.init(rawValue:)) ?? .auto
        start = try c.decodeIfPresent(String.self, forKey: .start) ?? ""
        pins = try c.decodeIfPresent([String].self, forKey: .pins) ?? []
        keyFile = try c.decodeIfPresent(String.self, forKey: .keyFile) ?? ""
        buckets = try c.decodeIfPresent([String].self, forKey: .buckets) ?? []
    }

    /// The server's address with the region put in.
    var resolvedServer: String {
        server.replacingOccurrences(of: "{region}", with: region.trimmingCharacters(in: .whitespaces))
    }

    var endpoint: Endpoint? {
        if service == .amazon && server.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        return Endpoint(resolvedServer, addressing: addressing)
    }

    /// The bucket and folder the connection opens at.
    var startPath: S3Path? {
        if kind != .s3 {
            guard var path = FilePath.parse(start) else { return nil }
            if !path.key.isEmpty, !path.key.hasSuffix("/") { path.key += "/" }
            return path
        }
        guard var path = S3Path.parse(start) else { return nil }
        if !path.key.isEmpty, !path.key.hasSuffix("/") { path.key += "/" }
        return path
    }

    /// The host shown under the name.
    var hostWords: String {
        if kind != .s3 {
            let login = login(Secret(secretKey: ""))
            let user = login.user.isEmpty ? "" : login.user + "@"
            if kind == .webdav { return login.url?.host ?? server }
            return user + login.host + (login.port.map { ":\($0)" } ?? "")
        }
        let region = region.trimmingCharacters(in: .whitespaces)
        if let endpoint { return endpoint.authority }
        return Endpoint.amazon(region: region.isEmpty ? "us-east-1" : region).host
    }

    /// What is wrong with the connection as filled in, in a few words; nothing when it can be used.
    func problem(secret: String) -> String? {
        if kind != .s3 {
            let login = login(Secret(secretKey: secret))
            if server.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the server's address." }
            switch kind {
            case .webdav:
                guard let url = login.url, url.host != nil, ["http", "https"].contains(url.scheme ?? "") else { return "The address starts with https://" }
            default:
                if login.host.isEmpty || login.host.contains("/") || login.host.contains(" ") { return "That server address can't be used." }
                if kind == .sftp, login.user.isEmpty { return "Enter the user name." }
            }
            if !start.trimmingCharacters(in: .whitespaces).isEmpty, startPath == nil { return "Open at: use /folder/folder." }
            return nil
        }
        if accessKey.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the access key." }
        if secret.isEmpty { return "Enter the secret key." }
        if region.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the region." }
        if service.needsServer || !server.trimmingCharacters(in: .whitespaces).isEmpty {
            if server.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the server's address." }
            if server.contains("ACCOUNT-ID") || endpoint == nil { return "That server address can't be used." }
        }
        if !start.trimmingCharacters(in: .whitespaces).isEmpty, startPath == nil { return "That bucket name can't be used." }
        return nil
    }

    func config(_ secret: Secret) -> S3Config {
        let region = region.trimmingCharacters(in: .whitespaces)
        return S3Config(endpoint: endpoint, region: service.signingRegion(region.isEmpty ? "us-east-1" : region), addressing: addressing,
                        credentials: Credentials(accessKey: accessKey.trimmingCharacters(in: .whitespaces), secretKey: secret.secretKey, sessionToken: secret.sessionToken))
    }

    /// The sign-in for a file server, read from the same fields: the server's address, the user name where
    /// S3 has an access key, the password where S3 has a secret key.
    func login(_ secret: Secret) -> ServerLogin {
        var login = ServerLogin()
        login.user = accessKey.trimmingCharacters(in: .whitespaces)
        login.password = secret.secretKey
        login.keyFile = keyFile.trimmingCharacters(in: .whitespaces)
        login.secure = service == .ftps
        var text = server.trimmingCharacters(in: .whitespaces)
        if kind == .webdav {
            if !text.isEmpty, !text.contains("://") { text = "https://" + text }
            if !text.isEmpty, !text.hasSuffix("/") { text += "/" }
            login.url = URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
            login.host = login.url?.host ?? ""
            return login
        }
        // sftp://user@host:port/ is read too, for an address pasted whole.
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        if let at = text.lastIndex(of: "@") {
            if login.user.isEmpty { login.user = String(text[..<at]) }
            text = String(text[text.index(after: at)...])
        }
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            // An IPv6 address in brackets, with the port after them.
            login.host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if rest.hasPrefix(":") { login.port = Int(rest.dropFirst()) }
        } else if let colon = text.lastIndex(of: ":"), text.firstIndex(of: ":") == colon, let port = Int(text[text.index(after: colon)...]) {
            login.host = String(text[..<colon])
            login.port = port
        } else {
            login.host = text
        }
        return login
    }

    /// A name for a connection that was given none.
    var fallbackName: String {
        if kind != .s3 {
            if let path = startPath, !path.key.isEmpty { return path.key.keyName }
            let host = login(Secret(secretKey: "")).host
            return host.isEmpty ? service.title : host
        }
        if let path = startPath { return path.key.isEmpty ? path.bucket : path.key.keyName }
        return service.title
    }
}

/// What must stay secret about a connection.
struct Secret: Codable, Equatable {
    var secretKey: String
    var sessionToken: String?
}

/// Where secrets are kept.
protocol SecretStore {
    func secret(for id: String) -> Secret?
    func save(_ secret: Secret, for id: String, label: String) throws
    func delete(_ id: String)
}

/// The macOS Keychain: one password item per connection, readable by this app.
struct KeychainSecrets: SecretStore {
    var service = App.bundleID

    private func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id]
    }

    func secret(for id: String) -> Secret? {
        var query = query(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return try? JSONDecoder().decode(Secret.self, from: data)
    }

    func save(_ secret: Secret, for id: String, label: String) throws {
        let data = try JSONEncoder().encode(secret)
        let changes: [String: Any] = [kSecValueData as String: data, kSecAttrLabel as String: label]
        var status = SecItemUpdate(query(id) as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(id)
            item.merge(changes) { $1 }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw LocalError("The Keychain would not keep the secret (\(status)).")
        }
    }

    func delete(_ id: String) {
        SecItemDelete(query(id) as CFDictionary)
    }
}

/// For checks and pictures: made-up secrets in a file in the scratch folder. The Keychain is never touched.
final class ScratchSecrets: SecretStore {
    private let file: URL
    private var all: [String: Secret] = [:]

    init(folder: URL) {
        file = folder.appendingPathComponent("made-up-secrets.json")
        if let data = try? Data(contentsOf: file), let read = try? JSONDecoder().decode([String: Secret].self, from: data) { all = read }
    }

    func secret(for id: String) -> Secret? { all[id] }

    func save(_ secret: Secret, for id: String, label: String) throws {
        all[id] = secret
        try JSONEncoder().encode(all).write(to: file, options: .atomic)
    }

    func delete(_ id: String) {
        all[id] = nil
        try? JSONEncoder().encode(all).write(to: file, options: .atomic)
    }
}

/// The saved connections. The one place they change.
@MainActor
final class ConnectionStore {
    static let shared = ConnectionStore()

    private(set) var connections: [Connection] = []
    let secrets: SecretStore
    private let file = App.home.appendingPathComponent("connections.json")
    private var clients: [String: any Storage] = [:]

    init() {
        secrets = App.scratchHome.map { ScratchSecrets(folder: $0) } ?? KeychainSecrets()
        if let data = try? Data(contentsOf: file), let read = try? JSONDecoder().decode([Connection].self, from: data) {
            connections = read
        }
    }

    func connection(_ id: String?) -> Connection? {
        connections.first { $0.id == id }
    }

    /// Adds a connection or replaces the one with the same id. A nil secret keeps the one already kept.
    func save(_ connection: Connection, secret: Secret?) throws {
        var connection = connection
        connection.name = connection.name.trimmingCharacters(in: .whitespaces)
        if connection.name.isEmpty { connection.name = connection.fallbackName }
        if let secret { try secrets.save(secret, for: connection.id, label: "\(App.name): \(connection.name)") }
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        clients.removeValue(forKey: connection.id)?.shutDown()
        write()
    }

    func remove(_ id: String) {
        connections.removeAll { $0.id == id }
        secrets.delete(id)
        clients.removeValue(forKey: id)?.shutDown()
        write()
    }

    func move(_ id: String, to index: Int) {
        guard let from = connections.firstIndex(where: { $0.id == id }) else { return }
        let connection = connections.remove(at: from)
        connections.insert(connection, at: min(max(index, 0), connections.count))
        write()
    }

    func setPinned(_ pinned: Bool, _ path: String, in id: String) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        connections[index].pins.removeAll { $0 == path }
        if pinned { connections[index].pins.append(path) }
        write()
    }

    /// Keeps or drops the name of a bucket for keys that can't list buckets.
    func setKnown(_ known: Bool, bucket: String, in id: String) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        if known == connections[index].buckets.contains(bucket) { return }
        connections[index].buckets.removeAll { $0 == bucket }
        if known { connections[index].buckets.append(bucket) }
        write()
    }

    /// Lets go of a connection's client: its sign-in, sockets and helper programs. The next use makes a new one.
    func disconnect(_ id: String) {
        clients.removeValue(forKey: id)?.shutDown()
    }

    /// The client for a connection, made once. Nil when its secret cannot be read.
    func client(for id: String) -> (any Storage)? {
        if let client = clients[id] { return client }
        guard let connection = connection(id) else { return nil }
        // A file server may want no password at all: a key from the usual place, or anyone may come in.
        guard let secret = secrets.secret(for: id) ?? (connection.kind == .s3 ? nil : Secret(secretKey: "")) else { return nil }
        guard let client = Stores.make(connection, secret: secret) else { return nil }
        clients[id] = client
        return client
    }

    private func write() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(connections) { try? data.write(to: file, options: .atomic) }
        NotificationCenter.default.post(name: .connectionsChanged, object: nil)
    }
}

/// Makes the client that speaks a connection's kind of store.
enum Stores {
    static func make(_ connection: Connection, secret: Secret) -> (any Storage)? {
        switch connection.kind {
        case .s3: return S3Client(connection.config(secret))
        case .sftp: return SFTPClient(connection.login(secret))
        case .webdav: return WebDAVClient(connection.login(secret))
        case .ftp: return FTPClient(connection.login(secret))
        }
    }
}
