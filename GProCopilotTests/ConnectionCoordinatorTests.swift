import XCTest
@testable import GProCopilot

private final class ConnectionCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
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

@MainActor
final class ConnectionCoordinatorTests: XCTestCase {
    private actor StubSession: MonitorSessionProtocol {
        var state: MonitorSessionState = .disconnected
        var connectError: Error?
        var capabilities: MonitorCapabilities = .full
        var systemSettings: [String: String] = [:]
        var globalSettings: [String: String] = [:]
        private(set) var connectCalls: [(AgentEndpoint, AgentCredentials)] = []
        private(set) var disconnectCount = 0
        private(set) var getSettingCalls: [(String, String)] = []
        private(set) var getSettingsCalls: [([String], String)] = []
        private(set) var setSettingCalls: [(String, String, String)] = []
        private var continuations: [UUID: AsyncStream<MonitorSessionEvent>.Continuation] = [:]
        private var holdsFailureEvents = false
        private var pendingFailureStates: [MonitorSessionState] = []

        func setConnectError(_ error: Error?) { connectError = error }
        func setCapabilities(_ value: MonitorCapabilities) { capabilities = value }
        func setSystemSetting(_ key: String, value: String) { systemSettings[key] = value }
        func setGlobalSetting(_ key: String, value: String) { globalSettings[key] = value }

        func holdFailureEvents() { holdsFailureEvents = true }

        func releasePendingFailureEvents() {
            holdsFailureEvents = false
            let states = pendingFailureStates
            pendingFailureStates.removeAll()
            for state in states {
                for continuation in continuations.values {
                    continuation.yield(.stateChanged(state))
                }
            }
        }

        func subscribe() async -> AsyncStream<MonitorSessionEvent> {
            let id = UUID()
            return AsyncStream { c in
                continuations[id] = c
                // 与生产实现一致：只推送订阅之后的变化；初始状态由 state 读取。
                c.onTermination = { _ in Task { await self.remove(id) } }
            }
        }

        private func remove(_ id: UUID) { continuations.removeValue(forKey: id) }

        func connect(to endpoint: AgentEndpoint,
                     credentials: AgentCredentials) async throws -> MonitorCapabilities {
            connectCalls.append((endpoint, credentials))
            if let connectError {
                state = .failed(connectError.localizedDescription)
                let failedState = state
                if holdsFailureEvents {
                    pendingFailureStates.append(failedState)
                } else {
                    for continuation in continuations.values {
                        continuation.yield(.stateChanged(failedState))
                    }
                }
                throw connectError
            }
            state = .connected(endpoint, capabilities)
            for c in continuations.values { c.yield(.stateChanged(state)) }
            return capabilities
        }

        func disconnect() async {
            disconnectCount += 1
            state = .disconnected
            for c in continuations.values { c.yield(.stateChanged(state)) }
        }

        /// 模拟已建立会话被网络/设备异常打断。
        func simulateFailure(_ message: String) {
            state = .failed(message)
            for c in continuations.values { c.yield(.stateChanged(state)) }
        }

        func ping() async throws -> TimeInterval { 0.005 }
        func fetchState() async throws -> MonitorDeviceState { MonitorDeviceState() }
        func setVolume(_ value: Int, unmute: Bool) async throws -> MonitorDeviceState { MonitorDeviceState() }
        func setMuted(_ muted: Bool) async throws -> MonitorDeviceState { MonitorDeviceState() }
        func setBacklight(_ value: Int) async throws -> Int { value }
        func rampBacklight(to value: Int, durationMs: Int) async throws {}
        func getSettings(_ keys: [String]) async throws -> [String: String] { [:] }
        func getSettings(_ keys: [String], namespace: String) async throws -> [String: String] {
            getSettingsCalls.append((keys, namespace))
            if namespace == "system" {
                return systemSettings.filter { keys.contains($0.key) }
            }
            return try await getSettings(keys)
        }
        func getSetting(_ key: String, namespace: String) async throws -> String {
            getSettingCalls.append((key, namespace))
            guard capabilities.systemSettings || namespace != "system" else {
                throw MonitorSessionError.unsupportedCapability("setting.get ns=\(namespace)")
            }
            if namespace == "system" { return systemSettings[key] ?? "" }
            return globalSettings[key] ?? ""
        }
        func setSetting(_ key: String, value: String) async throws {
            try await setSetting(key, value: value, namespace: "global")
        }
        func setSetting(_ key: String, value: String, namespace: String) async throws {
            setSettingCalls.append((key, value, namespace))
            if namespace == "system" {
                systemSettings[key] = value
            } else {
                globalSettings[key] = value
            }
        }
        func jniBatchGet(_ keys: [String]) async throws -> [String: String] { [:] }
        func jniSet(_ key: String, value: Int, upd: Int) async throws {}
        func jniColorGains(red: Int, green: Int, blue: Int) async throws {}
        func jniHdrToneMapping(_ value: Int, upd: Int) async throws {}
        func setColorfulLed(mode: String, illumination: Int?, colorTemp: Int?, colorValue: Int?) async throws {}
        func refreshPq() async throws {}
        func switchSource(_ input: Int) async throws {}
    }

    private final class InMemoryCredentialsStore: AgentCredentialsStore {
        private var store: [String: AgentCredentials] = [:]
        private(set) var deletedDeviceIds: [String] = []

        func save(_ credentials: AgentCredentials) throws {
            store[credentials.deviceId] = credentials
        }

        func load(deviceId: String) throws -> AgentCredentials? {
            store[deviceId]
        }

        func delete(deviceId: String) throws {
            deletedDeviceIds.append(deviceId)
            store.removeValue(forKey: deviceId)
        }
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "ConnectionCoordinatorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeCredentials(deviceByte: UInt8) throws -> AgentCredentials {
        try AgentCredentials(
            deviceId: String(repeating: String(format: "%02x", deviceByte), count: 16),
            token: String(repeating: "ab", count: 32))
    }

    private nonisolated func makeXMI3009Result() -> MonitorEDIDReadResult {
        .available(MonitorEDIDIdentity(
            manufacturer: "XMI",
            productID: 0x3009,
            productName: "Mi Monitor",
            edidUUID: "test-uuid"))
    }

    func testSetupUsesCurrentBuildVariantPort() async throws {
        let session = StubSession()
        let credentials = try makeCredentials(deviceByte: 0x42)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: InMemoryCredentialsStore(),
            defaults: makeDefaults(),
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { .unavailable })

        await coord.setupMonitor(MonitorCandidate(
            host: "192.0.2.42", model: "MiTV-GPro", manufacturer: "Xiaomi", serial: nil))

        let calls = await session.connectCalls
        XCTAssertNil(coord.setupError)
        XCTAssertEqual(calls.first?.0.port, 39876)
        XCTAssertEqual(coord.savedMonitor?.port, 39876)
    }

    func testSetupPairsWithBuildPackageNotProvisionedModel() async throws {
        let calls = ConnectionCallRecorder()
        let credentials = try makeCredentials(deviceByte: 0x43)
        let coord = ConnectionCoordinator(
            session: StubSession(),
            credentialsStore: InMemoryCredentialsStore(),
            defaults: makeDefaults(),
            provisionHandler: { _, _, _ in .success("MiTV-MFFU1") },
            pairingHandler: { _, package in
                calls.append(package)
                return .success(credentials)
            },
            edidReader: { .unavailable })

        await coord.setupMonitor(MonitorCandidate(
            host: "192.0.2.43", model: "MiTV-MFFU1", manufacturer: "Xiaomi", serial: nil))

        XCTAssertEqual(calls.values, ["com.silencelee.agent"])
        XCTAssertEqual(coord.savedMonitor?.packageName, "com.silencelee.agent")
        XCTAssertNil(coord.setupError)
    }

    func testDiscoverRanksSavedMonitorFirst() async {
        let defaults = makeDefaults()
        let saved = SavedMonitor(
            host: "192.0.2.30",
            port: 39876,
            deviceId: "dev-30",
            model: "MiTV-GPro",
            adbSerial: "SN-30",
            packageName: AgentIdentity.package)
        MonitorConnectionPreferences.save(saved, to: defaults)

        let session = StubSession()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: InMemoryCredentialsStore(),
            defaults: defaults,
            discoverHandler: {
                [
                    MonitorCandidate(host: "192.0.2.10", model: "MiTV-Other", manufacturer: "Xiaomi", serial: "SN-10"),
                    MonitorCandidate(host: "192.0.2.30", model: "MiTV-GPro", manufacturer: "Xiaomi", serial: "SN-30"),
                ]
            },
            edidReader: { .unavailable })

        await coord.discoverMonitors()

        XCTAssertEqual(coord.candidates.map(\.host), ["192.0.2.30", "192.0.2.10"])
        XCTAssertFalse(coord.isDiscovering)
    }

    func testSetupProvisionsPairsConnectsAndSavesMonitorWithEDIDProfile() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let provisionedHosts = ConnectionCallRecorder()
        let pairedPackages = ConnectionCallRecorder()
        let credentials = try makeCredentials(deviceByte: 0x20)

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { host, _, _ in
                provisionedHosts.append(host)
                return .success(AgentIdentity.package)
            },
            pairingHandler: { host, package in
                pairedPackages.append("\(host)|\(package)")
                return .success(credentials)
            },
            edidReader: { self.makeXMI3009Result() })

        await coord.start()
        let candidate = MonitorCandidate(
            host: "192.0.2.20",
            model: "MiTV-GPro",
            manufacturer: "Xiaomi",
            serial: "SN-20")
        await coord.setupMonitor(candidate)

        XCTAssertEqual(provisionedHosts.values, ["192.0.2.20"])
        XCTAssertEqual(pairedPackages.values, ["192.0.2.20|\(AgentIdentity.package)"])
        XCTAssertNil(coord.setupError)
        XCTAssertEqual(coord.savedMonitor?.host, "192.0.2.20")
        XCTAssertEqual(coord.savedMonitor?.deviceId, credentials.deviceId)
        XCTAssertEqual(coord.savedMonitor?.profile?.modelID, MonitorModelRegistry.gPro27U2026.id)
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.gPro27U2026)
        XCTAssertEqual(coord.monitorEDIDIdentifier, "XMI3009")
        XCTAssertTrue(coord.isMonitorAttachedToMac)
        XCTAssertEqual(MonitorConnectionPreferences.load(from: defaults)?.deviceId, credentials.deviceId)
        XCTAssertEqual(try credsStore.load(deviceId: credentials.deviceId), credentials)

        let calls = await session.connectCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.1, credentials)
    }

    func testRestoreConnectsWithSavedCredentialsWithoutADB() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let credentials = try makeCredentials(deviceByte: 0x11)
        try credsStore.save(credentials)

        let saved = SavedMonitor(
            host: "192.0.2.20",
            port: 39876,
            deviceId: credentials.deviceId,
            model: "MiTV-GPro",
            adbSerial: "SN-20",
            packageName: AgentIdentity.package,
            profile: MonitorProfile.make(from: makeXMI3009Result()))
        MonitorConnectionPreferences.save(saved, to: defaults)

        let provisionCalls = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, _, _ in
                provisionCalls.append("provision")
                return .success(AgentIdentity.package)
            },
            edidReader: { self.makeXMI3009Result() })

        await coord.start()
        await coord.restoreSavedMonitor()

        XCTAssertTrue(provisionCalls.values.isEmpty, "日常重连不应调用 ADB 配置")
        XCTAssertNil(coord.setupError)
        let calls = await session.connectCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0.canonicalHost, "192.0.2.20")
        XCTAssertEqual(calls.first?.1, credentials)
        XCTAssertEqual(coord.savedMonitor?.profile?.modelID,
                       MonitorModelRegistry.gPro27U2026.id)
        XCTAssertEqual(coord.authenticatedEndpoint?.canonicalHost, "192.0.2.20")
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.gPro27U2026)
    }

    func testRestoreFailsWithoutCredentialsAndDoesNotConnect() async throws {
        let defaults = makeDefaults()
        let session = StubSession()
        let saved = SavedMonitor(
            host: "192.0.2.20",
            port: 39876,
            deviceId: String(repeating: "ab", count: 16),
            model: "MiTV-GPro",
            adbSerial: "SN-20",
            packageName: AgentIdentity.package)
        MonitorConnectionPreferences.save(saved, to: defaults)

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: InMemoryCredentialsStore(),
            defaults: defaults,
            edidReader: { .unavailable })

        await coord.start()
        await coord.restoreSavedMonitor()

        XCTAssertNotNil(coord.setupError)
        let calls = await session.connectCalls
        XCTAssertTrue(calls.isEmpty, "缺少凭据时不应尝试连接")
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.unidentified)
    }

    func testForgetDisconnectsClearsSavedMonitorAndDeletesCredentials() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let credentials = try makeCredentials(deviceByte: 0x20)
        try credsStore.save(credentials)

        let saved = SavedMonitor(
            host: "192.0.2.20",
            port: 39876,
            deviceId: credentials.deviceId,
            model: "MiTV-GPro",
            adbSerial: "SN-20",
            packageName: AgentIdentity.package,
            profile: MonitorProfile.make(from: makeXMI3009Result()))
        MonitorConnectionPreferences.save(saved, to: defaults)

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { self.makeXMI3009Result() })

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.gPro27U2026)

        await coord.forgetSavedMonitor()

        XCTAssertNil(coord.savedMonitor)
        XCTAssertNil(MonitorConnectionPreferences.load(from: defaults))
        XCTAssertEqual(credsStore.deletedDeviceIds, [credentials.deviceId])
        XCTAssertNil(try credsStore.load(deviceId: credentials.deviceId))
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.unidentified)
        let disconnected = await session.state
        XCTAssertEqual(disconnected, .disconnected)
    }

    func testSetupMonitorDisconnectsExistingSessionBeforeProvisioning() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let firstCredentials = try makeCredentials(deviceByte: 0x31)
        let secondCredentials = try AgentCredentials(
            deviceId: firstCredentials.deviceId,
            token: String(repeating: "cd", count: 32))
        try credsStore.save(firstCredentials)

        let saved = SavedMonitor(
            host: "192.0.2.20",
            port: Int(AgentIdentity.port),
            deviceId: firstCredentials.deviceId,
            model: "MiTV-GPro",
            adbSerial: "SN-20",
            packageName: AgentIdentity.package)
        MonitorConnectionPreferences.save(saved, to: defaults)

        let events = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in
                events.append("provision")
                return .success(package)
            },
            pairingHandler: { _, _ in
                events.append("pair")
                return .success(secondCredentials)
            },
            edidReader: { .unavailable })

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)
        let disconnectsBefore = await session.disconnectCount
        XCTAssertEqual(disconnectsBefore, 0)

        let candidate = MonitorCandidate(
            host: "192.0.2.20", model: "MiTV-GPro", manufacturer: "Xiaomi", serial: "SN-20")
        await coord.setupMonitor(candidate)

        let disconnectsAfter = await session.disconnectCount
        XCTAssertEqual(disconnectsAfter, 1, "已连接态重新配置前应先主动断开旧会话")
        XCTAssertEqual(events.values, ["provision", "pair"])
        XCTAssertTrue(coord.isConnected)
        XCTAssertNil(coord.setupError)
        let calls = await session.connectCalls
        XCTAssertEqual(calls.last?.1, secondCredentials)
    }

    func testForgetSavedMonitorClearsCandidatesAndAllowsReSetup() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let candidate = MonitorCandidate(
            host: "192.0.2.20", model: "MiTV-GPro", manufacturer: "Xiaomi", serial: "SN-20")
        let firstCredentials = try makeCredentials(deviceByte: 0x41)
        let secondCredentials = try AgentCredentials(
            deviceId: firstCredentials.deviceId,
            token: String(repeating: "ef", count: 32))
        final class CounterBox: @unchecked Sendable { var value = 0 }
        let pairCount = CounterBox()

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            discoverHandler: { [candidate] },
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in
                pairCount.value += 1
                return .success(pairCount.value == 1 ? firstCredentials : secondCredentials)
            },
            edidReader: { .unavailable })

        await coord.start()
        await coord.discoverMonitors()
        await coord.setupMonitor(candidate)
        XCTAssertTrue(coord.isConnected)
        XCTAssertTrue(coord.candidates.isEmpty, "连接成功后应清空候选列表，卡片切换为已连接状态")

        await coord.discoverMonitors()
        XCTAssertFalse(coord.candidates.isEmpty)

        await coord.forgetSavedMonitor()
        XCTAssertNil(coord.savedMonitor)
        XCTAssertTrue(coord.candidates.isEmpty, "忘记显示器后应清空候选列表，回到初始搜索状态")
        XCTAssertFalse(coord.isSetupInProgress)
        XCTAssertFalse(coord.isConnected)

        await coord.discoverMonitors()
        XCTAssertEqual(coord.candidates, [candidate])
        await coord.setupMonitor(candidate)
        XCTAssertTrue(coord.isConnected)
        XCTAssertTrue(coord.candidates.isEmpty, "忘记后重新配对成功也应清空候选列表")
        XCTAssertNil(coord.setupError)
        XCTAssertEqual(coord.savedMonitor?.host, candidate.host)
        XCTAssertEqual(try credsStore.load(deviceId: secondCredentials.deviceId), secondCredentials)
    }

    func testRestoreClearsCandidatesOnSuccessAndSetupFailureKeepsCandidates() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let candidate = MonitorCandidate(
            host: "192.0.2.20", model: "MiTV-GPro", manufacturer: "Xiaomi", serial: "SN-20")
        let credentials = try makeCredentials(deviceByte: 0x51)

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            discoverHandler: { [candidate] },
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { .unavailable })

        await coord.start()
        await coord.discoverMonitors()
        await session.setConnectError(MonitorSessionError.connectionFailed("boom"))
        await coord.setupMonitor(candidate)
        XCTAssertFalse(coord.isConnected)
        XCTAssertEqual(coord.candidates, [candidate], "连接失败时应保留候选列表便于重试")

        await session.setConnectError(nil)
        await coord.setupMonitor(candidate)
        XCTAssertTrue(coord.isConnected)
        XCTAssertTrue(coord.candidates.isEmpty)

        await coord.discoverMonitors()
        XCTAssertEqual(coord.candidates, [candidate])
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)
        XCTAssertTrue(coord.candidates.isEmpty, "重新连接成功后应清空候选列表回到已连接状态")
    }

    // MARK: - Agent 卸载

    private func makeSavedSetup() throws -> (SavedMonitor, AgentCredentials, UserDefaults, InMemoryCredentialsStore, StubSession) {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let credentials = try makeCredentials(deviceByte: 0x61)
        try credsStore.save(credentials)
        let saved = SavedMonitor(
            host: "192.0.2.20",
            port: 39876,
            deviceId: credentials.deviceId,
            model: "MiTV-GPro",
            adbSerial: "SN-20",
            packageName: AgentIdentity.package)
        MonitorConnectionPreferences.save(saved, to: defaults)
        return (saved, credentials, defaults, credsStore, session)
    }

    func testUninstallAgentClearsSavedMonitorAndCredentialsOnSuccess() async throws {
        let (_, credentials, defaults, credsStore, session) = try makeSavedSetup()
        let calls = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { host, package in
                calls.append("\(host)|\(package)")
                return .success(())
            },
            edidReader: { .unavailable })

        await coord.start()
        await coord.uninstallAgent()

        XCTAssertEqual(calls.values, ["192.0.2.20|\(AgentIdentity.package)"])
        XCTAssertNil(coord.savedMonitor)
        XCTAssertNil(MonitorConnectionPreferences.load(from: defaults))
        XCTAssertEqual(credsStore.deletedDeviceIds, [credentials.deviceId])
        XCTAssertEqual(coord.agentUninstallState, .succeeded)
        XCTAssertFalse(coord.isSetupInProgress)
    }

    func testUninstallAgentFailureKeepsSavedMonitorAndCredentials() async throws {
        let (_, credentials, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { _, _ in .failure(MonitorConnectionError("adb offline")) },
            edidReader: { .unavailable })

        await coord.start()
        await coord.uninstallAgent()

        XCTAssertEqual(coord.agentUninstallState, .failed("adb offline"))
        XCTAssertNotNil(coord.savedMonitor)
        XCTAssertTrue(credsStore.deletedDeviceIds.isEmpty)
        XCTAssertEqual(try credsStore.load(deviceId: credentials.deviceId), credentials)
    }

    func testUninstallAgentOnlineWithAdbDisabledEnablesAndRestores() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        await session.setGlobalSetting("adb_enabled", value: "0")
        let events = ConnectionCallRecorder()
        let connectCalls = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { host, package in
                events.append("uninstall:\(host)|\(package)")
                return .success(())
            },
            edidReader: { .unavailable },
            upgradeConnectHandler: { host in
                connectCalls.append(host)
                return AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            restoreAdbDisabledHandler: { host in
                events.append("restore:\(host)")
                return true
            },
            networkMonitorEnabled: false)

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)
        await coord.uninstallAgent()

        let getCalls = await session.getSettingCalls.filter { $0.0 == "adb_enabled" }
        XCTAssertEqual(getCalls.first?.1, "global")
        let setCalls = await session.setSettingCalls.filter { $0.0 == "adb_enabled" }
        XCTAssertEqual(setCalls.map { "\($0.1)@\($0.2)" }, ["1@global"])
        XCTAssertEqual(connectCalls.values, [saved.host])
        XCTAssertEqual(events.values, [
            "uninstall:\(saved.host)|\(AgentIdentity.package)",
            "restore:\(saved.host)",
        ])
        XCTAssertEqual(coord.agentUninstallState, .succeeded)
        XCTAssertNil(coord.agentUninstallWarning)
        XCTAssertNil(coord.savedMonitor)
        XCTAssertEqual(credsStore.deletedDeviceIds, [credentials.deviceId])
        let pending = PendingAdbRestoreStore(defaults: defaults)
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: saved.host))
    }

    func testUninstallAgentOnlineWithAdbEnabledLeavesUserAdbOn() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        await session.setGlobalSetting("adb_enabled", value: "1")
        let restoreCalls = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { _, _ in .success(()) },
            edidReader: { .unavailable },
            restoreAdbDisabledHandler: { host in
                restoreCalls.append(host)
                return true
            },
            networkMonitorEnabled: false)

        await coord.start()
        await coord.restoreSavedMonitor()
        await coord.uninstallAgent()

        let setCalls = await session.setSettingCalls.filter { $0.0 == "adb_enabled" }
        XCTAssertTrue(setCalls.isEmpty, "原本开启的 ADB 不应被改写")
        XCTAssertTrue(restoreCalls.values.isEmpty, "原本开启的 ADB 卸载后不应关闭")
        let pending = PendingAdbRestoreStore(defaults: defaults)
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: saved.host))
        XCTAssertEqual(coord.agentUninstallState, .succeeded)
        XCTAssertNil(coord.savedMonitor)
    }

    func testUninstallAgentOfflineSkipsRpcAndRunsPureAdbPath() async throws {
        let (saved, _, defaults, credsStore, session) = try makeSavedSetup()
        let uninstallCalls = ConnectionCallRecorder()
        let restoreCalls = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { host, package in
                uninstallCalls.append("\(host)|\(package)")
                return .success(())
            },
            edidReader: { .unavailable },
            restoreAdbDisabledHandler: { host in
                restoreCalls.append(host)
                return true
            },
            networkMonitorEnabled: false)

        await coord.start()
        XCTAssertFalse(coord.isConnected)
        await coord.uninstallAgent()

        XCTAssertEqual(uninstallCalls.values, ["\(saved.host)|\(AgentIdentity.package)"])
        let getCalls = await session.getSettingCalls
        let setCalls = await session.setSettingCalls
        XCTAssertTrue(getCalls.isEmpty, "会话离线时不应尝试 v3 RPC")
        XCTAssertTrue(setCalls.isEmpty)
        XCTAssertTrue(restoreCalls.values.isEmpty)
        XCTAssertEqual(coord.agentUninstallState, .succeeded)
        XCTAssertNil(coord.savedMonitor)
    }

    func testUninstallAgentSuccessWithAdbRestoreFailureStillSucceedsWithWarning() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        await session.setGlobalSetting("adb_enabled", value: "0")
        let logs = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { _, _ in .success(()) },
            edidReader: { .unavailable },
            upgradeConnectHandler: { _ in
                AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            restoreAdbDisabledHandler: { _ in false },
            networkMonitorEnabled: false)
        coord.onLog = { level, message in
            logs.append("\(level):\(message)")
        }

        await coord.start()
        await coord.restoreSavedMonitor()
        await coord.uninstallAgent()

        XCTAssertEqual(coord.agentUninstallState, .succeeded)
        XCTAssertNil(coord.savedMonitor)
        XCTAssertEqual(credsStore.deletedDeviceIds, [credentials.deviceId])
        let warning = try XCTUnwrap(coord.agentUninstallWarning)
        XCTAssertTrue(warning.contains("未能自动关闭显示器网络调试"))
        XCTAssertTrue(warning.contains("手动关闭"))
        XCTAssertTrue(logs.values.contains { $0.contains(warning) })
        XCTAssertFalse(PendingAdbRestoreStore(defaults: defaults)
            .hasPending(deviceId: credentials.deviceId, host: saved.host))
    }

    func testUninstallAgentFailureRollsBackTemporarilyEnabledAdb() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        await session.setGlobalSetting("adb_enabled", value: "0")
        let restoreCalls = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { _, _ in .failure(MonitorConnectionError("adb offline")) },
            edidReader: { .unavailable },
            upgradeConnectHandler: { _ in
                AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            restoreAdbDisabledHandler: { host in
                restoreCalls.append(host)
                return true
            },
            networkMonitorEnabled: false,
            reconnectBackoff: [.seconds(60)])

        await coord.start()
        await coord.restoreSavedMonitor()
        await coord.uninstallAgent()

        let setCalls = await session.setSettingCalls.filter { $0.0 == "adb_enabled" }
        XCTAssertEqual(setCalls.map { "\($0.1)@\($0.2)" }, ["1@global", "0@global"])
        XCTAssertTrue(restoreCalls.values.isEmpty, "在线时优先经当前 v3 会话回滚")
        let pending = PendingAdbRestoreStore(defaults: defaults)
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: saved.host))
        XCTAssertEqual(coord.agentUninstallState, .failed("adb offline"))
        XCTAssertNotNil(coord.savedMonitor)
        XCTAssertEqual(try credsStore.load(deviceId: credentials.deviceId), credentials)
    }

    func testForgetSavedMonitorClearsPendingAdbRestoreAndTriggersShellCleanup() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        let pending = PendingAdbRestoreStore(defaults: defaults)
        pending.mark(deviceId: credentials.deviceId, host: saved.host)
        let shellCalls = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            restoreAdbDisabledHandler: { host in
                shellCalls.append(host)
                return true
            })

        await coord.start()
        await coord.forgetSavedMonitor()

        XCTAssertNil(coord.savedMonitor)
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: saved.host))
        let triggered = await waitUntil { !shellCalls.values.isEmpty }
        XCTAssertTrue(triggered, "忘记设备时应尽力触发一次原 host 的后台 ADB 清理")
        XCTAssertEqual(shellCalls.values, [saved.host])
    }

    func testForgetSavedMonitorRestoreFailureClearsOrphanPendingAndLogsWarning() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        let pending = PendingAdbRestoreStore(defaults: defaults)
        pending.mark(deviceId: credentials.deviceId, host: saved.host)
        let logs = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            restoreAdbDisabledHandler: { _ in false },
            networkMonitorEnabled: false)
        coord.onLog = { level, message in logs.append("\(level):\(message)") }

        await coord.start()
        let restored = await coord.forgetSavedMonitor()

        XCTAssertFalse(restored)
        XCTAssertNil(coord.savedMonitor)
        XCTAssertFalse(pending.hasPending(deviceId: credentials.deviceId, host: saved.host),
                       "设备已忘记后孤立 pending 不会被后续流程消费，应清理避免死记录")
        XCTAssertTrue(logs.values.contains { $0.contains("未能自动关闭显示器网络调试") })
    }

    func testUninstallSuccessKeepsRunningStateDuringAdbRestoreAndClearsOrphanPendingOnFailure() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        await session.setGlobalSetting("adb_enabled", value: "0")
        let restoreStarted = ConnectionCallRecorder()
        let gate = DispatchSemaphore(value: 0)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { _, _ in .success(()) },
            edidReader: { .unavailable },
            upgradeConnectHandler: { _ in
                AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            restoreAdbDisabledHandler: { host in
                restoreStarted.append(host)
                gate.wait()
                return false
            },
            networkMonitorEnabled: false)

        await coord.start()
        await coord.restoreSavedMonitor()
        let task = Task { await coord.uninstallAgent() }
        let started = await waitUntil { !restoreStarted.values.isEmpty }
        XCTAssertTrue(started)
        XCTAssertTrue(coord.isSetupInProgress,
                      "ADB 恢复结束前应保持处理中，避免界面状态闪烁与并发重入")
        XCTAssertEqual(coord.agentUninstallState, .running)

        gate.signal()
        await task.value
        XCTAssertFalse(coord.isSetupInProgress)
        XCTAssertEqual(coord.agentUninstallState, .succeeded)
        XCTAssertFalse(PendingAdbRestoreStore(defaults: defaults)
            .hasPending(deviceId: credentials.deviceId, host: saved.host))
        XCTAssertNotNil(coord.agentUninstallWarning)
    }

    func testUninstallGenerationChangeDoesNotClearSupersedingWorkflowOrLosePending() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        await session.setGlobalSetting("adb_enabled", value: "0")
        let uninstallStarted = ConnectionCallRecorder()
        let setupStarted = ConnectionCallRecorder()
        let logs = ConnectionCallRecorder()
        let uninstallGate = DispatchSemaphore(value: 0)
        let setupGate = DispatchSemaphore(value: 0)
        let newCredentials = try makeCredentials(deviceByte: 0x62)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in
                setupStarted.append(package)
                setupGate.wait()
                return .success(package)
            },
            pairingHandler: { _, _ in .success(newCredentials) },
            uninstallHandler: { _, _ in
                uninstallStarted.append("uninstall")
                uninstallGate.wait()
                return .success(())
            },
            edidReader: { .unavailable },
            upgradeConnectHandler: { _ in
                AdbConnectRetryResult(connected: true, attempts: 1, lastState: "device")
            },
            networkMonitorEnabled: false)
        coord.onLog = { level, message in logs.append("\(level):\(message)") }

        await coord.start()
        await coord.restoreSavedMonitor()
        let uninstallTask = Task { await coord.uninstallAgent() }
        let uninstallInProgress = await waitUntil { !uninstallStarted.values.isEmpty }
        XCTAssertTrue(uninstallInProgress)

        let setupTask = Task {
            await coord.setupMonitor(MonitorCandidate(
                host: "192.0.2.62", model: "MiTV-MFFU1", manufacturer: "Xiaomi", serial: nil))
        }
        let setupInProgress = await waitUntil { !setupStarted.values.isEmpty }
        XCTAssertTrue(setupInProgress)
        XCTAssertTrue(coord.isSetupInProgress)
        let setupMessageBefore = coord.setupMessage

        uninstallGate.signal()
        await uninstallTask.value
        XCTAssertTrue(coord.isSetupInProgress,
                      "旧卸载流程不得清除已接管工作流的进行中状态")
        XCTAssertEqual(coord.setupMessage, setupMessageBefore)
        XCTAssertTrue(PendingAdbRestoreStore(defaults: defaults)
            .hasPending(deviceId: credentials.deviceId, host: saved.host),
                      "被接管的卸载必须保留临时开启 ADB 的补偿记录")
        XCTAssertTrue(logs.values.contains { $0.contains("已被其他工作流接管") },
                      "被接管的卸载应记录补偿保留告警")

        setupGate.signal()
        await setupTask.value
        XCTAssertEqual(coord.savedMonitor?.deviceId, newCredentials.deviceId)
        XCTAssertFalse(coord.isSetupInProgress)
    }

    func testRestoreAndForgetAreRejectedWhileSetupIsInProgress() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let credentials = try makeCredentials(deviceByte: 0x63)
        let started = ConnectionCallRecorder()
        let gate = DispatchSemaphore(value: 0)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in
                started.append(package)
                gate.wait()
                return .success(package)
            },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { .unavailable })

        let setupTask = Task {
            await coord.setupMonitor(MonitorCandidate(
                host: "192.0.2.63", model: "MiTV-MFFU1", manufacturer: "Xiaomi", serial: nil))
        }
        let entered = await waitUntil { !started.values.isEmpty }
        XCTAssertTrue(entered)
        XCTAssertTrue(coord.isSetupInProgress)

        let restoreOutcome = await coord.restoreSavedMonitor()
        XCTAssertEqual(restoreOutcome, .aborted)
        let didForget = await coord.forgetSavedMonitor()
        XCTAssertFalse(didForget)
        XCTAssertTrue(coord.isSetupInProgress)

        gate.signal()
        await setupTask.value
        XCTAssertFalse(coord.isSetupInProgress)
        XCTAssertEqual(coord.savedMonitor?.deviceId, credentials.deviceId)
    }

    // MARK: - 网络变化与自动重连
    // MARK: - 网络变化与自动重连


    private func waitUntil(_ condition: @escaping () async -> Bool,
                           timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }

    func testNetworkSatisfiedTriggersSavedMonitorRestore() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            networkReconnectDebounce: .zero)

        await coord.start()
        XCTAssertFalse(coord.isConnected)

        coord.handleNetworkPathUpdate(isSatisfied: true)

        let connected = await waitUntil { coord.isConnected }
        XCTAssertTrue(connected)
        let calls = await session.connectCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0.canonicalHost, "192.0.2.20")
    }

    func testNetworkSatisfiedWithoutSavedMonitorDoesNotConnect() async {
        let session = StubSession()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: InMemoryCredentialsStore(),
            defaults: makeDefaults(),
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            networkReconnectDebounce: .zero)

        await coord.start()
        coord.handleNetworkPathUpdate(isSatisfied: true)
        try? await Task.sleep(for: .milliseconds(50))

        let calls = await session.connectCalls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertFalse(coord.isConnected)
    }

    func testUnexpectedDisconnectSchedulesBackoffReconnect() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            reconnectBackoff: [.milliseconds(10)])

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)

        await session.simulateFailure("网络中断")

        let reconnected = await waitUntil { (await session.connectCalls.count) == 2 }
        XCTAssertTrue(reconnected, "异常断开后应自动退避重连一次")
        XCTAssertTrue(coord.isConnected)
    }

    func testBackoffReconnectStopsAfterConfiguredAttempts() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            reconnectBackoff: [.milliseconds(10)])

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)

        await session.setConnectError(MonitorSessionError.connectionFailed("still offline"))
        await session.simulateFailure("网络中断")

        // 首次自动重连会失败；达到上限后不再继续尝试。
        let retried = await waitUntil { (await session.connectCalls.count) == 2 }
        XCTAssertTrue(retried)
        try? await Task.sleep(for: .milliseconds(100))
        let calls = await session.connectCalls
        XCTAssertEqual(calls.count, 2, "退避重连次数达到上限后不应继续连接")
        XCTAssertFalse(coord.isConnected)
    }

    func testNetworkRestoreFailureContinuesBackoffReconnect() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        await session.setConnectError(MonitorSessionError.connectionFailed("still offline"))
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            networkReconnectDebounce: .zero,
            reconnectBackoff: [.milliseconds(10), .milliseconds(20)])

        await coord.start()
        coord.handleNetworkPathUpdate(isSatisfied: true)

        // 网络恢复触发首次尝试失败后，应继续走 10ms/20ms 退避，而不是停在一次。
        let retried = await waitUntil { (await session.connectCalls.count) == 3 }
        XCTAssertTrue(retried, "网络触发的恢复失败后应继续退避重连")
        try? await Task.sleep(for: .milliseconds(80))
        let calls = await session.connectCalls
        XCTAssertEqual(calls.count, 3)
        XCTAssertFalse(coord.isConnected)
    }

    func testNetworkRestoreFailureContinuesBackoffWhenFailureEventArrivesLate() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        await session.setConnectError(MonitorSessionError.connectionFailed("still offline"))
        await session.holdFailureEvents()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            networkReconnectDebounce: .zero,
            reconnectBackoff: [.milliseconds(10), .milliseconds(20)])

        await coord.start()
        coord.handleNetworkPathUpdate(isSatisfied: true)

        let attempted = await waitUntil { (await session.connectCalls.count) == 1 }
        XCTAssertTrue(attempted)
        let settled = await waitUntil { !coord.isSetupInProgress }
        XCTAssertTrue(settled)
        // 模拟 CI 上更常见的顺序：会话失败事件晚于 restore 返回。
        await session.releasePendingFailureEvents()

        let retried = await waitUntil { (await session.connectCalls.count) == 3 }
        XCTAssertTrue(retried, "失败事件晚于 restore 返回时仍应继续退避重连")
        XCTAssertFalse(coord.isConnected)
    }

    func testUninstallFailureSchedulesReconnectAfterAgentRestart() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            uninstallHandler: { _, _ in .failure(MonitorConnectionError("adb offline")) },
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            reconnectBackoff: [.milliseconds(10)])

        await coord.start()
        await coord.uninstallAgent()
        XCTAssertEqual(coord.agentUninstallState, .failed("adb offline"))

        // Agent 可能被 force-stop；卸载失败后应尝试恢复连接。
        let reconnected = await waitUntil { (await session.connectCalls.count) == 1 }
        XCTAssertTrue(reconnected, "卸载失败后应安排一次连接恢复")
    }

    // MARK: - 无线销售名称识别

    func testSetupWithoutEDIDResolvesSaleNameAndPersists() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        await session.setSystemSetting("dk_sale_name", value: "REDMI 显示器 G Pro 27U 2026")
        let credentials = try makeCredentials(deviceByte: 0x51)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { .unavailable })

        await coord.setupMonitor(MonitorCandidate(
            host: "192.0.2.51", model: "MiTV-MFFU1", manufacturer: "Xiaomi", serial: nil))
        let resolved = await waitUntil { coord.savedMonitor?.saleModelName == "G Pro 27U 2026" }
        XCTAssertTrue(resolved)
        XCTAssertNil(coord.savedMonitor?.profile)
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.gPro27U2026)
        XCTAssertNil(coord.monitorEDIDIdentifier)
        XCTAssertEqual(MonitorConnectionPreferences.load(from: defaults)?.saleModelName,
                       "G Pro 27U 2026")
        let calls = await session.getSettingsCalls
        XCTAssertEqual(calls.first?.0, ["dk_sale_name"])
        XCTAssertEqual(calls.first?.1, "system")
    }

    func testWiredEDIDProfileWinsOverWirelessSaleName() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        await session.setSystemSetting("dk_sale_name", value: "REDMI 显示器 G Pro 32U 2026")
        let credentials = try makeCredentials(deviceByte: 0x52)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { self.makeXMI3009Result() })

        await coord.setupMonitor(MonitorCandidate(
            host: "192.0.2.52", model: "MiTV-MFFU1", manufacturer: "Xiaomi", serial: nil))
        let readDone = await waitUntil { coord.savedMonitor?.saleModelName == "G Pro 32U 2026" }
        XCTAssertTrue(readDone)
        XCTAssertEqual(coord.savedMonitor?.profile?.modelID, MonitorModelRegistry.gPro27U2026.id)
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.gPro27U2026)
        XCTAssertEqual(coord.monitorEDIDIdentifier, "XMI3009")
    }

    func testUnlistedSaleNameRemainsAvailableForDisplay() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        await session.setSystemSetting("dk_sale_name", value: "REDMI 显示器 G Pro 99X 2027")
        let credentials = try makeCredentials(deviceByte: 0x53)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { .unavailable })

        await coord.setupMonitor(MonitorCandidate(
            host: "192.0.2.53", model: "MiTV-MFFU1", manufacturer: "Xiaomi", serial: nil))
        let resolved = await waitUntil { coord.activeSaleModelName == "G Pro 99X 2027" }
        XCTAssertTrue(resolved)
        XCTAssertNil(coord.savedMonitor?.profile)
        XCTAssertEqual(coord.savedMonitor?.saleModelName, "G Pro 99X 2027")
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.unidentified)
    }

    func testSaleNameReadSkippedWithoutSystemSettingsCapability() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        var caps = MonitorCapabilities.full
        caps.systemSettings = false
        await session.setCapabilities(caps)
        await session.setSystemSetting("dk_sale_name", value: "REDMI 显示器 G Pro 27U 2026")
        let credentials = try makeCredentials(deviceByte: 0x54)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { .unavailable })

        await coord.setupMonitor(MonitorCandidate(
            host: "192.0.2.54", model: "MiTV-MFFU1", manufacturer: "Xiaomi", serial: nil))
        try await Task.sleep(for: .milliseconds(50))
        let calls = await session.getSettingCalls
        let settingsCalls = await session.getSettingsCalls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(settingsCalls.isEmpty)
        XCTAssertNil(coord.savedMonitor?.saleModelName)
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.unidentified)
    }

    func testOfflineIdentifiedEDIDProfileWinsOverPersistedSaleName() throws {
        let defaults = makeDefaults()
        let saved = SavedMonitor(
            host: "192.0.2.56",
            port: 39876,
            deviceId: String(repeating: "56", count: 16),
            model: "MiTV-MFFU1",
            adbSerial: nil,
            packageName: AgentIdentity.package,
            profile: MonitorProfile.make(from: makeXMI3009Result()),
            saleModelName: "G Pro 32U 2026")
        MonitorConnectionPreferences.save(saved, to: defaults)

        let coord = ConnectionCoordinator(
            session: StubSession(),
            credentialsStore: InMemoryCredentialsStore(),
            defaults: defaults,
            edidReader: { .unavailable })

        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.gPro27U2026)
        XCTAssertNil(coord.activeSaleModelName)
        XCTAssertNil(coord.monitorEDIDIdentifier,
                       "离线未认证时不应暴露缓存的 EDID 标识")
    }

    func testUnknownEDIDProfileDoesNotSuppressSaleModelNameWhenConnected() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let credentials = try makeCredentials(deviceByte: 0x57)
        try credsStore.save(credentials)
        let unknownResult: MonitorEDIDReadResult = .available(MonitorEDIDIdentity(
            manufacturer: "XMI",
            productID: 0x1234,
            productName: "Mi Monitor",
            edidUUID: "unknown-uuid"))
        let saved = SavedMonitor(
            host: "192.0.2.57",
            port: 39876,
            deviceId: credentials.deviceId,
            model: "MiTV-MFFU1",
            adbSerial: nil,
            packageName: AgentIdentity.package,
            profile: MonitorProfile.make(from: unknownResult),
            saleModelName: "G Pro 32U 2026")
        MonitorConnectionPreferences.save(saved, to: defaults)
        await session.setSystemSetting("dk_sale_name", value: "REDMI 显示器 G Pro 32U 2026")

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { unknownResult })
        await coord.start()
        await coord.restoreSavedMonitor()

        XCTAssertTrue(coord.isConnected)
        XCTAssertEqual(coord.activeSaleModelName, "G Pro 32U 2026")
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.gPro32U2026)
        XCTAssertNil(coord.monitorEDIDIdentifier)
    }

    func testReconfigureWithoutEDIDPreservesProfileAndSaleNameForSameDevice() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let credentials = try makeCredentials(deviceByte: 0x55)
        try credsStore.save(credentials)
        let existing = SavedMonitor(
            host: "192.0.2.55",
            port: 39876,
            deviceId: credentials.deviceId,
            model: "MiTV-MFFU1",
            adbSerial: nil,
            packageName: AgentIdentity.package,
            profile: MonitorProfile.make(from: makeXMI3009Result()),
            saleModelName: "G Pro 27U 2026")
        MonitorConnectionPreferences.save(existing, to: defaults)

        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { .unavailable })

        await coord.setupMonitor(MonitorCandidate(
            host: "192.0.2.155", model: "MiTV-MFFU1", manufacturer: "Xiaomi", serial: nil))

        XCTAssertEqual(coord.savedMonitor?.host, "192.0.2.155")
        XCTAssertEqual(coord.savedMonitor?.profile?.modelID, MonitorModelRegistry.gPro27U2026.id)
        XCTAssertEqual(coord.savedMonitor?.saleModelName, "G Pro 27U 2026")
        XCTAssertEqual(coord.activeMonitorModel, MonitorModelRegistry.gPro27U2026)
    }

    func testAutoMatchKeywordsAndInclusionRules() {
        XCTAssertEqual(
            MonitorAutoMatch.keywords(edidProductName: "Mi Monitor",
                                      modelName: "G Pro 27U 2026",
                                      registryProductName: "Mi Monitor"),
            ["Mi Monitor", "G Pro 27U 2026"])
        XCTAssertEqual(
            MonitorAutoMatch.keywords(edidProductName: "  Mi Monitor ",
                                      modelName: "mi monitor",
                                      registryProductName: "Mi Monitor"),
            ["Mi Monitor"])
        XCTAssertEqual(
            MonitorAutoMatch.keywords(edidProductName: nil,
                                      modelName: nil,
                                      registryProductName: "Mi Monitor"),
            ["Mi Monitor"])

        let screenKeywords = ["Mi Monitor", "G Pro 27U 2026"]
        XCTAssertTrue(MonitorAutoMatch.matches("Mi Monitor", keywords: screenKeywords))
        XCTAssertTrue(MonitorAutoMatch.matches("G Pro 27U 2026", keywords: screenKeywords))
        XCTAssertFalse(MonitorAutoMatch.matches("Built-in Retina Display", keywords: screenKeywords))

        XCTAssertTrue(MonitorAutoMatch.matches("Mi Monitor", keywords: ["Mi Monitor"]))
        XCTAssertTrue(MonitorAutoMatch.matches("Mi Monitor (eqMac)", keywords: ["Mi Monitor"]))
        XCTAssertFalse(MonitorAutoMatch.matches("MacBook Air Speakers", keywords: ["Mi Monitor"]))
        XCTAssertFalse(MonitorAutoMatch.matches(nil, keywords: ["Mi Monitor"]))
        XCTAssertFalse(MonitorAutoMatch.matches("", keywords: ["Mi Monitor"]))

        XCTAssertTrue(MonitorAutoMatch.matches("MacBook Air Speakers", keywords: []))
        XCTAssertTrue(MonitorAutoMatch.matches(nil, keywords: []))
    }
}
