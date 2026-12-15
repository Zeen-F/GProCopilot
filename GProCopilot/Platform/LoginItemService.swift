import Foundation
import ServiceManagement

/// 登录自启动的稳定状态，隔离 `SMAppService.Status` 与测试替身。
enum LoginItemStatus: Equatable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound
    case failed(String)

    var label: String {
        switch self {
        case .enabled: return "已开启"
        case .notRegistered: return "未注册"
        case .requiresApproval: return "待用户批准"
        case .notFound: return "未找到登录项"
        case .failed(let message): return "失败：\(message)"
        }
    }
}

/// 系统登录项底层调用；测试可注入替身，避免改写本机 BTM 状态。
protocol LoginItemBackend {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

struct SMAppServiceLoginItemBackend: LoginItemBackend {
    var status: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .failed("未知的登录项状态")
        }
    }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// 基于 macOS 13+ `SMAppService.mainApp` 的登录自启动管理。
///
/// 持久化用户意图（`gpro.autostart.desired`），区分用户主动切换与启动静默对账：
/// 用户开启遇到待批准时会打开系统设置；启动对账只暴露状态，不弹出系统设置。
struct LoginItemService {
    private let backend: LoginItemBackend
    private let defaults: UserDefaults
    private let logger: AppLogger

    init(backend: LoginItemBackend = SMAppServiceLoginItemBackend(),
         defaults: UserDefaults = .standard,
         logger: AppLogger = .shared) {
        self.backend = backend
        self.defaults = defaults
        self.logger = logger
    }

    var status: LoginItemStatus {
        backend.status
    }

    var isEnabled: Bool {
        status == .enabled
    }

    /// 已持久化的用户意图；首次升级前可能尚未写入。
    var desiredEnabled: Bool? {
        defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool
    }

    func openLoginItemsSettings() {
        backend.openSystemSettingsLoginItems()
    }

    /// 用户主动开关：先写入意图，再调用系统接口。
    ///
    /// 开启后若系统状态为 `.requiresApproval`，主动打开系统设置引导批准。
    @discardableResult
    func setEnabled(_ enabled: Bool) -> LoginItemStatus {
        defaults.set(enabled, forKey: AppPreferenceKey.autostartDesired)
        if enabled {
            do {
                try backend.register()
                let updated = backend.status
                if updated == .requiresApproval {
                    backend.openSystemSettingsLoginItems()
                    logger.log(.warn, module: "Autostart", "登录项需要用户在系统设置中批准")
                    return .requiresApproval
                }
                if case .failed = updated {
                    logger.log(.warn, module: "Autostart", "登录项注册未生效：\(updated.label)")
                }
                return updated
            } catch {
                let message = error.localizedDescription
                logger.log(.error, module: "Autostart", "登录自启注册失败：\(message)")
                return .failed(message)
            }
        } else {
            do {
                try backend.unregister()
                return backend.status
            } catch {
                let message = error.localizedDescription
                logger.log(.error, module: "Autostart", "登录自启取消失败：\(message)")
                return .failed(message)
            }
        }
    }

    /// 启动静默对账：覆盖安装导致 BTM 绑定失效时自动重新注册一次。
    ///
    /// 遇到 `.requiresApproval` 或 `.failed` 时不主动打开系统设置，只返回状态
    /// 交给设置页横幅引导；首次升级时若系统状态已开启则回填用户意图。
    @discardableResult
    func reconcileOnLaunch() -> LoginItemStatus {
        let current = backend.status
        let desired = defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool
        if desired == nil, current == .enabled {
            defaults.set(true, forKey: AppPreferenceKey.autostartDesired)
            logger.log(.info, module: "Autostart", "回填登录自启用户意图为开启")
            return current
        }
        guard desired == true else { return current }

        switch current {
        case .notRegistered, .notFound:
            do {
                try backend.register()
                let updated = backend.status
                logger.log(.info, module: "Autostart", "启动对账重新注册登录项：\(updated.label)")
                if updated == .requiresApproval {
                    logger.log(.warn, module: "Autostart", "启动对账后登录项仍需用户批准")
                }
                return updated
            } catch {
                let message = error.localizedDescription
                logger.log(.warn, module: "Autostart", "启动对账注册登录项失败：\(message)")
                return .failed(message)
            }
        case .requiresApproval:
            logger.log(.warn, module: "Autostart", "启动对账发现登录项待用户批准，不自动打开系统设置")
            return current
        case .enabled, .failed:
            return current
        }
    }
}
