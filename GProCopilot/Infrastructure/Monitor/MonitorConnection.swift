import Foundation

/// 局域网发现的候选显示器。
///
/// 只承载 ADB 探测得到的只读信息；发现阶段不会安装、配对或修改设备。
struct MonitorCandidate: Equatable, Identifiable {
    let host: String
    let model: String
    let manufacturer: String?
    let serial: String?

    var id: String { host }

    /// 按 MiTV、Mi Monitor、Redmi Monitor 或 Xiaomi TV 名称识别候选设备。
    var isLikelyMonitor: Bool {
        let text = [model, manufacturer ?? ""]
            .joined(separator: " ")
            .lowercased()
        return text.contains("mitv")
            || text.contains("mi monitor")
            || text.contains("redmi monitor")
            || text.contains("xiaomi tv")
    }

    var displayName: String {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? host : "\(name)（\(host)）"
    }
}

/// 最近一次通过协议 v3 认证与设备身份校验的显示器。
/// `deviceId` 来自配对后
/// `AgentCredentials` 固定下来的 16 字节设备身份；`adbSerial` 只作为 IP
/// 变化时的发现线索，不用于替代认证。
struct SavedMonitor: Codable, Equatable {
    let host: String
    let port: Int
    let deviceId: String?
    let model: String?
    let adbSerial: String?
    let packageName: String
    /// 可选 EDID 机型档案，字段缺失时解码为 nil。
    /// 只有 Profile 存在且当前身份校验通过时才允许显示缓存的机型名。
    var profile: MonitorProfile?
    /// 无线连接时从显示器 `Settings.System` 的 `dk_sale_name` 读取并清洗后的销售名称。
    /// 旧版本数据缺少该字段时解码为 nil。
    var saleModelName: String?
    /// 最近一次解析到的显示器 MAC 地址；阶段 A 仅预留字段，旧数据解码为 nil。
    var macAddress: String?
    /// 最近一次成功连接时间；阶段 A 仅预留字段，旧数据解码为 nil。
    var lastConnectedAt: Date?

    init(host: String, port: Int, deviceId: String?, model: String?,
         adbSerial: String?, packageName: String,
         profile: MonitorProfile? = nil,
         saleModelName: String? = nil,
         macAddress: String? = nil,
         lastConnectedAt: Date? = nil) {
        self.host = host
        self.port = port
        self.deviceId = deviceId
        self.model = model
        self.adbSerial = adbSerial
        self.packageName = packageName
        self.profile = profile
        self.saleModelName = saleModelName
        self.macAddress = macAddress
        self.lastConnectedAt = lastConnectedAt
    }

    private enum CodingKeys: String, CodingKey {
        case host, port, deviceId, model, adbSerial, packageName, profile, saleModelName
        case macAddress, lastConnectedAt
    }

    /// profile / saleModelName / 新增字段缺失、损坏或过时时仅忽略该字段，连接记录仍可使用。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(Int.self, forKey: .port)
        deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        adbSerial = try container.decodeIfPresent(String.self, forKey: .adbSerial)
        packageName = try container.decode(String.self, forKey: .packageName)
        profile = (try? container.decodeIfPresent(MonitorProfile.self,
                                                  forKey: .profile)) ?? nil
        saleModelName = (try? container.decodeIfPresent(String.self,
                                                        forKey: .saleModelName)) ?? nil
        macAddress = (try? container.decodeIfPresent(String.self,
                                                     forKey: .macAddress)) ?? nil
        lastConnectedAt = (try? container.decodeIfPresent(Date.self,
                                                          forKey: .lastConnectedAt)) ?? nil
    }
}

/// 连接工作流中的用户可见错误。
struct MonitorConnectionError: LocalizedError, Equatable {
    let message: String

    init(_ message: String) { self.message = message }

    var errorDescription: String? { message }
}

/// 将最近一次成功配置的显示器保存为 UserDefaults JSON 数据，不表示实时连接状态。
enum MonitorConnectionPreferences {
    static let key = AppPreferenceKey.savedMonitor

    static func load(from defaults: UserDefaults = .standard,
                     onDecodeFailure: ((Error) -> Void)? = nil) -> SavedMonitor? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try JSONDecoder().decode(SavedMonitor.self, from: data)
        } catch {
            onDecodeFailure?(error)
            return nil
        }
    }

    static func save(_ monitor: SavedMonitor, to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(monitor) else { return }
        defaults.set(data, forKey: key)
    }

    static func clear(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

