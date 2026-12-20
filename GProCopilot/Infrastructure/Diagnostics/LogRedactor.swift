import Foundation

/// 日志文本的统一脱敏规则。
///
/// 写入日志时先脱敏；导出旧日志与单份 Log Report 时再执行一次，
/// 保证新老数据中的 Token、deviceId 与本机用户目录都不会泄漏。
enum LogRedactor {
    static let placeholder = "<redacted>"

    private static let bearerRegex = try! NSRegularExpression(
        pattern: #"(?i)(authorization\s*:\s*bearer\s+)([^\s"',;]+)"#)
    private static let credentialRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(token|nonce|proof|password|secret)\b(["']?\s*[:=]\s*["']?)([^\s"',;}\]]+)"#)
    private static let hex64Regex = try! NSRegularExpression(
        pattern: #"(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])"#)
    private static let hex32Regex = try! NSRegularExpression(
        pattern: #"(?<![0-9a-fA-F])[0-9a-fA-F]{32}(?![0-9a-fA-F])"#)
    private static let userPathRegex = try! NSRegularExpression(
        pattern: #"(/Users/)[^/\s"'<>]+"#)

    /// 写入与二次脱敏的统一入口。
    static func redact(_ text: String) -> String {
        var result = text

        result = replace(bearerRegex, in: result, with: "$1\(placeholder)")

        result = replace(credentialRegex, in: result) { match, original in
            let ns = original as NSString
            let prefix = ns.substring(with: match.range(at: 1))
                + ns.substring(with: match.range(at: 2))
            return prefix + placeholder
        }

        result = replace(hex64Regex, in: result, with: placeholder)

        result = replace(hex32Regex, in: result) { match, original in
            let value = (original as NSString).substring(with: match.range)
            return maskedIdentifier(value)
        }

        let home = NSHomeDirectory()
        if !home.isEmpty {
            result = result.replacingOccurrences(of: home, with: "/Users/\(placeholder)")
        }
        result = replace(userPathRegex, in: result, with: "$1\(placeholder)")
        return result
    }

    /// 截断前先脱敏，避免把一个完整 Token 截成仍可辨识的前缀。
    static func summary(_ text: String, maxLength: Int = 200) -> String {
        let redacted = singleLine(redact(text))
        return String(redacted.prefix(max(0, maxLength)))
    }

    /// 保留文本尾部（例如命令 stderr），同样先脱敏再按字符边界截断。
    static func tail(_ text: String, maxLength: Int = 200) -> String {
        let redacted = singleLine(redact(text))
        return String(redacted.suffix(max(0, maxLength)))
    }

    static func maskedIdentifier(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        guard value.count >= 8 else { return placeholder }
        return String(value.prefix(8)) + "…"
    }

    static func singleLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// 按 UTF-8 字节上限截断，但只在完整 Unicode 标量边界切分。
    static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var used = 0
        var output = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let length = String(scalar).utf8.count
            guard used + length <= maxBytes else { break }
            output.append(scalar)
            used += length
        }
        return String(output)
    }

    private static func replace(_ regex: NSRegularExpression,
                                in text: String,
                                with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func replace(_ regex: NSRegularExpression,
                                in text: String,
                                transform: (NSTextCheckingResult, String) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var output = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor,
                                                     length: match.range.location - cursor))
            }
            output += transform(match, text)
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return output
    }
}
