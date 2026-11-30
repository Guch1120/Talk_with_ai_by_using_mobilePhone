import SwiftUI

/// Lightweight native Markdown renderer for Hugging Face model cards (README.md).
struct MarkdownDocumentView: View {
    let markdown: String

    private var blocks: [MarkdownBlock] {
        MarkdownBlock.parse(markdown)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks) { block in
                switch block.kind {
                case let .heading(level, text):
                    inlineText(text)
                        .font(headingFont(level))
                        .padding(.top, level <= 2 ? 6 : 2)

                case let .paragraph(text):
                    inlineText(text)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)

                case let .bullet(text):
                    HStack(alignment: .top, spacing: 8) {
                        Text("•")
                            .font(.subheadline.bold())
                            .foregroundStyle(.secondary)
                        inlineText(text)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                case let .numbered(number, text):
                    HStack(alignment: .top, spacing: 8) {
                        Text(number)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        inlineText(text)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                case let .quote(text):
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.accentColor.opacity(0.5))
                            .frame(width: 3)
                        inlineText(text)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                case let .code(language, content):
                    VStack(alignment: .leading, spacing: 4) {
                        if !language.isEmpty {
                            Text(language)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(content)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))

                case let .table(rows):
                    ScrollView(.horizontal, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, cells in
                                HStack(alignment: .top, spacing: 12) {
                                    ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                                        inlineText(cell)
                                            .font(rowIndex == 0 ? .caption.weight(.semibold) : .caption)
                                            .frame(minWidth: 72, alignment: .leading)
                                    }
                                }
                                .padding(.vertical, 6)
                                .padding(.horizontal, 8)
                                .background(rowIndex == 0 ? Color(.secondarySystemBackground) : Color.clear)
                                Divider()
                            }
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color(.separator), lineWidth: 0.5)
                    )

                case .divider:
                    Divider()
                        .padding(.vertical, 2)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3.bold()
        case 2: return .headline
        case 3: return .subheadline.bold()
        default: return .subheadline.weight(.semibold)
        }
    }

    private func inlineText(_ source: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attributed = try? AttributedString(markdown: source, options: options) {
            return Text(attributed)
        }
        return Text(source)
    }
}

private struct MarkdownBlock: Identifiable {
    enum Kind {
        case heading(Int, String)
        case paragraph(String)
        case bullet(String)
        case numbered(String, String)
        case quote(String)
        case code(String, String)
        case table([[String]])
        case divider
    }

    let id: Int
    let kind: Kind

    static func parse(_ source: String) -> [MarkdownBlock] {
        let lines = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var blocks: [MarkdownBlock] = []
        var index = 0
        var nextID = 0

        func append(_ kind: Kind) {
            blocks.append(MarkdownBlock(id: nextID, kind: kind))
            nextID += 1
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // Skip raw HTML comment or image-only tags common in HF model cards.
            if trimmed.hasPrefix("<!--") || (trimmed.hasPrefix("<img ") && trimmed.hasSuffix(">")) {
                index += 1
                continue
            }

            // Fenced code block
            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                index += 1
                var codeLines: [String] = []
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[index])
                    index += 1
                }
                if index < lines.count { index += 1 }
                append(.code(language, codeLines.joined(separator: "\n")))
                continue
            }

            // Divider
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                append(.divider)
                index += 1
                continue
            }

            // Heading
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix { $0 == "#" }
                if hashes.count <= 6 {
                    let rest = trimmed.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty {
                        append(.heading(hashes.count, stripSimpleHTML(rest)))
                        index += 1
                        continue
                    }
                }
            }

            // Markdown table
            if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
                var tableRows: [[String]] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix("|") && candidate.hasSuffix("|") else { break }
                    let cells = candidate
                        .dropFirst()
                        .dropLast()
                        .split(separator: "|", omittingEmptySubsequences: false)
                        .map { stripSimpleHTML($0.trimmingCharacters(in: .whitespaces)) }
                    let isSeparator = cells.allSatisfy { cell in
                        !cell.isEmpty && cell.allSatisfy { $0 == "-" || $0 == ":" || $0 == " " }
                    }
                    if !isSeparator {
                        tableRows.append(cells)
                    }
                    index += 1
                }
                if !tableRows.isEmpty {
                    append(.table(tableRows))
                    continue
                }
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    quoteLines.append(String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                append(.quote(stripSimpleHTML(quoteLines.joined(separator: " "))))
                continue
            }

            // Bullet list item
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                append(.bullet(stripSimpleHTML(String(trimmed.dropFirst(2)))))
                index += 1
                continue
            }

            // Numbered list item
            if let dotRange = trimmed.range(of: "^[0-9]+\\.\\s+", options: .regularExpression) {
                let prefix = String(trimmed[dotRange]).trimmingCharacters(in: .whitespaces)
                let content = String(trimmed[dotRange.upperBound...])
                append(.numbered(prefix, stripSimpleHTML(content)))
                index += 1
                continue
            }

            // Paragraph
            var paragraphLines: [String] = []
            while index < lines.count {
                let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                if candidate.isEmpty
                    || candidate.hasPrefix("#")
                    || candidate.hasPrefix("```")
                    || candidate.hasPrefix(">")
                    || candidate.hasPrefix("- ")
                    || candidate.hasPrefix("* ")
                    || candidate.hasPrefix("+ ")
                    || (candidate.hasPrefix("|") && candidate.hasSuffix("|"))
                    || candidate == "---" || candidate == "***" {
                    break
                }
                paragraphLines.append(candidate)
                index += 1
            }
            let text = stripSimpleHTML(paragraphLines.joined(separator: "\n"))
            if !text.isEmpty {
                append(.paragraph(text))
            }
        }

        return blocks
    }

    private static func stripSimpleHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
