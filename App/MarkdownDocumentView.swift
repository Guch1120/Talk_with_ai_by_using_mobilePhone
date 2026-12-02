import SwiftUI

/// Lightweight native Markdown renderer for Hugging Face model cards (README.md).
/// Cleans up HTML badge blocks, multi-line tags, and image-only noise common in HF repos.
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

                case let .image(url, alt):
                    VStack(alignment: .leading, spacing: 4) {
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case let .success(image):
                                image
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxHeight: 220)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            case .failure:
                                EmptyView()
                            case .empty:
                                EmptyView()
                            @unknown default:
                                EmptyView()
                            }
                        }
                        if !alt.isEmpty {
                            Text(alt)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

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
        case image(URL, String)
        case divider
    }

    let id: Int
    let kind: Kind

    static func parse(_ source: String) -> [MarkdownBlock] {
        // Pre-clean HTML comments, style/script tags, and common HF badge wrappers.
        let cleanedSource = precleanHTML(source)
        let lines = cleanedSource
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

            // Skip raw HTML block lines (e.g. <div>, <p>, <a href=...><img ...>, <table>)
            if trimmed.hasPrefix("<"), !trimmed.hasPrefix("<http") {
                if let extracted = extractImageFromHTML(trimmed) {
                    append(.image(extracted.url, extracted.alt))
                } else {
                    let textOnly = cleanInlineMarkdown(trimmed)
                    if !textOnly.isEmpty, !isMostlyNumericNoise(textOnly) {
                        append(.paragraph(textOnly))
                    }
                }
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

            // Standalone Markdown image or badge: ![alt](url) or [![alt](img)](link)
            if trimmed.hasPrefix("![") || trimmed.hasPrefix("[![") {
                if let img = extractMarkdownImage(trimmed), !isBadgeURL(img.url) {
                    append(.image(img.url, img.alt))
                }
                index += 1
                continue
            }

            // Heading
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix { $0 == "#" }
                if hashes.count <= 6 {
                    let rest = cleanInlineMarkdown(String(trimmed.dropFirst(hashes.count)))
                    if !rest.isEmpty {
                        append(.heading(hashes.count, rest))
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
                        .map { cleanInlineMarkdown(String($0)) }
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
                let cleaned = cleanInlineMarkdown(quoteLines.joined(separator: " "))
                if !cleaned.isEmpty {
                    append(.quote(cleaned))
                }
                continue
            }

            // Bullet list item
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                let content = cleanInlineMarkdown(String(trimmed.dropFirst(2)))
                if !content.isEmpty {
                    append(.bullet(content))
                }
                index += 1
                continue
            }

            // Numbered list item
            if let dotRange = trimmed.range(of: "^[0-9]+\\.\\s+", options: .regularExpression) {
                let prefix = String(trimmed[dotRange]).trimmingCharacters(in: .whitespaces)
                let content = cleanInlineMarkdown(String(trimmed[dotRange.upperBound...]))
                if !content.isEmpty {
                    append(.numbered(prefix, content))
                }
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
                    || candidate.hasPrefix("![")
                    || candidate.hasPrefix("[![")
                    || (candidate.hasPrefix("<") && !candidate.hasPrefix("<http"))
                    || (candidate.hasPrefix("|") && candidate.hasSuffix("|"))
                    || candidate == "---" || candidate == "***" {
                    break
                }
                paragraphLines.append(candidate)
                index += 1
            }
            let text = cleanInlineMarkdown(paragraphLines.joined(separator: "\n"))
            if !text.isEmpty, !isMostlyNumericNoise(text) {
                append(.paragraph(text))
            }
        }

        return blocks
    }

    private static func precleanHTML(_ source: String) -> String {
        var s = source
        // Remove HTML comments, <style>, <script>, <svg> blocks
        s = s.replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "<style[\\s\\S]*?</style>", with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<script[\\s\\S]*?</script>", with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<svg[\\s\\S]*?</svg>", with: "", options: [.regularExpression, .caseInsensitive])
        return s
    }

    private static func cleanInlineMarkdown(_ text: String) -> String {
        var s = text
        // Remove inline badge markdown [![alt](img)](link) and ![alt](url)
        s = s.replacingOccurrences(of: "\\[!\\[[^\\]]*\\]\\([^\\)]*\\)\\]\\([^\\)]*\\)", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "!\\[[^\\]]*\\]\\([^\\)]*\\)", with: "", options: .regularExpression)
        // Strip remaining HTML tags
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // Decode common HTML entities
        s = s.replacingOccurrences(of: "&nbsp;", with: " ")
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        s = s.replacingOccurrences(of: "&lt;", with: "<")
        s = s.replacingOccurrences(of: "&gt;", with: ">")
        s = s.replacingOccurrences(of: "&quot;", with: "\"")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isMostlyNumericNoise(_ text: String) -> Bool {
        // Filter out stray SVG viewBox numbers or broken HTML attribute fragments like "0 0 120 40"
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let hasLetters = trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
        return !hasLetters && trimmed.count > 6
    }

    private static func isBadgeURL(_ url: URL) -> Bool {
        let str = url.absoluteString.lowercased()
        return str.contains("shields.io")
            || str.contains("badge")
            || str.hasSuffix(".svg")
            || str.contains("colab.research.google.com/assets")
    }

    private static func extractMarkdownImage(_ line: String) -> (url: URL, alt: String)? {
        let pattern = "!\\[([^\\]]*)\\]\\((https?://[^\\s\\)]+)\\)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) else {
            return nil
        }
        let ns = line as NSString
        let alt = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
        let urlStr = ns.substring(with: match.range(at: 2))
        guard let url = URL(string: urlStr) else { return nil }
        return (url, alt)
    }

    private static func extractImageFromHTML(_ line: String) -> (url: URL, alt: String)? {
        let pattern = "src=[\"'](https?://[^\"']+)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) else {
            return nil
        }
        let ns = line as NSString
        let urlStr = ns.substring(with: match.range(at: 1))
        guard let url = URL(string: urlStr), !isBadgeURL(url) else { return nil }
        return (url, "")
    }
}
