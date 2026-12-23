import Carbon.HIToolbox
import XCTest
@testable import GProCopilot

final class FakeMediaKeyHotKeyTransport: MediaKeyHotKeyTransport {
    var installSucceeds = true
    var unavailableKeyCodes: Set<UInt32> = []
    private var handler: ((UInt32, Bool) -> Bool)?
    private(set) var installCount = 0
    private(set) var uninstallCount = 0
    private(set) var registerAttempts: [(id: UInt32, keyCode: UInt32, modifiers: UInt32)] = []
    private(set) var registeredKeyCodes: [UInt32: UInt32] = [:]
    private(set) var unregisteredIDs: [UInt32] = []

    func installHandler(_ handler: @escaping (UInt32, Bool) -> Bool) -> Bool {
        installCount += 1
        guard installSucceeds else { return false }
        self.handler = handler
        return true
    }

    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32) -> Bool {
        registerAttempts.append((id, keyCode, modifiers))
        if unavailableKeyCodes.contains(keyCode) { return false }
        registeredKeyCodes[id] = keyCode
        return true
    }

    func unregister(id: UInt32) {
        unregisteredIDs.append(id)
        registeredKeyCodes.removeValue(forKey: id)
    }

    func uninstallHandler() {
        uninstallCount += 1
        handler = nil
    }

    var registeredKeyCodeSet: Set<UInt32> { Set(registeredKeyCodes.values) }

    func sendPress(keyCode: UInt32) {
        guard let id = registeredKeyCodes.first(where: { $0.value == keyCode })?.key else { return }
        _ = handler?(id, true)
    }

    func sendRelease(keyCode: UInt32) {
        guard let id = registeredKeyCodes.first(where: { $0.value == keyCode })?.key else { return }
        _ = handler?(id, false)
    }
}

final class FakeMediaKeyRepeatScheduler: MediaKeyRepeatScheduling {
    final class Token: MediaKeyRepeatTimerToken {
        private(set) var cancelled = false
        func cancel() { cancelled = true }
    }

    struct Entry {
        let delay: TimeInterval
        let handler: () -> Void
        let token: Token
    }

    private(set) var entries: [Entry] = []

    var activeEntries: [Entry] { entries.filter { !$0.token.cancelled } }

    func schedule(after delay: TimeInterval, handler: @escaping () -> Void) -> MediaKeyRepeatTimerToken {
        let token = Token()
        entries.append(Entry(delay: delay, handler: handler, token: token))
        return token
    }

    func fireLatest() {
        guard let entry = activeEntries.last else { return }
        entry.handler()
    }
}

final class MediaKeyHotKeyRegistrarTests: XCTestCase {
    private func makeRegistrar(
        transport: FakeMediaKeyHotKeyTransport,
        repeatFallback: MediaKeyHotKeyRegistrar.RepeatFallback? = .init(
            initialDelay: 0.3, interval: 0.1, maximumHoldDuration: 10.0),
        scheduler: FakeMediaKeyRepeatScheduler = FakeMediaKeyRepeatScheduler(),
        now: @escaping () -> TimeInterval = { 0 }
    ) -> (registrar: MediaKeyHotKeyRegistrar, logs: () -> [String]) {
        var messages: [String] = []
        let registrar = MediaKeyHotKeyRegistrar(
            transport: transport,
            log: { _, message in messages.append(message) },
            now: now,
            repeatFallback: repeatFallback,
            repeatScheduler: scheduler)
        return (registrar, { messages })
    }

    func testProbeOrderStartsWithF16ThenF17() {
        XCTAssertEqual(
            MediaKeyFunctionKey.probeOrder.map(\.name),
            ["F16", "F17", "F18", "F19", "F13", "F20"])
        XCTAssertFalse(MediaKeyFunctionKey.probeOrder.contains(.f14),
                       "F14 在 macOS 上带系统亮度语义，不得作为媒体键目标")
        XCTAssertFalse(MediaKeyFunctionKey.probeOrder.contains(.f15),
                       "F15 在 macOS 上带系统亮度语义，不得作为媒体键目标")
        XCTAssertEqual(MediaKeyFunctionKey.f13.hidUsage, 0x70000_0068)
        XCTAssertEqual(MediaKeyFunctionKey.f20.hidUsage, 0x70000_006F)
    }

    func testOccupiedDestinationUsageSkipsToNextCandidate() {
        let transport = FakeMediaKeyHotKeyTransport()
        let (registrar, _) = makeRegistrar(transport: transport)

        let assignments = registrar.configure(
            kinds: [.brightnessUp],
            occupiedUsages: [MediaKeyFunctionKey.f16.hidUsage])

        XCTAssertEqual(assignments[.brightnessUp], .f17)
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F17)])
        XCTAssertFalse(transport.registerAttempts.map(\.keyCode).contains(UInt32(kVK_F16)),
                       "已被占用的目标 Usage 不应尝试注册")
    }

    func testRegistrationFailureFallsBackToNextCandidate() {
        let transport = FakeMediaKeyHotKeyTransport()
        transport.unavailableKeyCodes = [UInt32(kVK_F16)]
        let (registrar, _) = makeRegistrar(transport: transport)

        let assignments = registrar.configure(kinds: [.brightnessUp], occupiedUsages: [])

        XCTAssertEqual(assignments[.brightnessUp], .f17)
        XCTAssertEqual(transport.registerAttempts.map(\.keyCode), [UInt32(kVK_F16), UInt32(kVK_F17)])
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F17)])
    }

    func testAssignsDistinctCandidatesInProbeOrderForMultipleKinds() {
        let transport = FakeMediaKeyHotKeyTransport()
        let (registrar, _) = makeRegistrar(transport: transport)

        let assignments = registrar.configure(
            kinds: [.brightnessUp, .brightnessDown, .volumeUp, .volumeDown, .mute],
            occupiedUsages: [])

        XCTAssertEqual(assignments[.brightnessUp], .f16)
        XCTAssertEqual(assignments[.brightnessDown], .f17)
        XCTAssertEqual(assignments[.volumeUp], .f18)
        XCTAssertEqual(assignments[.volumeDown], .f19)
        XCTAssertEqual(assignments[.mute], .f13)
        XCTAssertEqual(Set(assignments.values).count, 5)
        XCTAssertEqual(transport.registeredKeyCodes.count, 5)
    }

    func testPreferredCandidateBypassesOccupiedUsageAndIsReservedForItsKind() {
        let transport = FakeMediaKeyHotKeyTransport()
        let (registrar, _) = makeRegistrar(transport: transport)

        let assignments = registrar.configure(
            kinds: [.brightnessUp, .mute],
            occupiedUsages: [MediaKeyFunctionKey.f16.hidUsage],
            preferredCandidates: [.mute: .f16])

        XCTAssertEqual(assignments[.mute], .f16, "沿用用户已有映射的目标键，即使该目标在占用集合中")
        XCTAssertEqual(assignments[.brightnessUp], .f17,
                       "普通候选必须避开已预留的用户目标键")
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F16), UInt32(kVK_F17)])
    }

    func testPreferredCandidateFallsBackWhenRegistrationFails() {
        let transport = FakeMediaKeyHotKeyTransport()
        transport.unavailableKeyCodes = [UInt32(kVK_F16)]
        let (registrar, _) = makeRegistrar(transport: transport)

        let assignments = registrar.configure(
            kinds: [.brightnessUp],
            occupiedUsages: [MediaKeyFunctionKey.f16.hidUsage],
            preferredCandidates: [.brightnessUp: .f16])

        XCTAssertEqual(assignments[.brightnessUp], .f17)
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F17)])
    }

    func testRetainsExistingRegistrationsAndUnregistersRemovedKinds() {
        let transport = FakeMediaKeyHotKeyTransport()
        let (registrar, _) = makeRegistrar(transport: transport)

        let first = registrar.configure(kinds: [.brightnessUp, .brightnessDown], occupiedUsages: [])
        let firstIDs = transport.registeredKeyCodes
        XCTAssertEqual(Set(first.keys), [.brightnessUp, .brightnessDown])

        let second = registrar.configure(kinds: [.brightnessUp], occupiedUsages: [])
        XCTAssertEqual(second, [.brightnessUp: .f16])
        XCTAssertEqual(transport.registeredKeyCodes.count, 1)
        XCTAssertEqual(transport.registeredKeyCodes.values.first, UInt32(kVK_F16))
        let removedID = firstIDs.first { $0.value == UInt32(kVK_F17) }?.key
        XCTAssertNotNil(removedID)
        XCTAssertTrue(transport.unregisteredIDs.contains(removedID!))
    }

    func testDuplicatePressedDoesNotDoubleTriggerOrStackTimers() {
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        let (registrar, logs) = makeRegistrar(transport: transport, scheduler: scheduler)
        var triggered: [MediaKeyKind] = []
        registrar.onTrigger = { triggered.append($0) }

        _ = registrar.configure(kinds: [.brightnessUp], occupiedUsages: [])
        let keyCode = UInt32(kVK_F16)
        transport.sendPress(keyCode: keyCode)
        transport.sendPress(keyCode: keyCode)
        transport.sendPress(keyCode: keyCode)

        XCTAssertEqual(triggered, [.brightnessUp], "重复 Pressed 不得造成双倍触发")
        XCTAssertEqual(scheduler.activeEntries.count, 1, "重复 Pressed 不得叠开多个定时器")
        let joined = logs().joined(separator: "\n")
        XCTAssertTrue(joined.contains("按下"), joined)
        XCTAssertTrue(joined.contains("重复"), joined)
        XCTAssertTrue(joined.contains("F16"), joined)

        transport.sendRelease(keyCode: keyCode)
        XCTAssertTrue(logs().joined(separator: "\n").contains("松开"))
    }

    func testHeldContinuousKeyRepeatsAfterInitialDelayAtIntervalUntilRelease() {
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        var clock: TimeInterval = 100
        let (registrar, _) = makeRegistrar(
            transport: transport,
            repeatFallback: .init(initialDelay: 0.35, interval: 0.085, maximumHoldDuration: 10),
            scheduler: scheduler,
            now: { clock })
        var triggered: [MediaKeyKind] = []
        registrar.onTrigger = { triggered.append($0) }

        _ = registrar.configure(kinds: [.brightnessUp, .volumeUp], occupiedUsages: [])
        let brightnessCode = UInt32(kVK_F16)
        transport.sendPress(keyCode: brightnessCode)
        XCTAssertEqual(triggered, [.brightnessUp], "按下瞬间立即触发一次")
        XCTAssertEqual(scheduler.activeEntries.count, 1)
        XCTAssertEqual(scheduler.activeEntries.last?.delay ?? -1, 0.35, accuracy: 0.0001)

        clock += 0.35
        scheduler.fireLatest()
        XCTAssertEqual(triggered, [.brightnessUp, .brightnessUp])
        XCTAssertEqual(scheduler.activeEntries.count, 1)
        XCTAssertEqual(scheduler.activeEntries.last?.delay ?? -1, 0.085, accuracy: 0.0001)

        clock += 0.085
        scheduler.fireLatest()
        XCTAssertEqual(triggered.count, 3)
        XCTAssertEqual(scheduler.activeEntries.last?.delay ?? -1, 0.085, accuracy: 0.0001)

        transport.sendRelease(keyCode: brightnessCode)
        XCTAssertEqual(triggered.count, 3)
        XCTAssertTrue(scheduler.activeEntries.isEmpty, "Released 后必须立即清理连发定时器")

        clock += 1
        XCTAssertTrue(scheduler.activeEntries.isEmpty)
        XCTAssertEqual(triggered.count, 3)
    }

    func testHeldMuteKeyNeverRepeats() {
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        var clock: TimeInterval = 0
        let (registrar, _) = makeRegistrar(
            transport: transport,
            repeatFallback: .init(initialDelay: 0.3, interval: 0.1, maximumHoldDuration: 10),
            scheduler: scheduler,
            now: { clock })
        var triggered: [MediaKeyKind] = []
        registrar.onTrigger = { triggered.append($0) }

        _ = registrar.configure(kinds: [.mute], occupiedUsages: [])
        let muteCode = UInt32(kVK_F16)
        transport.sendPress(keyCode: muteCode)
        XCTAssertEqual(triggered, [.mute])
        XCTAssertTrue(scheduler.activeEntries.isEmpty, "静音键严禁创建连发定时器")

        clock += 5
        transport.sendPress(keyCode: muteCode)
        transport.sendRelease(keyCode: muteCode)
        XCTAssertEqual(triggered, [.mute], "长按静音键始终只触发一次")
    }

    func testPressingAnotherMediaKeyStopsOldRepeatTimer() {
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        var clock: TimeInterval = 0
        let (registrar, _) = makeRegistrar(
            transport: transport,
            repeatFallback: .init(initialDelay: 0.3, interval: 0.1, maximumHoldDuration: 10),
            scheduler: scheduler,
            now: { clock })
        var triggered: [MediaKeyKind] = []
        registrar.onTrigger = { triggered.append($0) }
        _ = registrar.configure(kinds: [.brightnessUp, .volumeUp], occupiedUsages: [])

        let brightnessCode = UInt32(kVK_F16)
        let volumeCode = UInt32(kVK_F17)
        transport.sendPress(keyCode: brightnessCode)
        XCTAssertEqual(scheduler.activeEntries.count, 1)
        let firstToken = scheduler.activeEntries[0].token

        clock += 0.1
        transport.sendPress(keyCode: volumeCode)
        XCTAssertEqual(triggered, [.brightnessUp, .volumeUp])
        XCTAssertTrue(firstToken.cancelled, "切换新键连发时必须停掉旧键定时器")
        XCTAssertEqual(scheduler.activeEntries.count, 1)
        XCTAssertEqual(scheduler.activeEntries.last?.delay ?? -1, 0.3, accuracy: 0.0001)

        clock += 0.3
        scheduler.fireLatest()
        XCTAssertEqual(triggered, [.brightnessUp, .volumeUp, .volumeUp])
    }

    func testConfigureRemovingKindStopsRepeatTimer() {
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        let (registrar, _) = makeRegistrar(transport: transport, scheduler: scheduler)
        _ = registrar.configure(kinds: [.brightnessUp, .volumeUp], occupiedUsages: [])
        transport.sendPress(keyCode: UInt32(kVK_F16))
        XCTAssertEqual(scheduler.activeEntries.count, 1)

        _ = registrar.configure(kinds: [.volumeUp], occupiedUsages: [])

        XCTAssertTrue(scheduler.activeEntries.isEmpty)
    }

    func testUnregisterAllStopsRepeatTimer() {
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        let (registrar, _) = makeRegistrar(transport: transport, scheduler: scheduler)
        _ = registrar.configure(kinds: [.brightnessUp], occupiedUsages: [])
        transport.sendPress(keyCode: UInt32(kVK_F16))
        XCTAssertEqual(scheduler.activeEntries.count, 1)

        registrar.unregisterAll()

        XCTAssertTrue(scheduler.activeEntries.isEmpty)
    }

    func testMaximumHoldDurationStopsTimerAndLogsWarning() {
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        var clock: TimeInterval = 0
        let (registrar, logs) = makeRegistrar(
            transport: transport,
            repeatFallback: .init(initialDelay: 0.3, interval: 0.1, maximumHoldDuration: 1.0),
            scheduler: scheduler,
            now: { clock })
        var triggered: [MediaKeyKind] = []
        registrar.onTrigger = { triggered.append($0) }

        _ = registrar.configure(kinds: [.brightnessUp], occupiedUsages: [])
        transport.sendPress(keyCode: UInt32(kVK_F16))
        var iterations = 0
        while !scheduler.activeEntries.isEmpty && iterations < 100 {
            clock += scheduler.activeEntries.last?.delay ?? 0
            scheduler.fireLatest()
            iterations += 1
        }

        XCTAssertTrue(scheduler.activeEntries.isEmpty)
        XCTAssertEqual(triggered.count, 8, "0s 立即触发 + 0.3s...0.9s 共 8 次，1.0s 达到上限停止")
        let joined = logs().joined(separator: "\n")
        XCTAssertTrue(joined.contains("上限") || joined.contains("强制停止"), joined)
    }

    func testRepeatFallbackClampsConfiguration() {
        let defaults = MediaKeyHotKeyRegistrar.RepeatFallback.clamped(
            initialDelay: nil, interval: nil)
        XCTAssertEqual(defaults.initialDelay, 0.35, accuracy: 0.0001)
        XCTAssertEqual(defaults.interval, 0.085, accuracy: 0.0001)
        XCTAssertEqual(defaults.maximumHoldDuration, 10.0, accuracy: 0.0001)

        let tooLow = MediaKeyHotKeyRegistrar.RepeatFallback.clamped(
            initialDelay: 0.01, interval: 0.001)
        XCTAssertEqual(tooLow.initialDelay, 0.25, accuracy: 0.0001)
        XCTAssertEqual(tooLow.interval, 0.06, accuracy: 0.0001)

        let tooHigh = MediaKeyHotKeyRegistrar.RepeatFallback.clamped(
            initialDelay: 3.0, interval: 1.0)
        XCTAssertEqual(tooHigh.initialDelay, 0.60, accuracy: 0.0001)
        XCTAssertEqual(tooHigh.interval, 0.15, accuracy: 0.0001)
    }

    func testHandlerInstallFailureDoesNotRegisterHotKeys() {
        let transport = FakeMediaKeyHotKeyTransport()
        transport.installSucceeds = false
        let (registrar, logs) = makeRegistrar(transport: transport)

        let assignments = registrar.configure(kinds: [.brightnessUp], occupiedUsages: [])

        XCTAssertTrue(assignments.isEmpty)
        XCTAssertTrue(transport.registerAttempts.isEmpty)
        XCTAssertTrue(logs().contains { !$0.isEmpty })
    }

    func testEmptyKindsUnregistersAllHotKeys() {
        let transport = FakeMediaKeyHotKeyTransport()
        let (registrar, _) = makeRegistrar(transport: transport)
        _ = registrar.configure(kinds: [.brightnessUp, .mute], occupiedUsages: [])
        XCTAssertEqual(transport.registeredKeyCodes.count, 2)

        let assignments = registrar.configure(kinds: [], occupiedUsages: [])

        XCTAssertTrue(assignments.isEmpty)
        XCTAssertTrue(transport.registeredKeyCodes.isEmpty)
        XCTAssertEqual(transport.unregisteredIDs.count, 2)
    }

    func testUnavailableAllCandidatesLogsAndRegistersNothing() {
        let transport = FakeMediaKeyHotKeyTransport()
        transport.unavailableKeyCodes = Set(MediaKeyFunctionKey.probeOrder.map(\.carbonKeyCode))
        let (registrar, logs) = makeRegistrar(transport: transport)

        let assignments = registrar.configure(kinds: [.brightnessUp], occupiedUsages: [])

        XCTAssertTrue(assignments.isEmpty)
        XCTAssertTrue(transport.registeredKeyCodes.isEmpty)
        XCTAssertTrue(logs().contains { $0.contains("空闲") || $0.contains("失败") }, "\(logs())")
    }

    func testRemovingPressedKindClearsPressedStateAndReAddedKeyTriggersOnFirstPress() {
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        let (registrar, _) = makeRegistrar(transport: transport, scheduler: scheduler)
        var triggered: [MediaKeyKind] = []
        registrar.onTrigger = { triggered.append($0) }

        _ = registrar.configure(kinds: [.brightnessUp, .volumeUp], occupiedUsages: [])
        transport.sendPress(keyCode: UInt32(kVK_F16))
        XCTAssertEqual(triggered, [.brightnessUp])

        _ = registrar.configure(kinds: [.volumeUp], occupiedUsages: [])
        XCTAssertTrue(scheduler.activeEntries.isEmpty)

        _ = registrar.configure(kinds: [.brightnessUp, .volumeUp], occupiedUsages: [])
        transport.sendPress(keyCode: UInt32(kVK_F16))

        XCTAssertEqual(triggered, [.brightnessUp, .brightnessUp],
                       "按住期间移除再恢复后，重新加入的键首次按下必须正常触发")
    }

    func testCarbonHotKeyRoutingRejectsDifferentSignatureWithSameNumericID() {
        let globalID = EventHotKeyID(signature: GlobalShortcutRegistrar.signature, id: 1)
        var globalHandled = 0
        var mediaHandled = 0

        let globalStatus = CarbonHotKeyEventRouting.disposition(
            hotKeyID: globalID,
            expectedSignature: GlobalShortcutRegistrar.signature
        ) {
            globalHandled += 1
            return true
        }
        let mediaStatus = CarbonHotKeyEventRouting.disposition(
            hotKeyID: globalID,
            expectedSignature: CarbonMediaKeyHotKeyTransport.signature
        ) {
            mediaHandled += 1
            return true
        }

        XCTAssertEqual(globalStatus, noErr)
        XCTAssertEqual(mediaStatus, OSStatus(eventNotHandledErr))
        XCTAssertEqual(globalHandled, 1)
        XCTAssertEqual(mediaHandled, 0, "不同 signature 即使 numeric id 相同也不得串键")

        let mediaID = EventHotKeyID(signature: CarbonMediaKeyHotKeyTransport.signature, id: 1)
        let globalStatusForMedia = CarbonHotKeyEventRouting.disposition(
            hotKeyID: mediaID,
            expectedSignature: GlobalShortcutRegistrar.signature
        ) {
            globalHandled += 1
            return true
        }
        let mediaStatusForMedia = CarbonHotKeyEventRouting.disposition(
            hotKeyID: mediaID,
            expectedSignature: CarbonMediaKeyHotKeyTransport.signature
        ) {
            mediaHandled += 1
            return true
        }

        XCTAssertEqual(globalStatusForMedia, OSStatus(eventNotHandledErr))
        XCTAssertEqual(mediaStatusForMedia, noErr)
        XCTAssertEqual(globalHandled, 1)
        XCTAssertEqual(mediaHandled, 1)

        let unhandled = CarbonHotKeyEventRouting.disposition(
            hotKeyID: globalID,
            expectedSignature: GlobalShortcutRegistrar.signature
        ) { false }
        XCTAssertEqual(unhandled, OSStatus(eventNotHandledErr),
                       "签名匹配但本注册器未命中表项时必须交还事件链")
    }
}
