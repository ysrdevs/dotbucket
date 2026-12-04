import Foundation

/// Checks of signing and of everything that reads or writes text: addresses, paths, dates, XML.
/// The signatures are compared with the worked examples in Amazon's own documentation, so the signer is not
/// only agreeing with itself.
@MainActor
enum SignSelfTest {
    static func run() {
        let check = SelfTest.check

        // MARK: Encoding
        check(AWSEncode.encode("a b/c+d%e~f_g-h.i", keepSlash: true) == "a%20b/c%2Bd%25e~f_g-h.i", "a path keeps its slashes and encodes the rest")
        check(AWSEncode.encode("a/b", keepSlash: false) == "a%2Fb", "a query value encodes slashes too")
        check(AWSEncode.encode("é😀", keepSlash: true) == "%C3%A9%F0%9F%98%80", "letters outside ASCII are encoded byte by byte, in capitals")
        check(AWSEncode.encode("!*'()", keepSlash: true) == "%21%2A%27%28%29", "the marks that plain URL encoding leaves alone are encoded")
        check(AWSEncode.query([("prefix", "J"), ("max-keys", "2"), ("a", "")]) == "a=&max-keys=2&prefix=J", "a query is sorted by name and an empty value keeps its equals sign")
        check(SigV4.timestamp(Date(timeIntervalSince1970: 1_369_353_600)) == "20130524T000000Z", "a time stamp is written the AWS way")
        check(Hash.sha256Hex(Data()) == Hash.emptySHA256 && Hash.sha256Hex(Data("Welcome to Amazon S3.".utf8)) == "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072", "SHA-256 matches the documented digests")
        check(Hash.md5Hex(Data("hello".utf8)) == "5d41402abc4b2a76b9719d911017c592", "MD5 matches a known digest")

        // MARK: Amazon's worked examples
        let credentials = Credentials(accessKey: "AKIAIOSFODNN7EXAMPLE", secretKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", sessionToken: nil)
        let stamp = "20130524T000000Z"
        let host = "examplebucket.s3.amazonaws.com"
        func sign(_ method: String, _ path: String, _ query: [(String, String)], _ headers: [String: String], _ payload: String) -> SigV4.Result {
            var all = headers
            all["host"] = host
            all["x-amz-date"] = stamp
            all["x-amz-content-sha256"] = payload
            return SigV4.sign(method: method, path: path, query: query, headers: all, payloadHash: payload, stamp: stamp, credentials: credentials, region: "us-east-1")
        }
        let get = sign("GET", "/test.txt", [], ["range": "bytes=0-9"], Hash.emptySHA256)
        check(get.signature == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41", "GET object: the signature is Amazon's")
        check(get.authorization == "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41", "GET object: the whole Authorization header is Amazon's")
        let put = sign("PUT", "/" + AWSEncode.encode("test$file.text", keepSlash: true), [], ["date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY"], "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072")
        check(put.signature == "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd", "PUT object with a $ in its name: the signature is Amazon's")
        let lifecycle = sign("GET", "/", [("lifecycle", "")], [:], Hash.emptySHA256)
        check(lifecycle.signature == "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543", "GET with a bare query word: the signature is Amazon's")
        let list = sign("GET", "/", [("max-keys", "2"), ("prefix", "J")], [:], Hash.emptySHA256)
        check(list.signature == "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7", "list objects: the signature is Amazon's")
        let link = SigV4.presignedQuery(method: "GET", host: host, path: "/test.txt", query: [], expires: 86_400, stamp: stamp, credentials: credentials, region: "us-east-1")
        check(link == "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404", "a share link: the whole query is Amazon's")
        let spaced = SigV4.canonicalRequest(method: "GET", path: "/", query: [], headers: ["x-amz-meta-note": "  two   words  ", "host": "h"], payloadHash: "x")
        check(spaced.text.contains("x-amz-meta-note:two words\n") && spaced.signedHeaders == "host;x-amz-meta-note", "header values are trimmed and their runs of spaces closed up")
        let token = SigV4.presignedQuery(method: "GET", host: host, path: "/a", query: [], expires: 60, stamp: stamp, credentials: Credentials(accessKey: "A", secretKey: "B", sessionToken: "T/1+2"), region: "eu-west-1")
        check(token.contains("X-Amz-Security-Token=T%2F1%2B2") && token.contains("%2Feu-west-1%2Fs3%2F"), "a share link from temporary keys carries the token")

        // MARK: Addresses
        let amazon = Endpoint.amazon(region: "eu-west-1")
        var target = amazon.target(bucket: "my-photos", key: "2026/a b.jpg")
        check(target.host == "my-photos.s3.eu-west-1.amazonaws.com" && target.path == "/2026/a%20b.jpg", "Amazon: the bucket goes in the host name")
        target = amazon.target(bucket: "my.dotted.bucket", key: "k")
        check(target.host == "s3.eu-west-1.amazonaws.com" && target.path == "/my.dotted.bucket/k", "Amazon: a bucket with dots goes in the path, where the certificate still fits")
        target = amazon.target(bucket: "Capital_Bucket", key: nil)
        check(target.host == "s3.eu-west-1.amazonaws.com" && target.path == "/Capital_Bucket", "Amazon: a name that is no host name goes in the path")
        target = amazon.target(bucket: nil, key: nil)
        check(target.host == "s3.eu-west-1.amazonaws.com" && target.path == "/", "no bucket: the service's own address")
        check(Endpoint.amazon(region: "cn-north-1").host == "s3.cn-north-1.amazonaws.com.cn", "China regions have their own domain")
        let custom = Endpoint("minio.example.com:9000")
        check(custom?.scheme == "https" && custom?.host == "minio.example.com" && custom?.port == 9000 && custom?.authority == "minio.example.com:9000" && custom?.isAmazon == false, "a typed server without a scheme is https, and keeps its port")
        target = custom!.target(bucket: "photos", key: "a/b")
        check(target.host == "minio.example.com:9000" && target.path == "/photos/a/b", "another server: the bucket goes in the path")
        var named = custom!
        named.addressing = .virtualHost
        target = named.target(bucket: "photos", key: "a")
        check(target.host == "photos.minio.example.com:9000" && target.path == "/a", "host-name addressing can be asked for on any server")
        var forced = amazon
        forced.addressing = .path
        check(forced.target(bucket: "my-photos", key: "a").path == "/my-photos/a", "path addressing can be asked for on Amazon")
        check(Endpoint("http://10.0.0.5:9000/")?.scheme == "http" && Endpoint("https://ACCOUNT.r2.cloudflarestorage.com")?.host == "account.r2.cloudflarestorage.com", "http is kept when typed, and a host is lower case")
        check(Endpoint("https://example.com:443")?.authority == "example.com" && Endpoint("http://example.com:80")?.authority == "example.com" && Endpoint("http://example.com:443")?.authority == "example.com:443", "the scheme's own port is left out of the Host header")
        check(Endpoint("") == nil && Endpoint("ftp://x") == nil && Endpoint("  ") == nil, "nonsense is not a server")
        check(Endpoint("https://s3.us-west-2.amazonaws.com")?.isAmazon == true, "Amazon's address typed by hand is known as Amazon's")
        check(Endpoint.isDNSName("abc") && Endpoint.isDNSName("my-bucket-1") && !Endpoint.isDNSName("ab") && !Endpoint.isDNSName("a.b.c") && !Endpoint.isDNSName("-abc") && !Endpoint.isDNSName("Abc"), "what counts as a host name")
        check(amazon.url(host: "h.example.com", path: "/a%20b/c", query: "x=1&y=%2F")?.absoluteString == "https://h.example.com/a%20b/c?x=1&y=%2F", "an address is put together exactly as it was signed")

        // MARK: Paths typed into Go to
        check(S3Path.parse("s3://photos/2026/trip/") == S3Path(bucket: "photos", key: "2026/trip/"), "s3://bucket/folder/")
        check(S3Path.parse("  S3://photos  ") == S3Path(bucket: "photos", key: ""), "s3://bucket, with spaces around it")
        check(S3Path.parse("photos/2026/a b.jpg") == S3Path(bucket: "photos", key: "2026/a b.jpg"), "bucket/key")
        check(S3Path.parse("/photos/2026") == S3Path(bucket: "photos", key: "2026"), "a leading slash is ignored")
        check(S3Path.parse("'s3://photos/a'") == S3Path(bucket: "photos", key: "a"), "quotes around a pasted path are dropped")
        check(S3Path.parse("arn:aws:s3:::photos/2026/") == S3Path(bucket: "photos", key: "2026/"), "an ARN")
        check(S3Path.parse("https://photos.s3.eu-west-1.amazonaws.com/2026/a%20b.jpg?versionId=1") == S3Path(bucket: "photos", key: "2026/a b.jpg"), "Amazon's host-name address, decoded, without its query")
        check(S3Path.parse("https://s3.eu-west-1.amazonaws.com/photos/2026/") == S3Path(bucket: "photos", key: "2026/"), "Amazon's path address")
        check(S3Path.parse("https://photos.s3.amazonaws.com/a") == S3Path(bucket: "photos", key: "a"), "Amazon's old address without a region")
        check(S3Path.parse("https://minio.example.com:9000/photos/a", endpoint: custom) == S3Path(bucket: "photos", key: "a"), "an address on the connection's own server")
        check(S3Path.parse("https://photos.minio.example.com:9000/a/b", endpoint: custom) == S3Path(bucket: "photos", key: "a/b"), "the same with the bucket in the host name")
        check(S3Path.parse("2026/trip/", home: "photos") == S3Path(bucket: "photos", key: "2026/trip/"), "in a connection tied to a bucket, plain text is a path inside it")
        check(S3Path.parse("photos/2026/", home: "photos") == S3Path(bucket: "photos", key: "2026/"), "unless it starts with the bucket's own name")
        check(S3Path.parse("s3://other/x", home: "photos") == S3Path(bucket: "other", key: "x"), "and s3:// always means what it says")
        check(S3Path.parse("") == nil && S3Path.parse("s3://") == nil && S3Path.parse("   ") == nil, "nothing typed is no path")
        check(S3Path(bucket: "b", key: "a/c d").text == "s3://b/a/c d", "a path as text")
        check("a/b/c.txt".parentPrefix == "a/b/" && "a/b/".parentPrefix == "a/" && "a".parentPrefix == "" && "a/".parentPrefix == "", "the folder a key is in")
        check("a/b/c.txt".keyName == "c.txt" && "a/b/".keyName == "b" && "top".keyName == "top", "the last part of a key")

        // MARK: Dates
        check(S3Date.parse("2013-05-24T00:00:00.000Z") == Date(timeIntervalSince1970: 1_369_353_600), "a date with a fraction")
        check(S3Date.parse("2013-05-24T00:00:00Z") == Date(timeIntervalSince1970: 1_369_353_600), "a date without one")
        check(S3Date.parse("2024-02-29T23:59:59.500Z").map { abs($0.timeIntervalSince1970 - 1_709_251_199.5) < 0.001 } == true, "a leap day, with half a second")
        check(S3Date.parse("1970-01-01T00:00:00.000Z") == Date(timeIntervalSince1970: 0) && S3Date.parse("2000-03-01T00:00:00.000Z") == Date(timeIntervalSince1970: 951_868_800), "the start of the count and the day after a century's leap day")
        check(S3Date.parse("not a date") == nil && S3Date.parse("2013-13-24T00:00:00Z") == nil, "nonsense is no date")
        check(S3Date.parseHTTP("Fri, 24 May 2013 00:00:00 GMT") == Date(timeIntervalSince1970: 1_369_353_600), "a header's date")
        let round = Date(timeIntervalSince1970: 1_800_000_000)
        check(S3Date.parse(S3Date.string(round)) == round && S3Date.parseHTTP(S3Date.httpString(round)) == round, "dates written out read back the same")

        // MARK: XML
        let tree = XMLNode.parse(Data("<A><B>one &amp; two</B><C><D>x</D><D>y</D></C><E/></A>".utf8))
        check(tree?.name == "A" && tree?.string("B") == "one & two" && tree?.first("C")?.all("D").map(\.text) == ["x", "y"] && tree?.string("E") == "", "a small XML tree is read")
        check(XMLNode.parse(Data("<A><B></A>".utf8)) == nil, "broken XML is refused")
        let odd = "a<b>&\"c'\r"
        check(XMLNode.parse(Data("<K>\(XMLNode.escape(odd))</K>".utf8))?.text == odd, "odd characters survive being written into XML and read back")
        let error = S3Client.error(from: Data("<?xml version=\"1.0\"?><Error><Code>NoSuchBucket</Code><Message>Gone</Message><Region>eu-west-1</Region></Error>".utf8), status: 404)
        check(error.code == "NoSuchBucket" && error.message == "Gone" && error.region == "eu-west-1" && error.isMissing && error.plain == "No such bucket.", "a refusal is read, and said plainly")
        check(S3Client.error(from: Data(), status: 403).isDenied && S3Client.error(from: Data(), status: 404).isMissing, "a refusal with no body is known by its number")
        check(S3Error(status: 400, code: "Odd", message: "Something odd", region: nil).plain == "Something odd." && S3Error(status: 418, code: "Odd", message: "", region: nil).plain == "Error 418.", "an unknown refusal says what the server said")

        // MARK: Words
        check(Words.size(0) == "0 bytes" && Words.size(1) == "1 byte" && Words.size(999) == "999 bytes" && Words.size(1500) == "2 KB" && Words.size(2_400_000_000) == "2.4 GB", "sizes in words (\(Words.size(1500)), \(Words.size(2_400_000_000)))")
        check(Words.items(1) == "1 item" && Words.items(12_345) == "12,345 items", "counts in words")
        check(Words.duration(5) == "5 s" && Words.duration(125) == "2 min" && Words.duration(7800) == "2 h 10 min", "time left in words")
    }
}
