import Foundation

/// Checks of saved connections: what each service fills in, what is refused, what reaches the disk, and that
/// the secret key is kept apart. The Keychain check adds one item of its own and removes it again.
@MainActor
enum ConnectionSelfTest {
    private static let check = SelfTest.check

    static func run() {
        // What each service starts with.
        check(Service.allCases.map(\.title) == ["Amazon S3", "Cloudflare R2", "Backblaze B2", "Wasabi", "DigitalOcean Spaces", "MinIO", "Other S3", "SFTP", "FTP", "FTP with TLS", "WebDAV"], "services: the list offered")
        var c = Connection()
        c.accessKey = "AKIDEXAMPLE"
        check(c.endpoint == nil && c.hostWords == "s3.us-east-1.amazonaws.com", "amazon: no server of its own; the host follows the region")
        c.region = "eu-central-1"
        check(c.hostWords == "s3.eu-central-1.amazonaws.com" && c.config(Secret(secretKey: "x")).region == "eu-central-1", "amazon: requests are signed for the region typed")
        check(c.problem(secret: "") == "Enter the secret key." && c.problem(secret: "x") == nil, "amazon: keys and a region are enough")
        c.region = " "
        check(c.problem(secret: "x") == "Enter the region.", "a region is needed")

        var b2 = Connection()
        b2.service = .b2
        b2.accessKey = "k"
        b2.region = Service.b2.region
        b2.server = Service.b2.server
        check(b2.resolvedServer == "https://s3.us-west-004.backblazeb2.com" && b2.endpoint?.host == "s3.us-west-004.backblazeb2.com", "backblaze: the region is put into the server's address")
        b2.region = "eu-central-003"
        check(b2.hostWords == "s3.eu-central-003.backblazeb2.com", "backblaze: changing the region changes the address")

        var wasabi = Connection()
        wasabi.service = .wasabi
        wasabi.region = "ap-southeast-2"
        wasabi.server = Service.wasabi.server
        check(wasabi.hostWords == "s3.ap-southeast-2.wasabisys.com", "wasabi: the address follows the region")

        var spaces = Connection()
        spaces.service = .spaces
        spaces.accessKey = "k"
        spaces.region = "fra1"
        spaces.server = Service.spaces.server
        check(spaces.hostWords == "fra1.digitaloceanspaces.com" && spaces.config(Secret(secretKey: "x")).region == "us-east-1", "spaces: the data centre is in the address; requests are signed for us-east-1")

        var r2 = Connection()
        r2.service = .r2
        r2.accessKey = "k"
        r2.region = Service.r2.region
        check(r2.problem(secret: "x") == "Enter the server's address.", "r2: the account's address must be given")
        r2.server = Service.r2.serverHint
        check(r2.problem(secret: "x") == "That server address can't be used.", "r2: the example address is not taken for a real one")
        r2.server = "https://0123456789abcdef.r2.cloudflarestorage.com"
        check(r2.problem(secret: "x") == nil && r2.config(Secret(secretKey: "x")).region == "auto", "r2: with the address it is ready, signed for auto")

        var minio = Connection()
        minio.service = .minio
        minio.accessKey = "k"
        minio.server = Service.minio.server
        check(minio.endpoint?.scheme == "http" && minio.endpoint?.authority == "localhost:9000", "minio: a plain http server on this Mac is allowed")
        check(minio.endpoint?.usesVirtualHost(for: "photos") == false, "minio: a local server is addressed by path")
        minio.addressing = .virtualHost
        check(minio.endpoint?.usesVirtualHost(for: "photos") == true, "addressing: host names can be asked for")
        minio.server = "ftp://example.com"
        check(minio.problem(secret: "x") == "That server address can't be used.", "a server that is not http or https is refused")

        // Where a connection opens.
        c = Connection()
        check(c.startPath == nil, "open at: empty means the list of buckets")
        c.start = "photos"
        check(c.startPath == S3Path(bucket: "photos", key: ""), "open at: a bucket")
        c.start = "photos/2026/trips"
        check(c.startPath == S3Path(bucket: "photos", key: "2026/trips/") && c.fallbackName == "trips", "open at: a folder, with or without its last slash")
        c.start = "s3://photos/2026/"
        check(c.startPath == S3Path(bucket: "photos", key: "2026/"), "open at: an s3:// path is taken too")
        c.start = "  photos/2026  "
        check(c.startPath?.key == "2026/", "open at: spaces around it don't matter")
        c.start = "/"
        c.accessKey = "k"
        check(c.problem(secret: "x") == "That bucket name can't be used.", "open at: something that is no path is refused")

        // The store. Each `ConnectionStore()` reads the folder afresh, like a new launch.
        let store = ConnectionStore()
        var one = Connection()
        one.name = "  Photos  "
        one.accessKey = "AKIDONE"
        one.start = "photos"
        var two = Connection()
        two.accessKey = "AKIDTWO"
        two.service = .wasabi
        two.server = Service.wasabi.server
        try? store.save(one, secret: Secret(secretKey: "secret-one", sessionToken: "token-one"))
        try? store.save(two, secret: Secret(secretKey: "secret-two"))
        check(store.connections.map(\.name) == ["Photos", "Wasabi"], "store: names are trimmed, and a connection without one is named after its service")
        var again = ConnectionStore()
        check(again.connections == store.connections, "store: connections are there after a restart")
        check(again.secrets.secret(for: one.id) == Secret(secretKey: "secret-one", sessionToken: "token-one"), "store: the secret key and session token come back for the right connection")
        let file = App.home.appendingPathComponent("connections.json")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(text.contains("AKIDONE") && !text.contains("secret-one") && !text.contains("token-one") && !text.contains("secret-two"), "store: the file of connections holds no secret key or token")
        check(store.client(for: one.id) != nil && store.client(for: one.id) === store.client(for: one.id), "store: a client is made once for a connection")
        check(store.client(for: "nobody") == nil, "store: no client for a connection that is not there")

        var changed = store.connections[0]
        changed.region = "eu-west-2"
        let old = store.client(for: one.id)
        try? store.save(changed, secret: nil)
        check(store.secrets.secret(for: one.id)?.secretKey == "secret-one", "store: saving without a secret keeps the one kept")
        check(store.client(for: one.id) !== old && (store.client(for: one.id) as? S3Client)?.config.region == "eu-west-2", "store: a changed connection gets a new client")

        store.setPinned(true, "photos/2026/", in: one.id)
        store.setPinned(true, "photos/2025/", in: one.id)
        store.setPinned(true, "photos/2026/", in: one.id)
        check(store.connection(one.id)?.pins == ["photos/2025/", "photos/2026/"], "pins: a folder is pinned once")
        store.setPinned(false, "photos/2025/", in: one.id)
        check(store.connection(one.id)?.pins == ["photos/2026/"], "pins: unpinning takes it out")
        store.move(two.id, to: 0)
        again = ConnectionStore()
        check(again.connections.map(\.id) == [two.id, one.id] && again.connection(one.id)?.pins == ["photos/2026/"], "store: order and pins are there after a restart")

        store.remove(one.id)
        check(store.connections.map(\.id) == [two.id] && store.secrets.secret(for: one.id) == nil && store.secrets.secret(for: two.id) != nil, "store: removing a connection removes its secret and no other")
        store.remove(two.id)
        check(ConnectionStore().connections.isEmpty, "store: nothing is left behind")

        // A file written by a later or earlier version: unknown things are passed over, missing ones filled in.
        try? Data(#"[{"accessKey":"AKIDOLD","future":true},{"id":"x","service":"something-new","accessKey":"k"}]"#.utf8).write(to: file)
        let read = ConnectionStore().connections
        check(read.count == 2 && read.first?.accessKey == "AKIDOLD" && read.first?.region == "us-east-1" && read.first?.id.isEmpty == false, "store: a file with fields missing still opens")
        try? Data("not json".utf8).write(to: file)
        check(ConnectionStore().connections.isEmpty, "store: a damaged file gives an empty list, not a crash")
        try? FileManager.default.removeItem(at: file)
    }

    /// The real Keychain, with one item under a service name used for nothing else. It is removed at the end.
    static func keychain() {
        let keychain = KeychainSecrets(service: "com.ysr.dotbucket.selftest")
        let id = "check-" + UUID().uuidString
        defer { keychain.delete(id) }
        check(keychain.secret(for: id) == nil, "keychain: nothing there to begin with")
        do {
            try keychain.save(Secret(secretKey: "made-up-one", sessionToken: nil), for: id, label: "Dotbucket self-test")
            check(keychain.secret(for: id) == Secret(secretKey: "made-up-one", sessionToken: nil), "keychain: a secret is kept and read back")
            try keychain.save(Secret(secretKey: "made-up-two", sessionToken: "token"), for: id, label: "Dotbucket self-test")
            check(keychain.secret(for: id) == Secret(secretKey: "made-up-two", sessionToken: "token"), "keychain: saving again replaces it")
            check(keychain.secret(for: id + "-other") == nil, "keychain: another connection's id finds nothing")
        } catch {
            check(false, "keychain: the item could be saved (\(error.plainWords))")
        }
        keychain.delete(id)
        check(keychain.secret(for: id) == nil, "keychain: deleting removes it")
    }

    /// The form for the kinds of server that are not S3.
    static func servers() async {
        let store = ConnectionStore.shared
        let before = store.connections.count
        var saved: Connection?
        let form = ConnectionEditor(nil) { saved = $0 }
        form.frame = CGRect(origin: .zero, size: form.cardSize)
        form.startInput.stringValue = "some-bucket/folder"
        form.choose(.sftp)
        form.layoutSubtreeIfNeeded()
        check(!form.keyInput.isHidden && form.regionInput.isHidden && !form.serverInput.isHidden, "form: SFTP asks for a server and a key file, and no region")
        check(form.startInput.stringValue.isEmpty && form.startInput.placeholder == "/folder (optional)", "form: a bucket left in Open at is cleared for a file server")
        form.confirm()
        check(form.statusWords == "Enter the server's address.", "form: a file server needs an address")
        form.serverInput.stringValue = "box.example:2222"
        form.confirm()
        check(form.statusWords == "Enter the user name.", "form: SFTP needs a user name")
        form.chooseKey = { done in done(URL(fileURLWithPath: NSHomeDirectory() + "/.ssh/made_up_key")) }
        form.keyInput.stringValue = ""
        form.layoutSubtreeIfNeeded()
        check(form.cardSize.height > 300, "form: the card is tall enough for its rows")

        form.choose(.ftp)
        form.layoutSubtreeIfNeeded()
        check(form.keyInput.isHidden && form.accessInput.placeholder == "anonymous" && form.serverInput.stringValue == "box.example:2222", "form: FTP keeps the address, hides the key file and offers anonymous")
        form.serverInput.stringValue = "not a/server"
        form.confirm()
        check(form.statusWords == "That server address can't be used.", "form: an address that is no host is refused")

        let server = FakeDAV()
        guard (try? server.start()) != nil else {
            check(false, "form: the fake WebDAV server starts")
            return
        }
        defer { server.stop() }
        server.makeFolder("/docs")
        form.choose(.webdav)
        form.layoutSubtreeIfNeeded()
        form.serverInput.stringValue = "ftp://nowhere"
        form.confirm()
        check(form.statusWords == "The address starts with https://", "form: a WebDAV address must be a web address")
        form.serverInput.stringValue = server.top
        form.accessInput.stringValue = server.user
        form.secretInput.stringValue = "not the password"
        form.test()
        await form.tested()
        check(form.statusWords == "The user name or password is wrong.", "form: Test says when the password is wrong")
        form.secretInput.stringValue = server.password
        form.test()
        await form.tested()
        check(form.statusWords == "Connected.", "form: Test signs in to a file server and looks into its folder")
        form.startInput.stringValue = "/docs"
        form.test()
        await form.tested()
        check(form.statusWords == "Connected.", "form: Test looks into the folder named in Open at")
        form.startInput.stringValue = "/no-such-folder"
        form.test()
        await form.tested()
        check(form.statusWords == "Not found.", "form: Test says when that folder is not there")
        form.startInput.stringValue = "/docs"
        form.confirm()
        check(store.connections.count == before + 1 && saved?.kind == .webdav && saved?.name == "docs", "form: a WebDAV connection is saved, named after its folder")
        check(saved.flatMap { store.secrets.secret(for: $0.id) }?.secretKey == server.password, "form: its password is kept with the secrets, as typed")
        check(saved?.startPath == S3Path(bucket: "", key: "docs/") && saved?.hostWords == "127.0.0.1", "form: it opens at its folder")
        if let saved {
            let client = store.client(for: saved.id)
            check(client is WebDAVClient, "store: a WebDAV connection gets a WebDAV client")
            // Edited with the password left alone: the kept one stays.
            let edit = ConnectionEditor(saved) { _ in }
            edit.nameInput.stringValue = "Renamed"
            edit.confirm()
            check(store.connection(saved.id)?.name == "Renamed" && store.secrets.secret(for: saved.id)?.secretKey == server.password, "form: editing without retyping the password keeps it")
            store.remove(saved.id)
        }

        // A file server with no password at all still gets a client: a key may do, or anyone may come in.
        var open = Connection()
        open.service = .sftp
        open.server = "box.example"
        open.accessKey = "me"
        try? store.save(open, secret: nil)
        check(store.client(for: open.id) is SFTPClient && store.connection(open.id)?.name == "box.example", "store: an SFTP connection with no password kept gets a client, named after its server")
        var s3 = Connection()
        s3.accessKey = "AKIDMADEUP"
        try? store.save(s3, secret: nil)
        check(store.client(for: s3.id) == nil, "store: an S3 connection with no secret kept gets none")
        store.remove(open.id)
        store.remove(s3.id)
    }
}
