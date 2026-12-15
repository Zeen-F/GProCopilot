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
    var workflowGeneration: UInt64 = 0
    var deviceId: String = ""
}

enum AgentUpgradeOutcome: Equatable {
    case upgraded(MonitorCapabilities)
    case failed(message: String, connectedCaps: MonitorCapabilities?)
    case aborted
}

/// 轻量持久化的 ADB 关闭补偿记录：绑定 deviceId 与 host。
/// 仅当确认恢复 `adb_enabled=0` 成功或用户忘记该设备时才清除。
struct PendingAdbRestoreStore {
    let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    private var records: [String: String] {
        get {
            (defaults.dictionary(forKey: AppPreferenceKey.pendingAdbRestore) as? [String: String]) ?? [:]
        }
        nonmutating set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: AppPreferenceKey.pendingAdbRestore)
            } else {
                defaults.set(newValue, forKey: AppPreferenceKey.pendingAdbRestore)
            }
        }
    }

    func host(for deviceId: String) -> String? {
        records[deviceId]
    }

    func hasPending(deviceId: String, host: String) -> Bool {
        records[deviceId] == host
    }

    func mark(deviceId: String, host: String) {
        var updated = records
        updated[deviceId] = host
        records = updated
    }

    func clear(deviceId: String, host: String) {
        var updated = records
        guard updated[deviceId] == host else { return }
        updated.removeValue(forKey: deviceId)
        records = updated
    }

    @discardableResult
    func take(deviceId: String) -> String? {
        var updated = records
        guard let host = updated.removeValue(forKey: deviceId) else { return nil }
        records = updated
        return host
    }
}

/// 五步零接触原地升级协作器：
/// 快照 `adb_enabled` → 按需临时开启 → 带退避 ADB 连接 → 保留凭据覆盖安装 → 重连并恢复原开关。
@MainActor
struct AgentUpgradeCoordinator {
    typealias ConnectAdb = @Sendable (String) -> AdbConnectRetryResult
    typealias UpgradeAgent = @Sendable (String, String) -> Result<Void, Error>
    typealias RestoreAdbViaShell = @Sendable (String) -> Bool
    typealias OwnershipValidator = @MainActor (_ workflowGeneration: UInt64,
                                               _ deviceId: String,
                                               _ host: String) -> Bool

    let session: MonitorSessionProtocol
    let connectAdb: ConnectAdb
    let upgradeAgent: UpgradeAgent
    let restoreAdbViaShell: RestoreAdbViaShell?
    let logger: (LogLevel, String) -> Void
    let now: () -> Date
    let pendingRestoreStore: PendingAdbRestoreStore?
    let validateOwnership: OwnershipValidator

    init(session: MonitorSessionProtocol,
         connectAdb: @escaping ConnectAdb,
         upgradeAgent: @escaping UpgradeAgent,
         restoreAdbViaShell: RestoreAdbViaShell?,
         logger: @escaping (LogLevel, String) -> Void,
         now: @escaping () -> Date = Date.init,
         pendingRestoreStore: PendingAdbRestoreStore? = nil,
         validateOwnership: @escaping OwnershipValidator = { _, _, _ in true }) {
        self.session = session
        self.connectAdb = connectAdb
        self.upgradeAgent = upgradeAgent
        self.restoreAdbViaShell = restoreAdbViaShell
        self.logger = logger
        self.now = now
        self.pendingRestoreStore = pendingRestoreStore
        self.validateOwnership = validateOwnership
    }

    func execute(_ request: AgentUpgradeRequest) async -> AgentUpgradeOutcome {
        let started = now()
        log(.info,
            "开始自动升级显示器端 Agent：host=\(request.host)，版本 \(request.remoteVersionCode) → \(request.bundledVersionCode)")

        guard owns(request) else {
            log(.warn, "自动升级已中止：目标设备已切换或已忘记")
            return .aborted
        }
        let hadPendingRestore = pendingRestoreStore?.hasPending(deviceId: request.deviceId,
                                                                host: request.host) ?? false
        var wasAdbEnabled: Bool?
        var adbCurrentlyEnabled = false
        let snapshotStart = now()
        do {
            try requireOwnership(request)
            let raw = try await session.getSetting("adb_enabled", namespace: "global")
            try requireOwnership(request)
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            adbCurrentlyEnabled = trimmed == "1"
            let enabled = hadPendingRestore ? false : adbCurrentlyEnabled
            wasAdbEnabled = enabled
            let pendingNote = hadPendingRestore ? "（存在待恢复标记，原基线按 0 处理）" : ""
            log(.info,
                "Step1 读取 global/adb_enabled=\(trimmed.isEmpty ? "空" : trimmed)，"
                + "wasAdbEnabled=\(enabled)\(pendingNote)，耗时 \(elapsedMs(since: snapshotStart))ms")
        } catch is UpgradeAborted {
            log(.warn, "自动升级已中止：目标设备已切换或已忘记")
            return .aborted
        } catch {
            log(.warn,
                "Step1 读取 global/adb_enabled 失败：\(describe(error))，"
                + "耗时 \(elapsedMs(since: snapshotStart))ms")
            let caps = await connectedCaps(for: request)
            return .failed(message: "读取设备 ADB 开关失败：\(describe(error))",
                           connectedCaps: caps)
        }

        var primaryError: String?
        var aborted = false
        do {
            if wasAdbEnabled == false {
                // 先持久化补偿义务，再准备写入 adb_enabled=1。
                pendingRestoreStore?.mark(deviceId: request.deviceId, host: request.host)
                try requireOwnership(request)
                let enableStart = now()
                if !adbCurrentlyEnabled {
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
                    log(.info,
                        "Step2 待恢复标记存在且 adb_enabled 已为 1，跳过重复临时开启，"
                        + "耗时 \(elapsedMs(since: enableStart))ms")
                }
            } else {
                log(.info, "Step2 原 adb_enabled=1，跳过开启步骤")
            }

            try requireOwnership(request)
            let connectStart = now()
            let connectResult = await Task.detached(priority: .userInitiated) { [connectAdb, host = request.host] in
                connectAdb(host)
            }.value
            try requireOwnership(request)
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

            try requireOwnership(request)
            let installStart = now()
            let installResult = await Task.detached(priority: .userInitiated) {
                [upgradeAgent, host = request.host, package = request.package] in
                upgradeAgent(host, package)
            }.value
            // 后台安装返回后再次确认目标归属，避免继续操作已切换/已忘记的共享会话。
            try requireOwnership(request)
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

            try requireOwnership(request)
            let reconnectStart = now()
            let newCaps: MonitorCapabilities
            do {
                try requireOwnership(request)
                newCaps = try await session.connect(to: request.endpoint,
                                                    credentials: request.credentials)
                try requireOwnership(request)
            } catch is UpgradeAborted {
                throw UpgradeAborted()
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
        } catch is UpgradeAborted {
            aborted = true
            log(.warn, "检测到目标设备已切换或已忘记，立即停止共享会话的重连与写入")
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

        if aborted {
            if let restoreFailure {
                log(.warn,
                    "自动升级已中止，且未能恢复 ADB 关闭状态：\(restoreFailure)，总耗时 \(elapsedMs(since: started))ms")
            } else {
                log(.warn, "自动升级已中止：目标设备已切换或已忘记，总耗时 \(elapsedMs(since: started))ms")
            }
            return .aborted
        }

        let finalCaps = await connectedCaps(for: request)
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

    /// 独立执行已持久化的 `adb_enabled=0` 恢复义务，不受版本比较限制。
    func restorePendingAdbDisabled(workflowGeneration: UInt64,
                                   deviceId: String,
                                   host: String,
                                   endpoint: AgentEndpoint,
                                   credentials: AgentCredentials) async -> Bool {
        let request = AgentUpgradeRequest(
            host: host, endpoint: endpoint, credentials: credentials,
            package: AgentIdentity.package, remoteVersionCode: 0, bundledVersionCode: 0,
            workflowGeneration: workflowGeneration, deviceId: deviceId)
        switch await restoreAdbDisabled(request) {
        case .success:
            return true
        case .failure:
            return false
        }
    }

    private enum RestoreResult {
        case success
        case failure(String)
    }

    private struct UpgradeAborted: Error {}

    private func requireOwnership(_ request: AgentUpgradeRequest) throws {
        if !owns(request) { throw UpgradeAborted() }
    }

    private func owns(_ request: AgentUpgradeRequest) -> Bool {
        validateOwnership(request.workflowGeneration, request.deviceId, request.host)
    }

    /// 恢复关闭状态的双路径：仅在目标归属仍有效时使用重连后的新 v3 会话
    /// （或未被中断的当前会话）；目标已切换/已忘记时只允许对原 host 走 ADB shell。
    private func restoreAdbDisabled(_ request: AgentUpgradeRequest) async -> RestoreResult {
        if owns(request) {
            let state = await session.state
            if owns(request), state.isConnected {
                do {
                    try requireOwnership(request)
                    try await session.setSetting("adb_enabled", value: "0", namespace: "global")
                    pendingRestoreStore?.clear(deviceId: request.deviceId, host: request.host)
                    log(.info, "恢复路径：通过当前 v3 会话写入 global/adb_enabled=0")
                    return .success
                } catch is UpgradeAborted {
                    log(.warn, "恢复路径：目标设备已切换或已忘记，停止使用共享 v3 会话")
                } catch {
                    log(.warn, "恢复路径：当前 v3 会话写入失败：\(describe(error))")
                }
            }
        }
        if owns(request) {
            do {
                try requireOwnership(request)
                _ = try await session.connect(to: request.endpoint, credentials: request.credentials)
                try requireOwnership(request)
                try await session.setSetting("adb_enabled", value: "0", namespace: "global")
                pendingRestoreStore?.clear(deviceId: request.deviceId, host: request.host)
                log(.info, "恢复路径：通过重连后的 v3 会话写入 global/adb_enabled=0")
                return .success
            } catch is UpgradeAborted {
                log(.warn, "恢复路径：目标设备已切换或已忘记，停止使用共享 v3 会话")
            } catch {
                log(.warn, "恢复路径：重连 v3 会话并写入失败：\(describe(error))")
            }
        }
        if let restoreAdbViaShell {
            let host = request.host
            let restored = await Task.detached(priority: .userInitiated) {
                restoreAdbViaShell(host)
            }.value
            if restored {
                pendingRestoreStore?.clear(deviceId: request.deviceId, host: request.host)
                log(.warn, "恢复路径：通过 ADB shell 兜底写入 global/adb_enabled=0 成功")
                return .success
            }
        }
        return .failure("v3 会话与 ADB shell 均无法写入 adb_enabled=0")
    }

    private func connectedCaps(for request: AgentUpgradeRequest) async -> MonitorCapabilities? {
        guard owns(request) else { return nil }
        let state = await session.state
        guard owns(request) else { return nil }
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
