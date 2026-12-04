import AppKit
import Security

/// "1.0.3" as numbers, so that 1.0.10 comes after 1.0.9 and a leading "v" does not matter.
struct AppVersion: Comparable, CustomStringConvertible {
    let parts: [Int]

    init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let pieces = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(pieces.count) else { return nil }
        var parts: [Int] = []
        for piece in pieces {
            guard !piece.isEmpty, piece.count <= 6, piece.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(piece) else { return nil }
            parts.append(number)
        }
        self.parts = parts
    }

    var description: String { parts.map(String.init).joined(separator: ".") }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        for index in 0..<max(a.parts.count, b.parts.count) {
            let x = index < a.parts.count ? a.parts[index] : 0, y = index < b.parts.count ? b.parts[index] : 0
            if x != y { return x < y }
        }
        return false
    }

    static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }

    /// The version of the copy that is running.
    static let running = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") ?? AppVersion("0")!
}

/// A published version, as GitHub describes it.
struct UpdateRelease: Equatable, Sendable {
    var version: String
    /// What is new: the release's text up to its Install heading, which only makes sense on the web page.
    var notes: String
    var page: URL
    /// The disk image.
    var image: URL
    var size: Int64?
}

enum UpdateError: LocalizedError, Equatable {
    case unreachable, busy, unreadable, download, tooBig, image, noApp, signature, notNewer(String)

    var errorDescription: String? {
        switch self {
        case .unreachable: return "GitHub could not be reached."
        case .busy: return "GitHub is not answering right now. Try again in a while."
        case .unreadable: return "GitHub's answer could not be read."
        case .download: return "The download did not finish."
        case .tooBig: return "The download is not the size GitHub said it would be."
        case .image: return "The disk image could not be opened."
        case .noApp: return "The disk image does not hold \(App.name)."
        case .signature: return "The download is not a copy of \(App.name) signed by its developer and checked by Apple, so it was not installed."
        case .notNewer(let version): return "The download is version \(version), which is not newer than this one."
        }
    }
}

/// Asking GitHub which version is the newest. One small request, with nothing about this Mac in it.
enum UpdateFeed {
    /// Debug: DOTBUCKET_UPDATE_FEED=<url or path> reads a release from there instead, and lets its disk image be a
    /// local file. What may be installed is decided by the signature either way.
    static let override: URL? = App.environment["DOTBUCKET_UPDATE_FEED"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : URL(string: $0) }

    static var source: URL { override ?? URL(string: "https://api.github.com/repos/\(App.repository)/releases/latest")! }

    static var releasesPage: URL { URL(string: "https://github.com/\(App.repository)/releases")! }

    /// The newest published version, or nil when nothing has been published.
    static func latest(from source: URL = UpdateFeed.source) async throws -> UpdateRelease? {
        if source.isFileURL {
            guard let data = try? Data(contentsOf: source) else { throw UpdateError.unreachable }
            guard let release = parse(data, localFiles: true) else { throw UpdateError.unreadable }
            return release
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: source)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("\(App.name)/\(AppVersion.running)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { throw UpdateError.unreachable }
        switch http.statusCode {
        case 200:
            guard let release = parse(data, localFiles: false) else { throw UpdateError.unreadable }
            return release
        // No release yet, or no such repository yet: either way there is nothing to offer.
        case 404: return nil
        case 403, 429: throw UpdateError.busy
        default: throw UpdateError.unreachable
        }
    }

    /// GitHub's description of one release. The version is its tag, the download its first `.dmg`, which has to
    /// come over HTTPS (a made-up feed may also name a file, or a server on this Mac).
    static func parse(_ data: Data, localFiles: Bool) -> UpdateRelease? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = object["tag_name"] as? String, let version = AppVersion(tag),
              object["draft"] as? Bool != true, object["prerelease"] as? Bool != true,
              let assets = object["assets"] as? [[String: Any]] else { return nil }
        for asset in assets {
            guard let name = asset["name"] as? String, name.lowercased().hasSuffix(".dmg"),
                  let link = asset["browser_download_url"] as? String, let image = URL(string: link),
                  image.scheme == "https" || (localFiles && (image.isFileURL || image.host == "127.0.0.1")) else { continue }
            let page = (object["html_url"] as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
            return UpdateRelease(version: version.description, notes: notes(object["body"] as? String ?? ""),
                                 page: page ?? releasesPage, image: image, size: (asset["size"] as? NSNumber)?.int64Value)
        }
        return nil
    }

    /// The release's text up to its Install or Checksum heading.
    static func notes(_ body: String) -> String {
        var kept: [String] = []
        for line in body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let heading = line.trimmingCharacters(in: .whitespaces)
            if heading.hasPrefix("#") {
                let title = heading.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces).lowercased()
                if title.hasPrefix("install") || title.hasPrefix("checksum") { break }
            }
            kept.append(line)
        }
        return String(kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines).prefix(6000))
    }
}

/// Fetching a new version and putting it where the running one is.
///
/// Nothing is trusted because of where it came from. The disk image is opened read-only, and the app inside is
/// installed only if macOS confirms three things about it: it is Dotbucket, it was signed with the developer's
/// Developer ID, and Apple has notarized it. Its version also has to be newer than the one running, so an old
/// release cannot be put back. The copy that was checked is the copy that is installed.
///
/// The rule names the developer's team outright and does not look at how the running copy is signed: a copy
/// built on the developer's own Mac, signed for development, is offered the same releases and held to the same
/// rule as any other.
enum UpdateInstaller {
    /// What a prepared update is: a checked copy waiting beside the app, or, where the app cannot replace
    /// itself, the checked disk image for the person to open.
    enum Prepared {
        case staged(URL, work: URL)
        case byHand(image: URL, why: String)
    }

    enum Step: Sendable { case downloading(Double), checking }

    /// The Developer ID team every release is signed by.
    static let team = "9RCV543M32"

    static let requirement = "anchor apple generic and identifier \"\(App.bundleID)\""
        + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        + " and certificate leaf[subject.OU] = \"\(team)\" and notarized"

    private static let largest: Int64 = 400 << 20

    /// Where a download is kept while it is checked: the temporary folder, or the scratch folder of a test run.
    static var workRoot: URL {
        App.scratchHome?.appendingPathComponent("Updates", isDirectory: true) ?? FileManager.default.temporaryDirectory
    }

    /// Downloads the release, checks it, and gets it ready to take the place of the app at `destination`.
    /// `rule` is what the app inside has to satisfy; only the checks pass one of their own, to try the steps
    /// after the check on a copy that Apple has never seen.
    static func prepare(_ release: UpdateRelease, destination: URL, running: AppVersion, rule: String = requirement, report: @escaping @Sendable (Step) -> Void) async throws -> Prepared {
        let fm = FileManager.default
        let work = workRoot.appendingPathComponent("\(App.name)-update-\(UUID().uuidString)", isDirectory: true)
        do { try fm.createDirectory(at: work, withIntermediateDirectories: true) } catch { throw UpdateError.download }
        var keep = false
        defer { if !keep { try? fm.removeItem(at: work) } }

        let image = work.appendingPathComponent("\(App.name)-\(release.version).dmg")
        if release.image.isFileURL {
            do { try fm.copyItem(at: release.image, to: image) } catch { throw UpdateError.download }
        } else {
            try await Download.run(release.image, to: image, expecting: release.size, progress: { report(.downloading($0)) })
        }
        let size = ((try? fm.attributesOfItem(atPath: image.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, size <= largest else { throw UpdateError.tooBig }
        if let expected = release.size, expected != size { throw UpdateError.tooBig }
        try Task.checkCancellation()
        report(.checking)

        let mount = work.appendingPathComponent("image", isDirectory: true)
        try? fm.createDirectory(at: mount, withIntermediateDirectories: true)
        guard run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path]) == 0 else { throw UpdateError.image }
        var mounted = true
        func unmount() {
            guard mounted else { return }
            mounted = false
            if run("/usr/bin/hdiutil", ["detach", mount.path]) != 0 { _ = run("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }
        }
        defer { unmount() }

        let inside = mount.appendingPathComponent("\(App.name).app")
        let values = try? inside.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true, values?.isSymbolicLink != true else { throw UpdateError.noApp }
        try verify(inside, newerThan: running, rule: rule)
        try Task.checkCancellation()

        if let why = whyNotInPlace(destination) {
            unmount()
            keep = true
            return .byHand(image: image, why: why)
        }
        // Beside the app, on its own volume, so that taking its place is a rename.
        guard let folder = stagingFolder(for: destination) else {
            unmount()
            keep = true
            return .byHand(image: image, why: "there is nowhere beside it to put the new copy")
        }
        let staged = folder.appendingPathComponent(destination.lastPathComponent)
        do {
            try fm.copyItem(at: inside, to: staged)
            // The copy is what will run, so the copy is what gets checked.
            try verify(staged, newerThan: running, rule: rule)
        } catch {
            try? fm.removeItem(at: folder)
            throw (error as? UpdateError) ?? UpdateError.image
        }
        return .staged(staged, work: folder)
    }

    /// A new folder on the volume of `destination` for the copy that will replace it. For an app inside a test
    /// run's scratch folder, the folder is made there too, so the run leaves nothing anywhere else.
    static func stagingFolder(for destination: URL) -> URL? {
        let fm = FileManager.default
        if let scratch = App.scratchHome?.resolvingSymlinksInPath().path, destination.resolvingSymlinksInPath().path.hasPrefix(scratch + "/") {
            let folder = workRoot.appendingPathComponent("\(App.name)-staged-\(UUID().uuidString)", isDirectory: true)
            return (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil ? folder : nil
        }
        return try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
    }

    /// Throws unless the app at `url` is Dotbucket, signed by its developer, notarized by Apple and newer than
    /// `running`. Returns its version.
    @discardableResult
    static func verify(_ url: URL, newerThan running: AppVersion, rule: String = requirement) throws -> AppVersion {
        guard satisfies(url, rule) else { throw UpdateError.signature }
        // The Info.plist is covered by the signature just checked.
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        guard let text = info?["CFBundleShortVersionString"] as? String, let version = AppVersion(text) else { throw UpdateError.signature }
        guard version > running else { throw UpdateError.notNewer(version.description) }
        return version
    }

    /// Whether macOS finds the code at `url` whole, every part of it, and signed as `rule` says.
    static func satisfies(_ url: URL, _ rule: String) -> Bool {
        var code: SecStaticCode?
        var wanted: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &wanted) == errSecSuccess, let wanted else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidityWithErrors(code, flags, wanted, nil) == errSecSuccess
    }

    /// Why the app at `destination` cannot be replaced where it is, or nil when it can.
    static func whyNotInPlace(_ destination: URL) -> String? {
        guard destination.pathExtension == "app" else { return "this copy is not an app in a folder" }
        if destination.path.contains("/AppTranslocation/") { return "macOS is running it from a temporary place" }
        let folder = destination.deletingLastPathComponent()
        if access(folder.path, W_OK) != 0 { return "it may not change the folder it is in" }
        if (try? folder.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true { return "it is on a disk that cannot be changed" }
        return nil
    }

    /// Puts the checked copy where the app is, in one step where the disk allows it, and removes the old one.
    static func swap(staged: URL, work: URL, destination: URL) throws {
        let fm = FileManager.default
        if renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) != 0 {
            let aside = work.appendingPathComponent("old-" + destination.lastPathComponent)
            try fm.moveItem(at: destination, to: aside)
            do {
                try fm.moveItem(at: staged, to: destination)
            } catch {
                try? fm.moveItem(at: aside, to: destination)
                throw error
            }
        }
        // What is left in the folder made for this is the old copy.
        try? fm.removeItem(at: work)
    }

    /// Starts the app at `url` once this process has gone, the way this one was started: the same arguments and
    /// the same DOTBUCKET_ switches, which is what keeps a test copy a test copy.
    static func relaunch(_ url: URL) {
        var arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; shift; exec /usr/bin/open \"$@\"", "sh", "\(ProcessInfo.processInfo.processIdentifier)", "-n", url.path]
        for (key, value) in App.environment where key.hasPrefix("DOTBUCKET_") {
            arguments += ["--env", "\(key)=\(value)"]
        }
        let own = Array(CommandLine.arguments.dropFirst())
        if !own.isEmpty { arguments += ["--args"] + own }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// One download to a file, reporting how far along it is.
private final class Download: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let expecting: Int64?
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private var saved = false

    private init(destination: URL, expecting: Int64?, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.expecting = expecting
        self.progress = progress
    }

    static func run(_ source: URL, to destination: URL, expecting: Int64?, progress: @escaping @Sendable (Double) -> Void) async throws {
        let download = Download(destination: destination, expecting: expecting, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 900
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: source)
        request.setValue("\(App.name)/\(AppVersion.running)", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                download.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (expecting ?? 0)
        if total > 0 { progress(min(1, Double(totalBytesWritten) / Double(total))) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { failure = UpdateError.download; return }
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            saved = true
        } catch {
            failure = UpdateError.download
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let continuation = self.continuation
        self.continuation = nil
        if let error {
            continuation?.resume(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : UpdateError.download)
        } else if let failure {
            continuation?.resume(throwing: failure)
        } else if saved {
            continuation?.resume()
        } else {
            continuation?.resume(throwing: UpdateError.download)
        }
    }
}
