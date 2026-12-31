import FindAnythingCore
import SwiftUI

struct StitchedCodeDocumentView: View {
    let groups: [StitchedCodeGroup]
    let language: CodeLanguage
    let highlightQuery: String
    let selectedPassageID: Int64?
    let hasActiveMatchHighlight: Bool
    let onSelectPassage: (Int64) -> Void
    let onCopyGroup: (StitchedCodeGroup) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(groups) { group in
                if let omitted = group.omittedLinesBefore {
                    OmittedContextDivider(omittedLines: omitted)
                }

                CodeBlockSurface(
                    lines: group.lines,
                    language: language,
                    languageLabelOverride: nil,
                    lineRangeLabel: group.lineRangeLabel,
                    highlightQuery: highlightQuery,
                    selectedPassageID: selectedPassageID,
                    highlightSelectedLines: hasActiveMatchHighlight,
                    showLineNumbers: true,
                    showHeader: true,
                    onSelectPassage: onSelectPassage,
                    onCopy: { onCopyGroup(group) }
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CodeBlockSurface: View {
    let lines: [StitchedCodeLine]
    let language: CodeLanguage?
    var languageLabelOverride: String? = nil
    var lineRangeLabel: String? = nil
    let highlightQuery: String
    var selectedPassageID: Int64? = nil
    var highlightSelectedLines: Bool = false
    var showLineNumbers: Bool = true
    var showHeader: Bool = true
    var surfaceStyle: SurfaceStyle = .document
    var onSelectPassage: ((Int64) -> Void)? = nil
    var onCopy: (() -> Void)? = nil

    enum SurfaceStyle {
        case document
        case embedded
    }

    @State private var copyHovered = false

    private let rowHeight: CGFloat = 18.5
    private let codeFontSize: CGFloat = 11.5

    private var resolvedLanguageLabel: String? {
        if let language, language != .plainText {
            return language.displayName
        }
        if let override = languageLabelOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return nil
    }

    private var shouldRenderHeader: Bool {
        guard showHeader else { return false }
        return resolvedLanguageLabel != nil || lineRangeLabel != nil || onCopy != nil
    }

    private var gutterWidth: CGFloat {
        let maxNumber = lines.compactMap(\.lineNumber).max() ?? lines.count
        let digits = max(2, String(maxNumber).count)
        return max(30, CGFloat(digits) * 7.2 + 14)
    }

    private var highlightedLines: [AttributedString] {
        CodeSyntaxHighlighter.highlightLines(
            lines.map(\.text),
            language: language,
            query: highlightQuery,
            fontSize: codeFontSize
        )
    }

    private var backgroundColor: Color {
        switch surfaceStyle {
        case .document:
            return Palette.canvas.opacity(0.82)
        case .embedded:
            return Color.primary.opacity(0.038)
        }
    }

    private var cornerRadius: CGFloat {
        surfaceStyle == .document ? 9 : 7
    }

    var body: some View {
        let renderedLines = highlightedLines
        VStack(alignment: .leading, spacing: 0) {
            if shouldRenderHeader {
                headerBar
                Divider()
                    .opacity(0.6)
            }

            HStack(alignment: .top, spacing: 0) {
                if showLineNumbers {
                    lineNumberGutter
                    Rectangle()
                        .fill(Palette.line)
                        .frame(width: 1)
                }

                ScrollView(.horizontal, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                            let isMatched = highlightSelectedLines
                                && selectedPassageID != nil
                                && line.passageID == selectedPassageID
                            let attributed = index < renderedLines.count ? renderedLines[index] : AttributedString(line.text)

                            codeRow(
                                line: line,
                                attributed: attributed,
                                isMatched: isMatched,
                                attachAnchorID: !showLineNumbers && line.isFirstLineOfPassage
                            )
                        }
                    }
                    .padding(.vertical, 7)
                    .frame(minWidth: 240, maxWidth: .infinity, alignment: .leading)
                }
                .textSelection(.enabled)
            }
        }
        .background(backgroundColor, in: RoundedRectangle(cornerRadius: cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(Palette.line, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    private var headerBar: some View {
        HStack(spacing: 7) {
            if let label = resolvedLanguageLabel {
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if let rangeLabel = lineRangeLabel {
                if resolvedLanguageLabel != nil {
                    Text("·")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
                Text(rangeLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let onCopy {
                Button(action: onCopy) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(copyHovered ? Palette.accent : .secondary)
                        .padding(3.5)
                        .background(
                            Color.primary.opacity(copyHovered ? 0.07 : 0),
                            in: RoundedRectangle(cornerRadius: 4.5)
                        )
                }
                .buttonStyle(.plain)
                .onHover { copyHovered = $0 }
                .accessibilityLabel("Copy code with source citation")
                .help("Copy code with citation")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5.5)
        .background(Color.primary.opacity(0.032))
    }

    private var lineNumberGutter: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ForEach(lines) { line in
                let isMatched = highlightSelectedLines
                    && selectedPassageID != nil
                    && line.passageID == selectedPassageID

                gutterRow(line: line, isMatched: isMatched)
            }
        }
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.02))
    }

    @ViewBuilder
    private func gutterRow(line: StitchedCodeLine, isMatched: Bool) -> some View {
        let base = HStack(spacing: 0) {
            Rectangle()
                .fill(isMatched ? Palette.accent : .clear)
                .frame(width: 2.5)
            Spacer(minLength: 0)
            Text(line.lineNumber.map(String.init) ?? "")
                .font(.system(size: 10.5, weight: isMatched ? .semibold : .regular, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(isMatched ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary.opacity(0.65)))
                .padding(.trailing, 8)
                .padding(.leading, 4)
        }
        .frame(width: gutterWidth, height: rowHeight, alignment: .trailing)
        .background(isMatched ? Palette.accent.opacity(0.085) : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if let passageID = line.passageID {
                onSelectPassage?(passageID)
            }
        }

        if line.isFirstLineOfPassage, let passageID = line.passageID {
            base.id(passageID)
        } else {
            base
        }
    }

    @ViewBuilder
    private func codeRow(
        line: StitchedCodeLine,
        attributed: AttributedString,
        isMatched: Bool,
        attachAnchorID: Bool
    ) -> some View {
        let content = Text(attributed.characters.isEmpty ? AttributedString(" ") : attributed)
            .font(.system(size: codeFontSize, design: .monospaced))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
            .frame(height: rowHeight, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isMatched ? Palette.accent.opacity(0.065) : .clear)
            .contentShape(Rectangle())
            .onTapGesture {
                if let passageID = line.passageID {
                    onSelectPassage?(passageID)
                }
            }

        if attachAnchorID, let passageID = line.passageID {
            content.id(passageID)
        } else {
            content
        }
    }
}

struct OmittedContextDivider: View {
    let omittedLines: Int?

    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Palette.line)
                .frame(height: 1)
            Text(label)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle()
                .fill(Palette.line)
                .frame(height: 1)
        }
        .padding(.vertical, 2)
    }

    private var label: String {
        if let omittedLines, omittedLines > 0 {
            return omittedLines == 1 ? "··· 1 line omitted ···" : "··· \(omittedLines) lines omitted ···"
        }
        return "···"
    }
}
