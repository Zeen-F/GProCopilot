import XCTest
import AppKit
@testable import GProCopilot

/// 权限引导与真值判定、媒体键解析/步进/接管策略及音频输出匹配。
final class HotkeyAndMediaKeyTests: XCTestCase {
    // MARK: - 权限引导与 active EventTap 真值

    func testPermissionGuideBranchesAtMacOS273() {
        let legacy15 = MediaKeyPermissionGuide.make(major: 15, minor: 0)
        XCTAssertEqual(legacy15.settingsURL,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        XCTAssertTrue(legacy15.message.contains("辅助功能"))
        XCTAssertFalse(legacy15.requiresManualAdd)

        let legacy272 = MediaKeyPermissionGuide.make(major: 27, minor: 2)
        XCTAssertEqual(legacy272.settingsURL,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        XCTAssertFalse(legacy272.requiresManualAdd)

        for (major, minor) in [(27, 3), (27, 4), (28, 0), (30, 1)] {
            let guide = MediaKeyPermissionGuide.make(major: major, minor: minor)
            XCTAssertEqual(guide.settingsURL,
                           "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")
            XCTAssertTrue(guide.message.contains("系统与应用保护覆盖"))
            XCTAssertTrue(guide.message.contains("+"))
            XCTAssertTrue(guide.message.contains("退出并重新打开"))
            XCTAssertTrue(guide.requiresManualAdd)
        }

        let version = ProcessInfo.processInfo.operatingSystemVersion
        XCTAssertEqual(MediaKeyPermissionGuide.current,
                       MediaKeyPermissionGuide.make(major: version.majorVersion,
                                                    minor: version.minorVersion))
    }

    func testActiveTapOverridesPreflightStatus() {
        let granted = MediaKeyPermissionStatus(axTrusted: false, listenEventAccess: false,
                                               postEventAccess: false, canCreateEventTap: true)
        XCTAssertTrue(granted.isGranted)

        let denied = MediaKeyPermissionStatus(axTrusted: true, listenEventAccess: true,
                                              postEventAccess: true, canCreateEventTap: false)
        XCTAssertFalse(denied.isGranted)

        XCTAssertTrue(MediaKeyTap.permissionStatus(hasActiveTap: false, probeEventTap: { true }).isGranted)
        XCTAssertFalse(MediaKeyTap.permissionStatus(hasActiveTap: false, probeEventTap: { false }).isGranted)
        XCTAssertTrue(MediaKeyTap.permissionStatus(hasActiveTap: true, probeEventTap: { false }).isGranted)
    }

    // MARK: - 16 档步进与四档音量图标

    func testVolumeAndBacklightWalkSixteenNotchesWithClamping() {
        XCTAssertEqual(MediaKeyLevels.notchCount, 16)

        var volume = 0
        for _ in 0..<16 { volume = MediaKeyLevels.target(current: volume, direction: 1, range: 0...100) }
        XCTAssertEqual(volume, 100)
        for _ in 0..<16 { volume = MediaKeyLevels.target(current: volume, direction: -1, range: 0...100) }
        XCTAssertEqual(volume, 0)

        XCTAssertEqual(MediaKeyLevels.target(current: 0, direction: -1, range: 0...100), 0)
        XCTAssertEqual(MediaKeyLevels.target(current: 100, direction: 1, range: 0...100), 100)
        XCTAssertEqual(MediaKeyLevels.target(current: 100, direction: -1, range: 0...100), 94)
        XCTAssertEqual(MediaKeyLevels.target(current: 0, direction: 1, range: 0...100), 6)
        XCTAssertEqual(MediaKeyLevels.target(current: 43, direction: 1, range: 0...100), 50)
        XCTAssertEqual(MediaKeyLevels.target(current: 43, direction: -1, range: 0...100), 38)

        var backlight = 1
        for _ in 0..<16 { backlight = MediaKeyLevels.target(current: backlight, direction: 1, range: 1...100) }
        XCTAssertEqual(backlight, 100)
        for _ in 0..<16 { backlight = MediaKeyLevels.target(current: backlight, direction: -1, range: 1...100) }
        XCTAssertEqual(backlight, 1)
        XCTAssertEqual(MediaKeyLevels.target(current: 1, direction: -1, range: 1...100), 1)

        XCTAssertEqual(MediaKeyLevels.fraction(0), 0)
        XCTAssertEqual(MediaKeyLevels.fraction(50), 0.5)
        XCTAssertEqual(MediaKeyLevels.fraction(100), 1)
        XCTAssertEqual(MediaKeyLevels.fraction(-10), 0)
        XCTAssertEqual(MediaKeyLevels.fraction(240), 1)
    }

    func testCustomStepParsingAndTargets() {
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("", fallback: 7), 0)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("   ", fallback: 7), 0)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("0", fallback: 7), 0)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("-5", fallback: 7), 0)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("1", fallback: 7), 1)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("5", fallback: 7), 5)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep(" 100 ", fallback: 7), 100)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("150", fallback: 7), 100)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("abc", fallback: 7), 7)
        XCTAssertEqual(MediaKeyLevels.parseCustomStep("5a", fallback: 9), 9)

        XCTAssertEqual(MediaKeyLevels.target(current: 43, direction: 1, range: 0...100), 50)
        XCTAssertEqual(MediaKeyLevels.target(current: 43, direction: 1, range: 0...100, customStep: 0), 50)
        XCTAssertEqual(MediaKeyLevels.target(current: 43, direction: 1, range: 0...100, customStep: 5), 48)
        XCTAssertEqual(MediaKeyLevels.target(current: 43, direction: -1, range: 0...100, customStep: 5), 38)
        XCTAssertEqual(MediaKeyLevels.target(current: 98, direction: 1, range: 1...100, customStep: 5), 100)
        XCTAssertEqual(MediaKeyLevels.target(current: 4, direction: -1, range: 1...100, customStep: 5), 1)
        XCTAssertEqual(MediaKeyLevels.target(current: 30, direction: 1, range: 1...100, customStep: 100), 100)
        XCTAssertEqual(MediaKeyLevels.target(current: 30, direction: -1, range: 1...100, customStep: 100), 1)
        XCTAssertEqual(MediaKeyLevels.target(current: 30, direction: 1, range: 0...100, customStep: 100), 100)
        XCTAssertEqual(MediaKeyLevels.target(current: 30, direction: -1, range: 0...100, customStep: 100), 0)
    }

    func testCompactStepAdjustmentUsesDefaultBaselineAndClamps() {
        XCTAssertEqual(MediaKeyLevels.defaultStepPercent, 6)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(0, delta: 1), 7)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(0, delta: -1), 5)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(5, delta: 1), 6)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(5, delta: -1), 4)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(1, delta: -1), 1)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(100, delta: 1), 100)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(99, delta: 3), 100)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(50, delta: 0), 50)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(-5, delta: 0), 0)
        XCTAssertEqual(MediaKeyLevels.adjustedCustomStep(150, delta: 0), 100)
    }

    func testBacklightSymbolFollowsDisplayKind() {
        XCTAssertEqual(MediaKeyLevels.backlightSymbol(isBuiltin: false), "display")
        XCTAssertEqual(MediaKeyLevels.backlightSymbol(isBuiltin: true), "laptopcomputer")
    }

    func testBuiltinBrightnessTargetsKeepMinimumAndUseCustomSteps() {
        XCTAssertEqual(MediaKeyLevels.builtinPercent(from: 0), 1)
        XCTAssertEqual(MediaKeyLevels.builtinPercent(from: 0.5), 50)
        XCTAssertEqual(MediaKeyLevels.builtinPercent(from: 1), 100)

        XCTAssertEqual(MediaKeyLevels.builtinTarget(currentNormalized: 0.0, direction: -1), 1)
        XCTAssertEqual(MediaKeyLevels.builtinTarget(currentNormalized: 0.0, direction: 1), 6)
        XCTAssertEqual(MediaKeyLevels.builtinTarget(currentNormalized: 0.5, direction: 1, customStep: 5), 55)
        XCTAssertEqual(MediaKeyLevels.builtinTarget(currentNormalized: 0.5, direction: -1, customStep: 5), 45)
        XCTAssertEqual(MediaKeyLevels.builtinTarget(currentNormalized: 1.0, direction: 1, customStep: 100), 100)
        XCTAssertEqual(MediaKeyLevels.builtinTarget(currentNormalized: 0.0, direction: -1, customStep: 100), 1)

        XCTAssertEqual(MediaKeyLevels.builtinNormalized(forPercent: 0), 0.01, accuracy: 0.0001)
        XCTAssertEqual(MediaKeyLevels.builtinNormalized(forPercent: 1), 0.01, accuracy: 0.0001)
        XCTAssertEqual(MediaKeyLevels.builtinNormalized(forPercent: 55), 0.55, accuracy: 0.0001)
        XCTAssertEqual(MediaKeyLevels.builtinNormalized(forPercent: 120), 1.0, accuracy: 0.0001)
    }

    func testVolumeSymbolsFollowAudibleLevelBoundaries() {
        let cases: [(Int, String)] = [
            (-1, "speaker.slash.fill"), (0, "speaker.slash.fill"),
            (1, "speaker.wave.1.fill"), (33, "speaker.wave.1.fill"),
            (34, "speaker.wave.2.fill"), (66, "speaker.wave.2.fill"),
            (67, "speaker.wave.3.fill"), (100, "speaker.wave.3.fill"),
            (101, "speaker.wave.3.fill"),
        ]
        for (value, symbol) in cases {
            XCTAssertEqual(MediaKeyLevels.volumeSymbol(value: value, muted: false), symbol)
            XCTAssertEqual(MediaKeyLevels.volumeSymbol(value: value, muted: true), "speaker.slash.fill")
        }
    }

    // MARK: - 媒体键接管与路由

    private func shouldIntercept(_ kind: MediaKeyKind,
                                 canControl: Bool = true,
                                 targetAttached: Bool = true,
                                 brightness: Bool = true,
                                 volume: Bool = true,
                                 syncActive: Bool = false,
                                 targetMode: BrightnessKeyTargetMode = .followMouse,
                                 currentScreen: BrightnessTargetScreen = .externalTarget,
                                 builtinAvailable: Bool = false,
                                 audioMatches: Bool = true) -> Bool {
        MediaKeyInterception.shouldHandle(
            kind: kind,
            canControl: canControl,
            targetAttached: targetAttached,
            brightnessKeysEnabled: brightness,
            volumeKeysEnabled: volume,
            brightnessSyncActive: syncActive,
            targetMode: targetMode,
            currentScreen: currentScreen,
            builtinAvailable: builtinAvailable,
            audioOutputMatches: audioMatches)
    }

    func testMediaKeyInterceptionPolicies() {
        XCTAssertFalse(shouldIntercept(.brightnessUp, canControl: false))
        XCTAssertFalse(shouldIntercept(.volumeUp, canControl: false))
        // 纯网络控制下媒体键仍要求目标显示器已挂载到本机，避免误控另一台外接屏。
        XCTAssertFalse(shouldIntercept(.brightnessUp, targetAttached: false))
        XCTAssertFalse(shouldIntercept(.volumeUp, targetAttached: false))

        // 亮度跟随开启时允许应用拦截内建屏亮度键，但内建屏不可用时必须放行。
        XCTAssertFalse(shouldIntercept(.brightnessUp, syncActive: true))
        XCTAssertTrue(shouldIntercept(.brightnessUp, syncActive: true, builtinAvailable: true))
        XCTAssertTrue(shouldIntercept(.brightnessUp, syncActive: true,
                                      targetMode: .externalOnly, currentScreen: .otherExternal,
                                      builtinAvailable: true))

        // 非跟随模式下：followMouse 仅拦截外接目标屏与可用内建屏，第三屏放行。
        XCTAssertTrue(shouldIntercept(.brightnessUp))
        XCTAssertTrue(shouldIntercept(.brightnessUp, currentScreen: .builtin, builtinAvailable: true))
        XCTAssertFalse(shouldIntercept(.brightnessUp, currentScreen: .builtin, builtinAvailable: false))
        XCTAssertFalse(shouldIntercept(.brightnessUp, currentScreen: .otherExternal))
        // externalOnly 恒路由到外接目标屏，即使鼠标在内建屏或第三屏。
        XCTAssertTrue(shouldIntercept(.brightnessUp, targetMode: .externalOnly, currentScreen: .builtin))
        XCTAssertTrue(shouldIntercept(.brightnessUp, targetMode: .externalOnly, currentScreen: .otherExternal))
        XCTAssertFalse(shouldIntercept(.brightnessDown, brightness: false))

        // 未连接/未挂载时任何模式都不得拦截。
        for mode in BrightnessKeyTargetMode.allCases {
            XCTAssertFalse(shouldIntercept(.brightnessUp, canControl: false, targetMode: mode,
                                           currentScreen: .builtin, builtinAvailable: true))
            XCTAssertFalse(shouldIntercept(.brightnessUp, targetAttached: false, syncActive: true,
                                           targetMode: mode, currentScreen: .builtin, builtinAvailable: true))
        }

        XCTAssertTrue(shouldIntercept(.volumeUp))
        XCTAssertFalse(shouldIntercept(.volumeUp, audioMatches: false))
        XCTAssertFalse(shouldIntercept(.mute, audioMatches: false))
        XCTAssertFalse(shouldIntercept(.volumeDown, volume: false))

        XCTAssertNil(MediaKeyKind(rawValue: 10)) // NX_KEYTYPE_NEXT
        XCTAssertNil(MediaKeyKind(rawValue: 16)) // NX_KEYTYPE_PLAY

        XCTAssertFalse(BrightnessKeyRouting.shouldHandle(syncEnabled: true, focusAllowed: true))
        XCTAssertTrue(BrightnessKeyRouting.shouldHandle(syncEnabled: true, focusAllowed: true,
                                                        builtinAvailable: true))
        XCTAssertFalse(BrightnessKeyRouting.shouldHandle(syncEnabled: true, focusAllowed: false,
                                                         builtinAvailable: true))
        XCTAssertTrue(BrightnessKeyRouting.shouldHandle(syncEnabled: false, focusAllowed: true))
        XCTAssertFalse(BrightnessKeyRouting.shouldHandle(syncEnabled: false, focusAllowed: false))
    }

    // MARK: - 媒体键事件解析与键码分类

    private func data1(keyType: Int32, down: Bool) -> Int {
        (Int(keyType) << 16) | (down ? 0x0A00 : 0x0B00)
    }

    func testEventMaskOnlyListensToSystemDefinedEvents() {
        let mask = MediaKeyTap.eventMask
        XCTAssertEqual(mask, CGEventMask(1) << 14)
        XCTAssertNotEqual(mask & (CGEventMask(1) << 14), 0)
        XCTAssertEqual(mask & (CGEventMask(1) << CGEventType.keyDown.rawValue), 0)
    }

    func testSystemDefinedMediaKeyParsing() {
        let up = MediaKeyKind.parseSystemDefined(data1: data1(keyType: 2, down: true))
        XCTAssertEqual(up.kind, .brightnessUp)
        XCTAssertTrue(up.isDown)

        let released = MediaKeyKind.parseSystemDefined(data1: data1(keyType: 2, down: false))
        XCTAssertEqual(released.kind, .brightnessUp)
        XCTAssertFalse(released.isDown)

        XCTAssertEqual(MediaKeyKind.parseSystemDefined(data1: data1(keyType: 3, down: true)).kind, .brightnessDown)
        XCTAssertEqual(MediaKeyKind.parseSystemDefined(data1: data1(keyType: 0, down: true)).kind, .volumeUp)
        XCTAssertEqual(MediaKeyKind.parseSystemDefined(data1: data1(keyType: 1, down: true)).kind, .volumeDown)
        XCTAssertEqual(MediaKeyKind.parseSystemDefined(data1: data1(keyType: 7, down: true)).kind, .mute)
        XCTAssertNil(MediaKeyKind.parseSystemDefined(data1: data1(keyType: 10, down: true)).kind)

        XCTAssertTrue(MediaKeyKind.brightnessUp.isBrightness)
        XCTAssertTrue(MediaKeyKind.brightnessDown.isBrightness)
        XCTAssertFalse(MediaKeyKind.volumeUp.isBrightness)
        XCTAssertTrue(MediaKeyKind.volumeUp.isVolume)
        XCTAssertTrue(MediaKeyKind.volumeDown.isVolume)
        XCTAssertTrue(MediaKeyKind.mute.isVolume)
        XCTAssertFalse(MediaKeyKind.brightnessUp.isVolume)
    }

    // MARK: - 音频输出设备匹配

    func testSystemAudioRouteMatching() {
        XCTAssertTrue(SystemAudioRoute.matches(outputName: "Mi Monitor", keywords: ["Mi Monitor"]))
        XCTAssertTrue(SystemAudioRoute.matches(outputName: "Mi Monitor (eqMac)", keywords: ["Mi Monitor"]))
        XCTAssertTrue(SystemAudioRoute.matches(outputName: "MI MONITOR", keywords: ["mi monitor"]))
        XCTAssertFalse(SystemAudioRoute.matches(outputName: "MacBook Air Speakers", keywords: ["Mi Monitor"]))
        XCTAssertFalse(SystemAudioRoute.matches(outputName: nil, keywords: ["Mi Monitor"]))
        XCTAssertFalse(SystemAudioRoute.matches(outputName: "", keywords: ["Mi Monitor"]))
        XCTAssertTrue(SystemAudioRoute.matches(outputName: "MacBook Air Speakers", keywords: []))
    }

    @MainActor
    func testFollowMouseBrightnessRoutingAcrossScreens() {
        // 鼠标在小米外接屏 -> 拦截并路由给外接屏
        let onExternal = InputCoordinator.isMouseOnTargetMonitor(
            screenDisplayID: 2,
            isBuiltin: false,
            screenName: "Mi Monitor",
            targetDisplayID: 2,
            keywords: ["Mi Monitor"]
        )
        XCTAssertTrue(onExternal)
        XCTAssertTrue(shouldIntercept(.brightnessUp, syncActive: false, currentScreen: .externalTarget))

        let screens = InputCoordinator.brightnessTargetScreen(
            screenDisplayID: 1,
            isBuiltin: true,
            screenName: "Built-in Retina Display",
            targetDisplayID: 2,
            keywords: ["Mi Monitor"])
        XCTAssertEqual(screens, .builtin)
        XCTAssertEqual(InputCoordinator.brightnessTargetScreen(
            screenDisplayID: 2,
            isBuiltin: false,
            screenName: "Mi Monitor",
            targetDisplayID: 2,
            keywords: ["Mi Monitor"]), .externalTarget)
        XCTAssertEqual(InputCoordinator.brightnessTargetScreen(
            screenDisplayID: 3,
            isBuiltin: false,
            screenName: "Side Monitor",
            targetDisplayID: 2,
            keywords: ["Mi Monitor"]), .otherExternal)

        XCTAssertTrue(shouldIntercept(.brightnessUp, syncActive: false, currentScreen: screens,
                                      builtinAvailable: true))
        XCTAssertFalse(shouldIntercept(.brightnessUp, syncActive: false, currentScreen: screens,
                                       builtinAvailable: false))
        XCTAssertTrue(shouldIntercept(.brightnessUp, syncActive: false, targetMode: .externalOnly,
                                      currentScreen: screens, builtinAvailable: true))
    }
}
