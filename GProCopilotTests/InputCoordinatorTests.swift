import XCTest
import Carbon.HIToolbox
@testable import GProCopilot

@MainActor
final class InputCoordinatorTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "InputTests.\(UUID())"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        // 既有完整权限行为用例按已分流用户初始化；首次分流另有专门用例。
        value.set(MediaKeyCaptureMode.fullAccess.rawValue,
                  forKey: AppPreferenceKey.mediaKeyCaptureMode)
        return value
    }

    func testManualPermissionRefreshAlwaysLogsDiagnosticEvenWithoutStateChange() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let status = MediaKeyPermissionStatus(axTrusted: true, listenEventAccess: true,
                                              postEventAccess: false, canCreateEventTap: true)
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { status }
            )
        )
        var messages: [String] = []
        coord.onLog = { _, message in messages.append(message) }
        coord.refreshMediaKeyPermissionStatus(userInitiated: true)
        coord.refreshMediaKeyPermissionStatus(userInitiated: true)
        XCTAssertTrue(coord.mediaKeyPermissionGranted)
        XCTAssertEqual(coord.mediaKeyPermissionStatus, status)
        let diagnostics = messages.filter { $0.contains("tapCreate=") }
        XCTAssertEqual(diagnostics.count, 2)
        let expectedBundlePath = LogRedactor.redact(Bundle.main.bundlePath)
        for message in diagnostics {
            for field in ["ax=true", "listen=true", "post=false", "tapCreate=true",
                          "bundlePath=\(expectedBundlePath)"] {
                XCTAssertTrue(message.contains(field), message)
            }
            if Bundle.main.bundlePath.contains("/Users/") {
                XCTAssertFalse(message.contains("/Users/\(NSUserName())/"), message)
            }
        }
    }

    func testAutomaticPermissionRefreshIsQuietWhenUnchangedAndTracksRevocation() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        var status = MediaKeyPermissionStatus(axTrusted: true, listenEventAccess: true,
                                              postEventAccess: false, canCreateEventTap: true)
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { status }
            )
        )
        var messages: [String] = []
        coord.onLog = { _, message in messages.append(message) }
        coord.refreshMediaKeyPermissionStatus()
        XCTAssertTrue(messages.isEmpty)
        status = MediaKeyPermissionStatus(axTrusted: true, listenEventAccess: true,
                                          postEventAccess: true, canCreateEventTap: false)
        coord.refreshMediaKeyPermissionStatus()
        XCTAssertFalse(coord.mediaKeyPermissionGranted)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].contains("撤销"))
        // 未开启任何媒体键开关时不展示权限横幅
        XCTAssertFalse(coord.shouldShowMediaKeyPermissionBanner)
        coord.mediaVolumeKeysEnabled = true
        coord.refreshMediaKeyPermissionStatus()
        XCTAssertTrue(coord.shouldShowMediaKeyPermissionBanner)
    }

    func testSingleFunctionKeysMapToActualVirtualCodesAndValidate() {
        let codes = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
        for (i, code) in codes.enumerated() {
            let key = "F\(i + 1)"
            XCTAssertEqual(KeyCodeCatalog.keyCode(for: key), UInt32(code))
            XCTAssertEqual(KeyCodeCatalog.keyName(for: UInt16(code)), key)
            XCTAssertTrue(ShortcutBinding(action: .ambientLightToggle, key: key).isEnabled)
        }
        XCTAssertFalse(ShortcutBinding(action: .ambientLightToggle, key: "A").isEnabled)
        XCTAssertFalse(ShortcutBinding(action: .ambientLightToggle, key: "F13").isEnabled)
        XCTAssertTrue(ShortcutBinding(action: .ambientLightToggle, modifier: "Cmd", key: "A").isEnabled)
    }

    func testBindingsPersistImmediatelyAndConflictsAreRejected() throws {
        let d = defaults()
        let session = RecordingMonitorSession()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertTrue(coord.customHotkeys.isEmpty)
        let a = ShortcutBinding(action: .localDimmingToggle, key: "F1")
        try coord.addCustomHotkey(a)
        let b = ShortcutBinding(action: .ambientLightToggle, modifier: "Cmd", key: "A")
        try coord.addCustomHotkey(b)
        var conflict = b
        conflict.modifier = "无"; conflict.key = "F1"
        XCTAssertThrowsError(try coord.updateCustomHotkey(conflict))
        var alias = b
        alias.id = UUID()
        alias.modifier = "Win"; alias.key = "a"
        XCTAssertThrowsError(try coord.addCustomHotkey(alias))
        var edited = a
        edited.action = .localDimmingCycle
        try coord.updateCustomHotkey(edited)
        var restored = InputCoordinator(pipeline: pipeline, defaults: d).customHotkeys
        XCTAssertEqual(restored, [edited, b])
        coord.removeCustomHotkey(id: a.id)
        restored = InputCoordinator(pipeline: pipeline, defaults: d).customHotkeys
        XCTAssertEqual(restored, [b])
        XCTAssertNotNil(d.data(forKey: AppPreferenceKey.shortcuts))
    }

    func testRecordedKeyMergesIntoLatestActionAndPersists() throws {
        let d = defaults()
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let coord = InputCoordinator(pipeline: pipeline, defaults: d)
        let original = ShortcutBinding(action: .localDimmingToggle)
        try coord.addCustomHotkey(original)
        var edited = original
        edited.action = .ambientLightToggle
        try coord.updateCustomHotkey(edited)
        // 录制闭包只保留 UUID；期间通过鼠标修改的动作不能被旧 struct 覆盖。
        try coord.recordCustomHotkey(id: original.id, modifier: "无", key: "F3")
        edited.key = "F3"
        XCTAssertEqual(coord.customHotkeys, [edited])
        XCTAssertEqual(InputCoordinator(pipeline: pipeline, defaults: d).customHotkeys, [edited])
    }

    func testMediaKeySwitchesPersistIndependentlyAndDropLegacySettings() {
        let d = defaults()
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let coord = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertFalse(coord.mediaBrightnessKeysEnabled)
        XCTAssertFalse(coord.mediaVolumeKeysEnabled)

        coord.mediaBrightnessKeysEnabled = true
        var restored = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertTrue(restored.mediaBrightnessKeysEnabled)
        XCTAssertFalse(restored.mediaVolumeKeysEnabled)

        restored.mediaVolumeKeysEnabled = true
        restored = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertTrue(restored.mediaVolumeKeysEnabled)

        for legacy in ["media_brightness_step", "media_brightness_focus_only",
                       "media_brightness_display_name", "media_brightness_native_osd",
                       "media_volume_step", "media_volume_native_osd",
                       "media_volume_output_gate_enabled", "media_volume_output_name"] {
            XCTAssertNil(d.object(forKey: legacy), "\(legacy) 不应再被写入")
        }
    }

    func testMediaKeyCustomStepsPersistAndNormalize() {
        let d = defaults()
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        var coord = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertEqual(coord.mediaBrightnessStep, 0)
        XCTAssertEqual(coord.mediaVolumeStep, 0)

        coord.mediaBrightnessStep = 5
        coord.mediaVolumeStep = 100
        XCTAssertEqual(d.integer(forKey: AppPreferenceKey.mediaBrightnessStep), 5)
        XCTAssertEqual(d.integer(forKey: AppPreferenceKey.mediaVolumeStep), 100)

        coord = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertEqual(coord.mediaBrightnessStep, 5)
        XCTAssertEqual(coord.mediaVolumeStep, 100)

        coord.mediaBrightnessStep = 150
        coord.mediaVolumeStep = -3
        XCTAssertEqual(coord.mediaBrightnessStep, 100)
        XCTAssertEqual(coord.mediaVolumeStep, 0)
        XCTAssertEqual(d.integer(forKey: AppPreferenceKey.mediaBrightnessStep), 100)
        XCTAssertEqual(d.integer(forKey: AppPreferenceKey.mediaVolumeStep), 0)

        d.set(999, forKey: AppPreferenceKey.mediaBrightnessStep)
        d.set(-9, forKey: AppPreferenceKey.mediaVolumeStep)
        let normalized = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertEqual(normalized.mediaBrightnessStep, 100)
        XCTAssertEqual(normalized.mediaVolumeStep, 0)
    }

    func testMediaBrightnessTargetModePersistsAndDefaultsToFollowMouse() {
        let d = defaults()
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        var coord = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertEqual(coord.mediaBrightnessTargetMode, .followMouse)

        coord.mediaBrightnessTargetMode = .externalOnly
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaBrightnessTargetMode), "externalOnly")
        coord = InputCoordinator(pipeline: pipeline, defaults: d)
        XCTAssertEqual(coord.mediaBrightnessTargetMode, .externalOnly)

        d.set("garbage", forKey: AppPreferenceKey.mediaBrightnessTargetMode)
        XCTAssertEqual(InputCoordinator(pipeline: pipeline, defaults: d).mediaBrightnessTargetMode,
                       .followMouse)
    }

    func testSyncEnabledBrightnessKeyWritesBuiltinWithUnifiedHUD() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.mediaBrightnessKeysEnabled = true
        coord.mediaBrightnessStep = 5
        coord.canControlProvider = { true }
        coord.isBrightnessSyncActiveProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        var current = 0.50
        coord.currentBuiltinBrightnessProvider = { current }
        var written: [Double] = []
        coord.setBuiltinBrightnessProvider = { value in
            written.append(value)
            current = value
            return true
        }
        var adjusted: [Int] = []
        coord.onUserBacklightAdjusted = { adjusted.append($0) }
        var hud: [(String, String, Double, String)] = []
        coord.showLevelHUD = { hud.append(($0, $1, $2, $3)) }

        await coord.handleMediaKeyTrigger(.brightnessUp)

        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written.first ?? -1, 0.55, accuracy: 0.0001)
        XCTAssertEqual(hud.count, 1)
        XCTAssertEqual(hud.first?.0, "laptopcomputer")
        XCTAssertEqual(hud.first?.1, "内建屏幕亮度")
        XCTAssertEqual(hud.first?.2 ?? -1, 0.55, accuracy: 0.0001)
        XCTAssertEqual(hud.first?.3, "55%")
        XCTAssertTrue(adjusted.isEmpty, "内建屏路径不得触发外接背光校准回调")
    }

    func testBuiltinBrightnessMediaKeyClampsToMinimum() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.mediaBrightnessKeysEnabled = true
        coord.canControlProvider = { true }
        coord.isBrightnessSyncActiveProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.currentBuiltinBrightnessProvider = { 0.0 }
        var written: [Double] = []
        coord.setBuiltinBrightnessProvider = { value in written.append(value); return true }
        var hud: [(String, String, Double, String)] = []
        coord.showLevelHUD = { hud.append(($0, $1, $2, $3)) }

        await coord.handleMediaKeyTrigger(.brightnessDown)

        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written.first ?? -1, 0.01, accuracy: 0.0001)
        XCTAssertEqual(hud.first?.3, "1%")
    }

    func testBuiltinBrightnessMediaKeySkipsHUDWhenReadMissingOrWriteFails() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.mediaBrightnessKeysEnabled = true
        coord.canControlProvider = { true }
        coord.isBrightnessSyncActiveProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        var written: [Double] = []
        coord.setBuiltinBrightnessProvider = { value in written.append(value); return true }
        var hud: [(String, String, Double, String)] = []
        coord.showLevelHUD = { hud.append(($0, $1, $2, $3)) }

        coord.currentBuiltinBrightnessProvider = { nil }
        await coord.handleMediaKeyTrigger(.brightnessUp)
        XCTAssertTrue(written.isEmpty)
        XCTAssertTrue(hud.isEmpty)

        coord.currentBuiltinBrightnessProvider = { 0.5 }
        coord.setBuiltinBrightnessProvider = { _ in false }
        await coord.handleMediaKeyTrigger(.brightnessUp)
        XCTAssertTrue(hud.isEmpty, "写入失败时不得显示新亮度 HUD")
    }

    func testVolumeAndMuteInterceptionDoNotProbeBuiltinBrightness() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.mediaVolumeKeysEnabled = true
        coord.canControlProvider = { true }
        coord.isBrightnessSyncActiveProvider = { false }
        var probes = 0
        coord.isBuiltinBrightnessAvailableProvider = { probes += 1; return true }

        _ = coord.shouldInterceptMediaKey(.volumeUp)
        _ = coord.shouldInterceptMediaKey(.mute)
        XCTAssertEqual(probes, 0)

        coord.mediaBrightnessKeysEnabled = true
        coord.mediaBrightnessTargetMode = .externalOnly
        _ = coord.shouldInterceptMediaKey(.brightnessUp)
        XCTAssertEqual(probes, 1)
    }

    func testUnmuteRefreshesHUDWithConfirmedVolume() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setMuteResponse(
            MonitorDeviceState(volume: 75, muted: false, backlight: nil))
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.canControlProvider = { true }
        var snapshot = MonitorSnapshot.empty
        snapshot.muted = true
        snapshot.volume = 40
        coord.snapshotProvider = { snapshot }
        var hud: [(String, String, Double, String)] = []
        coord.showLevelHUD = { hud.append(($0, $1, $2, $3)) }

        await coord.handleMediaKeyTrigger(.mute)

        let deadline = Date().addingTimeInterval(2)
        while hud.count < 2 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(hud.count, 2, "取消静音后恢复音量不同于按键展示值时应补刷 HUD")
        XCTAssertEqual(hud.first?.3, "40%")
        XCTAssertEqual(hud.last?.0, "speaker.wave.3.fill")
        XCTAssertEqual(hud.last?.2 ?? -1, 0.75, accuracy: 0.0001)
        XCTAssertEqual(hud.last?.3, "75%")
    }

    func testUnmuteFromZeroVolumeShowsOnlyConfirmedHUD() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setMuteResponse(
            MonitorDeviceState(volume: 40, muted: false, backlight: nil))
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.canControlProvider = { true }
        var snapshot = MonitorSnapshot.empty
        snapshot.muted = true
        snapshot.volume = 0
        coord.snapshotProvider = { snapshot }
        var hud: [(String, String, Double, String)] = []
        coord.showLevelHUD = { hud.append(($0, $1, $2, $3)) }

        await coord.handleMediaKeyTrigger(.mute)

        XCTAssertFalse(hud.contains { $0.3 == "0%" }, "取消静音不得先闪 0% HUD")
        let deadline = Date().addingTimeInterval(2)
        while hud.count < 1 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(hud.count, 1, "只应弹出一次最终确认音量 HUD")
        XCTAssertEqual(hud.first?.3, "40%")
        XCTAssertEqual(hud.first?.2 ?? -1, 0.4, accuracy: 0.0001)
    }

    func testUnmuteKeepsSingleHUDWhenConfirmedVolumeMatches() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setMuteResponse(
            MonitorDeviceState(volume: 40, muted: false, backlight: nil))
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.canControlProvider = { true }
        var snapshot = MonitorSnapshot.empty
        snapshot.muted = true
        snapshot.volume = 40
        coord.snapshotProvider = { snapshot }
        var hud: [(String, String, Double, String)] = []
        coord.showLevelHUD = { hud.append(($0, $1, $2, $3)) }

        await coord.handleMediaKeyTrigger(.mute)
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(hud.count, 1)
    }

    func testExternalOnlyBrightnessKeyUsesExternalTargetAndHUD() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.mediaBrightnessKeysEnabled = true
        coord.mediaBrightnessStep = 5
        coord.mediaBrightnessTargetMode = .externalOnly
        coord.canControlProvider = { true }
        coord.isBrightnessSyncActiveProvider = { false }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        var snapshot = MonitorSnapshot.empty
        snapshot.backlight = 40
        coord.snapshotProvider = { snapshot }
        var adjusted: [Int] = []
        coord.onUserBacklightAdjusted = { adjusted.append($0) }
        var hud: [(String, String, Double, String)] = []
        coord.showLevelHUD = { hud.append(($0, $1, $2, $3)) }

        await coord.handleMediaKeyTrigger(.brightnessUp)

        XCTAssertEqual(adjusted, [45])
        XCTAssertEqual(hud.count, 1)
        XCTAssertEqual(hud.first?.0, "display")
        XCTAssertEqual(hud.first?.1, "背光")
        XCTAssertEqual(hud.first?.3, "45%")
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let writes = await session.writes
            if writes.contains(where: { $0 == "backlight=45" || $0 == "ramp=45" }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let writes = await session.writes
        XCTAssertTrue(writes.contains { $0 == "backlight=45" || $0 == "ramp=45" }, "\(writes)")
    }

    func testMediaKeyPermissionRequiredWhenOnlyFollowModeBrightnessEnabled() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.mediaBrightnessKeysEnabled = true
        coord.isBrightnessSyncActiveProvider = { true }
        XCTAssertTrue(coord.requiresMediaKeyPermission)
    }

    func testMediaKeyTapStaysDisabledWhenDisconnectedOrDetached() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.mediaBrightnessKeysEnabled = true
        coord.mediaVolumeKeysEnabled = true

        coord.canControlProvider = { false }
        coord.isTargetAttachedProvider = { true }
        coord.applyMediaKeyTap()
        XCTAssertTrue(coord.mediaKeyTap.enabledKeys.isEmpty)
        XCTAssertFalse(coord.mediaKeyTap.isRunning)
        XCTAssertTrue(coord.requiresMediaKeyPermission)

        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { false }
        coord.applyMediaKeyTap()
        XCTAssertTrue(coord.mediaKeyTap.enabledKeys.isEmpty)
        XCTAssertFalse(coord.mediaKeyTap.isRunning)
        XCTAssertTrue(coord.requiresMediaKeyPermission)

        coord.canControlProvider = { false }
        coord.isTargetAttachedProvider = { false }
        coord.applyMediaKeyTap()
        XCTAssertTrue(coord.mediaKeyTap.enabledKeys.isEmpty)
        XCTAssertFalse(coord.mediaKeyTap.isRunning)
        XCTAssertTrue(coord.requiresMediaKeyPermission)
    }

    func testMediaKeyTapRestoresKeysWhenConnectedAndAttached() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        var connected = false
        var attached = false
        coord.canControlProvider = { connected }
        coord.isTargetAttachedProvider = { attached }
        coord.mediaBrightnessKeysEnabled = true
        coord.mediaVolumeKeysEnabled = true

        coord.applyMediaKeyTap()
        XCTAssertTrue(coord.mediaKeyTap.enabledKeys.isEmpty)
        XCTAssertFalse(coord.mediaKeyTap.isRunning)

        connected = true
        coord.applyMediaKeyTap()
        XCTAssertTrue(coord.mediaKeyTap.enabledKeys.isEmpty,
                      "仅连接但显示器未挂载本机时不得启用 Tap")

        attached = true
        coord.applyMediaKeyTap()
        XCTAssertEqual(coord.mediaKeyTap.enabledKeys,
                       [.brightnessUp, .brightnessDown, .volumeUp, .volumeDown, .mute])

        attached = false
        coord.applyMediaKeyTap()
        XCTAssertTrue(coord.mediaKeyTap.enabledKeys.isEmpty)
        XCTAssertFalse(coord.mediaKeyTap.isRunning)
    }

    func testMediaKeyTriggerUsesCustomSteps() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.mediaBrightnessKeysEnabled = true
        coord.mediaBrightnessTargetMode = .externalOnly
        coord.mediaBrightnessStep = 5
        coord.mediaVolumeStep = 10
        coord.canControlProvider = { true }
        coord.showHUD = { _, _, _ in }
        coord.onUserBacklightAdjusted = { _ in }
        var snapshot = MonitorSnapshot.empty
        snapshot.backlight = 40
        snapshot.volume = 50
        coord.snapshotProvider = { snapshot }

        await coord.handleMediaKeyTrigger(.brightnessUp)
        await coord.handleMediaKeyTrigger(.volumeUp)

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let writes = await session.writes
            let hasBrightness = writes.contains { $0 == "backlight=45" || $0 == "ramp=45" }
            let hasVolume = writes.contains("volume=60")
            if hasBrightness && hasVolume { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let writes = await session.writes
        XCTAssertTrue(writes.contains { $0 == "backlight=45" || $0 == "ramp=45" }, "\(writes)")
        XCTAssertTrue(writes.contains("volume=60"), "\(writes)")
    }

    func testLightCycleIncludesEveryModeAndDefaultToggleUsesLighting() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.canControlProvider = { true }
        coord.showHUD = { _, _, _ in }
        var snapshot = MonitorSnapshot.empty
        snapshot.lightMode = 4
        coord.snapshotProvider = { snapshot }
        await coord.triggerCustomHotkey(.ambientLightToggle)
        for mode in 0...4 {
            snapshot.lightMode = mode
            await coord.triggerCustomHotkey(.ambientLightCycle)
        }
        let modes = await session.writes.filter { $0.hasPrefix("light=") }
        XCTAssertEqual(modes, ["light=lighting", "light=ambient", "light=solid", "light=cycle", "light=off", "light=lighting"])
    }

    func testFourActionsRouteThroughPipelineAndRestoreLastLightMode() async throws {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setSettings(["atmosphere_light_switcher_pm2": "2", "picture_local_dimming": "1"])
        let pipeline = ControlPipeline(session: session)
        await pipeline.refresh(.light)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.canControlProvider = { true }
        var snapshot = MonitorSnapshot.empty
        snapshot.localDimming = 1; snapshot.lightMode = 2
        coord.snapshotProvider = { snapshot }
        coord.showHUD = { _, _, _ in }
        await coord.triggerCustomHotkey(.localDimmingToggle)
        await coord.triggerCustomHotkey(.localDimmingCycle)
        await coord.triggerCustomHotkey(.ambientLightToggle)
        snapshot.lightMode = 4
        await coord.triggerCustomHotkey(.ambientLightToggle)
        snapshot.lightMode = 3
        await coord.triggerCustomHotkey(.ambientLightCycle)
        let writes = await session.writes
        XCTAssertTrue(writes.contains("g_video__vid_local_dimming=0"))
        XCTAssertTrue(writes.contains("g_video__vid_local_dimming=2"))
        XCTAssertEqual(writes.filter { $0.hasPrefix("light=") }, ["light=off", "light=solid", "light=off"])
    }

    func testCustomHotkeyHUDPassesActionSymbols() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.canControlProvider = { true }
        var hud: [(String, String, String)] = []
        coord.showHUD = { symbol, title, value in
            hud.append((symbol, title, value))
        }
        var snapshot = MonitorSnapshot.empty
        snapshot.localDimming = 0
        snapshot.lightMode = 4
        coord.snapshotProvider = { snapshot }

        await coord.triggerCustomHotkey(.localDimmingToggle)
        await coord.triggerCustomHotkey(.ambientLightToggle)

        XCTAssertEqual(hud.count, 2)
        XCTAssertEqual(hud.first?.0, "square.stack.3d.up")
        XCTAssertEqual(hud.first?.1, "精密控光")
        XCTAssertEqual(hud.last?.0, "lightbulb.fill")
        XCTAssertEqual(hud.last?.1, "氛围灯")
    }

    func testIgnoredAndFailedHotkeysLogAtCorrectLevels() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let coord = InputCoordinator(pipeline: pipeline, defaults: defaults())
        coord.showHUD = { _, _, _ in }
        var levels: [LogLevel] = []
        coord.onLog = { level, _ in levels.append(level) }
        coord.canControlProvider = { false }
        await coord.triggerCustomHotkey(.ambientLightCycle)
        XCTAssertEqual(levels, [.warn])
        coord.canControlProvider = { true }
        await session.setFailWrites(true)
        await coord.triggerCustomHotkey(.localDimmingCycle)
        XCTAssertEqual(levels.last, .error)
    }

}
