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

    func testBacklightSymbolFollowsDisplayKind() {
        XCTAssertEqual(MediaKeyLevels.backlightSymbol(isBuiltin: false), "display")
        XCTAssertEqual(MediaKeyLevels.backlightSymbol(isBuiltin: true), "laptopcomputer")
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
                                 mouseOnMonitor: Bool = true,
                                 audioMatches: Bool = true) -> Bool {
        MediaKeyInterception.shouldHandle(
            kind: kind,
            canControl: canControl,
            targetAttached: targetAttached,
            brightnessKeysEnabled: brightness,
            volumeKeysEnabled: volume,
            brightnessSyncActive: syncActive,
            mouseOnTargetMonitor: mouseOnMonitor,
            audioOutputMatches: audioMatches)
    }

    func testMediaKeyInterceptionPolicies() {
        XCTAssertFalse(shouldIntercept(.brightnessUp, canControl: false))
        XCTAssertFalse(shouldIntercept(.volumeUp, canControl: false))
        // 纯网络控制下媒体键仍要求目标显示器已挂载到本机，避免误控另一台外接屏。
        XCTAssertFalse(shouldIntercept(.brightnessUp, targetAttached: false))
        XCTAssertFalse(shouldIntercept(.volumeUp, targetAttached: false))

        XCTAssertTrue(shouldIntercept(.brightnessUp))
        XCTAssertFalse(shouldIntercept(.brightnessUp, mouseOnMonitor: false))
        XCTAssertFalse(shouldIntercept(.brightnessDown, brightness: false))
        XCTAssertFalse(shouldIntercept(.brightnessUp, syncActive: true))

        XCTAssertTrue(shouldIntercept(.volumeUp))
        XCTAssertFalse(shouldIntercept(.volumeUp, audioMatches: false))
        XCTAssertFalse(shouldIntercept(.mute, audioMatches: false))
        XCTAssertFalse(shouldIntercept(.volumeDown, volume: false))

        XCTAssertNil(MediaKeyKind(rawValue: 10)) // NX_KEYTYPE_NEXT
        XCTAssertNil(MediaKeyKind(rawValue: 16)) // NX_KEYTYPE_PLAY

        XCTAssertFalse(BrightnessKeyRouting.shouldHandle(syncEnabled: true, focusAllowed: true))
        XCTAssertTrue(BrightnessKeyRouting.shouldHandle(syncEnabled: false, focusAllowed: true))
        XCTAssertFalse(BrightnessKeyRouting.shouldHandle(syncEnabled: false, focusAllowed: false))
    }

    // MARK: - 媒体键事件解析与键码分类

    private func data1(keyType: Int32, down: Bool) -> Int {
        (Int(keyType) << 16) | (down ? 0x0A00 : 0x0B00)
    }

    func testSystemDefinedAndKeyDownMediaKeyParsing() {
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

        XCTAssertEqual(MediaKeyKind.fromKeyDownCode(144), .brightnessUp)
        XCTAssertEqual(MediaKeyKind.fromKeyDownCode(145), .brightnessDown)
        XCTAssertEqual(MediaKeyKind.fromKeyDownCode(72), .volumeUp)
        XCTAssertEqual(MediaKeyKind.fromKeyDownCode(73), .volumeDown)
        XCTAssertEqual(MediaKeyKind.fromKeyDownCode(74), .mute)
        // 标准功能键走 Carbon RegisterEventHotKey 绑定，不在此映射
        for keyCode in [122, 120, 109, 103, 111, 0] as [Int64] {
            XCTAssertNil(MediaKeyKind.fromKeyDownCode(keyCode))
        }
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
    func testIndependentModeBrightnessKeyRoutingExcludesBuiltinScreen() {
        // 鼠标在小米外接屏 -> 拦截并路由给外接屏
        let onExternal = InputCoordinator.isMouseOnTargetMonitor(
            screenDisplayID: 2,
            isBuiltin: false,
            screenName: "Mi Monitor",
            targetDisplayID: 2,
            keywords: ["Mi Monitor"]
        )
        XCTAssertTrue(onExternal)
        XCTAssertTrue(shouldIntercept(.brightnessUp, syncActive: false, mouseOnMonitor: onExternal))

        // 鼠标在内建屏 -> 即使 keywords 为空也严格放行给 macOS，避免与系统原生亮度控制冲突
        let onBuiltin = InputCoordinator.isMouseOnTargetMonitor(
            screenDisplayID: 1,
            isBuiltin: true,
            screenName: "Built-in Retina Display",
            targetDisplayID: 2,
            keywords: []
        )
        XCTAssertFalse(onBuiltin)
        XCTAssertFalse(shouldIntercept(.brightnessUp, syncActive: false, mouseOnMonitor: onBuiltin))
    }
}
