import XCTest
@testable import GProCopilot

private final class UpgradeTestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ entry: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(entry)
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class UpgradeTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    private var recordedSleeps: [TimeInterval] = []

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func sleep(_ interval: TimeInterval) {
        lock.lock()
        recordedSleeps.append(interval)
        current = current.addingTimeInterval(interval)
        lock.unlock()
    }

    var sleeps: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recordedSleeps
    }
}

/// 模拟真实 ADB 命令序列的 commandRunner 桩，支持 connect 重试、install 失败等场景。
private final class AdbCommandStub: @unchecked Sendable {
    private let lock = NSLock()
    private var _commands: [String] = []
    private var _connectAttempts = 0
    private var _lastInstallPath: String?
    let package: String
    let log: UpgradeTestLog?
    var connectFailures = 0
    var connectAlwaysFails = false
    var installFails = false

    init(package: String, log: UpgradeTestLog? = nil) {
        self.package = package
        self.log = log
    }

    var commands: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _commands
    }

    var connectAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return _connectAttempts
    }

    var lastInstallPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastInstallPath
    }

    func run(_ args: [String]) -> AdbProvisioner.ProcessResult {
        let joined = args.joined(separator: " ")
        lock.lock()
        _commands.append(joined)
        lock.unlock()

        if args.first == "connect" {
            lock.lock()
            _connectAttempts += 1
            let attempt = _connectAttempts
            lock.unlock()
            log?.record("adb.connect#\(attempt)")
            if connectAlwaysFails || attempt <= connectFailures {
                return .init(output: "failed to connect to 192.0.2.20:5555: Connection refused\n",
                             exitCode: 1)
            }
            return .init(output: "connected to 192.0.2.20:5555\n", exitCode: 0)
        }
        if args.contains("get-state") {
            lock.lock()
            let attempts = _connectAttempts
            lock.unlock()
            if connectAlwaysFails || attempts <= connectFailures {
                return .init(output: "unknown\n", exitCode: 0)
            }
            return .init(output: "device\n", exitCode: 0)
        }
        if args.contains("install") {
            if let flag = args.firstIndex(of: "--no-streaming"), args.indices.contains(flag + 1) {
                lock.lock()
                _lastInstallPath = args[flag + 1]
                lock.unlock()
            }
            log?.record("adb.install")
            return .init(output: installFails ? "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]\n" : "Success\n",
                         exitCode: installFails ? 1 : 0)
        }
        if args.contains("push") {
            return .init(output: "1 file pushed\n", exitCode: 0)
        }
        if joined.contains("pm install") {
            return .init(output: installFails ? "Failure\n" : "Success\n",
                         exitCode: installFails ? 1 : 0)
        }
        if joined.contains("pm path") {
            return .init(output: "package:/data/app/\(package)/base.apk\n", exitCode: 0)
        }
        if joined.contains("dumpsys package") {
            return .init(output: """
                Package [\(package)] (123):
                  versionCode=12 minSdk=26 targetSdk=34
                  android.permission.WRITE_SECURE_SETTINGS: granted=true
                  android.permission.POST_NOTIFICATIONS: granted=true
                """, exitCode: 0)
        }
        if joined.contains("deviceidle whitelist") {
            return .init(output: "\(package)\n", exitCode: 0)
        }
        if joined.contains("am start-foreground-service") {
            return .init(output: "Starting service: ComponentInfo{\(package)}\n", exitCode: 0)
        }
        if joined.contains("pidof ") {
            return .init(output: "4321\n", exitCode: 0)
        }
        if joined.contains("/proc/net/tcp") {
            let portHex = String(format: "%04X", Int(AgentIdentity.port))
            return .init(
                output: "   6: 00000000000000000000000000000000:\(portHex) "
                    + "00000000000000000000000000000000:0000 0A 00000000:00000000\n",
                exitCode: 0)
        }
        if joined.contains("settings put global adb_enabled") {
            log?.record("adb.shell.setting")
            return .init(output: "", exitCode: 0)
        }
        return .init(output: "", exitCode: 0)
    }
}

private actor UpgradeMockSession: MonitorSessionProtocol {
    var state: MonitorSessionState = .disconnected
    private(set) var connectCalls = 0
    private(set) var getSettingCalls: [(String, String)] = []
    private(set) var setSettingCalls: [(String, String, String)] = []
    var settings: [String: String] = [:]
    var connectCaps: [MonitorCapabilities]
    var failingSetValues: Set<String> = []
    private let log: UpgradeTestLog?
    private var subscribers: [UUID: AsyncStream<MonitorSessionEvent>.Continuation] = [:]

    init(connectCaps: [MonitorCapabilities], log: UpgradeTestLog? = nil) {
        self.connectCaps = connectCaps
        self.log = log
    }

    func seedSetting(_ key: String, value: String) {
        settings[key] = value
    }

    func setFailingSetValues(_ values: Set<String>) {
        failingSetValues = values
    }

    func subscribe() async -> AsyncStream<MonitorSessionEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.onTermination = { _ in Task { await self.remove(id) } }
        }
    }

    private func remove(_ id: UUID) { subscribers[id] = nil }

    func connect(to endpoint: AgentEndpoint,
                 credentials: AgentCredentials) async throws -> MonitorCapabilities {
        connectCalls += 1
        log?.record("session.connect#\(connectCalls)")
        let caps = connectCaps[min(connectCalls - 1, max(connectCaps.count - 1, 0))]
        state = .connected(endpoint, caps)
        for continuation in subscribers.values { continuation.yield(.stateChanged(state)) }
        return caps
    }

    func disconnect() async {
        state = .disconnected
        for continuation in subscribers.values { continuation.yield(.stateChanged(state)) }
    }

    func getSetting(_ key: String, namespace: String) async throws -> String {
        getSettingCalls.append((key, namespace))
        log?.record("session.get:\(key)")
        return settings[key] ?? ""
    }

    func setSetting(_ key: String, value: String) async throws {
        setSettingCalls.append((key, value, "global"))
        log?.record("session.set:\(key)=\(value)")
        if failingSetValues.contains(value) {
            throw MonitorSessionError.commandFailed("mock set failed")
        }
        settings[key] = value
    }

    func setSetting(_ key: String, value: String, namespace: String) async throws {
        setSettingCalls.append((key, value, namespace))
        log?.record("session.set:\(key)=\(value)")
        if failingSetValues.contains(value) {
            throw MonitorSessionError.commandFailed("mock set failed")
        }
        settings[key] = value
    }

    func getSettings(_ keys: [String]) async throws -> [String: String] {
        var result: [String: String] = [:]
        for key in keys { result[key] = settings[key] }
        return result
    }

    func getSettings(_ keys: [String], namespace: String) async throws -> [String: String] {
        try await getSettings(keys)
    }

    func ping() async throws -> TimeInterval { 0.005 }
    func fetchState() async throws -> MonitorDeviceState { MonitorDeviceState() }
    func setVolume(_ value: Int, unmute: Bool) async throws -> MonitorDeviceState { MonitorDeviceState() }
    func setMuted(_ muted: Bool) async throws -> MonitorDeviceState { MonitorDeviceState() }
    func setBacklight(_ value: Int) async throws -> Int { value }
    func rampBacklight(to value: Int, durationMs: Int) async throws {}
    func jniBatchGet(_ keys: [String]) async throws -> [String: String] { [:] }
    func jniSet(_ key: String, value: Int, upd: Int) async throws {}
    func jniColorGains(red: Int, green: Int, blue: Int) async throws {}
    func jniHdrToneMapping(_ value: Int, upd: Int) async throws {}
    func setColorfulLed(mode: String, illumination: Int?, colorTemp: Int?, colorValue: Int?) async throws {}
    func refreshPq() async throws {}
    func switchSource(_ input: Int) async throws {}
}

private final class UpgradeCredentialsStore: AgentCredentialsStore {
    private var store: [String: AgentCredentials] = [:]

    func save(_ credentials: AgentCredentials) throws {
        store[credentials.deviceId] = credentials
    }

    func load(deviceId: String) throws -> AgentCredentials? {
        store[deviceId]
    }

    func delete(deviceId: String) throws {
        store.removeValue(forKey: deviceId)
    }
}

@MainActor
final class AgentUpgradeTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "AgentUpgradeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeCredentials() throws -> AgentCredentials {
        try AgentCredentials(
            deviceId: String(repeating: "ab", count: 16),
            token: String(repeating: "cd", count: 32))
    }

    private func makeSaved(credentials: AgentCredentials) -> SavedMonitor {
        SavedMonitor(
            host: "192.0.2.20",
            port: Int(AgentIdentity.port),
            deviceId: credentials.deviceId,
            model: "MiTV-GPro",
            adbSerial: "SN-20",
            packageName: AgentIdentity.package)
    }

    private func makeCaps(_ versionCode: Int) -> MonitorCapabilities {
        var caps = MonitorCapabilities.full
        caps.versionCode = versionCode
        return caps
    }

    private func waitUntil(_ condition: @escaping () async -> Bool,
                           timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }

    private func prepare(defaults: UserDefaults,
                         credentials: AgentCredentials,
                         store: UpgradeCredentialsStore) throws -> SavedMonitor {
        try store.save(credentials)
        let saved = makeSaved(credentials: credentials)
        MonitorConnectionPreferences.save(saved, to: defaults)
        return saved
    }

    private func index(of event: String, in log: UpgradeTestLog,
                       file: StaticString = #filePath, line: UInt = #line) -> Int? {
        let values = log.values
        guard let index = values.firstIndex(of: event) else {
            XCTFail("缺少事件 \(event)，实际事件：\(values)", file: file, line: line)
            return nil
        }
        return index
    }

    // MARK: - 场景 1：版本一致或更高不触发升级

    func testRestoreSkipsUpgradeWhenRemoteVersionIsEqualOrNewer() async throws {
        for remoteVersion in [12, 13] {
            let defaults = makeDefaults()
            let credentials = try makeCredentials()
            let store = UpgradeCredentialsStore()
            let saved = try prepare(defaults: defaults, credentials: credentials, store: store)
            let log = UpgradeTestLog()
            let session = UpgradeMockSession(connectCaps: [makeCaps(remoteVersion)], log: log)
            let coord = ConnectionCoordinator(
                session: session,
                credentialsStore: store,
                defaults: defaults,
                edidReader: { .unavailable },
                bundledVersionProvider: { 12 },
                upgradeConnectHandler: { _ in
                    log.record("upgrade.connect")
                    return AdbConnectRetryResult(connected: false, attempts: 0, lastState: "unexpected")
                },
                upgradeAgentHandler: { _, _ in
                    log.record("upgrade.install")
                    return .success(())
                },
                restoreAdbDisabledHandler: { _ in
                    log.record("upgrade.shell")
                    return true
                },
                networkMonitorEnabled: false)

            await coord.start()
            let outcome = await coord.restoreSavedMonitor()

            XCTAssertEqual(outcome, .connected)
            XCTAssertEqual(coord.agentUpgradeState, .idle)
            XCTAssertEqual(coord.capabilities.versionCode, remoteVersion)
            XCTAssertNotNil(coord.savedMonitor?.lastConnectedAt)
            var expected = saved
            expected.lastConnectedAt = coord.savedMonitor?.lastConnectedAt
            XCTAssertEqual(coord.savedMonitor, expected)
            let getCalls = await session.getSettingCalls
            let setCalls = await session.setSettingCalls
            XCTAssertTrue(getCalls.isEmpty, "版本不旧时不应读取 adb_enabled")
            XCTAssertTrue(setCalls.isEmpty, "版本不旧时不应写入 adb_enabled")
            XCTAssertFalse(log.values.contains { $0.hasPrefix("upgrade.") || $0.hasPrefix("adb.") },
                           "版本不旧时不应触发任何 ADB 操作：\(log.values)")
        }
    }

    // MARK: - 场景 2：adb_enabled 原本为 1

    func testRestoreUpgradeKeepsAdbEnabledWhenOriginallyOn() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let store = UpgradeCredentialsStore()
        _ = try prepare(defaults: defaults, credentials: credentials, store: store)
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(9), makeCaps(12)], log: log)
        await session.seedSetting("adb_enabled", value: "1")

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: store,
            defaults: defaults,
            edidReader: { .unavailable },
            bundledVersionProvider: { 12 },
            upgradeConnectHandler: { host in
                log.record("upgrade.connect:\(host)")
                return AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            upgradeAgentHandler: { host, package in
                log.record("upgrade.install:\(host)|\(package)")
                return .success(())
            },
            restoreAdbDisabledHandler: { _ in
                log.record("upgrade.shell")
                return true
            },
            networkMonitorEnabled: false)
        coord.onLog = { _, message in log.record("log:\(message)") }

        await coord.start()
        let outcome = await coord.restoreSavedMonitor()

        XCTAssertEqual(outcome, .connected)
        XCTAssertEqual(coord.agentUpgradeState, .succeeded)
        XCTAssertEqual(coord.capabilities.versionCode, 12)
        let getCalls = await session.getSettingCalls
        let setCalls = await session.setSettingCalls
        XCTAssertEqual(getCalls.count, 1)
        XCTAssertEqual(getCalls.first?.0, "adb_enabled")
        XCTAssertEqual(getCalls.first?.1, "global")
        XCTAssertTrue(setCalls.isEmpty, "原本开启时既不应开启也不应关闭")
        let adbSetting = await session.settings["adb_enabled"]
        XCTAssertEqual(adbSetting, "1")
        let connectCalls = await session.connectCalls
        XCTAssertEqual(connectCalls, 2)
        XCTAssertTrue(log.values.contains("upgrade.connect:192.0.2.20"))
        XCTAssertTrue(log.values.contains("upgrade.install:192.0.2.20|\(AgentIdentity.package)"))
        XCTAssertFalse(log.values.contains("upgrade.shell"))
        let logs = log.values.filter { $0.hasPrefix("log:") }.joined(separator: "\n")
        XCTAssertTrue(logs.contains("wasAdbEnabled=true"))
        XCTAssertTrue(logs.contains("跳过开启步骤"))
        XCTAssertTrue(logs.contains("保持开启"))
        XCTAssertTrue(logs.contains("原地覆盖安装成功"))
    }

    // MARK: - 场景 3：adb_enabled 原本为 0，connect 前两次失败第三次成功

    func testRestoreUpgradeWithAdbOffRetriesConnectAndRestoresOff() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let store = UpgradeCredentialsStore()
        _ = try prepare(defaults: defaults, credentials: credentials, store: store)
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(9), makeCaps(12)], log: log)
        await session.seedSetting("adb_enabled", value: "0")

        let clock = UpgradeTestClock()
        let adb = AdbCommandStub(package: AgentIdentity.package, log: log)
        adb.connectFailures = 2
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            sleeper: { clock.sleep($0) },
            now: { clock.now() },
            agentApkPathProvider: { "/tmp/fake-GProCopilotAgent.apk" },
            commandRunner: { args, _ in adb.run(args) })

        let coord = ConnectionCoordinator(
            session: session,
            provisioner: provisioner,
            credentialsStore: store,
            defaults: defaults,
            edidReader: { .unavailable },
            bundledVersionProvider: { 12 },
            networkMonitorEnabled: false)
        coord.onLog = { _, message in log.record("log:\(message)") }

        await coord.start()
        let outcome = await coord.restoreSavedMonitor()

        XCTAssertEqual(outcome, .connected)
        XCTAssertEqual(coord.agentUpgradeState, .succeeded)
        XCTAssertEqual(coord.capabilities.versionCode, 12)
        let setCalls = await session.setSettingCalls
        XCTAssertEqual(setCalls.map { "\($0.0)=\($0.1)@\($0.2)" },
                       ["adb_enabled=1@global", "adb_enabled=0@global"])
        let adbSetting = await session.settings["adb_enabled"]
        XCTAssertEqual(adbSetting, "0")
        let connectCalls = await session.connectCalls
        XCTAssertEqual(connectCalls, 2)
        XCTAssertEqual(adb.connectAttempts, 3, "前两次 connect 失败后第 3 次应成功")
        XCTAssertEqual(clock.sleeps, [0.45, 0.5, 0.5])
        XCTAssertEqual(adb.lastInstallPath, "/tmp/fake-GProCopilotAgent.apk")

        let commands = adb.commands
        XCTAssertTrue(commands.contains { $0.contains("install -r -d --no-streaming") })
        XCTAssertTrue(commands.contains { $0.contains("pm grant \(AgentIdentity.package) android.permission.WRITE_SECURE_SETTINGS") })
        XCTAssertTrue(commands.contains { $0.contains("am start-foreground-service") })
        XCTAssertFalse(commands.contains { $0.contains("uninstall") || $0.contains("pm clear") || $0.contains("rm -rf") },
                       "原地升级不得卸载、清数据或删除配对文件")
        XCTAssertFalse(commands.contains { $0.contains("settings put global adb_enabled") },
                       "v3 会话可用时不应走 shell 兜底")

        guard let getIndex = index(of: "session.get:adb_enabled", in: log),
              let enableIndex = index(of: "session.set:adb_enabled=1", in: log),
              let firstConnect = index(of: "adb.connect#1", in: log),
              let thirdConnect = index(of: "adb.connect#3", in: log),
              let installIndex = index(of: "adb.install", in: log),
              let reconnectIndex = index(of: "session.connect#2", in: log),
              let disableIndex = index(of: "session.set:adb_enabled=0", in: log) else { return }

        XCTAssertLessThan(getIndex, enableIndex)
        XCTAssertLessThan(enableIndex, firstConnect, "应先临时开启 ADB 再 connect")
        XCTAssertLessThan(thirdConnect, installIndex, "connect 成功后才安装")
        XCTAssertLessThan(installIndex, reconnectIndex, "安装完成后重连验证新版本")
        XCTAssertLessThan(reconnectIndex, disableIndex, "重连后通过 v3 会话恢复关闭")

        let logs = log.values.filter { $0.hasPrefix("log:") }.joined(separator: "\n")
        XCTAssertTrue(logs.contains("wasAdbEnabled=false"))
        XCTAssertTrue(logs.contains("Step3 adb connect 成功：第 3 次尝试"))
        XCTAssertTrue(logs.contains("已恢复 global/adb_enabled=0"))
    }

    func testRestoreAdbUsesShellFallbackWhenV3RestoreFails() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let store = UpgradeCredentialsStore()
        _ = try prepare(defaults: defaults, credentials: credentials, store: store)
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(9), makeCaps(12)], log: log)
        await session.seedSetting("adb_enabled", value: "0")
        await session.setFailingSetValues(["0"])

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: store,
            defaults: defaults,
            edidReader: { .unavailable },
            bundledVersionProvider: { 12 },
            upgradeConnectHandler: { _ in
                AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            upgradeAgentHandler: { _, _ in .success(()) },
            restoreAdbDisabledHandler: { host in
                log.record("upgrade.shell:\(host)")
                return true
            },
            networkMonitorEnabled: false)
        coord.onLog = { _, message in log.record("log:\(message)") }

        await coord.start()
        let outcome = await coord.restoreSavedMonitor()

        XCTAssertEqual(outcome, .connected)
        XCTAssertEqual(coord.agentUpgradeState, .succeeded)
        XCTAssertEqual(coord.capabilities.versionCode, 12)
        XCTAssertEqual(log.values.filter { $0 == "upgrade.shell:192.0.2.20" }.count, 1)
        let logs = log.values.filter { $0.hasPrefix("log:") }.joined(separator: "\n")
        XCTAssertTrue(logs.contains("ADB shell 兜底"))
    }

    // MARK: - 场景 4：失败回滚与防死循环

    func testRestoreFailureOnConnectTimeoutRestoresAdbOffAndCoolsDown() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let store = UpgradeCredentialsStore()
        _ = try prepare(defaults: defaults, credentials: credentials, store: store)
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(9)], log: log)
        await session.seedSetting("adb_enabled", value: "0")

        let clock = UpgradeTestClock()
        let adb = AdbCommandStub(package: AgentIdentity.package, log: log)
        adb.connectAlwaysFails = true
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            sleeper: { clock.sleep($0) },
            now: { clock.now() },
            agentApkPathProvider: { "/tmp/fake-GProCopilotAgent.apk" },
            commandRunner: { args, _ in adb.run(args) })

        let coord = ConnectionCoordinator(
            session: session,
            provisioner: provisioner,
            credentialsStore: store,
            defaults: defaults,
            edidReader: { .unavailable },
            bundledVersionProvider: { 12 },
            networkMonitorEnabled: false)
        coord.onLog = { _, message in log.record("log:\(message)") }

        await coord.start()
        let outcome = await coord.restoreSavedMonitor()

        XCTAssertEqual(outcome, .connected, "旧的 v3 会话仍可用时连接保持")
        guard case .failed(let message) = coord.agentUpgradeState else {
            return XCTFail("应记录升级失败状态，实际：\(coord.agentUpgradeState)")
        }
        XCTAssertTrue(message.contains("ADB 连接超时"), message)
        let setCalls = await session.setSettingCalls
        XCTAssertEqual(setCalls.map { "\($0.0)=\($0.1)" },
                       ["adb_enabled=1", "adb_enabled=0"])
        let adbSetting = await session.settings["adb_enabled"]
        XCTAssertEqual(adbSetting, "0")
        XCTAssertGreaterThan(adb.connectAttempts, 2)
        XCTAssertFalse(adb.commands.contains { $0.contains("install") })
        XCTAssertGreaterThan(clock.sleeps.count, 2, "应使用短退避重试而非只连一次")

        let getCallsAfterFirst = await session.getSettingCalls.count
        let connectAttemptsAfterFirst = adb.connectAttempts
        let setCountAfterFirst = await session.setSettingCalls.count

        // 模拟后续自动重连轮询：不应重复触发升级。
        for _ in 0..<2 {
            let pollingOutcome = await coord.restoreSavedMonitor()
            XCTAssertEqual(pollingOutcome, .connected)
            XCTAssertEqual(coord.capabilities.versionCode, 9)
        }
        let getCallsAfterPolling = await session.getSettingCalls.count
        XCTAssertEqual(getCallsAfterPolling, getCallsAfterFirst, "失败冷却期内不得再次读取 adb_enabled")
        XCTAssertEqual(adb.connectAttempts, connectAttemptsAfterFirst, "失败冷却期内不得再次触发 ADB")
        let setCountAfterPolling = await session.setSettingCalls.count
        XCTAssertEqual(setCountAfterPolling, setCountAfterFirst, "失败冷却期内不得重复开关 ADB")
        if case .failed = coord.agentUpgradeState {} else {
            XCTFail("失败提示应保留以便手动重试")
        }
        let logs = log.values.filter { $0.hasPrefix("log:") }.joined(separator: "\n")
        XCTAssertTrue(logs.contains("跳过已失败的自动升级"))
    }

    func testRestoreFailureOnInstallFailureRestoresAdbOffAndCoolsDown() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let store = UpgradeCredentialsStore()
        _ = try prepare(defaults: defaults, credentials: credentials, store: store)
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(9)], log: log)
        await session.seedSetting("adb_enabled", value: "0")

        let clock = UpgradeTestClock()
        let adb = AdbCommandStub(package: AgentIdentity.package, log: log)
        adb.installFails = true
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            sleeper: { clock.sleep($0) },
            now: { clock.now() },
            agentApkPathProvider: { "/tmp/fake-GProCopilotAgent.apk" },
            commandRunner: { args, _ in adb.run(args) })

        let coord = ConnectionCoordinator(
            session: session,
            provisioner: provisioner,
            credentialsStore: store,
            defaults: defaults,
            edidReader: { .unavailable },
            bundledVersionProvider: { 12 },
            networkMonitorEnabled: false)
        coord.onLog = { _, message in log.record("log:\(message)") }

        await coord.start()
        let outcome = await coord.restoreSavedMonitor()

        XCTAssertEqual(outcome, .connected)
        guard case .failed(let message) = coord.agentUpgradeState else {
            return XCTFail("应记录升级失败状态，实际：\(coord.agentUpgradeState)")
        }
        XCTAssertTrue(message.contains("原地安装失败"), message)
        let setCalls = await session.setSettingCalls
        XCTAssertEqual(setCalls.map { "\($0.0)=\($0.1)" },
                       ["adb_enabled=1", "adb_enabled=0"])
        let adbSetting = await session.settings["adb_enabled"]
        XCTAssertEqual(adbSetting, "0")
        XCTAssertEqual(adb.connectAttempts, 1)

        let getCallsAfterFirst = await session.getSettingCalls.count
        let pollingOutcome = await coord.restoreSavedMonitor()
        XCTAssertEqual(pollingOutcome, .connected)
        let getCallsAfterPolling = await session.getSettingCalls.count
        XCTAssertEqual(getCallsAfterPolling, getCallsAfterFirst, "安装失败后下一次轮询不得自动重试")
        XCTAssertEqual(adb.connectAttempts, 1)
    }

    private func makeRetryCoordinator(defaults: UserDefaults,
                                      store: UpgradeCredentialsStore,
                                      session: UpgradeMockSession,
                                      log: UpgradeTestLog) -> ConnectionCoordinator {
        let installCalls = UpgradeAttemptCounter()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: store,
            defaults: defaults,
            edidReader: { .unavailable },
            bundledVersionProvider: { 12 },
            upgradeConnectHandler: { _ in
                log.record("upgrade.connect")
                return AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            upgradeAgentHandler: { _, _ in
                let attempt = installCalls.increment()
                log.record("upgrade.install#\(attempt)")
                return attempt == 1 ? .failure(MonitorConnectionError("mock install failed")) : .success(())
            },
            restoreAdbDisabledHandler: { _ in
                log.record("upgrade.shell")
                return true
            },
            networkMonitorEnabled: false)
        coord.onLog = { _, message in log.record("log:\(message)") }
        return coord
    }

    func testManualRetryClearsFailureCooldownAndSucceeds() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let store = UpgradeCredentialsStore()
        _ = try prepare(defaults: defaults, credentials: credentials, store: store)
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(9), makeCaps(9), makeCaps(12)], log: log)
        await session.seedSetting("adb_enabled", value: "0")

        let coord = makeRetryCoordinator(defaults: defaults, store: store, session: session, log: log)
        await coord.start()
        _ = await coord.restoreSavedMonitor()
        guard case .failed = coord.agentUpgradeState else {
            return XCTFail("第一次升级应失败")
        }

        await coord.retryAgentUpgrade()

        XCTAssertEqual(coord.agentUpgradeState, .succeeded)
        XCTAssertEqual(coord.capabilities.versionCode, 12)
        let getCalls = await session.getSettingCalls
        XCTAssertEqual(getCalls.count, 2, "手动重试应再次执行升级流程")
        let setCalls = await session.setSettingCalls
        XCTAssertEqual(setCalls.map(\.1), ["1", "0", "1", "0"])
        let connectCalls = await session.connectCalls
        XCTAssertEqual(connectCalls, 3)
        XCTAssertTrue(log.values.contains("upgrade.install#2"))
        let adbSetting = await session.settings["adb_enabled"]
        XCTAssertEqual(adbSetting, "0")
    }

    // MARK: - 场景 5：异常 caps 保护

    func testMalformedCapabilitiesDoNotTriggerUpgrade() async throws {
        XCTAssertEqual(MonitorCapabilities.parse(from: nil).versionCode, 0)
        XCTAssertEqual(MonitorCapabilities.parse(from: [:]).versionCode, 0)
        XCTAssertEqual(MonitorCapabilities.full.versionCode, 0)
        XCTAssertFalse(AgentUpgradePolicy.shouldUpgrade(remoteVersionCode: 0, bundledVersionCode: 12))
        XCTAssertFalse(AgentUpgradePolicy.shouldUpgrade(remoteVersionCode: -1, bundledVersionCode: 12))
        XCTAssertFalse(AgentUpgradePolicy.shouldUpgrade(remoteVersionCode: 9, bundledVersionCode: nil))
        XCTAssertFalse(AgentUpgradePolicy.shouldUpgrade(remoteVersionCode: 9, bundledVersionCode: 0))
        XCTAssertFalse(AgentUpgradePolicy.shouldUpgrade(remoteVersionCode: 12, bundledVersionCode: 12))
        XCTAssertFalse(AgentUpgradePolicy.shouldUpgrade(remoteVersionCode: 13, bundledVersionCode: 12))
        XCTAssertTrue(AgentUpgradePolicy.shouldUpgrade(remoteVersionCode: 9, bundledVersionCode: 12))

        for caps in [MonitorCapabilities.parse(from: nil), makeCaps(0), makeCaps(-1)] {
            let defaults = makeDefaults()
            let credentials = try makeCredentials()
            let store = UpgradeCredentialsStore()
            _ = try prepare(defaults: defaults, credentials: credentials, store: store)
            let log = UpgradeTestLog()
            let session = UpgradeMockSession(connectCaps: [caps], log: log)
            let coord = ConnectionCoordinator(
                session: session,
                credentialsStore: store,
                defaults: defaults,
                edidReader: { .unavailable },
                bundledVersionProvider: { 12 },
                upgradeConnectHandler: { _ in
                    log.record("upgrade.connect")
                    return AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
                },
                upgradeAgentHandler: { _, _ in
                    log.record("upgrade.install")
                    return .success(())
                },
                restoreAdbDisabledHandler: { _ in
                    log.record("upgrade.shell")
                    return true
                },
                networkMonitorEnabled: false)

            await coord.start()
            let outcome = await coord.restoreSavedMonitor()

            XCTAssertEqual(outcome, .connected)
            XCTAssertEqual(coord.agentUpgradeState, .idle)
            let getCalls = await session.getSettingCalls
            let setCalls = await session.setSettingCalls
            XCTAssertTrue(getCalls.isEmpty)
            XCTAssertTrue(setCalls.isEmpty)
            XCTAssertFalse(log.values.contains { $0.hasPrefix("upgrade.") || $0.hasPrefix("adb.") })
        }
    }

    // MARK: - P0-1：升级目标归属与入口互斥

    func testForgetDuringInstallAbortsSharedSessionAndRestoresOriginalHostViaShell() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let store = UpgradeCredentialsStore()
        _ = try prepare(defaults: defaults, credentials: credentials, store: store)
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(9), makeCaps(12)], log: log)
        await session.seedSetting("adb_enabled", value: "0")
        let gate = UpgradeInstallGate()
        let pending = PendingAdbRestoreStore(defaults: defaults)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: store,
            defaults: defaults,
            discoverHandler: {
                log.record("upgrade.discover")
                return []
            },
            provisionHandler: { _, _, _ in
                log.record("upgrade.provision")
                return .success(AgentIdentity.package)
            },
            pairingHandler: { _, _ in
                log.record("upgrade.pair")
                return .failure(MonitorConnectionError("unexpected pairing"))
            },
            edidReader: { .unavailable },
            bundledVersionProvider: { 12 },
            upgradeConnectHandler: { host in
                log.record("upgrade.connect:\(host)")
                return AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            upgradeAgentHandler: { host, package in
                log.record("upgrade.install:\(host)")
                return gate.install(host, package)
            },
            restoreAdbDisabledHandler: { host in
                log.record("upgrade.shell:\(host)")
                return true
            },
            networkMonitorEnabled: false)
        coord.onLog = { _, message in log.record("log:\(message)") }

        await coord.start()
        let restoreTask = Task { await coord.restoreSavedMonitor() }
        let entered = await waitUntil { gate.entered == 1 }
        XCTAssertTrue(entered, "升级应进入后台安装阶段")
        XCTAssertTrue(pending.hasPending(deviceId: credentials.deviceId, host: "192.0.2.20"),
                      "临时开启 ADB 前必须已持久化待恢复标记")

        await coord.discoverMonitors()
        await coord.setupMonitor(MonitorCandidate(
            host: "192.0.2.30", model: "Other", manufacturer: "Xiaomi", serial: nil))
        let concurrentRestore = await coord.restoreSavedMonitor()
        XCTAssertEqual(concurrentRestore, .aborted, "升级进行中应忽略并发重连")

        await coord.forgetSavedMonitor()
        XCTAssertNil(coord.savedMonitor)
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: "192.0.2.20"),
                       "显式忘记设备后应清除待恢复标记")

        gate.release()
        let outcome = await restoreTask.value
        XCTAssertEqual(outcome, .aborted)
        let shellObserved = await waitUntil {
            log.values.contains("upgrade.shell:192.0.2.20")
        }
        XCTAssertTrue(shellObserved)

        let connectCalls = await session.connectCalls
        XCTAssertEqual(connectCalls, 1, "安装返回后发现目标已忘记，不得重连共享会话")
        let setCalls = await session.setSettingCalls
        XCTAssertEqual(setCalls.map { "\($0.0)=\($0.1)" }, ["adb_enabled=1"],
                       "忘记后不得经由共享 v3 会话下发旧设备的恢复指令")
        let shellHosts = log.values.filter { $0.hasPrefix("upgrade.shell:") }
        XCTAssertFalse(shellHosts.isEmpty, "应仅针对原 host 走独立 ADB shell 恢复")
        XCTAssertTrue(shellHosts.allSatisfy { $0 == "upgrade.shell:192.0.2.20" })
        XCTAssertFalse(log.values.contains("upgrade.discover"), "升级期间搜索入口必须互斥")
        XCTAssertFalse(log.values.contains("upgrade.provision"), "升级期间配置入口必须互斥")
        XCTAssertFalse(log.values.contains("upgrade.pair"), "升级期间配置入口必须互斥")
        XCTAssertEqual(coord.agentUpgradeState, .idle)
    }

    func testOwnershipLossAfterInstallAbortsReconnectAndSkipsSharedSessionWrites() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(12)], log: log)
        await session.seedSetting("adb_enabled", value: "0")
        let gate = UpgradeInstallGate()
        let owned = UpgradeOwnershipFlag()
        let pending = PendingAdbRestoreStore(defaults: defaults)
        let coordinator = AgentUpgradeCoordinator(
            session: session,
            connectAdb: { _ in
                AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            upgradeAgent: { host, package in gate.install(host, package) },
            restoreAdbViaShell: { host in
                log.record("upgrade.shell:\(host)")
                return true
            },
            logger: { _, _ in },
            now: Date.init,
            pendingRestoreStore: pending,
            validateOwnership: { _, _, _ in owned.isOwned })
        let request = AgentUpgradeRequest(
            host: "192.0.2.20",
            endpoint: try AgentEndpoint(host: "192.0.2.20", port: 39876),
            credentials: credentials,
            package: AgentIdentity.package,
            remoteVersionCode: 9,
            bundledVersionCode: 12,
            workflowGeneration: 7,
            deviceId: credentials.deviceId)

        let task = Task { await coordinator.execute(request) }
        let entered = await waitUntil { gate.entered == 1 }
        XCTAssertTrue(entered)
        owned.set(false)
        gate.release()
        let outcome = await task.value

        XCTAssertEqual(outcome, .aborted)
        let connectCalls = await session.connectCalls
        XCTAssertEqual(connectCalls, 0, "后台安装返回后不得重连已切换/已忘记的目标")
        let setCalls = await session.setSettingCalls
        XCTAssertEqual(setCalls.map { "\($0.0)=\($0.1)" }, ["adb_enabled=1"])
        XCTAssertEqual(log.values.filter { $0 == "upgrade.shell:192.0.2.20" }.count, 1)
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: "192.0.2.20"))
    }

    // MARK: - P0-2：待恢复 ADB 义务

    func testRetryRunsPendingAdbCleanupEvenWhenVersionAlreadyMatchesAndClearsWarning() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let store = UpgradeCredentialsStore()
        _ = try prepare(defaults: defaults, credentials: credentials, store: store)
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(
            connectCaps: [makeCaps(9), makeCaps(12), makeCaps(12), makeCaps(12)], log: log)
        await session.seedSetting("adb_enabled", value: "0")
        await session.setFailingSetValues(["0"])
        let shell = UpgradeShellStub(failures: 1)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: store,
            defaults: defaults,
            edidReader: { .unavailable },
            bundledVersionProvider: { 12 },
            upgradeConnectHandler: { _ in
                AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            upgradeAgentHandler: { _, _ in
                log.record("upgrade.install")
                return .success(())
            },
            restoreAdbDisabledHandler: { host in
                log.record("upgrade.shell:\(host)")
                return shell.restore(host)
            },
            networkMonitorEnabled: false)

        await coord.start()
        _ = await coord.restoreSavedMonitor()
        guard case .failed = coord.agentUpgradeState else {
            return XCTFail("v3 与 shell 恢复均失败时应保留失败告警")
        }
        let pending = PendingAdbRestoreStore(defaults: defaults)
        XCTAssertTrue(pending.hasPending(deviceId: credentials.deviceId, host: "192.0.2.20"))
        XCTAssertEqual(shell.calls, 1)

        await coord.retryAgentUpgrade()

        XCTAssertEqual(coord.agentUpgradeState, .idle, "确认恢复 ADB 关闭后应清除失败告警")
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: "192.0.2.20"))
        XCTAssertGreaterThanOrEqual(shell.calls, 2, "版本已一致时重试仍必须执行 ADB 关闭清理")
        XCTAssertEqual(shell.hosts, ["192.0.2.20", "192.0.2.20"])
        let getCalls = await session.getSettingCalls
        XCTAssertEqual(getCalls.count, 1, "重试清理不受版本升级流程限制，不应重新读取/开启 ADB")
        XCTAssertEqual(log.values.filter { $0 == "upgrade.install" }.count, 1,
                       "版本已一致时重试不应再次安装 APK")
    }

    func testPendingMarkerTreatsExistingAdbEnabledOneAsOriginallyOff() async throws {
        let defaults = makeDefaults()
        let credentials = try makeCredentials()
        let log = UpgradeTestLog()
        let session = UpgradeMockSession(connectCaps: [makeCaps(12)], log: log)
        await session.seedSetting("adb_enabled", value: "1")
        let pending = PendingAdbRestoreStore(defaults: defaults)
        pending.mark(deviceId: credentials.deviceId, host: "192.0.2.20")
        let coordinator = AgentUpgradeCoordinator(
            session: session,
            connectAdb: { _ in
                AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            upgradeAgent: { _, _ in .success(()) },
            restoreAdbViaShell: { host in
                log.record("upgrade.shell:\(host)")
                return true
            },
            logger: { _, _ in },
            now: Date.init,
            pendingRestoreStore: pending)

        let outcome = await coordinator.execute(AgentUpgradeRequest(
            host: "192.0.2.20",
            endpoint: try AgentEndpoint(host: "192.0.2.20", port: 39876),
            credentials: credentials,
            package: AgentIdentity.package,
            remoteVersionCode: 9,
            bundledVersionCode: 12,
            workflowGeneration: 1,
            deviceId: credentials.deviceId))

        guard case .upgraded(let caps) = outcome else {
            return XCTFail("应完成升级并恢复待关闭的 ADB：\(outcome)")
        }
        XCTAssertEqual(caps.versionCode, 12)
        let setCalls = await session.setSettingCalls
        XCTAssertEqual(setCalls.map { "\($0.0)=\($0.1)" }, ["adb_enabled=0"],
                       "存在待恢复标记时即使读到 1 也应按原基线 0 处理并恢复关闭")
        XCTAssertFalse(log.values.contains("upgrade.shell:192.0.2.20"),
                       "v3 恢复成功时不应走 shell 兜底")
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: "192.0.2.20"))
    }
}

private final class UpgradeInstallGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _entered = 0
    private let releaseSemaphore = DispatchSemaphore(value: 0)

    func install(_ host: String, _ package: String) -> Result<Void, Error> {
        lock.lock()
        _entered += 1
        lock.unlock()
        releaseSemaphore.wait()
        return .success(())
    }

    var entered: Int {
        lock.lock()
        defer { lock.unlock() }
        return _entered
    }

    func release() {
        releaseSemaphore.signal()
    }
}

private final class UpgradeShellStub: @unchecked Sendable {
    private let lock = NSLock()
    private var remainingFailures: Int
    private var _calls = 0
    private var _hosts: [String] = []

    init(failures: Int) {
        self.remainingFailures = failures
    }

    func restore(_ host: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        _calls += 1
        _hosts.append(host)
        if remainingFailures > 0 {
            remainingFailures -= 1
            return false
        }
        return true
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    var hosts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _hosts
    }
}

private final class UpgradeOwnershipFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    var isOwned: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class UpgradeAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
