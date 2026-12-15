import Foundation

/// Agent 启动前所需的部署动作，由 `AdbProvisioner` 执行。
enum AgentProvisionAction: Equatable {
    /// Agent 已经在 TCP 上可用且版本不旧。
    case none
    /// 已安装且进程在跑，只需要建立 TCP 连接。
    case connect
    /// 已安装但进程没跑，需要 am start-foreground-service。
    case startService
    /// 没安装，需要先安装 APK（再授权、启动）。
    case installAndStart
    /// 已安装但是旧版本，需要覆盖安装（保留数据）并重启。
    case updateAndStart
    /// 无法自动恢复（ADB 没连 / 找不到 APK）。
    case blocked(String)
}

enum AgentProvisioning {
    /// Debug / Release 统一使用锁定的正式 applicationId，见 `AgentIdentity`。
    static let package = AgentIdentity.package

    static func plan(adbConnected: Bool,
                     tcpReady: Bool,
                     packageInstalled: Bool,
                     processRunning: Bool,
                     apkAvailable: Bool,
                     installedVersionCode: Int? = nil,
                     bundledVersionCode: Int? = nil) -> AgentProvisionAction {
        // 旧版本优先处理：即使 TCP 已经连上，也要用 bundled APK 覆盖升级。
        if let bundled = bundledVersionCode, bundled > 0,
           let installed = installedVersionCode, installed < bundled {
            guard adbConnected else { return .blocked("ADB 未连接，无法升级 Agent") }
            guard packageInstalled else {
                return apkAvailable ? .installAndStart : .blocked("找不到 Agent APK")
            }
            return apkAvailable ? .updateAndStart : .blocked("找不到 Agent APK")
        }

        if tcpReady { return .none }
        guard adbConnected else { return .blocked("ADB 未连接") }
        if !packageInstalled {
            return apkAvailable ? .installAndStart : .blocked("找不到 Agent APK")
        }
        return processRunning ? .connect : .startService
    }

    /// 判断 ADB 权限查询结果是否满足首次配置要求。
    static func permissionsSatisfied(_ status: String) -> Bool {
        !status.contains("MISSING") && !status.contains("查询失败")
    }
}
