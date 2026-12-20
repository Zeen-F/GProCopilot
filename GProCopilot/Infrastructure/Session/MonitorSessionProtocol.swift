import Foundation

/// 设备端 Agent 在 hello 中声明的能力位。
struct MonitorCapabilities: Equatable, Sendable {
    var versionCode: Int = 0
    var versionName: String = ""
    var jniRead: Bool = false
    var jniWrite: Bool = false
    var pqRefresh: Bool = false
    var backlightRamp: Bool = false
    var sourceSwitch: Bool = false
    var stateEvents: Bool = false
    var colorfulLed: Bool = true
    /// 旧版 Agent 没有这三个能力位，缺失时按不支持处理（隐藏高级控件）。
    var soundEffect: Bool = false
    var usbCControl: Bool = false
    var systemSettings: Bool = false
    /// 只读信号域探测（HDR / SDR）。旧 Agent 不支持时，跨域写回一律放弃。
    var videoSignal: Bool = false
    /// 准星刷新：写 `front_sight_index` 后让 tvplayer 重读并更新悬浮层。
    /// 旧 Agent 不支持时回退到画面模式往返（会黑屏）。
    var frontSightRefresh: Bool = false

    static let none = MonitorCapabilities()

    /// 全能力占位配置。`versionCode` 固定为 0，表示“未从握手获得版本”，
    /// 避免缺失 caps 被误判为可自动升级的旧版本 Agent。
    static let full = MonitorCapabilities(
        versionCode: 0,
        versionName: "",
        jniRead: true,
        jniWrite: true,
        pqRefresh: true,
        backlightRamp: true,
        sourceSwitch: true,
        stateEvents: true,
        soundEffect: true,
        usbCControl: true,
        systemSettings: true,
        videoSignal: true,
        frontSightRefresh: true
    )
    /// 缺失的字段按“支持”处理：旧 Agent 不应因为少了某个开关位而被禁用。
    static func parse(from map: [String: Any]?) -> MonitorCapabilities {
        guard let map else { return .full }
        func flag(_ key: String) -> Bool {
            guard let entry = map[key] else { return true }
            guard let number = entry as? NSNumber else { return false }
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            return number.intValue == 1
        }
        /// 新增能力位反过来：旧 Agent 没声明就是没有。
        func optionalFlag(_ key: String) -> Bool {
            guard let entry = map[key] else { return false }
            guard let number = entry as? NSNumber else { return false }
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            return number.intValue == 1
        }
        var versionCode = 0
        if let number = map["versionCode"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            versionCode = number.intValue
        }
        var versionName = ""
        if let text = map["versionName"] as? String { versionName = text }

        return MonitorCapabilities(
            versionCode: versionCode,
            versionName: versionName,
            jniRead: flag("jniExec"),
            jniWrite: flag("jniWrite"),
            pqRefresh: flag("pqRefresh"),
            backlightRamp: flag("backlightRamp"),
            sourceSwitch: flag("sourceSwitch"),
            stateEvents: flag("stateEvents"),
            colorfulLed: flag("colorfulLed"),
            soundEffect: optionalFlag("soundEffect"),
            usbCControl: optionalFlag("usbCControl"),
            systemSettings: optionalFlag("systemSettings"),
            videoSignal: optionalFlag("videoSignal"),
            frontSightRefresh: optionalFlag("frontSightRefresh")
        )
    }
}

/// 输入信号的真实 HDR 域。由设备端 `MtkTvAVMode.getVideoInfoValue(HDR_EOTF_TYPE)` 读取，
/// 与 `g_video__picture_mode` / `vid_hdr` 等“画面设置”键无关。
struct VideoSignalInfo: Equatable, Sendable {
    /// MTVDO `VIDEOINFO_HDR_TYPE_*` 枚举原值，0 = SDR（具体数值随平台）。
    var hdrType: Int
    var isHDR: Bool
}

/// Agent 返回或主动推送的轻量设备状态（音量/静音/背光）。
struct MonitorDeviceState: Equatable, Sendable {
    var volume: Int?
    var muted: Bool?
    var backlight: Int?
    /// 仅在信号源刷新时请求；nil 表示本次没有探测。
    var desktopActive: Bool?
}

/// 声音预设的当前状态（jsonstore moduleid = 4 的激活行 + 输出设备镜像）。
struct SoundEffectState: Equatable, Sendable {
    static let eqBandCount = 5

    var activeModeId: Int
    var dapSurround: Int
    var dapDialogueEnhance: Int
    var dapBassEnhance: Int
    var eqLevels: [Int]
    var outputDevice: Int

    init(activeModeId: Int, dapSurround: Int, dapDialogueEnhance: Int,
         dapBassEnhance: Int, eqLevels: [Int], outputDevice: Int) {
        self.activeModeId = activeModeId
        self.dapSurround = dapSurround
        self.dapDialogueEnhance = dapDialogueEnhance
        self.dapBassEnhance = dapBassEnhance
        self.eqLevels = eqLevels
        self.outputDevice = outputDevice
    }

    init?(json: [String: Any]) {
        guard let active = (json["activeModeId"] as? NSNumber)?.intValue,
              let surround = (json["dapSurround"] as? NSNumber)?.intValue,
              let dialogue = (json["dapDialogueEnhance"] as? NSNumber)?.intValue,
              let bass = (json["dapBassEnhance"] as? NSNumber)?.intValue,
              let output = (json["outputDevice"] as? NSNumber)?.intValue,
              let levels = json["eqLevels"] as? [Any] else { return nil }
        let values = levels.compactMap { ($0 as? NSNumber)?.intValue }
        guard values.count == Self.eqBandCount else { return nil }
        self.init(activeModeId: active, dapSurround: surround,
                  dapDialogueEnhance: dialogue, dapBassEnhance: bass,
                  eqLevels: values, outputDevice: output)
    }
}

/// 会话连接状态机。
enum MonitorSessionState: Equatable, Sendable {
    case disconnected
    case connecting(AgentEndpoint)
    case connected(AgentEndpoint, MonitorCapabilities)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var endpoint: AgentEndpoint? {
        switch self {
        case .connecting(let ep), .connected(let ep, _): return ep
        case .disconnected, .failed: return nil
        }
    }

    var capabilities: MonitorCapabilities {
        if case .connected(_, let caps) = self { return caps }
        return .none
    }
}

/// 会话向管线和协调器广播的事件。
enum MonitorSessionEvent: Equatable, Sendable {
    case stateChanged(MonitorSessionState)
    case deviceState(MonitorDeviceState, source: String)
}

/// 统一的会话错误。
enum MonitorSessionError: Error, LocalizedError, Equatable {
    case notConnected
    case unsupportedCapability(String)
    case commandFailed(String)
    case commandFailure(String, DiagnosticErrorDetail)
    case invalidResponse
    case connectionFailed(String)
    case connectionFailure(String, DiagnosticErrorDetail)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "显示器会话未连接"
        case .unsupportedCapability(let name):
            return "设备端 Agent 不支持 \(name)"
        case .commandFailed(let message):
            return message
        case .commandFailure(let message, _):
            return message
        case .invalidResponse:
            return "设备端返回了无法解析的响应"
        case .connectionFailed(let message):
            return message
        case .connectionFailure(let message, _):
            return message
        }
    }

    /// 附加在错误上的结构化诊断详情；旧路径构造的纯文案错误为 nil。
    var diagnosticDetail: DiagnosticErrorDetail? {
        switch self {
        case .commandFailure(_, let detail), .connectionFailure(_, let detail):
            return detail
        default:
            return nil
        }
    }
}

/// 控制管线与协调器使用的设备会话接口。
protocol MonitorSessionProtocol: Sendable {
    var state: MonitorSessionState { get async }
    func subscribe() async -> AsyncStream<MonitorSessionEvent>

    @discardableResult
    func connect(to endpoint: AgentEndpoint,
                 credentials: AgentCredentials) async throws -> MonitorCapabilities
    func disconnect() async

    /// 最近一次连接/会话失败的诊断详情；未被结构化错误覆盖的替身返回 nil。
    func lastFailureDetail() async -> DiagnosticErrorDetail?

    func ping() async throws -> TimeInterval
    func ping(timeout: TimeInterval) async throws -> TimeInterval
    func fetchState() async throws -> MonitorDeviceState
    func fetchState(includeDesktop: Bool) async throws -> MonitorDeviceState
    func setVolume(_ value: Int, unmute: Bool) async throws -> MonitorDeviceState
    func setMuted(_ muted: Bool) async throws -> MonitorDeviceState
    func setBacklight(_ value: Int) async throws -> Int
    func rampBacklight(to value: Int, durationMs: Int) async throws
    func getSettings(_ keys: [String]) async throws -> [String: String]
    func getSettings(_ keys: [String], namespace: String) async throws -> [String: String]
    /// 读取单个设置项（`setting.get`）。未设置时返回空字符串。
    func getSetting(_ key: String, namespace: String) async throws -> String
    func setSetting(_ key: String, value: String) async throws
    func setSetting(_ key: String, value: String, namespace: String) async throws
    func jniBatchGet(_ keys: [String]) async throws -> [String: String]
    func jniSet(_ key: String, value: Int, upd: Int) async throws
    /// 只读查询当前输入信号真实的 HDR 域；旧 Agent 不支持时抛 unsupportedCapability。
    func videoSignalInfo() async throws -> VideoSignalInfo
    /// 写 `front_sight_index` 后刷新 tvplayer 的准星悬浮层；旧 Agent 不支持时抛错。
    func frontSightRefresh() async throws
    func jniColorGains(red: Int, green: Int, blue: Int) async throws
    func jniHdrToneMapping(_ value: Int, upd: Int) async throws
    func setColorfulLed(mode: String, illumination: Int?, colorTemp: Int?, colorValue: Int?) async throws
    func refreshPq() async throws
    func switchSource(_ input: Int) async throws
    func soundEffectGet() async throws -> SoundEffectState
    func soundEffectSet(_ params: [String: Any]) async throws -> SoundEffectState
    func usbCSet(usbCType: Int?, usbPowerSupply: Int?) async throws
}

extension MonitorSessionProtocol {
    func lastFailureDetail() async -> DiagnosticErrorDetail? { nil }

    func ping(timeout: TimeInterval) async throws -> TimeInterval {
        try await ping()
    }

    func fetchState(includeDesktop: Bool) async throws -> MonitorDeviceState {
        try await fetchState()
    }

    func videoSignalInfo() async throws -> VideoSignalInfo {
        throw MonitorSessionError.unsupportedCapability("video.info")
    }

    func frontSightRefresh() async throws {
        throw MonitorSessionError.unsupportedCapability("frontsight.refresh")
    }

    func getSettings(_ keys: [String], namespace: String) async throws -> [String: String] {
        guard namespace == "global" else {
            throw MonitorSessionError.unsupportedCapability("setting.getBatch ns=\(namespace)")
        }
        return try await getSettings(keys)
    }

    func getSetting(_ key: String, namespace: String) async throws -> String {
        let values = try await getSettings([key], namespace: namespace)
        return values[key] ?? ""
    }

    func setSetting(_ key: String, value: String, namespace: String) async throws {
        guard namespace == "global" else {
            throw MonitorSessionError.unsupportedCapability("setting.set ns=\(namespace)")
        }
        try await setSetting(key, value: value)
    }

    func soundEffectGet() async throws -> SoundEffectState {
        throw MonitorSessionError.unsupportedCapability("soundEffectGet")
    }

    func soundEffectSet(_ params: [String: Any]) async throws -> SoundEffectState {
        throw MonitorSessionError.unsupportedCapability("soundEffectSet")
    }

    func usbCSet(usbCType: Int?, usbPowerSupply: Int?) async throws {
        throw MonitorSessionError.unsupportedCapability("usbCSet")
    }
}
