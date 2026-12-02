import Foundation

/// Syntax colors for a fenced code block in the terminal (U18), a line at a time as a reply streams: what's printed
/// can't be redrawn, so the lexer keeps only what crosses lines (a block comment, a multi-line string) as state.
/// Keywords magenta, strings green, comments dim, numbers yellow, the rest cyan as code always was. A language it
/// doesn't know stays all cyan.
public struct CodeHighlight: Sendable {
    struct Language: Sendable {
        var keywords: Set<String>
        var lineComments: [String]
        var blockComment: (open: String, close: String)?
        /// Quotes that open a string, longest first; those in `multiline` may run across lines.
        var quotes: [String]
        var multiline: Set<String> = []
        /// Single quotes are characters only when they close within a few characters (Rust's lifetimes).
        var shortSingleQuotes = false
    }

    let language: Language
    /// Still open at the end of the last line: a block comment, or a string with this quote.
    private var inComment = false
    private var inString: String?

    /// For a fence's language word ("swift", "py", "bash"); nil when it isn't one this knows.
    public init?(language word: String) {
        guard let l = Self.language(word.lowercased().split(separator: " ").first.map(String.init) ?? "") else { return nil }
        language = l
    }

    // MARK: Languages

    static let cKeywords: Set<String> = ["if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue",
                                         "return", "true", "false", "null", "new", "this", "class", "struct", "enum", "const",
                                         "static", "public", "private", "protected", "import", "try", "catch", "throw", "finally"]

    static func language(_ w: String) -> Language? {
        let c: (String, String) = ("/*", "*/")
        switch w {
        case "swift":
            return Language(keywords: cKeywords.union(["func", "let", "var", "guard", "in", "self", "Self", "nil", "init", "deinit",
                "extension", "protocol", "where", "async", "await", "throws", "rethrows", "some", "any", "inout", "defer",
                "repeat", "fileprivate", "internal", "open", "final", "override", "mutating", "typealias", "is", "as", "actor"]),
                lineComments: ["//"], blockComment: c, quotes: ["\"\"\"", "\""], multiline: ["\"\"\""])
        case "js", "javascript", "jsx", "ts", "typescript", "tsx", "mjs", "cjs":
            return Language(keywords: cKeywords.union(["function", "let", "var", "of", "in", "async", "await", "yield", "export",
                "from", "as", "typeof", "instanceof", "undefined", "interface", "type", "extends", "implements", "delete",
                "void", "readonly", "keyof", "declare", "namespace"]),
                lineComments: ["//"], blockComment: c, quotes: ["`", "\"", "'"], multiline: ["`"])
        case "go", "golang":
            return Language(keywords: ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
                "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select",
                "struct", "switch", "type", "var", "nil", "true", "false", "iota"],
                lineComments: ["//"], blockComment: c, quotes: ["`", "\"", "'"], multiline: ["`"])
        case "rust", "rs":
            return Language(keywords: ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
                "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub",
                "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use",
                "where", "while", "Some", "None", "Ok", "Err"],
                lineComments: ["//"], blockComment: c, quotes: ["\"", "'"], shortSingleQuotes: true)
        case "c", "h", "cpp", "c++", "cc", "hpp", "objc", "objective-c", "java", "kotlin", "kt", "cs", "csharp", "c#",
             "scala", "dart", "php":
            return Language(keywords: cKeywords.union(["int", "char", "float", "double", "long", "short", "void", "unsigned",
                "signed", "sizeof", "typedef", "union", "extern", "volatile", "goto", "auto", "namespace", "using",
                "template", "typename", "virtual", "override", "final", "interface", "extends", "implements", "package",
                "boolean", "byte", "fun", "val", "var", "when", "object", "is", "as", "in", "nullptr", "nil", "def",
                "function", "echo", "foreach", "abstract", "synchronized", "instanceof"]),
                lineComments: w == "php" ? ["//", "#"] : ["//"], blockComment: c, quotes: ["\"\"\"", "\"", "'"],
                multiline: ["\"\"\""])
        case "python", "py", "python3":
            return Language(keywords: ["False", "None", "True", "and", "as", "assert", "async", "await", "break", "class",
                "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import",
                "in", "is", "lambda", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with",
                "yield", "match", "case", "self"],
                lineComments: ["#"], quotes: ["\"\"\"", "'''", "\"", "'"], multiline: ["\"\"\"", "'''"])
        case "ruby", "rb":
            return Language(keywords: ["begin", "class", "def", "do", "else", "elsif", "end", "ensure", "false", "for", "if",
                "in", "module", "next", "nil", "not", "or", "and", "redo", "rescue", "retry", "return", "self", "super",
                "then", "true", "undef", "unless", "until", "when", "while", "yield", "require", "attr_accessor"],
                lineComments: ["#"], quotes: ["\"", "'"])
        case "sh", "bash", "zsh", "shell", "console", "shellscript", "fish":
            return Language(keywords: ["if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case",
                "esac", "function", "return", "export", "local", "set", "unset", "echo", "cd", "exit", "source", "true",
                "false", "sudo"],
                lineComments: ["#"], quotes: ["\"", "'"])
        case "sql", "postgres", "postgresql", "mysql", "sqlite":
            let k = ["select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete",
                     "create", "table", "index", "drop", "alter", "add", "join", "left", "right", "inner", "outer", "on",
                     "group", "by", "order", "having", "limit", "offset", "as", "distinct", "null", "is", "in", "primary",
                     "key", "foreign", "references", "default", "union", "all", "case", "when", "then", "else", "end",
                     "begin", "commit", "rollback", "with", "returning", "exists", "like", "between"]
            return Language(keywords: Set(k + k.map { $0.uppercased() }), lineComments: ["--"], blockComment: c, quotes: ["'", "\""])
        case "lua":
            return Language(keywords: ["and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in",
                "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while"],
                lineComments: ["--"], quotes: ["\"", "'"])
        case "json", "jsonc", "json5":
            return Language(keywords: ["true", "false", "null"], lineComments: w == "json" ? [] : ["//"], quotes: ["\""])
        case "yaml", "yml", "toml", "ini", "dockerfile", "make", "makefile", "r", "perl", "pl", "ps1", "powershell":
            return Language(keywords: ["true", "false", "null", "yes", "no", "FROM", "RUN", "COPY", "CMD", "ENV", "WORKDIR",
                "EXPOSE", "ENTRYPOINT", "ARG", "if", "else", "function", "return", "for", "in", "while"],
                lineComments: ["#"], quotes: ["\"", "'"])
        default:
            return nil
        }
    }

    // MARK: Lines

    enum Kind { case plain, keyword, string, comment, number }

    /// One line of the block, colored.
    public mutating func line(_ text: String, style: TerminalStyle) -> String {
        tokens(text).map { kind, s in
            switch kind {
            case .plain: style.cyan(s)
            case .keyword: style.wrap("35", s)
            case .string: style.green(s)
            case .comment: style.dim(s)
            case .number: style.yellow(s)
            }
        }.joined()
    }

    /// The line cut into colored pieces (kept apart from the escapes, for tests).
    mutating func tokens(_ text: String) -> [(Kind, String)] {
        let chars = Array(text)
        var out: [(Kind, String)] = []
        var i = 0
        func add(_ k: Kind, _ from: Int, _ to: Int) {
            guard to > from else { return }
            let s = String(chars[from..<to])
            if let last = out.last, last.0 == k { out[out.count - 1].1 += s } else { out.append((k, s)) }
        }
        func starts(_ s: String, at j: Int) -> Bool {
            let p = Array(s)
            return j + p.count <= chars.count && Array(chars[j..<(j + p.count)]) == p
        }
        /// The end of a string that opened before `from` with `quote`, or nil when it runs past the line.
        func stringEnd(_ quote: String, from: Int) -> Int? {
            var j = from
            while j < chars.count {
                if chars[j] == "\\" { j += 2; continue }
                if starts(quote, at: j) { return j + quote.count }
                j += 1
            }
            return nil
        }
        // What the line before left open.
        if inComment, let block = language.blockComment {
            if let r = String(chars).range(of: block.close) {
                let end = String(chars)[..<r.upperBound].count
                add(.comment, 0, end)
                i = end
                inComment = false
            } else {
                add(.comment, 0, chars.count)
                return out
            }
        } else if let q = inString {
            if let end = stringEnd(q, from: 0) {
                add(.string, 0, end)
                i = end
                inString = nil
            } else {
                add(.string, 0, chars.count)
                return out
            }
        }
        while i < chars.count {
            if let lc = language.lineComments.first(where: { starts($0, at: i) }), !lc.isEmpty {
                // `#` only begins a shell comment at a word's start (not in $#, ${#a}, or a URL's fragment).
                if lc != "#" || i == 0 || chars[i - 1].isWhitespace {
                    add(.comment, i, chars.count)
                    return out
                }
            }
            if let block = language.blockComment, starts(block.open, at: i) {
                let rest = String(chars[(i + block.open.count)...])
                if let r = rest.range(of: block.close) {
                    let end = i + block.open.count + rest[..<r.upperBound].count
                    add(.comment, i, end)
                    i = end
                } else {
                    add(.comment, i, chars.count)
                    inComment = true
                    return out
                }
                continue
            }
            if let q = language.quotes.first(where: { starts($0, at: i) }) {
                if q == "'", language.shortSingleQuotes {
                    // 'a' or '\n' is a character; 'a on its own is a lifetime.
                    if let close = (i + 2...min(chars.count - 1, i + 4)).first(where: { chars[$0] == "'" }) {
                        add(.string, i, close + 1)
                        i = close + 1
                    } else {
                        add(.plain, i, i + 1)
                        i += 1
                    }
                    continue
                }
                if let end = stringEnd(q, from: i + q.count) {
                    add(.string, i, end)
                    i = end
                } else {
                    add(.string, i, chars.count)
                    if language.multiline.contains(q) { inString = q }
                    return out
                }
                continue
            }
            let c = chars[i]
            if c.isNumber, i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_") {
                var j = i
                while j < chars.count, chars[j].isHexDigit || "._xXoObB".contains(chars[j]) { j += 1 }
                add(.number, i, j)
                i = j
                continue
            }
            if c.isLetter || c == "_" {
                var j = i
                while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" { j += 1 }
                let word = String(chars[i..<j])
                // A key in a dictionary literal or a member (`.default`) isn't the keyword.
                let member = i > 0 && chars[i - 1] == "."
                add(language.keywords.contains(word) && !member ? .keyword : .plain, i, j)
                i = j
                continue
            }
            add(.plain, i, i + 1)
            i += 1
        }
        return out
    }
}
