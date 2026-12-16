import AppKit
import Foundation
import SwiftUI

/// GitHub Alerts 支持的五种标准提示类型。
enum MarkdownCalloutKind: Equatable {
    case note
    case tip
    case important
    case warning
    case caution
}

/// Release Notes 的基础 Markdown 块级模型。
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case unorderedListItem(indentLevel: Int, text: String)
    case orderedListItem(indentLevel: Int, marker: String, text: String)
    case codeBlock(code: String)
    case divider
    case paragraph(text: String)
    case blockquote(callout: MarkdownCalloutKind?, text: String)
}

/// 轻量纯 Swift Markdown 解析器：覆盖标题、列表、围栏代码块、分割线、引用块与段落。
enum ReleaseNotesMarkdownParser {
    static func parse(_ markdown: String) -> [MarkdownBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var blocks: [MarkdownBlock] = []
        var paragraphLines: [String] = []
        var quoteLines: [String] = []
        var codeLines: [String]?

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            blocks.append(.paragraph(text: paragraphLines.joined(separator: "\n")))
            paragraphLines.removeAll()
        }

        func flushQuote() {
            guard !quoteLines.isEmpty else { return }
            var lines = quoteLines
            quoteLines.removeAll()
            while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeFirst()
            }
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeLast()
            }
            guard !lines.isEmpty else { return }

            if let callout = calloutKind(from: lines[0]) {
                var bodyLines = Array(lines.dropFirst())
                while let first = bodyLines.first,
                      first.trimmingCharacters(in: .whitespaces).isEmpty {
                    bodyLines.removeFirst()
                }
                if !bodyLines.isEmpty {
                    blocks.append(.blockquote(callout: callout,
                                              text: bodyLines.joined(separator: "\n")))
                    return
                }
            }
            blocks.append(.blockquote(callout: nil, text: lines.joined(separator: "\n")))
        }

        for rawLine in lines {
            if var code = codeLines {
                if isFence(rawLine) {
                    blocks.append(.codeBlock(code: code.joined(separator: "\n")))
                    codeLines = nil
                } else {
                    code.append(rawLine)
                    codeLines = code
                }
                continue
            }

            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                continue
            }
            if isFence(rawLine) {
                flushParagraph()
                flushQuote()
                codeLines = []
                continue
            }
            if let quote = parseQuoteLine(trimmed) {
                flushParagraph()
                quoteLines.append(quote)
                continue
            }
            if isDivider(trimmed) {
                flushParagraph()
                flushQuote()
                blocks.append(.divider)
                continue
            }
            if let heading = parseHeading(trimmed) {
                flushParagraph()
                flushQuote()
                blocks.append(heading)
                continue
            }
            if let item = parseUnorderedItem(rawLine) {
                flushParagraph()
                flushQuote()
                blocks.append(item)
                continue
            }
            if let item = parseOrderedItem(rawLine) {
                flushParagraph()
                flushQuote()
                blocks.append(item)
                continue
            }
            flushQuote()
            paragraphLines.append(trimmed)
        }

        if let code = codeLines {
            blocks.append(.codeBlock(code: code.joined(separator: "\n")))
        }
        flushQuote()
        flushParagraph()
        return blocks
    }

    /// 行内 Markdown 解析：粗体、斜体、行内代码与链接；失败时回退为纯文本。
    static func inlineAttributedString(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    private static func isFence(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
    }

    private static func isDivider(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        return trimmed.allSatisfy { $0 == "-" } || trimmed.allSatisfy { $0 == "*" }
    }

    private static func parseHeading(_ trimmed: String) -> MarkdownBlock? {
        var level = 0
        for character in trimmed {
            if character == "#" { level += 1 } else { break }
        }
        guard (1...4).contains(level) else { return nil }
        let remainder = trimmed.dropFirst(level)
        guard let first = remainder.first, first == " " || first == "\t" else { return nil }
        let text = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return .heading(level: level, text: text)
    }

    private static func parseQuoteLine(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix(">") else { return nil }
        var remainder = trimmed.dropFirst()
        if let first = remainder.first, first == " " || first == "\t" {
            remainder = remainder.dropFirst()
        }
        return String(remainder)
    }

    private static func calloutKind(from line: String) -> MarkdownCalloutKind? {
        switch line.trimmingCharacters(in: .whitespaces).uppercased() {
        case "[!NOTE]": return .note
        case "[!TIP]": return .tip
        case "[!IMPORTANT]": return .important
        case "[!WARNING]": return .warning
        case "[!CAUTION]": return .caution
        default: return nil
        }
    }

    private static func indentation(_ line: String) -> (spaces: Int, rest: Substring) {
        var spaces = 0
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            if character == " " {
                spaces += 1
            } else if character == "\t" {
                spaces += 2
            } else {
                break
            }
            index = line.index(after: index)
        }
        return (spaces, line[index...])
    }

    private static func parseUnorderedItem(_ line: String) -> MarkdownBlock? {
        let (spaces, rest) = indentation(line)
        guard let marker = rest.first, "*+-".contains(marker) else { return nil }
        let afterMarker = rest.dropFirst()
        guard let next = afterMarker.first, next == " " || next == "\t" else { return nil }
        let text = afterMarker.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return .unorderedListItem(indentLevel: spaces / 2, text: text)
    }

    private static func parseOrderedItem(_ line: String) -> MarkdownBlock? {
        let (spaces, rest) = indentation(line)
        var index = rest.startIndex
        var digits = ""
        while index < rest.endIndex, rest[index].isNumber {
            digits.append(rest[index])
            index = rest.index(after: index)
        }
        guard !digits.isEmpty, index < rest.endIndex, rest[index] == "." else { return nil }
        let afterDot = rest.index(after: index)
        guard afterDot < rest.endIndex else { return nil }
        let separator = rest[afterDot]
        guard separator == " " || separator == "\t" else { return nil }
        let text = rest[afterDot...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return .orderedListItem(indentLevel: spaces / 2, marker: "\(digits).", text: text)
    }
}

/// Release Notes Markdown 渲染视图：块级结构 + 原生 AttributedString 行内富文本。
struct ReleaseNotesMarkdownView: View {
    let markdown: String

    private var blocks: [MarkdownBlock] {
        ReleaseNotesMarkdownParser.parse(markdown)
    }

    var body: some View {
        let parsed = blocks
        Group {
            if parsed.isEmpty {
                Text("暂无详细更新说明")
                    .font(AppTypography.pageSubtitle)
                    .foregroundStyle(AppColors.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(parsed.enumerated()), id: \.offset) { index, block in
                        blockView(block)
                            .padding(.top, blockSpacing(
                                before: block, previous: index > 0 ? parsed[index - 1] : nil))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .tint(AppColors.accent)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            _ = NSWorkspace.shared.open(url)
            return .handled
        })
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            inlineText(text)
                .font(headingFont(level))
                .lineSpacing(2)
                .foregroundStyle(AppColors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .unorderedListItem(let indentLevel, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(indentLevel == 0 ? "•" : "◦")
                    .font(AppTypography.pageSubtitle)
                    .foregroundStyle(AppColors.secondaryText)
                    .frame(width: 10, alignment: .leading)
                inlineText(text)
                    .font(AppTypography.pageSubtitle)
                    .foregroundStyle(AppColors.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .lineSpacing(3)
            .padding(.leading, CGFloat(indentLevel) * 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .orderedListItem(let indentLevel, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker)
                    .font(AppTypography.pageSubtitle)
                    .foregroundStyle(AppColors.secondaryText)
                    .frame(minWidth: 18, alignment: .leading)
                inlineText(text)
                    .font(AppTypography.pageSubtitle)
                    .foregroundStyle(AppColors.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .lineSpacing(3)
            .padding(.leading, CGFloat(indentLevel) * 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .codeBlock(let code):
            Text(code)
                .font(.system(size: 11.5, design: .monospaced))
                .lineSpacing(3)
                .foregroundStyle(AppColors.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(AppSpacing.sm)
                .background(
                    AppColors.controlFill,
                    in: RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                        .strokeBorder(AppColors.cardStroke, lineWidth: 1)
                }
        case .divider:
            Rectangle()
                .fill(AppColors.cardStroke)
                .frame(height: 1)
        case .paragraph(let text):
            inlineText(text)
                .font(AppTypography.pageSubtitle)
                .lineSpacing(4)
                .foregroundStyle(AppColors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .blockquote(let callout, let text):
            if let callout {
                calloutView(callout, text: text)
            } else {
                plainQuoteView(text)
            }
        }
    }

    private func calloutView(_ kind: MarkdownCalloutKind, text: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: kind.symbolName)
                    .font(AppTypography.status)
                Text(kind.title)
                    .font(AppTypography.sectionLabel)
            }
            .foregroundStyle(kind.accentColor)

            inlineText(text)
                .font(AppTypography.pageSubtitle)
                .lineSpacing(4)
                .foregroundStyle(AppColors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, AppSpacing.sm + 3 + AppSpacing.xs)
        .padding(.trailing, AppSpacing.sm)
        .padding(.vertical, AppSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppColors.controlFill)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(kind.accentColor)
                .frame(width: 3)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(AppColors.cardStroke, lineWidth: 1)
        }
    }

    private func plainQuoteView(_ text: String) -> some View {
        inlineText(text)
            .font(AppTypography.pageSubtitle)
            .lineSpacing(4)
            .foregroundStyle(AppColors.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 3 + AppSpacing.xs)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(AppColors.cardStroke)
                    .frame(width: 3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inlineText(_ text: String) -> Text {
        Text(ReleaseNotesMarkdownParser.inlineAttributedString(text))
    }

    private func blockSpacing(before block: MarkdownBlock, previous: MarkdownBlock?) -> CGFloat {
        guard let previous else { return 0 }
        if case .heading = block { return 14 }
        if case .heading = previous { return 8 }
        if let indentLevel = listIndentLevel(block), let previousIndentLevel = listIndentLevel(previous) {
            if indentLevel > 0 { return 4 }
            return previousIndentLevel > 0 ? 10 : 6
        }
        return 10
    }

    private func listIndentLevel(_ block: MarkdownBlock) -> Int? {
        switch block {
        case .unorderedListItem(let indentLevel, _), .orderedListItem(let indentLevel, _, _):
            return indentLevel
        default:
            return nil
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: 17, weight: .semibold)
        case 2: return .system(size: 15, weight: .semibold)
        case 3: return .system(size: 14, weight: .semibold)
        default: return .system(size: 13, weight: .semibold)
        }
    }
}

private extension MarkdownCalloutKind {
    var title: String {
        switch self {
        case .note: return "说明"
        case .tip: return "提示"
        case .important: return "重要"
        case .warning: return "注意"
        case .caution: return "警告"
        }
    }

    var symbolName: String {
        switch self {
        case .note: return "info.circle.fill"
        case .tip: return "lightbulb.fill"
        case .important: return "exclamationmark.bubble.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .caution: return "octagon.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .note: return AppColors.accent
        case .tip: return AppColors.success
        case .important: return AppColors.info
        case .warning: return AppColors.warning
        case .caution: return AppColors.error
        }
    }
}
