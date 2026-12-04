import AppKit

/// Checks of the viewer and the editor: what a file is taken for, the colours of code, texts in other
/// alphabets and line endings, and opening, changing and saving files through a window with nothing on screen.
@MainActor
enum ViewerSelfTest {
    private static let check = SelfTest.check

    @discardableResult
    private static func wait(_ seconds: Double = 15, until done: () -> Bool) async -> Bool {
        await TransferSelfTest.wait(seconds, until: done)
    }

    static func run() async {
        kinds()
        colours()
        texts()
        await window()
    }

    private static func kinds() {
        let expected: [(String, ViewKind)] = [
            ("notes.txt", .text), ("main.swift", .text), ("app.ts", .text), ("Dockerfile", .text), ("Makefile", .text),
            (".gitignore", .text), ("config.yaml", .text), ("data.json", .text), ("page.HTML", .text), ("style.css", .text),
            ("photo.jpg", .image), ("shot.PNG", .image), ("anim.gif", .image), ("logo.svg", .image), ("scan.heic", .image),
            ("brief.pdf", .pdf), ("film.mov", .media), ("clip.mp4", .media), ("song.mp3", .media), ("take.wav", .media),
            ("backup.zip", .other), ("disk.dmg", .other), ("mystery", .other), ("thing.xyz123", .other),
        ]
        for (name, kind) in expected {
            check(Viewing.kind(of: name) == kind, "kinds: \(name) is \(kind)")
        }
    }

    private static func tokens(_ text: String, _ name: String) -> [(String, Token)] {
        guard let language = Syntax.language(for: name) else { return [] }
        return Syntax.tokens(text, language).map { ((text as NSString).substring(with: $0.range), $0.token) }
    }

    private static func has(_ found: [(String, Token)], _ words: String, _ token: Token) -> Bool {
        found.contains { $0.0 == words && $0.1 == token }
    }

    private static func colours() {
        let swift = tokens("let count = 42 // how many\nfunc greet(name: String) -> String { return \"hi \\\"you\\\"\" }\n/* a\n note */ var x = 0x1F", "a.swift")
        check(has(swift, "let", .keyword) && has(swift, "func", .keyword) && has(swift, "return", .keyword) && has(swift, "var", .keyword), "colours: Swift's words are found")
        check(has(swift, "42", .number) && has(swift, "0x1F", .number), "colours: numbers, in tens and in sixteens")
        check(has(swift, "// how many", .comment) && has(swift, "/* a\n note */", .comment), "colours: a comment to the line's end and one over lines")
        check(has(swift, "\"hi \\\"you\\\"\"", .string), "colours: a string with quotes inside it is one string")
        check(has(swift, "greet", .call), "colours: a name followed by a bracket is a call")
        check(!has(swift, "count", .keyword) && !swift.contains { $0.0 == "String" && $0.1 == .string }, "colours: plain names are left plain")

        let python = tokens("# top\ndef run(x):\n    \"\"\"Doc\nstring.\"\"\"\n    return None if x else 'no'\n", "tool.py")
        check(has(python, "# top", .comment) && has(python, "def", .keyword) && has(python, "None", .keyword), "colours: Python's comment and words")
        check(has(python, "\"\"\"Doc\nstring.\"\"\"", .string) && has(python, "'no'", .string), "colours: Python's long string and its short one")

        let json = tokens("{ \"name\": \"Dusk\", \"on\": true, \"n\": -4.5e3, \"none\": null }", "p.json")
        check(has(json, "\"name\"", .key) && has(json, "\"Dusk\"", .string), "colours: in JSON a name is told from a value")
        check(has(json, "true", .keyword) && has(json, "null", .keyword) && has(json, "4.5e3", .number), "colours: JSON's true, null and numbers")

        let yaml = tokens("# settings\nname: site\nport: 8080\nlist:\n  - \"a b\"\n", "c.yml")
        check(has(yaml, "# settings", .comment) && has(yaml, "name", .key) && has(yaml, "8080", .number) && has(yaml, "\"a b\"", .string), "colours: YAML's names, numbers and strings")

        let html = tokens("<!-- top -->\n<a href=\"x.html\" class='k'>go</a>", "i.html")
        check(has(html, "<!-- top -->", .comment) && has(html, "<a", .tag) && has(html, "</a", .tag) && has(html, "href", .key) && has(html, "\"x.html\"", .string), "colours: HTML's tags, their settings and a comment")

        let css = tokens("/* c */\n.box { color: #ff0000; margin: 4px }", "s.css")
        check(has(css, "/* c */", .comment) && has(css, "color", .key), "colours: CSS's comment and property names")

        let markdown = tokens("# Title\n\nSome `code` here.\n\n- item\n", "r.md")
        check(has(markdown, "# Title", .heading) && has(markdown, "`code`", .string), "colours: Markdown's heading and code")

        let shell = tokens("#!/bin/sh\nif [ -f \"$1\" ]; then echo 'yes'; fi", "run.sh")
        check(has(shell, "#!/bin/sh", .comment) && has(shell, "if", .keyword) && has(shell, "'yes'", .string), "colours: a shell script")

        check(Syntax.language(for: "notes.txt") == nil && Syntax.language(for: "Dockerfile") != nil && Syntax.language(for: "main.RS") != nil, "colours: plain text has none, a Dockerfile and a capital ending are known")
        check(Syntax.tokens("", Syntax.language(for: "a.swift")!).isEmpty, "colours: an empty text has nothing to colour")
        let open = tokens("let s = \"never closed\nlet t = 1 /* nor this", "a.swift")
        check(has(open, "\"never closed", .string) && has(open, "/* nor this", .comment), "colours: a string or comment never closed ends where it must")
        // A big file is coloured in a blink.
        let big = String(repeating: "func f(a: Int) -> Int { return a + 1 } // note \"x\"\n", count: 8000)
        let started = Date()
        let count = Syntax.tokens(big, Syntax.language(for: "a.swift")!).count
        let took = Date().timeIntervalSince(started)
        check(count == 8000 * 5 && took < 0.5, "colours: \(big.utf16.count / 1000) KB is coloured in \(Int(took * 1000)) ms (\(count) pieces)")
    }

    private static func texts() {
        let plain = TextFile.read(Data("one\ntwo\n".utf8))
        check(plain?.text == "one\ntwo\n" && plain?.encoding == .utf8 && plain?.marked == false && plain?.crlf == false, "texts: plain UTF-8 is read as it is")
        check(plain?.data(for: "one\ntwo\nthree\n") == Data("one\ntwo\nthree\n".utf8), "texts: and written as it is")

        let windows = Data("a\r\nb\r\n".utf8)
        let lines = TextFile.read(windows)
        check(lines?.text == "a\nb\n" && lines?.crlf == true, "texts: Windows line endings are read as plain ones")
        check(lines?.data(for: "a\nb\nc\n") == Data("a\r\nb\r\nc\r\n".utf8), "texts: and written back as they were")

        let marked = Data([0xEF, 0xBB, 0xBF]) + Data("héllo".utf8)
        let bom = TextFile.read(marked)
        check(bom?.text == "héllo" && bom?.marked == true && bom?.data(for: "héllo") == marked, "texts: a byte order mark is kept and never shown")

        var wide = Data([0xFF, 0xFE])
        wide.append("wide ✓".data(using: .utf16LittleEndian)!)
        let sixteen = TextFile.read(wide)
        check(sixteen?.text == "wide ✓" && sixteen?.encodingWords == "UTF-16" && sixteen?.data(for: "wide ✓") == wide, "texts: UTF-16 with its mark goes round whole")

        let old = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])
        let latin = TextFile.read(old)
        check(latin?.text == "café\n" && latin?.encoding == .windowsCP1252 && latin?.data(for: "café\n") == old, "texts: old one-byte text is read and written in its own alphabet")
        check(latin?.data(for: "café ✓\n") == nil, "texts: which can't hold a letter it doesn't have, and says so")

        check(TextFile.read(Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02])) == nil, "texts: a file with zero bytes is not text")
        check(TextFile.read(Data((0..<400).map { UInt8(truncatingIfNeeded: $0 &* 37 | 0x80) } + [1, 2, 3, 4, 5, 6, 7, 8, 14, 15, 16, 17, 18])) == nil, "texts: nor is one full of bytes no letter uses")
        check(TextFile.read(Data())?.text == "", "texts: an empty file is an empty text")
    }

    private static func window() async {
        let server = FakeS3()
        do { try server.start() } catch {
            check(false, "the fake server starts")
            return
        }
        defer { server.stop() }
        let bucket = "docs"
        let script = "#!/bin/sh\necho one\n"
        server.put(bucket, "site/deploy.sh", Data(script.utf8), type: "text/x-shellscript", storageClass: "STANDARD_IA", metadata: ["owner": "mina"], headers: ["cache-control": "max-age=60"])
        server.put(bucket, "site/index.html", Data("<h1>Hi</h1>\r\n<p>there</p>\r\n".utf8), type: "text/html")
        server.put(bucket, "site/notes.txt", Data([0x63, 0x61, 0x66, 0xE9, 0x0A]), type: "text/plain")
        server.put(bucket, "site/picture.png", Demo.banner() ?? Data(), type: "image/png")
        server.put(bucket, "site/blob.bin", SelfTest.bytes(4096), type: "application/octet-stream")
        server.put(bucket, "site/readme", Data("No ending, still text.\n".utf8))
        server.put(bucket, "site/huge.log", Data(), type: "text/plain", saidSize: 9 << 20)
        server.put(bucket, "site/logo.svg", Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"20\"><rect width=\"40\" height=\"20\" fill=\"#f80\"/></svg>".utf8), type: "image/svg+xml")

        var connection = Demo.connection(server, name: "Docs", start: bucket)
        connection.id = "viewer-check"
        try? ConnectionStore.shared.save(connection, secret: Secret(secretKey: server.secretKey, sessionToken: nil))
        let browser = BrowserWindowController()
        browser.show()
        browser.open(ConnectionStore.shared.connection(connection.id)!)
        browser.model.go(to: Location(bucket: bucket, prefix: "site/"))
        await browser.model.settled()
        try? await Task.sleep(nanoseconds: 30_000_000)

        func entry(_ name: String) -> Entry { browser.model.shown.first { $0.name == name } ?? Entry(kind: .object, key: "site/" + name) }
        func open(_ name: String) async -> ViewerCard? {
            browser.overlay.dismiss()
            browser.open(entry(name))
            let viewer = browser.viewer
            await viewer?.settled()
            return viewer
        }
        func type(_ viewer: ViewerCard, _ words: String, at location: Int = 0) {
            // As a person would: the caret is put there, then the words are typed.
            viewer.code.text.setSelectedRange(NSRange(location: location, length: 0))
            viewer.code.text.insertText(words, replacementRange: viewer.code.text.selectedRange())
        }
        func stored(_ name: String) -> String { String(decoding: server.object(bucket, "site/" + name)?.data ?? Data(), as: UTF8.self) }

        // Opening
        guard let viewer = await open("deploy.sh") else { return check(false, "opening: a double click on a file opens the viewer") }
        check(viewer.showing == .text && viewer.code.string == script, "opening: a script opens as text, whole")
        check(viewer.facts == "Line 1, Column 1 · 3 lines · Shell · UTF-8", "opening: the line below says where the caret is and what the file is (\(viewer.facts))")
        check(!viewer.isDirty && !viewer.canSave, "opening: nothing to save yet")
        check(!viewer.code.coloured.isEmpty, "opening: the code is coloured")
        check(browser.window?.firstResponder === viewer.code.text, "opening: the keyboard is in the text")
        let frame = viewer.frame, room = browser.overlay.bounds
        check(frame.width > room.width - 80 && frame.height > room.height - 80 && room.contains(frame), "opening: the viewer takes nearly the whole window")

        // Changing and saving
        type(viewer, "echo two\n", at: (script as NSString).length)
        check(viewer.isDirty && viewer.canSave, "editing: typing makes the file one to save")
        check(viewer.facts.hasPrefix("Line 4, Column 1 · 4 lines"), "editing: the caret and the count of lines follow (\(viewer.facts))")
        browser.saveViewer()
        await viewer.settled()
        let saved = server.object(bucket, "site/deploy.sh")
        check(stored("deploy.sh") == script + "echo two\n", "saving: the server has the new text")
        check(saved?.contentType == "text/x-shellscript" && saved?.metadata["owner"] == "mina" && saved?.headers["cache-control"] == "max-age=60" && saved?.storageClass == "STANDARD_IA", "saving: the type, labels, caching and class are the old file's (\(saved?.contentType ?? "") \(saved?.storageClass ?? ""))")
        check(!viewer.isDirty && viewer.status == "Saved.", "saving: nothing left to save, and it says so")
        check(entry("deploy.sh").size == Int64((script + "echo two\n").utf8.count) && entry("deploy.sh").etag == saved?.etag, "saving: the list behind shows the new size")
        check(viewer.entry.size == entry("deploy.sh").size, "saving: so does the viewer's heading")

        // A second save right after: the viewer knows the file as it now is.
        type(viewer, "# again\n", at: 0)
        viewer.save()
        await viewer.settled()
        check(viewer.questionWords == nil && stored("deploy.sh").hasPrefix("# again\n"), "saving: a second save goes through without a question")

        // Changed on the server meanwhile
        server.put(bucket, "site/deploy.sh", Data("someone else\n".utf8), type: "text/x-shellscript")
        type(viewer, "# mine\n", at: 0)
        viewer.save()
        await viewer.settled()
        check(viewer.questionWords == "This file changed on the server after you opened it." && stored("deploy.sh") == "someone else\n", "conflict: a file changed by someone else is not written over without asking")
        viewer.answer("Cancel")
        check(viewer.questionWords == nil && viewer.isDirty && stored("deploy.sh") == "someone else\n", "conflict: Cancel leaves both as they are")
        viewer.save()
        await viewer.settled()
        viewer.answer("Replace")
        await viewer.settled()
        check(stored("deploy.sh").hasPrefix("# mine\n# again\n") && !viewer.isDirty && viewer.questionWords == nil, "conflict: Replace writes mine")

        // Gone from the server meanwhile
        server.remove(bucket, "site/deploy.sh")
        type(viewer, "# back\n", at: 0)
        viewer.save()
        await viewer.settled()
        check(viewer.questionWords != nil && server.object(bucket, "site/deploy.sh") == nil, "conflict: a file deleted meanwhile is asked about too")
        viewer.answer("Replace")
        await viewer.settled()
        check(stored("deploy.sh").hasPrefix("# back\n"), "conflict: and Replace puts it back")

        // Closing with changes
        type(viewer, "# unsaved\n", at: 0)
        viewer.cancel()
        check(viewer.questionWords == "“deploy.sh” has changes that aren't saved." && browser.viewer === viewer, "closing: unsaved changes are asked about")
        viewer.answer("Cancel")
        check(viewer.questionWords == nil && browser.viewer === viewer && viewer.isDirty, "closing: Cancel stays in the file")
        viewer.cancel()
        viewer.answer("Don't Save")
        check(browser.viewer == nil && !stored("deploy.sh").hasPrefix("# unsaved"), "closing: Don't Save closes and the server keeps its text")
        check(browser.window?.firstResponder === browser.files.table, "closing: the keyboard goes back to the list")

        if let again = await open("deploy.sh") {
            type(again, "# kept\n", at: 0)
            again.cancel()
            again.answer("Save")
            await again.settled()
            check(browser.viewer == nil && stored("deploy.sh").hasPrefix("# kept\n"), "closing: Save saves, then closes")
        }

        // The window itself, and the menu
        if let held = await open("deploy.sh") {
            type(held, "x", at: 0)
            check(browser.windowShouldClose(browser.window!) == false && held.questionWords != nil, "window: closing the window with unsaved text asks first")
            held.answer("Cancel")
            let save = NSMenuItem(title: "Save", action: #selector(BrowserWindowController.saveViewer), keyEquivalent: "s")
            let find = NSMenuItem(title: "Filter", action: #selector(BrowserWindowController.focusFilter), keyEquivalent: "f")
            let delete = NSMenuItem(title: "Delete…", action: #selector(BrowserWindowController.deleteSelected), keyEquivalent: "")
            check(browser.validateMenuItem(save) && browser.validateMenuItem(find) && find.title == "Find…" && !browser.validateMenuItem(delete), "menu: with a text open there is Save and Find, and nothing that acts on the list")
            held.answer("x")
            held.cancel()
            held.answer("Don't Save")
            check(!browser.validateMenuItem(save) && browser.validateMenuItem(find) && find.title == "Filter", "menu: with it closed, Find is Filter again and Save is off")
        }

        // Line endings and alphabets survive a save
        if let page = await open("index.html") {
            check(page.code.string == "<h1>Hi</h1>\n<p>there</p>\n" && page.facts.hasSuffix("HTML · UTF-8 · CRLF"), "texts: a Windows file shows plain lines and says what it is (\(page.facts))")
            type(page, "<!-- top -->\n", at: 0)
            page.save()
            await page.settled()
            check(stored("index.html") == "<!-- top -->\r\n<h1>Hi</h1>\r\n<p>there</p>\r\n", "texts: and is saved with the line endings it had")
        }
        if let notes = await open("notes.txt") {
            check(notes.code.string == "café\n" && notes.facts.hasSuffix("Plain text · Windows-1252"), "texts: an old one-byte file opens readable (\(notes.facts))")
            type(notes, "thé\n", at: 0)
            notes.save()
            await notes.settled()
            check(server.object(bucket, "site/notes.txt")?.data == Data([0x74, 0x68, 0xE9, 0x0A, 0x63, 0x61, 0x66, 0xE9, 0x0A]), "texts: and is saved in its own alphabet")
            type(notes, "✓", at: 0)
            notes.save()
            await notes.settled()
            check(notes.status.contains("can't hold") && notes.isDirty, "texts: a letter it can't hold is refused in words, and the text stays")
            notes.cancel()
            notes.answer("Don't Save")
        }

        // Other kinds
        if let picture = await open("picture.png") {
            check(picture.showing == .image && picture.facts == "1,600 × 900" && !picture.canSave, "kinds: a picture is shown, with its size in pixels (\(picture.facts))")
        }
        if let blob = await open("blob.bin") {
            check(blob.showing == .message && blob.messageWords.title == "No preview", "kinds: bytes that are no text and no picture say so")
        }
        if let bare = await open("readme") {
            check(bare.showing == .text && bare.code.string == "No ending, still text.\n", "kinds: a file with no ending that reads as text opens as text")
        }
        let before = server.requests.count
        if let huge = await open("huge.log") {
            check(huge.showing == .message && huge.messageWords.title == "Too big to edit here" && server.requests.count == before, "kinds: a text too big for the editor is not even fetched")
        }
        if let drawing = await open("logo.svg") {
            check(drawing.showing == .image, "kinds: a drawing written as text is shown as the drawing")
        }

        // From one file to the next
        if let first = await open("blob.bin") {
            let order = browser.model.shown.filter { $0.kind == .object }.map(\.name)
            first.showNext()
            await first.settled()
            check(first.entry.name == order[1] && browser.files.selected.map(\.name) == [order[1]], "moving: the next file opens, and the list behind follows (\(first.entry.name))")
            first.showPrevious()
            await first.settled()
            check(first.entry.name == order[0], "moving: and back")
            first.showPrevious()
            check(first.entry.name == order[0], "moving: there is nothing before the first")
        }
        if let text = await open("deploy.sh") {
            type(text, "# stay\n", at: 0)
            text.showNext()
            check(text.entry.name == "deploy.sh" && text.questionWords != nil, "moving: unsaved text is asked about before the next file opens")
            text.answer("Don't Save")
            await text.settled()
            check(text.entry.name != "deploy.sh" && !text.isDirty, "moving: then it moves on")
        }

        // A failure is said, and can be tried again
        server.with { $0.faults = [FakeS3.Fault(method: nil, contains: "readme", status: 403, code: "AccessDenied", times: 20)] }
        if let failing = await open("readme") {
            check(failing.showing == .message && failing.messageWords.title == "Couldn't open", "failing: a file that can't be fetched says so (\(failing.messageWords.text))")
            server.with { $0.faults = [] }
            failing.load()
            await failing.settled()
            check(failing.showing == .text, "failing: and opens on a second try")
        }
        browser.overlay.dismiss()
        browser.window?.close()
    }
}
