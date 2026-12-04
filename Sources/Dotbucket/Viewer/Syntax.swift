import AppKit

/// What a run of characters in a file is, so it can be given a colour.
enum Token: Equatable {
    case comment, string, number, keyword, key, tag, call, heading

    var color: RGB {
        switch self {
        case .comment: return RGB(0x6F7378)
        case .string: return RGB(0x8FD98A)
        case .number: return RGB(0xFFB86B)
        case .keyword: return RGB(0xC59BFF)
        case .key: return RGB(0x7CC7FF)
        case .tag: return RGB(0xFF8A8A)
        case .call: return RGB(0xE8D28A)
        case .heading: return RGB(0xFFFFFF)
        }
    }
}

/// How one kind of file is written: enough to tell its comments, strings, numbers and reserved words apart.
/// Not a parser; a file is coloured the way a careful reader would mark it with a few pens.
struct Language {
    enum Shape { case code, json, pairs, markup, style, markdown }

    var name: String
    var shape = Shape.code
    var lineComments: [String] = []
    var blockComments: [(open: String, close: String)] = []
    /// Marks that open and close a string on one line.
    var quotes: [String] = ["\"", "'"]
    /// Marks that open and close a string that may run over many lines.
    var longQuotes: [String] = []
    var keywords: Set<String> = []
    /// Reserved words are the same in capitals and small letters.
    var caseless = false
}

enum Syntax {
    private static let cLike: Set<String> = [
        "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue", "return", "goto", "try", "catch", "finally", "throw", "throws",
        "class", "struct", "enum", "interface", "extends", "implements", "new", "delete", "this", "super", "static", "const", "final", "void", "public",
        "private", "protected", "abstract", "virtual", "override", "import", "export", "from", "package", "namespace", "using", "typedef", "sizeof",
        "true", "false", "null", "nil", "undefined", "var", "let", "function", "func", "fn", "def", "async", "await", "yield", "in", "of", "is", "as",
        "typeof", "instanceof", "int", "long", "short", "char", "float", "double", "bool", "boolean", "string", "unsigned", "signed", "auto", "extern",
        "inline", "volatile", "register", "union", "template", "typename", "operator", "friend", "mutable", "explicit", "constexpr", "nullptr",
        "guard", "defer", "protocol", "extension", "init", "deinit", "self", "Self", "where", "associatedtype", "typealias", "inout", "lazy", "weak",
        "unowned", "mutating", "indirect", "some", "any", "actor", "nonisolated", "fileprivate", "internal", "open", "convenience", "required",
        "type", "impl", "trait", "pub", "mut", "ref", "match", "loop", "move", "crate", "mod", "use", "dyn", "unsafe", "go", "chan", "select", "map",
        "range", "fallthrough", "val", "when", "object", "companion", "data", "sealed", "suspend", "fun", "readonly", "declare", "abstract", "get", "set",
        "echo", "print", "global", "foreach", "endif", "endfor", "endwhile", "elseif", "isset", "unset", "array", "list", "use", "with", "debugger",
    ]
    private static let scripting: Set<String> = [
        "if", "elif", "else", "for", "while", "do", "done", "then", "fi", "case", "esac", "in", "function", "return", "break", "continue", "def", "class",
        "import", "from", "as", "try", "except", "finally", "raise", "with", "lambda", "yield", "pass", "global", "nonlocal", "assert", "del", "and", "or",
        "not", "is", "None", "True", "False", "async", "await", "print", "self", "end", "begin", "rescue", "ensure", "module", "require", "unless",
        "until", "next", "redo", "retry", "nil", "true", "false", "puts", "local", "export", "echo", "exit", "source", "alias", "unset", "readonly",
        "shift", "eval", "exec", "set", "trap", "select", "elsif", "my", "our", "sub", "use", "package", "foreach", "last", "repeat", "library",
        "FROM", "RUN", "CMD", "COPY", "ADD", "ENV", "ARG", "EXPOSE", "ENTRYPOINT", "WORKDIR", "USER", "VOLUME", "LABEL", "HEALTHCHECK", "SHELL", "ONBUILD",
    ]
    private static let sql: Set<String> = [
        "select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete", "create", "table", "index", "view", "drop",
        "alter", "add", "column", "primary", "key", "foreign", "references", "unique", "null", "default", "join", "inner", "left", "right", "outer", "full",
        "on", "as", "group", "by", "order", "having", "limit", "offset", "union", "all", "distinct", "case", "when", "then", "else", "end", "in", "is",
        "like", "between", "exists", "begin", "commit", "rollback", "transaction", "grant", "revoke", "with", "returning", "if", "asc", "desc", "true",
        "false", "integer", "int", "bigint", "text", "varchar", "boolean", "timestamp", "date", "numeric", "serial", "constraint", "cascade", "using",
    ]

    private static let c = Language(name: "Code", lineComments: ["//"], blockComments: [("/*", "*/")], longQuotes: ["`"], keywords: cLike)
    private static let script = Language(name: "Script", lineComments: ["#"], longQuotes: ["\"\"\"", "'''"], keywords: scripting)

    private static func named(_ base: Language, _ name: String) -> Language {
        var language = base
        language.name = name
        return language
    }

    private static let byExtension: [String: Language] = {
        var all: [String: Language] = [:]
        func add(_ language: Language, _ extensions: String...) { for one in extensions { all[one] = language } }
        add(named(c, "JavaScript"), "js", "mjs", "cjs", "jsx")
        add(named(c, "TypeScript"), "ts", "tsx", "mts")
        add(Language(name: "Swift", lineComments: ["//"], blockComments: [("/*", "*/")], quotes: ["\""], longQuotes: ["\"\"\""], keywords: cLike), "swift")
        add(named(c, "C"), "c", "h")
        add(named(c, "C++"), "cpp", "cc", "cxx", "hpp", "hh", "mm", "m")
        add(named(c, "C#"), "cs")
        add(named(c, "Java"), "java")
        add(named(c, "Kotlin"), "kt", "kts")
        add(named(c, "Go"), "go")
        add(Language(name: "Rust", lineComments: ["//"], blockComments: [("/*", "*/")], quotes: ["\""], keywords: cLike), "rs")
        add(named(c, "PHP"), "php")
        add(named(c, "Dart"), "dart")
        add(named(c, "Scala"), "scala")
        add(named(c, "Groovy"), "groovy", "gradle")
        add(named(c, "Protocol Buffers"), "proto")
        add(named(script, "Python"), "py", "pyw")
        add(named(script, "Ruby"), "rb", "rake", "gemspec")
        add(named(script, "Shell"), "sh", "bash", "zsh", "fish", "command")
        add(named(script, "Perl"), "pl", "pm")
        add(named(script, "R"), "r")
        add(named(script, "Dockerfile"), "dockerfile")
        add(named(script, "Makefile"), "makefile", "mk")
        add(Language(name: "Lua", lineComments: ["--"], blockComments: [("--[[", "]]")], keywords: ["and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while"]), "lua")
        add(Language(name: "SQL", lineComments: ["--"], blockComments: [("/*", "*/")], keywords: sql, caseless: true), "sql")
        add(Language(name: "JSON", shape: .json, lineComments: ["//"], blockComments: [("/*", "*/")], quotes: ["\""], keywords: ["true", "false", "null"]), "json", "jsonc", "json5", "geojson", "webmanifest", "map", "ipynb")
        add(Language(name: "YAML", shape: .pairs, lineComments: ["#"], keywords: ["true", "false", "null", "yes", "no", "on", "off"]), "yaml", "yml")
        add(Language(name: "TOML", shape: .pairs, lineComments: ["#"], longQuotes: ["\"\"\"", "'''"], keywords: ["true", "false"]), "toml", "lock")
        add(Language(name: "Settings", shape: .pairs, lineComments: ["#", ";"], keywords: ["true", "false", "yes", "no", "on", "off"]), "ini", "conf", "cfg", "env", "properties", "editorconfig", "gitconfig", "service", "desktop")
        add(Language(name: "HTML", shape: .markup), "html", "htm", "xhtml", "vue", "svelte")
        add(Language(name: "XML", shape: .markup), "xml", "svg", "plist", "xsl", "xsd", "rss", "atom", "storyboard", "xib", "entitlements")
        add(Language(name: "CSS", shape: .style, lineComments: [], blockComments: [("/*", "*/")]), "css")
        add(Language(name: "SCSS", shape: .style, lineComments: ["//"], blockComments: [("/*", "*/")]), "scss", "sass", "less")
        add(Language(name: "Markdown", shape: .markdown), "md", "markdown", "mdx")
        return all
    }()

    /// Files known by their whole name, not by an ending.
    private static let byName: [String: String] = [
        "dockerfile": "dockerfile", "makefile": "makefile", "gnumakefile": "makefile", "gemfile": "rb", "rakefile": "rb", "podfile": "rb",
        "fastfile": "rb", "brewfile": "rb", "vagrantfile": "rb", ".bashrc": "sh", ".zshrc": "sh", ".profile": "sh", ".bash_profile": "sh",
        ".zprofile": "sh", ".env": "env", ".gitconfig": "ini", ".editorconfig": "ini", ".npmrc": "ini", ".gitignore": "conf", ".dockerignore": "conf",
        ".htaccess": "conf", "nginx.conf": "conf", "package-lock.json": "json", "cargo.lock": "toml",
    ]

    /// The language a file is written in, going by its name; nil when it is plain text or unknown.
    static func language(for name: String) -> Language? {
        let lower = name.lowercased()
        if let known = byName[lower] { return byExtension[known] }
        if lower.hasPrefix(".env.") { return byExtension["env"] }
        return byExtension[(lower as NSString).pathExtension]
    }

    /// Every ending the app takes for text even when macOS has no word for it.
    static func isKnownText(_ name: String) -> Bool {
        if language(for: name) != nil { return true }
        let plain: Set<String> = ["txt", "text", "log", "csv", "tsv", "rst", "tex", "srt", "vtt", "diff", "patch", "pem", "pub", "crt", "csr", "asc", "nfo", "license", "readme", "authors", "changelog", "out", "err", "tf", "tfvars", "hcl", "graphql", "gql", "prisma", "sum", "mod"]
        let lower = name.lowercased()
        return plain.contains((lower as NSString).pathExtension) || plain.contains(lower)
    }

    // MARK: Reading

    private static func isWord(_ c: unichar) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x24 || c > 0x7F
    }

    private static func isDigit(_ c: unichar) -> Bool { c >= 0x30 && c <= 0x39 }
    private static func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 }
    private static let newline: unichar = 0x0A
    private static let backslash: unichar = 0x5C

    /// The coloured runs of a text, in order. Characters between them are plain.
    static func tokens(_ text: String, _ language: Language) -> [(range: NSRange, token: Token)] {
        let s = Array(text.utf16)
        switch language.shape {
        case .markup: return markup(s)
        case .markdown: return markdown(s)
        default: return scan(s, language)
        }
    }

    private static func matches(_ s: [unichar], _ at: Int, _ mark: [unichar]) -> Bool {
        guard !mark.isEmpty, at + mark.count <= s.count else { return false }
        for (offset, c) in mark.enumerated() where s[at + offset] != c { return false }
        return true
    }

    /// The end of a string opened at `at` with `mark`: just past its closing mark, the line's end for a
    /// one-line string, or the end of the text.
    private static func stringEnd(_ s: [unichar], _ at: Int, _ mark: [unichar], long: Bool) -> Int {
        var i = at + mark.count
        while i < s.count {
            if s[i] == backslash { i += 2; continue }
            if !long, s[i] == newline { return i }
            if matches(s, i, mark) { return i + mark.count }
            i += 1
        }
        return s.count
    }

    private static func scan(_ s: [unichar], _ language: Language) -> [(range: NSRange, token: Token)] {
        var found: [(NSRange, Token)] = []
        let lineComments = language.lineComments.map { Array($0.utf16) }
        let blockComments = language.blockComments.map { (Array($0.open.utf16), Array($0.close.utf16)) }
        let quotes = language.quotes.map { Array($0.utf16) }
        let longQuotes = language.longQuotes.map { Array($0.utf16) }
        var i = 0
        var lineStart = true
        var depth = 0
        func add(_ from: Int, _ to: Int, _ token: Token) {
            if to > from { found.append((NSRange(location: from, length: to - from), token)) }
        }
        /// The next thing that is not a space, on this line.
        func after(_ from: Int) -> unichar? {
            var j = from
            while j < s.count, isSpace(s[j]) { j += 1 }
            return j < s.count ? s[j] : nil
        }
        outer: while i < s.count {
            let c = s[i]
            if c == newline { lineStart = true; i += 1; continue }
            if isSpace(c) || c == 0x0D { i += 1; continue }
            let first = lineStart
            lineStart = false
            for (open, close) in blockComments where matches(s, i, open) {
                var j = i + open.count
                while j < s.count, !matches(s, j, close) { j += 1 }
                j = min(j + close.count, s.count)
                add(i, j, .comment)
                i = j
                continue outer
            }
            for mark in lineComments where matches(s, i, mark) {
                // A # in the middle of a word is not a comment: colours, anchors, shell's $#.
                if mark.count == 1, i > 0, !isSpace(s[i - 1]), s[i - 1] != newline { break }
                var j = i
                while j < s.count, s[j] != newline { j += 1 }
                add(i, j, .comment)
                i = j
                continue outer
            }
            for mark in longQuotes where matches(s, i, mark) {
                let end = stringEnd(s, i, mark, long: true)
                add(i, end, .string)
                i = end
                continue outer
            }
            for mark in quotes where matches(s, i, mark) {
                let end = stringEnd(s, i, mark, long: false)
                // In JSON the name before a colon is a key, not a value.
                add(i, end, language.shape == .json && after(end) == 0x3A ? .key : .string)
                i = end
                continue outer
            }
            if language.shape == .style {
                if c == 0x7B { depth += 1; i += 1; continue }
                if c == 0x7D { depth = max(depth - 1, 0); i += 1; continue }
                if c == 0x23, i + 1 < s.count, isWord(s[i + 1]) {
                    // #fff is a colour inside a rule and a name outside one.
                    var j = i + 1
                    while j < s.count, isWord(s[j]) || s[j] == 0x2D { j += 1 }
                    add(i, j, depth > 0 ? .number : .tag)
                    i = j
                    continue
                }
                if c == 0x40 {
                    var j = i + 1
                    while j < s.count, isWord(s[j]) || s[j] == 0x2D { j += 1 }
                    add(i, j, .keyword)
                    i = j
                    continue
                }
            }
            if language.shape == .pairs, first {
                // [section] in a settings file.
                if c == 0x5B {
                    var j = i
                    while j < s.count, s[j] != newline { j += 1 }
                    add(i, j, .heading)
                    i = j
                    continue
                }
                // name: value or name = value, also after the dash of a list.
                var start = i
                if c == 0x2D, i + 1 < s.count, isSpace(s[i + 1]) {
                    start = i + 1
                    while start < s.count, isSpace(s[start]) { start += 1 }
                }
                var j = start
                while j < s.count, s[j] != newline, s[j] != 0x3A, s[j] != 0x3D, s[j] != 0x23, s[j] != 0x22, s[j] != 0x27 { j += 1 }
                if j < s.count, j > start, s[j] == 0x3D || (s[j] == 0x3A && (j + 1 == s.count || isSpace(s[j + 1]) || s[j + 1] == newline || s[j + 1] == 0x0D)) {
                    var end = j
                    while end > start, isSpace(s[end - 1]) { end -= 1 }
                    add(start, end, .key)
                    i = j + 1
                    continue
                }
                if start != i { i = start; continue }
            }
            if isDigit(c), i == 0 || !isWord(s[i - 1]) {
                var j = i + 1
                while j < s.count, isDigit(s[j]) || s[j] == 0x2E || s[j] == 0x5F || (s[j] >= 0x41 && s[j] <= 0x5A) || (s[j] >= 0x61 && s[j] <= 0x7A) || s[j] == 0x25 { j += 1 }
                add(i, j, .number)
                i = j
                continue
            }
            if isWord(c) {
                var j = i + 1
                while j < s.count, isWord(s[j]) || (language.shape == .style && s[j] == 0x2D) { j += 1 }
                let word = String(utf16CodeUnits: Array(s[i..<j]), count: j - i)
                if language.keywords.contains(language.caseless ? word.lowercased() : word) {
                    add(i, j, .keyword)
                } else if language.shape == .style {
                    // Inside a rule a name before a colon is a property; outside, names are selectors.
                    if depth == 0 { add(i, j, .tag) } else if after(j) == 0x3A { add(i, j, .key) }
                } else if language.shape == .code, j < s.count, s[j] == 0x28 {
                    add(i, j, .call)
                }
                i = j
                continue
            }
            if language.shape == .style, depth == 0, c == 0x2E || c == 0x3A {
                // .class and :hover belong to the selector.
                var j = i + 1
                while j < s.count, isWord(s[j]) || s[j] == 0x2D || s[j] == 0x3A { j += 1 }
                if j > i + 1 { add(i, j, .tag) }
                i = max(j, i + 1)
                continue
            }
            i += 1
        }
        return found
    }

    private static func markup(_ s: [unichar]) -> [(range: NSRange, token: Token)] {
        var found: [(NSRange, Token)] = []
        let commentOpen = Array("<!--".utf16), commentClose = Array("-->".utf16)
        var i = 0
        func add(_ from: Int, _ to: Int, _ token: Token) {
            if to > from { found.append((NSRange(location: from, length: to - from), token)) }
        }
        while i < s.count {
            guard s[i] == 0x3C else { i += 1; continue }
            if matches(s, i, commentOpen) {
                var j = i + 4
                while j < s.count, !matches(s, j, commentClose) { j += 1 }
                j = min(j + 3, s.count)
                add(i, j, .comment)
                i = j
                continue
            }
            // The tag's name, with its brackets and slash.
            var j = i + 1
            if j < s.count, s[j] == 0x2F || s[j] == 0x3F || s[j] == 0x21 { j += 1 }
            while j < s.count, isWord(s[j]) || s[j] == 0x2D || s[j] == 0x3A || s[j] == 0x2E { j += 1 }
            add(i, j, .tag)
            i = j
            // What it carries, up to the closing bracket.
            while i < s.count, s[i] != 0x3E {
                let c = s[i]
                if c == 0x22 || c == 0x27 {
                    var end = i + 1
                    while end < s.count, s[end] != c { end += 1 }
                    end = min(end + 1, s.count)
                    add(i, end, .string)
                    i = end
                } else if isWord(c) {
                    var end = i + 1
                    while end < s.count, isWord(s[end]) || s[end] == 0x2D || s[end] == 0x3A || s[end] == 0x2E { end += 1 }
                    add(i, end, .key)
                    i = end
                } else if c == 0x3C {
                    break
                } else {
                    i += 1
                }
            }
            if i < s.count, s[i] == 0x3E {
                let from = i > 0 && (s[i - 1] == 0x2F || s[i - 1] == 0x3F) ? i - 1 : i
                add(from, i + 1, .tag)
                i += 1
            }
        }
        return found
    }

    private static func markdown(_ s: [unichar]) -> [(range: NSRange, token: Token)] {
        var found: [(NSRange, Token)] = []
        func add(_ from: Int, _ to: Int, _ token: Token) {
            if to > from { found.append((NSRange(location: from, length: to - from), token)) }
        }
        let fence = Array("```".utf16)
        var i = 0
        var fenced = false
        while i < s.count {
            var end = i
            while end < s.count, s[end] != newline { end += 1 }
            var start = i
            while start < end, isSpace(s[start]) { start += 1 }
            if matches(s, start, fence) {
                add(i, end, .string)
                fenced.toggle()
            } else if fenced {
                add(i, end, .string)
            } else if start < end, s[start] == 0x23 {
                add(i, end, .heading)
            } else if start < end, s[start] == 0x3E {
                add(i, end, .comment)
            } else {
                // The mark of a list, then what is on the line: `code`, and the address of a link.
                var j = start
                if j + 1 < end, s[j] == 0x2D || s[j] == 0x2A || s[j] == 0x2B, isSpace(s[j + 1]) {
                    add(j, j + 1, .keyword)
                    j += 1
                } else {
                    var digits = j
                    while digits < end, isDigit(s[digits]) { digits += 1 }
                    if digits > j, digits < end, s[digits] == 0x2E { add(j, digits + 1, .keyword); j = digits + 1 }
                }
                while j < end {
                    if s[j] == 0x60 {
                        var close = j + 1
                        while close < end, s[close] != 0x60 { close += 1 }
                        close = min(close + 1, end)
                        add(j, close, .string)
                        j = close
                    } else if s[j] == 0x5D, j + 1 < end, s[j + 1] == 0x28 {
                        var close = j + 2
                        while close < end, s[close] != 0x29 { close += 1 }
                        add(j + 2, close, .key)
                        j = close
                    } else {
                        j += 1
                    }
                }
            }
            i = end + 1
        }
        return found
    }
}
