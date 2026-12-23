import XCTest
@testable import GProCopilot

/// 事前捕获计划纯函数与 Phase 1 模式解析。
final class MediaKeyCapturePlanTests: XCTestCase {
    private func state(canControl: Bool = true,
                       targetAttached: Bool = true,
                       brightness: Bool = true,
                       volume: Bool = true,
                       syncActive: Bool = false,
                       targetMode: BrightnessKeyTargetMode = .followMouse,
                       builtinAvailable: Bool = true,
                       hasOtherExternalDisplay: Bool = false,
                       audioMatches: Bool = true) -> MediaKeyCaptureState {
        MediaKeyCaptureState(
            canControl: canControl,
            targetAttached: targetAttached,
            brightnessKeysEnabled: brightness,
            volumeKeysEnabled: volume,
            brightnessSyncActive: syncActive,
            targetMode: targetMode,
            builtinAvailable: builtinAvailable,
            hasOtherExternalDisplay: hasOtherExternalDisplay,
            audioOutputMatches: audioMatches
        )
    }

    func testRequiresConnectionAndCableAttachment() {
        XCTAssertEqual(MediaKeyCapturePlan.resolve(state(canControl: false)).keys, [])
        XCTAssertEqual(MediaKeyCapturePlan.resolve(state(targetAttached: false)).keys, [])
        XCTAssertEqual(MediaKeyCapturePlan.resolve(state(canControl: false, targetAttached: false)).keys, [])
    }

    func testFollowMouseBrightnessStaysCapturedWhenBuiltinAvailable() {
        let plan = MediaKeyCapturePlan.resolve(state(
            volume: false, targetMode: .followMouse, builtinAvailable: true,
            hasOtherExternalDisplay: true))
        XCTAssertEqual(plan.keys, [.brightnessUp, .brightnessDown])
    }

    func testFollowMouseBrightnessPassesThroughWhenBuiltinUnavailableAndOtherExternalExists() {
        let plan = MediaKeyCapturePlan.resolve(state(
            volume: false, targetMode: .followMouse, builtinAvailable: false,
            hasOtherExternalDisplay: true))
        XCTAssertEqual(plan.keys, [])
    }

    func testFollowMouseCapturesSingleExternalSetupWhenBuiltinUnavailable() {
        let plan = MediaKeyCapturePlan.resolve(state(
            volume: false, targetMode: .followMouse, builtinAvailable: false,
            hasOtherExternalDisplay: false))
        XCTAssertEqual(plan.keys, [.brightnessUp, .brightnessDown])
    }

    func testExternalOnlyBrightnessCapturesEvenWithoutBuiltin() {
        let plan = MediaKeyCapturePlan.resolve(state(
            volume: false, targetMode: .externalOnly, builtinAvailable: false))
        XCTAssertEqual(plan.keys, [.brightnessUp, .brightnessDown])
    }

    func testBrightnessSyncRequiresBuiltinAvailabilityRegardlessOfTargetMode() {
        let available = MediaKeyCapturePlan.resolve(state(
            volume: false, syncActive: true, targetMode: .externalOnly, builtinAvailable: true))
        XCTAssertEqual(available.keys, [.brightnessUp, .brightnessDown])

        let unavailable = MediaKeyCapturePlan.resolve(state(
            volume: false, syncActive: true, targetMode: .externalOnly, builtinAvailable: false))
        XCTAssertEqual(unavailable.keys, [])
    }

    func testBrightnessSwitchOffNeverCapturesBrightness() {
        let followMouse = MediaKeyCapturePlan.resolve(state(
            brightness: false, volume: false, builtinAvailable: true))
        let externalOnly = MediaKeyCapturePlan.resolve(state(
            brightness: false, volume: false, targetMode: .externalOnly, builtinAvailable: true))
        XCTAssertEqual(followMouse.keys, [])
        XCTAssertEqual(externalOnly.keys, [])
    }

    func testVolumeKeysRequireAudioOutputMatch() {
        let matched = MediaKeyCapturePlan.resolve(state(
            brightness: false, volume: true, audioMatches: true))
        XCTAssertEqual(matched.keys, [.volumeUp, .volumeDown, .mute])

        let mismatched = MediaKeyCapturePlan.resolve(state(
            brightness: false, volume: true, audioMatches: false))
        XCTAssertEqual(mismatched.keys, [])
    }

    func testVolumeSwitchOffNeverCapturesVolume() {
        let plan = MediaKeyCapturePlan.resolve(state(
            brightness: false, volume: false, audioMatches: true))
        XCTAssertEqual(plan.keys, [])
    }

    func testBrightnessAndVolumePlansCombineIndependently() {
        let both = MediaKeyCapturePlan.resolve(state(
            brightness: true, volume: true, builtinAvailable: true, audioMatches: true))
        XCTAssertEqual(both.keys, [
            .brightnessUp, .brightnessDown, .volumeUp, .volumeDown, .mute
        ])

        let onlyVolume = MediaKeyCapturePlan.resolve(state(
            brightness: true, volume: true, builtinAvailable: false,
            hasOtherExternalDisplay: true, audioMatches: true))
        XCTAssertEqual(onlyVolume.keys, [.volumeUp, .volumeDown, .mute])

        let onlyBrightness = MediaKeyCapturePlan.resolve(state(
            brightness: true, volume: true, builtinAvailable: true, audioMatches: false))
        XCTAssertEqual(onlyBrightness.keys, [.brightnessUp, .brightnessDown])
    }

    // MARK: - Phase 1 模式解析

    private func defaults() -> UserDefaults {
        let name = "MediaKeyCaptureModeTests.\(UUID())"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        return value
    }

    func testCaptureModeFirstLaunchPassivelyAuthorizedPersistsFullAccess() {
        let d = defaults()
        var passiveChecks = 0
        let mode = MediaKeyCaptureMode.resolve(
            defaults: d,
            environment: [:],
            isPassivelyAuthorized: {
                passiveChecks += 1
                return true
            })
        XCTAssertEqual(mode, .fullAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "fullAccess")
        XCTAssertEqual(passiveChecks, 1)
    }

    func testCaptureModeFirstLaunchUnauthorizedPersistsLimitedAccess() {
        let d = defaults()
        var passiveChecks = 0
        let mode = MediaKeyCaptureMode.resolve(
            defaults: d,
            environment: [:],
            isPassivelyAuthorized: {
                passiveChecks += 1
                return false
            })
        XCTAssertEqual(mode, .limitedAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "limitedAccess")
        XCTAssertEqual(passiveChecks, 1)
    }

    func testCaptureModeExistingPreferenceIsNotOverwrittenOrProbed() {
        let d = defaults()
        d.set("limitedAccess", forKey: AppPreferenceKey.mediaKeyCaptureMode)
        var passiveChecks = 0
        let limited = MediaKeyCaptureMode.resolve(
            defaults: d,
            environment: [:],
            isPassivelyAuthorized: {
                passiveChecks += 1
                return true
            })
        XCTAssertEqual(limited, .limitedAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "limitedAccess")
        XCTAssertEqual(passiveChecks, 0)

        d.set("fullAccess", forKey: AppPreferenceKey.mediaKeyCaptureMode)
        let full = MediaKeyCaptureMode.resolve(
            defaults: d,
            environment: [:],
            isPassivelyAuthorized: {
                passiveChecks += 1
                return false
            })
        XCTAssertEqual(full, .fullAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "fullAccess")
        XCTAssertEqual(passiveChecks, 0)
    }

    func testCaptureModeInvalidPersistedPreferenceTriggersFirstRunSplit() {
        let d = defaults()
        d.set("garbage", forKey: AppPreferenceKey.mediaKeyCaptureMode)
        let mode = MediaKeyCaptureMode.resolve(
            defaults: d,
            environment: [:],
            isPassivelyAuthorized: { false })
        XCTAssertEqual(mode, .limitedAccess)
        XCTAssertEqual(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode), "limitedAccess")
    }

    func testCaptureModeEnvironmentOverridesPreference() {
        let d = defaults()
        d.set("fullAccess", forKey: AppPreferenceKey.mediaKeyCaptureMode)
        XCTAssertEqual(
            MediaKeyCaptureMode.resolve(defaults: d, environment: ["GPRO_MEDIA_KEY_MODE": "limited"]),
            .limitedAccess)
        d.set("limitedAccess", forKey: AppPreferenceKey.mediaKeyCaptureMode)
        XCTAssertEqual(
            MediaKeyCaptureMode.resolve(defaults: d, environment: ["GPRO_MEDIA_KEY_MODE": "full"]),
            .fullAccess)
        d.set("limitedAccess", forKey: AppPreferenceKey.mediaKeyCaptureMode)
        XCTAssertEqual(
            MediaKeyCaptureMode.resolve(defaults: d, environment: ["GPRO_MEDIA_KEY_MODE": "unknown"]),
            .limitedAccess)
    }

    func testCaptureModeEnvironmentOverrideDoesNotPersistOrProbe() {
        let d = defaults()
        var passiveChecks = 0
        let mode = MediaKeyCaptureMode.resolve(
            defaults: d,
            environment: ["GPRO_MEDIA_KEY_MODE": "limited"],
            isPassivelyAuthorized: {
                passiveChecks += 1
                return true
            })
        XCTAssertEqual(mode, .limitedAccess)
        XCTAssertNil(d.string(forKey: AppPreferenceKey.mediaKeyCaptureMode))
        XCTAssertEqual(passiveChecks, 0)
    }

    func testCaptureModeDisplayCopyMatchesLimitedAndFullOnly() {
        XCTAssertEqual(MediaKeyCaptureMode.allCases.count, 2)
        XCTAssertEqual(MediaKeyCaptureMode.limitedAccess.displayName, "免权限模式")
        XCTAssertEqual(MediaKeyCaptureMode.fullAccess.displayName, "完整权限模式")
        XCTAssertEqual(
            MediaKeyCaptureMode.limitedAccess.detail,
            "无需授予系统权限，也不会在菜单栏出现权限常驻提示；锁屏或休眠时会暂时交回系统默认控制。")
        XCTAssertEqual(
            MediaKeyCaptureMode.fullAccess.detail,
            "通过系统事件拦截接管按键，锁屏界面或连接多台外接显示器时也能稳定生效，但需要授予系统权限。")
    }
}
