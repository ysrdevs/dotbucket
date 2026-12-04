import AppKit

/// Checks that run inside the app. Each prints a line for every check and a last line with the count.
@MainActor
enum SelfTest {
    private(set) static var failed = 0
    private(set) static var count = 0

    static func check(_ ok: Bool, _ what: String) {
        count += 1
        if !ok { failed += 1 }
        print(ok ? "ok   \(what)" : "FAILED \(what)")
    }

    static func run(_ name: String) async -> Int {
        failed = 0
        count = 0
        // Each line out as it is printed, so a check that hangs shows where.
        setvbuf(stdout, nil, _IOLBF, 0)
        switch name {
        case "sign": SignSelfTest.run()
        case "s3": await S3SelfTest.run()
        case "transfers": await TransferSelfTest.run()
        case "browser": await BrowserSelfTest.run()
        case "connections":
            ConnectionSelfTest.run()
            await ConnectionSelfTest.servers()
        case "keychain": ConnectionSelfTest.keychain()
        case "sftp": await SFTPSelfTest.run()
        case "webdav": await DAVSelfTest.run()
        case "ftp": await FTPSelfTest.run()
        case "viewer": await ViewerSelfTest.run()
        case "update": await UpdateSelfTest.run()
        default:
            print("no such check: \(name)")
            return 1
        }
        print(failed == 0 ? "\(count) checks passed" : "\(failed) of \(count) checks FAILED")
        return failed
    }

    /// A client for the fake server, in either addressing.
    static func client(_ server: FakeS3, named: Bool = false, region: String = "us-east-1", secret: String? = nil, token: String? = nil) -> S3Client {
        let endpoint = Endpoint(named ? server.namedAddress : server.address)!
        let config = S3Config(endpoint: endpoint, region: region, addressing: named ? .virtualHost : .path, credentials: Credentials(accessKey: server.accessKey, secretKey: secret ?? server.secretKey, sessionToken: token))
        let client = S3Client(config)
        client.backoff = 0.02
        return client
    }

    /// Bytes that are not all alike, so a part in the wrong place shows.
    static func bytes(_ count: Int, seed: UInt64 = 1) -> Data {
        var state = seed &* 0x9E3779B97F4A7C15 | 1
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            for i in 0..<words.count {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                words[i] = state
            }
        }
        return data
    }
}
