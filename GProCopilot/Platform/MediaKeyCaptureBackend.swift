import ApplicationServices
import Foundation

/// 媒体键接管的运行时模式。
enum MediaKeyCaptureMode: String, CaseIterable, Equatable, Hashable, Identifiable {
    /// 现有 `CGEventTap` 全量拦截路径，需要辅助功能或系统与应用保护覆盖权限。
    case fullAccess
    /// HID `UserKeyMapping` + Carbon `RegisterEventHotKey` 免权限路径。
    case limitedAccess

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .limitedAccess: return "免权限模式"
        case .fullAccess: return "完整权限模式"
        }
    }

    var detail: String {
        switch self {
        case .limitedAccess:
            return "无需授予系统权限，也不会在菜单栏出现权限常驻提示；锁屏或休眠时会暂时交回系统默认控制。"
        case .fullAccess:
            return "通过系统事件拦截接管按键，锁屏界面或连接多台外接显示器时也能稳定生效，但需要授予系统权限。"
        }
    }

    var systemImage: String {
        switch self {
        case .limitedAccess: return "lock.open"
        case .fullAccess: return "lock.shield"
        }
    }

    /// 仅做被动只读授权检查，不调用 `CGEvent.tapCreate` 等主动探针。
    static func defaultPassiveAuthorizationCheck() -> Bool {
        AXIsProcessTrusted()
    }

    /// 解析顺序：环境变量 `GPRO_MEDIA_KEY_MODE`（仅用于真机调试）优先于持久化偏好。
    /// 仅当没有任何有效持久化值时做一次性分流，并把结果立即落盘：
    /// 已被动授权 → `fullAccess`（存量用户无感延续）；否则 → `limitedAccess`。
    static func resolve(defaults: UserDefaults = .standard,
                        environment: [String: String] = ProcessInfo.processInfo.environment,
                        isPassivelyAuthorized: () -> Bool = defaultPassiveAuthorizationCheck)
        -> MediaKeyCaptureMode {
        if let raw = environment["GPRO_MEDIA_KEY_MODE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            switch raw.lowercased() {
            case "limited", "limitedaccess", "limited_access":
                return .limitedAccess
            case "full", "fullaccess", "full_access":
                return .fullAccess
            default:
                break
            }
        }
        if let raw = defaults.string(forKey: AppPreferenceKey.mediaKeyCaptureMode),
           let mode = MediaKeyCaptureMode(rawValue: raw) {
            return mode
        }
        let resolved: MediaKeyCaptureMode = isPassivelyAuthorized() ? .fullAccess : .limitedAccess
        defaults.set(resolved.rawValue, forKey: AppPreferenceKey.mediaKeyCaptureMode)
        return resolved
    }
}

/// 事前捕获计划的输入状态快照。
struct MediaKeyCaptureState: Equatable {
    var canControl: Bool
    var targetAttached: Bool
    var brightnessKeysEnabled: Bool
    var volumeKeysEnabled: Bool
    var brightnessSyncActive: Bool
    var targetMode: BrightnessKeyTargetMode
    var builtinAvailable: Bool
    /// 除目标外接屏外是否还存在其他外接屏；用于判断单外接屏合盖/台式机场景。
    var hasOtherExternalDisplay: Bool = false
    var audioOutputMatches: Bool
}

/// 状态变化时提前算出的接管键集合，供 Limited Access 安装/卸载 HID 映射。
///
/// 与逐事件判定的区别：`followMouse` 依赖内建屏可用或不存在其他外接屏时的稳定路由；
/// 三屏以上的边缘路由仍由 `InputCoordinator.handleMediaKeyTrigger` 触发时实时决定，
/// 后续如需扩展只需在 `resolve` 中增加条件。
struct MediaKeyCapturePlan: Equatable {
    let keys: Set<MediaKeyKind>

    static let empty = MediaKeyCapturePlan(keys: [])

    static func resolve(_ state: MediaKeyCaptureState) -> MediaKeyCapturePlan {
        guard state.canControl, state.targetAttached else { return .empty }

        var keys: Set<MediaKeyKind> = []
        if state.brightnessKeysEnabled {
            let captured: Bool
            if state.brightnessSyncActive {
                captured = state.builtinAvailable
            } else {
                switch state.targetMode {
                case .externalOnly:
                    captured = true
                case .followMouse:
                    captured = state.builtinAvailable || !state.hasOtherExternalDisplay
                }
            }
            if captured {
                keys.insert(.brightnessUp)
                keys.insert(.brightnessDown)
            }
        }
        if state.volumeKeysEnabled && state.audioOutputMatches {
            keys.insert(.volumeUp)
            keys.insert(.volumeDown)
            keys.insert(.mute)
        }
        return MediaKeyCapturePlan(keys: keys)
    }
}

/// 媒体键事件捕获后端：`FullAccessEventTapBackend` 与 `LimitedAccessHIDBackend` 的统一接口。
protocol MediaKeyCaptureBackend: AnyObject {
    var isAvailable: Bool { get }
    var onTrigger: ((MediaKeyKind) -> Void)? { get set }
    var onAvailabilityChanged: (() -> Void)? { get set }

    func apply(plan: MediaKeyCapturePlan)
    func stop()
    func suspendForSystemLock()
    func resumeAfterSystemUnlock()
}

extension MediaKeyCaptureBackend {
    var isAvailable: Bool { true }
}
