import XCTest
@testable import GProCopilot

final class ControlPipelineTests: XCTestCase {
    /// 模拟未声明 frontSightRefresh 的旧 Agent。
    private func legacyCapabilities() -> MonitorCapabilities {
        var caps = MonitorCapabilities.full
        caps.frontSightRefresh = false
        return caps
    }

    private struct LightCall: Equatable {
        let mode: String
        let illumination: Int?
        let colorTemp: Int?
        let colorValue: Int?
    }

    private actor FakeSession: MonitorSessionProtocol {
        var state: MonitorSessionState = .disconnected
        var settingsResponse: [String: String] = [:]
        var jniResponse: [String: String] = [:]
        var applyJniWrites = true
        func setApplyJniWrites(_ value: Bool) { applyJniWrites = value }
        var deviceStateResponse = MonitorDeviceState(volume: 40, muted: false, backlight: 60)
        func setDeviceStateResponse(_ value: MonitorDeviceState) { deviceStateResponse = value }
        var muteResponse: MonitorDeviceState?
        func setMuteResponse(_ value: MonitorDeviceState?) { muteResponse = value }
        var fetchStateCalls = 0
        var failNextWrite = false
        var jniSetCalls: [(String, Int, Int)] = []
        var colorGainsCalls: [(Int, Int, Int)] = []
        var settingSetCalls: [(String, String)] = []
        var volumeSetCalls: [(Int, Bool)] = []
        var backlightSetCalls: [Int] = []
        var rampCalls: [(Int, Int)] = []
        var lightCalls: [LightCall] = []
        var lightOperations: [String] = []
        var pauseLightWrites = false
        var lightStartedCount = 0
        var lightWaiters: [CheckedContinuation<Void, Error>] = []
        var lightObservers: [(Int, CheckedContinuation<Void, Never>)] = []
        var pauseSettingsReads = false
        var settingsReadWaiters: [CheckedContinuation<Void, Never>] = []
        var settingsReadObserver: CheckedContinuation<Void, Never>?
        var pauseVolumeWrites = false
        var volumeWriteWaiters: [CheckedContinuation<Void, Error>] = []
        var volumeWriteObserver: CheckedContinuation<Void, Never>?
        private(set) var activeVolumeWrites = 0
        private(set) var maxActiveVolumeWrites = 0

        func pauseVolumeWrite() { pauseVolumeWrites = true }
        func waitForVolumeWrite() async {
            if !volumeWriteWaiters.isEmpty { return }
            await withCheckedContinuation { volumeWriteObserver = $0 }
        }
        func completeVolumeWrite(fail: Bool) {
            let waiter = volumeWriteWaiters.removeFirst()
            if fail { waiter.resume(throwing: MonitorSessionError.notConnected) }
            else { waiter.resume() }
        }

        func setPauseLightWrites(_ value: Bool) { pauseLightWrites = value }
        func waitForLightStarts(_ count: Int) async {
            if lightStartedCount >= count { return }
            await withCheckedContinuation { lightObservers.append((count, $0)) }
        }
        func completeLightWrite(fail: Bool) {
            let waiter = lightWaiters.removeFirst()
            if fail { waiter.resume(throwing: MonitorSessionError.commandFailed("light failed")) }
            else { waiter.resume() }
        }
        func setPauseSettingsReads() { pauseSettingsReads = true }
        func waitForSettingsRead() async {
            if !settingsReadWaiters.isEmpty { return }
            await withCheckedContinuation { settingsReadObserver = $0 }
        }
        func completeSettingsRead() { settingsReadWaiters.removeFirst().resume() }
        var readDelayNs: UInt64 = 0

        private var continuations: [UUID: AsyncStream<MonitorSessionEvent>.Continuation] = [:]

        func setConnected(_ caps: MonitorCapabilities = .full) {
            let ep = try! AgentEndpoint(host: "192.0.2.20", port: 39876)
            state = .connected(ep, caps)
            for c in continuations.values { c.yield(.stateChanged(state)) }
        }

        func setDisconnected() {
            state = .disconnected
            for c in continuations.values { c.yield(.stateChanged(state)) }
        }

        func emitDeviceState(_ st: MonitorDeviceState, source: String = "device") {
            for c in continuations.values { c.yield(.deviceState(st, source: source)) }
        }

        func setFailNextWrite(_ fail: Bool) { failNextWrite = fail }
        func setReadDelay(_ ns: UInt64) { readDelayNs = ns }
        func setSettingsResponse(_ map: [String: String]) { settingsResponse = map }
        func setJniResponse(_ map: [String: String]) { jniResponse = map }

        func subscribe() async -> AsyncStream<MonitorSessionEvent> {
            let id = UUID()
            let current = state
            return AsyncStream { continuation in
                continuations[id] = continuation
                continuation.yield(.stateChanged(current))
                continuation.onTermination = { _ in
                    Task { await self.removeSub(id) }
                }
            }
        }

        private func removeSub(_ id: UUID) { continuations.removeValue(forKey: id) }

        func connect(to endpoint: AgentEndpoint, credentials: AgentCredentials) async throws -> MonitorCapabilities {
            setConnected(.full)
            return .full
        }

        func disconnect() async { setDisconnected() }
        func ping() async throws -> TimeInterval { 0.005 }

        func fetchState() async throws -> MonitorDeviceState {
            fetchStateCalls += 1
            let captured = deviceStateResponse
            if readDelayNs > 0 { try? await Task.sleep(nanoseconds: readDelayNs) }
            return captured
        }

        func setVolume(_ value: Int, unmute: Bool) async throws -> MonitorDeviceState {
            activeVolumeWrites += 1
            maxActiveVolumeWrites = max(maxActiveVolumeWrites, activeVolumeWrites)
            defer { activeVolumeWrites -= 1 }
            if pauseVolumeWrites {
                try await withCheckedThrowingContinuation { continuation in
                    volumeWriteWaiters.append(continuation)
                    volumeWriteObserver?.resume()
                    volumeWriteObserver = nil
                }
            }
            if failNextWrite {
                failNextWrite = false
                throw MonitorSessionError.commandFailed("volume failed")
            }
            volumeSetCalls.append((value, unmute))
            return MonitorDeviceState(volume: value, muted: false, backlight: nil)
        }

        func setMuted(_ muted: Bool) async throws -> MonitorDeviceState {
            if failNextWrite {
                failNextWrite = false
                throw MonitorSessionError.commandFailed("mute failed")
            }
            if let muteResponse { return muteResponse }
            return MonitorDeviceState(volume: nil, muted: muted, backlight: nil)
        }

        func setBacklight(_ value: Int) async throws -> Int {
            if failNextWrite {
                failNextWrite = false
                throw MonitorSessionError.commandFailed("backlight failed")
            }
            backlightSetCalls.append(value)
            return value
        }

        func rampBacklight(to value: Int, durationMs: Int) async throws {
            if failNextWrite {
                failNextWrite = false
                throw MonitorSessionError.commandFailed("ramp failed")
            }
            rampCalls.append((value, durationMs))
        }

        var pausedJniKeys: [String]?
        var jniReadStarted: XCTestExpectation?
        var jniReadWaiter: CheckedContinuation<Void, Never>?
        var signalReadStarted: XCTestExpectation?
        var signalReadWaiter: CheckedContinuation<Void, Never>?
        var signalReadSkipCount = 0
        var pausedJniWriteKey: String?
        var jniWriteStarted: XCTestExpectation?
        var jniWriteWaiter: CheckedContinuation<Void, Never>?

        func pauseNextJniWriteAck(_ key: String, started: XCTestExpectation) {
            pausedJniWriteKey = key
            jniWriteStarted = started
        }
        func releaseJniWriteAck() {
            pausedJniWriteKey = nil
            let waiter = jniWriteWaiter
            jniWriteWaiter = nil
            waiter?.resume()
        }

        func pauseNextJniRead(_ keys: [String], started: XCTestExpectation) {
            pausedJniKeys = keys
            jniReadStarted = started
        }
        func releaseJniRead() {
            pausedJniKeys = nil
            let waiter = jniReadWaiter
            jniReadWaiter = nil
            waiter?.resume()
        }
        func pauseNextSignalRead(started: XCTestExpectation, skipping: Int = 0) {
            signalReadSkipCount = skipping
            signalReadStarted = started
        }
        func releaseSignalRead() {
            signalReadStarted = nil
            let waiter = signalReadWaiter
            signalReadWaiter = nil
            waiter?.resume()
        }

        var settingsReadKeys: [[String]] = []
        var videoSignalResponse: VideoSignalInfo?
        var videoSignalCalls = 0
        func setVideoSignal(_ value: VideoSignalInfo?) { videoSignalResponse = value }
        func videoSignalInfo() async throws -> VideoSignalInfo {
            videoSignalCalls += 1
            if signalReadSkipCount > 0 {
                signalReadSkipCount -= 1
            } else if let started = signalReadStarted {
                signalReadStarted = nil
                await withCheckedContinuation { continuation in
                    signalReadWaiter = continuation
                    started.fulfill()
                }
            }
            guard let videoSignalResponse else {
                throw MonitorSessionError.unsupportedCapability("video.info")
            }
            return videoSignalResponse
        }
        var frontSightRefreshCalls = 0
        var failFrontSightRefresh = false
        func setFailFrontSightRefresh(_ value: Bool) { failFrontSightRefresh = value }
        func frontSightRefresh() async throws {
            frontSightRefreshCalls += 1
            if failFrontSightRefresh {
                throw MonitorSessionError.commandFailed("frontsight refresh failed")
            }
        }
        func getSettings(_ keys: [String]) async throws -> [String: String] {
            settingsReadKeys.append(keys)
            let captured = settingsResponse
            if pauseSettingsReads {
                await withCheckedContinuation { continuation in
                    settingsReadWaiters.append(continuation)
                    settingsReadObserver?.resume()
                    settingsReadObserver = nil
                }
                return captured
            }
            if readDelayNs > 0 { try? await Task.sleep(nanoseconds: readDelayNs) }
            return settingsResponse
        }

        func setSetting(_ key: String, value: String) async throws {
            if failNextWrite {
                failNextWrite = false
                throw MonitorSessionError.commandFailed("setting failed")
            }
            settingSetCalls.append((key, value))
            if settingsResponse[key] != nil { settingsResponse[key] = value }
            if key.hasPrefix("atmosphere_light_") { lightOperations.append("\(key)=\(value)") }
        }

        func jniBatchGet(_ keys: [String]) async throws -> [String: String] {
            let captured = jniResponse
            if pausedJniKeys == keys {
                pausedJniKeys = nil
                await withCheckedContinuation { continuation in
                    jniReadWaiter = continuation
                    jniReadStarted?.fulfill()
                    jniReadStarted = nil
                }
                return captured
            }
            if readDelayNs > 0 { try? await Task.sleep(nanoseconds: readDelayNs) }
            return jniResponse
        }

        func jniSet(_ key: String, value: Int, upd: Int) async throws {
            if failNextWrite {
                failNextWrite = false
                throw MonitorSessionError.commandFailed("jni failed")
            }
            jniSetCalls.append((key, value, upd))
            if applyJniWrites { jniResponse[key] = String(value) }
            if pausedJniWriteKey == key {
                pausedJniWriteKey = nil
                await withCheckedContinuation { continuation in
                    jniWriteWaiter = continuation
                    jniWriteStarted?.fulfill()
                    jniWriteStarted = nil
                }
            }
        }

        func jniColorGains(red: Int, green: Int, blue: Int) async throws {
            if failNextWrite {
                failNextWrite = false
                throw MonitorSessionError.commandFailed("colorGains failed")
            }
            colorGainsCalls.append((red, green, blue))
        }
        func setColorfulLed(mode: String, illumination: Int?, colorTemp: Int?, colorValue: Int?) async throws {
            lightStartedCount += 1
            let ready = lightObservers.filter { $0.0 <= lightStartedCount }
            lightObservers.removeAll { $0.0 <= lightStartedCount }
            for (_, observer) in ready { observer.resume() }
            if pauseLightWrites {
                try await withCheckedThrowingContinuation { lightWaiters.append($0) }
            }
            if failNextWrite {
                failNextWrite = false
                throw MonitorSessionError.commandFailed("light failed")
            }
            lightCalls.append(LightCall(mode: mode, illumination: illumination, colorTemp: colorTemp, colorValue: colorValue))
            lightOperations.append("HIDL")
        }
        func jniHdrToneMapping(_ value: Int, upd: Int) async throws {}
        func refreshPq() async throws {}
        func switchSource(_ input: Int) async throws {}
    }

    func testCoalescedVolumePreservesUnmuteIntentFromMutedStart() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(MonitorDeviceState(volume: 40, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.muted, true)

        try await pipeline.setVolume(50, debounceMs: 60)
        try await pipeline.setVolume(60, debounceMs: 60)
        try await waitForVolumeCalls(session, count: 1)
        let calls = await session.volumeSetCalls
        XCTAssertEqual(calls.last?.0, 60)
        XCTAssertEqual(calls.last?.1, true, "连续拖动合并后仍须保留首次的取消静音意图")
    }

    func testCoalescedVolumeDoesNotRequestUnmuteWhenAlreadyAudible() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)

        try await pipeline.setVolume(50, debounceMs: 60)
        try await pipeline.setVolume(60, debounceMs: 60)
        try await waitForVolumeCalls(session, count: 1)
        let calls = await session.volumeSetCalls
        XCTAssertEqual(calls.last?.1, false)
    }

    func testLiveVolumeWritesKeepOneInFlightAndLatestPending() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)

        await session.pauseVolumeWrite()
        let first = Task { try await pipeline.setVolume(50) }
        await session.waitForVolumeWrite()

        // 带防抖的 setVolume 同步写乐观快照后立即返回，避免多个测试 Task 交错顺序导致抖动。
        try await pipeline.setVolume(60, debounceMs: 40)
        try await pipeline.setVolume(70, debounceMs: 40)
        let optimistic = await pipeline.snapshot.volume
        XCTAssertEqual(optimistic, 70)

        await session.completeVolumeWrite(fail: false)
        await session.waitForVolumeWrite()
        let mid = await session.volumeSetCalls
        XCTAssertEqual(mid.map(\.0), [50], "同一时刻只允许一个在途请求，60 应被 70 覆盖")
        await session.completeVolumeWrite(fail: false)
        try await first.value
        try await waitForVolumeCalls(session, count: 2)
        let calls = await session.volumeSetCalls
        XCTAssertEqual(calls.map(\.0), [50, 70], "待发槽位只保留最新值，不积压中间值")
    }

    func testLiveVolumeDragTrailingCommitSendsFinalValue() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)

        await session.pauseVolumeWrite()
        let first = Task { try await pipeline.setVolume(50) }
        await session.waitForVolumeWrite()
        try await pipeline.setVolume(60, debounceMs: 1)
        try await pipeline.setVolume(75, debounceMs: 40)
        let optimistic = await pipeline.snapshot.volume
        XCTAssertEqual(optimistic, 75)

        await session.completeVolumeWrite(fail: false)
        await session.waitForVolumeWrite()
        await session.completeVolumeWrite(fail: false)
        try await first.value
        try await waitForVolumeCalls(session, count: 2)
        let calls = await session.volumeSetCalls
        XCTAssertEqual(calls.map(\.0), [50, 75], "松手最终值必须作为 latest 发出")
    }

    func testLiveVolumeDragFromMutedStartUnmutesOnceThenUpdatesValue() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(MonitorDeviceState(volume: 40, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)
        let initialMuted = await pipeline.snapshot.muted
        XCTAssertEqual(initialMuted, true)

        await session.pauseVolumeWrite()
        let first = Task { try await pipeline.setVolume(50) }
        await session.waitForVolumeWrite()
        try await pipeline.setVolume(60, debounceMs: 40)
        try await pipeline.setVolume(70, debounceMs: 40)
        let optimistic = await pipeline.snapshot.volume
        XCTAssertEqual(optimistic, 70)

        await session.completeVolumeWrite(fail: false)
        await session.waitForVolumeWrite()
        await session.completeVolumeWrite(fail: false)
        try await first.value
        try await waitForVolumeCalls(session, count: 2)
        let calls = await session.volumeSetCalls
        XCTAssertEqual(calls.map(\.0), [50, 70])
        XCTAssertEqual(calls.first?.1, true, "静音态开始拖动的首次写入必须解除静音")
        XCTAssertEqual(calls.last?.1, false, "解除静音后的连续拖动只更新音量值")
    }

    func testMuteDuringInFlightVolumeWriteSerializesNextDragAndKeepsUnmute() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(MonitorDeviceState(volume: 40, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)
        let initialMuted = await pipeline.snapshot.muted
        XCTAssertEqual(initialMuted, true)

        await session.pauseVolumeWrite()
        let first = Task { try await pipeline.setVolume(50) }
        await session.waitForVolumeWrite()

        try await pipeline.setMuted(true)
        // debounce 请求同步写入 optimistic 快照后立即返回，不依赖第二个测试 Task 的调度时机。
        try await pipeline.setVolume(70, debounceMs: 40)
        let optimistic70 = await pipeline.snapshot.volume
        XCTAssertEqual(optimistic70, 70)
        let peakBeforeRelease = await session.maxActiveVolumeWrites
        XCTAssertEqual(peakBeforeRelease, 1,
                       "旧音量写入未返回前不得启动新的并发 volume.set")

        // 旧写入返回后，等待槽位的新代次请求仍然保留 unmute 意图，并只发送 latest 值 70。
        await session.completeVolumeWrite(fail: false)
        await session.waitForVolumeWrite()
        await session.completeVolumeWrite(fail: false)
        try await first.value
        try await waitForVolumeCalls(session, count: 2)

        let calls = await session.volumeSetCalls
        XCTAssertEqual(calls.map(\.0), [50, 70])
        XCTAssertEqual(calls.first?.1, true, "首次写入应解除静音")
        XCTAssertEqual(calls.last?.1, true, "旧任务不得改写新代次的 unmute 意图")
        let peakAfterRelease = await session.maxActiveVolumeWrites
        XCTAssertEqual(peakAfterRelease, 1)
    }

    func testCancelAllCoalescedDuringInFlightVolumeWriteDoesNotClobberNextDrag() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)

        await session.pauseVolumeWrite()
        let first = Task { try await pipeline.setVolume(50) }
        await session.waitForVolumeWrite()

        try await pipeline.performExclusiveTransaction { _ in }
        try await pipeline.setVolume(80, debounceMs: 40)
        let optimistic80 = await pipeline.snapshot.volume
        XCTAssertEqual(optimistic80, 80)
        let peakBeforeRelease = await session.maxActiveVolumeWrites
        XCTAssertEqual(peakBeforeRelease, 1,
                       "cancelAllCoalesced 后新拖动也必须等待旧在途写入结束")

        await session.completeVolumeWrite(fail: false)
        await session.waitForVolumeWrite()
        await session.completeVolumeWrite(fail: false)
        try await first.value
        try await waitForVolumeCalls(session, count: 2)

        let calls = await session.volumeSetCalls
        XCTAssertEqual(calls.map(\.0), [50, 80])
        let peakAfterRelease = await session.maxActiveVolumeWrites
        XCTAssertEqual(peakAfterRelease, 1)
    }

    func testVolumeWriteFailureRollsBackAndNextWriteStillSends() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)
        let initial = await pipeline.snapshot.volume
        XCTAssertEqual(initial, 40)

        await session.setFailNextWrite(true)
        try await pipeline.setVolume(80)
        let rolledBack = await pipeline.snapshot.volume
        XCTAssertEqual(rolledBack, 40, "音量写入失败应回滚到上次确认值")

        try await pipeline.setVolume(65)
        let calls = await session.volumeSetCalls
        XCTAssertEqual(calls.last?.0, 65, "失败后的下一次写入仍应正常发出")
        let final = await pipeline.snapshot.volume
        XCTAssertEqual(final, 65)
    }

    func testRecentVolumeWriteIgnoresLateDeviceEcho() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session, volumeEchoCooldown: 0.35)
        await pipeline.start()

        try await pipeline.setVolume(80, debounceMs: 0)
        await session.emitDeviceState(MonitorDeviceState(volume: 20, muted: nil, backlight: nil))
        try await Task.sleep(for: .milliseconds(60))

        let value = await pipeline.snapshot.volume
        XCTAssertEqual(value, 80, "写后冷却期内不应被迟到的设备广播顶回")
    }

    func testAgentSourcedVolumeEchoIsIgnored() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session, volumeEchoCooldown: 0)
        await pipeline.start()

        await session.emitDeviceState(MonitorDeviceState(volume: 20, muted: nil, backlight: nil),
                                      source: "agent")
        try await Task.sleep(for: .milliseconds(60))

        let value = await pipeline.snapshot.volume
        XCTAssertNil(value, "Agent 自身回声不应写入音量状态")
    }

    func testVolumeEchoAppliesAfterCooldown() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session, volumeEchoCooldown: 0)
        await pipeline.start()

        try await pipeline.setVolume(80, debounceMs: 0)
        await session.emitDeviceState(MonitorDeviceState(volume: 20, muted: nil, backlight: nil))
        try await Task.sleep(for: .milliseconds(60))

        let value = await pipeline.snapshot.volume
        XCTAssertEqual(value, 20, "冷却结束后应接受设备侧音量变化")
    }

    func testBacklightWriteFailurePropagatesAndRollsBack() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)
        await session.setFailNextWrite(true)

        do {
            try await pipeline.setBacklight(80)
            XCTFail("背光写入失败必须让调用方感知，才能触发亮度同步重试")
        } catch {
        }
        let snapshot = await pipeline.snapshot
        let confirmed = await pipeline.confirmedControlState
        XCTAssertEqual(snapshot.backlight, 60)
        XCTAssertEqual(confirmed.backlight, 60)
    }

    func testCoalescedColorGainsPreserveCustomTempSwitchFromNonCustomStart() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["picture_color_temperature": "2"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.picture)
        let initial = await pipeline.snapshot
        XCTAssertEqual(initial.colorTemp, 1)

        try await pipeline.setColorGains(red: 600, green: 600, blue: 600, debounceMs: 60)
        try await pipeline.setColorGains(red: 700, green: 700, blue: 700, debounceMs: 60)
        let deadline = Date().addingTimeInterval(2)
        while await session.colorGainsCalls.isEmpty && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let calls = await session.colorGainsCalls
        let jniCalls = await session.jniSetCalls
        XCTAssertEqual(calls.last?.0, 700)
        XCTAssertTrue(jniCalls.contains {
            $0.0 == "g_video__clr_temp" && $0.1 == 0 && $0.2 == 3
        }, "合并后最终提交仍须切换到自定义色温")
    }

    // MARK: - 取消静音后的音量回读（#31）

    func testUnmuteAppliesConfirmedVolumeImmediately() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 0, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureUnmuteReadbackDelay(5_000_000_000)
        await pipeline.start()
        await pipeline.refresh(.audio)
        let initial = await pipeline.snapshot
        XCTAssertEqual(initial.volume, 0)
        XCTAssertEqual(initial.muted, true)

        await session.setMuteResponse(
            MonitorDeviceState(volume: 64, muted: false, backlight: nil))
        try await pipeline.setMuted(false)

        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.volume, 64, "取消静音确认体携带的音量应立即反映到快照")
        XCTAssertEqual(snapshot.muted, false)
    }

    func testUnmuteReadbackFetchesVolumeWhenConfirmationOmitsIt() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 0, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureUnmuteReadbackDelay(30_000_000)
        await pipeline.start()
        await pipeline.refresh(.audio)
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 72, muted: false, backlight: 60))
        await session.setMuteResponse(
            MonitorDeviceState(volume: nil, muted: false, backlight: nil))

        try await pipeline.setMuted(false)
        let afterConfirm = await pipeline.snapshot
        XCTAssertEqual(afterConfirm.volume, 0, "确认体未携带音量时先保留原值")

        let deadline = Date().addingTimeInterval(2)
        var snapshot = afterConfirm
        while snapshot.volume != 72 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
            snapshot = await pipeline.snapshot
        }
        XCTAssertEqual(snapshot.volume, 72, "延迟 fetchState 应补回设备异步恢复的音量")
        XCTAssertEqual(snapshot.muted, false)
    }

    func testUnmuteReadbackOverridesStaleVolumeFromConfirmation() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 0, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureUnmuteReadbackDelay(30_000_000)
        await pipeline.start()
        await pipeline.refresh(.audio)
        // 确认体携带的仍是旧值（如 0），随后延迟回读才拿到真实恢复值。
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 58, muted: false, backlight: 60))
        await session.setMuteResponse(
            MonitorDeviceState(volume: 0, muted: false, backlight: nil))

        try await pipeline.setMuted(false)
        let deadline = Date().addingTimeInterval(2)
        var snapshot = await pipeline.snapshot
        while snapshot.volume != 58 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
            snapshot = await pipeline.snapshot
        }
        XCTAssertEqual(snapshot.volume, 58, "延迟回读应覆盖确认体中携带的旧音量")
        XCTAssertEqual(snapshot.muted, false)
    }

    func testSetVolumeCancelsPendingUnmuteReadback() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 0, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureUnmuteReadbackDelay(60_000_000)
        await pipeline.start()
        await pipeline.refresh(.audio)
        let readsBefore = await session.fetchStateCalls
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 88, muted: false, backlight: 60))
        await session.setMuteResponse(
            MonitorDeviceState(volume: nil, muted: false, backlight: nil))

        try await pipeline.setMuted(false)
        try await pipeline.setVolume(30)
        try await Task.sleep(nanoseconds: 150_000_000)

        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.volume, 30, "新的 setVolume 不得被旧的延迟回读覆盖")
        XCTAssertEqual(snapshot.muted, false)
        let readsAfter = await session.fetchStateCalls
        XCTAssertEqual(readsAfter, readsBefore, "setVolume 应直接取消待执行的延迟回读")
    }

    func testRemuteCancelsPendingUnmuteReadback() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 0, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureUnmuteReadbackDelay(60_000_000)
        await pipeline.start()
        await pipeline.refresh(.audio)
        let readsBefore = await session.fetchStateCalls
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 88, muted: false, backlight: 60))

        try await pipeline.setMuted(false)
        try await pipeline.setMuted(true)
        try await Task.sleep(nanoseconds: 150_000_000)

        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.muted, true, "再次静音后旧回读不得把状态改回非静音")
        XCTAssertEqual(snapshot.volume, 0, "旧回读不得写入延迟恢复的音量")
        let readsAfter = await session.fetchStateCalls
        XCTAssertEqual(readsAfter, readsBefore, "再次 setMuted 应直接取消待执行的延迟回读")
    }

    func testSlowAudioRefreshStartedBeforeUnmuteCannotOverwriteRestoredVolume() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 0, muted: true, backlight: 60))
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureUnmuteReadbackDelay(30_000_000)
        await pipeline.start()
        await pipeline.refresh(.audio)

        // 先在静音旧状态下发起一个慢 refresh(.audio)，它会在 150ms 后返回旧音量 0。
        await session.setReadDelay(150_000_000)
        let slowRefresh = Task { await pipeline.refresh(.audio) }
        try await Task.sleep(nanoseconds: 20_000_000)

        // 设备音量已异步恢复；让后续延迟回读立即读取到新状态。
        await session.setReadDelay(0)
        await session.setDeviceStateResponse(
            MonitorDeviceState(volume: 72, muted: false, backlight: 60))
        await session.setMuteResponse(
            MonitorDeviceState(volume: nil, muted: false, backlight: nil))

        try await pipeline.setMuted(false)
        let deadline = Date().addingTimeInterval(2)
        var snapshot = await pipeline.snapshot
        while snapshot.volume != 72 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
            snapshot = await pipeline.snapshot
        }
        XCTAssertEqual(snapshot.volume, 72, "延迟回读应先拿到恢复后的真实音量")

        await slowRefresh.value
        let final = await pipeline.snapshot
        XCTAssertEqual(final.volume, 72, "取消静音前发起的慢刷新不得把旧音量覆盖回来")
        XCTAssertEqual(final.muted, false)
    }

    private func waitForVolumeCalls(_ session: FakeSession, count: Int) async throws {
        let deadline = Date().addingTimeInterval(2)
        while await session.volumeSetCalls.count < count && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let calls = await session.volumeSetCalls
        XCTAssertGreaterThanOrEqual(calls.count, count)
    }

    func testDisconnectDiscardsLateWriteFailureRollback() async throws {
        try await assertDisconnectDiscardsLateVolumeWrite(fail: true)
    }

    func testDisconnectDiscardsLateWriteConfirmation() async throws {
        try await assertDisconnectDiscardsLateVolumeWrite(fail: false)
    }

    private func assertDisconnectDiscardsLateVolumeWrite(fail: Bool) async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)
        await session.pauseVolumeWrite()
        let write = Task { try await pipeline.setVolume(77) }
        await session.waitForVolumeWrite()

        let stream = await pipeline.subscribeSnapshots()
        let cleared = expectation(description: "disconnect clears the snapshot")
        let observer = Task {
            for await snapshot in stream where snapshot == .empty {
                cleared.fulfill()
                break
            }
        }
        await session.setDisconnected()
        await fulfillment(of: [cleared], timeout: 2)
        observer.cancel()
        await session.completeVolumeWrite(fail: fail)
        try await write.value
        let snapshot = await pipeline.snapshot
        let confirmed = await pipeline.confirmedControlState
        XCTAssertEqual(snapshot, .empty, "old writes must not repopulate a disconnected snapshot")
        XCTAssertEqual(confirmed, SavedDeviceControlState())
    }

    func testConfirmedControlStateStreamPublishesWriteConfirmation() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()
        await pipeline.refresh(.audio)

        let stream = await pipeline.subscribeConfirmedControlState()
        let confirmed77 = expectation(description: "confirmed volume reaches subscribers")
        let observer = Task {
            for await state in stream where state.volume == 77 {
                confirmed77.fulfill()
                break
            }
        }

        await session.pauseVolumeWrite()
        let write = Task { try await pipeline.setVolume(77) }
        await session.waitForVolumeWrite()
        await session.completeVolumeWrite(fail: false)
        try await write.value

        await fulfillment(of: [confirmed77], timeout: 2)
        observer.cancel()
    }

    func testLightTemperatureNeverCommitsUnconfirmedDebouncedIllumination() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["atmosphere_light_switcher_pm2": "0", "atmosphere_light_illumination": "5", "atmosphere_light_color_temp": "1"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.light)
        try await pipeline.setLightIllumination(14, debounceMs: 100)
        try await pipeline.setLightColorTemp(2)
        await session.setFailNextWrite(true)
        try await Task.sleep(nanoseconds: 200_000_000)
        let calls = await session.lightCalls
        XCTAssertEqual(calls, [LightCall(mode: "lighting", illumination: 5, colorTemp: 2, colorValue: nil)])
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.lightIllumination, 5)
        XCTAssertEqual(snapshot.lightColorTemp, 2)
    }

    func testLightRefreshStartedDuringWriteCannotUndoSuccessfulMode() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["atmosphere_light_switcher_pm2": "0"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.light)
        await session.setPauseLightWrites(true)
        let write = Task { try await pipeline.setLightMode(2) }
        await session.waitForLightStarts(1)
        await session.setPauseSettingsReads()
        let refresh = Task { await pipeline.refresh(.light) }
        await session.waitForSettingsRead()
        await session.completeLightWrite(fail: false)
        try await write.value
        await session.completeSettingsRead()
        await refresh.value
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.lightMode, 2)
    }

    func testConsecutiveFailedLightModesReturnToConfirmedBaseline() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["atmosphere_light_switcher_pm2": "0"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.light)
        await session.setPauseLightWrites(true)
        let first = Task { try? await pipeline.setLightMode(2) }
        await session.waitForLightStarts(1)
        let second = Task { try? await pipeline.setLightMode(4) }
        try await Task.sleep(nanoseconds: 30_000_000)
        await session.completeLightWrite(fail: true)
        await first.value
        await session.waitForLightStarts(2)
        await session.completeLightWrite(fail: true)
        await second.value
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.lightMode, 0)
    }

    func testLightModesUseFixedProtocolNamesAndMirrorAfterHardware() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        for mode in 0...4 { try await pipeline.setLightMode(mode) }
        let calls = await session.lightCalls
        XCTAssertEqual(calls.map(\.mode), ["lighting", "ambient", "solid", "cycle", "off"])
        XCTAssertEqual(calls.first, LightCall(mode: "lighting", illumination: 9, colorTemp: 1, colorValue: 0))
        let operations = await session.lightOperations
        XCTAssertEqual(operations, ["HIDL", "atmosphere_light_switcher_pm2=0",
                                    "HIDL", "atmosphere_light_switcher_pm2=1",
                                    "HIDL", "atmosphere_light_switcher_pm2=2",
                                    "HIDL", "atmosphere_light_switcher_pm2=3",
                                    "HIDL", "atmosphere_light_switcher_pm2=4"])
        let mode = await pipeline.snapshot.lightMode
        XCTAssertEqual(mode, 4)
    }

    func testLightModeUsesCurrentParametersAndFailureRollsBackWithoutMirror() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["atmosphere_light_switcher_pm2": "0", "atmosphere_light_illumination": "4",
                                           "atmosphere_light_color_temp": "2", "atmosphere_light_color_value": "3"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.light)
        try await pipeline.setLightMode(2)
        let calls = await session.lightCalls
        XCTAssertEqual(calls, [LightCall(mode: "solid", illumination: 4, colorTemp: 2, colorValue: 3)])
        await session.setFailNextWrite(true)
        do { try await pipeline.setLightMode(4); XCTFail("hardware failure must throw") } catch {}
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.lightMode, 2)
        let writes = await session.settingSetCalls
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.1, "2")
    }

    func testInvalidLightModeDoesNotWrite() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        do { try await pipeline.setLightMode(99); XCTFail("invalid mode must fail") } catch {}
        let calls = await session.lightCalls
        XCTAssertTrue(calls.isEmpty)
        let snapshot = await pipeline.snapshot
        XCTAssertNil(snapshot.lightMode)
    }

    func testLightIlluminationCoalescesLatestClampedValue() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["atmosphere_light_switcher_pm2": "0"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.light)
        try await pipeline.setLightIllumination(-1, debounceMs: 50)
        try await pipeline.setLightIllumination(8, debounceMs: 50)
        try await pipeline.setLightIllumination(99, debounceMs: 50)
        let optimistic = await pipeline.snapshot.lightIllumination
        XCTAssertEqual(optimistic, 14)
        try await Task.sleep(nanoseconds: 150_000_000)
        let calls = await session.lightCalls
        XCTAssertEqual(calls, [LightCall(mode: "lighting", illumination: 14, colorTemp: 1, colorValue: 0)])
        let operations = await session.lightOperations
        XCTAssertEqual(operations, ["HIDL", "atmosphere_light_illumination=14"])
    }

    func testLightIlluminationFailureRollsBackToConfirmedBaseline() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["atmosphere_light_switcher_pm2": "2", "atmosphere_light_illumination": "5"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.light)
        await session.setFailNextWrite(true)
        try await pipeline.setLightIllumination(8, debounceMs: 50)
        try await pipeline.setLightIllumination(12, debounceMs: 50)
        try await Task.sleep(nanoseconds: 150_000_000)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.lightIllumination, 5)
        let operations = await session.lightOperations
        XCTAssertTrue(operations.isEmpty)
    }

    func testPendingLightIlluminationSkipsHardwareAfterModeSwitch() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        try await pipeline.setLightMode(0)
        try await pipeline.setLightIllumination(14, debounceMs: 50)
        try await pipeline.setLightMode(4)
        try await Task.sleep(nanoseconds: 150_000_000)
        let calls = await session.lightCalls
        XCTAssertEqual(calls.map(\.mode), ["lighting", "off"])
        let operations = await session.lightOperations
        XCTAssertFalse(operations.contains { $0.hasPrefix("atmosphere_light_illumination") })
    }

    func testLightColorParametersClampAndMirrorOnlyInCorrespondingMode() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        try await pipeline.setLightMode(0)
        try await pipeline.setLightColorTemp(99)
        try await pipeline.setLightColorValue(4) // not solid
        try await pipeline.setLightMode(2)
        try await pipeline.setLightColorValue(-1)
        try await pipeline.setLightColorTemp(0) // not lighting
        try await pipeline.setLightIllumination(-1)
        let calls = await session.lightCalls
        XCTAssertEqual(calls.count, 5)
        XCTAssertEqual(calls[1], LightCall(mode: "lighting", illumination: 9, colorTemp: 2, colorValue: nil))
        XCTAssertEqual(calls[3], LightCall(mode: "solid", illumination: 9, colorTemp: nil, colorValue: 0))
        XCTAssertEqual(calls[4].illumination, 0)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.lightColorTemp, 2)
        XCTAssertEqual(snapshot.lightColorValue, 0)
        let operations = await session.lightOperations
        XCTAssertTrue(operations.contains("atmosphere_light_color_temp=2"))
        XCTAssertTrue(operations.contains("atmosphere_light_color_value=0"))
    }

    func testLightColorFailuresRollbackWithoutMirroring() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        try await pipeline.setLightMode(0)
        await session.setFailNextWrite(true)
        do { try await pipeline.setLightColorTemp(2); XCTFail("must fail") } catch {}
        var snapshot = await pipeline.snapshot
        XCTAssertNil(snapshot.lightColorTemp)
        try await pipeline.setLightMode(2)
        await session.setFailNextWrite(true)
        do { try await pipeline.setLightColorValue(4); XCTFail("must fail") } catch {}
        snapshot = await pipeline.snapshot
        XCTAssertNil(snapshot.lightColorValue)
        let operations = await session.lightOperations
        XCTAssertEqual(operations, ["HIDL", "atmosphere_light_switcher_pm2=0", "HIDL", "atmosphere_light_switcher_pm2=2"])
    }

    func testLightWritesSucceedWhenConnected() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        try await pipeline.setLightMode(0)
        let calls = await session.lightCalls
        XCTAssertFalse(calls.isEmpty, "已连接时应允许氛围灯写入")
    }

    func testUnifiedWriteGateRejectsOnlyDisconnected() async {
        let session = FakeSession()
        let pipeline = ControlPipeline(session: session)

        // 1. 未连接拒绝
        do {
            try await pipeline.setLocalDimming(2)
            XCTFail("未连接时应拒绝写入")
        } catch let err as ControlError {
            XCTAssertEqual(err, .notConnected)
        } catch {
            XCTFail("意外错误: \(error)")
        }

        // 2. 已连接即可写入，不再要求显示器挂载到本机
        await session.setConnected()
        do {
            try await pipeline.setLocalDimming(2)
        } catch {
            XCTFail("已连接时应允许纯网络写入: \(error)")
        }
        let value = await pipeline.snapshot.localDimming
        XCTAssertEqual(value, 2)
    }

    func testWriteFailureRollsBackOnlyUnchangedFields() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["picture_local_dimming": "1"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.picture)
        let initial = await pipeline.snapshot.localDimming
        XCTAssertEqual(initial, 1)

        await session.setFailNextWrite(true)
        do {
            try await pipeline.setLocalDimming(3)
            XCTFail("写入失败应抛出错误")
        } catch {}

        // 失败后精确回滚回 1
        let after = await pipeline.snapshot.localDimming
        XCTAssertEqual(after, 1)
    }

    func testStaleReadbackNeverOverwritesNewerUserWrite() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["picture_local_dimming": "1"])
        await session.setReadDelay(120_000_000) // 120ms 慢回读
        let pipeline = ControlPipeline(session: session)

        // 先发起慢回读（将返回旧值 1）
        let readTask = Task { await pipeline.refresh(.picture) }
        try await Task.sleep(nanoseconds: 20_000_000)

        // 在回读返回前，用户写入新值 3
        try await pipeline.setLocalDimming(3)
        await readTask.value

        // 旧回读必须被逐字段版本号丢弃，保留用户写入的 3
        let value = await pipeline.snapshot.localDimming
        XCTAssertEqual(value, 3)
    }

    func testCodecMapsColorTempFromMtkToUIDomain() {
        let decoded = MonitorCodec.decodeSettings([
            "picture_color_temperature": "2", // MTK 2 == UI 1 (标准)
            "picture_backlight": "75",
            "tv_picture_light_sensor": "1",
        ])
        XCTAssertEqual(decoded[.colorTemp], .int(1))
        XCTAssertEqual(decoded[.backlight], .int(75))
        XCTAssertEqual(decoded[.lightSensor], .bool(true))
    }

    func testCoalescedBacklightSendsOnlyLatestTarget() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)

        try await pipeline.setBacklight(30, debounceMs: 50)
        try await pipeline.setBacklight(50, debounceMs: 50)
        try await pipeline.setBacklight(85, debounceMs: 50)

        try await Task.sleep(nanoseconds: 120_000_000)
        let calls = await session.backlightSetCalls
        XCTAssertEqual(calls, [85])
        let current = await pipeline.snapshot.backlight
        XCTAssertEqual(current, 85)
    }

    func testDisconnectDiscardsInFlightRefreshResult() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["picture_local_dimming": "2"])
        await session.setReadDelay(120_000_000)
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()

        let readTask = Task { await pipeline.refresh(.picture) }
        try await Task.sleep(nanoseconds: 25_000_000)

        // 刷新在途期间断开连接
        await session.setDisconnected()
        await readTask.value

        let value = await pipeline.snapshot.localDimming
        XCTAssertNil(value, "断开连接后，滞后返回的刷新结果不应重新污染已清空的快照")
    }

    func testFailedWriteFromUnknownInitialValueRollsBackToNil() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)

        // 初始值为 nil（未知）
        let before = await pipeline.snapshot.localDimming
        XCTAssertNil(before)

        await session.setFailNextWrite(true)
        do {
            try await pipeline.setLocalDimming(3)
            XCTFail("写入失败应抛出错误")
        } catch {}

        let after = await pipeline.snapshot.localDimming
        XCTAssertNil(after, "初始值为 nil 的字段写入失败后应精确回滚回 nil")
    }

    func testCoalescedWriteFailureRollsBackToLastConfirmedValue() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["picture_backlight": "60"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.picture)
        let initial = await pipeline.snapshot.backlight
        XCTAssertEqual(initial, 60)

        await session.setFailNextWrite(true)
        try await pipeline.setBacklight(70, debounceMs: 50)
        try await pipeline.setBacklight(85, debounceMs: 50)

        try await Task.sleep(nanoseconds: 120_000_000)
        let after = await pipeline.snapshot.backlight
        XCTAssertEqual(after, 60, "连续合并写入失败后应回滚到最后已确认的值 60，而不是中间乐观值 70")
    }

    func testStaleDeviceEventDoesNotOverwritePendingCoalescedWrite() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await pipeline.start()

        // 用户拖动背光到 85（debounce 80ms 内处于待写状态）
        try await pipeline.setBacklight(85, debounceMs: 80)

        // 在写入提交前收到一条滞后的旧设备事件（40）
        await session.emitDeviceState(MonitorDeviceState(volume: nil, muted: nil, backlight: 40))
        try await Task.sleep(nanoseconds: 25_000_000)

        let duringDebounce = await pipeline.snapshot.backlight
        XCTAssertEqual(duringDebounce, 85, "待写期间的旧设备推送不应覆盖用户的乐观目标值")

        // 等待提交完成
        try await Task.sleep(nanoseconds: 120_000_000)
        let finalValue = await pipeline.snapshot.backlight
        XCTAssertEqual(finalValue, 85)
    }

    func testSequentialBacklightWritesUpdateSnapshot() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)

        try await pipeline.setBacklight(72, debounceMs: 0)
        let written = await pipeline.snapshot.backlight
        XCTAssertEqual(written, 72)

        try await pipeline.setBacklight(50, debounceMs: 0)
        let updated = await pipeline.snapshot.backlight
        XCTAssertEqual(updated, 50)
    }

    @MainActor
    func testAppStateLightBindingsOptimisticSnapshotAndIlluminationConversion() async throws {
        let suite = "test.light.sync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = FakeSession()
        await session.setConnected()
        let state = AppState(session: session, defaults: defaults)
        func waitFor(_ condition: @escaping () async -> Bool,
                     line: UInt = #line) async {
            let deadline = Date().addingTimeInterval(2)
            while !(await condition()), Date() < deadline { await Task.yield() }
            let satisfied = await condition()
            XCTAssertTrue(satisfied, line: line)
        }
        await waitFor { state.isConnected && state.monitorControlAllowed }
        // 等待 AppState 的快照订阅完成首帧同步，避免初始空快照覆盖紧接着的乐观写入。
        await waitFor { state.hasReceivedInitialSnapshot }
        state.lightModeBinding.wrappedValue = 0
        XCTAssertEqual(state.snapshot.lightMode, 0)
        await waitFor { await session.settingSetCalls.contains { $0.0 == "atmosphere_light_switcher_pm2" && $0.1 == "0" } }
        state.lightColorTempBinding.wrappedValue = 2
        XCTAssertEqual(state.snapshot.lightColorTemp, 2)
        await waitFor { await session.settingSetCalls.contains { $0.0 == "atmosphere_light_color_temp" && $0.1 == "2" } }
        state.setLightIllumination(15)
        XCTAssertEqual(state.snapshot.lightIllumination, 14)
        await waitFor { await session.lightCalls.last?.illumination == 14 }
        let calls = await session.lightCalls
        XCTAssertEqual(calls.last?.illumination, 14)
        state.lightModeBinding.wrappedValue = 2
        await waitFor { await session.settingSetCalls.contains { $0.0 == "atmosphere_light_switcher_pm2" && $0.1 == "2" } }
        state.lightColorBinding.wrappedValue = 3
        XCTAssertEqual(state.snapshot.lightColorValue, 3)
        await waitFor { await session.settingSetCalls.contains { $0.0 == "atmosphere_light_color_value" && $0.1 == "3" } }
        await session.setFailNextWrite(true)
        state.lightColorBinding.wrappedValue = 4
        XCTAssertEqual(state.snapshot.lightColorValue, 4)
        await waitFor { state.snapshot.lightColorValue == 3 }
        XCTAssertEqual(state.snapshot.lightColorValue, 3)
    }

    @MainActor
    func testAppStateSliderAndVolumeWritesUpdateSnapshotSynchronously() async throws {
        let suiteName = "test.slider.sync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let session = FakeSession()
        await session.setConnected()
        let state = AppState(session: session, defaults: defaults)
        // 等待 AppState.startPipelines 订阅并同步初始连接态
        try await Task.sleep(nanoseconds: 80_000_000)

        state.setPictureSlider(
            title: "背光",
            value: 78,
            jniKey: "g_disp__disp_back_light",
            settingsKeys: ["picture_backlight", "xiaomi_picture_backlight"]
        )
        XCTAssertEqual(state.snapshot.backlight, 78,
                       "松手提交背光时应同步更新 snapshot，避免 ControlSlider 瞬间弹回旧值")

        state.setMonitorVolume(55)
        XCTAssertEqual(state.snapshot.volume, 55,
                       "松手提交音量时应同步更新 snapshot，避免 ControlSlider 瞬间弹回旧值")

        // 等待前面两笔 40ms debounce 提交完成，再注入下一次写入失败
        try await Task.sleep(nanoseconds: 100_000_000)

        // 如果底层写入失败，异步回滚后应恢复权威快照
        await session.setFailNextWrite(true)
        state.setPictureSlider(
            title: "对比度",
            value: 88,
            jniKey: nil,
            settingsKeys: ["picture_contrast"]
        )
        XCTAssertEqual(state.snapshot.contrast, 88)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertNil(state.snapshot.contrast, "写入失败后应回滚到权威值")
    }

    func testSettingsOnlySlidersDoNotCallJniSet() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)

        let cases: [(PictureSliderKind, String, Int)] = [
            (.brightness, "picture_brightness", 45),
            (.contrast, "picture_contrast", 55),
            (.saturation, "picture_saturation", 60),
            (.hue, "picture_hue", 48),
            (.sharpness, "picture_sharpness", 20),
        ]
        for (kind, _, val) in cases {
            try await pipeline.setSlider(kind, value: val, debounceMs: 0)
        }

        let jniCalls = await session.jniSetCalls
        XCTAssertTrue(jniCalls.isEmpty,
                      "黑色级别/对比度/饱和度/色调/锐度只走 Settings.Global，不应调用 jni.set：\(jniCalls)")
        let settingCalls = await session.settingSetCalls
        for (_, key, val) in cases {
            XCTAssertTrue(settingCalls.contains { $0.0 == key && $0.1 == String(val) },
                          "应写入 \(key)=\(val)")
        }
    }

    func testColorGainsCoalescesRapidUpdatesAndSkipsRedundantColorTempJni() async throws {
        let session = FakeSession()
        await session.setConnected()
        // 模拟设备当前已经是自定义色温（MTK 0 -> UI 3）
        await session.setSettingsResponse(["picture_color_temperature": "0"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.overview)

        try await pipeline.setColorGains(red: 1100, green: 1024, blue: 1024, debounceMs: 50)
        try await pipeline.setColorGains(red: 1200, green: 1024, blue: 1024, debounceMs: 50)
        try await pipeline.setColorGains(red: 1300, green: 980, blue: 1024, debounceMs: 50)

        try await Task.sleep(nanoseconds: 150_000_000)

        let jniCalls = await session.jniSetCalls
        XCTAssertTrue(jniCalls.isEmpty,
                      "当前已是自定义色温时，调整 RGB 增益不应重复发 jni.set(g_video__clr_temp)")
        let gainCalls = await session.colorGainsCalls
        XCTAssertEqual(gainCalls.count, 1, "连续调整 RGB 增益应合并为单次 jni.colorGains 写入")
        XCTAssertEqual(gainCalls.first?.0, 1300)
        XCTAssertEqual(gainCalls.first?.1, 980)
        XCTAssertEqual(gainCalls.first?.2, 1024)
    }

    func testHDRPictureModesMappingAndGameModeMembership() {
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 2), "标准")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 22), "HDR 标准")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 15), "HDR 游戏")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 17), "HDR 电影")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 0), "标准")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 7), "HDR 标准")
        XCTAssertFalse(ControlOptionCatalog.Picture.sceneLabels.values.contains { $0.contains("Dolby Vision") })

        XCTAssertTrue(MonitorHardwareSpec.isHDRPictureMode(22))
        XCTAssertTrue(MonitorHardwareSpec.isHDRPictureMode(7))
        XCTAssertTrue(MonitorHardwareSpec.isHDRPictureMode(15))
        XCTAssertTrue(MonitorHardwareSpec.isHDRPictureMode(17))
        XCTAssertTrue(MonitorHardwareSpec.isGamePictureMode(15))
        XCTAssertFalse(MonitorHardwareSpec.isGamePictureMode(22))
        XCTAssertFalse(MonitorHardwareSpec.isGamePictureMode(17))

        let hdrGameSnap = MonitorSnapshot(pictureMode: 15)
        XCTAssertTrue(hdrGameSnap.isHDR)
        XCTAssertTrue(hdrGameSnap.isGameMode)

        XCTAssertEqual(ControlOptionCatalog.Picture.displayModes(isHDR: false).map(\.value), [2, 3, 4])
        XCTAssertEqual(ControlOptionCatalog.Picture.displayModes(isHDR: true).map(\.value), [22, 17, 15])
    }

    func testPictureModeUsesUiSceneDomainAndConvertsToMtkOnWrite() async throws {
        // 当前“标准”在固件里是 MTK 7；UI/OSD 场景模式是 0。
        let decoded = MonitorCodec.decodeSettings(["picture_mode": "7"])
        XCTAssertEqual(decoded[.pictureMode], .int(0))
        let decodedJni = MonitorCodec.decodeJni(["g_video__picture_mode": "10"], source: nil)
        XCTAssertEqual(decodedJni[.pictureMode], .int(4))

        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        try await pipeline.setPictureMode(4) // 游戏 -> MTK 10
        let jniCalls = await session.jniSetCalls
        XCTAssertTrue(jniCalls.contains { $0.0 == "g_video__picture_mode" && $0.1 == 10 })
        let settingCalls = await session.settingSetCalls
        XCTAssertTrue(settingCalls.contains { $0.0 == "picture_mode" && $0.1 == "10" })
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.pictureMode, 4)

        do {
            try await pipeline.setPictureMode(99)
            XCTFail("未知场景模式应被拒绝")
        } catch {}
    }

    func testColorGamutDualSettingsFallbackOverviewJniAndUnknownPickerFallback() async {
        // 1. 双 Settings 键回退：advanced 键为空/null 时自动回退到 tv_picture_video_color_space
        let decodedFallback = MonitorCodec.decodeSettings([
            "tv_picture_advanced_video_color_space": "null",
            "tv_picture_video_color_space": "6",
        ])
        XCTAssertEqual(decodedFallback[.colorSpace], .int(6))

        let decodedPrimary = MonitorCodec.decodeSettings([
            "tv_picture_advanced_video_color_space": "3",
            "tv_picture_video_color_space": "6",
        ])
        XCTAssertEqual(decodedPrimary[.colorSpace], .int(3))

        // 2. overview 刷新域也读取 JNI 硬件权威值 g_video__vid_gamut_mapping_mode
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse([
            "picture_mode": "18",
            "tv_picture_advanced_video_color_space": "",
            "tv_picture_video_color_space": "null",
        ])
        await session.setJniResponse([
            "g_video__vid_gamut_mapping_mode": "5",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.overview)
        let snap = await pipeline.snapshot
        // MTK 18 = 小米 HDR 显示器模式（22）。
        XCTAssertEqual(snap.pictureMode, 22)
        XCTAssertTrue(snap.isHDR)
        XCTAssertEqual(snap.colorSpace, 5)

        // 未知枚举与未回读哨兵均有可显示的选项。
        let known = ControlOptionCatalog.resolvedOptions(ControlOptionCatalog.Color.gamut, selection: 6)
        XCTAssertEqual(known.count, ControlOptionCatalog.Color.gamut.count)

        let unknown = ControlOptionCatalog.resolvedOptions(ControlOptionCatalog.Color.gamut, selection: 2)
        XCTAssertEqual(unknown.last, LabeledOption(label: "固件值 (2)", value: 2))

        let unread = ControlOptionCatalog.resolvedOptions(ControlOptionCatalog.Color.gamut, selection: -1)
        XCTAssertEqual(unread.last, LabeledOption(label: "—", value: -1))
    }

    // MARK: - 拖动直写与背光回声

    func testLiveBacklightWriteSuppressesSnapshotBroadcast() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let log = SnapshotLog()
        let stream = await pipeline.subscribeSnapshots()
        let consumer = Task { for await snap in stream { log.append(snap) } }
        try await Task.sleep(for: .milliseconds(50))
        let initialCount = log.values.count
        XCTAssertGreaterThanOrEqual(initialCount, 1)

        try await pipeline.setBacklight(60, debounceMs: 0, notifySnapshot: false)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(log.values.count, initialCount, "拖动直写不应广播快照")
        let internalValue = await pipeline.snapshot.backlight
        XCTAssertEqual(internalValue, 60, "管线内部仍应记录最新目标值")

        try await pipeline.setBacklight(70, debounceMs: 0)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(log.values.last?.backlight, 70, "松手提交应广播最终快照")
        consumer.cancel()
    }

    func testRecentBacklightWriteIgnoresLateDeviceEcho() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session, backlightEchoCooldown: 0.35)
        await pipeline.start()

        try await pipeline.setBacklight(80, debounceMs: 0)
        await session.emitDeviceState(MonitorDeviceState(volume: nil, muted: nil, backlight: 20))
        try await Task.sleep(for: .milliseconds(60))

        let value = await pipeline.snapshot.backlight
        XCTAssertEqual(value, 80, "写后冷却期内不应被迟到的设备广播顶回")
    }

    func testAgentSourcedBacklightEchoIsIgnored() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session, backlightEchoCooldown: 0)
        await pipeline.start()

        await session.emitDeviceState(MonitorDeviceState(volume: nil, muted: nil, backlight: 20),
                                      source: "agent")
        try await Task.sleep(for: .milliseconds(60))

        let value = await pipeline.snapshot.backlight
        XCTAssertNil(value, "Agent 自身回声不应写入背光状态")
    }

    func testBacklightEchoAppliesAfterCooldown() async throws {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session, backlightEchoCooldown: 0)
        await pipeline.start()

        try await pipeline.setBacklight(80, debounceMs: 0)
        await session.emitDeviceState(MonitorDeviceState(volume: nil, muted: nil, backlight: 20))
        try await Task.sleep(for: .milliseconds(60))

        let value = await pipeline.snapshot.backlight
        XCTAssertEqual(value, 20, "冷却结束后应接受设备侧背光变化")
    }

    // MARK: - 游戏子场景与全端口 VRR 状态机

    func testGamePresetWritesOnlyPresetKeyAndKeepsGameGrouping() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["picture_mode": "10", "picture_preset_scenario": "10"])
        await session.setJniResponse([
            "g_video__picture_mode": "10",
            "g_video__preset_picture_mode": "10",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configurePresetRefreshDelay(0)
        await pipeline.refresh(.overview)

        try await pipeline.setGamePreset(.fps, isHDR: false)

        let calls = await session.jniSetCalls
        XCTAssertEqual(calls.map { $0.0 }, ["g_video__preset_picture_mode"])
        XCTAssertEqual(calls.first?.1, 64)
        XCTAssertEqual(calls.first?.2, 3)
        let snap = await pipeline.snapshot
        XCTAssertEqual(snap.pictureMode, 4, "概览页仍应归类为游戏主模式")
        XCTAssertEqual(snap.gamePreset, .fps)
        let settings = await session.settingSetCalls
        XCTAssertTrue(settings.contains { $0.0 == "picture_preset_scenario" && $0.1 == "64" })
    }

    func testCrosshairUsesFrontSightRefreshWithoutPictureModeWrites() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse([
            "picture_mode": "64",
            "picture_preset_scenario": "64",
        ])
        await session.setJniResponse([
            "g_video__picture_mode": "64",
            "g_video__preset_picture_mode": "64",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureCrosshairRetriggerDelay(0)
        await pipeline.refresh(.overview)

        try await pipeline.setCrosshair(3)

        let refreshCalls = await session.frontSightRefreshCalls
        XCTAssertEqual(refreshCalls, 1, "新 Agent 必须调用一次准星刷新")
        let settings = await session.settingSetCalls
        XCTAssertEqual(settings.map { $0.0 }, ["front_sight_index"])
        XCTAssertEqual(settings.map { $0.1 }, ["3"])
        let jni = await session.jniSetCalls
        XCTAssertTrue(jni.isEmpty, "新 Agent 路径不得写任何 JNI 画面键")
        let crosshair = await pipeline.snapshot.crosshair
        XCTAssertEqual(crosshair, 3)
    }

    func testCrosshairOffUsesFrontSightRefreshWithoutPictureModeWrites() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse([
            "picture_mode": "64",
            "picture_preset_scenario": "64",
        ])
        await session.setJniResponse([
            "g_video__picture_mode": "64",
            "g_video__preset_picture_mode": "64",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureCrosshairRetriggerDelay(0)
        await pipeline.refresh(.overview)

        try await pipeline.setCrosshair(0)

        let refreshCalls = await session.frontSightRefreshCalls
        XCTAssertEqual(refreshCalls, 1)
        let settings = await session.settingSetCalls
        XCTAssertEqual(settings.map { $0.0 }, ["front_sight_index"])
        XCTAssertEqual(settings.map { $0.1 }, ["0"])
        let jni = await session.jniSetCalls
        XCTAssertTrue(jni.isEmpty)
    }

    func testFrontSightRefreshFailureKeepsSettingWithoutPictureModeFallback() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse([
            "picture_mode": "64",
            "picture_preset_scenario": "64",
        ])
        await session.setJniResponse([
            "g_video__picture_mode": "64",
            "g_video__preset_picture_mode": "64",
        ])
        await session.setFailFrontSightRefresh(true)
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureCrosshairRetriggerDelay(0)
        await pipeline.refresh(.overview)

        try await pipeline.setCrosshair(2)

        let refreshCalls = await session.frontSightRefreshCalls
        XCTAssertEqual(refreshCalls, 1)
        let settings = await session.settingSetCalls
        XCTAssertEqual(settings.map { $0.0 }, ["front_sight_index"])
        let jni = await session.jniSetCalls
        XCTAssertTrue(jni.isEmpty, "刷新失败也不得回退到会黑屏的画面模式写入")
        let crosshair = await pipeline.snapshot.crosshair
        XCTAssertEqual(crosshair, 2)
    }

    func testCrosshairRetriggerRestoresActivePresetInsteadOfPlainGame() async throws {
        let session = FakeSession()
        await session.setConnected(legacyCapabilities())
        await session.setSettingsResponse([
            "picture_mode": "64",
            "picture_preset_scenario": "64",
        ])
        await session.setJniResponse([
            "g_video__picture_mode": "64",
            "g_video__preset_picture_mode": "64",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureCrosshairRetriggerDelay(0)
        await pipeline.refresh(.overview)
        let before = await pipeline.snapshot.gamePreset
        XCTAssertEqual(before, .fps)

        try await pipeline.setCrosshair(2)

        let jniCalls = await session.jniSetCalls.filter { $0.0.hasPrefix("g_video__") }
        XCTAssertEqual(jniCalls.map { $0.0 }, ["g_video__preset_picture_mode"])
        XCTAssertEqual(jniCalls.first?.1, 64, "重触发后必须回到当前 FPS 子场景")
        let pictureWrites = await session.settingSetCalls
            .filter { $0.0 == "picture_mode" }
            .map { $0.1 }
        XCTAssertEqual(pictureWrites, ["14", "64"])
        let snap = await pipeline.snapshot
        XCTAssertEqual(snap.gamePreset, .fps)
    }

    func testCrosshairRetriggerUsesHDRGameModeWhenNoPresetIsActive() async throws {
        let session = FakeSession()
        await session.setConnected(legacyCapabilities())
        await session.setSettingsResponse([
            "picture_mode": "16",
            "picture_preset_scenario": "14",
        ])
        await session.setJniResponse([
            "g_video__picture_mode": "16",
            "g_video__preset_picture_mode": "14",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureCrosshairRetriggerDelay(0)
        await pipeline.refresh(.overview)
        let snap = await pipeline.snapshot
        XCTAssertEqual(snap.pictureMode, 15, "HDR 游戏主模式")
        XCTAssertNil(snap.gamePreset)

        try await pipeline.setCrosshair(1)

        let pictureWrites = await session.settingSetCalls
            .filter { $0.0 == "picture_mode" }
            .map { $0.1 }
        XCTAssertEqual(pictureWrites, ["18", "16"], "HDR 重触发的标准与游戏模式都必须留在 HDR 域")
        let jniCalls = await session.jniSetCalls.filter { $0.0 == "g_video__picture_mode" }
        XCTAssertEqual(jniCalls.first?.1, 16)
    }

    func testCrosshairHDRRetriggerNeverWritesSDRStandardMode() async throws {
        let session = FakeSession()
        await session.setConnected(legacyCapabilities())
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["picture_mode": "25", "picture_preset_scenario": "25"])
        await session.setJniResponse([
            "g_video__picture_mode": "25", "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureCrosshairRetriggerDelay(0)
        await pipeline.refresh(.overview)

        try await pipeline.setCrosshair(2)

        let modes = await session.settingSetCalls.filter { $0.0 == "picture_mode" }.map { $0.1 }
        XCTAssertEqual(modes, ["18", "25"], "HDR FPS 的刷新全程不得经过 SDR 原始模式 14")
        let jni = await session.jniSetCalls
        XCTAssertEqual(jni.filter { $0.0 == "g_video__preset_picture_mode" }.map { $0.1 }, [25])
        let crosshair = await pipeline.snapshot.crosshair
        XCTAssertEqual(crosshair, 2)
    }

    func testSetMode320WritesDoubleOnTupleAndVerifiesReadback() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "3",
            "g_video__freesync_switch": "1",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.refresh(.game)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertEqual(calls.map { $0.0 },
                       ["g_video__freesync_switch", "g_fusion_picture__hdmi_edid_version"],
                       "必须先写可变刷新、最后写 EDID")
        XCTAssertEqual(calls.map { $0.1 }, [3, 5])
        let snap = await pipeline.snapshot
        XCTAssertEqual(snap.mode320Hz, true)
        XCTAssertEqual(snap.freesync, true)
    }

    func testHDMI320OnlyUsesHDRSafeTargetAndWriteOrder() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        let vrrWrites = Array(calls.prefix(1))
        XCTAssertEqual(vrrWrites.map { $0.0 },
                       ["g_fusion_picture__hdmi_edid_version"],
                       "320Hz 开、FreeSync 关时 FS 已是 0，只需补写 EDID")
        XCTAssertEqual(vrrWrites.map { $0.1 }, [5],
                       "仅 320Hz 必须写 HDR 安全的 EDID 5，绝不写 FS 2")
        XCTAssertFalse(calls.contains {
            $0.0 == "g_video__freesync_switch" && $0.1 == 2
        }, "FS 2 会让固件把 EDID 规范化为 6，源端关闭 HDR")
        let snap = await pipeline.snapshot
        XCTAssertEqual(snap.mode320Hz, true)
        XCTAssertEqual(snap.freesync, false)
    }

    /// 已经是目标组合（含 (5,0)）时不做任何写入，避免多余热插拔重协商。
    func testHDMIAlreadySatisfiedVRRTargetWritesNothing() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "5",
            "g_video__freesync_switch": "0",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 200_000_000,
                                            intervalNanoseconds: 10_000_000)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertTrue(calls.isEmpty, "目标已达成时不得重复下发：\(calls)")
    }

    /// 旧版本留下的 (6,2) 语义上仍是“320Hz 开 + FreeSync 关”，
    /// 但 EDID 6 会让源端关闭 HDR，事务必须补写 EDID 5 修复。
    func testHDMIEDID6StateIsRepairedToHDRSafeTuple() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "6",
            "g_video__freesync_switch": "2",
            "g_video__picture_mode": "16",
            "g_video__preset_picture_mode": "16",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertEqual(Array(calls.prefix(2)).map { $0.0 },
                       ["g_video__freesync_switch", "g_fusion_picture__hdmi_edid_version"],
                       "先关 FS（落到 EDID 1），再补写 EDID 5，全程不写 EDID 6")
        XCTAssertEqual(Array(calls.prefix(2)).map { $0.1 }, [0, 5])
        let snap = await pipeline.snapshot
        XCTAssertEqual(snap.mode320Hz, true)
        XCTAssertEqual(snap.freesync, false)
    }

    func testVRRWriteRestoresActiveGamePresetAfterFirmwareSmartSwitch() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertEqual(Array(calls.prefix(1)).map { $0.0 },
                       ["g_fusion_picture__hdmi_edid_version"])
        XCTAssertTrue(calls.contains {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 25
        }, "固件 smart switch 重置后必须写回当前 FPS 子场景")
        XCTAssertFalse(calls.contains { $0.0 == "g_video__picture_mode" })
        let settings = await session.settingSetCalls
        XCTAssertTrue(settings.contains {
            $0.0 == "picture_preset_scenario" && $0.1 == "25"
        })
    }

    func testVRRWriteRestoresNonPresetPictureMode() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "18",
            "g_video__preset_picture_mode": "18",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertTrue(calls.contains {
            $0.0 == "g_video__picture_mode" && $0.1 == 18
        }, "HDR 标准等非预置模式应通过 picture_mode 写回")
        XCTAssertFalse(calls.contains { $0.0 == "g_video__preset_picture_mode" })
    }

    func testVRRRestorePrefersNonGamePictureRawOverStalePreset() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            // 主模式是 HDR 标准 18，preset 键残留旧的 25。
            "g_video__picture_mode": "18",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertTrue(calls.contains {
            $0.0 == "g_video__picture_mode" && $0.1 == 18
        }, "非游戏主模式必须用 picture_mode 恢复 18")
        XCTAssertFalse(calls.contains {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 25
        }, "陈旧的 preset 25 不能把标准模式拉回游戏")
    }

    func testPendingVRRPictureRestoreCancelledByPresetSwitch() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(300_000_000)

        try await pipeline.setMode320Hz(true)
        try await pipeline.setGamePreset(.rpg, isHDR: false)
        try await Task.sleep(for: .milliseconds(700))

        let calls = await session.jniSetCalls
        let switchIndex = calls.lastIndex {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 26
        }
        guard let switchIndex else {
            return XCTFail("切子场景写入缺失")
        }
        XCTAssertFalse(calls[(switchIndex + 1)...].contains {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 25
        }, "切子场景后，待执行的 25 补写必须作废")
    }

    func testPendingVRRPictureRestoreCancelledByModeSwitch() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(300_000_000)

        try await pipeline.setMode320Hz(true)
        try await pipeline.setPictureMode(22)
        try await Task.sleep(for: .milliseconds(700))

        let calls = await session.jniSetCalls
        let movieIndex = calls.lastIndex {
            $0.0 == "g_video__picture_mode" && $0.1 == 18
        }
        guard let movieIndex else {
            return XCTFail("HDR 标准模式写入缺失")
        }
        XCTAssertFalse(calls[(movieIndex + 1)...].contains {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 25
        }, "切 HDR 标准模式后，待执行的补写必须作废")
    }

    func testPendingVRRPictureRestoreCancelledByDisconnect() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(300_000_000)
        await pipeline.start()

        try await pipeline.setMode320Hz(true)
        await session.setDisconnected()
        try await Task.sleep(for: .milliseconds(700))

        let calls = await session.jniSetCalls
        let restoreCount = calls.filter {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 25
        }.count
        XCTAssertEqual(restoreCount, 1, "断链后不得继续补写模式")
    }

    private func makePausedVRRFixture(retry: UInt64 = 0) async -> (FakeSession, ControlPipeline) {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1", "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25", "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 1_000_000_000,
                                            intervalNanoseconds: 1_000_000)
        await pipeline.configureVRRPictureRestoreRetry(retry)
        return (session, pipeline)
    }

    func testPictureModeSignalReadCannotOvertakeNewerPreset() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        let paused = expectation(description: "old mode signal read")
        await session.pauseNextSignalRead(started: paused)
        let old = Task { try await pipeline.setPictureMode(22) }
        await fulfillment(of: [paused], timeout: 2)
        try await pipeline.setGamePreset(.rpg, isHDR: true)
        await session.releaseSignalRead()
        try await old.value

        let calls = await session.jniSetCalls
        XCTAssertEqual(calls.map { $0.0 }, ["g_video__preset_picture_mode"])
        XCTAssertEqual(calls.map { $0.1 }, [26], "较早的模式查询不能覆盖较新的 RPG 选择")
    }

    func testPresetSignalReadCannotOvertakeNewerMode() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        let paused = expectation(description: "old preset signal read")
        await session.pauseNextSignalRead(started: paused)
        let old = Task { try await pipeline.setGamePreset(.rpg, isHDR: true) }
        await fulfillment(of: [paused], timeout: 2)
        try await pipeline.setPictureMode(22)
        await session.releaseSignalRead()
        try await old.value

        let calls = await session.jniSetCalls
        XCTAssertEqual(calls.map { $0.0 }, ["g_video__picture_mode"])
        XCTAssertEqual(calls.map { $0.1 }, [18])
    }

    func testPictureModeAckCannotMirrorOverNewerPreset() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        let paused = expectation(description: "old mode JNI acknowledgement")
        await session.pauseNextJniWriteAck("g_video__picture_mode", started: paused)
        let old = Task { try await pipeline.setPictureMode(22) }
        await fulfillment(of: [paused], timeout: 2)
        try await pipeline.setGamePreset(.rpg, isHDR: true)
        await session.releaseJniWriteAck()
        try await old.value

        let settings = await session.settingSetCalls.filter { $0.0 == "picture_mode" }.map { $0.1 }
        XCTAssertEqual(settings, ["26"], "旧 JNI 已发送，但其迟到确认不能继续写旧 Settings 镜像")
    }

    func testPresetAckCannotMirrorOverNewerMode() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        let paused = expectation(description: "old preset JNI acknowledgement")
        await session.pauseNextJniWriteAck("g_video__preset_picture_mode", started: paused)
        let old = Task { try await pipeline.setGamePreset(.rpg, isHDR: true) }
        await fulfillment(of: [paused], timeout: 2)
        try await pipeline.setPictureMode(22)
        await session.releaseJniWriteAck()
        try await old.value

        let settings = await session.settingSetCalls.filter { $0.0 == "picture_mode" }.map { $0.1 }
        XCTAssertEqual(settings, ["18"])
    }

    func testCrosshairRestoreCannotOvertakeModeChangedDuringSignalRead() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        await session.setConnected(legacyCapabilities())
        await pipeline.configureCrosshairRetriggerDelay(0)
        await pipeline.refresh(.overview)
        let paused = expectation(description: "crosshair final signal read")
        await session.pauseNextSignalRead(started: paused, skipping: 1)
        let old = Task { try await pipeline.setCrosshair(2) }
        await fulfillment(of: [paused], timeout: 2)
        try await pipeline.setPictureMode(22)
        let before = await session.jniSetCalls.count
        await session.releaseSignalRead()
        try await old.value

        let after = await session.jniSetCalls.count
        XCTAssertEqual(after, before, "准星的迟到恢复不得把新标准模式改回游戏")
        let settings = await session.settingSetCalls.filter { $0.0 == "picture_mode" }.map { $0.1 }
        XCTAssertEqual(settings, ["18", "18"])
    }

    func testVRRPollingCannotRestoreOverNewerPictureMode() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        let paused = expectation(description: "VRR confirmation paused")
        await session.pauseNextJniRead(
            ["g_fusion_picture__hdmi_edid_version", "g_video__freesync_switch"], started: paused)
        let old = Task { try await pipeline.setMode320Hz(true) }
        await fulfillment(of: [paused], timeout: 2)

        try await pipeline.setPictureMode(22)
        await session.releaseJniRead()
        try await old.value

        let calls = await session.jniSetCalls
        XCTAssertEqual(calls.filter { $0.0 == "g_video__picture_mode" }.map { $0.1 }, [18])
        XCTAssertFalse(calls.contains { $0.0 == "g_video__preset_picture_mode" && $0.1 == 25 },
                       "旧 VRR 回读不得在用户切 HDR 标准后恢复 FPS25")
    }

    func testVRRPreflightCannotWriteAfterNewerModeRequest() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        let paused = expectation(description: "VRR initial state paused")
        await session.pauseNextJniRead([
            "g_fusion_picture__hdmi_edid_version", "g_video__freesync_switch",
            "g_video__picture_mode", "g_video__preset_picture_mode",
        ], started: paused)
        let old = Task { try await pipeline.setMode320Hz(true) }
        await fulfillment(of: [paused], timeout: 2)
        try await pipeline.setPictureMode(22)
        await session.releaseJniRead()
        try await old.value

        let calls = await session.jniSetCalls
        XCTAssertEqual(calls.map { $0.0 }, ["g_video__picture_mode"],
                       "准备阶段已失效的 VRR 不得迟到启动或写入硬件")
    }

    func testVRRMidWriteReadCannotResumeAfterNewerVRRRequest() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        let paused = expectation(description: "HDMI normalized EDID read paused")
        await session.pauseNextJniRead(["g_fusion_picture__hdmi_edid_version"], started: paused)
        let old = Task { try await pipeline.setFreesync(true) }
        await fulfillment(of: [paused], timeout: 2)
        try await pipeline.setVRR(mode320: false, freesync: false)
        await session.releaseJniRead()
        try await old.value

        let calls = await session.jniSetCalls
        XCTAssertEqual(calls.filter { $0.0 == "g_video__freesync_switch" }.map { $0.1 }, [1, 0])
        XCTAssertFalse(calls.contains { $0.0 == "g_fusion_picture__hdmi_edid_version" && $0.1 == 3 },
                       "旧 FS 请求在新双关事务后不得补写 EDID3")
    }

    func testCancelledVRRPollingStopsRestoreAndReleasesTransition() async throws {
        let (session, pipeline) = await makePausedVRRFixture()
        let log = EventLog()
        let stream = await pipeline.subscribeEvents()
        let consumer = Task { for await event in stream { await log.append(event) } }
        defer { consumer.cancel() }
        let paused = expectation(description: "cancel during readback")
        await session.pauseNextJniRead(
            ["g_fusion_picture__hdmi_edid_version", "g_video__freesync_switch"], started: paused)
        let old = Task { try await pipeline.setMode320Hz(true) }
        await fulfillment(of: [paused], timeout: 2)
        old.cancel()
        await session.releaseJniRead()
        _ = try? await old.value
        try await Task.sleep(for: .milliseconds(30))

        let calls = await session.jniSetCalls
        XCTAssertFalse(calls.contains { $0.0 == "g_video__preset_picture_mode" })
        let transitions = await log.values.compactMap { event -> Bool? in
            if case .vrrTransitionChanged(let active) = event { return active }
            return nil
        }
        XCTAssertEqual(transitions, [true, false], "取消必须释放自己的过渡态")
    }

    func testDelayedVRRSignalReadCannotRestoreAfterModeSwitch() async throws {
        let (session, pipeline) = await makePausedVRRFixture(retry: 100_000_000)
        try await pipeline.setMode320Hz(true)
        let paused = expectation(description: "delayed restore signal read paused")
        await session.pauseNextSignalRead(started: paused)
        await fulfillment(of: [paused], timeout: 2)
        try await pipeline.setPictureMode(22)
        await session.releaseSignalRead()
        try await Task.sleep(for: .milliseconds(100))

        let calls = await session.jniSetCalls
        guard let index = calls.lastIndex(where: { $0.0 == "g_video__picture_mode" && $0.1 == 18 }) else {
            return XCTFail("new HDR standard write missing")
        }
        XCTAssertFalse(calls.dropFirst(index + 1).contains { $0.0 == "g_video__preset_picture_mode" },
                       "已取消的补写在 video.info 返回后仍必须复核版本")
    }

    func testDelayedVRRSignalReadCannotRestoreAfterDisconnect() async throws {
        let (session, pipeline) = await makePausedVRRFixture(retry: 100_000_000)
        await pipeline.start()
        try await pipeline.setMode320Hz(true)
        let paused = expectation(description: "delayed restore signal read paused")
        await session.pauseNextSignalRead(started: paused)
        await fulfillment(of: [paused], timeout: 2)
        await session.setDisconnected()
        for _ in 0..<100 {
            if await pipeline.snapshot == .empty { break }
            await Task.yield()
        }
        let before = await session.jniSetCalls.count
        await session.releaseSignalRead()
        try await Task.sleep(for: .milliseconds(100))
        let after = await session.jniSetCalls.count
        XCTAssertEqual(after, before, "断链取消后不得在信号查询返回时继续写入")
    }

    func testOldImmediateRestoreCannotCancelNewTransactionRetry() async throws {
        let (session, pipeline) = await makePausedVRRFixture(retry: 100_000_000)
        let paused = expectation(description: "old immediate restore paused")
        await session.pauseNextSignalRead(started: paused)
        let old = Task { try await pipeline.setMode320Hz(true) }
        await fulfillment(of: [paused], timeout: 2)
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "5", "g_video__freesync_switch": "0",
            "g_video__picture_mode": "18", "g_video__preset_picture_mode": "18",
        ])
        try await pipeline.setMode320Hz(false)
        await session.releaseSignalRead()
        try await old.value
        try await Task.sleep(for: .milliseconds(250))

        let calls = await session.jniSetCalls
        XCTAssertFalse(calls.contains { $0.0 == "g_video__preset_picture_mode" && $0.1 == 25 })
        XCTAssertEqual(calls.filter { $0.0 == "g_video__picture_mode" && $0.1 == 18 }.count, 2,
                       "旧任务不能取消新事务的延迟模式补写")
    }

    func testVRRReadbackTimeoutSyncsToHardwareAndThrows() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setApplyJniWrites(false)
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 80_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.refresh(.game)

        do {
            try await pipeline.setMode320Hz(true)
            XCTFail("硬件未生效时必须抛错")
        } catch let error as ControlError {
            guard case .writeFailed = error else {
                return XCTFail("意外错误 \(error)")
            }
        }
        let snap = await pipeline.snapshot
        XCTAssertEqual(snap.mode320Hz, false, "超时后必须回到真实硬件读数")
        XCTAssertEqual(snap.freesync, false)
    }

    /// 过渡期内固件 smart switch 的 SDR 10 瞬态只更新快照，不得泄漏成模式/HDR 事件。
    func testVRRTransitionSuppressesTransientPictureModeEvents() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(300_000_000)
        await pipeline.refresh(.picture)

        let events = EventLog()
        let stream = await pipeline.subscribeEvents()
        let eventTask = Task { for await event in stream { await events.append(event) } }
        defer { eventTask.cancel() }

        try await pipeline.setMode320Hz(true)
        // 过渡期内模拟固件 smart switch 的瞬态：硬件读到 SDR 游戏 10。
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "5",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "10",
            "g_video__preset_picture_mode": "10",
        ])
        await pipeline.refresh(.picture)
        try await Task.sleep(for: .milliseconds(100))
        let during = await events.values
        let snapDuring = await pipeline.snapshot
        XCTAssertEqual(snapDuring.pictureMode, 4, "过渡期快照仍应跟随硬件读数")
        XCTAssertFalse(during.contains { event in
            if case .pictureModeChanged = event { return true }
            return false
        }, "过渡期不得发射画面模式变化事件")
        XCTAssertFalse(during.contains { event in
            if case .hdrChanged = event { return true }
            return false
        }, "过渡期不得发射 HDR 变化事件")

        // 过渡结束后，稳定模式切换仍应正常触发事件。
        try await Task.sleep(for: .milliseconds(500))
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "5",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        await pipeline.refresh(.picture)
        try await Task.sleep(for: .milliseconds(100))
        let after = await events.values
        let snapAfter = await pipeline.snapshot
        XCTAssertEqual(snapAfter.pictureMode, 15)
        XCTAssertTrue(after.contains { event in
            if case .pictureModeChanged(_, let newMode) = event { return newMode == 15 }
            return false
        }, "过渡结束后稳定模式变化必须恢复事件")
    }

    /// 补写窗口 > 0 时，2.5s 补写完成前不得提前刷新画面；完成后只做一次最终刷新。
    func testVRRFinalRefreshWaitsForRestoreRetry() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(300_000_000)

        try await pipeline.setMode320Hz(true)

        let pictureReads: () async -> Int = {
            await session.settingsReadKeys
                .filter { $0.contains("picture_mode") }
                .count
        }
        var count = await pictureReads()
        XCTAssertEqual(count, 0, "补写前不得触发画面刷新")
        try await Task.sleep(for: .milliseconds(150))
        count = await pictureReads()
        XCTAssertEqual(count, 0, "补写窗口内不得触发画面刷新")
        try await Task.sleep(for: .milliseconds(450))
        count = await pictureReads()
        XCTAssertEqual(count, 1, "补写完成后只做一次最终画面刷新")
    }

    func testVRRTransactionEmitsTransitionLifecycle() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(100_000_000)
        let events = EventLog()
        let stream = await pipeline.subscribeEvents()
        let eventTask = Task { for await event in stream { await events.append(event) } }
        defer { eventTask.cancel() }

        try await pipeline.setMode320Hz(true)
        try await Task.sleep(for: .milliseconds(300))

        let transitions = await events.values.compactMap { event -> Bool? in
            if case .vrrTransitionChanged(let active) = event { return active }
            return nil
        }
        XCTAssertEqual(transitions, [true, false], "过渡态必须先开、结束后关闭")
    }

    /// 信号域已从 HDR 变为 SDR 时，VRR 收尾绝不能把 HDR 原始值 25 写回。
    func testVRRSkipsRestoreWhenSignalDomainChangedToSDR() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertTrue(calls.contains { $0.0 == "g_fusion_picture__hdmi_edid_version" })
        XCTAssertFalse(calls.contains { $0.0 == "g_video__preset_picture_mode" },
                       "SDR 信号下不得写回 HDR 子场景 25")
        XCTAssertFalse(calls.contains { $0.0 == "g_video__picture_mode" },
                       "SDR 信号下不得写回 HDR 主模式")
    }

    /// 信号域已从 SDR 变为 HDR 时，同样不得把 SDR 原始值 64/10 写回。
    func testVRRSkipsRestoreWhenSignalDomainChangedToHDR() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "10",
            "g_video__preset_picture_mode": "64",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertFalse(calls.contains {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 64
        }, "HDR 信号下不得写回 SDR 子场景 64")
        XCTAssertFalse(calls.contains {
            $0.0 == "g_video__picture_mode" && $0.1 == 10
        }, "HDR 信号下不得写回 SDR 主模式 10")
    }

    /// 旧 Agent 不支持信号域读取时必须放弃恢复，不能无条件写回旧值。
    func testVRRSkipsRestoreWhenSignalDomainUnknown() async throws {
        let session = FakeSession()
        await session.setConnected()
        // videoSignalInfo 默认抛 unsupportedCapability。
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)

        try await pipeline.setMode320Hz(true)

        let calls = await session.jniSetCalls
        XCTAssertFalse(calls.contains { $0.0 == "g_video__preset_picture_mode" })
        XCTAssertFalse(calls.contains { $0.0 == "g_video__picture_mode" })
    }

    /// 物理 OSD 遗留的 (6,2) 必须能正常解码，并能按 HDR 安全目标修复。
    func testLegacyEDID6TupleDecodesAndRepairs() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_fusion_picture__hdmi_edid_version": "6",
            "g_video__freesync_switch": "2",
            "g_video__picture_mode": "16",
            "g_video__preset_picture_mode": "16",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.configureVRRPictureRestoreRetry(0)
        await pipeline.refresh(.game)

        var snap = await pipeline.snapshot
        XCTAssertEqual(snap.mode320Hz, true, "(6,2) 语义上仍是 320Hz 开")
        XCTAssertEqual(snap.freesync, false, "FS 2 语义上是关")

        try await pipeline.setFreesync(true)

        let calls = await session.jniSetCalls
        XCTAssertEqual(Array(calls.prefix(2)).map { $0.0 },
                       ["g_video__freesync_switch", "g_fusion_picture__hdmi_edid_version"])
        XCTAssertEqual(Array(calls.prefix(2)).map { $0.1 }, [3, 5])
        snap = await pipeline.snapshot
        XCTAssertEqual(snap.mode320Hz, true)
        XCTAssertEqual(snap.freesync, true)
    }

    /// 子场景写入必须以设备端真实信号域为准，不能信任调用方缓存的 isHDR。
    func testSetGamePresetUsesRealSignalDomainOverCachedHint() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        let pipeline = ControlPipeline(session: session)

        try await pipeline.setGamePreset(.fps, isHDR: true)

        let calls = await session.jniSetCalls
        XCTAssertTrue(calls.contains {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 64
        }, "SDR 信号必须下发 SDR FPS 64，而不是 HDR 25")
        XCTAssertFalse(calls.contains {
            $0.0 == "g_video__preset_picture_mode" && $0.1 == 25
        })
    }

    /// 信号域已变化时，直接切换跨域画面模式必须被拒绝。
    func testSetPictureModeRejectsCrossDomainMode() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        let pipeline = ControlPipeline(session: session)

        do {
            try await pipeline.setPictureMode(15) // HDR 游戏
            XCTFail("SDR 信号下写 HDR 模式必须被拒绝")
        } catch let error as ControlError {
            guard case .writeFailed = error else {
                return XCTFail("意外错误 \(error)")
            }
        }
        let calls = await session.jniSetCalls
        XCTAssertTrue(calls.isEmpty, "被拒绝时不得下发任何硬件写入")
    }

    /// 信号域与缓存不一致时，准星重触发不得强行切换/恢复旧域模式。
    func testCrosshairRetriggerSkippedWhenSignalDomainMismatch() async throws {
        let session = FakeSession()
        await session.setConnected(legacyCapabilities())
        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        await session.setJniResponse([
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureCrosshairRetriggerDelay(0)
        await pipeline.refresh(.game)

        try await pipeline.setCrosshair(1)

        let settings = await session.settingSetCalls
        XCTAssertFalse(settings.contains { $0.0 == "picture_mode" && $0.1 == "14" },
                       "域不一致时不得执行强制刷新")
        let calls = await session.jniSetCalls
        XCTAssertFalse(calls.contains { $0.0 == "g_video__preset_picture_mode" })
    }

    /// 三个画质刷新域都必须并入真实信号域，覆盖滞留的 HDR pictureMode。
    func testRefreshPublishesRealSignalDomainAcrossScopes() async throws {
        for scope in [RefreshScope.overview, .picture, .game] {
            let session = FakeSession()
            await session.setConnected()
            await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
            await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
            await session.setJniResponse([
                "g_video__picture_mode": "25",
                "g_video__preset_picture_mode": "25",
                "g_fusion_picture__hdmi_edid_version": "1",
                "g_video__freesync_switch": "0",
            ])
            let pipeline = ControlPipeline(session: session)

            await pipeline.refresh(scope)

            let snap = await pipeline.snapshot
            XCTAssertEqual(snap.signalIsHDR, false, "\(scope.rawValue)")
            XCTAssertFalse(snap.isHDR, "真实信号为 SDR 时不得沿用滞留的 HDR pictureMode")
            let calls = await session.videoSignalCalls
            XCTAssertEqual(calls, 1, "\(scope.rawValue)")
        }
    }

    /// 旧 Agent 未声明 videoSignal 时不得发起查询，也不能影响其它字段。
    func testRefreshSkipsSignalQueryForLegacyAgent() async throws {
        let session = FakeSession()
        await session.setConnected(MonitorCapabilities(versionCode: 10, jniRead: true,
                                                       jniWrite: true, videoSignal: false))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
        ])
        let pipeline = ControlPipeline(session: session)

        await pipeline.refresh(.picture)

        let snap = await pipeline.snapshot
        XCTAssertNil(snap.signalIsHDR)
        XCTAssertTrue(snap.isHDR, "无信号域读数时回退到 pictureMode")
        let calls = await session.videoSignalCalls
        XCTAssertEqual(calls, 0)
    }

    /// 跨域拒绝前必须把真实信号域写回快照，UI 才能立刻收敛。
    func testCrossDomainRejectionSyncsSignalDomainIntoSnapshot() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniResponse([
            "g_video__picture_mode": "10",
            "g_video__preset_picture_mode": "10",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.picture)
        var snap = await pipeline.snapshot
        XCTAssertTrue(snap.isHDR)
        XCTAssertEqual(snap.signalIsHDR, true)

        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        do {
            try await pipeline.setPictureMode(15) // HDR 游戏
            XCTFail("SDR 信号下写 HDR 模式必须被拒绝")
        } catch {}
        snap = await pipeline.snapshot
        XCTAssertEqual(snap.signalIsHDR, false)
        XCTAssertFalse(snap.isHDR)
    }

    func testDPVRRWriteIgnoresHDMICrossPortMirror() async throws {
        let session = FakeSession()
        await session.setConnected()
        await session.setSettingsResponse(["mitv.tvplayer.hdmi.last.source": "29"])
        await session.setJniResponse([
            "g_fusion_picture__dp_edid_version": "2",
            "g_video__dp_adaptive_sync": "0",
            // 非活动 HDMI 键在 DP 活动时可能被镜像；不得参与解码。
            "g_video__freesync_switch": "3",
            "g_fusion_picture__hdmi_edid_version": "1",
        ])
        let pipeline = ControlPipeline(session: session)
        await pipeline.configureVRRReadback(timeoutNanoseconds: 500_000_000,
                                            intervalNanoseconds: 10_000_000)
        await pipeline.refresh(.game)

        try await pipeline.setFreesync(true)

        let calls = await session.jniSetCalls
        XCTAssertEqual(calls.map { $0.0 },
                       ["g_video__dp_adaptive_sync"],
                       "DP 只写变化的键：EDID 已是 2，不再重复下发")
        XCTAssertEqual(calls.map { $0.1 }, [1])
        let snap = await pipeline.snapshot
        XCTAssertEqual(snap.freesync, true)
        XCTAssertEqual(snap.mode320Hz, false)
    }
}

private actor EventLog {
    private var items: [PipelineEvent] = []
    func append(_ event: PipelineEvent) { items.append(event) }
    var values: [PipelineEvent] { items }
}

private final class SnapshotLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MonitorSnapshot] = []

    func append(_ snapshot: MonitorSnapshot) {
        lock.lock()
        items.append(snapshot)
        lock.unlock()
    }

    var values: [MonitorSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
