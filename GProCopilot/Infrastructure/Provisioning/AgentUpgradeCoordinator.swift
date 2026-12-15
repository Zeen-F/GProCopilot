import Foundation

/// 显示器端 Agent 自动升级的 UI 状态。
enum AgentUpgradeState: Equatable {
    case idle
    case upgrading
    case succeeded
    case failed(String)
}

/// Agent 自动升级的触发判定：仅当内置版本有效且握手明确返回有效旧版本时触发。
enum AgentUpgradePolicy {
    static func shouldUpgrade(remoteVersionCode: Int, bundledVersionCode: Int?) -> Bool {
        guard let bundled = bundledVersionCode, bundled > 0 else { return false }
        return remoteVersionCode > 0 && remoteVersionCode < bundled
    }
}

enum AgentUpgradeError: LocalizedError, Equatable {
    case settingFailed(String)
    case adbConnectTimeout(attempts: Int, lastState: String)
    case installFailed(String)
    case reconnectFailed(String)
    case versionNotUpdated(expected: Int, actual: Int)

    var errorDescription: String? {
        switch self {
        case .settingFailed(let message):
            return message
        case .adbConnectTimeout(let attempts, let lastState):
            return "ADB 连接超时（尝试 \(attempts) 次，最后状态：\(lastState)）"
        case .installFailed(let message):
            return "原地安装失败：\(message)"
        case .reconnectFailed(let message):
            return "升级后重连失败：\(message)"
        case .versionNotUpdated(let expected, let actual):
            return "升级后版本仍为 \(actual)，未达到内置版本 \(expected)"
        }
    }
}

struct AgentUpgradeRequest: Equatable {
    let host: String
    let endpoint: AgentEndpoint
    let credentials: AgentCredentials
    let package: String
    let remoteVersionCode: Int
    let bundledVersionCode: Int
}

enum AgentUpgradeOutcome: Equatable {
    case upgraded(MonitorCapabilities)
    case failed(message: String, connectedCaps: MonitorCapabilities?)
}

/// 五步零接触原地升级协作器：
/// 快照 `adb_enabled` → 按需临时开启 → 带退避 ADB 连接 → 保留凭据覆盖安装 → 重连并恢复原开关。
@MainActor
struct AgentUpgradeCoordinator {
    typealias ConnectAdb = @Sendable (String) -> AdbConnectRetryResult
    typealias UpgradeAgent = @Sendable (String, String) -> Result<Void, Error>
    typealias RestoreAdbViaShell = @Sendable (String) -> Bool

    let session: MonitorSessionProtocol
    let connectAdb: ConnectAdb
    let upgradeAgent: UpgradeAgent
    let restoreAdbViaShell: RestoreAdbViaShell?
    let logger: (LogLevel, String) -> Void
    let now: () -> Date

    func execute(_ request: AgentUpgradeRequest) async -> AgentUpgradeOutcome {
        let started = now()
        log(.info,
            "开始自动升级显示器端 Agent：host=\(request.host)，版本 \(request.remoteVersionCode) → \(request.bundledVersionCode)")

        var wasAdbEnabled: Bool?
        let snapshotStart = now()
        do {
            let raw = try await session.getSetting("adb_enabled", namespace: "global")
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let enabled = trimmed == "1"
            wasAdbEnabled = enabled
            log(.info,
                "Step1 读取 global/adb_enabled=\(trimmed.isEmpty ? "空" : trimmed)，"
                + "wasAdbEnabled=\(enabled)，耗时 \(elapsedMs(since: snapshotStart))ms")
        } catch {
            log(.warn,
                "Step1 读取 global/adb_enabled 失败：\(describe(error))，"
                + "耗时 \(elapsedMs(since: snapshotStart))ms")
            let caps = await connectedCaps()
            return .failed(message: "读取设备 ADB 开关失败：\(describe(error))",
                           connectedCaps: caps)
        }

        var primaryError: String?
        do {
            if wasAdbEnabled == false {
                let enableStart = now()
                do {
                    try await session.setSetting("adb_enabled", value: "1", namespace: "global")
                    log(.info,
                        "Step2 已临时写入 global/adb_enabled=1，"
                        + "耗时 \(elapsedMs(since: enableStart))ms")
                } catch {
                    log(.warn,
                        "Step2 临时写入 global/adb_enabled=1 失败：\(describe(error))，"
                        + "耗时 \(elapsedMs(since: enableStart))ms")
                    throw AgentUpgradeError.settingFailed("临时开启 ADB 失败：\(describe(error))")
                }
            } else {
                log(.info, "Step2 原 adb_enabled=1，跳过开启步骤")
            }

            let connectStart = now()
            let connectResult = await Task.detached(priority: .userInitiated) { [connectAdb, host = request.host] in
                connectAdb(host)
            }.value
            if connectResult.connected {
                log(.info,
                    "Step3 adb connect 成功：第 \(connectResult.attempts) 次尝试，"
                    + "耗时 \(elapsedMs(since: connectStart))ms")
            } else {
                log(.warn,
                    "Step3 adb connect 超时：尝试 \(connectResult.attempts) 次，"
                    + "lastState=\(connectResult.lastState)，耗时 \(elapsedMs(since: connectStart))ms")
                throw AgentUpgradeError.adbConnectTimeout(attempts: connectResult.attempts,
                                                          lastState: connectResult.lastState)
            }

            let installStart = now()
            let installResult = await Task.detached(priority: .userInitiated) {
                [upgradeAgent, host = request.host, package = request.package] in
                upgradeAgent(host, package)
            }.value
            switch installResult {
            case .success:
                log(.info,
                    "Step4 原地覆盖安装成功（保留凭据），"
                    + "耗时 \(elapsedMs(since: installStart))ms")
            case .failure(let error):
                log(.error,
                    "Step4 原地覆盖安装失败：\(describe(error))，"
                    + "耗时 \(elapsedMs(since: installStart))ms")
                throw AgentUpgradeError.installFailed(describe(error))
            }

            let reconnectStart = now()
            let newCaps: MonitorCapabilities
            do {
                newCaps = try await session.connect(to: request.endpoint,
                                                    credentials: request.credentials)
            } catch {
                log(.error,
                    "Step5 升级后 v3 重连失败：\(describe(error))，"
                    + "耗时 \(elapsedMs(since: reconnectStart))ms")
                throw AgentUpgradeError.reconnectFailed(describe(error))
            }
            log(.info,
                "Step5 升级后 v3 握手成功：versionCode \(newCaps.versionCode)，"
                + "耗时 \(elapsedMs(since: reconnectStart))ms")
            guard newCaps.versionCode >= request.bundledVersionCode else {
                throw AgentUpgradeError.versionNotUpdated(expected: request.bundledVersionCode,
                                                          actual: newCaps.versionCode)
            }
        } catch {
            primaryError = describe(error)
        }

        var restoreFailure: String?
        if wasAdbEnabled == false {
            let restoreStart = now()
            switch await restoreAdbDisabled(request) {
            case .success:
                log(.info,
                    "Step5 已恢复 global/adb_enabled=0，"
                    + "耗时 \(elapsedMs(since: restoreStart))ms")
            case .failure(let reason):
                restoreFailure = reason
                log(.error,
                    "Step5 恢复 global/adb_enabled=0 失败：\(reason)，"
                    + "耗时 \(elapsedMs(since: restoreStart))ms")
            }
        } else if wasAdbEnabled == true {
            log(.info, "Step5 原 adb_enabled=1，升级后保持开启，不发送关闭指令")
        }

        let finalCaps = await connectedCaps()

        if let primaryError {
            var message = primaryError
            if let restoreFailure {
                message += "；且未能恢复 ADB 关闭状态（\(restoreFailure)）"
            }
            log(.warn,
                "自动升级结束：失败（\(message)），总耗时 \(elapsedMs(since: started))ms")
            return .failed(message: message, connectedCaps: finalCaps)
        }
        if let restoreFailure {
            let message = "显示器端 Agent 已升级，但未能恢复 ADB 关闭状态：\(restoreFailure)"
            log(.warn,
                "自动升级结束：失败（\(message)），总耗时 \(elapsedMs(since: started))ms")
            return .failed(message: message, connectedCaps: finalCaps)
        }
        guard let finalCaps else {
            let message = "显示器端 Agent 已升级，但升级后未能建立显示器会话"
            log(.warn,
                "自动升级结束：失败（\(message)），总耗时 \(elapsedMs(since: started))ms")
            return .failed(message: message, connectedCaps: nil)
        }
        log(.info,
            "自动升级完成：versionCode \(request.remoteVersionCode) → \(finalCaps.versionCode)，"
            + "总耗时 \(elapsedMs(since: started))ms")
        return .upgraded(finalCaps)
    }

    private enum RestoreResult {
        case success
        case failure(String)
    }

    /// 恢复关闭状态的双路径：优先使用重连后的新 v3 会话（或未被中断的当前会话），
    /// 仅在会话不可用时用 ADB shell 兜底。
    private func restoreAdbDisabled(_ request: AgentUpgradeRequest) async -> RestoreResult {
        let state = await session.state
        if state.isConnected {
            do {
                try await session.setSetting("adb_enabled", value: "0", namespace: "global")
                log(.info, "恢复路径：通过当前 v3 会话写入 global/adb_enabled=0")
                return .success
            } catch {
                log(.warn, "恢复路径：当前 v3 会话写入失败：\(describe(error))")
            }
        }
        do {
            _ = try await session.connect(to: request.endpoint, credentials: request.credentials)
            try await session.setSetting("adb_enabled", value: "0", namespace: "global")
            log(.info, "恢复路径：通过重连后的 v3 会话写入 global/adb_enabled=0")
            return .success
        } catch {
            log(.warn, "恢复路径：重连 v3 会话并写入失败：\(describe(error))")
        }
        if let restoreAdbViaShell, restoreAdbViaShell(request.host) {
            log(.warn, "恢复路径：通过 ADB shell 兜底写入 global/adb_enabled=0 成功")
            return .success
        }
        return .failure("v3 会话与 ADB shell 均无法写入 adb_enabled=0")
    }

    private func connectedCaps() async -> MonitorCapabilities? {
        let state = await session.state
        if case .connected(_, let caps) = state { return caps }
        return nil
    }

    private func log(_ level: LogLevel, _ message: String) {
        logger(level, "[Upgrade] \(message)")
    }

    private func elapsedMs(since date: Date) -> Int {
        max(0, Int((now().timeIntervalSince(date) * 1000).rounded()))
    }

    private func describe(_ error: Error) -> String {
        error.localizedDescription
    }
}
