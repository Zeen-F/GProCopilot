import XCTest
@testable import GProCopilot

final class BrightnessSyncPolicyTests: XCTestCase {
    private func inputs(enabled: Bool = true, connected: Bool = true, busy: Bool = false,
                        awake: Bool = true, manualUntil: Date? = nil,
                        now: Date = Date(timeIntervalSince1970: 1000)) -> BrightnessSyncInputs {
        BrightnessSyncInputs(isEnabled: enabled, isConnected: connected, isPresetBusy: busy,
                             isDisplayAwake: awake, manualUntil: manualUntil, now: now)
    }

    func testPrecedence() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(BrightnessSyncPolicy.nextState(inputs(enabled: false)), .disabled)
        XCTAssertEqual(BrightnessSyncPolicy.nextState(inputs(connected: false)), .disconnected)
        XCTAssertEqual(BrightnessSyncPolicy.nextState(inputs(busy: true)), .presetBusy)
        XCTAssertEqual(BrightnessSyncPolicy.nextState(inputs(awake: false)), .displayOff)
        XCTAssertEqual(BrightnessSyncPolicy.nextState(inputs(manualUntil: now.addingTimeInterval(10))), .manual)
        XCTAssertEqual(BrightnessSyncPolicy.nextState(inputs(manualUntil: now.addingTimeInterval(-1))), .active)
        XCTAssertEqual(BrightnessSyncPolicy.nextState(inputs()), .active)
    }

    func testBrightnessKeyRoutingSupportsBuiltinUnifiedHUD() {
        XCTAssertFalse(BrightnessKeyRouting.shouldHandle(syncEnabled: true, focusAllowed: true))
        XCTAssertTrue(BrightnessKeyRouting.shouldHandle(syncEnabled: true, focusAllowed: true,
                                                        builtinAvailable: true))
        XCTAssertFalse(BrightnessKeyRouting.shouldHandle(syncEnabled: true, focusAllowed: false,
                                                         builtinAvailable: true))
        XCTAssertTrue(BrightnessKeyRouting.shouldHandle(syncEnabled: false, focusAllowed: true))
        XCTAssertFalse(BrightnessKeyRouting.shouldHandle(syncEnabled: false, focusAllowed: false))

        XCTAssertEqual(BrightnessKeyRouting.target(
            syncEnabled: true, focusAllowed: true, targetMode: .externalOnly,
            currentScreen: .otherExternal, builtinAvailable: true), .builtin)
        XCTAssertNil(BrightnessKeyRouting.target(
            syncEnabled: true, focusAllowed: true, targetMode: .followMouse,
            currentScreen: .builtin, builtinAvailable: false))
        XCTAssertEqual(BrightnessKeyRouting.target(
            syncEnabled: false, focusAllowed: true, targetMode: .externalOnly,
            currentScreen: .builtin, builtinAvailable: true), .externalTarget)
        XCTAssertEqual(BrightnessKeyRouting.target(
            syncEnabled: false, focusAllowed: true, targetMode: .followMouse,
            currentScreen: .externalTarget, builtinAvailable: false), .externalTarget)
        XCTAssertEqual(BrightnessKeyRouting.target(
            syncEnabled: false, focusAllowed: true, targetMode: .followMouse,
            currentScreen: .builtin, builtinAvailable: true), .builtin)
        XCTAssertNil(BrightnessKeyRouting.target(
            syncEnabled: false, focusAllowed: true, targetMode: .followMouse,
            currentScreen: .builtin, builtinAvailable: false))
        XCTAssertNil(BrightnessKeyRouting.target(
            syncEnabled: false, focusAllowed: true, targetMode: .followMouse,
            currentScreen: .otherExternal, builtinAvailable: true))
        XCTAssertNil(BrightnessKeyRouting.target(
            syncEnabled: false, focusAllowed: false, targetMode: .externalOnly,
            currentScreen: .externalTarget, builtinAvailable: true))
    }
}
