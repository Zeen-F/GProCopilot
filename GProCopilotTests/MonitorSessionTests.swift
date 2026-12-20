import XCTest
@testable import GProCopilot

final class MonitorSessionTests: XCTestCase {
    private static let credentials = try! AgentCredentials(
        deviceId: String(repeating: "a", count: 32),
        token: String(repeating: "b", count: 64))

    private final class MockAgentClientSession: AgentClientSession {
        var isAuthenticated = false
        var serverCaps: [String: Any]?
        var connectError: Error?
        var commandHandler: ((String, [String: Any]) throws -> AgentCommandResult)?
        var lightTimeout: TimeInterval?
        private(set) var sentCommands: [(String, [String: Any])] = []
        private(set) var closeCount = 0

        var stateEventHandler: ((AgentStateEvent) -> Void)?
        var failureHandler: ((AgentClientError) -> Void)?

        func connect() throws {
            if let connectError { throw connectError }
            isAuthenticated = true
        }

        func close() {
            closeCount += 1
            isAuthenticated = false
        }

        func sendCommand(_ cmd: String, params: [String: Any],
                         timeout: TimeInterval?) throws -> AgentCommandResult {
            sentCommands.append((cmd, params))
            if cmd == "light.set" { lightTimeout = timeout }
            if let commandHandler {
                return try commandHandler(cmd, params)
            }
            return AgentCommandResult(body: [:])
        }

        func setStateEventHandler(_ handler: ((AgentStateEvent) -> Void)?) {
            stateEventHandler = handler
        }

        func setFailureHandler(_ handler: ((AgentClientError) -> Void)?) {
            self.failureHandler = handler
        }
    }

    private final class MockFactory: AgentClientSessionFactory {
        var nextSession: MockAgentClientSession
        init(_ session: MockAgentClientSession) { self.nextSession = session }
        func makeSession(for endpoint: AgentEndpoint,
                         credentials: AgentCredentials) -> AgentClientSession {
            nextSession
        }
    }

    private final class SequencedMockFactory: AgentClientSessionFactory {
        private var sessions: [MockAgentClientSession]
        let created = DispatchSemaphore(value: 0)

        init(_ sessions: [MockAgentClientSession]) {
            self.sessions = sessions
        }

        func makeSession(for endpoint: AgentEndpoint,
                         credentials: AgentCredentials) -> AgentClientSession {
            let session = sessions.removeFirst()
            created.signal()
            return session
        }
    }

    private func makeEndpoint() throws -> AgentEndpoint {
        try AgentEndpoint(host: "192.0.2.20", port: 39876)
    }

    func testVideoSignalInfoParsesHDRTypeAndHonoursCapability() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { cmd, _ in
            guard cmd == "video.info" else { return AgentCommandResult(body: [:]) }
            return AgentCommandResult(body: ["hdrType": 5, "isHDR": true])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
        let info = try await session.videoSignalInfo()
        XCTAssertEqual(info.hdrType, 5)
        XCTAssertTrue(info.isHDR)
        XCTAssertEqual(mock.sentCommands.last?.0, "video.info")

        let legacy = MockAgentClientSession()
        legacy.serverCaps = ["versionCode": 10, "versionName": "1.9"]
        let legacySession = MonitorSession(factory: MockFactory(legacy))
        _ = try await legacySession.connect(to: try makeEndpoint(), credentials: Self.credentials)
        do {
            _ = try await legacySession.videoSignalInfo()
            XCTFail("旧 Agent 未声明 videoSignal 时必须报不支持")
        } catch {
            guard case MonitorSessionError.unsupportedCapability = error else {
                return XCTFail("意外错误 \(error)")
            }
        }
    }

    func testFrontSightRefreshSendsFixedCommandAndHonoursCapability() async throws {
        let mock = MockAgentClientSession()
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
        try await session.frontSightRefresh()
        XCTAssertEqual(mock.sentCommands.last?.0, "frontsight.refresh")
        XCTAssertEqual(mock.sentCommands.last?.1.isEmpty, true, "命令不带任何参数")

        let legacy = MockAgentClientSession()
        legacy.serverCaps = ["versionCode": 12, "versionName": "2.0"]
        let legacySession = MonitorSession(factory: MockFactory(legacy))
        _ = try await legacySession.connect(to: try makeEndpoint(), credentials: Self.credentials)
        do {
            try await legacySession.frontSightRefresh()
            XCTFail("旧 Agent 未声明 frontSightRefresh 时必须报不支持")
        } catch {
            guard case MonitorSessionError.unsupportedCapability = error else {
                return XCTFail("意外错误 \(error)")
            }
        }
        XCTAssertFalse(legacy.sentCommands.contains { $0.0 == "frontsight.refresh" },
                       "旧 Agent 不得收到未知命令")
        XCTAssertTrue(MonitorCapabilities.parse(from: ["frontSightRefresh": 1]).frontSightRefresh)
        XCTAssertFalse(MonitorCapabilities.parse(from: ["versionCode": 12]).frontSightRefresh)
    }

    func testGetSettingSendsSettingGetWithNamespaceAndParsesValue() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { cmd, _ in
            cmd == "setting.get"
                ? AgentCommandResult(body: ["key": "adb_enabled", "value": "1"])
                : AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        let value = try await session.getSetting("adb_enabled", namespace: "global")

        XCTAssertEqual(value, "1")
        let params = try XCTUnwrap(mock.sentCommands.last { $0.0 == "setting.get" }?.1)
        XCTAssertEqual(params["key"] as? String, "adb_enabled")
        XCTAssertEqual(params["ns"] as? String, "global")
    }

    func testLightCommandEncodesOptionalParametersAndColdStartTimeout() async throws {
        let mock = MockAgentClientSession()
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
        try await session.setColorfulLed(mode: "lighting", illumination: 9, colorTemp: 1, colorValue: nil)
        let lighting = try XCTUnwrap(mock.sentCommands.last { $0.0 == "light.set" }?.1)
        XCTAssertEqual(lighting["mode"] as? String, "lighting")
        XCTAssertEqual(lighting["illumination"] as? Int, 9)
        XCTAssertEqual(lighting["colorTemp"] as? Int, 1)
        XCTAssertNil(lighting["colorValue"])
        XCTAssertEqual(mock.lightTimeout, 12)
        try await session.setColorfulLed(mode: "solid", illumination: nil, colorTemp: nil, colorValue: 3)
        let solid = try XCTUnwrap(mock.sentCommands.last { $0.0 == "light.set" }?.1)
        XCTAssertEqual(solid["colorValue"] as? Int, 3)
        XCTAssertNil(solid["illumination"])
        XCTAssertNil(solid["colorTemp"])
    }

    func testJniSetRejectsNonZeroUnderlyingResultCode() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { cmd, _ in
            cmd == "jni.set"
                ? AgentCommandResult(body: ["raw": "-1", "transact": true])
                : AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
        do {
            try await session.jniSet("g_fusion_picture__hdmi_edid_version", value: 5, upd: 3)
            XCTFail("底层返回 -1 时必须失败")
        } catch let error as MonitorSessionError {
            guard case .commandFailed(let message) = error else {
                return XCTFail("意外的错误类型 \(error)")
            }
            XCTAssertTrue(message.contains("-1"), message)
        }
    }

    func testJniSetRejectsNumericUnderlyingResultCode() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { cmd, _ in
            cmd == "jni.set"
                ? AgentCommandResult(body: ["raw": NSNumber(value: -3), "transact": true])
                : AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
        do {
            try await session.jniSet("g_video__freesync_switch", value: 3, upd: 3)
            XCTFail("数字型非 0 raw 也必须失败")
        } catch let error as MonitorSessionError {
            guard case .commandFailed(let message) = error else {
                return XCTFail("意外的错误类型 \(error)")
            }
            XCTAssertTrue(message.contains("-3"), message)
        }
    }

    func testJniSetAcceptsZeroAndMissingResultCode() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { _, params in
            // raw=0 与缺省 raw 都视为成功。
            AgentCommandResult(body: params["value"] as? Int == 2 ? ["raw": "0"] : [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
        try await session.jniSet("g_video__clr_temp", value: 2, upd: 3)
        try await session.jniSet("g_video__clr_temp", value: 3, upd: 3)
    }

    func testLightTransactFalseThrowsDeviceNote() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { cmd, _ in
            AgentCommandResult(body: cmd == "light.set" ? ["transact": false, "note": "HIDL unavailable"] : [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
        do {
            try await session.setColorfulLed(mode: "off", illumination: nil, colorTemp: nil, colorValue: nil)
            XCTFail("transact:false must fail")
        } catch let error as MonitorSessionError {
            XCTAssertEqual(error, .commandFailed("HIDL unavailable"))
        }
    }

    func testLightCapabilityDefaultsToSupportedAndParsesExplicitFlags() {
        XCTAssertTrue(MonitorCapabilities.parse(from: nil).colorfulLed)
        XCTAssertEqual(MonitorCapabilities.parse(from: nil).versionCode, 0,
                       "缺失 caps 不得伪装成有效旧版本")
        XCTAssertEqual(MonitorCapabilities.parse(from: [:]).versionCode, 0)
        XCTAssertTrue(MonitorCapabilities.parse(from: [:]).colorfulLed)
        XCTAssertTrue(MonitorCapabilities.parse(from: ["colorfulLed": 1]).colorfulLed)
        XCTAssertTrue(MonitorCapabilities.parse(from: ["colorfulLed": true]).colorfulLed)
        XCTAssertFalse(MonitorCapabilities.parse(from: ["colorfulLed": 0]).colorfulLed)
        XCTAssertFalse(MonitorCapabilities.parse(from: ["colorfulLed": false]).colorfulLed)
        XCTAssertFalse(MonitorCapabilities.parse(from: ["colorfulLed": "yes"]).colorfulLed)
    }

    func testLightCapabilityDisabledRejectsWithoutSending() async throws {
        let mock = MockAgentClientSession()
        mock.serverCaps = ["colorfulLed": 0]
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
        do {
            try await session.setColorfulLed(mode: "off", illumination: nil, colorTemp: nil, colorValue: nil)
            XCTFail("unsupported capability must fail")
        } catch let error as MonitorSessionError {
            XCTAssertEqual(error, .unsupportedCapability("light.set"))
        }
        XCTAssertFalse(mock.sentCommands.contains { $0.0 == "light.set" })
    }

    func testConnectParsesCapabilitiesAndUpdatesState() async throws {
        let mock = MockAgentClientSession()
        mock.serverCaps = [
            "versionCode": 7,
            "versionName": "1.7.0",
            "jniExec": 1,
            "jniWrite": 1,
            "pqRefresh": 1,
            "backlightRamp": 1,
            "sourceSwitch": 0,
            "stateEvents": 1,
        ]
        let session = MonitorSession(factory: MockFactory(mock))
        let endpoint = try makeEndpoint()

        let caps = try await session.connect(to: endpoint, credentials: Self.credentials)
        XCTAssertEqual(caps.versionCode, 7)
        XCTAssertEqual(caps.versionName, "1.7.0")
        XCTAssertTrue(caps.jniRead)
        XCTAssertTrue(caps.jniWrite)
        XCTAssertTrue(caps.backlightRamp)
        XCTAssertFalse(caps.sourceSwitch)

        let state = await session.state
        XCTAssertEqual(state, .connected(endpoint, caps))

        // 不支持的能力会直接抛出 unsupportedCapability
        do {
            try await session.switchSource(23)
            XCTFail("应拒绝不支持的 sourceSwitch")
        } catch let error as MonitorSessionError {
            XCTAssertEqual(error, .unsupportedCapability("source.switch"))
        }

        await session.disconnect()
        let disconnectedState = await session.state
        XCTAssertEqual(disconnectedState, .disconnected)
    }

    func testTypedCommandsEncodeParamsAndDecodeResponses() async throws {
        let mock = MockAgentClientSession()
        mock.serverCaps = nil // 默认全能力
        mock.commandHandler = { cmd, _ in
            switch cmd {
            case "state", "volume.set", "volume.mute":
                return AgentCommandResult(body: [
                    "volume": 42, "muted": false, "backlight": 80,
                ])
            case "backlight.set":
                return AgentCommandResult(body: ["backlight": 65])
            case "setting.getBatch":
                return AgentCommandResult(body: [
                    "values": ["picture_mode": "14", "picture_backlight": 65],
                ])
            case "jni.batchGet":
                return AgentCommandResult(body: ["values": ["g_video__clr_temp": "2"]])
            default:
                return AgentCommandResult(body: [:])
            }
        }

        let session = MonitorSession(factory: MockFactory(mock))
        let endpoint = try makeEndpoint()
        _ = try await session.connect(to: endpoint, credentials: Self.credentials)

        let st = try await session.fetchState()
        XCTAssertEqual(st, MonitorDeviceState(volume: 42, muted: false, backlight: 80))

        let vol = try await session.setVolume(42, unmute: true)
        XCTAssertEqual(vol.volume, 42)
        XCTAssertEqual(vol.muted, false)

        let bl = try await session.setBacklight(65)
        XCTAssertEqual(bl, 65)

        let settings = try await session.getSettings(["picture_mode", "picture_backlight"])
        XCTAssertEqual(settings["picture_mode"], "14")
        XCTAssertEqual(settings["picture_backlight"], "65")

        let jni = try await session.jniBatchGet(["g_video__clr_temp"])
        XCTAssertEqual(jni["g_video__clr_temp"], "2")

        try await session.jniSet("g_video__clr_temp", value: 2, upd: 3)
        try await session.refreshPq()
        XCTAssertTrue(mock.sentCommands.contains { $0.0 == "jni.set" })
        XCTAssertTrue(mock.sentCommands.contains { $0.0 == "pq.refresh" })
    }

    func testCommandsFailWhenNotConnected() async {
        let mock = MockAgentClientSession()
        let session = MonitorSession(factory: MockFactory(mock))

        do {
            _ = try await session.fetchState()
            XCTFail("未连接时应抛出 notConnected")
        } catch let error as MonitorSessionError {
            XCTAssertEqual(error, .notConnected)
        } catch {
            XCTFail("意外错误: \(error)")
        }
    }

    func testDeviceEventBroadcastsToSubscribers() async throws {
        let mock = MockAgentClientSession()
        let session = MonitorSession(factory: MockFactory(mock))
        let stream = await session.subscribe()
        let endpoint = try makeEndpoint()

        _ = try await session.connect(to: endpoint, credentials: Self.credentials)

        let expectation = expectation(description: "收到设备状态推送")
        let task = Task {
            for await event in stream {
                if case .deviceState(let st, let source) = event,
                   st.volume == 55, source == "device" {
                    expectation.fulfill()
                    break
                }
            }
        }

        mock.stateEventHandler?(AgentStateEvent(
            seq: 1, ts: 1000, source: "device",
            volume: 55, muted: false, backlight: 70))

        await fulfillment(of: [expectation], timeout: 2.0)
        task.cancel()
    }

    func testClientRejectionPropagatesAsCommandFailure() async throws {
        let mock = MockAgentClientSession()
        mock.serverCaps = nil
        mock.commandHandler = { cmd, _ in
            if cmd == "jni.set" {
                throw AgentClientError.requestRejected("jni rejected")
            }
            return AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        do {
            try await session.jniSet("g_video__vid_local_dimming", value: 2, upd: 3)
            XCTFail("客户端抛 requestRejected 时应转成 commandFailed")
        } catch let error as MonitorSessionError {
            XCTAssertEqual(error, .commandFailed("jni rejected"))
        }
    }

    func testDisconnectClosesSessionWithoutWaitingForBlockedCommand() async throws {
        let mock = MockAgentClientSession()
        mock.serverCaps = nil
        let commandStarted = DispatchSemaphore(value: 0)
        let releaseCommand = DispatchSemaphore(value: 0)
        mock.commandHandler = { cmd, _ in
            if cmd == "state" {
                commandStarted.signal()
                _ = releaseCommand.wait(timeout: .now() + 5.0)
                return AgentCommandResult(body: ["volume": 10])
            }
            return AgentCommandResult(body: [:])
        }

        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        let inFlight = Task { try await session.fetchState() }
        XCTAssertEqual(commandStarted.wait(timeout: .now() + 2.0), .success)

        // disconnect 应立即关闭底层 session，而不是排在被阻塞的 sendCommand 后面
        await session.disconnect()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mock.closeCount, 1, "disconnect 应立即触发底层 close() 以打断阻塞 IO")

        // 放行旧命令后，旧命令的成功返回必须被代次检查拒绝
        releaseCommand.signal()
        do {
            _ = try await inFlight.value
            XCTFail("会话已断开后，滞后返回的旧命令结果不应被当作成功")
        } catch let error as MonitorSessionError {
            XCTAssertEqual(error, .notConnected)
        }
    }

    func testTransactFalseIsTreatedAsFailure() async throws {
        let mock = MockAgentClientSession()
        mock.serverCaps = nil
        mock.commandHandler = { cmd, _ in
            if cmd == "jni.set" {
                return AgentCommandResult(body: [
                    "transact": false,
                    "note": "JNI timeout waiting for result",
                ])
            }
            return AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        do {
            try await session.jniSet("g_video__vid_od_response_time", value: 2, upd: 3)
            XCTFail("transact:false 应视为命令失败")
        } catch let error as MonitorSessionError {
            XCTAssertEqual(error, .commandFailed("JNI timeout waiting for result"))
        }
    }

    func testClientTimeoutErrorProducesReadableMessage() async throws {
        let mock = MockAgentClientSession()
        mock.serverCaps = nil
        mock.commandHandler = { cmd, _ in
            if cmd == "jni.set" {
                throw AgentClientError.requestTimeout
            }
            return AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        do {
            try await session.jniSet("g_video__vid_od_response_time", value: 2, upd: 3)
            XCTFail("超时应抛出错误")
        } catch let error as MonitorSessionError {
            XCTAssertFalse(error.localizedDescription.contains("AgentClientError"),
                           "错误信息应对用户可读：\(error.localizedDescription)")
        }
    }

    // MARK: - 声音 / USB-C / 桌面态

    func testSoundEffectCommandsEncodeAndParse() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { cmd, params in
            if cmd == "soundEffectGet" {
                return AgentCommandResult(body: [
                    "activeModeId": 4, "dapSurround": 0, "dapDialogueEnhance": 5,
                    "dapBassEnhance": 0, "eqLevels": [-5, -3, 2, 2, -2],
                    "outputDevice": 8,
                ])
            }
            if cmd == "soundEffectSet" {
                return AgentCommandResult(body: [
                    "activeModeId": 100,
                    "dapSurround": params["dapSurround"] ?? 0,
                    "dapDialogueEnhance": 0,
                    "dapBassEnhance": 0,
                    "eqLevels": [0, 0, 0, 0, 0],
                    "outputDevice": 0,
                ])
            }
            return AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        let state = try await session.soundEffectGet()
        XCTAssertEqual(state.activeModeId, 4)
        XCTAssertEqual(state.eqLevels, [-5, -3, 2, 2, -2])
        XCTAssertEqual(state.outputDevice, 8)

        let updated = try await session.soundEffectSet(["dapSurround": 7])
        XCTAssertEqual(updated.activeModeId, 100)
        let sent = try XCTUnwrap(mock.sentCommands.last { $0.0 == "soundEffectSet" }?.1)
        XCTAssertEqual(sent["dapSurround"] as? Int, 7)
    }

    func testLegacyAgentWithoutSoundCapabilityIsRejected() async throws {
        let mock = MockAgentClientSession()
        mock.serverCaps = ["versionCode": 8, "versionName": "1.6"]
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        do {
            _ = try await session.soundEffectGet()
            XCTFail("旧版 Agent 不应声明声音能力")
        } catch let error as MonitorSessionError {
            guard case .unsupportedCapability = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testSystemSettingsNamespaceAndUsbCEncoding() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { cmd, _ in
            if cmd == "setting.getBatch" {
                return AgentCommandResult(body: [
                    "values": ["current_usb_c_type": "4",
                               "current_usb_power_supply": "6"],
                ])
            }
            return AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        let values = try await session.getSettings(
            ["current_usb_c_type", "current_usb_power_supply"], namespace: "system")
        XCTAssertEqual(values["current_usb_c_type"], "4")
        let read = try XCTUnwrap(mock.sentCommands.last { $0.0 == "setting.getBatch" }?.1)
        XCTAssertEqual(read["ns"] as? String, "system")

        try await session.usbCSet(usbCType: 4, usbPowerSupply: nil)
        let sent = try XCTUnwrap(mock.sentCommands.last { $0.0 == "usbCSet" }?.1)
        XCTAssertEqual(sent["usbCType"] as? Int, 4)
        XCTAssertNil(sent["usbPowerSupply"])
    }

    func testFetchStateRequestsDesktopDetection() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { cmd, _ in
            AgentCommandResult(body: cmd == "state"
                ? ["volume": 25, "muted": false, "desktopActive": true]
                : [:])
        }
        let session = MonitorSession(factory: MockFactory(mock))
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        let state = try await session.fetchState(includeDesktop: true)
        XCTAssertEqual(state.desktopActive, true)
        let sent = try XCTUnwrap(mock.sentCommands.last { $0.0 == "state" }?.1)
        XCTAssertEqual(sent["desktop"] as? Bool, true)
    }

    // MARK: - 连续超时断链判定

    func testStaleSessionTimeoutDoesNotPoisonNewSession() async throws {
        let oldMock = MockAgentClientSession()
        let newMock = MockAgentClientSession()
        let oldStarted = DispatchSemaphore(value: 0)
        let releaseOld = DispatchSemaphore(value: 0)
        oldMock.commandHandler = { cmd, _ in
            if cmd == "state" {
                oldStarted.signal()
                _ = releaseOld.wait(timeout: .now() + 5.0)
                throw AgentClientError.requestTimeout
            }
            return AgentCommandResult(body: [:])
        }
        newMock.commandHandler = { _, _ in throw AgentClientError.requestTimeout }

        let factory = SequencedMockFactory([oldMock, newMock])
        let session = MonitorSession(factory: factory,
                                     onLog: { _, _ in },
                                     consecutiveTimeoutThreshold: 2)
        let endpoint = try makeEndpoint()
        _ = try await session.connect(to: endpoint, credentials: Self.credentials)
        XCTAssertEqual(factory.created.wait(timeout: .now() + 2), .success)

        let oldTask = Task { try await session.fetchState() }
        XCTAssertEqual(oldStarted.wait(timeout: .now() + 2), .success)

        await session.disconnect()
        let reconnectTask = Task {
            try await session.connect(to: endpoint, credentials: Self.credentials)
        }
        XCTAssertEqual(factory.created.wait(timeout: .now() + 2), .success)

        releaseOld.signal()
        do {
            _ = try await oldTask.value
            XCTFail("旧会话请求应因超时失败")
        } catch {}
        _ = try await reconnectTask.value

        let connected = await session.state
        XCTAssertTrue(connected.isConnected, "旧会话超时不得拆掉新会话")
        XCTAssertEqual(newMock.closeCount, 0)

        do {
            _ = try await session.fetchState()
            XCTFail("新会话请求应因超时失败")
        } catch {}
        let stateAfterNewTimeout = await session.state
        XCTAssertTrue(stateAfterNewTimeout.isConnected, "旧会话超时不得污染新会话连续超时计数")
        XCTAssertEqual(newMock.closeCount, 0)
    }

    func testSingleRequestTimeoutDoesNotFailSession() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { _, _ in throw AgentClientError.requestTimeout }
        let session = MonitorSession(factory: MockFactory(mock),
                                     onLog: { _, _ in },
                                     consecutiveTimeoutThreshold: 3)
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        do {
            _ = try await session.fetchState()
            XCTFail("应抛出超时错误")
        } catch is MonitorSessionError {}

        let state = await session.state
        XCTAssertTrue(state.isConnected, "单次慢命令不应触发断链")
        XCTAssertEqual(mock.closeCount, 0)
    }

    func testConsecutiveTimeoutsResetAfterSuccessfulResponse() async throws {
        let mock = MockAgentClientSession()
        let counter = SessionTestCounter()
        mock.commandHandler = { _, _ in
            let index = counter.next()
            // 1 超时 → 2 成功清零 → 3、4 超时（计数到 2）→ 5 成功清零 → 6 超时仍不断链。
            if index == 1 || index == 3 || index == 4 || index == 6 {
                throw AgentClientError.requestTimeout
            }
            return AgentCommandResult(body: [:])
        }
        let session = MonitorSession(factory: MockFactory(mock),
                                     onLog: { _, _ in },
                                     consecutiveTimeoutThreshold: 3)
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        for _ in 0..<6 {
            _ = try? await session.fetchState()
        }
        let state = await session.state
        XCTAssertTrue(state.isConnected, "中间成功响应必须清零连续超时计数")
        XCTAssertEqual(mock.closeCount, 0)
    }

    func testConsecutiveTimeoutsReachThresholdAndFailSession() async throws {
        let mock = MockAgentClientSession()
        mock.commandHandler = { _, _ in throw AgentClientError.requestTimeout }
        let logs = SessionLogRecorder()
        let session = MonitorSession(factory: MockFactory(mock),
                                     onLog: { level, message in logs.append("\(level.rawValue):\(message)") },
                                     consecutiveTimeoutThreshold: 3)
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        for _ in 0..<2 {
            _ = try? await session.fetchState()
            let state = await session.state
            XCTAssertTrue(state.isConnected, "未达到阈值不得断链")
        }
        _ = try? await session.fetchState()

        let state = await session.state
        XCTAssertFalse(state.isConnected, "连续 3 次请求超时应判定链路僵死")
        if case .failed(let message) = state {
            XCTAssertTrue(message.contains("超时") || message.contains("僵死") || message.contains("失效"),
                          "失败状态应说明超时原因：\(message)")
        } else {
            XCTFail("状态应为 failed：\(state)")
        }
        let closed = await waitFor { mock.closeCount >= 1 }
        XCTAssertTrue(closed, "应主动关闭底层连接")
        let detail = await session.lastFailureDetail()
        XCTAssertEqual(detail?.category, .requestTimeout)
        XCTAssertEqual(detail?.command, "state")
        XCTAssertTrue(logs.values.contains { $0.contains("state") && $0.contains("3/3") },
                      "日志应包含命令名与连续次数：\(logs.values)")
    }

    func testConnectFailureCarriesDiagnosticDetail() async throws {
        let detail = DiagnosticErrorDetail(
            category: .noRoute, stage: .tcpConnect, posixCode: 65, retryable: true)
        let mock = MockAgentClientSession()
        mock.connectError = AgentClientError.connectTimedOut(detail)
        let session = MonitorSession(factory: MockFactory(mock), onLog: { _, _ in })

        do {
            _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
            XCTFail("应抛出连接失败")
        } catch let error as MonitorSessionError {
            XCTAssertEqual(error.diagnosticDetail?.category, .noRoute)
            XCTAssertEqual(error.diagnosticDetail?.posixCode, 65)
            XCTAssertEqual(error.localizedDescription, "连接显示器超时")
        } catch {
            XCTFail("意外错误：\(error)")
        }
        let last = await session.lastFailureDetail()
        XCTAssertEqual(last?.category, .noRoute)
        XCTAssertEqual(last?.posixCode, 65)
    }

    func testConnectFailureLogContainsElapsedMsOnlyOnce() async throws {
        let detail = DiagnosticErrorDetail(
            category: .connectTimeout, stage: .tcpConnect, elapsedMs: 5002, retryable: true)
        let mock = MockAgentClientSession()
        mock.connectError = AgentClientError.connectTimedOut(detail)
        let logs = SessionLogRecorder()
        let session = MonitorSession(factory: MockFactory(mock),
                                     onLog: { level, message in
                                         logs.append("\(level.rawValue):\(message)")
                                     })

        do {
            _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
            XCTFail("应抛出连接失败")
        } catch is MonitorSessionError {}

        let line = try XCTUnwrap(logs.values.first { $0.contains("连接失败") })
        XCTAssertEqual(line.components(separatedBy: "elapsedMs=").count - 1, 1, line)
        XCTAssertTrue(line.contains("elapsedMs=5002"), line)
    }

    func testSessionFailureLogsElapsedMsOnceWithOrWithoutDetailElapsed() async throws {
        for detail in [
            DiagnosticErrorDetail(category: .connectionClosed, stage: .idle,
                                  elapsedMs: 4321, retryable: true),
            DiagnosticErrorDetail(category: .connectionClosed, stage: .idle, retryable: true),
        ] {
            let mock = MockAgentClientSession()
            let logs = SessionLogRecorder()
            let session = MonitorSession(factory: MockFactory(mock),
                                         onLog: { level, message in
                                             logs.append("\(level.rawValue):\(message)")
                                         })
            _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)
            mock.failureHandler?(AgentClientError.transportFailure(detail))
            let logged = await waitFor {
                logs.values.contains { $0.contains("会话意外断开") }
            }
            XCTAssertTrue(logged)
            let line = try XCTUnwrap(logs.values.first { $0.contains("会话意外断开") })
            XCTAssertEqual(line.components(separatedBy: "elapsedMs=").count - 1, 1, line)
        }
    }

    func testFatalCommandLogContainsElapsedMsOnlyOnce() async throws {
        let detail = DiagnosticErrorDetail(
            category: .connectionClosed, stage: .idle, elapsedMs: 321, retryable: true)
        let mock = MockAgentClientSession()
        mock.commandHandler = { _, _ in
            throw AgentClientError.transportFailure(detail)
        }
        let logs = SessionLogRecorder()
        let session = MonitorSession(factory: MockFactory(mock),
                                     onLog: { level, message in
                                         logs.append("\(level.rawValue):\(message)")
                                     })
        _ = try await session.connect(to: try makeEndpoint(), credentials: Self.credentials)

        _ = try? await session.fetchState()

        let line = try XCTUnwrap(logs.values.first { $0.contains("触发断链") })
        XCTAssertEqual(line.components(separatedBy: "elapsedMs=").count - 1, 1, line)
        XCTAssertTrue(line.contains("elapsedMs=321"), line)
    }

    private func waitFor(_ condition: @escaping () -> Bool,
                         timeout: TimeInterval = 1) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}

private final class SessionTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

private final class SessionLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ entry: String) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }
    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}
