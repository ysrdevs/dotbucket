import AppKit

/// Tries a connection the way the window would use it: the folder it opens at, or the list of buckets.
enum Probe {
    static func run(_ connection: Connection, secret: Secret) async -> (ok: Bool, words: String) {
        let client = S3Client(connection.config(secret))
        do {
            if let start = connection.startPath {
                _ = try await client.list(bucket: start.bucket, prefix: start.key, maxKeys: 1)
                return (true, "Connected.")
            }
            let buckets = try await client.listBuckets()
            return (true, buckets.count == 1 ? "Connected. 1 bucket." : "Connected. \(Words.number(buckets.count)) buckets.")
        } catch {
            if connection.startPath == nil, (error as? S3Error)?.isDenied == true {
                // The signature was accepted, so the keys are right; they are only not allowed to list buckets.
                return (false, "The keys work but can't list buckets. Fill in Open at.")
            }
            return (false, error.plainWords)
        }
    }
}

/// The form for a connection: the first thing a new user sees, and where a saved one is changed.
final class ConnectionEditor: Card {
    private(set) var connection: Connection
    private let isNew: Bool
    private let done: (Connection?) -> Void

    private let titleLabel = makeLabel(size: 15, weight: .semibold, color: Look.text)
    private let statusLabel = makeLabel(size: 12, color: Look.secondary)
    private let serviceButton = DotButton("", symbol: "chevron.up.chevron.down")
    private let addressingButton = DotButton("", symbol: "chevron.up.chevron.down")
    let nameInput = TextInput(placeholder: "Optional")
    let accessInput = TextInput(mono: true)
    let secretInput = TextInput(secure: true, mono: true)
    let regionInput = TextInput(mono: true)
    let serverInput = TextInput(mono: true)
    let startInput = TextInput(placeholder: "bucket/folder (optional)", mono: true)
    let tokenInput = TextInput(placeholder: "Optional", secure: true, mono: true)
    private let moreButton = DotButton("More", style: .plain)
    private let saveButton = DotButton("Save", style: .primary)
    private let testButton = DotButton("Test")
    private let cancelButton = DotButton("Cancel")
    private var labels: [String: NSTextField] = [:]
    private var showsMore = false
    private var testing: Task<Void, Never>?

    private var rows: [(key: String, title: String, view: NSView)] {
        var rows: [(String, String, NSView)] = [
            ("service", "Service", serviceButton),
            ("name", "Name", nameInput),
            ("access", "Access key", accessInput),
            ("secret", "Secret key", secretInput),
            ("region", "Region", regionInput),
        ]
        if connection.service.needsServer { rows.append(("server", "Server", serverInput)) }
        rows.append(("start", "Open at", startInput))
        if showsMore {
            rows.append(("addressing", "Addressing", addressingButton))
            rows.append(("token", "Session token", tokenInput))
        }
        return rows
    }

    /// `done` is given the saved connection, or nothing when the form was closed without saving.
    init(_ connection: Connection?, done: @escaping (Connection?) -> Void) {
        isNew = connection == nil
        self.connection = connection ?? Connection()
        self.done = done
        super.init(frame: .zero)
        titleLabel.stringValue = isNew ? "New Connection" : "Edit Connection"
        statusLabel.lineBreakMode = .byTruncatingTail
        for view in [titleLabel, statusLabel, serviceButton, addressingButton, nameInput, accessInput, secretInput, regionInput, serverInput, startInput, tokenInput, moreButton, saveButton, testButton, cancelButton] as [NSView] {
            addSubview(view)
        }
        for (key, title) in [("service", "Service"), ("name", "Name"), ("access", "Access key"), ("secret", "Secret key"), ("region", "Region"), ("server", "Server"), ("start", "Open at"), ("addressing", "Addressing"), ("token", "Session token")] {
            let label = makeLabel(title, size: 12.5, color: Look.secondary)
            labels[key] = label
            addSubview(label)
        }
        if !isNew { secretInput.placeholder = "Unchanged" }
        showsMore = self.connection.addressing != .auto
        fill()
        for input in [nameInput, accessInput, secretInput, regionInput, serverInput, startInput, tokenInput] {
            input.onCommit = { [weak self] in self?.confirm() }
            input.onCancel = { [weak self] in self?.cancel() }
            input.onChange = { [weak self] _ in self?.say("") }
        }
        serviceButton.action = { [weak self] in self?.pickService() }
        addressingButton.action = { [weak self] in self?.pickAddressing() }
        moreButton.action = { [weak self] in
            guard let self else { return }
            self.showsMore.toggle()
            self.arrange()
        }
        saveButton.action = { [weak self] in self?.confirm() }
        testButton.action = { [weak self] in self?.test() }
        cancelButton.action = { [weak self] in self?.cancel() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var cardSize: CGSize { CGSize(width: 500, height: 62 + CGFloat(rows.count) * 38 + 30 + 62) }
    override var firstField: NSView? { isNew ? accessInput.field : nameInput.field }

    private func fill() {
        serviceButton.title = connection.service.title
        addressingButton.title = connection.addressing.title
        nameInput.stringValue = connection.name
        accessInput.stringValue = connection.accessKey
        regionInput.stringValue = connection.region
        serverInput.stringValue = connection.server
        serverInput.placeholder = connection.service.serverHint
        startInput.stringValue = connection.start
        moreButton.title = showsMore ? "Less" : "More"
    }

    private func arrange() {
        moreButton.title = showsMore ? "Less" : "More"
        needsLayout = true
        host?.needsLayout = true
    }

    override func layout() {
        super.layout()
        titleLabel.frame = CGRect(x: 22, y: 22, width: bounds.width - 44, height: 20)
        let shown = rows
        let keys = Set(shown.map(\.key))
        for (key, label) in labels { label.isHidden = !keys.contains(key) }
        for view in [serverInput, addressingButton, tokenInput] as [NSView] { view.isHidden = true }
        var y: CGFloat = 62
        for row in shown {
            row.view.isHidden = false
            labels[row.key]?.frame = CGRect(x: 22, y: y + 6, width: 104, height: 17)
            if let button = row.view as? DotButton {
                button.frame = CGRect(x: 130, y: y, width: max(button.fittingWidth, 150), height: 30)
            } else {
                row.view.frame = CGRect(x: 130, y: y, width: bounds.width - 152, height: 30)
            }
            y += 38
        }
        moreButton.frame = CGRect(x: 122, y: y - 2, width: moreButton.fittingWidth, height: 26)
        statusLabel.frame = CGRect(x: 22, y: bounds.height - 43, width: bounds.width - 300, height: 16)
        place(buttons: [saveButton, testButton, cancelButton], y: bounds.height - 48)
    }

    // MARK: Choices

    private func pickService() {
        let menu = NSMenu()
        for service in Service.allCases {
            let item = ActionItem(service.title) { [weak self] in self?.choose(service) }
            item.state = service == connection.service ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: serviceButton.bounds.height + 4), in: serviceButton)
    }

    private func pickAddressing() {
        let menu = NSMenu()
        for addressing in Addressing.allCases {
            let item = ActionItem(addressing.title) { [weak self] in self?.choose(addressing) }
            item.state = addressing == connection.addressing ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: addressingButton.bounds.height + 4), in: addressingButton)
    }

    /// Changing the service fills in what that service usually wants, where the user has not typed their own.
    func choose(_ service: Service) {
        read()
        let old = connection.service
        if connection.region.isEmpty || connection.region == old.region { connection.region = service.region }
        if connection.server.isEmpty || connection.server == old.server { connection.server = service.server }
        if !service.needsServer { connection.server = "" }
        connection.service = service
        fill()
        say("")
        arrange()
    }

    func choose(_ addressing: Addressing) {
        read()
        connection.addressing = addressing
        fill()
    }

    // MARK: Reading and saving

    private func read() {
        connection.name = nameInput.stringValue
        connection.accessKey = accessInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        connection.region = regionInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        connection.server = connection.service.needsServer ? serverInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        connection.start = startInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The secret as typed; when nothing was typed, the one already kept.
    private func secret() -> (secret: Secret?, typed: Bool) {
        let key = secretInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = tokenInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty && token.isEmpty && !isNew {
            return (ConnectionStore.shared.secrets.secret(for: connection.id), false)
        }
        if key.isEmpty, !isNew, var kept = ConnectionStore.shared.secrets.secret(for: connection.id) {
            kept.sessionToken = token
            return (kept, true)
        }
        return (Secret(secretKey: key, sessionToken: token.isEmpty ? nil : token), true)
    }

    private func say(_ words: String, bad: Bool = false, good: Bool = false) {
        statusLabel.stringValue = words
        statusLabel.textColor = bad ? Look.red.ns() : (good ? Look.green.ns() : Look.secondary.ns())
    }

    var statusWords: String { statusLabel.stringValue }

    /// What is wrong with the form as it stands.
    private func problem(_ secret: Secret?) -> String? {
        if let problem = connection.problem(secret: secret?.secretKey ?? "") { return problem }
        return nil
    }

    func test() {
        read()
        let (secret, _) = secret()
        if let problem = problem(secret) {
            say(problem, bad: true)
            return
        }
        guard let secret else { return }
        say("Connecting…")
        testButton.isEnabled = false
        let connection = connection
        testing?.cancel()
        testing = Task { [weak self] in
            let result = await Probe.run(connection, secret: secret)
            guard let self, !Task.isCancelled else { return }
            self.testButton.isEnabled = true
            self.say(result.words, bad: !result.ok, good: result.ok)
        }
    }

    /// For the checks: waits for a test that is running.
    func tested() async { await testing?.value }

    override func confirm() {
        read()
        let (secret, typed) = secret()
        if let problem = problem(secret) {
            say(problem, bad: true)
            return
        }
        do {
            try ConnectionStore.shared.save(connection, secret: typed ? secret : nil)
        } catch {
            say("The Keychain refused the secret key.", bad: true)
            return
        }
        testing?.cancel()
        let saved = ConnectionStore.shared.connection(connection.id)
        close()
        done(saved)
    }

    override func cancel() {
        testing?.cancel()
        close()
        done(nil)
    }
}
