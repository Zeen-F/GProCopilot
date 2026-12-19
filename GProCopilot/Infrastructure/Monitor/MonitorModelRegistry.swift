import Foundation

/// 机型注册表中的一个条目。
struct MonitorModel: Codable, Equatable, Identifiable {
    /// 内部机型标识，同时作为持久化 profile 的 modelID。
    let id: String
    /// 用户可见名称。
    let displayName: String
    /// 该机型对应的 EDID 产品标识；`nil` 表示尚未取得/未验证。
    let edidIdentifier: String?
    /// 设备页/侧边栏使用的简短描述。
    let subtitle: String?

    var isIdentified: Bool { edidIdentifier != nil }
}

enum MonitorModelResolution: Equatable {
    case identified(MonitorModel, identifier: String?)
    case unknown(identifier: String?)
    case unavailable

    var model: MonitorModel? {
        if case .identified(let model, _) = self { return model }
        return nil
    }

    var identifier: String? {
        switch self {
        case .identified(_, let identifier), .unknown(let identifier):
            return identifier
        case .unavailable:
            return nil
        }
    }
}

/// 显示器 EDID、机型与显示名称的映射表。
enum MonitorModelRegistry {
    /// 机型未知或尚未验证时统一显示的名称。
    static let unknownDisplayName = "MiMonitor"

    /// macOS/CoreAudio 暴露的 EDID 产品名。它用于匹配显示器音频输出，
    /// 不是用户可见的机型名。
    static let edidProductName = "Mi Monitor"

    static let gPro27U2026 = MonitorModel(
        id: "G Pro 27U 2026",
        displayName: "G Pro 27U 2026",
        edidIdentifier: "XMI3009",
        subtitle: "4K Mini LED Monitor")

    static let gPro27U = MonitorModel(
        id: "G Pro 27U",
        displayName: "G Pro 27U",
        edidIdentifier: "XMI27B3",
        subtitle: "4K Mini LED Monitor")

    static let gPro32U2026 = MonitorModel(
        id: "G Pro 32U 2026",
        displayName: "G Pro 32U 2026",
        edidIdentifier: "XMI300A",
        subtitle: "4K Mini LED Monitor")

    static let unidentified = MonitorModel(
        id: "Unknown",
        displayName: unknownDisplayName,
        edidIdentifier: nil,
        subtitle: "Monitor")

    /// 所有已定义机型，包含尚未取得 EDID 的预留条目。
    static let allModels: [MonitorModel] = [
        gPro27U2026,
        gPro27U,
        gPro32U2026,
    ]

    /// 只有带 EDID 标识的条目才参与匹配。
    static var matchedModels: [MonitorModel] {
        allModels.filter(\.isIdentified)
    }

    /// 规范化 EDID 标识：3 字母厂商码 + 4 位大写十六进制产品码。
    static func edidIdentifier(manufacturer: String?, productID: Int?) -> String? {
        guard let manufacturer,
              let productID,
              (0...0xFFFF).contains(productID) else { return nil }
        let vendor = manufacturer.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard vendor.count == 3,
              vendor.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return String(format: "%@%04X", vendor, productID)
    }

    static func normalize(edidIdentifier: String?) -> String? {
        guard let raw = edidIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased(),
            raw.count == 7,
            raw.prefix(3).allSatisfy({ $0.isASCII && $0.isLetter }),
            raw.suffix(4).allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return raw
    }

    static func model(forEDIDIdentifier identifier: String?) -> MonitorModel? {
        guard let normalized = normalize(edidIdentifier: identifier) else { return nil }
        return matchedModels.first { $0.edidIdentifier == normalized }
    }

    static func model(forID id: String?) -> MonitorModel? {
        guard let id else { return nil }
        if id == unidentified.id { return unidentified }
        return allModels.first { $0.id == id }
    }

    /// 清洗设备端 `dk_sale_name`：压缩空白并剥离前置品牌/品类词。
    ///
    /// 例：`REDMI 显示器 G Pro 27U 2026` → `G Pro 27U 2026`。
    /// 如果剥离后为空，则回退为规范化空白后的原始字符串。
    static func sanitizeSaleName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let collapsed = trimmed.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let prefixes = ["redmi", "xiaomi", "小米", "显示器", "monitor"]
        var result = collapsed
        while true {
            let lower = result.lowercased()
            var didStrip = false
            for prefix in prefixes where lower.hasPrefix(prefix) {
                let remainder = result.dropFirst(prefix.count)
                // 英文前缀后紧跟英文/数字时视为词的一部分，避免误删。
                if let first = remainder.first,
                   prefix.unicodeScalars.allSatisfy({ $0.isASCII }),
                   first.isASCII, first.isLetter || first.isNumber {
                    continue
                }
                result = String(remainder).trimmingCharacters(in: .whitespacesAndNewlines)
                didStrip = true
                break
            }
            if !didStrip { break }
        }
        let stripped = result.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return stripped.isEmpty ? collapsed : stripped
    }

    /// 按清洗后的销售名称（忽略大小写）匹配注册表中的已知机型。
    static func model(forSaleName raw: String?) -> MonitorModel? {
        guard let raw else { return nil }
        let normalized = sanitizeSaleName(raw)
        guard !normalized.isEmpty else { return nil }
        return allModels.first { model in
            guard model.id != unidentified.id else { return false }
            return model.id.caseInsensitiveCompare(normalized) == .orderedSame
                || model.displayName.caseInsensitiveCompare(normalized) == .orderedSame
        }
    }

    static func resolve(_ result: MonitorEDIDReadResult) -> MonitorModelResolution {
        switch result {
        case .unavailable:
            return .unavailable
        case .available(let identity):
            let identifier = identity.identifier
            if let model = model(forEDIDIdentifier: identifier) {
                return .identified(model, identifier: identifier)
            }
            return .unknown(identifier: identifier)
        }
    }
}

/// 绑定在已保存显示器身份上的机型档案。
///
/// 它只描述「上一次在受信任连接上验证过的显示器型号」，不代表当前一定
/// 在线。UI 只有在当前 Agent 身份与 `SavedMonitor.deviceId` 匹配时才读取它。
struct MonitorProfile: Codable, Equatable {
    /// 原始 EDID 产品标识；未知机型也会保留（例如 XMI1234）。
    let edidIdentifier: String?
    /// 注册表内部机型 ID；未知机型为 `Unknown`。
    let modelID: String
    /// 写入时解析出的显示名；读取时始终以注册表为准。
    let displayName: String
    /// 最近一次从当前 EDID 成功验证的时间。
    let lastVerifiedAt: Date
    /// EDID 产品名（通常 Mi Monitor），仅作诊断信息。
    let productName: String?
    let edidUUID: String?

    static func make(from result: MonitorEDIDReadResult,
                     verifiedAt: Date = Date()) -> MonitorProfile? {
        let resolution = MonitorModelRegistry.resolve(result)
        switch resolution {
        case .unavailable:
            return nil
        case .identified(let model, let identifier):
            return MonitorProfile(
                edidIdentifier: identifier,
                modelID: model.id,
                displayName: model.displayName,
                lastVerifiedAt: verifiedAt,
                productName: result.identity?.productName,
                edidUUID: result.identity?.edidUUID)
        case .unknown(let identifier):
            let model = MonitorModelRegistry.unidentified
            return MonitorProfile(
                edidIdentifier: identifier,
                modelID: model.id,
                displayName: model.displayName,
                lastVerifiedAt: verifiedAt,
                productName: result.identity?.productName,
                edidUUID: result.identity?.edidUUID)
        }
    }

    /// 档案必须与注册表自洽；旧版本/损坏数据回退到未知机型。
    var resolvedModel: MonitorModel? {
        guard let model = MonitorModelRegistry.model(forID: modelID) else { return nil }
        if model.id == MonitorModelRegistry.unidentified.id { return model }
        guard let expected = model.edidIdentifier else { return nil }
        return MonitorModelRegistry.normalize(edidIdentifier: edidIdentifier) == expected
            ? model
            : nil
    }

    var safeDisplayName: String {
        resolvedModel?.displayName ?? MonitorModelRegistry.unknownDisplayName
    }
}
