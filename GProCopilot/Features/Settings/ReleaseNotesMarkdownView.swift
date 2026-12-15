import AppKit
import Foundation
import SwiftUI

/// Release Notes 的基础 Markdown 块级模型。
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case unorderedListItem(indentLevel: Int, text: String)
    case orderedListItem(indentLevel: Int, marker: String, text: String)
    case codeBlock(code: String)
    case divider
    case paragraph(text: String)
}

/// 轻量纯 Swift Markdown 解析器：覆盖标题、列表、围栏代码块、分割线与段落。
enum ReleaseNotesMarkdownParser {
    static func parse(_ markdown: String) -> [MarkdownBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var blocks: [MarkdownBlock] = []
        var paragraphLines: [String] = []
        var codeLines: [String]?

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            blocks.append(.paragraph(text: paragraphLines.joined(separator: "\n")))
            paragraphLines.removeAll()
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
                continue
            }
            if isFence(rawLine) {
                flushParagraph()
                codeLines = []
                continue
            }
            if isDivider(trimmed) {
                flushParagraph()
                blocks.append(.divider)
                continue
            }
            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(heading)
                continue
            }
            if let item = parseUnorderedItem(rawLine) {
                flushParagraph()
                blocks.append(item)
                continue
            }
            if let item = parseOrderedItem(rawLine) {
                flushParagraph()
                blocks.append(item)
                continue
            }
            paragraphLines.append(trimmed)
        }

        if let code = codeLines {
            blocks.append(.codeBlock(code: code.joined(separator: "\n")))
        }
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
        }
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
