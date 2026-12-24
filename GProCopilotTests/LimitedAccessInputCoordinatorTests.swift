import XCTest
@testable import GProCopilot

private final class FakeMediaKeyCaptureBackend: MediaKeyCaptureBackend {
    var isAvailable = true
    var onTrigger: ((MediaKeyKind) -> Void)?
    var onAvailabilityChanged: (() -> Void)?
    var onApply: (() -> Void)?
    var onStop: (() -> Void)?

    private(set) var appliedPlans: [MediaKeyCapturePlan] = []
    private(set) var stopCount = 0
    private(set) var suspendCount = 0
    private(set) var resumeCount = 0

    func apply(plan: MediaKeyCapturePlan) {
        appliedPlans.append(plan)
        onApply?()
    }

    func stop() {
        stopCount += 1
        onStop?()
    }

    func suspendForSystemLock() {
        suspendCount += 1
    }

    func resumeAfterSystemUnlock() {
        resumeCount += 1
    }

    func fire(_ kind: MediaKeyKind) {
        onTrigger?(kind)
    }
}

@MainActor
final class LimitedAccessInputCoordinatorTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "LimitedAccessInputTests.\(UUID())"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        return value
    }

    private static let deniedStatus = MediaKeyPermissionStatus(
        axTrusted: false, listenEventAccess: false, postEventAccess: false, canCreateEventTap: false)
    private static let grantedStatus = MediaKeyPermissionStatus(
        axTrusted: true, listenEventAccess: true, postEventAccess: false, canCreateEventTap: true)

    func testWiredBrightnessKeysIgnoreSavedAgentFollowUntilDisconnect() async {
        for mode in [MediaKeyCaptureMode.limitedAccess, .fullAccess] {
            let d = defaults()
            d.set(true, forKey: AppPreferenceKey.mediaBrightness)
            d.set(true, forKey: AppPreferenceKey.mediaVolume)
            d.set(false, forKey: AppPreferenceKey.cableKeys)
            d.set(BrightnessKeyTargetMode.externalOnly.rawValue, forKey: AppPreferenceKey.mediaBrightnessTargetMode)
            let backend = FakeMediaKeyCaptureBackend()
            let coord = InputCoordinator(
                pipeline: ControlPipeline(session: RecordingMonitorSession()), defaults: d,
                captureDependencies: MediaKeyCaptureDependencies(
                    permissionStatusProvider: { Self.grantedStatus }, captureMode: mode,
                    limitedAccessBackend: backend, fullAccessBackend: backend,
                    audioOutputMatchesProvider: { true }, hasOtherExternalDisplayProvider: { true },
                    screenLockStateProvider: { false }))
            coord.canControlProvider = { false }
            coord.isTargetAttachedProvider = { false }
            coord.isBrightnessSyncActiveProvider = { true }
            coord.isBuiltinBrightnessAvailableProvider = { false }
            coord.cableBrightnessDisplay = { 42 }
            coord.setCableParameters([.brightness])
            XCTAssertEqual(backend.appliedPlans.last?.keys, [.brightnessUp, .brightnessDown])
            XCTAssertTrue(coord.shouldInterceptMediaKey(.brightnessUp))
            XCTAssertFalse(coord.shouldInterceptMediaKey(.volumeUp))

            var steps: [Int] = []
            coord.adjustCable = { key, direction, media in
                if key == .brightness && media { steps.append(direction) }
            }
            await coord.handleMediaKeyTrigger(.brightnessUp)
            await coord.handleMediaKeyTrigger(.volumeDown)
            XCTAssertEqual(steps, [1])
            coord.cableBrightnessDisplay = { nil }
            coord.setCableParameters([])
            XCTAssertEqual(backend.appliedPlans.last, .empty)
            XCTAssertTrue(coord.mediaKeyCapture.brightnessSyncActive)
            XCTAssertTrue(coord.mediaVolumeKeysEnabled)
        }
    }

    func testLimitedModeAppliesPlanThroughBackendAndDoesNotRequireEventTapPermission() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBrightnessSyncActiveProvider = { false }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.audioOutputMatchesProvider = { true }
        coord.mediaBrightnessKeysEnabled = true
        coord.mediaVolumeKeysEnabled = true

        coord.applyMediaKeyTap()

        XCTAssertEqual(backend.appliedPlans.last?.keys, [
            .brightnessUp, .brightnessDown, .volumeUp, .volumeDown, .mute
        ])
        XCTAssertFalse(coord.mediaKeyTap.isRunning)
        XCTAssertTrue(coord.mediaKeyTap.enabledKeys.isEmpty)
        XCTAssertFalse(coord.requiresMediaKeyPermission)
        XCTAssertFalse(coord.shouldShowMediaKeyPermissionBanner)
    }

    func testLimitedModeRecomputesWhenTargetModeChanges() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBrightnessSyncActiveProvider = { false }
        coord.isBuiltinBrightnessAvailableProvider = { false }
        coord.hasOtherExternalDisplayProvider = { true }
        coord.mediaBrightnessKeysEnabled = true
        coord.applyMediaKeyTap()
        XCTAssertEqual(backend.appliedPlans.last?.keys, [])

        coord.mediaBrightnessTargetMode = .externalOnly

        XCTAssertEqual(backend.appliedPlans.last?.keys, [.brightnessUp, .brightnessDown])
        XCTAssertGreaterThanOrEqual(backend.appliedPlans.count, 2)
    }

    func testLimitedModeRecomputesWhenAudioOutputMatchChanges() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        var audioMatches = false
        coord.audioOutputMatchesProvider = { audioMatches }
        coord.mediaVolumeKeysEnabled = true
        coord.applyMediaKeyTap()
        XCTAssertEqual(backend.appliedPlans.last?.keys, [])

        audioMatches = true
        coord.applyMediaKeyTap()

        XCTAssertEqual(backend.appliedPlans.last?.keys, [.volumeUp, .volumeDown, .mute])
    }

    func testLimitedBackendTriggerRoutesIntoExistingBusinessLayer() async {
        let session = RecordingMonitorSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.mediaBrightnessKeysEnabled = true
        coord.mediaBrightnessTargetMode = .externalOnly
        coord.mediaBrightnessStep = 5
        var snapshot = MonitorSnapshot.empty
        snapshot.backlight = 40
        coord.snapshotProvider = { snapshot }
        var hud: [(String, String, Double, String)] = []
        coord.showLevelHUD = { hud.append(($0, $1, $2, $3)) }
        var adjusted: [Int] = []
        coord.onUserBacklightAdjusted = { adjusted.append($0) }
        coord.applyMediaKeyTap()

        backend.fire(.brightnessUp)

        let deadline = Date().addingTimeInterval(2)
        while adjusted.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(adjusted, [45])
        XCTAssertEqual(hud.first?.3, "45%")
    }

    func testLockAndSleepSuspensionStateMachine() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.mediaBrightnessKeysEnabled = true
        coord.applyMediaKeyTap()
        XCTAssertEqual(backend.suspendCount, 0)

        coord.suspendMediaKeyCaptureForScreenLock()
        XCTAssertEqual(backend.suspendCount, 1)
        coord.suspendMediaKeyCaptureForSystemSleep()
        XCTAssertEqual(backend.suspendCount, 1, "已暂停时重复休眠不得再次通知后端")

        // 仍有休眠标记时解锁不得恢复。
        coord.resumeMediaKeyCaptureAfterScreenUnlock()
        XCTAssertEqual(backend.resumeCount, 0)

        coord.resumeMediaKeyCaptureAfterSystemWake()
        XCTAssertEqual(backend.resumeCount, 1)
        XCTAssertEqual(backend.appliedPlans.last?.keys, [.brightnessUp, .brightnessDown])
    }

    func testUnlockResumesWhenSleepFlagIsNotSet() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.mediaBrightnessKeysEnabled = true
        coord.applyMediaKeyTap()

        coord.suspendMediaKeyCaptureForScreenLock()
        coord.resumeMediaKeyCaptureAfterScreenUnlock()

        XCTAssertEqual(backend.suspendCount, 1)
        XCTAssertEqual(backend.resumeCount, 1)
    }

    func testShutdownStopsActiveBackend() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend
            )
        )
        coord.mediaVolumeKeysEnabled = true
        coord.applyMediaKeyTap()

        coord.shutdownCaptureBackends()

        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(coord.mediaKeyTap.isRunning)
    }

    func testLimitedModeDoesNotProbeEventTapPermission() {
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let backend = FakeMediaKeyCaptureBackend()
        var probes = 0
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: {
                probes += 1
                return Self.deniedStatus
            },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend
            )
        )

        XCTAssertEqual(probes, 0, "Limited Access 启动不得探测 CGEventTap 权限")
        coord.refreshMediaKeyPermissionStatus()
        XCTAssertEqual(probes, 0, "Limited Access 激活刷新不得探测 CGEventTap 权限")
        XCTAssertTrue(coord.mediaKeyPermissionGranted)
        XCTAssertTrue(coord.mediaKeyPermissionStatus.canCreateEventTap)
    }

    func testCaptureModeResolvesFromPersistedPreferenceAtInit() {
        let d = defaults()
        d.set(MediaKeyCaptureMode.limitedAccess.rawValue,
              forKey: AppPreferenceKey.mediaKeyCaptureMode)
        let pipeline = ControlPipeline(session: RecordingMonitorSession())
        let coord = InputCoordinator(
            pipeline: pipeline,
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus }
            )
        )
        XCTAssertEqual(coord.captureMode, .limitedAccess)
    }

    // MARK: - Phase 2：首次分流、权限横幅与运行时切换

    func testFirstRunUnauthorizedPersistsLimitedAndSkipsActiveProbe() {
        let d = defaults()
        var passiveChecks = 0
        var activeProbes = 0
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: {
                activeProbes += 1
                return Self.deniedStatus
            },
                environment: [:],
                passiveAuthorizationProvider: {
                passiveChecks += 1
                return false
            },
                limitedAccessBackend: FakeMediaKeyCaptureBackend()
            )
        )

        XCTAssertEqual(coord.captureMode, .limitedAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "limitedAccess")
        XCTAssertEqual(passiveChecks, 1)
        XCTAssertEqual(activeProbes, 0, "首次分流只能做被动检查，不得调用主动 CGEventTap 探针")
        XCTAssertTrue(coord.mediaKeyPermissionGranted)
    }

    func testFirstRunAuthorizedPersistsFullAccessWithoutActiveProbeDuringSplit() {
        let d = defaults()
        var passiveChecks = 0
        var activeProbes = 0
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: {
                activeProbes += 1
                return Self.grantedStatus
            },
                environment: [:],
                passiveAuthorizationProvider: {
                passiveChecks += 1
                return true
            },
                limitedAccessBackend: FakeMediaKeyCaptureBackend(),
                fullAccessBackend: FakeMediaKeyCaptureBackend()
            )
        )

        XCTAssertEqual(coord.captureMode, .fullAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "fullAccess")
        XCTAssertEqual(passiveChecks, 1)
        XCTAssertEqual(activeProbes, 0, "首次分流阶段不得调用主动 CGEventTap 探针")
        XCTAssertTrue(coord.mediaKeyPermissionGranted)
    }

    func testPersistedLimitedModeSkipsActiveProbeOnInitAndActivationRefresh() {
        let d = defaults()
        d.set(MediaKeyCaptureMode.limitedAccess.rawValue,
              forKey: AppPreferenceKey.mediaKeyCaptureMode)
        var activeProbes = 0
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: {
                activeProbes += 1
                return Self.deniedStatus
            },
                environment: [:],
                passiveAuthorizationProvider: {
                XCTFail("已有持久化模式不得重新执行首次分流")
                return true
            },
                limitedAccessBackend: FakeMediaKeyCaptureBackend()
            )
        )

        XCTAssertEqual(coord.captureMode, .limitedAccess)
        XCTAssertEqual(activeProbes, 0)
        coord.refreshMediaKeyPermissionStatus()
        coord.refreshMediaKeyPermissionStatus(userInitiated: true)
        XCTAssertEqual(activeProbes, 0, "免权限模式激活刷新不得探测 CGEventTap 权限")
        XCTAssertTrue(coord.mediaKeyPermissionGranted)
    }

    func testPermissionBannerIsModeAwareAndClearsImmediatelyOnSwitch() {
        let d = defaults()
        d.set(MediaKeyCaptureMode.fullAccess.rawValue,
              forKey: AppPreferenceKey.mediaKeyCaptureMode)
        let full = FakeMediaKeyCaptureBackend()
        let limited = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                environment: [:],
                limitedAccessBackend: limited,
                fullAccessBackend: full,
                audioOutputMatchesProvider: { true }
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }

        XCTAssertFalse(coord.shouldShowMediaKeyPermissionBanner,
                       "未开启任何媒体键开关时不显示顶部权限横幅")
        coord.mediaVolumeKeysEnabled = true
        XCTAssertTrue(coord.shouldShowMediaKeyPermissionBanner)
        XCTAssertFalse(coord.shouldShowLimitedAccessBackendWarning)

        coord.setMediaKeyCaptureMode(.limitedAccess)
        XCTAssertEqual(coord.captureMode, .limitedAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "limitedAccess")
        XCTAssertFalse(coord.shouldShowMediaKeyPermissionBanner, "切回免权限模式后横幅立即消失")
        XCTAssertFalse(coord.shouldShowLimitedAccessBackendWarning)
        XCTAssertEqual(full.stopCount, 1, "切离完整权限后端只应 stop 一次")
        XCTAssertEqual(limited.appliedPlans.last?.keys,
                       [.volumeUp, .volumeDown, .mute])

        coord.setMediaKeyCaptureMode(.fullAccess)
        XCTAssertEqual(coord.captureMode, .fullAccess)
        XCTAssertTrue(coord.shouldShowMediaKeyPermissionBanner)
        XCTAssertEqual(limited.stopCount, 1)
    }

    func testSwitchingModeStopsOldBackendBeforeApplyingNewBackend() {
        let d = defaults()
        let full = FakeMediaKeyCaptureBackend()
        let limited = FakeMediaKeyCaptureBackend()
        var events: [String] = []
        full.onApply = { events.append("full.apply") }
        full.onStop = { events.append("full.stop") }
        limited.onApply = { events.append("limited.apply") }
        limited.onStop = { events.append("limited.stop") }
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.grantedStatus },
                captureMode: .limitedAccess,
                environment: [:],
                limitedAccessBackend: limited,
                fullAccessBackend: full,
                audioOutputMatchesProvider: { true }
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.mediaBrightnessKeysEnabled = true
        events.removeAll()

        coord.setMediaKeyCaptureMode(.fullAccess)
        XCTAssertEqual(coord.captureMode, .fullAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "fullAccess")
        XCTAssertEqual(events, ["limited.stop", "full.apply"],
                       "必须先完整停止旧后端，再激活新后端")
        XCTAssertEqual(limited.stopCount, 1)
        XCTAssertEqual(full.stopCount, 0)

        events.removeAll()
        coord.setMediaKeyCaptureMode(.limitedAccess)
        XCTAssertEqual(coord.captureMode, .limitedAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "limitedAccess")
        XCTAssertEqual(events, ["full.stop", "limited.apply"],
                       "两套后端不得同时运行，也不得重复 stop")
        XCTAssertEqual(full.stopCount, 1)
        XCTAssertEqual(limited.stopCount, 1)
    }

    func testModeSwitchWhileLockedStopsOldBackendAndAppliesNewOnlyAfterUnlock() {
        let d = defaults()
        let full = FakeMediaKeyCaptureBackend()
        let limited = FakeMediaKeyCaptureBackend()
        var events: [String] = []
        full.onApply = { events.append("full.apply") }
        limited.onStop = { events.append("limited.stop") }
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.grantedStatus },
                captureMode: .limitedAccess,
                environment: [:],
                limitedAccessBackend: limited,
                fullAccessBackend: full,
                audioOutputMatchesProvider: { true }
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.mediaBrightnessKeysEnabled = true
        coord.suspendMediaKeyCaptureForScreenLock()
        XCTAssertEqual(limited.suspendCount, 1)
        events.removeAll()

        coord.setMediaKeyCaptureMode(.fullAccess)
        XCTAssertEqual(coord.captureMode, .fullAccess)
        XCTAssertEqual(events, ["limited.stop"], "锁屏期间只清理旧后端，不激活新后端")
        XCTAssertTrue(full.appliedPlans.isEmpty)

        events.removeAll()
        coord.resumeMediaKeyCaptureAfterScreenUnlock()
        XCTAssertEqual(full.resumeCount, 1)
        XCTAssertEqual(events, ["full.apply"])
        XCTAssertEqual(full.appliedPlans.last?.keys, [.brightnessUp, .brightnessDown])
    }

    func testLimitedBackendUnavailableWarningClearsAfterSwitchingToFullAccess() {
        let d = defaults()
        d.set(MediaKeyCaptureMode.limitedAccess.rawValue,
              forKey: AppPreferenceKey.mediaKeyCaptureMode)
        let full = FakeMediaKeyCaptureBackend()
        let limited = FakeMediaKeyCaptureBackend()
        limited.isAvailable = false
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.grantedStatus },
                environment: [:],
                limitedAccessBackend: limited,
                fullAccessBackend: full,
                audioOutputMatchesProvider: { true }
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.mediaBrightnessKeysEnabled = true

        XCTAssertTrue(coord.shouldShowLimitedAccessBackendWarning)
        XCTAssertFalse(coord.shouldShowMediaKeyPermissionBanner)

        coord.setMediaKeyCaptureMode(.fullAccess)
        XCTAssertFalse(coord.shouldShowLimitedAccessBackendWarning)
        XCTAssertEqual(coord.captureMode, .fullAccess)
    }

    func testShutdownStopsActiveFullAccessBackend() {
        let d = defaults()
        let full = FakeMediaKeyCaptureBackend()
        let limited = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: d,
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.grantedStatus },
                captureMode: .fullAccess,
                environment: [:],
                limitedAccessBackend: limited,
                fullAccessBackend: full
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.mediaVolumeKeysEnabled = true

        coord.shutdownCaptureBackends()

        XCTAssertEqual(full.stopCount, 1)
        XCTAssertTrue(limited.appliedPlans.isEmpty)
    }

    func testStartsSuspendedWhenScreenAlreadyLockedAndResumesAfterReconcile() {
        var screenLocked = true
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend,
                screenLockStateProvider: { screenLocked }
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.mediaBrightnessKeysEnabled = true

        coord.applyMediaKeyTap()
        XCTAssertTrue(backend.appliedPlans.isEmpty, "锁屏启动时不得安装 HID 映射或注册热键")

        screenLocked = false
        coord.reconcileScreenLockState()

        XCTAssertEqual(backend.appliedPlans.last?.keys, [.brightnessUp, .brightnessDown])
    }

    func testLockedLaunchThenUnlockNotificationLoadsLimitedBackend() {
        var screenLocked = true
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend,
                screenLockStateProvider: { screenLocked }
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.mediaBrightnessKeysEnabled = true

        coord.applyMediaKeyTap()
        XCTAssertTrue(backend.appliedPlans.isEmpty)

        screenLocked = false
        coord.resumeMediaKeyCaptureAfterScreenUnlock()

        XCTAssertEqual(backend.appliedPlans.count, 1)
        XCTAssertEqual(backend.appliedPlans.last?.keys, [.brightnessUp, .brightnessDown])
    }

    func testReconcileScreenLockStateSuspendsAndResumesOnChange() {
        var screenLocked = false
        let backend = FakeMediaKeyCaptureBackend()
        let coord = InputCoordinator(
            pipeline: ControlPipeline(session: RecordingMonitorSession()),
            defaults: defaults(),
            captureDependencies: MediaKeyCaptureDependencies(
                permissionStatusProvider: { Self.deniedStatus },
                captureMode: .limitedAccess,
                limitedAccessBackend: backend,
                screenLockStateProvider: { screenLocked }
            )
        )
        coord.canControlProvider = { true }
        coord.isTargetAttachedProvider = { true }
        coord.isBuiltinBrightnessAvailableProvider = { true }
        coord.mediaBrightnessKeysEnabled = true
        coord.applyMediaKeyTap()

        screenLocked = true
        coord.reconcileScreenLockState()
        XCTAssertEqual(backend.suspendCount, 1)

        screenLocked = false
        coord.reconcileScreenLockState()
        XCTAssertEqual(backend.resumeCount, 1, "激活对账解锁后应恢复一次")
    }
}
