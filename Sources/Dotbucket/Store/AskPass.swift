import Foundation

/// How a password reaches ssh. ssh will not take one on its command line; it runs a program to ask for it.
/// That program is this app, started a second time by ssh: the copy passes ssh's question to the app over a
/// private socket, prints the answer and is gone before any window exists. The password is never in a file,
/// an argument or the environment.
enum AskPass {
    static let socketKey = "DOTBUCKET_ASKPASS_SOCKET"
    static let tokenKey = "DOTBUCKET_ASKPASS_TOKEN"

    /// Called first thing when the app starts. When ssh started this copy, answers its question and exits.
    static func answerIfAsked() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment[socketKey], let token = environment[tokenKey] else { return }
        let question = CommandLine.arguments.dropFirst().joined(separator: " ").replacingOccurrences(of: "\n", with: " ")
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, connectUnix(fd, path) else { exit(1) }
        let asked = Array("\(token)\n\(question)\n".utf8)
        guard writeAll(fd, asked) else { exit(1) }
        shutdown(fd, SHUT_WR)
        var answer: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            answer.append(contentsOf: buffer[0..<count])
        }
        close(fd)
        // A plus sign and then the secret; anything else means there is nothing to say.
        guard answer.first == UInt8(ascii: "+") else { exit(1) }
        answer.removeFirst()
        answer.append(UInt8(ascii: "\n"))
        _ = writeAll(STDOUT_FILENO, answer)
        exit(0)
    }

    static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if count <= 0 { return false }
            sent += count
        }
        return true
    }

    private static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < room else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
            raw[bytes.count] = 0
        }
        return address
    }

    static func connectUnix(_ fd: Int32, _ path: String) -> Bool {
        guard var address = address(path) else { return false }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
    }

    static func bindUnix(_ fd: Int32, _ path: String) -> Bool {
        guard var address = address(path) else { return false }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
    }
}

/// The app's end: a socket only this user can reach, in a folder only this user can open, that answers the
/// questions of one ssh. It is closed as soon as that ssh is signed in or gone.
final class AskPassDoor: @unchecked Sendable {
    let path: String
    let token: String
    private let folder: String
    private let listener: Int32
    private let lock = NSLock()
    private var closed = false
    private let answer: @Sendable (String) -> String?

    /// `answer` is given ssh's question and gives the secret, or nil when there is nothing to say.
    init?(answer: @escaping @Sendable (String) -> String?) {
        self.answer = answer
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        token = bytes.map { String(format: "%02x", $0) }.joined()
        // A socket's path must be short; the system's own temporary folder is, and it is private to the user.
        var template = Array((NSTemporaryDirectory() as NSString).appendingPathComponent("db-XXXXXXXX").utf8CString)
        if template.count > 80 { template = Array("/tmp/db-XXXXXXXX".utf8CString) }
        guard let made = mkdtemp(&template) else { return nil }
        folder = String(cString: made)
        path = folder + "/ask"
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0, AskPass.bindUnix(listener, path), listen(listener, 4) == 0 else {
            if listener >= 0 { Darwin.close(listener) }
            rmdir(folder)
            return nil
        }
        chmod(path, 0o600)
        let thread = Thread { [self] in serve() }
        thread.name = "dotbucket.askpass"
        thread.start()
    }

    private func serve() {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 { break }
            lock.lock()
            let over = closed
            lock.unlock()
            if over {
                Darwin.close(fd)
                break
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var asked: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 4096)
            while asked.count < 16_384 {
                let count = read(fd, &buffer, buffer.count)
                if count <= 0 { break }
                asked.append(contentsOf: buffer[0..<count])
            }
            let lines = String(decoding: asked, as: UTF8.self).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            if lines.count == 2, lines[0] == token, let secret = answer(String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = AskPass.writeAll(fd, Array("+\(secret)".utf8))
            }
            Darwin.close(fd)
        }
        Darwin.close(listener)
    }

    func close() {
        lock.lock()
        let was = closed
        closed = true
        lock.unlock()
        guard !was else { return }
        // A knock on the door ends the wait for the next question; then the door is taken away.
        let knock = socket(AF_UNIX, SOCK_STREAM, 0)
        if knock >= 0 {
            _ = AskPass.connectUnix(knock, path)
            Darwin.close(knock)
        }
        unlink(path)
        rmdir(folder)
    }

    deinit { close() }
}
