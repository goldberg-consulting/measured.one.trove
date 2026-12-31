import FindAnythingCore
import Foundation

struct StitchedMarkdownGroup: Equatable, Identifiable, Sendable {
    let id: String
    let passages: [Passage]
    let stitchedText: String
    let lineOwners: [Int64?]
    let sourceLineNumbers: [Int?]
    let startLine: Int?
    let endLine: Int?
    let omittedLinesBefore: Int?

    var lineRangeLabel: String? {
        PassageStitcher.formatLineRange(start: startLine, end: endLine)
    }

    func ownerPassageID(forBlockLineRange range: Range<Int>) -> Int64? {
        let lower = max(0, range.lowerBound)
        let upper = min(lineOwners.count, range.upperBound)
        guard lower < upper else { return passages.first?.id }
        for index in lower..<upper {
            if let owner = lineOwners[index] {
                return owner
            }
        }
        return passages.first?.id
    }

    func intersects(passageID: Int64?, blockLineRange range: Range<Int>) -> Bool {
        guard let passageID else { return false }
        let lower = max(0, range.lowerBound)
        let upper = min(lineOwners.count, range.upperBound)
        guard lower < upper else { return false }
        for index in lower..<upper {
            if lineOwners[index] == passageID {
                return true
            }
        }
        return false
    }

    func firstSourceLine(forBlockLineRange range: Range<Int>) -> Int? {
        let lower = max(0, range.lowerBound)
        let upper = min(sourceLineNumbers.count, range.upperBound)
        guard lower < upper else { return nil }
        for index in lower..<upper {
            if let line = sourceLineNumbers[index] {
                return line
            }
        }
        return nil
    }
}

struct StitchedCodeLine: Equatable, Identifiable, Sendable {
    let id: Int
    let lineNumber: Int?
    let text: String
    let passageID: Int64?
    let isFirstLineOfPassage: Bool
}

struct StitchedCodeGroup: Equatable, Identifiable, Sendable {
    let id: String
    let passages: [Passage]
    let lines: [StitchedCodeLine]
    let startLine: Int?
    let endLine: Int?
    let omittedLinesBefore: Int?

    var lineRangeLabel: String? {
        PassageStitcher.formatLineRange(start: startLine, end: endLine)
    }

    var fullText: String {
        lines.map(\.text).joined(separator: "\n")
    }
}

enum PassageStitcher {
    private static let maxSynthesizedBlankLines = 4

    struct AnnotatedPassage {
        let passage: Passage
        let lines: [String]
        let startLine: Int?
        let textEndLine: Int?
        let locationEndLine: Int?

        var effectiveEndLine: Int? {
            switch (textEndLine, locationEndLine) {
            case (let a?, let b?): return max(a, b)
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (nil, nil): return nil
            }
        }
    }

    static func splitNormalizedLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// Parses `"Line 12"`, `"Lines 12-28"`, `"Heading · lines 4-9"`, etc.
    static func parseLocationLineRange(_ location: String) -> ClosedRange<Int>? {
        let lower = location.lowercased()
        guard let keywordRange = lower.range(of: "lines ") ?? lower.range(of: "line ") else {
            return nil
        }
        var cursor = keywordRange.upperBound
        let end = lower.endIndex
        while cursor < end && lower[cursor] == " " {
            cursor = lower.index(after: cursor)
        }
        let firstStart = cursor
        while cursor < end && lower[cursor].isASCII && lower[cursor].isNumber {
            cursor = lower.index(after: cursor)
        }
        guard cursor > firstStart, let first = Int(lower[firstStart..<cursor]), first > 0 else {
            return nil
        }

        var probe = cursor
        while probe < end && lower[probe] == " " {
            probe = lower.index(after: probe)
        }
        if probe < end && (lower[probe] == "-" || lower[probe] == "–" || lower[probe] == "—") {
            probe = lower.index(after: probe)
            while probe < end && lower[probe] == " " {
                probe = lower.index(after: probe)
            }
            let secondStart = probe
            while probe < end && lower[probe].isASCII && lower[probe].isNumber {
                probe = lower.index(after: probe)
            }
            if probe > secondStart, let second = Int(lower[secondStart..<probe]), second >= first {
                return first...second
            }
        }
        return first...first
    }

    static func lineRange(for passage: Passage) -> ClosedRange<Int>? {
        let annotated = annotate(passage)
        guard let start = annotated.startLine, let end = annotated.effectiveEndLine else {
            return nil
        }
        return start...max(start, end)
    }

    static func formatLineRange(start: Int?, end: Int?) -> String? {
        guard let start else { return nil }
        let resolvedEnd = end ?? start
        if resolvedEnd <= start {
            return "Line \(start)"
        }
        return "Lines \(start)–\(resolvedEnd)"
    }

    static func stitchMarkdown(
        passages: [Passage],
        contiguousByDefault: Bool = true
    ) -> [StitchedMarkdownGroup] {
        guard !passages.isEmpty else { return [] }
        let clusters = groupPassages(passages, contiguousByDefault: contiguousByDefault)

        return clusters.enumerated().map { clusterIndex, cluster in
            var stitchedLines: [String] = []
            var lineOwners: [Int64?] = []
            var sourceLineNumbers: [Int?] = []
            var previous: AnnotatedPassage?

            for item in cluster.items {
                if let prev = previous {
                    let blankCount = blankLineGapForMarkdown(previous: prev, next: item, accumulatedLines: stitchedLines)
                    if blankCount > 0 {
                        let baseLine = prev.textEndLine.map { $0 + 1 }
                        for offset in 0..<blankCount {
                            stitchedLines.append("")
                            lineOwners.append(nil)
                            sourceLineNumbers.append(baseLine.map { $0 + offset })
                        }
                    }
                }

                for (offset, line) in item.lines.enumerated() {
                    stitchedLines.append(line)
                    lineOwners.append(item.passage.id)
                    sourceLineNumbers.append(item.startLine.map { $0 + offset })
                }
                previous = item
            }

            let firstLine = cluster.items.compactMap(\.startLine).min()
            let lastLine = cluster.items.compactMap(\.effectiveEndLine).max()
            let firstID = cluster.items.first?.passage.id ?? Int64(clusterIndex)

            return StitchedMarkdownGroup(
                id: "md-\(firstID)-\(clusterIndex)",
                passages: cluster.items.map(\.passage),
                stitchedText: stitchedLines.joined(separator: "\n"),
                lineOwners: lineOwners,
                sourceLineNumbers: sourceLineNumbers,
                startLine: firstLine,
                endLine: lastLine,
                omittedLinesBefore: cluster.omittedLinesBefore
            )
        }
    }

    static func stitchCode(
        passages: [Passage],
        contiguousByDefault: Bool = true
    ) -> [StitchedCodeGroup] {
        guard !passages.isEmpty else { return [] }
        let clusters = groupPassages(passages, contiguousByDefault: contiguousByDefault)

        return clusters.enumerated().map { clusterIndex, cluster in
            var codeLines: [StitchedCodeLine] = []
            var previous: AnnotatedPassage?
            var nextFallbackLineNumber = 1

            for item in cluster.items {
                let isSameSingleLineContinuation: Bool
                if let prev = previous,
                   let prevStart = prev.startLine,
                   let nextStart = item.startLine,
                   prevStart == nextStart,
                   prev.lines.count == 1,
                   item.lines.count == 1 {
                    isSameSingleLineContinuation = true
                } else {
                    isSameSingleLineContinuation = false
                }

                if let prev = previous, !isSameSingleLineContinuation {
                    let blankCount = blankLineGapForCode(previous: prev, next: item)
                    if blankCount > 0 {
                        let baseLine = prev.textEndLine.map { $0 + 1 }
                        for offset in 0..<blankCount {
                            let num = baseLine.map { $0 + offset }
                            codeLines.append(StitchedCodeLine(
                                id: codeLines.count,
                                lineNumber: num,
                                text: "",
                                passageID: nil,
                                isFirstLineOfPassage: false
                            ))
                            if let num { nextFallbackLineNumber = max(nextFallbackLineNumber, num + 1) }
                        }
                    }
                }

                for (offset, text) in item.lines.enumerated() {
                    let resolvedNumber: Int?
                    if isSameSingleLineContinuation {
                        resolvedNumber = nil
                    } else if let start = item.startLine {
                        resolvedNumber = start + offset
                        nextFallbackLineNumber = max(nextFallbackLineNumber, start + offset + 1)
                    } else {
                        resolvedNumber = nextFallbackLineNumber
                        nextFallbackLineNumber += 1
                    }

                    codeLines.append(StitchedCodeLine(
                        id: codeLines.count,
                        lineNumber: resolvedNumber,
                        text: text,
                        passageID: item.passage.id,
                        isFirstLineOfPassage: offset == 0
                    ))
                }
                previous = item
            }

            let firstLine = codeLines.compactMap(\.lineNumber).first ?? cluster.items.compactMap(\.startLine).min()
            let lastLine = codeLines.compactMap(\.lineNumber).last ?? cluster.items.compactMap(\.effectiveEndLine).max()
            let firstID = cluster.items.first?.passage.id ?? Int64(clusterIndex)

            return StitchedCodeGroup(
                id: "code-\(firstID)-\(clusterIndex)",
                passages: cluster.items.map(\.passage),
                lines: codeLines,
                startLine: firstLine,
                endLine: lastLine,
                omittedLinesBefore: cluster.omittedLinesBefore
            )
        }
    }

    // MARK: - Grouping & Gap Resolution

    private struct PassageCluster {
        var items: [AnnotatedPassage]
        var omittedLinesBefore: Int?
    }

    private static func annotate(_ passage: Passage) -> AnnotatedPassage {
        let lines = splitNormalizedLines(passage.text)
        let parsedLocation = parseLocationLineRange(passage.location)
        let startLine = passage.line ?? parsedLocation?.lowerBound
        let textEndLine = startLine.map { $0 + max(1, lines.count) - 1 }
        return AnnotatedPassage(
            passage: passage,
            lines: lines,
            startLine: startLine,
            textEndLine: textEndLine,
            locationEndLine: parsedLocation?.upperBound
        )
    }

    private static func groupPassages(
        _ passages: [Passage],
        contiguousByDefault: Bool
    ) -> [PassageCluster] {
        var annotated = passages.enumerated().map { (index: $0.offset, item: annotate($0.element)) }

        // When rendering non-contiguous search matches (e.g. [match, before, after] from DocumentSearch),
        // order line-numbered passages ascending so neighboring context reads naturally top-to-bottom.
        if !contiguousByDefault, annotated.allSatisfy({ $0.item.startLine != nil }) {
            annotated.sort { lhs, rhs in
                let leftLine = lhs.item.startLine ?? Int.max
                let rightLine = rhs.item.startLine ?? Int.max
                if leftLine != rightLine { return leftLine < rightLine }
                return lhs.index < rhs.index
            }
        }

        var clusters: [PassageCluster] = []
        for entry in annotated {
            let item = entry.item
            guard var lastCluster = clusters.last, let prev = lastCluster.items.last else {
                clusters.append(PassageCluster(items: [item], omittedLinesBefore: nil))
                continue
            }

            if contiguousByDefault {
                lastCluster.items.append(item)
                clusters[clusters.count - 1] = lastCluster
                continue
            }

            if let prevEnd = prev.effectiveEndLine, let nextStart = item.startLine {
                if nextStart <= prevEnd + 3 {
                    lastCluster.items.append(item)
                    clusters[clusters.count - 1] = lastCluster
                } else {
                    let omitted = max(1, nextStart - prevEnd - 1)
                    clusters.append(PassageCluster(items: [item], omittedLinesBefore: omitted))
                }
            } else {
                clusters.append(PassageCluster(items: [item], omittedLinesBefore: nil))
            }
        }
        return clusters
    }

    private static func blankLineGapForCode(previous: AnnotatedPassage, next: AnnotatedPassage) -> Int {
        guard let prevTextEnd = previous.textEndLine, let nextStart = next.startLine else {
            return 0
        }
        let rawGap = nextStart - (prevTextEnd + 1)
        guard rawGap > 0 else { return 0 }
        return min(rawGap, maxSynthesizedBlankLines)
    }

    private static func blankLineGapForMarkdown(
        previous: AnnotatedPassage,
        next: AnnotatedPassage,
        accumulatedLines: [String]
    ) -> Int {
        if let prevTextEnd = previous.textEndLine, let nextStart = next.startLine {
            let rawGap = nextStart - (prevTextEnd + 1)
            if rawGap > 0 {
                return min(rawGap, maxSynthesizedBlankLines)
            }
            return 0
        }

        // Fallback when line numbers are unavailable: avoid breaking an open fenced code block
        // or contiguous pipe table / list across a chunk boundary.
        if hasUnclosedFence(in: accumulatedLines) {
            return 0
        }
        if let lastLine = previous.lines.last, let firstNext = next.lines.first {
            let lastTrimmed = lastLine.trimmingCharacters(in: .whitespaces)
            let nextTrimmed = firstNext.trimmingCharacters(in: .whitespaces)
            if lastTrimmed.contains("|") && nextTrimmed.contains("|") {
                return 0
            }
            if lastTrimmed.hasPrefix(">") && nextTrimmed.hasPrefix(">") {
                return 0
            }
        }
        return 1
    }

    private static func hasUnclosedFence(in lines: [String]) -> Bool {
        var openFence: (character: Character, length: Int)?
        for line in lines {
            let trimmed = line.drop(while: { $0 == " " })
            let leading = line.distance(from: line.startIndex, to: trimmed.startIndex)
            guard leading <= 3, let marker = trimmed.first, marker == "`" || marker == "~" else {
                continue
            }
            let run = trimmed.prefix(while: { $0 == marker })
            guard run.count >= 3 else { continue }
            let rest = trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
            if let current = openFence {
                if marker == current.character && run.count >= current.length && rest.isEmpty {
                    openFence = nil
                }
            } else {
                if marker == "`" && rest.contains("`") { continue }
                openFence = (marker, run.count)
            }
        }
        return openFence != nil
    }
}
