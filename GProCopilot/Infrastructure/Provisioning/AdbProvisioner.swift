import Foundation
import Security

/// ADB 传输层故障的特征。用于决定是否重连/重试。
enum AdbTransportFailure {
    private static let patterns = [
        "error: closed",
        "device offline",
        "device not found",
        "cannot connect",
        "connection refused",
        "broken pipe",
        "protocol fault",
        "more than one device",
    ]

    static func matches(_ output: String) -> Bool {
        let lower = output.lowercased()
        return patterns.contains { lower.contains($0) }
    }
}

/// 带退避重试的 `adb connect` 结果。
struct AdbConnectRetryResult: Equatable, Sendable {
    let connected: Bool
    let attempts: Int
    let lastState: String
}

private final class AdbTimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ProcessOutputBuffer: @unchecked Sendable {    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()

    func appendStdout(_ data: Data) {
        lock.lock()
        stdoutData.append(data)
        lock.unlock()
    }

    func appendStderr(_ data: Data) {
        lock.lock()
        stderrData.append(data)
        lock.unlock()
    }

    var output: String {
        lock.lock()
        defer { lock.unlock() }
        return (String(data: stdoutData, encoding: .utf8) ?? "")
            + (String(data: stderrData, encoding: .utf8) ?? "")
    }

    var stderrOutput: String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: stderrData, encoding: .utf8) ?? ""
    }
}

/// 精简的 ADB 首次配置与发现工具。
///
/// 仅用于：局域网发现探测、首次部署 Agent APK、授予权限/拉起服务、原生配对。
/// 不承载任何日常显示器控制命令，也不维护可变的目标 IP 状态。
final class AdbProvisioner {
    struct ProcessResult {
        let output: String
        let exitCode: Int32
        let stderr: String
        let timedOut: Bool
        let elapsed: TimeInterval

        init(output: String, exitCode: Int32, stderr: String = "",
             timedOut: Bool = false, elapsed: TimeInterval = 0) {
            self.output = output
            self.exitCode = exitCode
            self.stderr = stderr
            self.timedOut = timedOut
            self.elapsed = elapsed
        }
    }

    let adbPath: String
    /// 独立于默认 5037 的 adb server 端口，避免与用户终端的 adb 互相干扰。
    let serverPort: String
    /// 可选日志闭包；失败/超时时记录命令名、退出码、耗时与脱敏 stderr 摘要。
    let onLog: ((LogLevel, String) -> Void)?

    private let channelLock = NSRecursiveLock()
    private let processLock = NSLock()
    private var activeProcesses: [Int32: Process] = [:]
    private var isShuttingDown = false
    private var hasUsedAdbServer = false
    private var lastServerRestart = Date.distantPast
    private let sleeper: (TimeInterval) -> Void
    private let now: () -> Date
    private let agentApkPathProvider: () -> String?
    private let commandRunner: (([String], TimeInterval) -> ProcessResult)?
    private let deviceStateTimeout: TimeInterval

    init(adbPath: String = AdbProvisioner.locateAdb(),
         serverPort: String = "5038",
         sleeper: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
         now: @escaping () -> Date = Date.init,
         agentApkPathProvider: @escaping () -> String? = AdbProvisioner.agentApkPath,
         onLog: ((LogLevel, String) -> Void)? = nil,
         commandRunner: (([String], TimeInterval) -> ProcessResult)? = nil,
         deviceStateTimeout: TimeInterval = 3) {
        self.adbPath = adbPath
        self.serverPort = serverPort
        self.sleeper = sleeper
        self.now = now
        self.agentApkPathProvider = agentApkPathProvider
        self.onLog = onLog
        self.commandRunner = commandRunner
        self.deviceStateTimeout = deviceStateTimeout
    }

    // MARK: - 资源定位

    static func serial(forHost host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : "\(trimmed):5555"
    }

    static func repoRootURL() -> URL {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while url.path != "/" {
            if FileManager.default.fileExists(
                atPath: url.appendingPathComponent("GProCopilot.xcodeproj").path)
                || FileManager.default.fileExists(
                    atPath: url.appendingPathComponent("Resources/runtime").path) {
                return url
            }
            url.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    }

    static func runtimeResource(_ filename: String) -> String? {
        if let url = Bundle.main.url(forResource: filename, withExtension: nil, subdirectory: "runtime") {
            return url.path
        }
        #if DEBUG
        let directory = filename == "adb" ? "Resources/runtime" : ".build/agent-runtime"
        let dev = repoRootURL().appendingPathComponent("\(directory)/\(filename)")
        return FileManager.default.fileExists(atPath: dev.path) ? dev.path : nil
        #else
        return nil
        #endif
    }

    static func agentApkPath() -> String? {
        runtimeResource("GProCopilotAgent.apk")
    }

    static func bundledAgentVersionCode() -> Int? {
        guard let path = runtimeResource("agent_version.txt"),
              let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func locateAdb() -> String {
        if let bundled = runtimeResource("adb"),
           FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        let cache = repoRootURL()
            .appendingPathComponent(".cache/platform-tools/adb").path
        let candidates = [
            cache,
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        return cache
    }

    static func parsePackageVersionCode(_ output: String) -> Int? {
        for line in output.split(separator: "\n") {
            guard let range = line.range(of: "versionCode=") else { continue }
            let rest = line[range.upperBound...]
            let digits = rest.prefix { $0.isNumber }
            if let value = Int(digits) { return value }
        }
        return nil
    }

    // MARK: - 发现与配置流程

    /// 只读探测局域网地址是否是兼容的 Android/显示器。
    func probeMonitor(at host: String) -> MonitorCandidate? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let target = Self.serial(forHost: trimmed)
        return withLock {
            defer { _ = run(["disconnect", target], timeout: 3) }
            _ = run(["connect", target], timeout: 5)

            let deadline = Date().addingTimeInterval(6)
            while true {
                let state = run(["-s", target, "get-state"], timeout: 2)
                    .output.trimmingCharacters(in: .whitespacesAndNewlines)
                if state == "device" { break }
                if state.contains("unauthorized") || Date() >= deadline { return nil }
                Thread.sleep(forTimeInterval: 0.25)
            }

            guard let model = checkedShell("getprop ro.product.model", target: target)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !model.isEmpty else { return nil }
            let manufacturer = checkedShell("getprop ro.product.manufacturer", target: target)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let serialNumber = checkedShell("getprop ro.serialno", target: target)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            func normalized(_ value: String?) -> String? {
                guard let value, !value.isEmpty, value.lowercased() != "unknown" else { return nil }
                return value
            }
            return MonitorCandidate(
                host: trimmed,
                model: model,
                manufacturer: normalized(manufacturer),
                serial: normalized(serialNumber))
        }
    }

    /// 首次配置显示器：建立临时 ADB 连接 → 安装/升级/拉起 Agent → 校验权限。
    /// 返回探测到的设备型号（可能为空）。
    func provisionMonitor(host: String,
                          package: String = AgentIdentity.package,
                          progress: (String) -> Void) -> Result<String, Error> {
        let target = Self.serial(forHost: host)
        guard !target.isEmpty else {
            return .failure(MonitorConnectionError("显示器地址为空"))
        }

        return withLock {
            progress("正在连接显示器维护通道…")
            let (ok, state) = ensureConnected(target: target)
            guard ok else {
                return .failure(MonitorConnectionError("无法连接到显示器（ADB：\(state)）"))
            }

            progress("正在检查显示器组件…")
            let model = getModel(target: target)

            if case .failure(let error) = ensureAgentRunning(target: target,
                                                             package: package,
                                                             progress: progress) {
                return .failure(error)
            }
            return .success(model)
        }
    }

    /// 带短退避重试的 `adb connect`：吸收 `adb_enabled=1` 后 `adbd` 启动竞态。
    /// 每次尝试都校验 `get-state == device`，首次连接前等待 `initialDelay` 秒。
    func connectWithRetry(host: String,
                          initialDelay: TimeInterval = 0.45,
                          retryInterval: TimeInterval = 0.5,
                          timeout: TimeInterval = 9.0) -> AdbConnectRetryResult {
        let target = Self.serial(forHost: host)
        guard !target.isEmpty else {
            return AdbConnectRetryResult(connected: false, attempts: 0, lastState: "invalid-host")
        }
        return withLock {
            if initialDelay > 0 { pause(initialDelay) }
            let deadline = now().addingTimeInterval(timeout)
            var attempts = 0
            var lastState = "unknown"
            while true {
                attempts += 1
                let connect = run(["connect", target], timeout: 5)
                let state = run(["-s", target, "get-state"], timeout: 2)
                    .output.trimmingCharacters(in: .whitespacesAndNewlines)
                if state == "device" {
                    return AdbConnectRetryResult(connected: true, attempts: attempts, lastState: state)
                }
                if !state.isEmpty {
                    lastState = state
                } else {
                    let output = connect.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    lastState = output.isEmpty ? "unknown" : output
                }
                if now() >= deadline { break }
                pause(retryInterval)
            }
            return AdbConnectRetryResult(connected: false, attempts: attempts, lastState: lastState)
        }
    }

    /// 保留凭据的原地覆盖安装：`adb install -r -d` → 恢复权限 → 启动 AgentService。
    /// 不执行 `pm clear`、`adb uninstall` 或重新配对，`agent_token.json` 与 `device_id` 保持不变。
    func upgradeAgentInPlace(host: String,
                             package: String = AgentIdentity.package) -> Result<Void, Error> {
        let target = Self.serial(forHost: host)
        guard !target.isEmpty else {
            return .failure(MonitorConnectionError("显示器地址为空"))
        }
        return withLock {
            let state = run(["-s", target, "get-state"], timeout: 3)
                .output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard state == "device" else {
                return .failure(MonitorConnectionError("ADB 未连接（\(state.isEmpty ? "unknown" : state)）"))
            }
            guard let apk = agentApkPathProvider() else {
                return .failure(MonitorConnectionError("找不到内嵌的 Agent APK"))
            }
            let install = installAgentApk(apk, target: target)
            guard install.ok, isPackageInstalled(package, target: target) else {
                return .failure(MonitorConnectionError("Agent 安装失败，请检查显示器存储空间与 ADB 连接"))
            }
            _ = restoreAgentPermissions(package: package, target: target)
            guard startAgentForegroundService(package: package, target: target) else {
                return .failure(MonitorConnectionError("Agent 启动失败，请确认显示器已开机"))
            }

            var pid = packagePID(package, target: target)
            let pidDeadline = now().addingTimeInterval(6)
            while pid.isEmpty && now() < pidDeadline {
                pause(0.3)
                pid = packagePID(package, target: target)
            }
            guard !pid.isEmpty else {
                return .failure(MonitorConnectionError("Agent 未能启动（未检测到进程）"))
            }

            var status = agentPermissionStatus(package: package, target: target)
            if !AgentProvisioning.permissionsSatisfied(status) {
                _ = restoreAgentPermissions(package: package, target: target)
                status = agentPermissionStatus(package: package, target: target)
            }
            guard AgentProvisioning.permissionsSatisfied(status) else {
                return .failure(MonitorConnectionError("Agent 权限未就绪：\(status)"))
            }

            let port = Int(AgentIdentity.port)
            let listenDeadline = now().addingTimeInterval(4)
            var listening = false
            while now() < listenDeadline {
                let procNet = shell("cat /proc/net/tcp /proc/net/tcp6 2>/dev/null",
                                    target: target, timeout: 5)
                if Self.isListening(procNetTcp: procNet, port: port) {
                    listening = true
                    break
                }
                if procNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    listening = true
                    break
                }
                pause(0.15)
            }
            guard listening else {
                return .failure(MonitorConnectionError("Agent 启动后未监听 TCP 端口"))
            }
            return .success(())
        }
    }

    /// 兜底通过 ADB shell 写入 `global adb_enabled`，仅在 v3 会话恢复失败时使用。
    /// 需要时会自行建连，并在结束时显式断开，避免专用 adb server 残留连接。
    @discardableResult
    func setAdbEnabledViaShell(host: String, enabled: Bool) -> Bool {
        let target = Self.serial(forHost: host)
        guard !target.isEmpty else { return false }
        return withLock {
            defer { _ = run(["disconnect", target], timeout: 3) }
            var wasConnected = run(["-s", target, "get-state"], timeout: 3)
                .output.trimmingCharacters(in: .whitespacesAndNewlines) == "device"
            if !wasConnected {
                _ = run(["connect", target], timeout: 10)
                wasConnected = run(["-s", target, "get-state"], timeout: 3)
                    .output.trimmingCharacters(in: .whitespacesAndNewlines) == "device"
            }
            let result = run(
                ["-s", target, "shell", "settings put global adb_enabled \(enabled ? "1" : "0")"],
                timeout: 10)
            if result.exitCode == 0 && !AdbTransportFailure.matches(result.output) {
                return true
            }
            guard !enabled, wasConnected else { return false }
            // 关闭 adb_enabled 会让 adbd 立刻退出，shell 返回非零或连接中断属于预期；
            // 只接受明确的主动断连特征，且必须排除未连接/权限/命令错误等真实失败。
            let lower = result.output.lowercased()
            let rejectedMarkers = [
                "unauthorized", "permission denial", "securityexception",
                "security exception", "unknown command", "device not found",
                "device offline", "cannot connect", "connection refused",
            ]
            if rejectedMarkers.contains(where: { lower.contains($0) }) {
                return false
            }
            let adbdDropMarkers = [
                "error: closed", "broken pipe", "connection reset",
                "transport closed", "connection closed", "adb: closed",
            ]
            return adbdDropMarkers.contains { lower.contains($0) }
        }
    }

    /// 原生配对：Mac 生成 32 字节 Token → 设备端原子消费 → 同步拿回 deviceId。
    ///
    /// `am broadcast` 的 stdout 给出
    /// `result=1, data="OK:<deviceId>"`，失败时给出 `ERR:<reason>`。
    /// Token 经临时文件传入设备端私有存储。
    func pairMonitor(host: String,
                     package: String = AgentIdentity.package) -> Result<AgentCredentials, Error> {
        let target = Self.serial(forHost: host)
        guard !target.isEmpty else {
            return .failure(MonitorConnectionError("显示器地址为空"))
        }
        return withLock {
            let (connected, state) = ensureConnected(target: target)
            guard connected else {
                return .failure(MonitorConnectionError("无法连接到显示器（ADB：\(state)）"))
            }

            var tokenBytes = [UInt8](repeating: 0, count: AgentCredentials.tokenByteCount)
            guard SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes) == errSecSuccess else {
                return .failure(MonitorConnectionError("无法生成配对 Token"))
            }
            let token = tokenBytes.map { String(format: "%02x", $0) }.joined()

            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent("gpro-pairing-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: temporary) }
            let payload = Data("{\"token\":\"\(token)\"}\n".utf8)
            guard FileManager.default.createFile(
                atPath: temporary.path,
                contents: payload,
                attributes: [.posixPermissions: 0o600]) else {
                return .failure(MonitorConnectionError("无法写入本机临时配对文件"))
            }

            let remoteDirectory = "/sdcard/Android/data/\(package)/files"
            let remoteTemporary = "\(remoteDirectory)/pairing.json.tmp"
            let remoteFile = "\(remoteDirectory)/pairing.json"
            func cleanupRemote() {
                _ = run(["-s", target, "shell", "rm -f \(remoteTemporary) \(remoteFile)"],
                        timeout: 10)
            }

            _ = run(["-s", target, "shell", "mkdir -p \(remoteDirectory)"], timeout: 10)
            let push = run(["-s", target, "push", temporary.path, remoteTemporary], timeout: 30)
            guard push.exitCode == 0, !AdbTransportFailure.matches(push.output) else {
                cleanupRemote()
                return .failure(MonitorConnectionError("写入显示器配对文件失败"))
            }
            let move = run(["-s", target, "shell", "mv \(remoteTemporary) \(remoteFile)"], timeout: 10)
            guard move.exitCode == 0, !AdbTransportFailure.matches(move.output) else {
                cleanupRemote()
                return .failure(MonitorConnectionError("显示器配对文件落盘失败"))
            }

            let broadcast = run([
                "-s", target, "shell",
                "am broadcast -a \(Self.pairingAction) -n \(package)/\(Self.pairingComponent)",
            ], timeout: 20)
            guard let deviceId = Self.parsePairingResult(broadcast.output) else {
                cleanupRemote()
                let detail = LogRedactor.summary(broadcast.output, maxLength: 200)
                    .trimmingCharacters(in: .whitespaces)
                return .failure(MonitorConnectionError(
                    detail.isEmpty ? "显示器未确认配对" : "显示器未确认配对：\(detail)"))
            }
            // 设备端 AgentService 常驻实例会缓存旧 Token 且保留失败限流状态；
            // 配对落盘后重启 Agent 进程，确保新连接加载最新 agent_token.json。
            guard restartAgentAfterPairing(target: target, package: package) else {
                return .failure(MonitorConnectionError("配对后重启显示器 Agent 失败"))
            }
            do {
                return .success(try AgentCredentials(deviceId: deviceId, token: token))
            } catch {
                return .failure(MonitorConnectionError("配对结果格式异常"))
            }
        }
    }

    static let pairingAction = "com.silencelee.gprocopilot.agent.IMPORT_PAIRING"
    static let pairingComponent = "com.silencelee.agent.PairingReceiver"

    /// 从 `Broadcast completed: result=1, data="OK:<deviceId>"` 中取出 deviceId。
    /// 失败（result=0 / ERR）或形状不符返回 nil。
    static func parsePairingResult(_ output: String) -> String? {
        guard output.range(of: "Broadcast completed") != nil else { return nil }
        guard let range = output.range(
            of: #"result=1,\s*data="?OK:([0-9a-f]{32})"?"#,
            options: .regularExpression) else {
            return nil
        }
        let match = output[range]
        guard let deviceRange = match.range(
            of: #"[0-9a-f]{32}"#, options: .regularExpression) else { return nil }
        let deviceId = String(match[deviceRange])
        return AgentCredentials.isLowerHex(deviceId, byteCount: AgentCredentials.deviceIdByteCount)
            ? deviceId : nil
    }

    /// 卸载显示器端 Agent：停止进程 → 卸载 APK → 兜底清理应用目录与配对文件。
    ///
    /// 仅用于设置页的显式清理入口；需要显示器已开启网络 ADB。
    func uninstallAgent(host: String,
                        package: String = AgentIdentity.package) -> Result<Void, Error> {
        let target = Self.serial(forHost: host)
        guard !target.isEmpty else {
            return .failure(MonitorConnectionError("显示器地址为空"))
        }

        return withLock {
            defer { _ = run(["disconnect", target], timeout: 3) }
            let (connected, state) = ensureConnected(target: target)
            guard connected else {
                return .failure(MonitorConnectionError("无法连接到显示器（ADB：\(state)）"))
            }

            _ = run(["-s", target, "shell", "am force-stop \(package)"], timeout: 10)
            let uninstall = run(["-s", target, "uninstall", package], timeout: 30)
            let output = uninstall.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = output.lowercased()
            // 应用已被其他方式移除时目标已达成，继续清理本机凭据。
            let alreadyRemoved = lower.contains("not installed") || lower.contains("unknown package")
            guard alreadyRemoved || (uninstall.exitCode == 0 && lower.contains("success")) else {
                // force-stop 会把包留在 Android stopped 状态；卸载失败时尽量重启，
                // 否则用户只能重新走完整的 ADB 配置流程才能恢复连接。
                _ = startAgentForegroundService(package: package, target: target)
                let safeOutput = LogRedactor.summary(uninstall.output, maxLength: 200)
                    .trimmingCharacters(in: .whitespaces)
                return .failure(MonitorConnectionError(
                    safeOutput.isEmpty ? "卸载显示器端 Agent 失败" : "卸载显示器端 Agent 失败：\(safeOutput)"))
            }

            // 卸载通常已清理外部数据目录；这里兜底删除配对文件与残留 APK。
            _ = run([
                "-s", target, "shell",
                "rm -rf /sdcard/Android/data/\(package) /data/local/tmp/GProCopilotAgent.apk",
            ], timeout: 15)
            return .success(())
        }
    }

    func deviceState(host: String) -> String {
        let target = Self.serial(forHost: host)
        guard !target.isEmpty else { return "unknown" }
        return run(["-s", target, "get-state"], timeout: deviceStateTimeout)
            .output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 退出清理：未运行过 adb 时完全 no-op；运行过则回收子进程与本 App 专属 adb server。
    func shutdown() {
        processLock.lock()
        isShuttingDown = true
        let clients = Array(activeProcesses.values)
        processLock.unlock()

        for process in clients where process.isRunning {
            process.terminate()
        }
        let clientDeadline = Date().addingTimeInterval(1)
        while Date() < clientDeadline && clients.contains(where: { $0.isRunning }) {
            usleep(20_000)
        }
        for process in clients where process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }

        processLock.lock()
        let ownsAdbServer = hasUsedAdbServer
        processLock.unlock()
        guard ownsAdbServer else { return }

        let server = Process()
        server.executableURL = URL(fileURLWithPath: adbPath)
        server.arguments = ["kill-server"]
        var env = ProcessInfo.processInfo.environment
        env["ANDROID_ADB_SERVER_PORT"] = serverPort
        server.environment = env
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        guard (try? server.run()) != nil else { return }

        let serverDeadline = Date().addingTimeInterval(3)
        while server.isRunning && Date() < serverDeadline {
            usleep(20_000)
        }
        if server.isRunning {
            server.terminate()
            let killDeadline = Date().addingTimeInterval(1)
            while server.isRunning && Date() < killDeadline { usleep(20_000) }
            if server.isRunning { kill(server.processIdentifier, SIGKILL) }
        }
    }

    // MARK: - 内部维护步骤

    private func ensureAgentRunning(target: String,
                                    package: String,
                                    progress: (String) -> Void) -> Result<Void, Error> {
        progress("正在检查显示器端 Agent…")
        let installed = isPackageInstalled(package, target: target)
        let running = !packagePID(package, target: target).isEmpty
        let apk = Self.agentApkPath()
        let installedVersion = packageVersionCode(package, target: target)
        let bundledVersion = Self.bundledAgentVersionCode()
        let action = AgentProvisioning.plan(
            adbConnected: true,
            tcpReady: false,
            packageInstalled: installed,
            processRunning: running,
            apkAvailable: apk != nil,
            installedVersionCode: installedVersion,
            bundledVersionCode: bundledVersion)

        switch action {
        case .blocked(let reason):
            return .failure(MonitorConnectionError(reason))
        case .installAndStart, .updateAndStart:
            guard let apk else {
                return .failure(MonitorConnectionError("找不到内嵌的 Agent APK"))
            }
            progress(action == .installAndStart ? "正在安装显示器端 Agent…" : "正在升级显示器端 Agent…")
            let result = installAgentApk(apk, target: target)
            guard result.ok, isPackageInstalled(package, target: target) else {
                return .failure(MonitorConnectionError("Agent 安装失败，请检查显示器存储空间与 ADB 连接"))
            }
            _ = restoreAgentPermissions(package: package, target: target)
            guard startAgentForegroundService(package: package, target: target) else {
                return .failure(MonitorConnectionError("Agent 启动失败，请确认显示器已开机"))
            }
        case .startService:
            progress("正在启动显示器端 Agent…")
            guard startAgentForegroundService(package: package, target: target) else {
                return .failure(MonitorConnectionError("Agent 启动失败"))
            }
        case .connect, .none:
            break
        }

        if packagePID(package, target: target).isEmpty {
            let deadline = Date().addingTimeInterval(6)
            while Date() < deadline {
                Thread.sleep(forTimeInterval: 0.3)
                if !packagePID(package, target: target).isEmpty { break }
            }
        }
        guard !packagePID(package, target: target).isEmpty else {
            return .failure(MonitorConnectionError("Agent 未能启动（未检测到进程）"))
        }

        progress("正在验证 Agent 权限…")
        var status = agentPermissionStatus(package: package, target: target)
        if !AgentProvisioning.permissionsSatisfied(status) {
            _ = restoreAgentPermissions(package: package, target: target)
            status = agentPermissionStatus(package: package, target: target)
        }
        guard AgentProvisioning.permissionsSatisfied(status) else {
            return .failure(MonitorConnectionError("Agent 权限未就绪：\(status)"))
        }
        return .success(())
    }

    private func ensureConnected(target: String) -> (ok: Bool, state: String) {
        var state = run(["-s", target, "get-state"], timeout: 3)
            .output.trimmingCharacters(in: .whitespacesAndNewlines)
        if state == "device" && transportWorks(target: target) { return (true, state) }

        _ = run(["connect", target], timeout: 10)
        state = waitForDevice(target: target, timeout: 6)
        if state == "device" && transportWorks(target: target) { return (true, state) }

        if Date().timeIntervalSince(lastServerRestart) >= 25 {
            restartServer()
            _ = run(["connect", target], timeout: 10)
            state = waitForDevice(target: target, timeout: 10)
        }
        return (state == "device" && transportWorks(target: target), state)
    }

    private func waitForDevice(target: String, timeout: TimeInterval) -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var state = run(["-s", target, "get-state"], timeout: 3)
            .output.trimmingCharacters(in: .whitespacesAndNewlines)
        while state != "device" && Date() < deadline {
            if state == "unauthorized" { return state }
            Thread.sleep(forTimeInterval: 0.4)
            state = run(["-s", target, "get-state"], timeout: 3)
                .output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return state
    }

    private func restartServer() {
        lastServerRestart = Date()
        _ = run(["kill-server"], timeout: 5)
        Thread.sleep(forTimeInterval: 0.8)
        _ = run(["start-server"], timeout: 10)
        for _ in 0..<10 {
            if run(["version"], timeout: 3).exitCode == 0 { break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }

    private func transportWorks(target: String) -> Bool {
        let output = shell("getprop ro.product.model", target: target)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !output.isEmpty && !AdbTransportFailure.matches(output)
    }

    private func getModel(target: String) -> String {
        let raw = shell("getprop ro.product.model", target: target)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        let looksLikeError = raw.isEmpty
            || lower.contains("error") || lower.contains("offline")
            || lower.contains("unauthorized") || lower.contains("not found")
            || lower.contains("adb:")
        return looksLikeError ? "" : raw
    }

    private func isPackageInstalled(_ package: String, target: String) -> Bool {
        shell("pm path \(package)", target: target)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix("package:")
    }

    private func packageVersionCode(_ package: String, target: String) -> Int? {
        Self.parsePackageVersionCode(shell("dumpsys package \(package)", target: target))
    }

    private func packagePID(_ package: String, target: String) -> String {
        shell("pidof \(package)", target: target)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func installAgentApk(_ path: String, target: String) -> (ok: Bool, output: String) {
        let args = ["-s", target, "install", "-r", "-d", "--no-streaming", path]
        var result = run(args, timeout: 120)
        for attempt in 0..<3 {
            if result.output.contains("Success") { return (true, result.output) }
            guard AdbTransportFailure.matches(result.output), attempt < 2 else { break }
            _ = ensureConnected(target: target)
            Thread.sleep(forTimeInterval: 1.5)
            result = run(args, timeout: 120)
        }
        if result.output.contains("Success") { return (true, result.output) }

        let remote = "/data/local/tmp/GProCopilotAgent-\(UUID().uuidString).apk"
        defer {
            _ = run(["-s", target, "shell", "rm -f \(remote)"], timeout: 10)
        }
        var pushed = run(["-s", target, "push", path, remote], timeout: 60)
        if AdbTransportFailure.matches(pushed.output) {
            _ = ensureConnected(target: target)
            pushed = run(["-s", target, "push", path, remote], timeout: 60)
        }
        guard pushed.exitCode == 0, !AdbTransportFailure.matches(pushed.output) else {
            return (false, result.output + "\n[push fallback]\n\(pushed.output)")
        }
        var pm = shell("pm install -r -d \(remote)", target: target)
        if pm.contains("Success") { return (true, pm) }
        if AdbTransportFailure.matches(pm) {
            _ = ensureConnected(target: target)
            pm = shell("pm install -r -d \(remote)", target: target)
        }
        let combined = result.output + "\n[push fallback]\n\(pushed.output)\n\(pm)"
        return (pm.contains("Success"), combined)
    }

    @discardableResult
    private func restoreAgentPermissions(package: String, target: String) -> String {
        _ = shell("pm grant \(package) android.permission.WRITE_SECURE_SETTINGS", target: target)
        _ = shell("pm grant \(package) android.permission.POST_NOTIFICATIONS", target: target)
        _ = shell("cmd deviceidle whitelist +\(package)", target: target)
        // 显式后台运行豁免：部分低版本固件可能不支持这两个 AppOp，
        // shell() 失败只记录 warn 日志，不阻断整体配置/升级流程。
        _ = shell("cmd appops set \(package) RUN_IN_BACKGROUND allow", target: target)
        _ = shell("cmd appops set \(package) RUN_ANY_IN_BACKGROUND allow", target: target)
        return agentPermissionStatus(package: package, target: target)
    }

    private func agentPermissionStatus(package: String, target: String) -> String {
        let dump = shell("dumpsys package \(package)", target: target)
        let dozeOutput = shell("cmd deviceidle whitelist", target: target)
        if AdbTransportFailure.matches(dump) || AdbTransportFailure.matches(dozeOutput) {
            return "查询失败（ADB 抖动）"
        }
        let secure = dump.contains("android.permission.WRITE_SECURE_SETTINGS: granted=true")
        let notifications = dump.contains("android.permission.POST_NOTIFICATIONS: granted=true")
        let doze = dozeOutput.contains(package)
        return "WRITE_SECURE_SETTINGS=\(secure ? "OK" : "MISSING")"
            + ", POST_NOTIFICATIONS=\(notifications ? "OK" : "MISSING")"
            + ", Doze=\(doze ? "OK" : "MISSING")"
    }

    /// 解析 `/proc/net/tcp` 或 `/proc/net/tcp6` 输出，判断指定端口是否已进入 LISTEN（状态 `0A`）。
    static func isListening(procNetTcp output: String, port: Int) -> Bool {
        let portSuffix = String(format: ":%04X", port)
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4 else { continue }
            if fields[1].uppercased().hasSuffix(portSuffix), fields[3].uppercased() == "0A" {
                return true
            }
        }
        return false
    }

    private func restartAgentAfterPairing(target: String, package: String) -> Bool {
        _ = shell("am force-stop \(package)", target: target)
        let stopDeadline = Date().addingTimeInterval(2)
        while !packagePID(package, target: target).isEmpty && Date() < stopDeadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard startAgentForegroundService(package: package, target: target) else {
            return false
        }
        let startDeadline = Date().addingTimeInterval(6)
        while packagePID(package, target: target).isEmpty && Date() < startDeadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        guard !packagePID(package, target: target).isEmpty else {
            return false
        }
        let port = Int(AgentIdentity.port)
        let listenDeadline = Date().addingTimeInterval(4)
        while Date() < listenDeadline {
            let procNet = shell("cat /proc/net/tcp /proc/net/tcp6 2>/dev/null", target: target, timeout: 5)
            if Self.isListening(procNetTcp: procNet, port: port) {
                return true
            }
            if procNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Thread.sleep(forTimeInterval: 0.5)
                return true
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        return false
    }

    private func startAgentForegroundService(package: String, target: String) -> Bool {
        let component = AgentIdentity.serviceComponent(package: package)
        let output = shell("am start-foreground-service -n \(component)", target: target)
        let lower = output.lowercased()
        return !AdbTransportFailure.matches(output)
            && !lower.contains("error")
            && !lower.contains("does not exist")
    }

    // MARK: - 进程执行

    private func pause(_ interval: TimeInterval) {
        sleeper(interval)
    }

    private func withLock<T>(_ work: () -> T) -> T {
        channelLock.lock()
        defer { channelLock.unlock() }
        return work()
    }

    private func shell(_ command: String, target: String, timeout: TimeInterval = 25) -> String {
        run(["-s", target, "shell", command], timeout: timeout).output
    }

    private func checkedShell(_ command: String, target: String, timeout: TimeInterval = 25) -> String? {
        let result = run(["-s", target, "shell", command], timeout: timeout)
        guard result.exitCode == 0, !AdbTransportFailure.matches(result.output) else { return nil }
        return result.output
    }

    @discardableResult
    private func run(_ args: [String], timeout: TimeInterval = 15) -> ProcessResult {
        channelLock.lock()
        defer { channelLock.unlock() }

        if let commandRunner {
            let startedAt = now()
            var result = commandRunner(args, timeout)
            if result.elapsed <= 0 {
                result = ProcessResult(
                    output: result.output, exitCode: result.exitCode, stderr: result.stderr,
                    timedOut: result.timedOut,
                    elapsed: max(0, now().timeIntervalSince(startedAt)))
            }
            logFailureIfNeeded(args: args, result: result)
            return result
        }

        processLock.lock()
        let shuttingDown = isShuttingDown
        processLock.unlock()
        if shuttingDown {
            return ProcessResult(output: "应用正在退出", exitCode: -1)
        }

        let startedAt = now()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adbPath)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["ANDROID_ADB_SERVER_PORT"] = serverPort
        process.environment = env

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSemaphore.signal() }

        do {
            try process.run()
        } catch {
            closePipeReadHandles(stdout, stderr)
            return ProcessResult(output: "执行失败: \(error.localizedDescription)", exitCode: -1)
        }
        // 父进程不再持有写端，子进程关闭/退出时读取线程才能看到 EOF。
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()

        processLock.lock()
        hasUsedAdbServer = true
        if isShuttingDown {
            processLock.unlock()
            terminateAndReap(process)
            closePipeReadHandles(stdout, stderr)
            return ProcessResult(output: "应用正在退出", exitCode: -1)
        }
        activeProcesses[process.processIdentifier] = process
        processLock.unlock()
        defer {
            processLock.lock()
            activeProcesses.removeValue(forKey: process.processIdentifier)
            processLock.unlock()
        }

        let outputBuffer = ProcessOutputBuffer()
        let readGroup = DispatchGroup()
        startPipeReader(stdout.fileHandleForReading, group: readGroup) { outputBuffer.appendStdout($0) }
        startPipeReader(stderr.fileHandleForReading, group: readGroup) { outputBuffer.appendStderr($0) }

        // 超时定时器与 terminationHandler 都通过信号唤醒等待，直接以进程退出为完成条件，
        // 不依赖 stdout/stderr 管道 EOF。
        let timeoutFlag = AdbTimeoutFlag()
        let timeoutTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        let millis = max(0, Int((timeout * 1000).rounded()))
        timeoutTimer.schedule(deadline: .now() + .milliseconds(millis))
        timeoutTimer.setEventHandler {
            timeoutFlag.set()
            exitSemaphore.signal()
        }
        timeoutTimer.resume()
        exitSemaphore.wait()
        timeoutTimer.cancel()

        let timedOut = timeoutFlag.isSet && process.isRunning
        if process.isRunning {
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(0.25)
            while process.isRunning && Date() < graceDeadline {
                usleep(5_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()

        if readGroup.wait(timeout: .now() + .milliseconds(500)) == .timedOut {
            closePipeReadHandles(stdout, stderr)
            _ = readGroup.wait(timeout: .now() + .milliseconds(500))
        } else {
            closePipeReadHandles(stdout, stderr)
        }
        let result = ProcessResult(
            output: outputBuffer.output,
            exitCode: process.terminationStatus,
            stderr: outputBuffer.stderrOutput,
            timedOut: timedOut,
            elapsed: max(0, now().timeIntervalSince(startedAt)))
        logFailureIfNeeded(args: args, result: result)
        return result
    }

    private func logFailureIfNeeded(args: [String], result: ProcessResult) {
        guard result.timedOut || result.exitCode != 0, let onLog else { return }
        let command = Self.commandName(from: args)
        let summaryText = result.stderr.isEmpty ? result.output : result.stderr
        let summary = LogRedactor.summary(summaryText, maxLength: 200)
        let elapsedMs = max(0, Int((result.elapsed * 1000).rounded()))
        onLog(.warn,
              "ADB 命令失败 command=\(command) exitCode=\(result.exitCode) timedOut=\(result.timedOut) elapsedMs=\(elapsedMs) stderr=\(summary)")
    }

    private static func commandName(from args: [String]) -> String {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "-s" || arg == "-d" || arg == "-e" {
                index += (arg == "-s" ? 2 : 1)
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            return arg
        }
        return "adb"
    }

    private func startPipeReader(_ handle: FileHandle,
                                 group: DispatchGroup,
                                 append: @escaping @Sendable (Data) -> Void) {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = handle.readDataToEndOfFile()
            append(data)
            group.leave()
        }
    }

    private func closePipeReadHandles(_ stdout: Pipe, _ stderr: Pipe) {
        try? stdout.fileHandleForReading.close()
        try? stderr.fileHandleForReading.close()
    }

    private func terminateAndReap(_ process: Process) {
        if process.isRunning {
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(0.25)
            while process.isRunning && Date() < graceDeadline {
                usleep(5_000)
            }
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }
}
