import Foundation

/// 纯函数版本号模型：支持可选 `v`/`V` 前缀与预发布后缀，按数字段比较。
struct AppVersion: Equatable, Comparable, Sendable {
    let components: [Int]
    let prerelease: String?

    init?(_ raw: String) {
        var text = raw
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        guard !text.isEmpty,
              !text.contains(where: { $0.isWhitespace }) else {
            return nil
        }

        let core: String
        var suffix: String?
        if let dash = text.firstIndex(of: "-") {
            core = String(text[..<dash])
            let rawSuffix = String(text[text.index(after: dash)...])
            guard !rawSuffix.isEmpty else { return nil }
            let allowed = CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-")
            guard rawSuffix.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
            suffix = rawSuffix
        } else {
            core = text
        }

        guard !core.isEmpty else { return nil }
        let pieces = core.split(separator: ".", omittingEmptySubsequences: false)
        guard !pieces.isEmpty else { return nil }

        var parsed: [Int] = []
        for piece in pieces {
            guard !piece.isEmpty,
                  piece.allSatisfy({ $0.isNumber }),
                  let value = Int(piece) else {
                return nil
            }
            parsed.append(value)
        }

        self.components = parsed
        self.prerelease = suffix
    }

    var isPrerelease: Bool {
        prerelease != nil
    }

    var displayString: String {
        let core = components.map(String.init).joined(separator: ".")
        if let prerelease { return "\(core)-\(prerelease)" }
        return core
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.compare(to: rhs) == .orderedSame
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.compare(to: rhs) == .orderedAscending
    }

    private func compare(to other: AppVersion) -> ComparisonResult {
        let count = max(components.count, other.components.count)
        for index in 0..<count {
            let lhs = index < components.count ? components[index] : 0
            let rhs = index < other.components.count ? other.components[index] : 0
            if lhs != rhs {
                return lhs < rhs ? .orderedAscending : .orderedDescending
            }
        }
        switch (prerelease, other.prerelease) {
        case (nil, nil):
            return .orderedSame
        case (nil, _):
            return .orderedDescending
        case (_, nil):
            return .orderedAscending
        case let (lhs?, rhs?):
            return lhs.compare(rhs, options: [.numeric, .caseInsensitive])
        }
    }
}
