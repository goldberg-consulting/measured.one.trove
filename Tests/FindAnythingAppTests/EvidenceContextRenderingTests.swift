import FindAnythingCore
import SwiftUI
import XCTest
@testable import FindAnythingApp

final class EvidenceContextRenderingTests: XCTestCase {
    // MARK: - Language Detection (File Extensions & Filenames)

    func testDetectsProgrammingLanguagesFromExtensionsAndFilenames() {
        let cases: [(ext: String, expected: CodeLanguage, displayName: String)] = [
            ("swift", .swift, "Swift"),
            ("py", .python, "Python"),
            ("js", .javascript, "JavaScript"),
            ("jsx", .jsx, "JSX"),
            ("ts", .typescript, "TypeScript"),
            ("tsx", .tsx, "TSX"),
            ("json", .json, "JSON"),
            ("jsonl", .jsonl, "JSONL"),
            ("sql", .sql, "SQL"),
            ("sh", .shell, "Shell"),
            ("zsh", .shell, "Shell"),
            ("bash", .shell, "Shell"),
            ("rs", .rust, "Rust"),
            ("go", .go, "Go"),
            ("rb", .ruby, "Ruby"),
            ("c", .c, "C"),
            ("h", .c, "C"),
            ("cpp", .cpp, "C++"),
            ("hpp", .cpp, "C++"),
            ("r", .r, "R"),
            ("R", .r, "R"),
            ("yaml", .yaml, "YAML"),
            ("yml", .yaml, "YAML"),
            ("toml", .toml, "TOML"),
            ("html", .html, "HTML"),
            ("xml", .xml, "XML"),
            ("css", .css, "CSS"),
            ("md", .markdown, "Markdown"),
            (".PY", .python, "Python")
        ]

        for item in cases {
            let detected = CodeLanguage.detect(fileExtension: item.ext)
            XCTAssertEqual(detected, item.expected, "Expected extension '\(item.ext)' to detect \(item.expected)")
            XCTAssertEqual(detected?.displayName, item.displayName)
        }

        // Filename fallbacks for extensionless and dotted files
        XCTAssertEqual(CodeLanguage.detect(fileExtension: "", filename: "Dockerfile"), .dockerfile)
        XCTAssertEqual(CodeLanguage.detect(fileExtension: "", filename: "Makefile"), .makefile)
        XCTAssertEqual(CodeLanguage.detect(fileExtension: "", filename: "Gemfile"), .ruby)
        XCTAssertEqual(CodeLanguage.detect(fileExtension: "", filename: ".zshrc"), .shell)
        XCTAssertEqual(CodeLanguage.detect(fileExtension: "", filename: "analysis.R"), .r)

        // Folders and non-code document formats return nil
        XCTAssertNil(CodeLanguage.detect(fileExtension: "swift", filename: "pkg.swift", isFolder: true))
        XCTAssertNil(CodeLanguage.detect(fileExtension: "pdf"))
        XCTAssertNil(CodeLanguage.detect(fileExtension: "docx"))
        XCTAssertNil(CodeLanguage.detect(fileExtension: "txt"))
        XCTAssertNil(CodeLanguage.detect(fileExtension: "csv"))

        // Markdown is not classified as a raw source code file (it uses Rendered/Raw reader modes)
        XCTAssertFalse(CodeLanguage.isSourceCodeFile(fileExtension: "md"))
        XCTAssertTrue(CodeLanguage.isSourceCodeFile(fileExtension: "py"))
        XCTAssertTrue(CodeLanguage.isSourceCodeFile(fileExtension: "R"))
        XCTAssertTrue(CodeLanguage.isSourceCodeFile(fileExtension: "sql"))
    }

    func testDetectsProgrammingLanguagesFromMarkdownFenceInfoStrings() {
        let cases: [(info: String?, expected: CodeLanguage?)] = [
            ("python", .python),
            ("py", .python),
            ("python3", .python),
            ("swift", .swift),
            ("ts title=app.ts", .typescript),
            ("tsx", .tsx),
            ("jsx", .jsx),
            ("javascript", .javascript),
            ("{.python}", .python),
            ("{.r}", .r),
            ("R", .r),
            ("language-sql", .sql),
            ("postgresql", .sql),
            ("sh", .shell),
            ("bash", .shell),
            ("zsh", .shell),
            ("rust", .rust),
            ("golang", .go),
            ("ruby", .ruby),
            ("c++", .cpp),
            ("cpp", .cpp),
            ("json", .json),
            ("jsonl", .jsonl),
            ("yaml", .yaml),
            ("yml", .yaml),
            ("toml", .toml),
            ("html", .html),
            ("xml", .xml),
            ("css", .css),
            ("markdown", .markdown),
            ("   ", nil),
            (nil, nil),
            ("unknown-dsl", nil)
        ]

        for item in cases {
            XCTAssertEqual(
                CodeLanguage.detect(fenceInfo: item.info),
                item.expected,
                "Expected fence info '\(item.info ?? "nil")' to detect \(String(describing: item.expected))"
            )
        }
    }

    // MARK: - Markdown Passage Stitching

    func testStitchesContiguousMarkdownPassagesIntoOneUnifiedDocumentAndReunitesSplitBlocks() {
        let passages = [
            Passage(
                id: 10,
                text: "# Quarterly Report\nOverview of metrics.",
                location: "Quarterly Report · lines 1-3",
                line: 1
            ),
            Passage(
                id: 11,
                text: "## Model Code\n```python\ndef compute(values):\n    total = 0",
                location: "Model Code · lines 4-7",
                line: 4
            ),
            Passage(
                id: 12,
                text: "    for v in values:\n        total += v\n    return total\n```",
                location: "Model Code · lines 8-11",
                line: 8
            ),
            Passage(
                id: 13,
                text: "| Metric | Q1 |\n| --- | ---: |\n| Revenue | 120 |",
                location: "Model Code · lines 13-15",
                line: 13
            ),
            Passage(
                id: 14,
                text: "| Margin | 42 |",
                location: "Model Code · line 16",
                line: 16
            )
        ]

        let groups = PassageStitcher.stitchMarkdown(passages: passages, contiguousByDefault: true)
        XCTAssertEqual(groups.count, 1, "Contiguous Markdown passages should stitch into a single unified document group")

        let group = groups[0]
        XCTAssertEqual(group.startLine, 1)
        XCTAssertEqual(group.endLine, 16)
        XCTAssertEqual(group.lineRangeLabel, "Lines 1–16")
        XCTAssertNil(group.omittedLinesBefore)

        let attributedBlocks = MarkdownReaderSupport.parseAttributedBlocks(group.stitchedText)
        let blocks = attributedBlocks.map(\.block)

        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Quarterly Report"),
            .paragraph(text: "Overview of metrics."),
            .heading(level: 2, text: "Model Code"),
            .codeBlock(
                language: "python",
                code: "def compute(values):\n    total = 0\n    for v in values:\n        total += v\n    return total"
            ),
            .table(
                headers: ["Metric", "Q1"],
                alignments: [.leading, .trailing],
                rows: [
                    ["Revenue", "120"],
                    ["Margin", "42"]
                ]
            )
        ])

        // Matched-region attribution: the reunited code block intersects BOTH passage 11 and passage 12,
        // while the H1 heading belongs only to passage 10.
        let headingRange = attributedBlocks[0].lineRange
        let codeRange = attributedBlocks[3].lineRange
        XCTAssertTrue(group.intersects(passageID: 10, blockLineRange: headingRange))
        XCTAssertFalse(group.intersects(passageID: 12, blockLineRange: headingRange))
        XCTAssertTrue(group.intersects(passageID: 11, blockLineRange: codeRange))
        XCTAssertTrue(group.intersects(passageID: 12, blockLineRange: codeRange))
    }

    func testMarkdownStitcherSeparatesNonContiguousSearchClustersAndOrdersNeighbors() {
        // Simulates DocumentSearch returning [match, before, after] plus a distant second match.
        let passages = [
            Passage(id: 2, text: "## Architecture\nMatched section.", location: "Architecture · lines 10-11", line: 10),
            Passage(id: 1, text: "# Intro\nBefore context.", location: "Intro · lines 7-8", line: 7),
            Passage(id: 3, text: "After context line.", location: "Architecture · line 12", line: 12),
            Passage(id: 9, text: "## Appendix\nDistant match.", location: "Appendix · lines 95-96", line: 95)
        ]

        let groups = PassageStitcher.stitchMarkdown(passages: passages, contiguousByDefault: false)
        XCTAssertEqual(groups.count, 2)

        // First cluster is ordered 1 -> 2 -> 3 (lines 7..12) and stitched into one cohesive flow.
        XCTAssertEqual(groups[0].passages.map(\.id), [1, 2, 3])
        XCTAssertEqual(groups[0].startLine, 7)
        XCTAssertEqual(groups[0].endLine, 12)
        XCTAssertNil(groups[0].omittedLinesBefore)

        // Second cluster starts at line 95 with 82 omitted lines (lines 13..94).
        XCTAssertEqual(groups[1].passages.map(\.id), [9])
        XCTAssertEqual(groups[1].omittedLinesBefore, 82)
    }

    // MARK: - Code Passage Stitching & Indentation Preservation

    func testStitchesContiguousCodePassagesWithSequentialLineNumbersAndExactIndentation() {
        let passages = [
            Passage(
                id: 101,
                text: "def analyze(rows):\n    total = 0\n\tfor row in rows:",
                location: "Lines 10-12",
                line: 10
            ),
            Passage(
                id: 102,
                text: "        if row > 0:\n            total += row",
                location: "Lines 14-15",
                line: 14
            )
        ]

        let groups = PassageStitcher.stitchCode(passages: passages, contiguousByDefault: true)
        XCTAssertEqual(groups.count, 1)

        let group = groups[0]
        XCTAssertEqual(group.lineRangeLabel, "Lines 10–15")
        // Line 13 is restored as a blank separator line between line 12 and line 14.
        XCTAssertEqual(group.lines.map(\.lineNumber), [10, 11, 12, 13, 14, 15])
        XCTAssertEqual(group.lines.map(\.text), [
            "def analyze(rows):",
            "    total = 0",
            "\tfor row in rows:",
            "",
            "        if row > 0:",
            "            total += row"
        ])
        XCTAssertEqual(group.lines[0].isFirstLineOfPassage, true)
        XCTAssertEqual(group.lines[0].passageID, 101)
        XCTAssertEqual(group.lines[3].passageID, nil)
        XCTAssertEqual(group.lines[4].isFirstLineOfPassage, true)
        XCTAssertEqual(group.lines[4].passageID, 102)
    }

    func testCodeStitcherHandlesSameLineOverflowChunksWithoutDuplicateLineNumbers() {
        let passages = [
            Passage(id: 1, text: String(repeating: "a", count: 50), location: "Line 1", line: 1),
            Passage(id: 2, text: String(repeating: "b", count: 50), location: "Line 1", line: 1)
        ]

        let groups = PassageStitcher.stitchCode(passages: passages, contiguousByDefault: true)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].lines.map(\.lineNumber), [1, nil])
    }

    // MARK: - Syntax Highlighting Tokenization Across Languages

    func testTokenizesSwiftPythonSQLJSONRustRYAMLAndHTMLAccurately() {
        // Swift
        let swiftCode = "@MainActor func greet(_ name: String) -> Int {\n    // comment\n    return 42\n}"
        let swiftTokens = tokenTexts(swiftCode, language: .swift)
        XCTAssertTrue(swiftTokens.contains(where: { $0 == (.type, "@MainActor") }))
        XCTAssertTrue(swiftTokens.contains(where: { $0 == (.keyword, "func") }))
        XCTAssertTrue(swiftTokens.contains(where: { $0 == (.type, "String") }))
        XCTAssertTrue(swiftTokens.contains(where: { $0 == (.comment, "// comment") }))
        XCTAssertTrue(swiftTokens.contains(where: { $0 == (.keyword, "return") }))
        XCTAssertTrue(swiftTokens.contains(where: { $0 == (.number, "42") }))

        // Python
        let pyCode = "@dataclass\ndef run(df: DataFrame):\n    msg = f\"ok\" # note\n    return None"
        let pyTokens = tokenTexts(pyCode, language: .python)
        XCTAssertTrue(pyTokens.contains(where: { $0 == (.type, "@dataclass") }))
        XCTAssertTrue(pyTokens.contains(where: { $0 == (.keyword, "def") }))
        XCTAssertTrue(pyTokens.contains(where: { $0 == (.type, "DataFrame") }))
        XCTAssertTrue(pyTokens.contains(where: { $0 == (.string, "f\"ok\"") }))
        XCTAssertTrue(pyTokens.contains(where: { $0 == (.comment, "# note") }))
        XCTAssertTrue(pyTokens.contains(where: { $0 == (.keyword, "None") }))

        // SQL (case-insensitive keywords, escaped quotes, `--` comment)
        let sqlCode = "select u.id, count(*) as total from users u where u.name = 'O''Brien' -- filter"
        let sqlTokens = tokenTexts(sqlCode, language: .sql)
        XCTAssertTrue(sqlTokens.contains(where: { $0 == (.keyword, "select") }))
        XCTAssertTrue(sqlTokens.contains(where: { $0 == (.property, "id") }))
        XCTAssertTrue(sqlTokens.contains(where: { $0 == (.keyword, "from") }))
        XCTAssertTrue(sqlTokens.contains(where: { $0 == (.string, "'O''Brien'") }))
        XCTAssertTrue(sqlTokens.contains(where: { $0 == (.comment, "-- filter") }))

        // JSON (keys as .property, values as .string/.number/.keyword)
        let jsonCode = "{\"model\": \"trove\", \"score\": -0.95, \"ready\": true}"
        let jsonTokens = tokenTexts(jsonCode, language: .json)
        XCTAssertTrue(jsonTokens.contains(where: { $0 == (.property, "\"model\"") }))
        XCTAssertTrue(jsonTokens.contains(where: { $0 == (.string, "\"trove\"") }))
        XCTAssertTrue(jsonTokens.contains(where: { $0 == (.property, "\"score\"") }))
        XCTAssertTrue(jsonTokens.contains(where: { $0 == (.number, "-0.95") }))
        XCTAssertTrue(jsonTokens.contains(where: { $0 == (.keyword, "true") }))

        // Rust (distinguishes `'a` lifetime from `'x'` char literal)
        let rustCode = "fn first<'a>(s: &'a [u32]) -> char { 'x' }"
        let rustTokens = tokenTexts(rustCode, language: .rust)
        XCTAssertTrue(rustTokens.contains(where: { $0 == (.keyword, "fn") }))
        XCTAssertTrue(rustTokens.contains(where: { $0 == (.type, "'a") }))
        XCTAssertTrue(rustTokens.contains(where: { $0 == (.type, "u32") }))
        XCTAssertTrue(rustTokens.contains(where: { $0 == (.string, "'x'") }))

        // R (assignment, pipe, `$` column access, `#` comment)
        let rCode = "res <- df$revenue |> mean(na.rm = TRUE) # avg"
        let rTokens = tokenTexts(rCode, language: .r)
        XCTAssertTrue(rTokens.contains(where: { $0 == (.keyword, "<-") }))
        XCTAssertTrue(rTokens.contains(where: { $0 == (.property, "revenue") }))
        XCTAssertTrue(rTokens.contains(where: { $0 == (.keyword, "|>") }))
        XCTAssertTrue(rTokens.contains(where: { $0 == (.keyword, "TRUE") }))
        XCTAssertTrue(rTokens.contains(where: { $0 == (.comment, "# avg") }))

        // YAML & TOML
        let yamlCode = "server:\n  port: 8080\n  tls: true # enabled"
        let yamlTokens = tokenTexts(yamlCode, language: .yaml)
        XCTAssertTrue(yamlTokens.contains(where: { $0 == (.property, "server") }))
        XCTAssertTrue(yamlTokens.contains(where: { $0 == (.property, "port") }))
        XCTAssertTrue(yamlTokens.contains(where: { $0 == (.number, "8080") }))
        XCTAssertTrue(yamlTokens.contains(where: { $0 == (.keyword, "true") }))
        XCTAssertTrue(yamlTokens.contains(where: { $0 == (.comment, "# enabled") }))

        let tomlCode = "[package]\nname = \"trove\"\nworkers = 4"
        let tomlTokens = tokenTexts(tomlCode, language: .toml)
        XCTAssertTrue(tomlTokens.contains(where: { $0 == (.tag, "[package]") }))
        XCTAssertTrue(tomlTokens.contains(where: { $0 == (.property, "name") }))
        XCTAssertTrue(tomlTokens.contains(where: { $0 == (.string, "\"trove\"") }))
        XCTAssertTrue(tomlTokens.contains(where: { $0 == (.number, "4") }))

        // HTML & CSS
        let htmlCode = "<!-- nav --><div class=\"card\">Hi</div>"
        let htmlTokens = tokenTexts(htmlCode, language: .html)
        XCTAssertTrue(htmlTokens.contains(where: { $0 == (.comment, "<!-- nav -->") }))
        XCTAssertTrue(htmlTokens.contains(where: { $0 == (.tag, "div") }))
        XCTAssertTrue(htmlTokens.contains(where: { $0 == (.property, "class") }))
        XCTAssertTrue(htmlTokens.contains(where: { $0 == (.string, "\"card\"") }))

        let cssCode = "@media (min-width: 768px) { .card { color: #0f665e; } }"
        let cssTokens = tokenTexts(cssCode, language: .css)
        XCTAssertTrue(cssTokens.contains(where: { $0 == (.keyword, "@media") }))
        XCTAssertTrue(cssTokens.contains(where: { $0 == (.property, "min-width") }))
        XCTAssertTrue(cssTokens.contains(where: { $0 == (.number, "768px") }))
        XCTAssertTrue(cssTokens.contains(where: { $0 == (.type, ".card") }))
        XCTAssertTrue(cssTokens.contains(where: { $0 == (.property, "color") }))
        XCTAssertTrue(cssTokens.contains(where: { $0 == (.number, "#0f665e") }))
    }

    func testSyntaxHighlightingPreservesIndentationAndQueryMatchHighlights() {
        let code = "    def compute_revenue(items):\n\t    return \"Q1 revenue\" # forecast"
        let highlighted = CodeSyntaxHighlighter.highlight(
            code,
            language: .python,
            query: "revenue Q1",
            fontSize: 11.5
        )

        // Exact leading spaces, tabs, and newlines must be preserved verbatim.
        XCTAssertEqual(String(highlighted.characters), code)

        var matchedTexts: [String] = []
        var sawKeywordColor = false
        var sawCommentColor = false

        for run in highlighted.runs {
            let chunk = String(highlighted[run.range].characters)
            if run.foregroundColor == Palette.accent && run.backgroundColor == Palette.accent.opacity(0.14) {
                matchedTexts.append(chunk)
            }
            if chunk == "def" && run.foregroundColor == CodeSyntaxTheme.keyword {
                sawKeywordColor = true
            }
            if chunk == "# forecast" && run.foregroundColor == CodeSyntaxTheme.comment {
                sawCommentColor = true
            }
        }

        XCTAssertEqual(matchedTexts, ["revenue", "Q1", "revenue"])
        XCTAssertTrue(sawKeywordColor, "Surrounding syntax keyword coloring should remain intact alongside query highlights")
        XCTAssertTrue(sawCommentColor, "Surrounding comment coloring should remain intact alongside query highlights")
    }

    func testMultilineHighlightLinesCarriesBlockCommentAndDocstringStateAcrossLines() {
        let pythonLines = [
            "def summarize():",
            "    \"\"\"",
            "    Computes Q1 totals.",
            "    \"\"\"",
            "    return 1"
        ]
        let pyRendered = CodeSyntaxHighlighter.highlightLines(pythonLines, language: .python, query: "Q1")
        XCTAssertEqual(pyRendered.map { String($0.characters) }, pythonLines)

        // Line 2 ("    Computes Q1 totals.") should have docstring string coloring AND Q1 query highlight.
        let docLine = pyRendered[2]
        let hasStringColor = docLine.runs.contains {
            String(docLine[$0.range].characters).contains("Computes") && $0.foregroundColor == CodeSyntaxTheme.string
        }
        let hasQueryHighlight = docLine.runs.contains {
            String(docLine[$0.range].characters) == "Q1" && $0.foregroundColor == Palette.accent
        }
        XCTAssertTrue(hasStringColor, "Middle line of triple-quoted docstring should inherit string syntax color")
        XCTAssertTrue(hasQueryHighlight, "Query match inside multiline docstring should still highlight")

        // Multiline C/Swift block comment carried across lines.
        let swiftLines = [
            "/* Header",
            "   Middle comment line",
            "   Footer */",
            "let x = 1"
        ]
        let swiftRendered = CodeSyntaxHighlighter.highlightLines(swiftLines, language: .swift)
        let middleCommentColored = swiftRendered[1].runs.contains {
            String(swiftRendered[1][$0.range].characters).contains("Middle comment") && $0.foregroundColor == CodeSyntaxTheme.comment
        }
        let afterCommentKeyword = swiftRendered[3].runs.contains {
            String(swiftRendered[3][$0.range].characters) == "let" && $0.foregroundColor == CodeSyntaxTheme.keyword
        }
        XCTAssertTrue(middleCommentColored)
        XCTAssertTrue(afterCommentKeyword)
    }

    // MARK: - Helpers

    private func tokenTexts(_ code: String, language: CodeLanguage) -> [(CodeTokenKind, String)] {
        CodeSyntaxHighlighter.tokenize(code, language: language).map {
            ($0.kind, String(code[$0.range]))
        }
    }
}
