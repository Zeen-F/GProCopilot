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

private final class DurationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Duration] = []

    func append(_ duration: Duration) {
        lock.lock()
        entries.append(duration)
        lock.unlock()
    }

    var values: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class DiagnosticEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [ConnectionDiagnosticEvent] = []

    func append(_ event: ConnectionDiagnosticEvent) {
        lock.lock()
        entries.append(event)
        lock.unlock()
    }

    var values: [ConnectionDiagnosticEvent] {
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
        var connectFailuresRemaining: Int?
        var capabilities: MonitorCapabilities = .full
        var systemSettings: [String: String] = [:]
        var globalSettings: [String: String] = [:]
        var getSettingErrors: [String: Error] = [:]
        var pingError: Error?
        var holdsConnectAttempts = false
        private var connectAttempts = 0
        private var heldConnectContinuations: [(Int, CheckedContinuation<Void, Error>)] = []
        private var lastFailureDetailValue: DiagnosticErrorDetail?
        private(set) var connectCalls: [(AgentEndpoint, AgentCredentials)] = []
        private(set) var disconnectCount = 0
        private(set) var getSettingCalls: [(String, String)] = []
        private(set) var getSettingsCalls: [([String], String)] = []
        private(set) var setSettingCalls: [(String, String, String)] = []
        private var continuations: [UUID: AsyncStream<MonitorSessionEvent>.Continuation] = [:]
        private var holdsFailureEvents = false
        private var pendingFailureStates: [MonitorSessionState] = []

        func setConnectError(_ error: Error?) { connectError = error }
        func setConnectFailures(_ count: Int?) { connectFailuresRemaining = count }
        func failGetSetting(_ key: String, error: Error = MonitorSessionError.commandFailed("get failed")) {
            getSettingErrors[key] = error
        }
        func setPingError(_ error: Error?) { pingError = error }
        func setLastFailureDetail(_ detail: DiagnosticErrorDetail?) { lastFailureDetailValue = detail }
        func setCapabilities(_ value: MonitorCapabilities) { capabilities = value }
        func setSystemSetting(_ key: String, value: String) { systemSettings[key] = value }
        func setGlobalSetting(_ key: String, value: String) { globalSettings[key] = value }

        func holdConnectAttempts() { holdsConnectAttempts = true }
        func releaseConnectAttempts(failWith error: Error? = nil) {
            holdsConnectAttempts = false
            let waiters = heldConnectContinuations
            heldConnectContinuations.removeAll()
            for (_, waiter) in waiters {
                if let error { waiter.resume(throwing: error) }
                else { waiter.resume() }
            }
        }
        func releaseConnectAttempt(_ attempt: Int, failWith error: Error? = nil) {
            guard let index = heldConnectContinuations.firstIndex(where: { $0.0 == attempt }) else {
                return
            }
            let waiter = heldConnectContinuations.remove(at: index).1
            if let error { waiter.resume(throwing: error) }
            else { waiter.resume() }
        }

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
            connectAttempts += 1
            if holdsConnectAttempts {
                let attempt = connectAttempts
                try await withCheckedThrowingContinuation { continuation in
                    heldConnectContinuations.append((attempt, continuation))
                }
            }
            if let remaining = connectFailuresRemaining {
                if remaining > 0 {
                    connectFailuresRemaining = remaining - 1
                    let error = connectError ?? MonitorSessionError.connectionFailed("offline")
                    return try await failConnect(error)
                }
            } else if let connectError {
                return try await failConnect(connectError)
            }
            state = .connected(endpoint, capabilities)
            lastFailureDetailValue = nil
            for c in continuations.values { c.yield(.stateChanged(state)) }
            return capabilities
        }

        private func failConnect(_ error: Error) async throws -> MonitorCapabilities {
            state = .failed(error.localizedDescription)
            let failedState = state
            if holdsFailureEvents {
                pendingFailureStates.append(failedState)
            } else {
                for continuation in continuations.values {
                    continuation.yield(.stateChanged(failedState))
                }
            }
            throw error
        }

        func disconnect() async {
            disconnectCount += 1
            state = .disconnected
            for c in continuations.values { c.yield(.stateChanged(state)) }
        }

        /// 模拟已建立会话被网络/设备异常打断。
        func simulateFailure(_ message: String, detail: DiagnosticErrorDetail? = nil) {
            lastFailureDetailValue = detail
            state = .failed(message)
            for c in continuations.values { c.yield(.stateChanged(state)) }
        }

        func lastFailureDetail() async -> DiagnosticErrorDetail? {
            if let lastFailureDetailValue { return lastFailureDetailValue }
            if let sessionError = connectError as? MonitorSessionError {
                return sessionError.diagnosticDetail
            }
            if let clientError = connectError as? AgentClientError {
                return clientError.diagnosticDetail
            }
            return nil
        }

        func ping() async throws -> TimeInterval { 0.005 }
        func ping(timeout: TimeInterval) async throws -> TimeInterval {
            if let pingError { throw pingError }
            return 0.005
        }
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
            if let error = getSettingErrors[key] { throw error }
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

    func testCappedBackoffKeepsRetryingAfterConfiguredSequence() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let delays = DurationRecorder()
        let events = DiagnosticEventRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            reconnectBackoff: [.milliseconds(5), .milliseconds(10)],
            reconnectJitter: { $0 },
            reconnectSleeper: { delay in
                delays.append(delay)
                await Task.yield()
            })

        coord.onDiagnosticEvent = { events.append($0) }
        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)

        await session.setConnectError(MonitorSessionError.connectionFailed("still offline"))
        await session.setConnectFailures(4)
        await session.simulateFailure("网络中断")

        // 第 5 次尝试成功：延迟序列 5/10/10/10/10，证明达到序列末尾后仍继续封顶重试。
        let reconnected = await waitUntil {
            let calls = await session.connectCalls.count
            return coord.isConnected && calls == 6
        }
        XCTAssertTrue(reconnected, "封顶退避必须持续重试直到恢复")
        let ms = delays.values.map(Self.durationMilliseconds)
        XCTAssertEqual(Array(ms.prefix(5)), [5, 10, 10, 10, 10])
        XCTAssertTrue(events.values.contains { event in
            if case .cappedBackoff(let host, _, let delayMs) = event {
                return host == "192.0.2.20" && delayMs == 10
            }
            return false
        }, "进入封顶慢重试应发出诊断事件：\(events.values)")
    }

    func testNetworkRestoreFailureContinuesBackoffReconnect() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let delays = DurationRecorder()
        await session.setConnectError(MonitorSessionError.connectionFailed("still offline"))
        await session.setConnectFailures(3)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            networkReconnectDebounce: .zero,
            reconnectBackoff: [.milliseconds(10), .milliseconds(20)],
            reconnectJitter: { $0 },
            reconnectSleeper: { delay in
                delays.append(delay)
                await Task.yield()
            })

        await coord.start()
        coord.handleNetworkPathUpdate(isSatisfied: true)

        // 网络触发首次尝试 + 3 次失败后继续走 10/20/20 退避，第 4 次尝试成功。
        let connected = await waitUntil { coord.isConnected }
        XCTAssertTrue(connected, "网络触发的恢复失败后应持续退避重连")
        let calls = await session.connectCalls
        XCTAssertEqual(calls.count, 4)
        // networkReconnectDebounce 为 0，随后 3 次失败连接分别按 10/20/20 退避。
        XCTAssertEqual(delays.values.map(Self.durationMilliseconds), [0, 10, 20, 20])
    }

    func testNetworkRestoreFailureContinuesBackoffWhenFailureEventArrivesLate() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        await session.setConnectError(MonitorSessionError.connectionFailed("still offline"))
        await session.setConnectFailures(2)
        await session.holdFailureEvents()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            networkReconnectDebounce: .zero,
            reconnectBackoff: [.milliseconds(10), .milliseconds(20)],
            reconnectJitter: { $0 },
            reconnectSleeper: { _ in await Task.yield() })

        await coord.start()
        coord.handleNetworkPathUpdate(isSatisfied: true)

        let attempted = await waitUntil { (await session.connectCalls.count) >= 2 }
        XCTAssertTrue(attempted)
        let settled = await waitUntil { !coord.isSetupInProgress }
        XCTAssertTrue(settled)
        // 模拟 CI 上更常见的顺序：会话失败事件晚于 restore 返回。
        await session.releasePendingFailureEvents()

        let retried = await waitUntil { (await session.connectCalls.count) >= 3 }
        XCTAssertTrue(retried, "失败事件晚于 restore 返回时仍应继续退避重连")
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

    // MARK: - 非可重试错误与封顶退避

    func testNonRetryableConnectionFailuresStopAutomaticReconnect() async throws {
        for category in [DiagnosticErrorDetail.Category.authFailed,
                         .serverUnpaired, .identityChanged] {
            let (_, _, defaults, credsStore, session) = try makeSavedSetup()
            let logs = ConnectionCallRecorder()
            let coord = ConnectionCoordinator(
                session: session,
                credentialsStore: credsStore,
                defaults: defaults,
                edidReader: { .unavailable },
                networkMonitorEnabled: false,
                networkReconnectDebounce: .zero,
                reconnectBackoff: [.milliseconds(5)],
                reconnectJitter: { $0 },
                reconnectSleeper: { _ in await Task.yield() })
            coord.onLog = { level, message in logs.append("\(level.rawValue):\(message)") }

            let detail = DiagnosticErrorDetail(
                category: category, stage: .auth, retryable: false)
            let error = MonitorSessionError.connectionFailure("不可重试错误", detail)
            await session.setConnectError(error)

            await coord.start()
            coord.handleNetworkPathUpdate(isSatisfied: true)

            let attempted = await waitUntil { (await session.connectCalls.count) == 1 }
            XCTAssertTrue(attempted, "首次自动重连应被允许尝试：\(category)")
            try await Task.sleep(for: .milliseconds(60))
            let calls = await session.connectCalls
            XCTAssertEqual(calls.count, 1, "不可重试错误必须立即停止自动重连：\(category)")
            XCTAssertFalse(coord.isConnected)
            XCTAssertTrue(logs.values.contains { $0.contains("停止自动重连") || $0.contains("不可重试") },
                          "停止自动重连应留下明确日志：\(logs.values)")
        }
    }

    func testNonRetryableUnexpectedDisconnectStopsAutomaticReconnect() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            reconnectBackoff: [.milliseconds(5)],
            reconnectJitter: { $0 },
            reconnectSleeper: { _ in await Task.yield() })

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)

        let detail = DiagnosticErrorDetail(
            category: .identityChanged, stage: .hello, retryable: false)
        await session.simulateFailure("显示器身份发生变化，请重新配对", detail: detail)
        try await Task.sleep(for: .milliseconds(60))
        let calls = await session.connectCalls
        XCTAssertEqual(calls.count, 1, "身份变化后不得循环重试")
    }

    func testNetworkSatisfiedDuringCancelledInFlightReconnectSchedulesFreshAttempt() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            networkReconnectDebounce: .zero,
            reconnectBackoff: [.milliseconds(1)],
            reconnectJitter: { $0 },
            reconnectSleeper: { _ in await Task.yield() })

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)

        await session.setConnectError(MonitorSessionError.connectionFailed("offline"))
        await session.holdConnectAttempts()
        await session.simulateFailure("网络中断")
        let firstRetryStarted = await waitUntil { (await session.connectCalls.count) == 2 }
        XCTAssertTrue(firstRetryStarted, "自动重连应进入在途连接")

        coord.handleNetworkPathUpdate(isSatisfied: false)
        coord.handleNetworkPathUpdate(isSatisfied: true)
        await session.setConnectError(nil)
        await session.releaseConnectAttempts(failWith: MonitorSessionError.connectionFailed("offline"))

        let recovered = await waitUntil {
            let calls = await session.connectCalls.count
            return coord.isConnected && calls >= 3
        }
        XCTAssertTrue(recovered, "网络恢复后应补排新一轮重连，不得永久卡死")
    }

    func testStaleSetupFailureDoesNotClobberNewWorkflowAfterGenerationChange() async throws {
        let defaults = makeDefaults()
        let credsStore = InMemoryCredentialsStore()
        let session = StubSession()
        let credentials = try makeCredentials(deviceByte: 0x71)
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            provisionHandler: { _, package, _ in .success(package) },
            pairingHandler: { _, _ in .success(credentials) },
            edidReader: { .unavailable },
            networkMonitorEnabled: false)
        await session.holdConnectAttempts()

        let setupA = Task {
            await coord.setupMonitor(MonitorCandidate(
                host: "192.0.2.71", model: "MiTV-MFFU1",
                manufacturer: "Xiaomi", serial: nil))
        }
        let aAwaiting = await waitUntil { (await session.connectCalls.count) == 1 }
        XCTAssertTrue(aAwaiting)

        let setupB = Task {
            await coord.setupMonitor(MonitorCandidate(
                host: "192.0.2.72", model: "MiTV-MFFU1",
                manufacturer: "Xiaomi", serial: nil))
        }
        let bAwaiting = await waitUntil { (await session.connectCalls.count) == 2 }
        XCTAssertTrue(bAwaiting)
        await session.releaseConnectAttempt(2, failWith: nil)
        await setupB.value

        XCTAssertTrue(coord.isConnected)
        XCTAssertEqual(coord.savedMonitor?.host, "192.0.2.72")
        XCTAssertNotNil(try credsStore.load(deviceId: credentials.deviceId))

        let staleDetail = DiagnosticErrorDetail(
            category: .other, stage: .tcpConnect, retryable: false)
        await session.setLastFailureDetail(staleDetail)
        await session.releaseConnectAttempt(
            1, failWith: MonitorSessionError.connectionFailure("A 失败", staleDetail))
        await setupA.value

        XCTAssertTrue(coord.isConnected, "旧 setup 失败不得拆掉新工作流连接")
        XCTAssertEqual(coord.savedMonitor?.host, "192.0.2.72")
        XCTAssertNil(coord.setupError, "旧 setup 失败不得覆盖新工作流错误状态")
        XCTAssertNil(coord.lastFailureDetail, "旧 setup 失败不得覆盖新工作流最近错误")
        XCTAssertNotNil(try credsStore.load(deviceId: credentials.deviceId),
                        "旧 setup 失败不得删除新工作流凭据")
    }

    // MARK: - 唤醒活性与时间线

    func testWakeWhileConnectedWithPingSuccessKeepsSessionAndRecordsTimeline() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_000)
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            now: { fixedNow })

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)
        XCTAssertEqual(coord.lastConnectedAt, fixedNow)

        coord.handleSystemSleep()
        XCTAssertEqual(coord.lastSleepAt, fixedNow)
        await coord.handleSystemWake()
        XCTAssertEqual(coord.lastWakeAt, fixedNow)
        XCTAssertTrue(coord.isConnected)
        let calls = await session.connectCalls
        XCTAssertEqual(calls.count, 1)
        let disconnects = await session.disconnectCount
        XCTAssertEqual(disconnects, 0)
    }

    func testWakeWhileConnectedWithPingFailureDisconnectsAndReconnects() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let events = DiagnosticEventRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            reconnectBackoff: [.milliseconds(1)],
            reconnectJitter: { $0 },
            reconnectSleeper: { _ in await Task.yield() })
        coord.onDiagnosticEvent = { events.append($0) }

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)

        let logs = ConnectionCallRecorder()
        coord.onLog = { level, message in logs.append("\(level.rawValue):\(message)") }
        await session.setPingError(MonitorSessionError.commandFailed("ping timeout"))
        await coord.handleSystemWake()

        let reconnected = await waitUntil {
            let calls = await session.connectCalls.count
            return coord.isConnected && calls >= 2
        }
        XCTAssertTrue(reconnected, "唤醒 ping 失败应拆掉僵死会话并自动重连")
        let disconnects = await session.disconnectCount
        XCTAssertGreaterThanOrEqual(disconnects, 1)
        XCTAssertNotNil(coord.lastDisconnectedAt)
        XCTAssertTrue(events.values.contains { event in
            if case .wakeProbeFailed(let host, _) = event {
                return host == "192.0.2.20"
            }
            return false
        }, "应发出唤醒探测失败事件：\(events.values)")
        let sleepLine = try XCTUnwrap(logs.values.first {
            $0.contains("系统唤醒后 ping 活性验证失败")
        })
        XCTAssertEqual(sleepLine.components(separatedBy: "elapsedMs=").count - 1, 1, sleepLine)
    }

    func testWakeWhileDisconnectedResetsBackoffAndReconnectsImmediately() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let delays = DurationRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            reconnectBackoff: [.seconds(30)],
            reconnectJitter: { $0 },
            reconnectSleeper: { delay in
                delays.append(delay)
                await Task.yield()
            })

        await coord.start()
        XCTAssertFalse(coord.isConnected)
        await coord.handleSystemWake()

        let connected = await waitUntil { coord.isConnected }
        XCTAssertTrue(connected)
        XCTAssertEqual(delays.values.first.map(Self.durationMilliseconds), 0,
                       "唤醒后断开态应立即重连，而不是等待退避延迟")
        XCTAssertNotNil(coord.lastWakeAt)
    }

    func testWakeDuringInFlightReconnectSchedulesImmediateRetryAfterFailure() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let delays = DurationRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            networkReconnectDebounce: .zero,
            reconnectBackoff: [.seconds(30)],
            reconnectJitter: { $0 },
            reconnectSleeper: { delay in
                delays.append(delay)
                await Task.yield()
            })

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)

        await session.holdConnectAttempts()
        await session.simulateFailure("网络中断")
        let firstRetry = await waitUntil { (await session.connectCalls.count) == 2 }
        XCTAssertTrue(firstRetry, "自动重连应进入在途连接")

        await coord.handleSystemWake()
        await session.releaseConnectAttempt(
            2, failWith: MonitorSessionError.connectionFailed("offline"))
        let secondRetry = await waitUntil { (await session.connectCalls.count) == 3 }
        XCTAssertTrue(secondRetry, "在途重连失败后应立即补排新重连")
        XCTAssertEqual(delays.values.count, 2)
        XCTAssertEqual(delays.values.last.map(Self.durationMilliseconds), 0,
                       "唤醒补排不得等待常规退避延迟")

        await session.releaseConnectAttempt(3, failWith: nil)
        let recovered = await waitUntil { coord.isConnected }
        XCTAssertTrue(recovered)
    }

    // MARK: - 关键 try? 修复与诊断事件

    func testUninstallWhenAdbEnabledReadFailsLogsWarningAndUsesConservativePath() async throws {
        let (saved, credentials, defaults, credsStore, session) = try makeSavedSetup()
        let logs = ConnectionCallRecorder()
        let restoreCalls = ConnectionCallRecorder()
        await session.failGetSetting("adb_enabled", error: MonitorSessionError.commandFailed("read failed"))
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
                restoreCalls.append(host)
                return true
            },
            networkMonitorEnabled: false)
        coord.onLog = { level, message in logs.append("\(level.rawValue):\(message)") }

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)
        await coord.uninstallAgent()

        XCTAssertTrue(logs.values.contains { $0.contains("WARN") && $0.contains("adb_enabled") },
                      "读取失败必须记录 WARN：\(logs.values)")
        let setCalls = await session.setSettingCalls.filter { $0.0 == "adb_enabled" }
        XCTAssertEqual(setCalls.map { "\($0.1)@\($0.2)" }, ["1@global"],
                       "状态未知时保守走临时开启 + 补偿恢复路径")
        XCTAssertEqual(restoreCalls.values, [saved.host])
        XCTAssertEqual(coord.agentUninstallState, .succeeded)
        XCTAssertFalse(PendingAdbRestoreStore(defaults: defaults)
            .hasPending(deviceId: credentials.deviceId, host: saved.host))
    }

    func testRestoreFailureLogContainsElapsedMsOnlyOnce() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let detail = DiagnosticErrorDetail(
            category: .connectTimeout, stage: .tcpConnect, elapsedMs: 5002, retryable: true)
        await session.setConnectError(
            MonitorSessionError.connectionFailure("连接显示器超时", detail))
        let logs = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false)
        coord.onLog = { level, message in logs.append("\(level.rawValue):\(message)") }

        await coord.start()
        _ = await coord.restoreSavedMonitor()

        let line = try XCTUnwrap(logs.values.first { $0.contains("重连显示器失败") })
        XCTAssertEqual(line.components(separatedBy: "elapsedMs=").count - 1, 1, line)
        XCTAssertTrue(line.contains("elapsedMs=5002"), line)
    }

    func testUnexpectedDisconnectLogContainsElapsedMsOnlyOnce() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false)
        let logs = ConnectionCallRecorder()
        coord.onLog = { level, message in logs.append("\(level.rawValue):\(message)") }

        await coord.start()
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)
        let detail = DiagnosticErrorDetail(
            category: .identityChanged, stage: .idle, elapsedMs: 4321, retryable: false)
        await session.simulateFailure("显示器身份发生变化，请重新配对", detail: detail)

        let logged = await waitUntil {
            logs.values.contains { $0.contains("会话意外断开") }
        }
        XCTAssertTrue(logged)
        let line = try XCTUnwrap(logs.values.first { $0.contains("会话意外断开") })
        XCTAssertEqual(line.components(separatedBy: "elapsedMs=").count - 1, 1, line)
        XCTAssertTrue(line.contains("elapsedMs=4321"), line)
    }

    func testConnectionFailureAndUnexpectedDisconnectEmitDiagnosticEvents() async throws {
        let (_, _, defaults, credsStore, session) = try makeSavedSetup()
        let events = DiagnosticEventRecorder()
        let coord = ConnectionCoordinator(
            session: session,
            credentialsStore: credsStore,
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false,
            reconnectBackoff: [.milliseconds(1)],
            reconnectJitter: { $0 },
            reconnectSleeper: { _ in await Task.yield() })
        coord.onDiagnosticEvent = { events.append($0) }

        await coord.start()
        let detail = DiagnosticErrorDetail(category: .refused, stage: .tcpConnect, posixCode: 61)
        await session.setConnectError(MonitorSessionError.connectionFailure("显示器拒绝连接", detail))
        await coord.restoreSavedMonitor()
        XCTAssertTrue(events.values.contains { event in
            if case .connectionFailed(let host, _, let seen) = event {
                return host == "192.0.2.20" && seen?.posixCode == 61
            }
            return false
        })

        await session.setConnectError(nil)
        await coord.restoreSavedMonitor()
        XCTAssertTrue(coord.isConnected)
        let lossDetail = DiagnosticErrorDetail(category: .connectionClosed, stage: .idle)
        await session.simulateFailure("连接已断开", detail: lossDetail)
        let emitted = await waitUntil {
            events.values.contains { event in
                if case .unexpectedDisconnect(let host, let seen) = event {
                    return host == "192.0.2.20" && seen?.category == .connectionClosed
                }
                return false
            }
        }
        XCTAssertTrue(emitted, "意外断连应发出诊断事件：\(events.values)")
    }

    // MARK: - 启动日志、损坏配置与 SavedMonitor 兼容

    func testInitialAttachmentIsLoggedAfterOnLogBinding() async throws {
        let coord = ConnectionCoordinator(
            session: StubSession(),
            credentialsStore: InMemoryCredentialsStore(),
            defaults: makeDefaults(),
            edidReader: { self.makeXMI3009Result() },
            networkMonitorEnabled: false)
        let logs = ConnectionCallRecorder()
        coord.onLog = { level, message in logs.append("\(level.rawValue):\(message)") }

        XCTAssertTrue(coord.isMonitorAttachedToMac, "初始化即应读取挂载状态")
        await coord.start()

        XCTAssertTrue(logs.values.contains { $0.contains("INFO") && $0.contains("显示器已挂载到本机") },
                      "onLog 绑定后必须补发启动挂载日志：\(logs.values)")
    }

    func testCorruptSavedMonitorLogsWarning() async {
        let defaults = makeDefaults()
        defaults.set(Data("not-json".utf8), forKey: AppPreferenceKey.savedMonitor)
        let logs = ConnectionCallRecorder()
        let coord = ConnectionCoordinator(
            session: StubSession(),
            credentialsStore: InMemoryCredentialsStore(),
            defaults: defaults,
            edidReader: { .unavailable },
            networkMonitorEnabled: false)
        coord.onLog = { level, message in logs.append("\(level.rawValue):\(message)") }

        XCTAssertNil(coord.savedMonitor)
        await coord.start()
        XCTAssertTrue(logs.values.contains { $0.contains("WARN") && $0.contains("读取已保存显示器配置失败") },
                      "损坏的 SavedMonitor 必须记录 WARN：\(logs.values)")
    }

    func testSavedMonitorDecodesLegacyJSONAndRoundTripsNewOptionalFields() throws {
        let legacyJSON = """
        {
          "host": "192.0.2.20",
          "port": 39876,
          "deviceId": "\(String(repeating: "ab", count: 16))",
          "model": "MiTV-MFFU1",
          "adbSerial": null,
          "packageName": "com.silencelee.agent"
        }
        """
        let decoded = try JSONDecoder().decode(SavedMonitor.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.macAddress)
        XCTAssertNil(decoded.lastConnectedAt)

        var modern = decoded
        modern.macAddress = "aa:bb:cc:dd:ee:ff"
        modern.lastConnectedAt = Date(timeIntervalSince1970: 1_234)
        let roundTrip = try JSONDecoder().decode(SavedMonitor.self, from: JSONEncoder().encode(modern))
        XCTAssertEqual(roundTrip, modern)
        XCTAssertEqual(roundTrip.macAddress, "aa:bb:cc:dd:ee:ff")
        XCTAssertEqual(roundTrip.lastConnectedAt, Date(timeIntervalSince1970: 1_234))
    }

    private static func durationMilliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        return Int(components.seconds * 1_000) + Int(components.attoseconds / 1_000_000_000_000_000)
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
