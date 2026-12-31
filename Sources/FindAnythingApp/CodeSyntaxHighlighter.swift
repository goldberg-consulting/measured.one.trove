import AppKit
import SwiftUI

enum CodeLanguage: String, CaseIterable, Equatable, Sendable {
    case swift
    case python
    case javascript
    case jsx
    case typescript
    case tsx
    case json
    case jsonl
    case sql
    case shell
    case rust
    case go
    case ruby
    case c
    case cpp
    case objc
    case r
    case yaml
    case toml
    case ini
    case html
    case xml
    case css
    case java
    case kotlin
    case php
    case markdown
    case dockerfile
    case makefile
    case latex
    case plainText

    var displayName: String {
        switch self {
        case .swift: return "Swift"
        case .python: return "Python"
        case .javascript: return "JavaScript"
        case .jsx: return "JSX"
        case .typescript: return "TypeScript"
        case .tsx: return "TSX"
        case .json: return "JSON"
        case .jsonl: return "JSONL"
        case .sql: return "SQL"
        case .shell: return "Shell"
        case .rust: return "Rust"
        case .go: return "Go"
        case .ruby: return "Ruby"
        case .c: return "C"
        case .cpp: return "C++"
        case .objc: return "Objective-C"
        case .r: return "R"
        case .yaml: return "YAML"
        case .toml: return "TOML"
        case .ini: return "Config"
        case .html: return "HTML"
        case .xml: return "XML"
        case .css: return "CSS"
        case .java: return "Java"
        case .kotlin: return "Kotlin"
        case .php: return "PHP"
        case .markdown: return "Markdown"
        case .dockerfile: return "Dockerfile"
        case .makefile: return "Makefile"
        case .latex: return "LaTeX"
        case .plainText: return "Plain Text"
        }
    }

    static func detect(
        fileExtension: String,
        filename: String? = nil,
        isFolder: Bool = false
    ) -> CodeLanguage? {
        guard !isFolder else { return nil }

        let normalizedExt = normalizeToken(fileExtension)
        if let lang = fromExtension(normalizedExt) {
            return lang
        }

        if let filename, !filename.isEmpty {
            let base = (filename as NSString).lastPathComponent.lowercased()
            if base == "dockerfile" || base.hasPrefix("dockerfile.") {
                return .dockerfile
            }
            if base == "makefile" || base == "gnumakefile" {
                return .makefile
            }
            if base == "gemfile" || base == "rakefile" || base == "podfile" {
                return .ruby
            }
            if base == ".zshrc" || base == ".bashrc" || base == ".bash_profile" || base == ".profile" {
                return .shell
            }
            if base == ".gitignore" || base == ".env" || base.hasPrefix(".env.") {
                return .ini
            }
            let extFromName = normalizeToken((filename as NSString).pathExtension)
            if let lang = fromExtension(extFromName) {
                return lang
            }
        }

        return nil
    }

    static func detect(fenceInfo: String?) -> CodeLanguage? {
        guard let fenceInfo else { return nil }
        let trimmed = fenceInfo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let tokenSeparators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;{}()"))
        let candidates = trimmed.components(separatedBy: tokenSeparators).filter { !$0.isEmpty }
        for raw in candidates {
            var token = raw.lowercased()
            if token.hasPrefix("language-") {
                token = String(token.dropFirst("language-".count))
            } else if token.hasPrefix("lang-") {
                token = String(token.dropFirst("lang-".count))
            }
            token = token.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if let lang = fromFenceAlias(token) {
                return lang
            }
        }
        return nil
    }

    /// True when the file should render in Trove's source-code viewer (excludes folders and Markdown,
    /// which has its own Rendered/Raw reader mode).
    static func isSourceCodeFile(
        fileExtension: String,
        filename: String? = nil,
        isFolder: Bool = false
    ) -> Bool {
        guard let lang = detect(fileExtension: fileExtension, filename: filename, isFolder: isFolder) else {
            return false
        }
        return lang != .markdown && lang != .plainText
    }

    private static func normalizeToken(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func fromExtension(_ ext: String) -> CodeLanguage? {
        switch ext {
        case "swift": return .swift
        case "py", "pyw", "pyi": return .python
        case "js", "mjs", "cjs": return .javascript
        case "jsx": return .jsx
        case "ts", "mts", "cts": return .typescript
        case "tsx": return .tsx
        case "json", "jsonc": return .json
        case "jsonl", "ndjson": return .jsonl
        case "sql": return .sql
        case "sh", "bash", "zsh", "fish": return .shell
        case "rs": return .rust
        case "go": return .go
        case "rb", "rake", "gemspec": return .ruby
        case "c", "h": return .c
        case "cc", "cpp", "cxx", "hpp", "hh", "hxx": return .cpp
        case "m", "mm": return .objc
        case "r", "rmd": return .r
        case "yaml", "yml": return .yaml
        case "toml": return .toml
        case "ini", "cfg", "conf", "env", "properties": return .ini
        case "html", "htm": return .html
        case "xml", "plist", "svg", "xhtml": return .xml
        case "css", "scss", "sass", "less": return .css
        case "java": return .java
        case "kt", "kts": return .kotlin
        case "php": return .php
        case "md", "markdown", "mdown", "mkd", "mdx": return .markdown
        case "tex", "latex": return .latex
        default: return nil
        }
    }

    private static func fromFenceAlias(_ alias: String) -> CodeLanguage? {
        if let extMatch = fromExtension(alias) {
            return extMatch
        }
        switch alias {
        case "python", "python3", "py3": return .python
        case "javascript", "node": return .javascript
        case "typescript": return .typescript
        case "postgres", "postgresql", "sqlite", "mysql", "duckdb", "tsql", "plsql": return .sql
        case "shell", "shellsession", "console", "terminal": return .shell
        case "rust": return .rust
        case "golang": return .go
        case "ruby": return .ruby
        case "c++": return .cpp
        case "objc", "objective-c", "obj-c", "objectivec": return .objc
        case "rlang": return .r
        case "dockerfile", "docker": return .dockerfile
        case "makefile", "make": return .makefile
        case "kotlin": return .kotlin
        case "dotenv", "config": return .ini
        case "text", "plaintext", "txt": return .plainText
        default: return nil
        }
    }
}

enum CodeTokenKind: Equatable, Sendable {
    case plain
    case keyword
    case string
    case comment
    case number
    case type
    case property
    case tag
}

struct CodeToken: Equatable, Sendable {
    let kind: CodeTokenKind
    let range: Range<String.Index>
}

enum CodeSyntaxTheme {
    static let keyword = Color(
        light: NSColor(red: 0.61, green: 0.14, blue: 0.58, alpha: 1),
        dark: NSColor(red: 0.95, green: 0.52, blue: 0.80, alpha: 1)
    )
    static let string = Color(
        light: NSColor(red: 0.74, green: 0.17, blue: 0.15, alpha: 1),
        dark: NSColor(red: 0.98, green: 0.56, blue: 0.48, alpha: 1)
    )
    static let comment = Color(
        light: NSColor(red: 0.42, green: 0.47, blue: 0.45, alpha: 1),
        dark: NSColor(red: 0.52, green: 0.59, blue: 0.57, alpha: 1)
    )
    static let number = Color(
        light: NSColor(red: 0.11, green: 0.27, blue: 0.75, alpha: 1),
        dark: NSColor(red: 0.87, green: 0.77, blue: 0.48, alpha: 1)
    )
    static let type = Color(
        light: NSColor(red: 0.07, green: 0.43, blue: 0.48, alpha: 1),
        dark: NSColor(red: 0.46, green: 0.84, blue: 0.82, alpha: 1)
    )
    static let property = Color(
        light: NSColor(red: 0.21, green: 0.36, blue: 0.62, alpha: 1),
        dark: NSColor(red: 0.58, green: 0.78, blue: 0.98, alpha: 1)
    )
    static let tag = Color(
        light: NSColor(red: 0.09, green: 0.45, blue: 0.42, alpha: 1),
        dark: NSColor(red: 0.45, green: 0.83, blue: 0.74, alpha: 1)
    )

    static func color(for kind: CodeTokenKind) -> Color? {
        switch kind {
        case .plain: return nil
        case .keyword: return keyword
        case .string: return string
        case .comment: return comment
        case .number: return number
        case .type: return type
        case .property: return property
        case .tag: return tag
        }
    }

    static func font(for kind: CodeTokenKind, size: CGFloat) -> Font {
        switch kind {
        case .keyword, .tag:
            return Font.system(size: size, weight: .semibold, design: .monospaced)
        case .comment:
            return Font.system(size: size, weight: .regular, design: .monospaced).italic()
        default:
            return Font.system(size: size, weight: .regular, design: .monospaced)
        }
    }
}

enum CodeSyntaxHighlighter {
    enum LexerState: Equatable, Sendable {
        case normal
        case blockComment(depth: Int)
        case htmlComment
        case tripleQuote(Character)
    }

    static func highlight(
        _ code: String,
        language: CodeLanguage?,
        query: String = "",
        fontSize: CGFloat = 11.5,
        highlightBackground: Bool = true
    ) -> AttributedString {
        guard !code.isEmpty else { return AttributedString() }
        var state: LexerState = .normal
        let tokens = language.map { tokenizeLine(code, language: $0, state: &state) } ?? []
        return buildAttributedString(
            code: code,
            tokens: tokens,
            query: query,
            fontSize: fontSize,
            highlightBackground: highlightBackground
        )
    }

    static func highlightLines(
        _ lines: [String],
        language: CodeLanguage?,
        query: String = "",
        fontSize: CGFloat = 11.5,
        highlightBackground: Bool = true
    ) -> [AttributedString] {
        var state: LexerState = .normal
        return lines.map { line in
            guard !line.isEmpty else { return AttributedString() }
            let tokens = language.map { tokenizeLine(line, language: $0, state: &state) } ?? []
            return buildAttributedString(
                code: line,
                tokens: tokens,
                query: query,
                fontSize: fontSize,
                highlightBackground: highlightBackground
            )
        }
    }

    static func tokenize(_ code: String, language: CodeLanguage) -> [CodeToken] {
        var state: LexerState = .normal
        return tokenizeLine(code, language: language, state: &state)
    }

    static func tokenizeLine(
        _ code: String,
        language: CodeLanguage,
        state: inout LexerState
    ) -> [CodeToken] {
        guard !code.isEmpty, language != .plainText else { return [] }
        switch language {
        case .json, .jsonl:
            return tokenizeJSON(code)
        case .yaml:
            return tokenizeYAML(code)
        case .toml:
            return tokenizeTOML(code, state: &state)
        case .ini:
            return tokenizeINI(code)
        case .html, .xml:
            return tokenizeMarkup(code, state: &state)
        case .css:
            return tokenizeCSS(code, state: &state)
        case .markdown:
            return tokenizeMarkdownSource(code)
        case .plainText:
            return []
        default:
            return tokenizeGeneral(code, language: language, state: &state)
        }
    }

    private static func buildAttributedString(
        code: String,
        tokens: [CodeToken],
        query: String,
        fontSize: CGFloat,
        highlightBackground: Bool
    ) -> AttributedString {
        var attributed = AttributedString(code)
        attributed.font = Font.system(size: fontSize, weight: .regular, design: .monospaced)

        for token in tokens where token.kind != .plain {
            guard let attrStart = AttributedString.Index(token.range.lowerBound, within: attributed),
                  let attrEnd = AttributedString.Index(token.range.upperBound, within: attributed),
                  attrStart < attrEnd else {
                continue
            }
            let attrRange = attrStart..<attrEnd
            if let color = CodeSyntaxTheme.color(for: token.kind) {
                attributed[attrRange].foregroundColor = color
            }
            attributed[attrRange].font = CodeSyntaxTheme.font(for: token.kind, size: fontSize)
        }

        return SearchHighlight.applyHighlights(
            to: attributed,
            query: query,
            fontSize: fontSize,
            design: .monospaced,
            highlightBackground: highlightBackground
        )
    }

    // MARK: - General Programming Language Lexer

    private struct LanguageRules {
        let keywords: Set<String>
        let types: Set<String>
        let caseInsensitiveKeywords: Bool
        let slashComments: Bool
        let hashComments: Bool
        let dashDashComments: Bool
        let blockComments: Bool
        let nestedBlockComments: Bool
        let tripleDoubleQuotes: Bool
        let tripleSingleQuotes: Bool
        let singleQuoteStrings: Bool
        let sqlEscapedSingleQuotes: Bool
        let backtickStrings: Bool
        let rustLifetimes: Bool
        let pascalCaseTypes: Bool
        let atAttributes: Bool
        let hashDirectives: Bool
        let dollarVariables: Bool
        let rubySymbols: Bool
        let rOperators: Bool
        let pythonStringPrefixes: Bool
    }

    private static func rules(for language: CodeLanguage) -> LanguageRules {
        switch language {
        case .swift:
            return LanguageRules(
                keywords: [
                    "import", "func", "let", "var", "struct", "class", "enum", "protocol",
                    "extension", "actor", "typealias", "associatedtype", "init", "deinit",
                    "subscript", "operator", "precedencegroup", "return", "if", "else", "guard",
                    "switch", "case", "default", "for", "while", "repeat", "in", "where",
                    "break", "continue", "fallthrough", "do", "try", "catch", "throw", "throws",
                    "rethrows", "async", "await", "some", "any", "public", "private", "fileprivate",
                    "internal", "open", "package", "static", "final", "override", "mutating",
                    "nonmutating", "lazy", "weak", "unowned", "inout", "defer", "true", "false",
                    "nil", "self", "Self", "super", "is", "as", "nonisolated", "isolated",
                    "sending", "borrowing", "consuming", "get", "set", "willSet", "didSet"
                ],
                types: [
                    "String", "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "Double", "Float",
                    "CGFloat", "Bool", "Character", "Array", "Dictionary", "Set", "Optional",
                    "Result", "Error", "Void", "Never", "Data", "Date", "URL", "UUID", "View",
                    "Color", "Font", "Text", "Task", "Sendable", "Equatable", "Hashable", "Codable",
                    "Identifiable", "AttributedString"
                ],
                caseInsensitiveKeywords: false,
                slashComments: true, hashComments: false, dashDashComments: false,
                blockComments: true, nestedBlockComments: true,
                tripleDoubleQuotes: true, tripleSingleQuotes: false,
                singleQuoteStrings: false, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: true, atAttributes: true, hashDirectives: true,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .python:
            return LanguageRules(
                keywords: [
                    "def", "class", "return", "import", "from", "as", "async", "await",
                    "if", "elif", "else", "for", "while", "in", "not", "and", "or", "is",
                    "with", "try", "except", "finally", "raise", "yield", "lambda", "pass",
                    "break", "continue", "None", "True", "False", "self", "cls", "match",
                    "case", "assert", "del", "global", "nonlocal", "type"
                ],
                types: [
                    "int", "float", "str", "bool", "list", "dict", "set", "tuple", "bytes",
                    "bytearray", "object", "range", "frozenset", "complex", "Exception",
                    "ValueError", "TypeError", "KeyError", "RuntimeError", "Any", "Optional",
                    "Union", "List", "Dict", "Set", "Tuple", "Sequence", "Mapping", "Callable",
                    "DataFrame", "Series", "ndarray", "Path"
                ],
                caseInsensitiveKeywords: false,
                slashComments: false, hashComments: true, dashDashComments: false,
                blockComments: false, nestedBlockComments: false,
                tripleDoubleQuotes: true, tripleSingleQuotes: true,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: true, atAttributes: true, hashDirectives: false,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: true
            )

        case .javascript, .jsx, .typescript, .tsx:
            let tsExtras: Set<String> = (language == .typescript || language == .tsx)
                ? ["interface", "type", "enum", "namespace", "declare", "readonly", "abstract", "implements", "keyof", "infer", "satisfies", "as", "is", "private", "protected", "public", "override"]
                : []
            return LanguageRules(
                keywords: Set([
                    "function", "const", "let", "var", "class", "extends", "constructor",
                    "return", "if", "else", "switch", "case", "default", "for", "while", "do",
                    "in", "of", "break", "continue", "try", "catch", "finally", "throw",
                    "new", "delete", "typeof", "instanceof", "void", "this", "super",
                    "import", "export", "from", "default", "async", "await", "yield",
                    "static", "get", "set", "true", "false", "null", "undefined"
                ]).union(tsExtras),
                types: [
                    "string", "number", "boolean", "symbol", "bigint", "unknown", "never", "any",
                    "object", "Array", "Promise", "Record", "Partial", "Required", "Pick", "Omit",
                    "Map", "Set", "Date", "RegExp", "Error", "React", "JSX"
                ],
                caseInsensitiveKeywords: false,
                slashComments: true, hashComments: false, dashDashComments: false,
                blockComments: true, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: true, rustLifetimes: false,
                pascalCaseTypes: true, atAttributes: true, hashDirectives: false,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .sql:
            return LanguageRules(
                keywords: [
                    "select", "from", "where", "join", "left", "right", "inner", "outer", "full",
                    "cross", "on", "using", "as", "group", "by", "order", "having", "limit",
                    "offset", "fetch", "insert", "into", "values", "update", "set", "delete",
                    "create", "replace", "alter", "drop", "table", "view", "index", "temp",
                    "temporary", "with", "recursive", "union", "intersect", "except", "all",
                    "distinct", "case", "when", "then", "else", "end", "and", "or", "not",
                    "in", "is", "null", "true", "false", "exists", "between", "like", "ilike",
                    "over", "partition", "window", "rows", "range", "asc", "desc", "nulls",
                    "first", "last", "returning", "primary", "key", "foreign", "references",
                    "constraint", "default", "unique", "check", "if", "begin", "commit",
                    "rollback", "transaction", "explain", "analyze", "coalesce", "cast",
                    "count", "sum", "avg", "min", "max", "qualify"
                ],
                types: [
                    "int", "integer", "bigint", "smallint", "tinyint", "float", "double",
                    "real", "decimal", "numeric", "varchar", "char", "character", "text",
                    "string", "boolean", "bool", "date", "time", "timestamp", "timestamptz",
                    "interval", "uuid", "json", "jsonb", "blob", "bytea", "array", "struct"
                ],
                caseInsensitiveKeywords: true,
                slashComments: false, hashComments: false, dashDashComments: true,
                blockComments: true, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: true,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: false, atAttributes: false, hashDirectives: false,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .shell:
            return LanguageRules(
                keywords: [
                    "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done",
                    "case", "esac", "in", "function", "local", "export", "readonly", "declare",
                    "typeset", "return", "exit", "break", "continue", "set", "unset", "shift",
                    "source", "eval", "exec", "trap", "true", "false", "echo", "printf", "cd",
                    "pwd", "test"
                ],
                types: [],
                caseInsensitiveKeywords: false,
                slashComments: false, hashComments: true, dashDashComments: false,
                blockComments: false, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: true, rustLifetimes: false,
                pascalCaseTypes: false, atAttributes: false, hashDirectives: false,
                dollarVariables: true, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .rust:
            return LanguageRules(
                keywords: [
                    "fn", "let", "mut", "const", "static", "pub", "crate", "mod", "use", "as",
                    "struct", "enum", "trait", "impl", "type", "where", "for", "in", "while",
                    "loop", "if", "else", "match", "return", "break", "continue", "async",
                    "await", "move", "ref", "unsafe", "extern", "dyn", "self", "Self", "super",
                    "true", "false", "Some", "None", "Ok", "Err"
                ],
                types: [
                    "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64",
                    "u128", "usize", "f32", "f64", "bool", "char", "str", "String", "Vec",
                    "Option", "Result", "Box", "Arc", "Rc", "HashMap", "HashSet", "BTreeMap",
                    "Path", "PathBuf"
                ],
                caseInsensitiveKeywords: false,
                slashComments: true, hashComments: false, dashDashComments: false,
                blockComments: true, nestedBlockComments: true,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: true,
                pascalCaseTypes: true, atAttributes: false, hashDirectives: true,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .go:
            return LanguageRules(
                keywords: [
                    "package", "import", "func", "var", "const", "type", "struct", "interface",
                    "map", "chan", "go", "select", "defer", "return", "if", "else", "switch",
                    "case", "default", "for", "range", "break", "continue", "fallthrough",
                    "goto", "true", "false", "nil", "iota", "make", "new", "len", "cap",
                    "append", "delete", "copy", "close", "panic", "recover"
                ],
                types: [
                    "bool", "byte", "rune", "string", "int", "int8", "int16", "int32", "int64",
                    "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "float32",
                    "float64", "complex64", "complex128", "error", "any", "comparable"
                ],
                caseInsensitiveKeywords: false,
                slashComments: true, hashComments: false, dashDashComments: false,
                blockComments: true, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: true, rustLifetimes: false,
                pascalCaseTypes: true, atAttributes: false, hashDirectives: false,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .ruby:
            return LanguageRules(
                keywords: [
                    "def", "end", "class", "module", "include", "extend", "prepend", "require",
                    "require_relative", "attr_reader", "attr_writer", "attr_accessor", "if",
                    "elsif", "else", "unless", "case", "when", "while", "until", "for", "in",
                    "do", "begin", "rescue", "ensure", "raise", "return", "yield", "break",
                    "next", "redo", "retry", "and", "or", "not", "self", "super", "true",
                    "false", "nil", "private", "protected", "public", "lambda", "proc"
                ],
                types: ["String", "Integer", "Float", "Array", "Hash", "Symbol", "Range", "Regexp", "Time", "File"],
                caseInsensitiveKeywords: false,
                slashComments: false, hashComments: true, dashDashComments: false,
                blockComments: false, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: true, rustLifetimes: false,
                pascalCaseTypes: true, atAttributes: false, hashDirectives: false,
                dollarVariables: false, rubySymbols: true, rOperators: false,
                pythonStringPrefixes: false
            )

        case .c, .cpp, .objc:
            var kw: Set<String> = [
                "auto", "break", "case", "const", "continue", "default", "do", "else", "enum",
                "extern", "for", "goto", "if", "inline", "register", "restrict", "return",
                "sizeof", "static", "struct", "switch", "typedef", "union", "volatile", "while",
                "true", "false", "NULL"
            ]
            if language == .cpp || language == .objc {
                kw.formUnion([
                    "class", "namespace", "using", "template", "typename", "public", "private",
                    "protected", "virtual", "override", "final", "new", "delete", "this",
                    "nullptr", "constexpr", "noexcept", "try", "catch", "throw", "operator",
                    "friend", "explicit", "mutable", "static_cast", "dynamic_cast", "reinterpret_cast",
                    "const_cast", "YES", "NO", "nil", "Nil", "self", "super"
                ])
            }
            return LanguageRules(
                keywords: kw,
                types: [
                    "void", "bool", "char", "short", "int", "long", "float", "double",
                    "signed", "unsigned", "size_t", "ssize_t", "ptrdiff_t", "int8_t", "int16_t",
                    "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t",
                    "string", "vector", "map", "unordered_map", "unique_ptr", "shared_ptr",
                    "NSString", "NSArray", "NSDictionary", "NSObject", "id", "BOOL", "NSInteger"
                ],
                caseInsensitiveKeywords: false,
                slashComments: true, hashComments: false, dashDashComments: false,
                blockComments: true, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: language != .c, atAttributes: language == .objc,
                hashDirectives: true, dollarVariables: false, rubySymbols: false,
                rOperators: false, pythonStringPrefixes: false
            )

        case .r:
            return LanguageRules(
                keywords: [
                    "function", "if", "else", "repeat", "while", "for", "in", "next", "break",
                    "return", "TRUE", "FALSE", "NULL", "NA", "NA_integer_", "NA_real_",
                    "NA_character_", "NA_complex_", "NaN", "Inf", "library", "require", "source"
                ],
                types: [
                    "data.frame", "tibble", "matrix", "vector", "list", "factor",
                    "numeric", "character", "logical", "integer", "Date", "POSIXct"
                ],
                caseInsensitiveKeywords: false,
                slashComments: false, hashComments: true, dashDashComments: false,
                blockComments: false, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: true, rustLifetimes: false,
                pascalCaseTypes: false, atAttributes: false, hashDirectives: false,
                dollarVariables: false, rubySymbols: false, rOperators: true,
                pythonStringPrefixes: false
            )

        case .java, .kotlin:
            let ktExtras: Set<String> = language == .kotlin
                ? ["fun", "val", "var", "object", "companion", "data", "sealed", "when", "is", "in", "suspend", "inline", "lateinit", "override", "internal", "open", "by", "init"]
                : ["void", "boolean", "byte", "short", "int", "long", "float", "double", "char", "extends", "implements", "throws", "instanceof", "synchronized", "volatile", "transient", "record"]
            return LanguageRules(
                keywords: Set([
                    "package", "import", "class", "interface", "enum", "public", "private",
                    "protected", "static", "final", "abstract", "return", "if", "else",
                    "switch", "case", "default", "for", "while", "do", "break", "continue",
                    "try", "catch", "finally", "throw", "new", "this", "super", "true",
                    "false", "null"
                ]).union(ktExtras),
                types: [
                    "String", "Int", "Long", "Double", "Float", "Boolean", "Unit", "Any", "Nothing",
                    "List", "Map", "Set", "Array", "Object", "Integer", "Optional", "Exception"
                ],
                caseInsensitiveKeywords: false,
                slashComments: true, hashComments: false, dashDashComments: false,
                blockComments: true, nestedBlockComments: language == .kotlin,
                tripleDoubleQuotes: language == .kotlin, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: true, atAttributes: true, hashDirectives: false,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .php:
            return LanguageRules(
                keywords: [
                    "function", "class", "interface", "trait", "extends", "implements",
                    "namespace", "use", "public", "private", "protected", "static", "final",
                    "abstract", "const", "return", "if", "elseif", "else", "switch", "case",
                    "default", "match", "for", "foreach", "while", "do", "as", "break",
                    "continue", "try", "catch", "finally", "throw", "new", "echo", "print",
                    "require", "require_once", "include", "include_once", "true", "false",
                    "null", "array", "fn"
                ],
                types: ["string", "int", "float", "bool", "void", "mixed", "object", "iterable", "callable"],
                caseInsensitiveKeywords: false,
                slashComments: true, hashComments: true, dashDashComments: false,
                blockComments: true, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: true, atAttributes: false, hashDirectives: false,
                dollarVariables: true, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .dockerfile:
            return LanguageRules(
                keywords: [
                    "from", "run", "cmd", "label", "expose", "env", "add", "copy", "entrypoint",
                    "volume", "user", "workdir", "arg", "onbuild", "stopsignal", "healthcheck",
                    "shell", "as"
                ],
                types: [],
                caseInsensitiveKeywords: true,
                slashComments: false, hashComments: true, dashDashComments: false,
                blockComments: false, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: false, atAttributes: false, hashDirectives: false,
                dollarVariables: true, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .makefile:
            return LanguageRules(
                keywords: [
                    "ifeq", "ifneq", "ifdef", "ifndef", "else", "endif", "include", "define",
                    "endef", "export", "unexport", "override", "phony"
                ],
                types: [],
                caseInsensitiveKeywords: false,
                slashComments: false, hashComments: true, dashDashComments: false,
                blockComments: false, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: true, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: false, atAttributes: false, hashDirectives: false,
                dollarVariables: true, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        case .latex:
            return LanguageRules(
                keywords: ["begin", "end", "section", "subsection", "usepackage", "documentclass", "newcommand", "label", "ref", "cite"],
                types: [],
                caseInsensitiveKeywords: false,
                slashComments: false, hashComments: false, dashDashComments: false,
                blockComments: false, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: false, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: false, atAttributes: false, hashDirectives: false,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )

        default:
            return LanguageRules(
                keywords: [], types: [], caseInsensitiveKeywords: false,
                slashComments: false, hashComments: false, dashDashComments: false,
                blockComments: false, nestedBlockComments: false,
                tripleDoubleQuotes: false, tripleSingleQuotes: false,
                singleQuoteStrings: false, sqlEscapedSingleQuotes: false,
                backtickStrings: false, rustLifetimes: false,
                pascalCaseTypes: false, atAttributes: false, hashDirectives: false,
                dollarVariables: false, rubySymbols: false, rOperators: false,
                pythonStringPrefixes: false
            )
        }
    }

    private static func tokenizeGeneral(
        _ code: String,
        language: CodeLanguage,
        state: inout LexerState
    ) -> [CodeToken] {
        let rule = rules(for: language)
        var tokens: [CodeToken] = []
        var i = code.startIndex
        let end = code.endIndex
        var prevNonSpaceChar: Character? = nil

        while i < end {
            switch state {
            case .blockComment(var depth):
                let start = i
                while i < end {
                    if rule.nestedBlockComments && hasPrefix(code, at: i, "/*") {
                        depth += 1
                        i = advance(code, i, by: 2)
                    } else if hasPrefix(code, at: i, "*/") {
                        depth -= 1
                        i = advance(code, i, by: 2)
                        if depth <= 0 {
                            state = .normal
                            break
                        }
                    } else {
                        i = code.index(after: i)
                    }
                }
                if state != .normal {
                    state = .blockComment(depth: depth)
                }
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue

            case .tripleQuote(let quote):
                let start = i
                let delimiter = String(repeating: quote, count: 3)
                while i < end {
                    if code[i] == "\\" {
                        i = code.index(after: i)
                        if i < end { i = code.index(after: i) }
                        continue
                    }
                    if hasPrefix(code, at: i, delimiter) {
                        i = advance(code, i, by: 3)
                        state = .normal
                        break
                    }
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .string, range: start..<i))
                continue

            case .htmlComment:
                state = .normal
            case .normal:
                break
            }

            let ch = code[i]

            if ch == " " || ch == "\t" || ch == "\r" || ch == "\n" {
                if ch == "\n" { prevNonSpaceChar = nil }
                i = code.index(after: i)
                continue
            }

            // LaTeX `%` comments and `\command`
            if language == .latex {
                if ch == "%" {
                    let start = i
                    i = advanceToLineEnd(code, from: i)
                    tokens.append(CodeToken(kind: .comment, range: start..<i))
                    continue
                }
                if ch == "\\" {
                    let start = i
                    i = code.index(after: i)
                    while i < end && (code[i].isLetter || code[i] == "*") {
                        i = code.index(after: i)
                    }
                    tokens.append(CodeToken(kind: .keyword, range: start..<i))
                    continue
                }
            }

            // Block comment `/* ... */`
            if rule.blockComments && hasPrefix(code, at: i, "/*") {
                let start = i
                var depth = 1
                i = advance(code, i, by: 2)
                while i < end && depth > 0 {
                    if rule.nestedBlockComments && hasPrefix(code, at: i, "/*") {
                        depth += 1
                        i = advance(code, i, by: 2)
                    } else if hasPrefix(code, at: i, "*/") {
                        depth -= 1
                        i = advance(code, i, by: 2)
                    } else {
                        i = code.index(after: i)
                    }
                }
                if depth > 0 {
                    state = .blockComment(depth: depth)
                }
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }

            // Line comments: `//`, `#`, `--`
            if rule.slashComments && hasPrefix(code, at: i, "//") {
                let start = i
                i = advanceToLineEnd(code, from: i)
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }
            if rule.hashComments && ch == "#" {
                let start = i
                i = advanceToLineEnd(code, from: i)
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }
            if rule.dashDashComments && hasPrefix(code, at: i, "--") {
                let start = i
                i = advanceToLineEnd(code, from: i)
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }

            // Python prefixed strings (`f"..."`, `r'...'`, `rf"""..."""`)
            if rule.pythonStringPrefixes && isPythonStringPrefix(code, at: i) {
                let start = i
                while i < end && (code[i] != "\"" && code[i] != "'") {
                    i = code.index(after: i)
                }
                let quote = code[i]
                i = scanQuotedString(
                    code,
                    from: i,
                    quote: quote,
                    allowTriple: quote == "\"" ? rule.tripleDoubleQuotes : rule.tripleSingleQuotes,
                    sqlEscaped: false,
                    state: &state
                )
                tokens.append(CodeToken(kind: .string, range: start..<i))
                prevNonSpaceChar = quote
                continue
            }

            // Double-quoted strings (including triple quotes)
            if ch == "\"" {
                let start = i
                i = scanQuotedString(
                    code,
                    from: i,
                    quote: "\"",
                    allowTriple: rule.tripleDoubleQuotes,
                    sqlEscaped: false,
                    state: &state
                )
                tokens.append(CodeToken(kind: .string, range: start..<i))
                prevNonSpaceChar = "\""
                continue
            }

            // Single-quoted strings or Rust lifetimes
            if ch == "'" && (rule.singleQuoteStrings || rule.rustLifetimes) {
                let start = i
                if rule.rustLifetimes, let lifetimeEnd = scanRustLifetime(code, from: i) {
                    i = lifetimeEnd
                    tokens.append(CodeToken(kind: .type, range: start..<i))
                    prevNonSpaceChar = "a"
                    continue
                }
                if rule.singleQuoteStrings {
                    i = scanQuotedString(
                        code,
                        from: i,
                        quote: "'",
                        allowTriple: rule.tripleSingleQuotes,
                        sqlEscaped: rule.sqlEscapedSingleQuotes,
                        state: &state
                    )
                    tokens.append(CodeToken(kind: .string, range: start..<i))
                    prevNonSpaceChar = "'"
                    continue
                }
            }

            // Backtick strings
            if rule.backtickStrings && ch == "`" {
                let start = i
                i = scanQuotedString(
                    code,
                    from: i,
                    quote: "`",
                    allowTriple: false,
                    sqlEscaped: false,
                    state: &state
                )
                tokens.append(CodeToken(kind: .string, range: start..<i))
                prevNonSpaceChar = "`"
                continue
            }

            // Decorators / attributes (`@MainActor`, `@property`, `@Override`)
            if rule.atAttributes && ch == "@" {
                let next = code.index(after: i)
                if next < end && isIdentStart(code[next]) {
                    let start = i
                    i = advanceIdentifier(code, from: next)
                    tokens.append(CodeToken(kind: .type, range: start..<i))
                    prevNonSpaceChar = "a"
                    continue
                }
            }

            // Preprocessor / compiler directives (`#include`, `#if`, `#[derive(...)]`)
            if rule.hashDirectives && ch == "#" {
                let next = code.index(after: i)
                if language == .rust && (hasPrefix(code, at: i, "#[") || hasPrefix(code, at: i, "#![")) {
                    let start = i
                    while i < end && code[i] != "]" && code[i] != "\n" {
                        i = code.index(after: i)
                    }
                    if i < end && code[i] == "]" { i = code.index(after: i) }
                    tokens.append(CodeToken(kind: .type, range: start..<i))
                    prevNonSpaceChar = "]"
                    continue
                }
                if next < end && isIdentStart(code[next]) {
                    let start = i
                    i = advanceIdentifier(code, from: next)
                    tokens.append(CodeToken(kind: .keyword, range: start..<i))
                    prevNonSpaceChar = "a"
                    continue
                }
            }

            // Shell / PHP / Makefile `$VAR` or `${VAR}` or `$(VAR)`
            if rule.dollarVariables && ch == "$" {
                let start = i
                let next = code.index(after: i)
                if next < end {
                    if code[next] == "{" || code[next] == "(" {
                        let close: Character = code[next] == "{" ? "}" : ")"
                        i = code.index(after: next)
                        while i < end && code[i] != close && code[i] != "\n" {
                            i = code.index(after: i)
                        }
                        if i < end && code[i] == close { i = code.index(after: i) }
                        tokens.append(CodeToken(kind: .property, range: start..<i))
                        prevNonSpaceChar = close
                        continue
                    } else if isIdentStart(code[next]) || code[next].isASCII && code[next].isNumber || "?@*#$!-".contains(code[next]) {
                        i = isIdentStart(code[next]) ? advanceIdentifier(code, from: next) : code.index(after: next)
                        tokens.append(CodeToken(kind: .property, range: start..<i))
                        prevNonSpaceChar = "a"
                        continue
                    }
                }
            }

            // R assignment & pipe operators (`<-`, `<<-`, `->`, `|>`, `%>%`)
            if rule.rOperators {
                if hasPrefix(code, at: i, "<<-") || hasPrefix(code, at: i, "%>%") {
                    let start = i
                    i = advance(code, i, by: 3)
                    tokens.append(CodeToken(kind: .keyword, range: start..<i))
                    prevNonSpaceChar = ">"
                    continue
                }
                if hasPrefix(code, at: i, "<-") || hasPrefix(code, at: i, "->") || hasPrefix(code, at: i, "|>") {
                    let start = i
                    i = advance(code, i, by: 2)
                    tokens.append(CodeToken(kind: .keyword, range: start..<i))
                    prevNonSpaceChar = ">"
                    continue
                }
                if ch == "$" {
                    let next = code.index(after: i)
                    if next < end && isIdentStart(code[next]) {
                        let start = next
                        i = advanceIdentifier(code, from: next)
                        tokens.append(CodeToken(kind: .property, range: start..<i))
                        prevNonSpaceChar = "a"
                        continue
                    }
                }
            }

            // Ruby symbols (`:symbol`)
            if rule.rubySymbols && ch == ":" && prevNonSpaceChar != ":" {
                let next = code.index(after: i)
                if next < end && isIdentStart(code[next]) {
                    let start = i
                    i = advanceIdentifier(code, from: next)
                    tokens.append(CodeToken(kind: .property, range: start..<i))
                    prevNonSpaceChar = "a"
                    continue
                }
            }

            // Numbers
            if isNumberStart(code, at: i) {
                let start = i
                i = advanceNumber(code, from: i)
                tokens.append(CodeToken(kind: .number, range: start..<i))
                prevNonSpaceChar = "0"
                continue
            }

            // Identifiers, keywords, types, and `.property` accesses
            if isIdentStart(ch) {
                let start = i
                i = advanceIdentifier(code, from: i)
                let word = String(code[start..<i])
                let lookup = rule.caseInsensitiveKeywords ? word.lowercased() : word

                if rule.keywords.contains(lookup) {
                    tokens.append(CodeToken(kind: .keyword, range: start..<i))
                } else if rule.types.contains(lookup) {
                    tokens.append(CodeToken(kind: .type, range: start..<i))
                } else if prevNonSpaceChar == "." {
                    tokens.append(CodeToken(kind: .property, range: start..<i))
                } else if rule.pascalCaseTypes && isPascalCaseType(word) {
                    tokens.append(CodeToken(kind: .type, range: start..<i))
                }
                prevNonSpaceChar = "a"
                continue
            }

            prevNonSpaceChar = ch
            i = code.index(after: i)
        }

        return tokens
    }

    // MARK: - JSON / JSONL Lexer

    private static func tokenizeJSON(_ code: String) -> [CodeToken] {
        var tokens: [CodeToken] = []
        var i = code.startIndex
        let end = code.endIndex
        var dummyState: LexerState = .normal

        while i < end {
            let ch = code[i]
            if ch == "\"" {
                let start = i
                i = scanQuotedString(code, from: i, quote: "\"", allowTriple: false, sqlEscaped: false, state: &dummyState)
                // Look ahead past horizontal whitespace for `:` -> JSON object key!
                var probe = i
                while probe < end && (code[probe] == " " || code[probe] == "\t") {
                    probe = code.index(after: probe)
                }
                let kind: CodeTokenKind = (probe < end && code[probe] == ":") ? .property : .string
                tokens.append(CodeToken(kind: kind, range: start..<i))
                continue
            }

            if (ch == "-" && code.index(after: i) < end && isASCIIDigit(code[code.index(after: i)])) || isASCIIDigit(ch) {
                let start = i
                if ch == "-" { i = code.index(after: i) }
                i = advanceNumber(code, from: i)
                tokens.append(CodeToken(kind: .number, range: start..<i))
                continue
            }

            if ch.isLetter {
                let start = i
                while i < end && code[i].isLetter {
                    i = code.index(after: i)
                }
                let word = code[start..<i]
                if word == "true" || word == "false" || word == "null" {
                    tokens.append(CodeToken(kind: .keyword, range: start..<i))
                }
                continue
            }

            i = code.index(after: i)
        }
        return tokens
    }

    // MARK: - YAML Lexer

    private static func tokenizeYAML(_ code: String) -> [CodeToken] {
        var tokens: [CodeToken] = []
        var i = code.startIndex
        let end = code.endIndex
        var atLineStart = true
        var sawColonOnLine = false
        var dummyState: LexerState = .normal

        while i < end {
            let ch = code[i]
            if ch == "\n" {
                atLineStart = true
                sawColonOnLine = false
                i = code.index(after: i)
                continue
            }
            if ch == " " || ch == "\t" || ch == "\r" {
                i = code.index(after: i)
                continue
            }
            if ch == "#" {
                let start = i
                i = advanceToLineEnd(code, from: i)
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }
            if atLineStart && ch == "-" {
                let next = code.index(after: i)
                if next < end && (code[next] == " " || code[next] == "\t") {
                    i = code.index(after: next)
                    continue
                }
            }
            if atLineStart && !sawColonOnLine && ch != "\"" && ch != "'" {
                if let colonIdx = findYAMLKeyColon(in: code, from: i) {
                    tokens.append(CodeToken(kind: .property, range: i..<colonIdx))
                    i = code.index(after: colonIdx)
                    atLineStart = false
                    sawColonOnLine = true
                    continue
                }
            }
            atLineStart = false

            if ch == "\"" || ch == "'" {
                let start = i
                i = scanQuotedString(code, from: i, quote: ch, allowTriple: false, sqlEscaped: false, state: &dummyState)
                var probe = i
                while probe < end && (code[probe] == " " || code[probe] == "\t") {
                    probe = code.index(after: probe)
                }
                let kind: CodeTokenKind = (!sawColonOnLine && probe < end && code[probe] == ":") ? .property : .string
                if kind == .property { sawColonOnLine = true }
                tokens.append(CodeToken(kind: kind, range: start..<i))
                continue
            }

            if (ch == "&" || ch == "*" || ch == "!") && code.index(after: i) < end {
                let start = i
                i = code.index(after: i)
                while i < end && !code[i].isWhitespace {
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .type, range: start..<i))
                continue
            }

            if isNumberStart(code, at: i) || (ch == "-" && code.index(after: i) < end && isASCIIDigit(code[code.index(after: i)])) {
                let start = i
                if ch == "-" { i = code.index(after: i) }
                let afterNum = advanceNumber(code, from: i)
                if afterNum == end || code[afterNum].isWhitespace || ",]}#".contains(code[afterNum]) {
                    i = afterNum
                    tokens.append(CodeToken(kind: .number, range: start..<i))
                    continue
                }
                i = start
            }

            if isIdentStart(ch) || ch == "~" {
                let start = i
                i = ch == "~" ? code.index(after: i) : advanceIdentifier(code, from: i)
                let word = code[start..<i].lowercased()
                if word == "true" || word == "false" || word == "null" || word == "~" || word == "yes" || word == "no" {
                    if i == end || code[i].isWhitespace || ",]}#".contains(code[i]) {
                        tokens.append(CodeToken(kind: .keyword, range: start..<i))
                    }
                }
                continue
            }

            if ch == ":" { sawColonOnLine = true }
            i = code.index(after: i)
        }
        return tokens
    }

    private static func findYAMLKeyColon(in code: String, from start: String.Index) -> String.Index? {
        var cursor = start
        let end = code.endIndex
        while cursor < end {
            let ch = code[cursor]
            if ch == "\n" || ch == "#" { return nil }
            if ch == ":" {
                let next = code.index(after: cursor)
                if next == end || code[next] == " " || code[next] == "\t" || code[next] == "\n" || code[next] == "\r" {
                    return cursor > start ? cursor : nil
                }
            }
            if ch == "\"" || ch == "'" || ch == "{" || ch == "[" { return nil }
            cursor = code.index(after: cursor)
        }
        return nil
    }

    // MARK: - TOML Lexer

    private static func tokenizeTOML(_ code: String, state: inout LexerState) -> [CodeToken] {
        var tokens: [CodeToken] = []
        var i = code.startIndex
        let end = code.endIndex
        var atLineStart = true
        var sawEquals = false

        while i < end {
            if case .tripleQuote(let quote) = state {
                let start = i
                let delim = String(repeating: quote, count: 3)
                while i < end {
                    if code[i] == "\\" && quote == "\"" {
                        i = code.index(after: i)
                        if i < end { i = code.index(after: i) }
                        continue
                    }
                    if hasPrefix(code, at: i, delim) {
                        i = advance(code, i, by: 3)
                        state = .normal
                        break
                    }
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .string, range: start..<i))
                atLineStart = false
                continue
            }

            let ch = code[i]
            if ch == "\n" {
                atLineStart = true
                sawEquals = false
                i = code.index(after: i)
                continue
            }
            if ch == " " || ch == "\t" || ch == "\r" {
                i = code.index(after: i)
                continue
            }
            if ch == "#" {
                let start = i
                i = advanceToLineEnd(code, from: i)
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }
            if atLineStart && ch == "[" {
                let start = i
                while i < end && code[i] != "\n" && code[i] != "#" {
                    if code[i] == "]" {
                        i = code.index(after: i)
                        if i < end && code[i] == "]" { i = code.index(after: i) }
                        break
                    }
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .tag, range: start..<i))
                atLineStart = false
                continue
            }
            if atLineStart && !sawEquals && ch != "\"" && ch != "'" {
                var probe = i
                while probe < end && (code[probe].isLetter || code[probe].isNumber || "_-.".contains(code[probe])) {
                    probe = code.index(after: probe)
                }
                var afterKey = probe
                while afterKey < end && (code[afterKey] == " " || code[afterKey] == "\t") {
                    afterKey = code.index(after: afterKey)
                }
                if probe > i && afterKey < end && code[afterKey] == "=" {
                    tokens.append(CodeToken(kind: .property, range: i..<probe))
                    i = code.index(after: afterKey)
                    atLineStart = false
                    sawEquals = true
                    continue
                }
            }
            atLineStart = false

            if ch == "\"" || ch == "'" {
                let start = i
                i = scanQuotedString(code, from: i, quote: ch, allowTriple: true, sqlEscaped: false, state: &state)
                tokens.append(CodeToken(kind: .string, range: start..<i))
                continue
            }
            if isNumberStart(code, at: i) || (ch == "-" && code.index(after: i) < end && isASCIIDigit(code[code.index(after: i)])) {
                let start = i
                if ch == "-" { i = code.index(after: i) }
                while i < end && (isASCIIDigit(code[i]) || "._+-:TZxXbBoOeE".contains(code[i])) {
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .number, range: start..<i))
                continue
            }
            if isIdentStart(ch) {
                let start = i
                i = advanceIdentifier(code, from: i)
                let word = code[start..<i]
                if word == "true" || word == "false" {
                    tokens.append(CodeToken(kind: .keyword, range: start..<i))
                }
                continue
            }
            if ch == "=" { sawEquals = true }
            i = code.index(after: i)
        }
        return tokens
    }

    // MARK: - INI / Config Lexer

    private static func tokenizeINI(_ code: String) -> [CodeToken] {
        var tokens: [CodeToken] = []
        var i = code.startIndex
        let end = code.endIndex
        var atLineStart = true
        var dummyState: LexerState = .normal

        while i < end {
            let ch = code[i]
            if ch == "\n" {
                atLineStart = true
                i = code.index(after: i)
                continue
            }
            if ch == " " || ch == "\t" || ch == "\r" {
                i = code.index(after: i)
                continue
            }
            if ch == "#" || (atLineStart && ch == ";") {
                let start = i
                i = advanceToLineEnd(code, from: i)
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }
            if atLineStart && ch == "[" {
                let start = i
                while i < end && code[i] != "]" && code[i] != "\n" {
                    i = code.index(after: i)
                }
                if i < end && code[i] == "]" { i = code.index(after: i) }
                tokens.append(CodeToken(kind: .tag, range: start..<i))
                atLineStart = false
                continue
            }
            if atLineStart {
                var probe = i
                while probe < end && code[probe] != "=" && code[probe] != "\n" && code[probe] != "#" {
                    probe = code.index(after: probe)
                }
                if probe > i && probe < end && code[probe] == "=" {
                    var keyEnd = probe
                    while keyEnd > i && (code[code.index(before: keyEnd)] == " " || code[code.index(before: keyEnd)] == "\t") {
                        keyEnd = code.index(before: keyEnd)
                    }
                    if keyEnd > i {
                        tokens.append(CodeToken(kind: .property, range: i..<keyEnd))
                    }
                    i = code.index(after: probe)
                    atLineStart = false
                    continue
                }
            }
            atLineStart = false

            if ch == "\"" || ch == "'" {
                let start = i
                i = scanQuotedString(code, from: i, quote: ch, allowTriple: false, sqlEscaped: false, state: &dummyState)
                tokens.append(CodeToken(kind: .string, range: start..<i))
                continue
            }
            if isNumberStart(code, at: i) {
                let start = i
                i = advanceNumber(code, from: i)
                tokens.append(CodeToken(kind: .number, range: start..<i))
                continue
            }
            if isIdentStart(ch) {
                let start = i
                i = advanceIdentifier(code, from: i)
                let word = code[start..<i].lowercased()
                if word == "true" || word == "false" || word == "yes" || word == "no" {
                    tokens.append(CodeToken(kind: .keyword, range: start..<i))
                }
                continue
            }
            i = code.index(after: i)
        }
        return tokens
    }

    // MARK: - HTML / XML Lexer

    private static func tokenizeMarkup(_ code: String, state: inout LexerState) -> [CodeToken] {
        var tokens: [CodeToken] = []
        var i = code.startIndex
        let end = code.endIndex
        var dummyState: LexerState = .normal

        while i < end {
            if state == .htmlComment {
                let start = i
                while i < end {
                    if hasPrefix(code, at: i, "-->") {
                        i = advance(code, i, by: 3)
                        state = .normal
                        break
                    }
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }

            if hasPrefix(code, at: i, "<!--") {
                let start = i
                i = advance(code, i, by: 4)
                var closed = false
                while i < end {
                    if hasPrefix(code, at: i, "-->") {
                        i = advance(code, i, by: 3)
                        closed = true
                        break
                    }
                    i = code.index(after: i)
                }
                if !closed { state = .htmlComment }
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }

            if hasPrefix(code, at: i, "<!") || hasPrefix(code, at: i, "<?") {
                let start = i
                while i < end && code[i] != ">" {
                    i = code.index(after: i)
                }
                if i < end { i = code.index(after: i) }
                tokens.append(CodeToken(kind: .type, range: start..<i))
                continue
            }

            if code[i] == "<" {
                i = code.index(after: i)
                if i < end && code[i] == "/" {
                    i = code.index(after: i)
                }
                if i < end && (code[i].isLetter || code[i] == "_") {
                    let tagStart = i
                    while i < end && (code[i].isLetter || code[i].isNumber || ":-_.".contains(code[i])) {
                        i = code.index(after: i)
                    }
                    tokens.append(CodeToken(kind: .tag, range: tagStart..<i))

                    // Scan attributes inside tag until `>`
                    while i < end && code[i] != ">" {
                        let ch = code[i]
                        if ch == "\"" || ch == "'" {
                            let valStart = i
                            i = scanQuotedString(code, from: i, quote: ch, allowTriple: false, sqlEscaped: false, state: &dummyState)
                            tokens.append(CodeToken(kind: .string, range: valStart..<i))
                        } else if ch.isLetter || ch == "_" || ch == ":" {
                            let attrStart = i
                            while i < end && (code[i].isLetter || code[i].isNumber || "-_:.".contains(code[i])) {
                                i = code.index(after: i)
                            }
                            tokens.append(CodeToken(kind: .property, range: attrStart..<i))
                        } else {
                            i = code.index(after: i)
                        }
                    }
                    if i < end && code[i] == ">" { i = code.index(after: i) }
                    continue
                }
                continue
            }

            i = code.index(after: i)
        }
        return tokens
    }

    // MARK: - CSS Lexer

    private static func tokenizeCSS(_ code: String, state: inout LexerState) -> [CodeToken] {
        var tokens: [CodeToken] = []
        var i = code.startIndex
        let end = code.endIndex
        var dummyState: LexerState = .normal

        while i < end {
            if case .blockComment = state {
                let start = i
                while i < end {
                    if hasPrefix(code, at: i, "*/") {
                        i = advance(code, i, by: 2)
                        state = .normal
                        break
                    }
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }

            let ch = code[i]
            if hasPrefix(code, at: i, "/*") {
                let start = i
                i = advance(code, i, by: 2)
                var closed = false
                while i < end {
                    if hasPrefix(code, at: i, "*/") {
                        i = advance(code, i, by: 2)
                        closed = true
                        break
                    }
                    i = code.index(after: i)
                }
                if !closed { state = .blockComment(depth: 1) }
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }
            if hasPrefix(code, at: i, "//") {
                let start = i
                i = advanceToLineEnd(code, from: i)
                tokens.append(CodeToken(kind: .comment, range: start..<i))
                continue
            }
            if ch == "\"" || ch == "'" {
                let start = i
                i = scanQuotedString(code, from: i, quote: ch, allowTriple: false, sqlEscaped: false, state: &dummyState)
                tokens.append(CodeToken(kind: .string, range: start..<i))
                continue
            }
            if ch == "@" {
                let start = i
                i = code.index(after: i)
                while i < end && (code[i].isLetter || code[i].isNumber || code[i] == "-") {
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .keyword, range: start..<i))
                continue
            }
            if ch == "#" {
                let start = i
                i = code.index(after: i)
                while i < end && code[i].isHexDigit {
                    i = code.index(after: i)
                }
                let hexLen = code.distance(from: code.index(after: start), to: i)
                if hexLen == 3 || hexLen == 4 || hexLen == 6 || hexLen == 8 {
                    tokens.append(CodeToken(kind: .number, range: start..<i))
                } else {
                    while i < end && (code[i].isLetter || code[i].isNumber || "_-".contains(code[i])) {
                        i = code.index(after: i)
                    }
                    tokens.append(CodeToken(kind: .tag, range: start..<i))
                }
                continue
            }
            if isNumberStart(code, at: i) {
                let start = i
                i = advanceNumber(code, from: i)
                while i < end && (code[i].isLetter || code[i] == "%") {
                    i = code.index(after: i)
                }
                tokens.append(CodeToken(kind: .number, range: start..<i))
                continue
            }
            if ch == "." {
                let next = code.index(after: i)
                if next < end && (code[next].isLetter || code[next] == "_" || code[next] == "-") {
                    let start = i
                    i = next
                    while i < end && (code[i].isLetter || code[i].isNumber || "_-".contains(code[i])) {
                        i = code.index(after: i)
                    }
                    tokens.append(CodeToken(kind: .type, range: start..<i))
                    continue
                }
            }
            if ch.isLetter || ch == "-" || ch == "_" {
                let start = i
                while i < end && (code[i].isLetter || code[i].isNumber || "-_".contains(code[i])) {
                    i = code.index(after: i)
                }
                var probe = i
                while probe < end && (code[probe] == " " || code[probe] == "\t") {
                    probe = code.index(after: probe)
                }
                if probe < end && code[probe] == ":" {
                    let afterColon = code.index(after: probe)
                    if afterColon == end || code[afterColon] != ":" {
                        tokens.append(CodeToken(kind: .property, range: start..<i))
                        continue
                    }
                }
                continue
            }
            i = code.index(after: i)
        }
        return tokens
    }

    // MARK: - Raw Markdown Source Lexer

    private static func tokenizeMarkdownSource(_ code: String) -> [CodeToken] {
        var tokens: [CodeToken] = []
        let end = code.endIndex
        var lineStart = code.startIndex

        while lineStart < end {
            let lineEnd = code[lineStart..<end].firstIndex(of: "\n") ?? end
            let line = code[lineStart..<lineEnd]
            let trimmedLead = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmedLead.hasPrefix("#") {
                tokens.append(CodeToken(kind: .tag, range: trimmedLead.startIndex..<lineEnd))
            } else if trimmedLead.hasPrefix("```") || trimmedLead.hasPrefix("~~~") {
                tokens.append(CodeToken(kind: .comment, range: trimmedLead.startIndex..<lineEnd))
            } else if trimmedLead.hasPrefix(">") {
                tokens.append(CodeToken(kind: .keyword, range: trimmedLead.startIndex..<code.index(after: trimmedLead.startIndex)))
            } else if trimmedLead.hasPrefix("- ") || trimmedLead.hasPrefix("* ") || trimmedLead.hasPrefix("+ ") {
                tokens.append(CodeToken(kind: .keyword, range: trimmedLead.startIndex..<code.index(after: trimmedLead.startIndex)))
            } else {
                // Inline backticks on ordinary lines
                var cursor = lineStart
                while cursor < lineEnd {
                    if code[cursor] == "`" {
                        let start = cursor
                        cursor = code.index(after: cursor)
                        while cursor < lineEnd && code[cursor] != "`" {
                            cursor = code.index(after: cursor)
                        }
                        if cursor < lineEnd { cursor = code.index(after: cursor) }
                        tokens.append(CodeToken(kind: .string, range: start..<cursor))
                    } else {
                        cursor = code.index(after: cursor)
                    }
                }
            }
            lineStart = lineEnd < end ? code.index(after: lineEnd) : end
        }
        return tokens
    }

    // MARK: - Scanner Primitives

    private static func hasPrefix(_ s: String, at index: String.Index, _ prefix: String) -> Bool {
        s[index...].hasPrefix(prefix)
    }

    private static func advance(_ s: String, _ index: String.Index, by count: Int) -> String.Index {
        s.index(index, offsetBy: count, limitedBy: s.endIndex) ?? s.endIndex
    }

    private static func advanceToLineEnd(_ s: String, from index: String.Index) -> String.Index {
        s[index...].firstIndex(of: "\n") ?? s.endIndex
    }

    private static func isIdentStart(_ ch: Character) -> Bool {
        ch.isLetter || ch == "_"
    }

    private static func isIdentContinue(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func isASCIIDigit(_ ch: Character) -> Bool {
        ch.isASCII && ch.isNumber
    }

    private static func advanceIdentifier(_ s: String, from index: String.Index) -> String.Index {
        var cursor = index
        while cursor < s.endIndex && isIdentContinue(s[cursor]) {
            cursor = s.index(after: cursor)
        }
        return cursor
    }

    private static func isNumberStart(_ s: String, at index: String.Index) -> Bool {
        let ch = s[index]
        if isASCIIDigit(ch) { return true }
        if ch == "." {
            let next = s.index(after: index)
            return next < s.endIndex && isASCIIDigit(s[next])
        }
        return false
    }

    private static func advanceNumber(_ s: String, from index: String.Index) -> String.Index {
        var cursor = index
        let end = s.endIndex
        if s[cursor] == "0" {
            let next = s.index(after: cursor)
            if next < end && "xXbBoO".contains(s[next]) {
                cursor = s.index(after: next)
                while cursor < end && (s[cursor].isHexDigit || s[cursor] == "_") {
                    cursor = s.index(after: cursor)
                }
                return cursor
            }
        }
        while cursor < end && (isASCIIDigit(s[cursor]) || s[cursor] == "_") {
            cursor = s.index(after: cursor)
        }
        if cursor < end && s[cursor] == "." {
            let afterDot = s.index(after: cursor)
            if afterDot < end && isASCIIDigit(s[afterDot]) {
                cursor = afterDot
                while cursor < end && (isASCIIDigit(s[cursor]) || s[cursor] == "_") {
                    cursor = s.index(after: cursor)
                }
            }
        }
        if cursor < end && (s[cursor] == "e" || s[cursor] == "E") {
            let afterE = s.index(after: cursor)
            if afterE < end {
                var expCursor = afterE
                if s[expCursor] == "+" || s[expCursor] == "-" {
                    expCursor = s.index(after: expCursor)
                }
                if expCursor < end && isASCIIDigit(s[expCursor]) {
                    cursor = expCursor
                    while cursor < end && (isASCIIDigit(s[cursor]) || s[cursor] == "_") {
                        cursor = s.index(after: cursor)
                    }
                }
            }
        }
        // Optional numeric suffix like `42L`, `10u32`, `3.14f`
        while cursor < end && (s[cursor] == "L" || s[cursor] == "l" || s[cursor] == "u" || s[cursor] == "U" || s[cursor] == "f" || s[cursor] == "F") {
            cursor = s.index(after: cursor)
        }
        return cursor
    }

    private static func scanQuotedString(
        _ code: String,
        from start: String.Index,
        quote: Character,
        allowTriple: Bool,
        sqlEscaped: Bool,
        state: inout LexerState
    ) -> String.Index {
        let end = code.endIndex
        if allowTriple {
            let delim = String(repeating: quote, count: 3)
            if hasPrefix(code, at: start, delim) {
                var cursor = advance(code, start, by: 3)
                while cursor < end {
                    if code[cursor] == "\\" {
                        cursor = code.index(after: cursor)
                        if cursor < end { cursor = code.index(after: cursor) }
                        continue
                    }
                    if hasPrefix(code, at: cursor, delim) {
                        return advance(code, cursor, by: 3)
                    }
                    cursor = code.index(after: cursor)
                }
                state = .tripleQuote(quote)
                return end
            }
        }

        var cursor = code.index(after: start)
        while cursor < end {
            let ch = code[cursor]
            if ch == "\n" && quote != "`" {
                return cursor
            }
            if !sqlEscaped && ch == "\\" {
                cursor = code.index(after: cursor)
                if cursor < end && code[cursor] != "\n" {
                    cursor = code.index(after: cursor)
                }
                continue
            }
            if ch == quote {
                let after = code.index(after: cursor)
                if sqlEscaped && after < end && code[after] == quote {
                    cursor = code.index(after: after)
                    continue
                }
                return after
            }
            cursor = code.index(after: cursor)
        }
        return end
    }

    private static func scanRustLifetime(_ code: String, from start: String.Index) -> String.Index? {
        let end = code.endIndex
        let next = code.index(after: start)
        guard next < end && isIdentStart(code[next]) else { return nil }
        let identEnd = advanceIdentifier(code, from: next)
        if identEnd < end && code[identEnd] == "'" {
            // Single-character literal like `'a'`
            return nil
        }
        return identEnd
    }

    private static func isPythonStringPrefix(_ code: String, at index: String.Index) -> Bool {
        var cursor = index
        var count = 0
        while cursor < code.endIndex && count < 2 && "fFrRbBuU".contains(code[cursor]) {
            cursor = code.index(after: cursor)
            count += 1
        }
        return count > 0 && cursor < code.endIndex && (code[cursor] == "\"" || code[cursor] == "'")
    }

    private static func isPascalCaseType(_ word: String) -> Bool {
        guard word.count >= 2, let first = word.first, first.isUppercase, first.isASCII else {
            return false
        }
        // Avoid highlighting ALL_CAPS constants as types.
        return word.dropFirst().contains { $0.isLowercase }
    }
}
