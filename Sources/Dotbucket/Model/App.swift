import AppKit

/// Where the app keeps what it must remember, and what it is called.
enum App {
    static let name = "Dotbucket"
    static let bundleID = "com.ysr.dotbucket"
    /// Where releases are published.
    static let repository = "ysrdevs/dotbucket"

    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static let environment = ProcessInfo.processInfo.environment

    /// Debug: DOTBUCKET_HOME=<folder> keeps a run's connections, secrets and settings in that folder, away from the
    /// real ones, and keeps every window off screen. Every automated run sets it.
    static let scratchHome: URL? = environment["DOTBUCKET_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }

    /// The folder for connections and settings.
    static let home: URL = {
        let folder = scratchHome ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    /// Files fetched only to be looked at. Emptied when the app starts and when it quits.
    static let previews: URL = {
        let base = scratchHome ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(bundleID, isDirectory: true)
        return base.appendingPathComponent("Previews", isDirectory: true)
    }()

    /// True for a check or a picture: no Dock icon, windows off screen.
    static let isHeadless = scratchHome != nil

    /// Where a window goes when nobody is meant to see it.
    static let offScreen = CGPoint(x: -30_000, y: -30_000)
}

/// Settings as keys and values: the user's defaults, or a file in the scratch folder for a test run.
final class SettingsStore {
    private let defaults: UserDefaults?
    private let file: URL?
    private var values: [String: Any] = [:]

    init() {
        if let scratch = App.scratchHome {
            defaults = nil
            file = scratch.appendingPathComponent("settings.plist")
            if let data = try? Data(contentsOf: file!), let read = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                values = read
            }
        } else {
            defaults = .standard
            file = nil
        }
    }

    func object(_ key: String) -> Any? {
        defaults?.object(forKey: key) ?? values[key]
    }

    func set(_ value: Any?, for key: String) {
        if let defaults {
            defaults.set(value, forKey: key)
            return
        }
        values[key] = value
        if let file, let data = try? PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0) {
            try? data.write(to: file, options: .atomic)
        }
    }
}

extension Notification.Name {
    static let settingsChanged = Notification.Name("dotbucket.settingsChanged")
    static let connectionsChanged = Notification.Name("dotbucket.connectionsChanged")
    static let transfersChanged = Notification.Name("dotbucket.transfersChanged")
}

/// What the user has chosen.
final class Preferences {
    static let shared = Preferences()
    private let store = SettingsStore()

    var accent: Accent {
        get {
            if let forced = App.environment["DOTBUCKET_ACCENT"].flatMap(Accent.init(rawValue:)) { return forced }
            return (store.object("accent") as? String).flatMap(Accent.init(rawValue:)) ?? .blue
        }
        set { store.set(newValue.rawValue, for: "accent"); changed() }
    }

    /// Where downloads go. Nothing means: ask each time.
    var downloadFolder: String? {
        get { store.object("downloadFolder") as? String }
        set { store.set(newValue, for: "downloadFolder"); changed() }
    }

    /// The connection a new window opens with.
    var lastConnection: String? {
        get { store.object("lastConnection") as? String }
        set { store.set(newValue, for: "lastConnection") }
    }

    var sortColumn: String {
        get { store.object("sortColumn") as? String ?? "name" }
        set { store.set(newValue, for: "sortColumn") }
    }

    var sortAscending: Bool {
        get { store.object("sortAscending") as? Bool ?? true }
        set { store.set(newValue, for: "sortAscending") }
    }

    var showsDetails: Bool {
        get { store.object("showsDetails") as? Bool ?? false }
        set { store.set(newValue, for: "showsDetails") }
    }

    /// How long a share link lasts when nothing else is chosen, in seconds.
    var shareSeconds: Int {
        get { store.object("shareSeconds") as? Int ?? 86_400 }
        set { store.set(newValue, for: "shareSeconds") }
    }

    /// How many transfers run at once.
    var transfersAtOnce: Int {
        get { min(max(store.object("transfersAtOnce") as? Int ?? 3, 1), 8) }
        set { store.set(newValue, for: "transfersAtOnce"); changed() }
    }

    /// Long lines fold at the edge of the editor instead of running on.
    var wrapsLines: Bool {
        get { store.object("wrapsLines") as? Bool ?? false }
        set { store.set(newValue, for: "wrapsLines") }
    }

    /// Looks for a new version once a day.
    var checksForUpdates: Bool {
        get { store.object("checksForUpdates") as? Bool ?? true }
        set { store.set(newValue, for: "checksForUpdates") }
    }

    /// Things the app notes for itself: when it last looked for a new version, which one was skipped.
    func note(_ key: String) -> Any? { store.object(key) }
    func setNote(_ value: Any?, for key: String) { store.set(value, for: key) }

    private func changed() {
        NotificationCenter.default.post(name: .settingsChanged, object: nil)
    }
}
