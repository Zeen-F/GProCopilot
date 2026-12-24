import AppKit
import XCTest
@testable import GProCopilot

@MainActor
private final class RefreshTestWindow: NSWindow {
    override var canBecomeMain: Bool { true }
}

@MainActor
final class AppStateTests: XCTestCase {
    private func makeState(_ session: RecordingMonitorSession, now: @escaping () -> Date = Date.init) -> AppState {
        let name = "AppStateTests.\(UUID())"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return AppState(session: session, defaults: d, isMonitorAttached: { true }, now: now)
    }

    private func eventually(timeout: TimeInterval = 5,
                            _ condition: @escaping () async -> Bool,
                            file: StaticString = #filePath,
                            line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()), Date() < deadline { await Task.yield() }
        let result = await condition()
        XCTAssertTrue(result, file: file, line: line)
    }

    // MARK: - 跨域拒绝的 UI 收敛

    /// 快照滞留 HDR（pictureMode=15）、真实信号 SDR 时点击 HDR 标准：
    /// 必须零写入、错误可见，且快照收敛到 SDR 让按钮分组切回。
    func testSetModeCrossDomainFailureIsSurfacedAndConvergesToSDR() async {
        let session = RecordingMonitorSession()
        await session.setConnected(capabilities: MonitorCapabilities(
            versionCode: 10, jniRead: true, jniWrite: true, videoSignal: false))
        await session.setSettings(["mitv.tvplayer.hdmi.last.source": "23"])
        await session.setJniValues([
            "g_video__picture_mode": "25",
            "g_video__preset_picture_mode": "25",
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
        ])
        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        let state = makeState(session)
        await eventually { state.isConnected }
        state.onNativePageAppear(.picture)
        await eventually { state.snapshot.pictureMode == 15 }
        XCTAssertTrue(state.snapshot.isHDR, "前置条件：快照因滞留 pictureMode 认为 HDR")
        XCTAssertNil(state.snapshot.signalIsHDR)

        state.setMode(22) // HDR 标准

        await eventually { state.pictureModeErrorMessage != nil }
        XCTAssertFalse(state.snapshot.isHDR, "拒绝后必须收敛到真实 SDR 域")
        XCTAssertEqual(state.snapshot.signalIsHDR, false)
        let writes = await session.writes
        XCTAssertFalse(writes.contains { $0.hasPrefix("g_video__picture_mode") },
                       "跨域拒绝不得写入 picture_mode：\(writes)")
        XCTAssertFalse(writes.contains { $0.hasPrefix("picture_mode=") },
                       "跨域拒绝不得写入 picture_mode setting：\(writes)")
    }

    /// 游戏操作不能抹掉概览/显示页尚未处理的模式错误。
    func testGameOperationDoesNotClearPictureModeError() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        await session.setSettings(["mitv.tvplayer.hdmi.last.source": "29"])
        await session.setJniValues([
            "g_fusion_picture__dp_edid_version": "2",
            "g_video__dp_adaptive_sync": "0",
        ])
        let state = makeState(session)
        await eventually { state.isConnected }
        state.setMode(22)
        await eventually { state.pictureModeErrorMessage != nil }
        let error = state.pictureModeErrorMessage
        state.setFreesync(true)
        XCTAssertEqual(state.pictureModeErrorMessage, error)
    }

    func testScopedErrorsAreDismissibleAndEachEntryClearsOnlyItsOwnError() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        await session.setSettings(["mitv.tvplayer.hdmi.last.source": "29"])
        await session.setJniValues([
            "g_fusion_picture__dp_edid_version": "2", "g_video__dp_adaptive_sync": "0",
        ])
        await session.setFailWrites(true)
        let state = makeState(session)
        await eventually { state.isConnected }
        state.setMode(22)
        await eventually { state.pictureModeErrorMessage != nil }
        let pictureError = state.pictureModeErrorMessage
        state.setFreesync(true)
        await eventually { state.gameControlErrorMessage != nil }
        for action: () -> Void in [
            { state.setMode320(true) },
            { state.setFreesync(true) },
            { state.setGamePreset(.fps) },
        ] {
            action()
            XCTAssertNil(state.gameControlErrorMessage, "入口必须同步清空本页旧错误")
            XCTAssertEqual(state.pictureModeErrorMessage, pictureError)
            await eventually { state.gameControlErrorMessage != nil }
        }
        let gameError = state.gameControlErrorMessage
        state.setMode(22)
        XCTAssertNil(state.pictureModeErrorMessage)
        XCTAssertEqual(state.gameControlErrorMessage, gameError)
        await eventually { state.pictureModeErrorMessage != nil }
        state.dismissGameControlError()
        XCTAssertNil(state.gameControlErrorMessage)
        XCTAssertNotNil(state.pictureModeErrorMessage)
        state.dismissPictureModeError()
        XCTAssertNil(state.pictureModeErrorMessage)
    }

    func testAppStateRoutesRealSignalEventsToExplicitDimmingBinding() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = makeState(session)
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }
        state.hdrDimmingBindingEnabled = true
        await session.setVideoSignal(VideoSignalInfo(hdrType: 1, isHDR: true))
        await session.setJniValues(["g_video__picture_mode": "25", "g_video__vid_local_dimming": "0"])
        // 连接初始化可能仍有同 scope 刷新在飞行中；`refresh` 会去重返回，
        // 因此重试到快照真正进入目标域，再等待联动写入。
        await eventually {
            await state.pipeline.refresh(.picture)
            return await state.pipeline.snapshot.signalIsHDR == true
        }
        await eventually { await session.writes.contains("g_video__vid_local_dimming=3") }
        await session.setVideoSignal(VideoSignalInfo(hdrType: 0, isHDR: false))
        await session.setJniValues(["g_video__picture_mode": "64", "g_video__vid_local_dimming": "3"])
        await eventually {
            await state.pipeline.refresh(.picture)
            return await state.pipeline.snapshot.signalIsHDR == false
        }
        await eventually { await session.writes.contains("g_video__vid_local_dimming=0") }
    }

    // MARK: - 导航与页面分区

    func testSevenPagesPartitionAndDeepLinks() {
        XCTAssertEqual(NativePage.allCases.count, 7)
        XCTAssertEqual(NativePageSection.control.pages,
                       [.overview, .picture, .audio, .game, .light])
        XCTAssertEqual(NativePageSection.automation.pages, [.automation])
        XCTAssertEqual(NativePageSection.settings.pages, [.settings])
        XCTAssertEqual(Set(NativePage.allCases.filter(\.needsConnection)),
                       [.picture, .audio, .game, .light])
        XCTAssertNil(NativePage(rawValue: "sound"))
        XCTAssertEqual(NativePage.audio.title, "声音")

        let state = makeState(RecordingMonitorSession())
        state.navigate(to: .settings)
        XCTAssertEqual(state.activeNativePage, .settings)
        state.navigate(to: .automation)
        XCTAssertEqual(state.activeNativePage, .automation)
        // 未连接时，需要连接的页面立即回退到概览，而不是留下待消费请求。
        state.navigate(to: .audio)
        XCTAssertEqual(state.activeNativePage, .overview)
        state.navigate(to: .light)
        XCTAssertEqual(state.activeNativePage, .overview)
    }

    // MARK: - 刷新节流与生命周期

    func testPageAndActivationRefreshShareTwoSecondThrottle() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        var now = Date()
        let state = makeState(session, now: { now })
        await eventually { state.isConnected }
        state.onNativePageAppear(.light)
        await eventually { !state.loadingPages.contains("light") }
        var count = await session.reads.count
        XCTAssertEqual(count, 1)
        state.refreshActivePage()
        state.onNativePageAppear(.light)
        await Task.yield()
        count = await session.reads.count
        XCTAssertEqual(count, 1)
        now = now.addingTimeInterval(2)
        state.refreshActivePage()
        await eventually { !state.loadingPages.contains("light") }
        count = await session.reads.count
        XCTAssertEqual(count, 2)
    }

    func testAppAndMainWindowActivationNotificationsRefreshCurrentPage() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setSettings(["picture_contrast": "50"])
        var now = Date()
        let state = makeState(session, now: { now })
        await eventually { state.isConnected }
        state.onNativePageAppear(.picture)
        await eventually { state.snapshot.contrast == 50 && state.loadingPages.isEmpty }
        let window = RefreshTestWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                                       styleMask: [.titled], backing: .buffered, defer: true)
        for (notification, object, value) in [
            (NSApplication.didBecomeActiveNotification, NSApp as Any, 51),
            (NSWindow.didBecomeMainNotification, window as Any, 52),
        ] {
            await session.setSettings(["picture_contrast": String(value)])
            now = now.addingTimeInterval(2)
            let before = await session.reads.count
            NotificationCenter.default.post(name: notification, object: object)
            NotificationCenter.default.post(name: notification, object: object)
            await eventually { state.snapshot.contrast == value && state.loadingPages.isEmpty }
            let after = await session.reads.count
            XCTAssertEqual(after, before + 1)
        }
    }

    func testConnectionReadyAndDisplayEntryPopulateUsbCBindings() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setSystemSettings(["current_usb_c_type": "3", "current_usb_power_supply": "6"])
        var now = Date()
        let state = makeState(session, now: { now })
        await eventually { state.isConnected }
        state.connection.onConnected?()
        await eventually { state.snapshot.usbCType == 3 && state.snapshot.usbPowerSupply == 6 }
        XCTAssertEqual(state.usbCTypeBinding.wrappedValue, 3)
        XCTAssertEqual(state.usbPowerSupplyBinding.wrappedValue, 6)
        await eventually { state.loadingPages.isEmpty }

        await session.setSystemSettings(["current_usb_c_type": "4", "current_usb_power_supply": "7"])
        now = now.addingTimeInterval(3)
        state.onNativePageAppear(.picture)
        await eventually { state.snapshot.usbCType == 4 && state.snapshot.usbPowerSupply == 7 }
        XCTAssertEqual(state.usbCTypeBinding.wrappedValue, 4)
        XCTAssertEqual(state.usbPowerSupplyBinding.wrappedValue, 7)
    }

    func testConnectionWakeAndAttachmentRecoveryInvalidateFreshness() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = makeState(session)
        await eventually { state.isConnected }
        state.connection.onConnected?()
        await eventually { state.loadingPages.isEmpty }
        let reads = await session.reads
        XCTAssertTrue(reads.contains(MonitorHardwareSpec.overviewSettingsKeys))
        XCTAssertTrue(reads.contains(MonitorHardwareSpec.pictureSettingsKeys))
        let initialStateReads = await session.stateReads
        XCTAssertGreaterThanOrEqual(initialStateReads, 2)
        state.onNativePageAppear(.light)
        await eventually { state.loadingPages.isEmpty }
        let before = await session.reads.count
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await eventually { await session.reads.count > before }
        await eventually { state.loadingPages.isEmpty }
        let afterWake = await session.reads.count
        state.connection.onAttachmentChanged?(true)
        await eventually { await session.reads.count > afterWake }
    }

    func testTerminationLogIsWrittenBeforeNotificationReturns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let d = UserDefaults(suiteName: "TerminationTests.\(UUID())")!
        let logger = AppLogger(directory: dir)
        let state = AppState(session: RecordingMonitorSession(), defaults: d, logger: logger)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        let export = dir.appendingPathComponent("export.txt")
        try state.logger.exportLog(to: export)
        XCTAssertTrue(try String(contentsOf: export, encoding: .utf8).contains("[INFO] [App] 应用退出"))
    }

    func testRestoreLastConfirmedStateFailureLogsWarning() async throws {
        let suite = "AppStateTests.RestoreWarn.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        MonitorConnectionPreferences.save(SavedMonitor(
            host: "127.0.0.1", port: 39876, deviceId: "dev-1",
            model: "G Pro 27U 2026", adbSerial: nil,
            packageName: "com.silencelee.agent"
        ), to: defaults)
        DeviceControlStateStore(defaults: defaults).save(
            SavedDeviceControlState(backlight: 72, volume: 35, muted: true), for: "dev-1")

        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setDeviceState(MonitorDeviceState(volume: 20, muted: false, backlight: 30))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = AppLogger(directory: dir)
        let state = AppState(session: session, defaults: defaults,
                             isMonitorAttached: { true }, logger: logger)
        await eventually { state.isConnected }
        state.connection.onConnected?()
        let generation = state.connectionGeneration

        await session.setFailWrites(true)
        await state.restoreLastConfirmedStateIfNeeded(for: generation)

        let export = dir.appendingPathComponent("export.txt")
        try logger.exportLog(to: export)
        let log = try String(contentsOf: export, encoding: .utf8)
        XCTAssertTrue(log.contains("恢复上次背光失败") || log.contains("恢复上次音量失败"),
                      "自动恢复失败必须记录 WARN：\(log)")
    }

    func testFailedOptimisticLightChangesDoNotReplaceLastSuccessfulMode() async {
        for useUI in [false, true] {
            let session = RecordingMonitorSession()
            await session.setConnected()
            await session.setSettings(["atmosphere_light_switcher_pm2": "2"])
            let state = makeState(session)
            state.input.showHUD = { _, _, _ in }
            await eventually { state.isConnected }
            state.onNativePageAppear(.light)
            await eventually { state.snapshot.lightMode == 2 && state.loadingPages.isEmpty }
            await state.input.triggerCustomHotkey(.ambientLightToggle)
            await eventually { state.snapshot.lightMode == 4 }
            await session.holdLightWrites()
            await session.setFailWrites(true)
            let attempt = Task {
                if useUI { state.setLightMode(0) }
                else { await state.input.triggerCustomHotkey(.ambientLightCycle) }
            }
            await eventually { state.snapshot.lightMode == 0 }
            await session.releaseLightWrites()
            await attempt.value
            await eventually { state.snapshot.lightMode == 4 }
            await session.setFailWrites(false)
            await state.input.triggerCustomHotkey(.ambientLightToggle)
            await eventually { state.snapshot.lightMode != 4 }
            let modes = await session.writes.filter { $0.hasPrefix("light=") }
            XCTAssertEqual(modes, ["light=off", "light=solid"],
                           "failed \(useUI ? "UI" : "shortcut") write must not replace remembered mode")
        }
    }

    func testLightBindingsUIClampAndOptimisticSliderFailureRollback() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = makeState(session)
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }

        state.setLightIllumination(15)
        XCTAssertEqual(state.snapshot.lightIllumination, 14)
        state.setLightIllumination(1)
        XCTAssertEqual(state.snapshot.lightIllumination, 0)
        state.setLightIllumination(99)
        XCTAssertEqual(state.snapshot.lightIllumination, 14)

        state.lightModeBinding.wrappedValue = 0
        XCTAssertEqual(state.snapshot.lightMode, 0)
        state.lightColorTempBinding.wrappedValue = 2
        XCTAssertEqual(state.snapshot.lightColorTemp, 2)
        state.lightModeBinding.wrappedValue = 2
        XCTAssertEqual(state.snapshot.lightMode, 2)
        state.lightColorBinding.wrappedValue = 3
        XCTAssertEqual(state.snapshot.lightColorValue, 3)

        let failingSession = RecordingMonitorSession()
        await failingSession.setConnected()
        let failingState = makeState(failingSession)
        await eventually { failingState.isConnected && failingState.hasReceivedInitialSnapshot }
        await failingSession.setFailWrites(true)
        failingState.setPictureSlider(
            title: "对比度",
            value: 88,
            jniKey: nil,
            settingsKeys: ["picture_contrast"],
            debounceMs: 0)
        XCTAssertEqual(failingState.snapshot.contrast, 88)
        await eventually(timeout: 1) { failingState.snapshot.contrast == nil }
        failingState.setMonitorVolume(55)
        XCTAssertEqual(failingState.snapshot.volume, 55)
    }

    func testInvalidationDuringRefreshQueuesOneFreshRead() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setSettings(["atmosphere_light_switcher_pm2": "2"])
        await session.holdSettingsReads()
        let state = makeState(session)
        await eventually { state.isConnected }
        state.onNativePageAppear(.light)
        await eventually { await session.reads.count == 1 }
        await session.setSettings(["atmosphere_light_switcher_pm2": "3"])
        state.connection.onAttachmentChanged?(true)
        state.connection.onAttachmentChanged?(true)
        await session.releaseSettingsReads()
        await eventually { state.snapshot.lightMode == 3 && state.loadingPages.isEmpty }
        let reads = await session.reads.count
        XCTAssertEqual(reads, 2)
        state.refreshActivePage()
        await Task.yield()
        let after = await session.reads.count
        XCTAssertEqual(after, 2)
    }

    // MARK: - 视图桥接策略与常量

    func testUIBridgePoliciesAndMappings() {
        // settings 与 JNI 同域（MTK）：2 = 标准，3 = 暖色，0 = 自定义。
        XCTAssertEqual(MonitorHardwareSpec.uiColorTemp(fromSettingsValue: "2"), "1")
        XCTAssertEqual(MonitorHardwareSpec.uiColorTemp(fromSettingsValue: "3"), "2")
        XCTAssertEqual(MonitorHardwareSpec.uiColorTemp(fromSettingsValue: "0"), "3")
        XCTAssertEqual(MonitorHardwareSpec.uiColorTemp(fromSettingsValue: "8"), "8")
        XCTAssertEqual(MonitorHardwareSpec.settingsColorTempValue(fromUI: 1), "2")
        XCTAssertEqual(MonitorHardwareSpec.settingsColorTempValue(fromUI: 3), "0")
        XCTAssertEqual(MonitorHardwareSpec.settingsColorTempValue(fromUI: 8), "6")

        XCTAssertEqual(MonitorBrightnessResolver.resolve(sync: 42, current: 50, lastKnown: 30, syncEnabled: true), 42)
        XCTAssertEqual(MonitorBrightnessResolver.resolve(sync: 42, current: 50, lastKnown: 30, syncEnabled: false), 50)
        XCTAssertEqual(MonitorBrightnessResolver.resolve(sync: nil, current: 50, lastKnown: 30, syncEnabled: true), 50)
        XCTAssertEqual(MonitorBrightnessResolver.resolve(sync: nil, current: nil, lastKnown: 30, syncEnabled: false), 30)
        XCTAssertEqual(MonitorBrightnessResolver.resolve(sync: nil, current: 0, lastKnown: 30, syncEnabled: false), 30)
        XCTAssertNil(MonitorBrightnessResolver.resolve(sync: nil, current: nil, lastKnown: nil, syncEnabled: false))
        XCTAssertNil(MonitorBrightnessResolver.resolve(sync: nil, current: nil, lastKnown: 120, syncEnabled: false))
        XCTAssertNil(MonitorBrightnessResolver.resolve(sync: nil, current: 0, lastKnown: nil, syncEnabled: false))

        XCTAssertEqual(NativeUIPreferences.defaultDisplayName, MonitorModelRegistry.unknownDisplayName)
        XCTAssertTrue(BuiltinBrightnessPolling.shouldPoll(isActive: true, hasVisibleWindow: false))
        XCTAssertTrue(BuiltinBrightnessPolling.shouldPoll(isActive: false, hasVisibleWindow: true))
        XCTAssertFalse(BuiltinBrightnessPolling.shouldPoll(isActive: false, hasVisibleWindow: false))

        XCTAssertTrue(BrightnessPublish.changed(old: nil, new: 0.5))
        XCTAssertFalse(BrightnessPublish.changed(old: 0.5, new: 0.5001, epsilon: 0.001))
        XCTAssertTrue(BrightnessPublish.changed(old: 0.5, new: 0.6))

        XCTAssertTrue(MonitorHardwareSpec.overviewSettingsKeys.contains("picture_mode"))
        XCTAssertTrue(MonitorHardwareSpec.overviewSettingsKeys.contains("mitv.tvplayer.hdmi.last.source"))
    }

    func testSystemHDRToggleDebounceFailureAndDelayedRefresh() async throws {
        final class FakeHDRBackend: SystemHDRBackend, @unchecked Sendable {
            var state = SystemHDRState(isSupported: true, isEnabled: false)
            var nextSetResult = true
            var setCalls: [Bool] = []

            @MainActor func queryState(for displayID: CGDirectDisplayID) -> SystemHDRState { state }
            @MainActor func setEnabled(_ enabled: Bool, for displayID: CGDirectDisplayID) -> Bool {
                setCalls.append(enabled)
                if nextSetResult {
                    state = SystemHDRState(isSupported: true, isEnabled: enabled)
                }
                return nextSetResult
            }
        }

        let suite = "AppStateTests.HDR.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let session = RecordingMonitorSession()
        await session.setConnected()
        let backend = FakeHDRBackend()
        let controller = DisplayHDRController(backend: backend, isBuiltinDisplay: { $0 == 1 })
        let state = AppState(
            session: session,
            defaults: defaults,
            isMonitorAttached: { true },
            hdrController: controller,
            externalDisplayIDProvider: { 2 },
            hdrRenegotiationDelay: .milliseconds(60),
            hdrScreenChangeSettleDelay: .milliseconds(40)
        )
        await eventually { state.isConnected }
        let readsBefore = await session.reads.count

        XCTAssertTrue(state.canToggleSystemHDR)
        XCTAssertFalse(state.isHDRToggling)

        // 1. 切换失败：立即解锁，不触发无效刷新
        backend.nextSetResult = false
        state.setSystemHDREnabled(true)
        XCTAssertFalse(state.isHDRToggling)
        XCTAssertFalse(state.systemHDRState.isEnabled)
        XCTAssertEqual(backend.setCalls, [true])
        try await Task.sleep(for: .milliseconds(80))
        let readsAfterFail = await session.reads.count
        XCTAssertEqual(readsAfterFail, readsBefore)

        // 2. 切换成功：锁定期间忽略重入，延迟后自动刷新并解除锁定
        backend.nextSetResult = true
        state.setSystemHDREnabled(true)
        XCTAssertTrue(state.isHDRToggling)
        XCTAssertTrue(state.systemHDRState.isEnabled)

        // 重入调用必须被忽略
        state.setSystemHDREnabled(false)
        XCTAssertEqual(backend.setCalls, [true, true])

        await eventually { !state.isHDRToggling && state.loadingPages.isEmpty }
        let readsAfterSuccess = await session.reads.count
        XCTAssertGreaterThan(readsAfterSuccess, readsAfterFail)
    }

    func testConnectionRestorePlanCoversAllFourConflictGuards() {
        let saved = SavedDeviceControlState(backlight: 65, volume: 40, muted: false)
        let current = SavedDeviceControlState(backlight: 30, volume: 20, muted: true)

        // 1. 正常恢复全部差异字段
        let full = ConnectionRestorePlan.resolve(
            restoreOnConnect: true, isConnected: true,
            saved: saved, current: current,
            brightnessSyncActive: false, skipBacklightForProfile: false
        )
        XCTAssertEqual(full, ConnectionRestorePlan(targetBacklight: 65, targetVolume: 40, targetMuted: false))

        // 2. 开启亮度跟随 -> 跳过背光，仅恢复音量与静音
        let syncOn = ConnectionRestorePlan.resolve(
            restoreOnConnect: true, isConnected: true,
            saved: saved, current: current,
            brightnessSyncActive: true, skipBacklightForProfile: false
        )
        XCTAssertNil(syncOn.targetBacklight)
        XCTAssertEqual(syncOn.targetVolume, 40)
        XCTAssertEqual(syncOn.targetMuted, false)

        // 3. 定时预设激活 -> 跳过背光
        let profileActive = ConnectionRestorePlan.resolve(
            restoreOnConnect: true, isConnected: true,
            saved: saved, current: current,
            brightnessSyncActive: false, skipBacklightForProfile: true
        )
        XCTAssertNil(profileActive.targetBacklight)
        XCTAssertEqual(profileActive.targetVolume, 40)

        // 4. 未连接或关闭总开关 -> 跳过全部
        XCTAssertTrue(ConnectionRestorePlan.resolve(
            restoreOnConnect: true, isConnected: false,
            saved: saved, current: current,
            brightnessSyncActive: false, skipBacklightForProfile: false
        ).isEmpty)
        XCTAssertTrue(ConnectionRestorePlan.resolve(
            restoreOnConnect: false, isConnected: true,
            saved: saved, current: current,
            brightnessSyncActive: false, skipBacklightForProfile: false
        ).isEmpty)

        // 已静音时跳过可能解静音的音量写入。
        let mutedSaved = SavedDeviceControlState(backlight: 65, volume: 40, muted: true)
        let unmutedCurrent = SavedDeviceControlState(backlight: 65, volume: 20, muted: false)
        let mutedPlan = ConnectionRestorePlan.resolve(
            restoreOnConnect: true, isConnected: true,
            saved: mutedSaved, current: unmutedCurrent,
            brightnessSyncActive: false, skipBacklightForProfile: false,
            volumeSetMayUnmute: true
        )
        XCTAssertNil(mutedPlan.targetBacklight) // 与当前一致，幂等跳过
        XCTAssertNil(mutedPlan.targetVolume)    // 防爆音跳过
        XCTAssertEqual(mutedPlan.targetMuted, true)
    }

    func testConnectionAutoRestoreRunsOncePerConnectionAndRespectsMuteSafety() async {
        let suite = "AppStateTests.Restore.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let savedMonitor = SavedMonitor(
            host: "127.0.0.1",
            port: 39876,
            deviceId: "dev-1",
            model: "G Pro 27U 2026",
            adbSerial: nil,
            packageName: "com.silencelee.agent"
        )
        MonitorConnectionPreferences.save(savedMonitor, to: defaults)

        let store = DeviceControlStateStore(defaults: defaults)
        store.save(SavedDeviceControlState(backlight: 72, volume: 35, muted: true), for: "dev-1")

        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = AppState(session: session, defaults: defaults, isMonitorAttached: { true })
        await eventually { state.isConnected }
        XCTAssertTrue(state.restoreOnConnect)

        // 触发一次连接恢复：应只恢复背光与静音（不发 volume=35 防爆音）
        state.connection.onConnected?()
        await eventually {
            let writes = await session.writes
            return writes.contains("mute=true") && writes.contains(where: { $0.hasPrefix("backlight=72") || $0.hasPrefix("ramp=72") })
        }
        let writesAfterConnect = await session.writes
        XCTAssertFalse(writesAfterConnect.contains(where: { $0.hasPrefix("volume=") }))
        XCTAssertTrue(writesAfterConnect.allSatisfy {
            $0.hasPrefix("backlight=") || $0.hasPrefix("ramp=") || $0.hasPrefix("mute=")
        }, "未配置方案/绑定时连接初始化只能恢复音量、背光、静音，不得写入模式/EDID：\(writesAfterConnect)")

        // 切页与刷新不触发重复恢复。
        let countBeforeSwitch = writesAfterConnect.count
        state.onNativePageAppear(.picture)
        await eventually { state.loadingPages.isEmpty }
        let countAfterSwitch = await session.writes.count
        XCTAssertEqual(countAfterSwitch, countBeforeSwitch)
    }

    func testConnectionRestoreAbortsWritesWhenGenerationAdvancesDuringFetchState() async {
        let suite = "AppStateTests.Generation.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        MonitorConnectionPreferences.save(SavedMonitor(
            host: "127.0.0.1", port: 39876, deviceId: "dev-1",
            model: "G Pro 27U 2026", adbSerial: nil,
            packageName: "com.silencelee.agent"
        ), to: defaults)
        let store = DeviceControlStateStore(defaults: defaults)
        store.save(SavedDeviceControlState(backlight: 72, volume: 35, muted: true), for: "dev-1")

        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setDeviceState(MonitorDeviceState(volume: 20, muted: false, backlight: 30))
        let state = AppState(session: session, defaults: defaults, isMonitorAttached: { true })
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }

        await session.holdFetchStateResponses()
        let readsBefore = await session.stateReads
        state.connection.onConnected?()
        let generation = state.connectionGeneration
        let restoreTask = Task { await state.restoreLastConfirmedStateIfNeeded(for: generation) }
        try? await Task.sleep(for: .milliseconds(80))
        let fetchReached = await session.stateReads > readsBefore
        XCTAssertTrue(fetchReached, "连接初始化应进入 fetchState 等待点")

        await state.connection.forgetSavedMonitor()
        await session.releaseFetchStateResponses()
        await restoreTask.value
        try? await Task.sleep(for: .milliseconds(50))

        let writes = await session.writes
        XCTAssertFalse(writes.contains { $0.hasPrefix("ramp=") || $0.hasPrefix("backlight=") },
                       "fetchState 期间代际推进后不得继续写背光：\(writes)")
        XCTAssertFalse(writes.contains { $0.hasPrefix("volume=") },
                       "fetchState 期间代际推进后不得继续写音量：\(writes)")
        XCTAssertFalse(writes.contains { $0.hasPrefix("mute=") },
                       "fetchState 期间代际推进后不得继续写静音：\(writes)")
    }

    func testConfirmedVolumePersistsWithoutSnapshotChange() async throws {
        let suite = "AppStateTests.Persist.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        MonitorConnectionPreferences.save(SavedMonitor(
            host: "127.0.0.1", port: 39876, deviceId: "dev-1",
            model: "G Pro 27U 2026", adbSerial: nil,
            packageName: "com.silencelee.agent"
        ), to: defaults)
        let store = DeviceControlStateStore(defaults: defaults)
        store.save(SavedDeviceControlState(backlight: 60, volume: 40, muted: false), for: "dev-1")

        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = AppState(session: session, defaults: defaults, isMonitorAttached: { true },
                             persistStateDebounce: .milliseconds(20))
        await eventually { state.isConnected }
        state.connection.onConnected?()
        await eventually { state.snapshot.volume == 40 }
        await eventually(timeout: 1) { store.load(deviceId: "dev-1")?.volume == 40 }

        await session.holdVolumeWrites()
        let write = Task { try await state.pipeline.setVolume(77, debounceMs: 0) }
        await session.waitForVolumeWrite()
        await eventually { state.snapshot.volume == 77 }
        // 等待超过 20ms 持久化去抖窗口，确认未确认音量不会落盘。
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(store.load(deviceId: "dev-1")?.volume, 40,
                       "尚未确认的乐观音量不应覆盖已确认状态")

        await session.completeVolumeWrite()
        try? await write.value
        await eventually(timeout: 1) { store.load(deviceId: "dev-1")?.volume == 77 }
        XCTAssertEqual(store.load(deviceId: "dev-1")?.volume, 77,
                       "写入确认后应持久化最新音量")
    }

    func testConnectionInitializationPreservesSavedRestoreTarget() async throws {
        let suite = "AppStateTests.InitRestore.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        MonitorConnectionPreferences.save(SavedMonitor(
            host: "127.0.0.1", port: 39876, deviceId: "dev-1",
            model: "G Pro 27U 2026", adbSerial: nil,
            packageName: "com.silencelee.agent"
        ), to: defaults)
        let store = DeviceControlStateStore(defaults: defaults)
        store.save(SavedDeviceControlState(backlight: nil, volume: 35, muted: false), for: "dev-1")

        let profile = DisplayProfile(id: "p1", name: "定时", settings: DisplayProfileSettings(
            pictureMode: 14, lightSensor: false, backlight: nil,
            brightness: 50, contrast: 60, saturation: 50, hue: 50, sharpness: 20,
            colorTemp: 1, rgbGains: nil, localDimming: 2,
            dynamicDefinition: 1, responseTime: 2, colorSpace: 6,
            hdrToneMapping: nil, freesync: nil
        ))
        var config = DisplayProfileStoreConfig()
        config.profiles = [profile]
        config.rules = [ProfileScheduleRule(
            id: "r1", profileID: "p1",
            window: ProfileScheduleWindow(startMinute: 0, endMinute: 1439)
        )]
        try DisplayProfileStore(defaults: defaults).save(config)

        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setDeviceState(MonitorDeviceState(volume: 80, muted: false, backlight: 60))
        let state = AppState(session: session, defaults: defaults, isMonitorAttached: { true },
                             profileVerifyDelay: .milliseconds(20),
                             persistStateDebounce: .milliseconds(20))
        await eventually { state.isConnected }
        state.connection.onConnected?()
        await eventually { state.presets.isBusy }

        await eventually(timeout: 2) {
            guard !state.presets.isBusy else { return false }
            let writes = await session.writes
            return writes.contains("volume=35")
                && store.load(deviceId: "dev-1")?.volume == 35
        }
        let writes = await session.writes
        XCTAssertTrue(writes.contains("volume=35"),
                      "初始化期间的刷新不能覆盖保存的目标音量：\(writes)")
        XCTAssertEqual(store.load(deviceId: "dev-1")?.volume, 35,
                       "初始化完成前刷新读到的 80 不应持久化")
    }

    // MARK: - 纯网络控制

    func testMonitorControlAllowedOverNetworkWithoutLocalAttachment() async {
        let suite = "AppStateTests.NetworkOnly.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = AppState(session: session, defaults: defaults,
                             isMonitorAttached: { false })
        await eventually { state.isConnected }

        XCTAssertTrue(state.monitorControlAllowed,
                      "只要 TCP 已连接就应允许显示器控制，不要求线缆挂载")
        XCTAssertTrue(state.canSwitchSource)
        XCTAssertTrue(state.isConnected && !state.isMonitorAttachedToMac)

        state.setMonitorVolume(35)
        await eventually { await session.writes.contains("volume=35") }
    }

    // MARK: - 背光拖动期间的状态隔离

    func testLiveBacklightDragDoesNotUpdateSnapshotUntilCommit() async {
        let suite = "AppStateTests.LiveDrag.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = AppState(session: session, defaults: defaults, isMonitorAttached: { true })
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }

        state.beginMonitorBacklightDrag()
        state.setPictureSlider(
            title: "背光", value: 55,
            jniKey: "g_disp__disp_back_light",
            settingsKeys: ["picture_backlight", "xiaomi_picture_backlight"],
            rampDurationMs: 0, debounceMs: 0, live: true)
        await eventually { await session.writes.contains("backlight=55") }
        XCTAssertNil(state.snapshot.backlight,
                     "拖动直写期间不应广播全局快照")

        state.endMonitorBacklightDrag()
        state.setPictureSlider(
            title: "背光", value: 55,
            jniKey: "g_disp__disp_back_light",
            settingsKeys: ["picture_backlight", "xiaomi_picture_backlight"],
            rampDurationMs: 0, debounceMs: 0)
        XCTAssertEqual(state.snapshot.backlight, 55,
                       "松手提交时应立即更新全局快照")
    }

    func testOfflineDisplayNameUsesPersistedSaleModelName() async {
        let suite = "AppStateTests.OfflineSaleName.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        MonitorConnectionPreferences.save(SavedMonitor(
            host: "192.0.2.60",
            port: 39876,
            deviceId: String(repeating: "ab", count: 16),
            model: "MiTV-MFFU1",
            adbSerial: nil,
            packageName: AgentIdentity.package,
            profile: nil,
            saleModelName: "G Pro 32U 2026"), to: defaults)

        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             isMonitorAttached: { false })
        await eventually { state.hasReceivedInitialSnapshot }
        XCTAssertEqual(state.displayName, "G Pro 32U 2026")
    }

    func testOfflineDisplayNamePrefersIdentifiedEDIDProfileOverSaleName() async {
        let suite = "AppStateTests.OfflineEDIDPriority.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        MonitorConnectionPreferences.save(SavedMonitor(
            host: "192.0.2.61",
            port: 39876,
            deviceId: String(repeating: "ac", count: 16),
            model: "MiTV-MFFU1",
            adbSerial: nil,
            packageName: AgentIdentity.package,
            profile: MonitorProfile.make(from: .available(MonitorEDIDIdentity(
                manufacturer: "XMI",
                productID: 0x3009,
                productName: "Mi Monitor",
                edidUUID: "test-uuid"))),
            saleModelName: "G Pro 32U 2026"), to: defaults)

        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             isMonitorAttached: { false })
        await eventually { state.hasReceivedInitialSnapshot }
        XCTAssertEqual(state.displayName, "G Pro 27U 2026")
    }

    // MARK: - 音量拖动期间的状态隔离

    func testUnmuteFromZeroVolumeDoesNotOptimisticallyShowZero() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setDeviceState(MonitorDeviceState(volume: 0, muted: true, backlight: 60))
        await session.setMuteResponse(
            MonitorDeviceState(volume: 40, muted: false, backlight: nil))
        let state = makeState(session)
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }
        state.refreshMonitorVolume()
        await eventually { state.snapshot.volume == 0 && state.snapshot.muted == true }

        state.setMonitorMuted(false)

        XCTAssertEqual(state.snapshot.muted, true,
                       "volume == 0 取消静音不得抢先乐观把 muted 设为 false 展示 0")
        XCTAssertEqual(state.snapshot.volume, 0)
        await eventually { state.snapshot.muted == false && state.snapshot.volume == 40 }
        XCTAssertEqual(state.snapshot.volume, 40)
    }

    func testLiveVolumeDragDoesNotUpdateSnapshotAndIgnoresDeviceBroadcast() async {
        let suite = "AppStateTests.LiveVolumeDrag.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = AppState(session: session, defaults: defaults, isMonitorAttached: { true })
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }
        state.refreshMonitorVolume()
        await eventually { state.snapshot.volume == 40 }

        state.beginMonitorVolumeDrag()
        await session.emitDeviceState(MonitorDeviceState(volume: 20, muted: false, backlight: nil))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(state.snapshot.volume, 40,
                       "拖动期间外部设备广播不应覆盖全局快照")

        state.setMonitorVolume(55, live: true)
        await eventually { await session.writes.contains("volume=55") }
        XCTAssertEqual(state.snapshot.volume, 40,
                       "live 拖动直写期间不应广播全局快照")

        state.endMonitorVolumeDrag()
        state.setMonitorVolume(55)
        XCTAssertEqual(state.snapshot.volume, 55,
                       "松手提交时应立即更新全局快照")
        await eventually { state.snapshot.volume == 55 }
    }

    func testVolumeDragDisconnectResetsIsolationAndSnapshotResumesAfterReconnect() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = makeState(session)
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }
        state.refreshMonitorVolume()
        await eventually { state.snapshot.volume == 40 }

        state.beginMonitorVolumeDrag()
        await session.setConnected(false)
        await eventually { !state.isConnected }

        await session.setConnected(true)
        await eventually { state.isConnected }
        await session.emitDeviceState(MonitorDeviceState(volume: 33, muted: false, backlight: nil))
        await eventually { state.snapshot.volume == 33 }
    }

    func testEndVolumeDragSyncsLatestPipelineSnapshot() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = makeState(session)
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }
        state.refreshMonitorVolume()
        await eventually { state.snapshot.volume == 40 }

        state.beginMonitorVolumeDrag()
        state.setMonitorVolume(55, live: true)
        await eventually { await session.writes.contains("volume=55") }
        XCTAssertEqual(state.snapshot.volume, 40,
                       "live 拖动期间全局快照应保持旧值")

        state.endMonitorVolumeDrag()
        await eventually { state.snapshot.volume == 55 }
    }

    func testBacklightDragDisconnectResetsIsolationAndSnapshotResumesAfterReconnect() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = makeState(session)
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }
        state.refreshPage("overview")
        await eventually { state.snapshot.backlight == 60 }

        state.beginMonitorBacklightDrag()
        await session.setConnected(false)
        await eventually { !state.isConnected }

        await session.setConnected(true)
        await eventually { state.isConnected }
        await session.emitDeviceState(MonitorDeviceState(volume: nil, muted: nil, backlight: 42))
        await eventually { state.snapshot.backlight == 42 }
    }

    func testEndBacklightDragSyncsLatestPipelineSnapshot() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let state = makeState(session)
        await eventually { state.isConnected && state.hasReceivedInitialSnapshot }
        state.refreshPage("overview")
        await eventually { state.snapshot.backlight == 60 }

        state.beginMonitorBacklightDrag()
        state.setPictureSlider(
            title: "背光",
            value: 72,
            jniKey: "g_disp__disp_back_light",
            settingsKeys: ["picture_backlight", "xiaomi_picture_backlight"],
            live: true)
        await eventually { await session.writes.contains("backlight=72") }
        XCTAssertEqual(state.snapshot.backlight, 60,
                       "live 拖动期间全局快照应保持旧值")

        state.endMonitorBacklightDrag()
        await eventually { state.snapshot.backlight == 72 }
    }

    // MARK: - 游戏子场景与事务级写入

    func testGamePresetSelectionOnlyHighlightsInGameAndSwitchesDirectly() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setSettings([
            "mitv.tvplayer.hdmi.last.source": "29",
            "picture_mode": "14",
            "picture_preset_scenario": "14",
        ])
        await session.setJniValues([
            "g_video__picture_mode": "14",
            "g_video__preset_picture_mode": "14",
            "g_fusion_picture__dp_edid_version": "2",
            "g_video__dp_adaptive_sync": "0",
        ])
        let state = makeState(session)
        await eventually { state.isConnected }
        state.onNativePageAppear(.game)
        await eventually { state.snapshot.pictureMode != nil }
        XCTAssertNil(state.snapshot.gamePreset, "非游戏模式不应高亮任何子模式")

        state.setGamePreset(.rpg)
        await eventually { await session.writes.contains("g_video__preset_picture_mode=65") }
        await eventually { state.snapshot.gamePreset == .rpg }
        XCTAssertEqual(state.snapshot.pictureMode, 4,
                       "概览页仍应归类为游戏主模式")
    }

    func testGamePresetHighlightsActivePresetWhenInGameMode() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setSettings([
            "mitv.tvplayer.hdmi.last.source": "23",
            "picture_mode": "64",
            "picture_preset_scenario": "64",
        ])
        await session.setJniValues([
            "g_video__picture_mode": "64",
            "g_video__preset_picture_mode": "64",
            "g_fusion_picture__hdmi_edid_version": "1",
            "g_video__freesync_switch": "0",
        ])
        let state = makeState(session)
        await eventually { state.isConnected }
        state.onNativePageAppear(.game)
        await eventually { state.snapshot.gamePreset == .fps }
        XCTAssertEqual(state.snapshot.pictureMode, 4,
                       "概览页仍归入游戏主模式")
    }

    func testFailedFreesyncWriteSurfacesGameError() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setSettings([
            "mitv.tvplayer.hdmi.last.source": "29",
            "picture_mode": "14",
            "picture_preset_scenario": "14",
        ])
        await session.setJniValues([
            "g_video__picture_mode": "14",
            "g_video__preset_picture_mode": "14",
            "g_fusion_picture__dp_edid_version": "2",
            "g_video__dp_adaptive_sync": "0",
        ])
        await session.setFailWrites(true)
        let state = makeState(session)
        await eventually { state.isConnected }
        state.onNativePageAppear(.game)
        await eventually { state.snapshot.pictureMode != nil }

        state.setFreesync(true)

        await eventually { state.gameControlErrorMessage != nil }
        XCTAssertNil(state.pictureModeErrorMessage)
    }

    // MARK: - 日志导出反馈生命周期与防竞态

    func testLogExportSuccessAutoDismissesAfterDelay() async throws {
        let sleeper = ExportDismissSleepController()
        let (state, successURL, _) = makeLogExportTestState(sleeper: sleeper)

        await state.exportLogReport(to: successURL)
        XCTAssertFalse(state.isExportingLogReport)
        XCTAssertEqual(state.lastLogExportURL, successURL)
        XCTAssertNil(state.logExportError)

        await sleeper.waitForSleep(1)
        XCTAssertEqual(sleeper.recordedDelays, [8_000_000_000])
        XCTAssertEqual(state.lastLogExportURL, successURL, "延时未到前成功提示必须保持可见")

        sleeper.resume(1)
        await eventually {
            !state.isExportingLogReport
                && state.lastLogExportURL == nil
                && state.logExportError == nil
        }
    }

    func testLogExportRevealClearDismissesImmediatelyAndOldTimerIsInert() async throws {
        let sleeper = ExportDismissSleepController()
        let (state, successURL, _) = makeLogExportTestState(sleeper: sleeper)

        await state.exportLogReport(to: successURL)
        await sleeper.waitForSleep(1)
        XCTAssertEqual(state.lastLogExportURL, successURL)

        // 点击“在 Finder 中显示”后立即清理反馈。
        state.clearLogExportFeedback()
        XCTAssertNil(state.lastLogExportURL)
        XCTAssertNil(state.logExportError)
        XCTAssertFalse(state.isExportingLogReport)

        sleeper.resume(1)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertNil(state.lastLogExportURL)
        XCTAssertNil(state.logExportError)
        XCTAssertFalse(state.isExportingLogReport)
    }

    func testLogExportFailurePersistsUntilReexportOrClear() async throws {
        let sleeper = ExportDismissSleepController()
        let (state, successURL, failureURL) = makeLogExportTestState(sleeper: sleeper)

        await state.exportLogReport(to: failureURL)
        let error = try XCTUnwrap(state.logExportError)
        XCTAssertNil(state.lastLogExportURL)
        XCTAssertFalse(state.isExportingLogReport)
        XCTAssertEqual(sleeper.callCount, 0, "失败态不得启动自动收起定时器")
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(state.logExportError, error)

        state.clearLogExportFeedback()
        XCTAssertNil(state.logExportError)
        XCTAssertNil(state.lastLogExportURL)

        await state.exportLogReport(to: failureURL)
        XCTAssertNotNil(state.logExportError)
        await state.exportLogReport(to: successURL)
        XCTAssertNil(state.logExportError)
        XCTAssertEqual(state.lastLogExportURL, successURL)
        await sleeper.waitForSleep(1)
        sleeper.resume(1)
        await eventually { state.lastLogExportURL == nil && state.logExportError == nil }
    }

    func testClearLogExportFeedbackSkipsInFlightExportButClearsCompletedStates() async throws {
        let successSleeper = ExportDismissSleepController()
        let (successState, successURL, _) = makeLogExportTestState(sleeper: successSleeper)
        await successState.exportLogReport(to: successURL)
        await successSleeper.waitForSleep(1)
        XCTAssertEqual(successState.lastLogExportURL, successURL)
        successState.clearLogExportFeedback()
        XCTAssertNil(successState.lastLogExportURL)
        XCTAssertNil(successState.logExportError)
        successSleeper.resume(1)

        let failureSleeper = ExportDismissSleepController()
        let (failureState, _, failureURL) = makeLogExportTestState(sleeper: failureSleeper)
        await failureState.exportLogReport(to: failureURL)
        XCTAssertNotNil(failureState.logExportError)
        failureState.clearLogExportFeedback()
        XCTAssertNil(failureState.logExportError)
        XCTAssertNil(failureState.lastLogExportURL)

        let gate = ExportWriterGate()
        let sleeper = ExportDismissSleepController()
        let (state, url, _) = makeLogExportTestState(sleeper: sleeper) { _, _, _ in
            try await gate.write()
        }
        let exportTask = Task { await state.exportLogReport(to: url) }
        await gate.waitUntilStarted(1)
        XCTAssertTrue(state.isExportingLogReport)
        state.clearLogExportFeedback()
        XCTAssertTrue(state.isExportingLogReport, "导出进行中不得被页面退场清理打断")
        gate.finish(1)
        await exportTask.value
        XCTAssertFalse(state.isExportingLogReport)
        XCTAssertEqual(state.lastLogExportURL, url)
        await sleeper.waitForSleep(1)
        sleeper.resume(1)
        await eventually { state.lastLogExportURL == nil }
    }

    func testRepeatedLogExportIgnoresStaleDismissTimer() async throws {
        for finishSecondBeforeReleasingOldTimer in [false, true] {
            let sleeper = ExportDismissSleepController()
            let gate = ExportWriterGate()
            let (state, firstURL, _) = makeLogExportTestState(sleeper: sleeper) { _, _, _ in
                try await gate.write()
            }
            let secondURL = firstURL.deletingLastPathComponent()
                .appendingPathComponent("report-2.log")

            let firstTask = Task { await state.exportLogReport(to: firstURL) }
            await gate.waitUntilStarted(1)
            gate.finish(1)
            await firstTask.value
            XCTAssertEqual(state.lastLogExportURL, firstURL)
            await sleeper.waitForSleep(1)

            let secondTask = Task { await state.exportLogReport(to: secondURL) }
            await gate.waitUntilStarted(2)
            if finishSecondBeforeReleasingOldTimer {
                gate.finish(2)
                await secondTask.value
                XCTAssertEqual(state.lastLogExportURL, secondURL)
                await sleeper.waitForSleep(2)
            }

            sleeper.resume(1)
            for _ in 0..<5 { await Task.yield() }

            if finishSecondBeforeReleasingOldTimer {
                XCTAssertEqual(state.lastLogExportURL, secondURL,
                               "旧定时器不得清除第二次导出的成功提示")
            } else {
                XCTAssertTrue(state.isExportingLogReport, "旧定时器不得打断第二次导出")
                XCTAssertNil(state.lastLogExportURL)
                gate.finish(2)
                await secondTask.value
                XCTAssertEqual(state.lastLogExportURL, secondURL)
                await sleeper.waitForSleep(2)
            }

            sleeper.resume(2)
            await eventually {
                !state.isExportingLogReport
                    && state.lastLogExportURL == nil
                    && state.logExportError == nil
            }
            XCTAssertNil(state.lastLogExportURL, "只有定时器 B 触发后才收起")
            XCTAssertEqual(sleeper.recordedDelays, [8_000_000_000, 8_000_000_000])
        }
    }

    private func makeLogExportTestState(
        sleeper: ExportDismissSleepController,
        delayNanoseconds: UInt64 = 8_000_000_000,
        writer: @escaping @Sendable (LogExportSnapshot, AppLogger, URL) async throws -> Void = {
            snapshot, logger, url in
            try await LogExportBuilder.writeReportInBackground(
                snapshot: snapshot, logger: logger, to: url)
        }
    ) -> (AppState, URL, URL) {
        let suite = "AppStateTests.LogExportFeedback.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let logger = AppLogger(directory: root.appendingPathComponent("logs", isDirectory: true))
        let state = AppState(
            session: RecordingMonitorSession(),
            defaults: defaults,
            isMonitorAttached: { true },
            logger: logger,
            logExportOptions: LogExportOptions(
                dismissDelayNanoseconds: delayNanoseconds,
                dismissSleep: { nanoseconds in
                    try await sleeper.sleep(nanoseconds)
                },
                writer: writer))
        return (state,
                root.appendingPathComponent("report.log"),
                root.appendingPathComponent("missing/report.log"))
    }

    func testLogExportSnapshotUptimeUsesAppStartTime() throws {
        let suite = "AppStateTests.LogUptime.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var current = startedAt
        let state = AppState(session: RecordingMonitorSession(), defaults: defaults,
                             isMonitorAttached: { true },
                             logger: AppLogger(directory: directory),
                             now: { current })
        current = startedAt.addingTimeInterval(125)

        let snapshot = state.makeLogExportSnapshot()
        XCTAssertEqual(snapshot.appStartedAt, startedAt)
        XCTAssertEqual(snapshot.exportedAt, current)
        let report = LogExportBuilder.build(snapshot: snapshot, runtimeLog: "")
        XCTAssertTrue(report.contains("uptime=125s"), report)
        XCTAssertTrue(report.contains("capabilities=none"), report)
    }

    func testLogExportSnapshotCapturesStateAndReportMasksIdentifiers() throws {
        let suite = "AppStateTests.LogExport.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let deviceId = String(repeating: "ab", count: 16)
        MonitorConnectionPreferences.save(SavedMonitor(
            host: "192.168.1.42", port: 39876, deviceId: deviceId,
            model: "G Pro 27U 2026", adbSerial: "abcdef0123456789",
            packageName: AgentIdentity.package), to: defaults)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(directory: directory)
        let state = AppState(session: RecordingMonitorSession(), defaults: defaults,
                             isMonitorAttached: { true }, logger: logger)

        let snapshot = state.makeLogExportSnapshot()
        XCTAssertEqual(snapshot.runId, logger.runId)
        XCTAssertEqual(snapshot.connectionStatus, "disconnected")
        XCTAssertEqual(snapshot.savedMonitorHost, "192.168.1.42")
        XCTAssertEqual(snapshot.savedDeviceId, deviceId)
        XCTAssertTrue(snapshot.restoreOnConnect)
        XCTAssertEqual(snapshot.loggerDroppedWrites, 0)

        let report = LogExportBuilder.build(snapshot: snapshot, runtimeLog: "")
        XCTAssertTrue(report.contains("=== Environment ==="))
        XCTAssertTrue(report.contains("deviceId=abababab…"))
        XCTAssertFalse(report.contains(deviceId))
        XCTAssertFalse(report.contains(NSHomeDirectory()))
    }

    func testLogExportSnapshotIncludesMediaKeyCaptureModeAndBackendStatus() throws {
        let suite = "AppStateTests.MediaKeyLog.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(MediaKeyCaptureMode.limitedAccess.rawValue,
                     forKey: AppPreferenceKey.mediaKeyCaptureMode)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let state = AppState(session: RecordingMonitorSession(), defaults: defaults,
                             isMonitorAttached: { true },
                             logger: AppLogger(directory: directory))

        let snapshot = state.makeLogExportSnapshot()
        XCTAssertEqual(snapshot.mediaKeyCaptureMode, "limitedAccess")
        XCTAssertTrue(snapshot.mediaKeyBackendStatus.contains("limitedAccessHID"),
                      snapshot.mediaKeyBackendStatus)
        let report = LogExportBuilder.build(snapshot: snapshot, runtimeLog: "")
        XCTAssertTrue(report.contains("captureMode=limitedAccess"), report)
        XCTAssertTrue(report.contains("backend=limitedAccessHID"), report)
    }

}

private final class ExportDismissSleepController: @unchecked Sendable {
    private let lock = NSLock()
    private var nextIndex = 0
    private var continuations: [Int: CheckedContinuation<Void, Error>] = [:]
    private var recordedDelaysStorage: [UInt64] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    private func beginSleep(_ nanoseconds: UInt64) -> Int {
        lock.lock()
        nextIndex += 1
        let index = nextIndex
        recordedDelaysStorage.append(nanoseconds)
        lock.unlock()
        return index
    }

    func sleep(_ nanoseconds: UInt64) async throws {
        let index = beginSleep(nanoseconds)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var ready: [CheckedContinuation<Void, Never>] = []
            lock.lock()
            continuations[index] = continuation
            ready = waiters.filter { $0.0 <= nextIndex }.map { $0.1 }
            waiters.removeAll { $0.0 <= nextIndex }
            lock.unlock()
            ready.forEach { $0.resume() }
        }
    }

    func waitForSleep(_ target: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if nextIndex >= target {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append((target, continuation))
                lock.unlock()
            }
        }
    }

    func resume(_ index: Int) {
        lock.lock()
        let continuation = continuations.removeValue(forKey: index)
        lock.unlock()
        continuation?.resume(returning: ())
    }

    var recordedDelays: [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return recordedDelaysStorage
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return nextIndex
    }
}

private final class ExportWriterGate: @unchecked Sendable {
    private let lock = NSLock()
    private var nextIndex = 0
    private var continuations: [Int: CheckedContinuation<Void, Error>] = [:]
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    private func beginWrite() -> Int {
        lock.lock()
        nextIndex += 1
        let index = nextIndex
        lock.unlock()
        return index
    }

    func write() async throws {
        let index = beginWrite()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var ready: [CheckedContinuation<Void, Never>] = []
            lock.lock()
            continuations[index] = continuation
            ready = waiters.filter { $0.0 <= nextIndex }.map { $0.1 }
            waiters.removeAll { $0.0 <= nextIndex }
            lock.unlock()
            ready.forEach { $0.resume() }
        }
    }

    func waitUntilStarted(_ target: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if nextIndex >= target {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append((target, continuation))
                lock.unlock()
            }
        }
    }

    func finish(_ index: Int) {
        lock.lock()
        let continuation = continuations.removeValue(forKey: index)
        lock.unlock()
        continuation?.resume(returning: ())
    }
}
